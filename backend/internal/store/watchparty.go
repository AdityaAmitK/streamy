package store

import (
	"context"
	"crypto/rand"
	"database/sql"
	"encoding/json"
	"errors"
	"maps"
	"math"
	"net/url"
	"regexp"
	"slices"
	"strconv"
	"strings"
	"sync"
	"time"
	"unicode/utf8"
)

const (
	codeAlphabet      = "ABCDEFGHJKLMNPQRSTUVWXYZ23456789"
	memberTimeout     = 2 * time.Minute
	signalTimeout     = 5 * time.Minute
	maxPendingSignals = 200
	maxRecentActions  = 128
	maxQueueItems     = 200
	reactionInterval  = 300 * time.Millisecond
	partyRetention    = 24 * time.Hour
)

var partyCode = regexp.MustCompile("^[A-HJ-NP-Z2-9]{6}$")

type Party struct {
	ID                      string  `json:"id"`
	Code                    string  `json:"code"`
	Name                    string  `json:"name"`
	WatchlistID             *string `json:"watchlistId,omitempty"`
	CreatorSubject          string  `json:"creatorSubject,omitempty"`
	HostSubject             string  `json:"hostSubject"`
	HostName                string  `json:"hostName"`
	HostPeerID              string  `json:"hostPeerId"`
	Title                   string  `json:"title"`
	MediaURL                string  `json:"mediaUrl"`
	Service                 *string `json:"service,omitempty"`
	PosterURL               *string `json:"posterUrl,omitempty"`
	CurrentQueueItemID      *string `json:"currentQueueItemId,omitempty"`
	IsPlaying               bool    `json:"isPlaying"`
	PositionSec             float64 `json:"positionSec"`
	PlaybackRate            float64 `json:"playbackRate"`
	StateVersion            int64   `json:"stateVersion"`
	UpdatedAt               int64   `json:"updatedAt"`
	UpdatedBy               string  `json:"updatedBy"`
	UpdatedByPeerID         string  `json:"updatedByPeerId"`
	AllowParticipantControl bool    `json:"allowParticipantControl"`
	Status                  string  `json:"status"`
	CreatedAt               int64   `json:"createdAt"`
	EndedAt                 *int64  `json:"endedAt,omitempty"`
}

type QueueItem struct {
	ID             string  `json:"id"`
	Title          string  `json:"title"`
	MediaURL       string  `json:"mediaUrl"`
	Service        *string `json:"service,omitempty"`
	PosterURL      *string `json:"posterUrl,omitempty"`
	AddedBySubject string  `json:"addedBySubject"`
	AddedByName    string  `json:"addedByName"`
	AddedAt        int64   `json:"addedAt"`
}

type SavedRoomSummary struct {
	ID            string  `json:"id"`
	Code          string  `json:"code"`
	Name          string  `json:"name"`
	Title         string  `json:"title"`
	MediaURL      string  `json:"mediaUrl"`
	Service       *string `json:"service,omitempty"`
	PosterURL     *string `json:"posterUrl,omitempty"`
	HostName      string  `json:"hostName"`
	MemberCount   int     `json:"memberCount"`
	QueueCount    int     `json:"queueCount"`
	IsPlaying     bool    `json:"isPlaying"`
	Status        string  `json:"status"`
	IsCreator     bool    `json:"isCreator"`
	LastVisitedAt int64   `json:"lastVisitedAt"`
	UpdatedAt     int64   `json:"updatedAt"`
}

type Author struct {
	Subject     string `json:"subject"`
	DisplayName string `json:"displayName"`
	Platform    string `json:"platform"`
}

type Member struct {
	ID     string `json:"id"`
	PeerID string `json:"peerId"`
	Author
	Role                string   `json:"role"`
	VoiceJoined         bool     `json:"voiceJoined"`
	VoiceMuted          bool     `json:"voiceMuted"`
	LastSeenAt          int64    `json:"lastSeenAt"`
	ReportedPositionSec *float64 `json:"reportedPositionSec,omitempty"`
	ReportedPlaying     *bool    `json:"reportedPlaying,omitempty"`
}

type Message struct {
	ID string `json:"id"`
	Author
	Kind      string `json:"kind"`
	Body      string `json:"body"`
	CreatedAt int64  `json:"createdAt"`
}

type Signal struct {
	ID         string `json:"id"`
	FromPeerID string `json:"fromPeerId"`
	ToPeerID   string `json:"toPeerId"`
	Kind       string `json:"kind"`
	Payload    string `json:"payload"`
	CreatedAt  int64  `json:"createdAt"`
}

type partyArgs struct {
	Code, PeerID, DisplayName, Platform    string
	Name                                   *string
	WatchlistID                            *string
	ExcludeQueue                           *bool
	Title, MediaURL, Service, PosterURL    *string
	ItemID, FromItemID                     *string
	ItemIDs                                []string
	PlayNow                                *bool
	PositionSec, BaseVersion, PlaybackRate *float64
	ClientUpdatedAt                        *int64 `json:"clientUpdatedAt"`
	ActionID                               *string
	ClientSeq                              *int64
	IsPlaying, AllowParticipantControl     *bool
	ReportedPositionSec                    *float64
	ReportedPlaying                        *bool
	Body                                   string
	Kind                                   *string
	VoiceJoined, VoiceMuted                bool
	MuteOnly                               *bool
	VoiceGen                               *int64
	FromPeerID, ToPeerID, Payload          string
	SignalIDs                              []string
}

type partyOperation struct {
	required, optional string
}

var partyOperations = map[string]partyOperation{
	"create":          {"peerId displayName platform", "name title mediaUrl service posterUrl positionSec isPlaying allowParticipantControl"},
	"join":            {"code peerId displayName platform", ""},
	"preview":         {"code", ""},
	"state":           {"code peerId", "excludeQueue"},
	"myRooms":         {"", ""},
	"renameRoom":      {"code peerId name", ""},
	"forgetRoom":      {"code", ""},
	"deleteRoom":      {"code", "peerId"},
	"leave":           {"code peerId", ""},
	"end":             {"code peerId", ""},
	"syncPlayback":    {"code peerId isPlaying positionSec", "baseVersion playbackRate title mediaUrl service posterUrl clientUpdatedAt actionId clientSeq"},
	"heartbeat":       {"code peerId", "reportedPositionSec reportedPlaying"},
	"messages":        {"code peerId", ""},
	"sendMessage":     {"code peerId body", "kind actionId"},
	"setVoiceState":   {"code peerId voiceJoined voiceMuted", "muteOnly voiceGen"},
	"sendSignal":      {"code fromPeerId toPeerId kind payload", "actionId"},
	"signals":         {"code peerId", ""},
	"ackSignals":      {"code peerId signalIds", ""},
	"addToQueue":      {"code title mediaUrl", "peerId service posterUrl playNow"},
	"playQueueItem":   {"code peerId itemId", ""},
	"removeFromQueue": {"code peerId itemId", ""},
	"reorderQueue":    {"code peerId itemIds", ""},
	"advanceQueue":    {"code peerId", "fromItemId"},
}

func decodeParty(op partyOperation, raw json.RawMessage, args *partyArgs) error {
	if err := Decode(raw, args, strings.Fields(op.required)...); err != nil {
		return err
	}
	var fields map[string]json.RawMessage
	if err := json.Unmarshal(raw, &fields); err != nil {
		return err
	}
	allowed := strings.Fields(op.required + " " + op.optional)
	for key := range fields {
		found := false
		for _, name := range allowed {
			if key == name {
				found = true
				break
			}
		}
		if !found {
			return InputError("Unexpected " + key + ".")
		}
	}
	return nil
}

func normalizeCode(code string) string { return strings.ToUpper(strings.TrimSpace(code)) }

// JavaScript's string length counts UTF-16 code units.
func textLength(value string) int {
	n := 0
	for _, r := range value {
		n++
		if r > 0xffff {
			n++
		}
	}
	return n
}

func bounded(value, label string, max int) (string, error) {
	value = strings.TrimSpace(value)
	if value == "" || textLength(value) > max {
		return "", InputError("Invalid " + label + ".")
	}
	return value, nil
}

func validatePeer(peer string) error {
	if strings.TrimSpace(peer) == "" || textLength(peer) > 128 {
		return InputError("Invalid peer ID.")
	}
	return nil
}

func validateURL(value, label string) (string, error) {
	value, err := bounded(value, label, 2048)
	if err != nil {
		return "", err
	}
	u, err := url.Parse(value)
	if err != nil || (u.Scheme != "http" && u.Scheme != "https") || u.Hostname() == "" {
		return "", InputError("Invalid " + label + ".")
	}
	return value, nil
}

func mediaPatch(p *Party, a partyArgs) error {
	var err error
	if a.Title != nil {
		p.Title, err = bounded(*a.Title, "title", 300)
		if err != nil {
			return err
		}
	}
	if a.MediaURL != nil {
		media, err := validateURL(*a.MediaURL, "media URL")
		if err != nil {
			return err
		}
		if media != p.MediaURL {
			p.Service, p.PosterURL = nil, nil
		}
		p.MediaURL = media
	}
	if a.Service != nil {
		v, err := bounded(*a.Service, "service", 64)
		if err != nil {
			return err
		}
		p.Service = &v
	}
	if a.PosterURL != nil {
		v, err := validateURL(*a.PosterURL, "poster URL")
		if err != nil {
			return err
		}
		p.PosterURL = &v
	}
	return nil
}

func (a partyArgs) author(subject string) (Author, error) {
	if err := validatePeer(a.PeerID); err != nil {
		return Author{}, err
	}
	switch a.Platform {
	case "macos", "ios", "ipados", "android", "web", "windows":
	default:
		return Author{}, InputError("Invalid platform.")
	}
	name, err := bounded(a.DisplayName, "display name", 100)
	return Author{subject, name, a.Platform}, err
}

func memberByPeer(ctx context.Context, db queryer, partyID, peerID string) (Member, error) {
	if err := validatePeer(peerID); err != nil {
		return Member{}, err
	}
	return document[Member](db.QueryRowContext(ctx,
		"SELECT data FROM watch_party_members WHERE party_id=? AND peer_id=?", partyID, peerID))
}

func saveParty(ctx context.Context, tx *sql.Tx, p Party) error {
	return execJSON(ctx, tx, "UPDATE watch_parties SET data=? WHERE id=?", p, p.ID)
}

func saveMember(ctx context.Context, tx *sql.Tx, m Member) error {
	return execJSON(ctx, tx, "UPDATE watch_party_members SET data=? WHERE id=?", m, m.ID)
}

func insertMember(ctx context.Context, tx *sql.Tx, partyID string, m Member) error {
	return execJSON(ctx, tx, "INSERT INTO watch_party_members(data,id,party_id,peer_id) VALUES(?,?,?,?)", m, m.ID, partyID, m.PeerID)
}

func addMessage(ctx context.Context, tx *sql.Tx, partyID string, author Author, kind, body string, now int64) error {
	m := Message{ID: newID(), Author: author, Kind: kind, Body: body, CreatedAt: now}
	return execJSON(ctx, tx, "INSERT INTO watch_party_messages(data,id,party_id) VALUES(?,?,?)", m, m.ID, partyID)
}

func firstMember(ctx context.Context, tx *sql.Tx, partyID string) (Member, error) {
	return document[Member](tx.QueryRowContext(ctx,
		"SELECT data FROM watch_party_members WHERE party_id=? ORDER BY rowid LIMIT 1", partyID))
}

func (p *Party) setHost(m Member) {
	p.HostSubject, p.HostName, p.HostPeerID = m.Subject, m.DisplayName, m.PeerID
}
func (p *Party) end(now int64) { p.Status, p.EndedAt = "ended", &now }

func (p *Party) pauseAt(now int64) {
	if !p.IsPlaying {
		return
	}
	if elapsed := float64(now-p.UpdatedAt) / 1000.0; elapsed > 0 {
		rate := p.PlaybackRate
		if rate <= 0 {
			rate = 1
		}
		p.PositionSec += elapsed * rate
	}
	p.IsPlaying = false
	p.UpdatedAt = now
	p.UpdatedByPeerID = ""
	p.StateVersion++
}

func (p *Party) applyQueueItem(item QueueItem, playing bool, now int64, subject, peerID string) {
	id := item.ID
	p.Title = item.Title
	p.MediaURL = item.MediaURL
	p.Service = item.Service
	p.PosterURL = item.PosterURL
	p.CurrentQueueItemID = &id
	p.PositionSec = 0
	p.IsPlaying = playing
	p.UpdatedAt = now
	p.UpdatedBy = subject
	p.UpdatedByPeerID = peerID
	p.StateVersion++
}

func upsertSavedRoom(ctx context.Context, tx *sql.Tx, subject, partyID string, now int64) error {
	_, err := tx.ExecContext(ctx, `INSERT INTO watch_party_saved_rooms(subject, party_id, joined_at, last_visited_at)
		VALUES(?,?,?,?)
		ON CONFLICT(subject, party_id) DO UPDATE SET last_visited_at=excluded.last_visited_at`,
		subject, partyID, now, now)
	return err
}

func savedRoomSubjects(ctx context.Context, db queryer, partyID string) ([]string, error) {
	return collect(ctx, db, func(row scanner) (string, error) {
		var subject string
		err := row.Scan(&subject)
		return subject, err
	}, "SELECT subject FROM watch_party_saved_rooms WHERE party_id=?", partyID)
}

func isSavedMember(ctx context.Context, db queryer, partyID, subject string) (bool, error) {
	var exists int
	err := db.QueryRowContext(ctx, "SELECT 1 FROM watch_party_saved_rooms WHERE party_id=? AND subject=?", partyID, subject).Scan(&exists)
	if errors.Is(err, sql.ErrNoRows) {
		return false, nil
	}
	return err == nil, err
}

func lookupUserDisplayName(ctx context.Context, db queryer, subject string) string {
	var name sql.NullString
	if err := db.QueryRowContext(ctx, "SELECT name FROM users WHERE subject=?", subject).Scan(&name); err == nil {
		if trimmed := strings.TrimSpace(name.String); trimmed != "" {
			return trimmed
		}
	}
	return "Member"
}

func loadQueue(ctx context.Context, db queryer, partyID string) ([]QueueItem, error) {
	return collect(ctx, db, document[QueueItem],
		"SELECT data FROM watch_party_queue WHERE party_id=? ORDER BY position ASC, rowid ASC", partyID)
}

func appendQueueItem(ctx context.Context, tx *sql.Tx, partyID string, item QueueItem) error {
	var count, nextPos int
	if err := tx.QueryRowContext(ctx, "SELECT count(*), coalesce(max(position)+1, 0) FROM watch_party_queue WHERE party_id=?", partyID).Scan(&count, &nextPos); err != nil {
		return err
	}
	if count >= maxQueueItems {
		return InputError("The watch party queue is full.")
	}
	return execJSON(ctx, tx, "INSERT INTO watch_party_queue(data,id,party_id,position) VALUES(?,?,?,?)", item, item.ID, partyID, nextPos)
}

func (s *Store) publishMyRooms(subjects []string) {
	seen := make(map[string]bool, len(subjects))
	for _, subj := range subjects {
		if subj != "" && !seen[subj] {
			seen[subj] = true
			s.publish(accountTopic("watchParty:myRooms", subj))
		}
	}
}

func (s *Store) myRooms(ctx context.Context, subject string) ([]SavedRoomSummary, error) {
	rows, err := s.DB.QueryContext(ctx, `
		SELECT p.data, sr.last_visited_at,
		       (SELECT count(*) FROM watch_party_members m WHERE m.party_id=p.id),
		       (SELECT count(*) FROM watch_party_queue q WHERE q.party_id=p.id)
		FROM watch_party_saved_rooms sr
		JOIN watch_parties p ON p.id=sr.party_id
		WHERE sr.subject=? AND p.status='active'
		ORDER BY sr.last_visited_at DESC
		LIMIT 50`, subject)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	result := make([]SavedRoomSummary, 0)
	for rows.Next() {
		var raw []byte
		var lastVisited int64
		var memberCount, queueCount int
		if err := rows.Scan(&raw, &lastVisited, &memberCount, &queueCount); err != nil {
			return nil, err
		}
		var p Party
		if err := json.Unmarshal(raw, &p); err != nil {
			return nil, err
		}
		name := strings.TrimSpace(p.Name)
		if name == "" {
			if strings.TrimSpace(p.Title) != "" {
				name = p.Title
			} else {
				name = "Watch Party"
			}
		}
		isCreator := p.CreatorSubject == subject || (p.CreatorSubject == "" && p.HostSubject == subject)
		result = append(result, SavedRoomSummary{
			ID:            p.ID,
			Code:          p.Code,
			Name:          name,
			Title:         p.Title,
			MediaURL:      p.MediaURL,
			Service:       p.Service,
			PosterURL:     p.PosterURL,
			HostName:      p.HostName,
			MemberCount:   memberCount,
			QueueCount:    queueCount,
			IsPlaying:     p.IsPlaying,
			Status:        p.Status,
			IsCreator:     isCreator,
			LastVisitedAt: lastVisited,
			UpdatedAt:     p.UpdatedAt,
		})
	}
	return result, rows.Err()
}

func promote(ctx context.Context, tx *sql.Tx, p *Party, m Member) error {
	p.setHost(m)
	m.Role = "host"
	return saveMember(ctx, tx, m)
}

func (s *Store) createParty(ctx context.Context, subject string, a partyArgs) (any, error) {
	author, err := a.author(subject)
	if err != nil {
		return nil, err
	}
	now := nowMS()
	p := Party{
		ID: newID(), CreatorSubject: subject, WatchlistID: a.WatchlistID, PlaybackRate: 1, StateVersion: 1,
		UpdatedAt: now, UpdatedBy: subject, UpdatedByPeerID: a.PeerID,
		Status: "active", CreatedAt: now,
	}
	m := Member{ID: newID(), PeerID: a.PeerID, Author: author, Role: "host", LastSeenAt: now}
	p.setHost(m)

	hasMedia := a.MediaURL != nil && strings.TrimSpace(*a.MediaURL) != ""
	if hasMedia {
		if err := mediaPatch(&p, a); err != nil {
			return nil, err
		}
		if strings.TrimSpace(p.Title) == "" {
			p.Title = "Watch Party"
		}
	} else if a.Title != nil && strings.TrimSpace(*a.Title) != "" {
		t, err := bounded(*a.Title, "title", 300)
		if err != nil {
			return nil, err
		}
		p.Title = t
	}

	if a.Name != nil && strings.TrimSpace(*a.Name) != "" {
		name, err := bounded(*a.Name, "room name", 100)
		if err != nil {
			return nil, err
		}
		p.Name = name
	} else if p.Title != "" {
		p.Name = p.Title
	} else {
		p.Name = "Watch Party"
	}

	if a.PositionSec != nil {
		p.PositionSec = *a.PositionSec
	}
	if p.PositionSec < 0 {
		return nil, InputError("Invalid playback position.")
	}
	if a.IsPlaying != nil && hasMedia {
		p.IsPlaying = *a.IsPlaying
	}
	p.AllowParticipantControl = true

	var initialItem *QueueItem
	if hasMedia {
		if a.WatchlistID != nil && a.ItemID != nil && strings.TrimSpace(*a.ItemID) != "" {
			id := strings.TrimSpace(*a.ItemID)
			p.CurrentQueueItemID = &id
		} else {
			item := QueueItem{
				ID:             newID(),
				Title:          p.Title,
				MediaURL:       p.MediaURL,
				Service:        p.Service,
				PosterURL:      p.PosterURL,
				AddedBySubject: subject,
				AddedByName:    author.DisplayName,
				AddedAt:        now,
			}
			id := item.ID
			p.CurrentQueueItemID = &id
			initialItem = &item
		}
	}

	for range 32 {
		var code [6]byte
		_, _ = rand.Read(code[:])
		for i, b := range code {
			code[i] = codeAlphabet[int(b)%len(codeAlphabet)]
		}
		p.Code = string(code[:])
		unlock := s.lockParty(p.Code)
		created := false
		err := s.transaction(ctx, func(tx *sql.Tx) error {
			data, err := json.Marshal(p)
			if err != nil {
				return err
			}
			res, err := tx.ExecContext(ctx, "INSERT INTO watch_parties(data,id,code,watchlist_id) VALUES(?,?,?,?) ON CONFLICT(code) DO NOTHING",
				string(data), p.ID, p.Code, p.WatchlistID)
			if err != nil {
				return err
			}
			n, err := res.RowsAffected()
			if err != nil || n == 0 {
				return err
			}
			created = true
			if err := insertMember(ctx, tx, p.ID, m); err != nil {
				return err
			}
			if err := upsertSavedRoom(ctx, tx, subject, p.ID, now); err != nil {
				return err
			}
			if initialItem != nil {
				if err := appendQueueItem(ctx, tx, p.ID, *initialItem); err != nil {
					return err
				}
			}
			return addMessage(ctx, tx, p.ID, author, "system", m.DisplayName+" created "+p.Name+".", now)
		})
		if err == nil && created {
			s.signalMu.Lock()
			s.signalAccess[p.Code] = &signalParty{active: true, members: map[string]*signalMember{
				m.PeerID: {subject: m.Subject},
			}}
			s.signalMu.Unlock()
		}
		unlock()
		if err != nil {
			return nil, err
		}
		if !created {
			continue
		}
		s.publish(partyTopic("preview", p.Code), partyTopic("state", p.Code), partyTopic("messages", p.Code), signalTopic(p.Code, m.PeerID), accountTopic("watchParty:myRooms", subject))
		return joinedParty(p, m.PeerID), nil
	}
	return nil, InputError("Could not generate a party code. Try again.")
}

func joinedParty(p Party, peerID string) any {
	return map[string]string{"partyId": p.ID, "code": p.Code, "peerId": peerID}
}

type partyLock struct {
	mu    sync.RWMutex
	users int
}

func (s *Store) lockParty(code string) func() {
	return s.acquirePartyLock(code, false)
}

func (s *Store) lockPartyRead(code string) func() {
	return s.acquirePartyLock(code, true)
}

func (s *Store) acquirePartyLock(code string, shared bool) func() {
	s.partyLocksMu.Lock()
	lock := s.partyLocks[code]
	if lock == nil {
		lock = &partyLock{}
		s.partyLocks[code] = lock
	}
	lock.users++
	s.partyLocksMu.Unlock()

	if shared {
		lock.mu.RLock()
	} else {
		lock.mu.Lock()
	}
	return func() {
		if shared {
			lock.mu.RUnlock()
		} else {
			lock.mu.Unlock()
		}
		s.partyLocksMu.Lock()
		lock.users--
		if lock.users == 0 {
			delete(s.partyLocks, code)
		}
		s.partyLocksMu.Unlock()
	}
}

func (s *Store) partyCall(ctx context.Context, subject, fn string, raw json.RawMessage) (any, error) {
	name := strings.TrimPrefix(fn, "watchParty:")
	op, ok := partyOperations[name]
	if !ok {
		return nil, InputError("Unknown function.")
	}
	var a partyArgs
	if err := decodeParty(op, raw, &a); err != nil {
		return nil, err
	}
	a.Code = normalizeCode(a.Code)
	if name == "sendSignal" {
		a.PeerID = a.FromPeerID
	}

	switch name {
	case "create":
		return s.createParty(ctx, subject, a)
	case "myRooms":
		return s.myRooms(ctx, subject)
	case "preview", "state", "messages":
		unlock := s.lockPartyRead(a.Code)
		defer unlock()
		return s.partyRead(ctx, subject, name, a)
	case "signals", "sendSignal", "ackSignals":
		return s.signalCall(subject, name, a)
	default:
		return s.partyMutation(ctx, subject, name, a)
	}
}

func lookupParty(ctx context.Context, db queryer, code string) (Party, error) {
	if !partyCode.MatchString(code) {
		return Party{}, sql.ErrNoRows
	}
	p, err := document[Party](db.QueryRowContext(ctx, "SELECT data FROM watch_parties WHERE code=?", code))
	if err == nil {
		p.AllowParticipantControl = true
		if strings.TrimSpace(p.Name) == "" {
			if strings.TrimSpace(p.Title) != "" {
				p.Name = p.Title
			} else {
				p.Name = "Watch Party"
			}
		}
	}
	return p, err
}

func ownedMember(ctx context.Context, db queryer, p Party, subject, peerID string) (Member, error) {
	member, err := memberByPeer(ctx, db, p.ID, peerID)
	if errors.Is(err, sql.ErrNoRows) || (err == nil && member.Subject != subject) {
		return Member{}, errPartyMembership
	}
	return member, err
}

const (
	errPartyMissing    = InputError("Watch party not found.")
	errPartyInactive   = InputError("This watch party is no longer active.")
	errPartyMembership = InputError("You are not a member of this watch party.")
)

type WatchPartySubArgs struct {
	Code         string
	PeerID       string
	ExcludeQueue bool
}

// ParseWatchPartySubArgs validates subscription arguments for broadcastable Watch Party read queries.
func ParseWatchPartySubArgs(fn string, raw json.RawMessage) (WatchPartySubArgs, bool, error) {
	if !strings.HasPrefix(fn, "watchParty:") {
		return WatchPartySubArgs{}, false, nil
	}
	name := strings.TrimPrefix(fn, "watchParty:")
	if name != "preview" && name != "state" && name != "messages" {
		return WatchPartySubArgs{}, false, nil
	}
	op := partyOperations[name]
	var a partyArgs
	if err := decodeParty(op, raw, &a); err != nil {
		return WatchPartySubArgs{}, true, err
	}
	return WatchPartySubArgs{
		Code:         normalizeCode(a.Code),
		PeerID:       a.PeerID,
		ExcludeQueue: a.ExcludeQueue != nil && *a.ExcludeQueue,
	}, true, nil
}

type WatchPartySnapshot struct {
	Found       bool
	MemberOwner map[string]string
	Comparison  []byte
	Payload     []byte
}

func (snap *WatchPartySnapshot) ForSubscriber(fn, subject, peerID string) ([]byte, []byte, error) {
	switch fn {
	case "watchParty:preview":
		if !snap.Found {
			return []byte("null"), []byte("null"), nil
		}
		return snap.Comparison, snap.Payload, nil
	case "watchParty:state":
		if !snap.Found || snap.MemberOwner[peerID] != subject {
			return []byte("null"), []byte("null"), nil
		}
		return snap.Comparison, snap.Payload, nil
	case "watchParty:messages":
		if !snap.Found {
			return nil, nil, errPartyMissing
		}
		if snap.MemberOwner[peerID] != subject {
			return nil, nil, errPartyMembership
		}
		return snap.Comparison, snap.Payload, nil
	default:
		return nil, nil, InputError("Unknown function.")
	}
}

// WatchPartyBroadcast reads and marshals a Watch Party room snapshot once so all subscribers woken by a broadcast
// can share the query and JSON encoding while still enforcing per-subscriber membership.
func (s *Store) WatchPartyBroadcast(ctx context.Context, fn, code string, excludeQueue bool) (*WatchPartySnapshot, error) {
	name := strings.TrimPrefix(fn, "watchParty:")
	unlock := s.lockPartyRead(code)
	defer unlock()

	p, err := lookupParty(ctx, s.DB, code)
	if errors.Is(err, sql.ErrNoRows) {
		return &WatchPartySnapshot{Found: false}, nil
	}
	if err != nil {
		return nil, err
	}

	switch name {
	case "preview":
		var n, qn int
		if err := s.DB.QueryRowContext(ctx, "SELECT count(*) FROM watch_party_members WHERE party_id=?", p.ID).Scan(&n); err != nil {
			return nil, err
		}
		if err := s.DB.QueryRowContext(ctx, "SELECT count(*) FROM watch_party_queue WHERE party_id=?", p.ID).Scan(&qn); err != nil {
			return nil, err
		}
		result := map[string]any{"code": p.Code, "name": p.Name, "title": p.Title, "hostName": p.HostName, "memberCount": n, "queueCount": qn, "status": p.Status}
		if p.Service != nil {
			result["service"] = *p.Service
		}
		if p.PosterURL != nil {
			result["posterUrl"] = *p.PosterURL
		}
		encoded, err := json.Marshal(result)
		if err != nil {
			return nil, err
		}
		return &WatchPartySnapshot{Found: true, Comparison: encoded, Payload: encoded}, nil

	case "state":
		members, err := collect(ctx, s.DB, document[Member], "SELECT data FROM watch_party_members WHERE party_id=? ORDER BY rowid", p.ID)
		if err != nil {
			return nil, err
		}
		owners := make(map[string]string, len(members))
		for _, m := range members {
			owners[m.PeerID] = m.Subject
		}
		state := map[string]any{"party": p, "members": members}
		if !excludeQueue {
			var queue []QueueItem
			if p.WatchlistID != nil && *p.WatchlistID != "" {
				queue, err = loadWatchlistToWatchAsQueueTx(ctx, s.DB, *p.WatchlistID)
			} else {
				queue, err = loadQueue(ctx, s.DB, p.ID)
			}
			if err != nil {
				return nil, err
			}
			state["queue"] = queue
		}
		comparison, err := json.Marshal(state)
		if err != nil {
			return nil, err
		}
		now := nowMS()
		payload := make([]byte, 0, len(comparison)+32)
		payload = append(payload, comparison[:len(comparison)-1]...)
		payload = append(payload, `,"serverNow":`...)
		payload = strconv.AppendInt(payload, now, 10)
		payload = append(payload, '}')
		return &WatchPartySnapshot{Found: true, MemberOwner: owners, Comparison: comparison, Payload: payload}, nil

	case "messages":
		members, err := collect(ctx, s.DB, func(row scanner) (struct{ peerID, subject string }, error) {
			var peerID, subject string
			err := row.Scan(&peerID, &subject)
			return struct{ peerID, subject string }{peerID, subject}, err
		}, "SELECT peer_id, json_extract(data,'$.subject') FROM watch_party_members WHERE party_id=?", p.ID)
		if err != nil {
			return nil, err
		}
		owners := make(map[string]string, len(members))
		for _, m := range members {
			owners[m.peerID] = m.subject
		}
		messages, err := collect(ctx, s.DB, document[Message], `WITH history AS (
		 SELECT rowid,created_at,data FROM watch_party_messages
		 WHERE party_id=? AND json_extract(data,'$.kind') IN ('chat','system')
		 ORDER BY created_at DESC,rowid DESC LIMIT 100
		), reactions AS (
		 SELECT rowid,created_at,data FROM watch_party_messages
		 WHERE party_id=? AND json_extract(data,'$.kind')='reaction'
		 ORDER BY created_at DESC,rowid DESC LIMIT 30
		)
		SELECT data FROM (SELECT * FROM history UNION ALL SELECT * FROM reactions)
		ORDER BY created_at,rowid`, p.ID, p.ID)
		if err != nil {
			return nil, err
		}
		encoded, err := json.Marshal(messages)
		if err != nil {
			return nil, err
		}
		return &WatchPartySnapshot{Found: true, MemberOwner: owners, Comparison: encoded, Payload: encoded}, nil

	default:
		return nil, InputError("Unknown function.")
	}
}

func (s *Store) partyRead(ctx context.Context, subject, name string, a partyArgs) (any, error) {
	p, err := lookupParty(ctx, s.DB, a.Code)
	if errors.Is(err, sql.ErrNoRows) {
		if name == "preview" || name == "state" {
			return nil, nil
		}
		return nil, errPartyMissing
	}
	if err != nil {
		return nil, err
	}
	if name == "preview" {
		var n, qn int
		if err := s.DB.QueryRowContext(ctx, "SELECT count(*) FROM watch_party_members WHERE party_id=?", p.ID).Scan(&n); err != nil {
			return nil, err
		}
		if err := s.DB.QueryRowContext(ctx, "SELECT count(*) FROM watch_party_queue WHERE party_id=?", p.ID).Scan(&qn); err != nil {
			return nil, err
		}
		result := map[string]any{"code": p.Code, "name": p.Name, "title": p.Title, "hostName": p.HostName, "memberCount": n, "queueCount": qn, "status": p.Status}
		if p.Service != nil {
			result["service"] = *p.Service
		}
		if p.PosterURL != nil {
			result["posterUrl"] = *p.PosterURL
		}
		return result, nil
	}
	_, err = ownedMember(ctx, s.DB, p, subject, a.PeerID)
	if name == "state" && errors.Is(err, errPartyMembership) {
		return nil, nil
	}
	if err != nil {
		return nil, err
	}
	now := nowMS()
	switch name {
	case "state":
		members, err := collect(ctx, s.DB, document[Member], "SELECT data FROM watch_party_members WHERE party_id=? ORDER BY rowid", p.ID)
		if err != nil {
			return nil, err
		}
		if a.ExcludeQueue != nil && *a.ExcludeQueue {
			return map[string]any{"party": p, "members": members, "serverNow": now}, nil
		}
		var queue []QueueItem
		if p.WatchlistID != nil && *p.WatchlistID != "" {
			queue, err = loadWatchlistToWatchAsQueueTx(ctx, s.DB, *p.WatchlistID)
		} else {
			queue, err = loadQueue(ctx, s.DB, p.ID)
		}
		if err != nil {
			return nil, err
		}
		return map[string]any{"party": p, "members": members, "queue": queue, "serverNow": now}, nil
	case "messages":
		return collect(ctx, s.DB, document[Message], `WITH history AS (
		 SELECT rowid,created_at,data FROM watch_party_messages
		 WHERE party_id=? AND json_extract(data,'$.kind') IN ('chat','system')
		 ORDER BY created_at DESC,rowid DESC LIMIT 100
		), reactions AS (
		 SELECT rowid,created_at,data FROM watch_party_messages
		 WHERE party_id=? AND json_extract(data,'$.kind')='reaction'
		 ORDER BY created_at DESC,rowid DESC LIMIT 30
		)
		SELECT data FROM (SELECT * FROM history UNION ALL SELECT * FROM reactions)
		ORDER BY created_at,rowid`, p.ID, p.ID)
	}
	return nil, nil
}

type recentActions []string

func (actions recentActions) contains(id *string) bool {
	return id != nil && slices.Contains(actions, *id)
}

func (actions *recentActions) remember(id *string) {
	if id == nil {
		return
	}
	if len(*actions) == maxRecentActions {
		copy(*actions, (*actions)[1:])
		(*actions)[maxRecentActions-1] = *id
		return
	}
	*actions = append(*actions, *id)
}

type playbackAction struct {
	id                      string
	StateVersion, UpdatedAt int64
}

type recentPlaybackActions struct {
	entries []playbackAction
	next    int
}

func (actions *recentPlaybackActions) lookup(id *string) (playbackAction, bool) {
	if id != nil {
		for _, entry := range actions.entries {
			if entry.id == *id {
				return entry, true
			}
		}
	}
	return playbackAction{}, false
}

func (actions *recentPlaybackActions) remember(id *string, party Party) {
	if id == nil {
		return
	}
	entry := playbackAction{id: *id, StateVersion: party.StateVersion, UpdatedAt: party.UpdatedAt}
	if len(actions.entries) < maxRecentActions {
		actions.entries = append(actions.entries, entry)
		return
	}
	actions.entries[actions.next] = entry
	actions.next = (actions.next + 1) % maxRecentActions
}

type signalMember struct {
	subject         string
	voiceJoined     bool
	signalActionIDs recentActions

	// These fields are only accessed while holding the per-party lock.
	playbackActions  recentPlaybackActions
	messageActionIDs recentActions
	lastSeq          *int64
	lastReaction     time.Time
	lastVoiceGen     int64
}

type signalParty struct {
	mu      sync.Mutex
	active  bool
	removed bool
	members map[string]*signalMember
	signals map[string][]Signal

	// Protected by the per-party lock.
	mediaStateVersion int64
}

func (s *Store) partySignalAccess(code string) *signalParty {
	s.signalMu.RLock()
	defer s.signalMu.RUnlock()
	return s.signalAccess[code]
}

func (s *Store) loadSignalAccess(ctx context.Context) error {
	rows, err := s.DB.QueryContext(ctx, `SELECT p.code,p.status,m.data FROM watch_parties p
		LEFT JOIN watch_party_members m ON m.party_id=p.id`)
	if err != nil {
		return err
	}
	defer rows.Close()
	for rows.Next() {
		var code, status string
		var data []byte
		if err := rows.Scan(&code, &status, &data); err != nil {
			return err
		}
		party := s.signalAccess[code]
		if party == nil {
			party = &signalParty{active: status == "active", members: make(map[string]*signalMember)}
			s.signalAccess[code] = party
		}
		if data != nil {
			var member Member
			if err := json.Unmarshal(data, &member); err != nil {
				return err
			}
			party.members[member.PeerID] = &signalMember{subject: member.Subject, voiceJoined: member.VoiceJoined}
		}
	}
	return rows.Err()
}

func (s *Store) signalCall(subject, name string, a partyArgs) (any, error) {
	if err := validatePeer(a.PeerID); err != nil {
		return nil, err
	}
	var ids map[string]bool
	switch name {
	case "sendSignal":
		switch *a.Kind {
		case "offer", "answer", "ice", "bye":
		default:
			return nil, InputError("Invalid signal kind.")
		}
		if textLength(a.Payload) > 32_768 {
			return nil, InputError("Signal payload is too long.")
		}
		if err := validatePeer(a.ToPeerID); err != nil {
			return nil, err
		}
	case "ackSignals":
		ids = make(map[string]bool, len(a.SignalIDs))
		for _, id := range a.SignalIDs {
			ids[id] = true
		}
	}
	party := s.partySignalAccess(a.Code)
	if party == nil {
		return nil, errPartyMissing
	}
	var topic string
	party.mu.Lock()
	defer func() {
		party.mu.Unlock()
		if topic != "" {
			s.publish(topic)
		}
	}()
	if party.removed {
		return nil, errPartyMissing
	}
	member := party.members[a.PeerID]
	if member == nil || member.subject != subject {
		return nil, errPartyMembership
	}
	now := nowMS()
	cutoff := now - signalTimeout.Milliseconds()
	switch name {
	case "signals":
		result := make([]Signal, 0)
		for _, signal := range party.signals[a.PeerID] {
			if signal.CreatedAt > cutoff {
				result = append(result, signal)
				if len(result) == 100 {
					break
				}
			}
		}
		return result, nil
	case "sendSignal":
		if member.signalActionIDs.contains(a.ActionID) {
			return nil, nil
		}
		if !party.active {
			return nil, errPartyInactive
		}
		to := party.members[a.ToPeerID]
		if to == nil {
			return nil, InputError("The signal recipient is no longer in the watch party.")
		}
		kind := *a.Kind
		if kind != "bye" && (!member.voiceJoined || !to.voiceJoined) {
			return nil, InputError("Both peers must join voice before exchanging signals.")
		}
		party.removeSignals(a.ToPeerID, func(signal Signal) bool { return signal.CreatedAt <= cutoff })
		queue := party.signals[a.ToPeerID]
		if len(queue) >= maxPendingSignals {
			oldestICE := slices.IndexFunc(queue, func(signal Signal) bool { return signal.Kind == "ice" })
			if oldestICE < 0 {
				if kind == "ice" {
					return nil, nil
				}
				return nil, InputError("The signal recipient's queue is full.")
			}
			queue = slices.Delete(queue, oldestICE, oldestICE+1)
		}
		if party.signals == nil {
			party.signals = make(map[string][]Signal)
		}
		party.signals[a.ToPeerID] = append(queue, Signal{newID(), a.PeerID, a.ToPeerID, kind, a.Payload, now})
		member.signalActionIDs.remember(a.ActionID)
		topic = signalTopic(a.Code, a.ToPeerID)
	case "ackSignals":
		if party.removeSignals(a.PeerID, func(signal Signal) bool { return ids[signal.ID] }) {
			topic = signalTopic(a.Code, a.PeerID)
		}
	}
	return nil, nil
}

// Signal queue helpers require the signaling room lock.
func (p *signalParty) removeSignals(peerID string, remove func(Signal) bool) bool {
	old := p.signals[peerID]
	if len(old) == 0 {
		return false
	}
	kept := slices.DeleteFunc(old, remove)
	if len(kept) == 0 {
		delete(p.signals, peerID)
		if len(p.signals) == 0 {
			p.signals = nil
		}
	} else {
		p.signals[peerID] = kept
	}
	return len(kept) != len(old)
}

func (p *signalParty) clearPeerSignals(code, peerID string, keepBye bool) []string {
	var topics []string
	for recipient := range p.signals {
		if p.removeSignals(recipient, func(signal Signal) bool {
			return recipient == peerID || (signal.FromPeerID == peerID && (!keepBye || signal.Kind != "bye"))
		}) {
			topics = append(topics, signalTopic(code, recipient))
		}
	}
	return topics
}

func (s *Store) partyMutation(ctx context.Context, subject, name string, a partyArgs) (any, error) {
	var p Party
	var result any
	var topics, signalTopics, notifySubjects, notifyWatchlistSubjects []string
	var voiceMember *Member
	var party *signalParty
	var peer *signalMember
	var appliedPlayback, mediaChanged, sentMessage, sentReaction, clearVoice, committed, publishWatchlistChanges bool
	var receivedAt time.Time
	unlock := s.lockParty(a.Code)
	defer func() {
		unlock()
		if committed {
			for _, topic := range topics {
				s.publish(partyTopic(topic, p.Code))
			}
			s.publish(signalTopics...)
			s.publishMyRooms(notifySubjects)
			if publishWatchlistChanges && p.WatchlistID != nil && *p.WatchlistID != "" {
				s.publish(watchlistTopic("changes", *p.WatchlistID))
			}
			s.publishWatchlistList(notifyWatchlistSubjects)
		}
	}()
	err := s.transaction(ctx, func(tx *sql.Tx) error {
		receivedAt = time.Now()
		now := receivedAt.UnixMilli()
		var err error
		p, err = lookupParty(ctx, tx, a.Code)
		if errors.Is(err, sql.ErrNoRows) {
			if name == "join" {
				return errPartyInactive
			}
			return errPartyMissing
		}
		if err != nil {
			return err
		}
		party = s.partySignalAccess(p.Code)

		switch name {
		case "forgetRoom":
			if _, err := tx.ExecContext(ctx, "DELETE FROM watch_party_saved_rooms WHERE subject=? AND party_id=?", subject, p.ID); err != nil {
				return err
			}
			notifySubjects = []string{subject}
			return nil

		case "deleteRoom":
			if p.Status != "active" {
				if _, err := tx.ExecContext(ctx, "DELETE FROM watch_party_saved_rooms WHERE subject=? AND party_id=?", subject, p.ID); err != nil {
					return err
				}
				notifySubjects = []string{subject}
				return nil
			}
			isAllowed := p.CreatorSubject == subject || p.HostSubject == subject
			if !isAllowed && p.CreatorSubject == "" {
				isAllowed, err = isSavedMember(ctx, tx, p.ID, subject)
				if err != nil {
					return err
				}
			}
			if !isAllowed {
				return InputError("Only the room creator or host can delete this room.")
			}
			notifySubjects, err = savedRoomSubjects(ctx, tx, p.ID)
			if err != nil {
				return err
			}
			notifySubjects = append(notifySubjects, subject)
			p.end(now)
			if err := saveParty(ctx, tx, p); err != nil {
				return err
			}
			if _, err := tx.ExecContext(ctx, "DELETE FROM watch_party_saved_rooms WHERE party_id=?", p.ID); err != nil {
				return err
			}
			displayName := lookupUserDisplayName(ctx, tx, subject)
			if err := addMessage(ctx, tx, p.ID, Author{Subject: subject, DisplayName: displayName, Platform: "web"}, "system", displayName+" deleted the room.", now); err != nil {
				return err
			}
			topics = []string{"preview", "state", "messages"}
			return nil

		case "addToQueue":
			if p.Status != "active" {
				return errPartyInactive
			}
			var author Author
			var activePeerID string
			if strings.TrimSpace(a.PeerID) != "" {
				m, err := ownedMember(ctx, tx, p, subject, a.PeerID)
				if err != nil {
					return err
				}
				author = m.Author
				activePeerID = m.PeerID
			} else {
				saved, err := isSavedMember(ctx, tx, p.ID, subject)
				if err != nil {
					return err
				}
				if !saved {
					return errPartyMembership
				}
				author = Author{Subject: subject, DisplayName: lookupUserDisplayName(ctx, tx, subject), Platform: "web"}
			}
			title, err := bounded(*a.Title, "title", 300)
			if err != nil {
				return err
			}
			mediaURL, err := validateURL(*a.MediaURL, "media URL")
			if err != nil {
				return err
			}
			var service *string
			if a.Service != nil && strings.TrimSpace(*a.Service) != "" {
				v, err := bounded(*a.Service, "service", 64)
				if err != nil {
					return err
				}
				service = &v
			}
			var posterURL *string
			if a.PosterURL != nil && strings.TrimSpace(*a.PosterURL) != "" {
				v, err := validateURL(*a.PosterURL, "poster URL")
				if err != nil {
					return err
				}
				posterURL = &v
			}
			item := QueueItem{
				ID:             newID(),
				Title:          title,
				MediaURL:       mediaURL,
				Service:        service,
				PosterURL:      posterURL,
				AddedBySubject: subject,
				AddedByName:    author.DisplayName,
				AddedAt:        now,
			}
			if p.WatchlistID != nil && *p.WatchlistID != "" {
				var maxPos sql.NullFloat64
				_ = tx.QueryRowContext(ctx,
					"SELECT max(position) FROM watchlist_items WHERE watchlist_id=? AND deleted=0 AND status='to_watch'",
					*p.WatchlistID).Scan(&maxPos)
				pos := watchlistPositionStep
				if maxPos.Valid {
					pos = maxPos.Float64 + watchlistPositionStep
				}
				var seq int64
				if err := tx.QueryRowContext(ctx, "SELECT seq FROM watchlists WHERE id=?", *p.WatchlistID).Scan(&seq); err != nil {
					return err
				}
				seq++
				if _, err := tx.ExecContext(ctx, `INSERT INTO watchlist_items(
					id,watchlist_id,position,status,title,media_url,canonical_url,service,poster_url,
					added_by_subject,added_by_name,added_at,updated_at,seq,deleted)
					VALUES(?,?,?,'to_watch',?,?,?,?,?,?,?,?,?,?,0)`,
					item.ID, *p.WatchlistID, pos, item.Title, item.MediaURL, canonicalizeMediaURL(item.MediaURL),
					item.Service, item.PosterURL, item.AddedBySubject, item.AddedByName, now, now, seq); err != nil {
					return err
				}
				if _, err := tx.ExecContext(ctx,
					"UPDATE watchlists SET seq=?, to_watch_count=to_watch_count+1, updated_at=? WHERE id=?",
					seq, now, *p.WatchlistID); err != nil {
					return err
				}
				publishWatchlistChanges = true
				notifyWatchlistSubjects, _ = watchlistMemberSubjects(ctx, tx, *p.WatchlistID)
			} else {
				if err := appendQueueItem(ctx, tx, p.ID, item); err != nil {
					return err
				}
			}
			playNow := a.PlayNow != nil && *a.PlayNow
			if p.MediaURL == "" || playNow {
				p.applyQueueItem(item, playNow, now, subject, activePeerID)
				if err := saveParty(ctx, tx, p); err != nil {
					return err
				}
				mediaChanged = true
			}
			if err := addMessage(ctx, tx, p.ID, author, "system", author.DisplayName+" added "+title+" to the queue.", now); err != nil {
				return err
			}
			notifySubjects, _ = savedRoomSubjects(ctx, tx, p.ID)
			result = item
			topics = []string{"state", "preview", "messages"}
			return nil

		case "join":
			if p.Status != "active" {
				return errPartyInactive
			}
			author, err := a.author(subject)
			if err != nil {
				return err
			}
			existing, err := memberByPeer(ctx, tx, p.ID, a.PeerID)
			switch {
			case err == nil:
				if existing.Subject != subject {
					return InputError("That peer ID is already in use.")
				}
				clearVoice = existing.VoiceJoined
				existing.Author, existing.VoiceJoined, existing.VoiceMuted, existing.LastSeenAt = author, false, false, now
				if err := saveMember(ctx, tx, existing); err != nil {
					return err
				}
				voiceMember = &existing
				if existing.Role == "host" {
					p.HostName = author.DisplayName
					if err := saveParty(ctx, tx, p); err != nil {
						return err
					}
				}
			case errors.Is(err, sql.ErrNoRows):
				m := Member{ID: newID(), PeerID: a.PeerID, Author: author, Role: "participant", LastSeenAt: now}
				if _, err := firstMember(ctx, tx, p.ID); errors.Is(err, sql.ErrNoRows) {
					m.Role = "host"
					p.setHost(m)
					if err := saveParty(ctx, tx, p); err != nil {
						return err
					}
				} else if err != nil {
					return err
				}
				if err := insertMember(ctx, tx, p.ID, m); err != nil {
					return err
				}
				voiceMember = &m
				if err := addMessage(ctx, tx, p.ID, author, "system", author.DisplayName+" joined the room.", now); err != nil {
					return err
				}
			default:
				return err
			}
			if err := upsertSavedRoom(ctx, tx, subject, p.ID, now); err != nil {
				return err
			}
			if p.WatchlistID != nil && *p.WatchlistID != "" {
				notifyWatchlistSubjects, _ = watchlistMemberSubjects(ctx, tx, *p.WatchlistID)
			}
			notifySubjects, _ = savedRoomSubjects(ctx, tx, p.ID)
			notifySubjects = append(notifySubjects, subject)
			result = joinedParty(p, a.PeerID)
			topics = []string{"preview", "state", "messages"}
			return nil
		}

		m, err := ownedMember(ctx, tx, p, subject, a.PeerID)
		if err != nil {
			return err
		}
		if name == "syncPlayback" || name == "sendMessage" || name == "setVoiceState" {
			party.mu.Lock()
			peer = party.members[m.PeerID]
			party.mu.Unlock()
		}
		switch name {
		case "syncPlayback":
			if rec, ok := peer.playbackActions.lookup(a.ActionID); ok {
				result = map[string]any{"stateVersion": rec.StateVersion, "updatedAt": rec.UpdatedAt, "applied": true, "duplicate": true}
				return nil
			}
		case "sendMessage":
			if peer.messageActionIDs.contains(a.ActionID) {
				return nil
			}
		case "setVoiceState":
			if a.VoiceGen != nil && *a.VoiceGen < peer.lastVoiceGen {
				return nil
			}
		}
		if name != "leave" && name != "heartbeat" && p.Status != "active" {
			return errPartyInactive
		}
		if name == "end" && m.Role != "host" {
			return InputError("Only the host can do this.")
		}
		switch name {
		case "leave":
			if _, err := tx.ExecContext(ctx, "DELETE FROM watch_party_members WHERE id=?", m.ID); err != nil {
				return err
			}
			if p.Status == "active" {
				next, err := firstMember(ctx, tx, p.ID)
				switch {
				case errors.Is(err, sql.ErrNoRows):
					// Persistent room: pause playback when everyone leaves, but keep the room active!
					if p.IsPlaying {
						p.pauseAt(now)
						if err := saveParty(ctx, tx, p); err != nil {
							return err
						}
					}
				case err != nil:
					return err
				default:
					if m.Role == "host" {
						if err := promote(ctx, tx, &p, next); err != nil {
							return err
						}
						if err := saveParty(ctx, tx, p); err != nil {
							return err
						}
					}
				}
			}
			notifySubjects, _ = savedRoomSubjects(ctx, tx, p.ID)
			if p.WatchlistID != nil && *p.WatchlistID != "" {
				notifyWatchlistSubjects, _ = watchlistMemberSubjects(ctx, tx, *p.WatchlistID)
			}
			topics = []string{"preview", "state", "messages"}
		case "end":
			notifySubjects, _ = savedRoomSubjects(ctx, tx, p.ID)
			p.end(now)
			if err := saveParty(ctx, tx, p); err != nil {
				return err
			}
			if _, err := tx.ExecContext(ctx, "DELETE FROM watch_party_saved_rooms WHERE party_id=?", p.ID); err != nil {
				return err
			}
			if err := addMessage(ctx, tx, p.ID, m.Author, "system", m.DisplayName+" ended the watch party.", now); err != nil {
				return err
			}
			topics = []string{"preview", "state", "messages"}
		case "renameRoom":
			newName, err := bounded(*a.Name, "room name", 100)
			if err != nil {
				return err
			}
			p.Name = newName
			if err := saveParty(ctx, tx, p); err != nil {
				return err
			}
			if err := addMessage(ctx, tx, p.ID, m.Author, "system", m.DisplayName+" renamed the room to "+newName+".", now); err != nil {
				return err
			}
			notifySubjects, _ = savedRoomSubjects(ctx, tx, p.ID)
			topics = []string{"preview", "state", "messages"}
		case "playQueueItem":
			var item QueueItem
			if p.WatchlistID != nil && *p.WatchlistID != "" {
				wlItem, err := scanWatchlistItem(tx.QueryRowContext(ctx,
					`SELECT `+selectWatchlistItemCols+` FROM watchlist_items WHERE id=? AND watchlist_id=? AND deleted=0`,
					*a.ItemID, *p.WatchlistID))
				if errors.Is(err, sql.ErrNoRows) {
					return InputError("Queue item not found.")
				}
				if err != nil {
					return err
				}
				item = wlItem.toQueueItem()
			} else {
				var err error
				item, err = document[QueueItem](tx.QueryRowContext(ctx,
					"SELECT data FROM watch_party_queue WHERE id=? AND party_id=?", *a.ItemID, p.ID))
				if errors.Is(err, sql.ErrNoRows) {
					return InputError("Queue item not found.")
				}
				if err != nil {
					return err
				}
			}
			p.applyQueueItem(item, true, now, subject, m.PeerID)
			if err := saveParty(ctx, tx, p); err != nil {
				return err
			}
			if err := addMessage(ctx, tx, p.ID, m.Author, "system", m.DisplayName+" started "+item.Title+".", now); err != nil {
				return err
			}
			mediaChanged = true
			notifySubjects, _ = savedRoomSubjects(ctx, tx, p.ID)
			if p.WatchlistID != nil && *p.WatchlistID != "" {
				notifyWatchlistSubjects, _ = watchlistMemberSubjects(ctx, tx, *p.WatchlistID)
			}
			result = playbackResult(p, true)
			topics = []string{"preview", "state", "messages"}
		case "removeFromQueue":
			if p.WatchlistID != nil && *p.WatchlistID != "" {
				var status string
				err := tx.QueryRowContext(ctx,
					"SELECT status FROM watchlist_items WHERE id=? AND watchlist_id=? AND deleted=0",
					*a.ItemID, *p.WatchlistID).Scan(&status)
				if errors.Is(err, sql.ErrNoRows) {
					return nil
				}
				if err != nil {
					return err
				}
				var seq int64
				if err := tx.QueryRowContext(ctx, "SELECT seq FROM watchlists WHERE id=?", *p.WatchlistID).Scan(&seq); err != nil {
					return err
				}
				seq++
				if _, err := tx.ExecContext(ctx, "UPDATE watchlist_items SET deleted=1, updated_at=?, seq=? WHERE id=?", now, seq, *a.ItemID); err != nil {
					return err
				}
				dTW, dW := 0, 0
				if status == "to_watch" {
					dTW = -1
				} else {
					dW = -1
				}
				if _, err := tx.ExecContext(ctx,
					"UPDATE watchlists SET seq=?, to_watch_count=max(0, to_watch_count+?), watched_count=max(0, watched_count+?), updated_at=? WHERE id=?",
					seq, dTW, dW, now, *p.WatchlistID); err != nil {
					return err
				}
				publishWatchlistChanges = true
				notifyWatchlistSubjects, _ = watchlistMemberSubjects(ctx, tx, *p.WatchlistID)
			} else {
				res, err := tx.ExecContext(ctx, "DELETE FROM watch_party_queue WHERE id=? AND party_id=?", *a.ItemID, p.ID)
				if err != nil {
					return err
				}
				if n, _ := res.RowsAffected(); n == 0 {
					return nil
				}
			}
			if p.CurrentQueueItemID != nil && *p.CurrentQueueItemID == *a.ItemID {
				p.CurrentQueueItemID = nil
				if err := saveParty(ctx, tx, p); err != nil {
					return err
				}
			}
			notifySubjects, _ = savedRoomSubjects(ctx, tx, p.ID)
			topics = []string{"preview", "state"}
		case "reorderQueue":
			queue, err := loadQueue(ctx, tx, p.ID)
			if err != nil {
				return err
			}
			order := make([]string, 0, len(queue))
			seen := make(map[string]bool, len(queue))
			present := make(map[string]bool, len(queue))
			for _, item := range queue {
				present[item.ID] = true
			}
			for _, id := range a.ItemIDs {
				if present[id] && !seen[id] {
					seen[id] = true
					order = append(order, id)
				}
			}
			for _, item := range queue {
				if !seen[item.ID] {
					order = append(order, item.ID)
				}
			}
			for idx, id := range order {
				if _, err := tx.ExecContext(ctx, "UPDATE watch_party_queue SET position=? WHERE id=? AND party_id=?", idx, id, p.ID); err != nil {
					return err
				}
			}
			topics = []string{"state"}
		case "advanceQueue":
			if a.FromItemID != nil {
				if p.CurrentQueueItemID == nil || *p.CurrentQueueItemID != *a.FromItemID {
					result = map[string]any{"advanced": false}
					return nil
				}
			}
			if p.WatchlistID != nil && *p.WatchlistID != "" {
				if p.CurrentQueueItemID != nil && *p.CurrentQueueItemID != "" {
					if marked, err := markWatchlistItemWatchedTx(ctx, tx, *p.WatchlistID, *p.CurrentQueueItemID, now); err == nil && marked {
						publishWatchlistChanges = true
					}
				}
				queue, err := loadWatchlistToWatchAsQueueTx(ctx, tx, *p.WatchlistID)
				if err != nil {
					return err
				}
				notifyWatchlistSubjects, _ = watchlistMemberSubjects(ctx, tx, *p.WatchlistID)
				if len(queue) > 0 {
					next := queue[0]
					p.applyQueueItem(next, true, now, subject, m.PeerID)
					if err := saveParty(ctx, tx, p); err != nil {
						return err
					}
					if err := addMessage(ctx, tx, p.ID, m.Author, "system", "Up next: "+next.Title, now); err != nil {
						return err
					}
					mediaChanged = true
					notifySubjects, _ = savedRoomSubjects(ctx, tx, p.ID)
					result = map[string]any{"advanced": true, "nextItem": next}
					topics = []string{"preview", "state", "messages"}
				} else {
					p.CurrentQueueItemID = nil
					if p.IsPlaying {
						p.pauseAt(now)
					}
					if err := saveParty(ctx, tx, p); err != nil {
						return err
					}
					topics = []string{"state"}
					result = map[string]any{"advanced": false}
				}
				return nil
			}
			queue, err := loadQueue(ctx, tx, p.ID)
			if err != nil {
				return err
			}
			idx := -1
			if p.CurrentQueueItemID != nil {
				for i, item := range queue {
					if item.ID == *p.CurrentQueueItemID {
						idx = i
						break
					}
				}
			}
			if idx >= 0 && idx+1 < len(queue) {
				next := queue[idx+1]
				p.applyQueueItem(next, true, now, subject, m.PeerID)
				if err := saveParty(ctx, tx, p); err != nil {
					return err
				}
				if err := addMessage(ctx, tx, p.ID, m.Author, "system", "Up next: "+next.Title, now); err != nil {
					return err
				}
				mediaChanged = true
				notifySubjects, _ = savedRoomSubjects(ctx, tx, p.ID)
				result = map[string]any{"advanced": true, "nextItem": next}
				topics = []string{"preview", "state", "messages"}
			} else {
				if p.IsPlaying {
					p.pauseAt(now)
					if err := saveParty(ctx, tx, p); err != nil {
						return err
					}
					topics = []string{"state"}
				}
				result = map[string]any{"advanced": false}
			}
		case "syncPlayback":
			if a.ClientSeq != nil && peer.lastSeq != nil && *a.ClientSeq < *peer.lastSeq {
				result = playbackResult(p, false)
				return nil
			}
			if a.BaseVersion != nil {
				base := *a.BaseVersion
				if base < float64(party.mediaStateVersion) ||
					(base < float64(p.StateVersion) && p.UpdatedByPeerID != m.PeerID) {
					result = playbackResult(p, false)
					return nil
				}
			}
			if *a.PositionSec < 0 {
				return InputError("Invalid playback position.")
			}
			if a.PlaybackRate != nil {
				if *a.PlaybackRate < 0.25 || *a.PlaybackRate > 4 {
					return InputError("Invalid playback rate.")
				}
				p.PlaybackRate = *a.PlaybackRate
			}
			priorTitle, priorURL := p.Title, p.MediaURL
			if err := mediaPatch(&p, a); err != nil {
				return err
			}
			mediaChanged = p.Title != priorTitle || p.MediaURL != priorURL
			if mediaChanged && p.MediaURL != "" {
				queue, err := loadQueue(ctx, tx, p.ID)
				if err != nil {
					return err
				}
				matchedID := ""
				for _, item := range queue {
					if item.MediaURL == p.MediaURL {
						matchedID = item.ID
						break
					}
				}
				if matchedID != "" {
					p.CurrentQueueItemID = &matchedID
				} else {
					item := QueueItem{
						ID:             newID(),
						Title:          p.Title,
						MediaURL:       p.MediaURL,
						Service:        p.Service,
						PosterURL:      p.PosterURL,
						AddedBySubject: subject,
						AddedByName:    m.DisplayName,
						AddedAt:        now,
					}
					if err := appendQueueItem(ctx, tx, p.ID, item); err == nil {
						id := item.ID
						p.CurrentQueueItemID = &id
					}
				}
				notifySubjects, _ = savedRoomSubjects(ctx, tx, p.ID)
			}
			updatedAt := now
			if a.ClientUpdatedAt != nil {
				updatedAt = min(max(*a.ClientUpdatedAt, now-1500), now+250)
			}
			p.IsPlaying, p.PositionSec, p.UpdatedAt, p.UpdatedBy, p.UpdatedByPeerID = *a.IsPlaying, *a.PositionSec, updatedAt, subject, m.PeerID
			p.StateVersion++
			m.ReportedPositionSec, m.ReportedPlaying, m.LastSeenAt = a.PositionSec, a.IsPlaying, now
			if err := saveParty(ctx, tx, p); err != nil {
				return err
			}
			if err := saveMember(ctx, tx, m); err != nil {
				return err
			}
			appliedPlayback = true
			result = playbackResult(p, true)
			topics = []string{"state"}
			if a.Title != nil || a.MediaURL != nil || a.Service != nil || a.PosterURL != nil {
				topics = append(topics, "preview")
			}
		case "heartbeat":
			changed := false
			if a.ReportedPositionSec != nil {
				if *a.ReportedPositionSec < 0 {
					return InputError("Invalid playback position.")
				}
				changed = m.ReportedPositionSec == nil || math.Abs(*m.ReportedPositionSec-*a.ReportedPositionSec) > 0.5
				m.ReportedPositionSec = a.ReportedPositionSec
			}
			if a.ReportedPlaying != nil {
				changed = changed || m.ReportedPlaying == nil || *m.ReportedPlaying != *a.ReportedPlaying
				m.ReportedPlaying = a.ReportedPlaying
			}
			m.LastSeenAt = now
			if err := saveMember(ctx, tx, m); err != nil {
				return err
			}
			if changed {
				topics = []string{"state"}
			}
		case "sendMessage":
			kind := "chat"
			if a.Kind != nil {
				kind = *a.Kind
			}
			if kind != "chat" && kind != "reaction" {
				return InputError("Invalid message kind.")
			}
			body, err := bounded(a.Body, "message", 500)
			if err != nil {
				return err
			}
			if kind == "reaction" {
				if utf8.RuneCountInString(body) > 16 {
					return InputError("Invalid reaction.")
				}
				if receivedAt.Sub(peer.lastReaction) < reactionInterval {
					return InputError("You're sending reactions too quickly.")
				}
				sentReaction = true
			}
			if err := addMessage(ctx, tx, p.ID, m.Author, kind, body, now); err != nil {
				return err
			}
			sentMessage = true
			topics = []string{"messages"}
		case "setVoiceState":
			if a.MuteOnly != nil && *a.MuteOnly {
				if !m.VoiceJoined {
					return nil
				}
			} else {
				clearVoice = !a.VoiceJoined
				m.VoiceJoined = a.VoiceJoined
			}
			m.VoiceMuted, m.LastSeenAt = a.VoiceMuted, now
			if err := saveMember(ctx, tx, m); err != nil {
				return err
			}
			voiceMember = &m
			topics = []string{"state"}
		}
		return nil
	})
	if err != nil {
		return nil, err
	}
	committed = true
	if mediaChanged && party != nil {
		party.mediaStateVersion = p.StateVersion
	}
	if appliedPlayback {
		peer.playbackActions.remember(a.ActionID, p)
		if a.ClientSeq != nil {
			peer.lastSeq = a.ClientSeq
		}
	}
	if sentMessage {
		peer.messageActionIDs.remember(a.ActionID)
	}
	if sentReaction {
		peer.lastReaction = receivedAt
	}
	if name == "setVoiceState" && a.VoiceGen != nil && *a.VoiceGen > peer.lastVoiceGen {
		peer.lastVoiceGen = *a.VoiceGen
	}
	switch name {
	case "join", "leave", "end", "deleteRoom", "setVoiceState":
		if name == "setVoiceState" && voiceMember == nil {
			break
		}
		if party == nil {
			break
		}
		party.mu.Lock()
		party.active = p.Status == "active"
		if voiceMember != nil {
			member := party.members[voiceMember.PeerID]
			if member == nil {
				member = &signalMember{subject: voiceMember.Subject}
				party.members[voiceMember.PeerID] = member
				signalTopics = append(signalTopics, signalTopic(p.Code, voiceMember.PeerID))
			}
			member.voiceJoined = voiceMember.VoiceJoined
		}
		if name == "leave" {
			delete(party.members, a.PeerID)
		}
		if clearVoice || name == "leave" {
			signalTopics = append(signalTopics, party.clearPeerSignals(p.Code, a.PeerID, name != "leave")...)
		}
		if name == "leave" {
			topic := signalTopic(p.Code, a.PeerID)
			if !slices.Contains(signalTopics, topic) {
				signalTopics = append(signalTopics, topic)
			}
		}
		party.mu.Unlock()
	}
	return result, nil
}

func playbackResult(p Party, applied bool) any {
	return map[string]any{"stateVersion": p.StateVersion, "updatedAt": p.UpdatedAt, "applied": applied}
}

func (s *Store) PruneParties(ctx context.Context) error {
	now := nowMS()
	memberCutoff := now - memberTimeout.Milliseconds()
	dayCutoff := now - partyRetention.Milliseconds()
	codes, err := collect(ctx, s.DB, func(row scanner) (string, error) {
		var code string
		err := row.Scan(&code)
		return code, err
	}, `WITH stale AS (
		SELECT p.code FROM watch_party_members m JOIN watch_parties p ON p.id=m.party_id
		WHERE m.last_seen_at<? ORDER BY m.last_seen_at LIMIT 100
	), ended AS (
		SELECT code FROM watch_parties WHERE status='ended'
		AND coalesce(ended_at,updated_at)<? ORDER BY ended_at LIMIT 5
	)
	SELECT code FROM stale UNION SELECT code FROM ended`,
		memberCutoff, dayCutoff)
	s.pruneSignals(now - signalTimeout.Milliseconds())
	if err != nil {
		return err
	}
	var firstErr error
	for _, code := range codes {
		if ctx.Err() != nil {
			return ctx.Err()
		}
		if err := s.pruneParty(ctx, code, now, memberCutoff, dayCutoff); err != nil && firstErr == nil {
			firstErr = err
		}
	}
	return firstErr
}

func (s *Store) pruneSignals(cutoff int64) {
	s.signalMu.RLock()
	parties := maps.Clone(s.signalAccess)
	s.signalMu.RUnlock()
	for code, party := range parties {
		var topics []string
		party.mu.Lock()
		for peerID := range party.signals {
			if party.removeSignals(peerID, func(signal Signal) bool { return signal.CreatedAt <= cutoff }) {
				topics = append(topics, signalTopic(code, peerID))
			}
		}
		party.mu.Unlock()
		s.publish(topics...)
	}
}

func (s *Store) pruneParty(ctx context.Context, code string, now, memberCutoff, dayCutoff int64) error {
	unlock := s.lockParty(code)
	var p Party
	var changed, removed, messagesRemoved bool
	var departed []Member
	var signalTopics, notifySubjects, notifyWatchlistSubjects []string
	defer func() {
		unlock()
		if changed {
			s.publish(partyTopic("preview", code), partyTopic("state", code), partyTopic("messages", code))
			s.publish(signalTopics...)
			s.publishMyRooms(notifySubjects)
			s.publishWatchlistList(notifyWatchlistSubjects)
		}
	}()
	err := s.transaction(ctx, func(tx *sql.Tx) error {
		var err error
		p, err = lookupParty(ctx, tx, code)
		if errors.Is(err, sql.ErrNoRows) {
			return nil
		}
		if err != nil {
			return err
		}
		departed, err = collect(ctx, tx, document[Member],
			"DELETE FROM watch_party_members WHERE party_id=? AND last_seen_at<? RETURNING data", p.ID, memberCutoff)
		if err != nil {
			return err
		}
		if p.Status == "active" {
			if len(departed) == 0 {
				return nil
			}
			notifySubjects, _ = savedRoomSubjects(ctx, tx, p.ID)
			if p.WatchlistID != nil && *p.WatchlistID != "" {
				notifyWatchlistSubjects, _ = watchlistMemberSubjects(ctx, tx, *p.WatchlistID)
			}
			lostHost := slices.ContainsFunc(departed, func(m Member) bool { return m.Role == "host" })
			next, err := firstMember(ctx, tx, p.ID)
			switch {
			case errors.Is(err, sql.ErrNoRows):
				// Persistent room: pause playback when the last active member times out, never auto-end.
				if p.IsPlaying {
					p.pauseAt(now)
					return saveParty(ctx, tx, p)
				}
			case err != nil:
				return err
			case lostHost:
				if err := promote(ctx, tx, &p, next); err != nil {
					return err
				}
				return saveParty(ctx, tx, p)
			}
			return nil
		}
		endedAt := p.UpdatedAt
		if p.EndedAt != nil {
			endedAt = *p.EndedAt
		}
		if p.Status != "ended" || endedAt >= dayCutoff {
			return nil
		}
		members, err := collect(ctx, tx, document[Member], `DELETE FROM watch_party_members
			WHERE rowid IN (SELECT rowid FROM watch_party_members WHERE party_id=? ORDER BY rowid LIMIT 10)
			RETURNING data`, p.ID)
		if err != nil {
			return err
		}
		departed = append(departed, members...)
		result, err := tx.ExecContext(ctx, `DELETE FROM watch_party_messages
			WHERE rowid IN (SELECT rowid FROM watch_party_messages WHERE party_id=? ORDER BY rowid LIMIT 10)`, p.ID)
		if err != nil {
			return err
		}
		n, err := result.RowsAffected()
		if err != nil {
			return err
		}
		messagesRemoved = n > 0
		if len(members) < 10 && n < 10 {
			if _, err := tx.ExecContext(ctx, "DELETE FROM watch_parties WHERE id=?", p.ID); err != nil {
				return err
			}
			removed = true
		}
		return nil
	})
	if err != nil || p.ID == "" {
		return err
	}

	peers := make(map[string]bool, len(departed))
	for _, m := range departed {
		peers[m.PeerID] = true
		signalTopics = append(signalTopics, signalTopic(code, m.PeerID))
	}
	party := s.partySignalAccess(code)
	party.mu.Lock()
	changed = removed || messagesRemoved || len(peers) != 0 || party.active != (p.Status == "active")
	party.active = p.Status == "active"
	for peerID := range peers {
		delete(party.members, peerID)
	}
	for recipient := range party.signals {
		if party.removeSignals(recipient, func(signal Signal) bool {
			return removed || peers[recipient] || peers[signal.FromPeerID]
		}) && !peers[recipient] {
			signalTopics = append(signalTopics, signalTopic(code, recipient))
		}
	}
	party.removed = removed
	party.mu.Unlock()
	if removed {
		s.signalMu.Lock()
		delete(s.signalAccess, code)
		s.signalMu.Unlock()
	}
	return nil
}
