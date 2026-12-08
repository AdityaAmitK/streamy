package store

import (
	"context"
	"database/sql"
	"encoding/json"
	"errors"

	"streamy/backend/internal/auth"
)

type user struct {
	ID         string  `json:"_id"`
	CreatedAt  int64   `json:"_creationTime"`
	Subject    string  `json:"subject"`
	Email      *string `json:"email,omitempty"`
	Name       *string `json:"name,omitempty"`
	LastSeenAt int64   `json:"lastSeenAt"`
	SyncSeq    *int64  `json:"syncSeq,omitempty"`
}

const selectUser = "SELECT id, created_at, subject, email, name, last_seen_at, sync_seq FROM users WHERE subject=?"

func scanUser(row scanner) (*user, error) {
	var u user
	err := row.Scan(&u.ID, &u.CreatedAt, &u.Subject, &u.Email, &u.Name, &u.LastSeenAt, &u.SyncSeq)
	if errors.Is(err, sql.ErrNoRows) {
		return nil, nil
	}
	return &u, err
}

func (s *Store) users(ctx context.Context, id auth.Identity, fn string, raw json.RawMessage) (any, error) {
	switch fn {
	case "users:me":
		if err := Decode(raw, &struct{}{}); err != nil {
			return nil, err
		}
		return scanUser(s.DB.QueryRowContext(ctx, selectUser, id.Subject))
	case "users:store":
		var args struct{ Email, Name *string }
		if err := Decode(raw, &args); err != nil {
			return nil, err
		}
		if id.Email != "" {
			args.Email = &id.Email
		}
		if id.Name != "" {
			args.Name = &id.Name
		}
		now := nowMS()
		return scanUser(s.DB.QueryRowContext(ctx, `
		 INSERT INTO users(subject,id,created_at,email,name,last_seen_at) VALUES(?,?,?,?,?,?)
		 ON CONFLICT(subject) DO UPDATE SET email=excluded.email,name=excluded.name,last_seen_at=excluded.last_seen_at
		 RETURNING id,created_at,subject,email,name,last_seen_at,sync_seq`, id.Subject, newID(), now, args.Email, args.Name, now))
	default:
		return nil, InputError("Unknown function.")
	}
}

type syncItem struct {
	Type     string  `json:"type"`
	ItemID   string  `json:"itemId"`
	Data     string  `json:"data"`
	Deleted  bool    `json:"deleted"`
	Modified float64 `json:"modified"`
}

type change struct {
	syncItem
	Seq int64 `json:"seq"`
}

func (s *Store) syncItems(ctx context.Context, subject, fn string, raw json.RawMessage) (any, error) {
	switch fn {
	case "sync:changes":
		var args struct{ Since float64 }
		if err := Decode(raw, &args, "since"); err != nil {
			return nil, err
		}
		return collect(ctx, s.DB, func(row scanner) (change, error) {
			var c change
			err := row.Scan(&c.Type, &c.ItemID, &c.Data, &c.Deleted, &c.Modified, &c.Seq)
			return c, err
		}, `SELECT type,item_id,data,deleted,modified,seq FROM sync_items
		 WHERE subject=? AND seq>? ORDER BY seq LIMIT 200`, subject, args.Since)
	case "sync:push":
		var args struct{ Items []json.RawMessage }
		if err := Decode(raw, &args, "items"); err != nil {
			return nil, err
		}
		items := make([]syncItem, len(args.Items))
		for i, rawItem := range args.Items {
			if err := Decode(rawItem, &items[i], "type", "itemId", "data", "deleted", "modified"); err != nil {
				return nil, err
			}
		}
		changed := false
		err := s.transaction(ctx, func(tx *sql.Tx) error {
			now := nowMS()
			if _, err := tx.ExecContext(ctx, `INSERT INTO users(subject,id,created_at,last_seen_at,sync_seq)
			 VALUES(?,?,?,?,0) ON CONFLICT(subject) DO NOTHING`, subject, newID(), now, now); err != nil {
				return err
			}
			var seq int64
			if err := tx.QueryRowContext(ctx, "SELECT coalesce(sync_seq,0) FROM users WHERE subject=?", subject).Scan(&seq); err != nil {
				return err
			}
			for _, item := range items {
				if item.Deleted {
					item.Data = ""
				}
				var prior syncItem
				err := tx.QueryRowContext(ctx, `SELECT data,deleted,modified FROM sync_items
				 WHERE subject=? AND type=? AND item_id=?`, subject, item.Type, item.ItemID).Scan(&prior.Data, &prior.Deleted, &prior.Modified)
				if err != nil && !errors.Is(err, sql.ErrNoRows) {
					return err
				}
				if err == nil && (prior.Modified > item.Modified ||
					(prior.Modified == item.Modified && prior.Data == item.Data && prior.Deleted == item.Deleted)) {
					continue
				}
				seq++
				changed = true
				if _, err := tx.ExecContext(ctx, `INSERT INTO sync_items(subject,type,item_id,data,deleted,modified,seq)
				 VALUES(?,?,?,?,?,?,?) ON CONFLICT(subject,type,item_id) DO UPDATE SET data=excluded.data,
				 deleted=excluded.deleted,modified=excluded.modified,seq=excluded.seq`,
					subject, item.Type, item.ItemID, item.Data, item.Deleted, item.Modified, seq); err != nil {
					return err
				}
			}
			_, err := tx.ExecContext(ctx, "UPDATE users SET sync_seq=? WHERE subject=?", seq, subject)
			return err
		})
		if err == nil && changed {
			s.publish(accountTopic("sync:changes", subject))
		}
		return nil, err
	default:
		return nil, InputError("Unknown function.")
	}
}

type device struct {
	DeviceID string `json:"deviceId"`
	Name     string `json:"name"`
	Model    string `json:"model"`
	Platform string `json:"platform"`
	LastSeen int64  `json:"lastSeen"`
}

type playRequest struct {
	ID        string `json:"id"`
	Title     string `json:"title"`
	URL       string `json:"url"`
	CreatedAt int64  `json:"createdAt"`
}

func (s *Store) devicesAndPlay(ctx context.Context, subject, fn string, raw json.RawMessage) (any, error) {
	switch fn {
	case "devices:list":
		if err := Decode(raw, &struct{}{}); err != nil {
			return nil, err
		}
		return collect(ctx, s.DB, func(row scanner) (device, error) {
			var d device
			err := row.Scan(&d.DeviceID, &d.Name, &d.Model, &d.Platform, &d.LastSeen)
			return d, err
		}, `SELECT device_id,name,model,platform,last_seen FROM devices WHERE subject=? ORDER BY last_seen DESC`, subject)
	case "devices:register":
		var args struct {
			DeviceID, Name, Model, Platform                    string
			PushToken, PushService, PushEnvironment, PushTopic *string
		}
		if err := Decode(raw, &args, "deviceId", "name", "model", "platform"); err != nil {
			return nil, err
		}
		var prev string
		err := s.transaction(ctx, func(tx *sql.Tx) error {
			err := tx.QueryRowContext(ctx, "SELECT subject FROM devices WHERE device_id=?", args.DeviceID).Scan(&prev)
			if err != nil && !errors.Is(err, sql.ErrNoRows) {
				return err
			}
			if prev != "" && prev != subject {
				if _, err := tx.ExecContext(ctx, "DELETE FROM play_requests WHERE target_device_id=?", args.DeviceID); err != nil {
					return err
				}
			}
			_, err = tx.ExecContext(ctx, `INSERT INTO devices(device_id,subject,name,model,platform,last_seen,
			 push_token,push_service,push_environment,push_topic) VALUES(?,?,?,?,?,?,?,?,?,?)
			 ON CONFLICT(device_id) DO UPDATE SET subject=excluded.subject,name=excluded.name,model=excluded.model,
			 platform=excluded.platform,last_seen=excluded.last_seen,
			 push_token=coalesce(excluded.push_token,CASE WHEN devices.subject=excluded.subject THEN devices.push_token END),
			 push_service=coalesce(excluded.push_service,devices.push_service),
			 push_environment=coalesce(excluded.push_environment,devices.push_environment),
			 push_topic=coalesce(excluded.push_topic,devices.push_topic)`,
				args.DeviceID, subject, args.Name, args.Model, args.Platform, nowMS(), args.PushToken, args.PushService, args.PushEnvironment, args.PushTopic)
			return err
		})
		if err == nil {
			s.publish(accountTopic("devices:list", subject))
			if prev != "" && prev != subject {
				s.publish(accountTopic("devices:list", prev), accountTopic("play:pending", prev))
			}
		}
		return nil, err
	case "devices:remove":
		var args struct{ DeviceID string }
		if err := Decode(raw, &args, "deviceId"); err != nil {
			return nil, err
		}
		res, err := s.DB.ExecContext(ctx, "DELETE FROM devices WHERE device_id=? AND subject=?", args.DeviceID, subject)
		if err != nil {
			return nil, err
		}
		if n, _ := res.RowsAffected(); n > 0 {
			s.publish(accountTopic("devices:list", subject), accountTopic("play:pending", subject))
		}
		return nil, nil
	case "play:send":
		var args struct {
			TargetDeviceID, Title, URL string
			FromDeviceID               *string
		}
		if err := Decode(raw, &args, "targetDeviceId", "title", "url"); err != nil {
			return nil, err
		}
		id := newID()
		result, err := s.DB.ExecContext(ctx, `INSERT INTO play_requests(id,subject,target_device_id,from_device_id,title,url,created_at)
		 SELECT ?,subject,device_id,?,?,?,? FROM devices WHERE device_id=? AND subject=?`,
			id, args.FromDeviceID, args.Title, args.URL, nowMS(), args.TargetDeviceID, subject)
		if err != nil {
			return nil, err
		}
		if n, _ := result.RowsAffected(); n == 0 {
			return nil, InputError("That device is no longer signed in.")
		}
		s.publish(accountTopic("play:pending", subject))
		if s.Push != nil {
			s.Push()
		}
		return nil, nil
	case "play:pending":
		var args struct{ DeviceID string }
		if err := Decode(raw, &args, "deviceId"); err != nil {
			return nil, err
		}
		return collect(ctx, s.DB, func(row scanner) (playRequest, error) {
			var p playRequest
			err := row.Scan(&p.ID, &p.Title, &p.URL, &p.CreatedAt)
			return p, err
		}, `SELECT id,title,url,created_at FROM play_requests WHERE target_device_id=? AND subject=?
		  AND created_at>? ORDER BY created_at,rowid`, args.DeviceID, subject, nowMS()-playLifetime.Milliseconds())
	case "play:done":
		var args struct{ ID string }
		if err := Decode(raw, &args, "id"); err != nil {
			return nil, err
		}
		res, err := s.DB.ExecContext(ctx, "DELETE FROM play_requests WHERE id=? AND subject=?", args.ID, subject)
		if err != nil {
			return nil, err
		}
		if n, _ := res.RowsAffected(); n > 0 {
			s.publish(accountTopic("play:pending", subject))
		}
		return nil, nil
	default:
		return nil, InputError("Unknown function.")
	}
}

type PushTarget struct {
	DeviceID, Subject, Token, Service, Environment, Topic, FromName, Title, URL string
}

func (s *Store) PushTarget(ctx context.Context, id string) (PushTarget, error) {
	var p PushTarget
	err := s.DB.QueryRowContext(ctx, `
	 SELECT d.device_id,d.subject,coalesce(d.push_token,''),coalesce(d.push_service,''),coalesce(d.push_environment,''),
	 coalesce(d.push_topic,''),coalesce(f.name,''),p.title,p.url FROM play_requests p
	 JOIN devices d ON p.target_device_id=d.device_id AND p.subject=d.subject
	 LEFT JOIN devices f ON p.from_device_id=f.device_id AND p.subject=f.subject
	 WHERE p.id=? AND p.created_at>?`, id, nowMS()-playLifetime.Milliseconds()).
		Scan(&p.DeviceID, &p.Subject, &p.Token, &p.Service, &p.Environment, &p.Topic, &p.FromName, &p.Title, &p.URL)
	return p, err
}

func (s *Store) DropPushToken(ctx context.Context, target PushTarget) error {
	_, err := s.DB.ExecContext(ctx, `UPDATE devices SET push_token=NULL WHERE device_id=? AND subject=? AND push_token=?
		AND coalesce(push_service,'')=? AND coalesce(push_environment,'')=? AND coalesce(push_topic,'')=?`,
		target.DeviceID, target.Subject, target.Token, target.Service, target.Environment, target.Topic)
	return err
}

// Claim one notification before contacting the provider. Unclaimed requests survive restarts.
func (s *Store) ClaimPush(ctx context.Context) (string, error) {
	var id string
	err := s.DB.QueryRowContext(ctx, `UPDATE play_requests SET push_attempted=1 WHERE id=(
		SELECT id FROM play_requests WHERE push_attempted=0 AND created_at>?
		ORDER BY created_at,rowid LIMIT 1) RETURNING id`, nowMS()-playLifetime.Milliseconds()).Scan(&id)
	return id, err
}

// IsDeletedAccount reports whether an account was deleted. Its subject is never reused: Firebase gives a person who
// signs up again a new one.
func (s *Store) IsDeletedAccount(ctx context.Context, subject string) (bool, error) {
	var one int
	err := s.DB.QueryRowContext(ctx, "SELECT 1 FROM deleted_accounts WHERE subject=?", subject).Scan(&one)
	if errors.Is(err, sql.ErrNoRows) {
		return false, nil
	}
	return err == nil, err
}

// DeleteAccount removes everything Streamy stores for an account: its synced library and settings, devices, pending
// "Play On" requests, Watch Party rooms it created (or hosts, for rooms from before creators were recorded), and its
// messages, memberships and queue entries in other rooms. The subject is recorded so later writes are refused. Safe
// to run again.
func (s *Store) DeleteAccount(ctx context.Context, subject string) error {
	if subject == "" {
		return InputError("Missing account.")
	}
	tx, err := s.DB.BeginTx(ctx, nil)
	if err != nil {
		return err
	}
	defer tx.Rollback()
	statements := []string{
		// Rooms it created go entirely; their members, messages, queue and saved entries cascade.
		"DELETE FROM watch_parties WHERE json_extract(data,'$.creatorSubject')=?",
		"DELETE FROM watch_parties WHERE coalesce(json_extract(data,'$.creatorSubject'),'')='' AND json_extract(data,'$.hostSubject')=?",
		// Rooms created by someone else go back to their creator as host.
		`UPDATE watch_parties SET data=json_set(data,'$.hostSubject',json_extract(data,'$.creatorSubject'),
		   '$.hostName',coalesce((SELECT name FROM users WHERE subject=json_extract(watch_parties.data,'$.creatorSubject')),''),
		   '$.hostPeerId','') WHERE json_extract(data,'$.hostSubject')=?`,
		"DELETE FROM watch_party_messages WHERE json_extract(data,'$.subject')=?",
		"DELETE FROM watch_party_members WHERE json_extract(data,'$.subject')=?",
		"DELETE FROM watch_party_queue WHERE json_extract(data,'$.addedBySubject')=?",
		"DELETE FROM watch_party_saved_rooms WHERE subject=?",
		"DELETE FROM watchlist_members WHERE subject=?",
		"UPDATE watchlists SET deleted_at=strftime('%s','now')*1000 WHERE deleted_at IS NULL AND NOT EXISTS (SELECT 1 FROM watchlist_members wm WHERE wm.watchlist_id=watchlists.id)",
		"DELETE FROM play_requests WHERE subject=?",
		"DELETE FROM devices WHERE subject=?",
		"DELETE FROM sync_items WHERE subject=?",
		"DELETE FROM users WHERE subject=?",
		"DELETE FROM apple_tokens WHERE subject=?",
		"INSERT INTO deleted_accounts(subject,deleted_at) VALUES(?,strftime('%s','now')*1000) ON CONFLICT(subject) DO NOTHING",
	}
	for _, statement := range statements {
		if _, err := tx.ExecContext(ctx, statement, subject); err != nil {
			return err
		}
	}
	return tx.Commit()
}

// SaveAppleToken keeps the Sign in with Apple refresh token for an account, to revoke when it is deleted.
func (s *Store) SaveAppleToken(ctx context.Context, subject, refreshToken string) error {
	_, err := s.DB.ExecContext(ctx, `INSERT INTO apple_tokens(subject,refresh_token,updated_at) VALUES(?,?,strftime('%s','now')*1000)
		ON CONFLICT(subject) DO UPDATE SET refresh_token=excluded.refresh_token, updated_at=excluded.updated_at`, subject, refreshToken)
	return err
}

// AppleToken returns the kept Sign in with Apple refresh token for an account, or "" when there is none.
func (s *Store) AppleToken(ctx context.Context, subject string) string {
	var token string
	_ = s.DB.QueryRowContext(ctx, "SELECT refresh_token FROM apple_tokens WHERE subject=?", subject).Scan(&token)
	return token
}
