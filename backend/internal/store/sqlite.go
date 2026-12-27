package store

import (
	"bytes"
	"context"
	"crypto/rand"
	"database/sql"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"sync/atomic"
	"time"

	_ "modernc.org/sqlite"
	"streamy/backend/internal/auth"
)

const playLifetime = 10 * time.Minute

type Store struct {
	DB     *sql.DB
	Notify func(string)
	Push   func()

	partyLocksMu sync.Mutex
	partyLocks   map[string]*partyLock

	// Monotonic commit barrier for tables read by WatchPartyBroadcast (watch_parties*, watchlists*).
	partyWriteEpoch      atomic.Uint64
	partyWritersInFlight atomic.Int64

	// Protect the signaling room registry. Each room locks its own queues.
	signalMu     sync.RWMutex
	signalAccess map[string]*signalParty

	// Ephemeral remote playback state and command queues per account/device.
	remoteMu       sync.RWMutex
	remoteStates   map[string]map[string]remotePlaybackState
	remoteCommands map[string]map[string][]remoteCommand
	remoteWatchers map[string]map[string]*remoteWatcher
}

const schema = `
CREATE TABLE IF NOT EXISTS users (
 subject TEXT PRIMARY KEY, id TEXT NOT NULL UNIQUE, created_at INTEGER NOT NULL,
 email TEXT, name TEXT, last_seen_at INTEGER NOT NULL, sync_seq INTEGER
);
CREATE TABLE IF NOT EXISTS sync_items (
 subject TEXT NOT NULL REFERENCES users(subject), type TEXT NOT NULL, item_id TEXT NOT NULL,
 data TEXT NOT NULL, deleted INTEGER NOT NULL, modified REAL NOT NULL, seq INTEGER NOT NULL,
 PRIMARY KEY(subject, type, item_id)
);
CREATE INDEX IF NOT EXISTS sync_items_seq ON sync_items(subject, seq);
CREATE TABLE IF NOT EXISTS devices (
 device_id TEXT PRIMARY KEY, subject TEXT NOT NULL, name TEXT NOT NULL, model TEXT NOT NULL,
 platform TEXT NOT NULL, last_seen INTEGER NOT NULL, push_token TEXT, push_service TEXT,
 push_environment TEXT, push_topic TEXT
);
CREATE INDEX IF NOT EXISTS devices_subject ON devices(subject,last_seen DESC);
CREATE TABLE IF NOT EXISTS play_requests (
 id TEXT PRIMARY KEY, subject TEXT NOT NULL, target_device_id TEXT NOT NULL REFERENCES devices(device_id) ON DELETE CASCADE,
 from_device_id TEXT, title TEXT NOT NULL, url TEXT NOT NULL, created_at INTEGER NOT NULL, push_attempted INTEGER NOT NULL DEFAULT 0
);
CREATE INDEX IF NOT EXISTS play_requests_unpushed ON play_requests(created_at) WHERE push_attempted=0;
CREATE INDEX IF NOT EXISTS play_requests_target ON play_requests(target_device_id,created_at);
CREATE INDEX IF NOT EXISTS play_requests_expiry ON play_requests(created_at);
CREATE TABLE IF NOT EXISTS relay_cache (
 key TEXT PRIMARY KEY, status INTEGER NOT NULL, body BLOB NOT NULL, expires_at INTEGER NOT NULL
);
CREATE INDEX IF NOT EXISTS relay_cache_expiry ON relay_cache(expires_at);
CREATE TABLE IF NOT EXISTS relay_usage (
 service TEXT NOT NULL, month TEXT NOT NULL, count INTEGER NOT NULL, PRIMARY KEY(service,month)
);
CREATE TABLE IF NOT EXISTS watch_parties (
 id TEXT PRIMARY KEY, code TEXT NOT NULL UNIQUE, data TEXT NOT NULL,
 status TEXT GENERATED ALWAYS AS (json_extract(data,'$.status')) VIRTUAL,
 updated_at INTEGER GENERATED ALWAYS AS (json_extract(data,'$.updatedAt')) VIRTUAL,
 created_at INTEGER GENERATED ALWAYS AS (json_extract(data,'$.createdAt')) VIRTUAL,
 ended_at INTEGER GENERATED ALWAYS AS (json_extract(data,'$.endedAt')) VIRTUAL
);
CREATE INDEX IF NOT EXISTS watch_parties_ended ON watch_parties(status,ended_at,updated_at);
CREATE INDEX IF NOT EXISTS watch_parties_created ON watch_parties(status,created_at);
CREATE TABLE IF NOT EXISTS watch_party_members (
 id TEXT PRIMARY KEY, party_id TEXT NOT NULL REFERENCES watch_parties(id) ON DELETE CASCADE,
 peer_id TEXT NOT NULL, data TEXT NOT NULL,
 last_seen_at INTEGER GENERATED ALWAYS AS (json_extract(data,'$.lastSeenAt')) VIRTUAL,
 UNIQUE(party_id,peer_id)
);
CREATE INDEX IF NOT EXISTS watch_party_members_seen ON watch_party_members(last_seen_at);
CREATE TABLE IF NOT EXISTS watch_party_messages (
 id TEXT PRIMARY KEY, party_id TEXT NOT NULL REFERENCES watch_parties(id) ON DELETE CASCADE,
 data TEXT NOT NULL,
 created_at INTEGER GENERATED ALWAYS AS (json_extract(data,'$.createdAt')) VIRTUAL
);
CREATE INDEX IF NOT EXISTS watch_party_messages_party ON watch_party_messages(party_id,created_at);
CREATE INDEX IF NOT EXISTS watch_party_messages_history ON watch_party_messages(party_id,created_at)
 WHERE json_extract(data,'$.kind') IN ('chat','system');
CREATE INDEX IF NOT EXISTS watch_party_messages_reactions ON watch_party_messages(party_id,created_at)
 WHERE json_extract(data,'$.kind')='reaction';
CREATE TABLE IF NOT EXISTS watch_party_saved_rooms (
 subject TEXT NOT NULL,
 party_id TEXT NOT NULL REFERENCES watch_parties(id) ON DELETE CASCADE,
 joined_at INTEGER NOT NULL,
 last_visited_at INTEGER NOT NULL,
 PRIMARY KEY(subject, party_id)
);
CREATE INDEX IF NOT EXISTS watch_party_saved_rooms_subject ON watch_party_saved_rooms(subject, last_visited_at DESC);
CREATE TABLE IF NOT EXISTS watch_party_queue (
 id TEXT PRIMARY KEY,
 party_id TEXT NOT NULL REFERENCES watch_parties(id) ON DELETE CASCADE,
 position INTEGER NOT NULL,
 data TEXT NOT NULL
);
CREATE INDEX IF NOT EXISTS watch_party_queue_party ON watch_party_queue(party_id, position);
CREATE TABLE IF NOT EXISTS analytics_daily (
 day TEXT NOT NULL,
 metric TEXT NOT NULL,
 count INTEGER NOT NULL DEFAULT 0,
 PRIMARY KEY(day, metric)
);
CREATE INDEX IF NOT EXISTS analytics_daily_day ON analytics_daily(day);
CREATE TABLE IF NOT EXISTS deleted_accounts (
 subject TEXT PRIMARY KEY, deleted_at INTEGER NOT NULL
);
CREATE TABLE IF NOT EXISTS apple_tokens (
 subject TEXT PRIMARY KEY, refresh_token TEXT NOT NULL, updated_at INTEGER NOT NULL
);
CREATE TABLE IF NOT EXISTS watchlists (
 id TEXT PRIMARY KEY,
 code TEXT NOT NULL UNIQUE,
 name TEXT NOT NULL,
 creator_subject TEXT NOT NULL,
 invite_version INTEGER NOT NULL DEFAULT 1,
 seq INTEGER NOT NULL DEFAULT 0,
 to_watch_count INTEGER NOT NULL DEFAULT 0,
 watched_count INTEGER NOT NULL DEFAULT 0,
 created_at INTEGER NOT NULL,
 updated_at INTEGER NOT NULL,
 deleted_at INTEGER
);
CREATE INDEX IF NOT EXISTS watchlists_code ON watchlists(code) WHERE deleted_at IS NULL;
CREATE TABLE IF NOT EXISTS watchlist_members (
 watchlist_id TEXT NOT NULL REFERENCES watchlists(id) ON DELETE CASCADE,
 subject TEXT NOT NULL,
 role TEXT NOT NULL DEFAULT 'editor',
 display_name TEXT NOT NULL DEFAULT '',
 joined_at INTEGER NOT NULL,
 last_visited_at INTEGER NOT NULL,
 notify_live INTEGER NOT NULL DEFAULT 1,
 PRIMARY KEY(watchlist_id, subject)
);
CREATE INDEX IF NOT EXISTS watchlist_members_subject ON watchlist_members(subject, last_visited_at DESC);
CREATE TABLE IF NOT EXISTS watchlist_items (
 id TEXT PRIMARY KEY,
 watchlist_id TEXT NOT NULL REFERENCES watchlists(id) ON DELETE CASCADE,
 position REAL NOT NULL,
 status TEXT NOT NULL DEFAULT 'to_watch',
 title TEXT NOT NULL,
 media_url TEXT NOT NULL,
 canonical_url TEXT NOT NULL DEFAULT '',
 service TEXT,
 poster_url TEXT,
 tmdb_id INTEGER,
 media_type TEXT,
 added_by_subject TEXT NOT NULL,
 added_by_name TEXT NOT NULL,
 note TEXT,
 added_at INTEGER NOT NULL,
 watched_at INTEGER,
 updated_at INTEGER NOT NULL,
 seq INTEGER NOT NULL,
 deleted INTEGER NOT NULL DEFAULT 0
);
CREATE INDEX IF NOT EXISTS watchlist_items_order ON watchlist_items(watchlist_id, deleted, status, position);
CREATE INDEX IF NOT EXISTS watchlist_items_seq ON watchlist_items(watchlist_id, seq);
CREATE INDEX IF NOT EXISTS watchlist_items_canonical ON watchlist_items(watchlist_id, canonical_url) WHERE deleted=0 AND status='to_watch';
`

func Open(path string) (*Store, error) {
	path, err := filepath.Abs(path)
	if err != nil {
		return nil, err
	}
	if err := os.MkdirAll(filepath.Dir(path), 0750); err != nil {
		return nil, err
	}
	dsn := "file:" + strings.NewReplacer("%", "%25", "?", "%3F", "#", "%23").Replace(filepath.ToSlash(path)) +
		"?_pragma=busy_timeout(5000)&_pragma=journal_mode(WAL)&_pragma=synchronous(NORMAL)&_pragma=foreign_keys(ON)&_pragma=cache_size(-64000)&_pragma=temp_store(MEMORY)&_txlock=immediate"
	db, err := sql.Open("sqlite", dsn)
	if err != nil {
		return nil, err
	}
	db.SetMaxOpenConns(8)
	db.SetMaxIdleConns(8)
	if _, err := db.Exec(schema); err != nil {
		db.Close()
		return nil, err
	}
	s := &Store{
		DB:             db,
		partyLocks:     make(map[string]*partyLock),
		signalAccess:   make(map[string]*signalParty),
		remoteStates:   make(map[string]map[string]remotePlaybackState),
		remoteCommands: make(map[string]map[string][]remoteCommand),
		remoteWatchers: make(map[string]map[string]*remoteWatcher),
	}
	if err := s.ensureWatchlistSchema(context.Background()); err != nil {
		db.Close()
		return nil, err
	}
	if err := s.migrateSavedRoomsToWatchlists(context.Background()); err != nil {
		db.Close()
		return nil, err
	}
	if err := s.loadSignalAccess(context.Background()); err != nil {
		db.Close()
		return nil, err
	}
	return s, nil
}

type InputError string

func (e InputError) Error() string { return string(e) }

func Decode(raw json.RawMessage, dst any, required ...string) error {
	if len(raw) == 0 {
		raw = json.RawMessage("{}")
	}
	var fields map[string]json.RawMessage
	if json.Unmarshal(raw, &fields) != nil || fields == nil {
		return InputError("Expected a JSON object.")
	}
	for _, key := range required {
		if _, ok := fields[key]; !ok {
			return InputError("Missing " + key + ".")
		}
	}
	for key, value := range fields {
		if bytes.Equal(value, []byte("null")) {
			return InputError("Invalid " + key + ".")
		}
	}
	dec := json.NewDecoder(bytes.NewReader(raw))
	dec.DisallowUnknownFields()
	if err := dec.Decode(dst); err != nil {
		return InputError("Invalid arguments.")
	}
	return nil
}

func (s *Store) Call(ctx context.Context, id auth.Identity, fn string, raw json.RawMessage) (any, error) {
	if id.Subject == "" {
		return nil, auth.ErrUnauthenticated
	}
	// Other devices keep valid tokens for up to an hour after the account is deleted; they must not write it back.
	if deleted, err := s.IsDeletedAccount(ctx, id.Subject); err != nil {
		return nil, err
	} else if deleted {
		return nil, auth.ErrUnauthenticated
	}
	switch {
	case strings.HasPrefix(fn, "watchParty:"):
		return s.partyCall(ctx, id.Subject, fn, raw)
	case strings.HasPrefix(fn, "watchlist:"):
		return s.watchlistCall(ctx, id.Subject, fn, raw)
	case strings.HasPrefix(fn, "users:"):
		return s.users(ctx, id, fn, raw)
	case strings.HasPrefix(fn, "sync:"):
		return s.syncItems(ctx, id.Subject, fn, raw)
	case strings.HasPrefix(fn, "devices:"), strings.HasPrefix(fn, "play:"):
		return s.devicesAndPlay(ctx, id.Subject, fn, raw)
	case strings.HasPrefix(fn, "remote:"):
		return s.remoteCall(ctx, id.Subject, fn, raw)
	default:
		return nil, InputError("Unknown function.")
	}
}

func (s *Store) publish(topics ...string) {
	if s.Notify == nil {
		return
	}
	for _, topic := range topics {
		s.Notify(topic)
	}
}

func accountTopic(fn, subject string) string { return fn + "\x00" + subject }
func partyTopic(fn, code string) string      { return "watchParty:" + fn + "\x00" + code }
func watchlistTopic(fn, id string) string    { return "watchlist:" + fn + "\x00" + id }
func signalTopic(code, peerID string) string { return partyTopic("signals", code) + "\x00" + peerID }

func SubscriptionTopic(fn, subject string, raw json.RawMessage) (string, error) {
	switch fn {
	case "sync:changes", "devices:list", "play:pending", "watchParty:myRooms", "watchlist:list", "remote:states":
		return accountTopic(fn, subject), nil
	case "remote:commands":
		var args struct {
			DeviceID string `json:"deviceId"`
		}
		if err := json.Unmarshal(raw, &args); err != nil {
			return "", InputError("Invalid arguments.")
		}
		deviceID := strings.TrimSpace(args.DeviceID)
		if deviceID == "" || len(deviceID) > 128 {
			return "", InputError("Invalid device ID.")
		}
		return remoteCommandTopic(subject, deviceID), nil
	case "watchlist:detail", "watchlist:changes":
		var args struct {
			WatchlistID string `json:"watchlistId"`
		}
		if err := json.Unmarshal(raw, &args); err != nil {
			return "", InputError("Invalid arguments.")
		}
		id := strings.TrimSpace(args.WatchlistID)
		if id == "" || len(id) > 128 {
			return "", InputError("Invalid watchlist ID.")
		}
		return accountTopic(fn, id), nil
	case "watchParty:preview", "watchParty:state", "watchParty:messages", "watchParty:signals":
		var args struct{ Code, PeerID string }
		if err := json.Unmarshal(raw, &args); err != nil {
			return "", InputError("Invalid arguments.")
		}
		code := normalizeCode(args.Code)
		if fn == "watchParty:signals" {
			if !partyCode.MatchString(code) {
				return "", errPartyMissing
			}
			if err := validatePeer(args.PeerID); err != nil {
				return "", err
			}
			return signalTopic(code, args.PeerID), nil
		}
		return accountTopic(fn, code), nil
	default:
		return "", InputError("Unsupported subscription.")
	}
}

func newID() string {
	var b [16]byte
	// Go's crypto/rand Read always fills its input or terminates the process.
	_, _ = rand.Read(b[:])
	return hex.EncodeToString(b[:])
}

func nowMS() int64 { return time.Now().UnixMilli() }

type queryer interface {
	QueryContext(context.Context, string, ...any) (*sql.Rows, error)
	QueryRowContext(context.Context, string, ...any) *sql.Row
}

type scanner interface{ Scan(...any) error }

func collect[T any](ctx context.Context, db queryer, scan func(scanner) (T, error), query string, args ...any) ([]T, error) {
	rows, err := db.QueryContext(ctx, query, args...)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	result := make([]T, 0)
	for rows.Next() {
		item, err := scan(rows)
		if err != nil {
			return nil, err
		}
		result = append(result, item)
	}
	return result, rows.Err()
}

func document[T any](row scanner) (T, error) {
	var raw []byte
	var result T
	if err := row.Scan(&raw); err != nil {
		return result, err
	}
	err := json.Unmarshal(raw, &result)
	return result, err
}

func (s *Store) transaction(ctx context.Context, run func(*sql.Tx) error) error {
	tx, err := s.DB.BeginTx(ctx, nil)
	if err != nil {
		return err
	}
	defer tx.Rollback()
	if err := run(tx); err != nil {
		return err
	}
	return tx.Commit()
}

// PartyReadEpoch returns the current write epoch for Watch Party and Watchlist tables and whether no commit
// is currently in progress. Cached broadcast snapshots are only reused when stable is true and epochs match.
func (s *Store) PartyReadEpoch() (uint64, bool) {
	e1 := s.partyWriteEpoch.Load()
	if s.partyWritersInFlight.Load() != 0 {
		return 0, false
	}
	e2 := s.partyWriteEpoch.Load()
	return e2, e1 == e2
}

// partyTransaction runs a write transaction that may affect Watch Party or linked Watchlist reads.
// Bumping the write barrier before and after Commit prevents any reader from reusing a pre-commit snapshot.
func (s *Store) partyTransaction(ctx context.Context, run func(*sql.Tx) error) error {
	tx, err := s.DB.BeginTx(ctx, nil)
	if err != nil {
		return err
	}
	defer tx.Rollback()
	if err := run(tx); err != nil {
		return err
	}
	s.partyWritersInFlight.Add(1)
	s.partyWriteEpoch.Add(1)
	err = tx.Commit()
	s.partyWriteEpoch.Add(1)
	s.partyWritersInFlight.Add(-1)
	return err
}

func (s *Store) PruneRelay(ctx context.Context) error {
	_, err := s.DB.ExecContext(ctx, `DELETE FROM relay_cache WHERE key IN
	 (SELECT key FROM relay_cache WHERE expires_at < ? LIMIT 500)`, nowMS())
	return err
}

func (s *Store) PrunePlay(ctx context.Context) error {
	subjects, err := collect(ctx, s.DB, func(row scanner) (string, error) {
		var subject string
		err := row.Scan(&subject)
		return subject, err
	}, `DELETE FROM play_requests WHERE id IN
	 (SELECT id FROM play_requests WHERE created_at < ? LIMIT 500) RETURNING subject`,
		time.Now().Add(-playLifetime).UnixMilli())
	if err != nil {
		return err
	}
	seen := make(map[string]bool)
	for _, subject := range subjects {
		if !seen[subject] {
			s.publish(accountTopic("play:pending", subject))
			seen[subject] = true
		}
	}
	return nil
}

func IsInputError(err error) bool {
	var input InputError
	return errors.As(err, &input)
}

func execJSON(ctx context.Context, tx *sql.Tx, query string, value any, args ...any) error {
	data, err := json.Marshal(value)
	if err != nil {
		return fmt.Errorf("encode store document: %w", err)
	}
	_, err = tx.ExecContext(ctx, query, append([]any{string(data)}, args...)...)
	return err
}
