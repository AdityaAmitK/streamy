package store

import (
	"context"
	"crypto/rand"
	"database/sql"
	"encoding/json"
	"errors"
	"math"
	"net/url"
	"path"
	"strings"
)

const (
	maxWatchlistsPerUser  = 50
	maxMembersPerList     = 50
	maxToWatchPerList     = 500
	watchlistPositionStep = 1024.0
	minPositionGap        = 1e-6
)

var (
	errWatchlistMissing    = InputError("Shared watchlist not found.")
	errWatchlistMembership = InputError("You are not a member of this shared watchlist.")
	errWatchlistOwnerOnly  = InputError("Only the owner can do this.")
)

type WatchlistSummary struct {
	ID               string  `json:"id"`
	Code             string  `json:"code"`
	Name             string  `json:"name"`
	Role             string  `json:"role"`
	IsOwner          bool    `json:"isOwner"`
	ToWatchCount     int     `json:"toWatchCount"`
	WatchedCount     int     `json:"watchedCount"`
	MemberCount      int     `json:"memberCount"`
	LiveMemberCount  int     `json:"liveMemberCount"`
	ActivePartyCode  *string `json:"activePartyCode,omitempty"`
	ActivePartyTitle *string `json:"activePartyTitle,omitempty"`
	IsPlaying        bool    `json:"isPlaying"`
	Seq              int64   `json:"seq"`
	LastVisitedAt    int64   `json:"lastVisitedAt"`
	UpdatedAt        int64   `json:"updatedAt"`
}

type WatchlistMember struct {
	Subject       string `json:"subject"`
	Role          string `json:"role"`
	DisplayName   string `json:"displayName"`
	JoinedAt      int64  `json:"joinedAt"`
	LastVisitedAt int64  `json:"lastVisitedAt"`
}

type WatchlistItem struct {
	ID             string  `json:"id"`
	WatchlistID    string  `json:"watchlistId"`
	Position       float64 `json:"position"`
	Status         string  `json:"status"`
	Title          string  `json:"title"`
	MediaURL       string  `json:"mediaUrl"`
	CanonicalURL   string  `json:"canonicalUrl,omitempty"`
	Service        *string `json:"service,omitempty"`
	PosterURL      *string `json:"posterUrl,omitempty"`
	TMDBID         *int64  `json:"tmdbId,omitempty"`
	MediaType      *string `json:"mediaType,omitempty"`
	AddedBySubject string  `json:"addedBySubject"`
	AddedByName    string  `json:"addedByName"`
	Note           *string `json:"note,omitempty"`
	AddedAt        int64   `json:"addedAt"`
	WatchedAt      *int64  `json:"watchedAt,omitempty"`
	UpdatedAt      int64   `json:"updatedAt"`
	Seq            int64   `json:"seq"`
	Deleted        bool    `json:"deleted"`
}

func (i WatchlistItem) toQueueItem() QueueItem {
	return QueueItem{
		ID:             i.ID,
		Title:          i.Title,
		MediaURL:       i.MediaURL,
		Service:        i.Service,
		PosterURL:      i.PosterURL,
		AddedBySubject: i.AddedBySubject,
		AddedByName:    i.AddedByName,
		AddedAt:        i.AddedAt,
	}
}

func (s *Store) ensureWatchlistSchema(ctx context.Context) error {
	rows, err := s.DB.QueryContext(ctx, "PRAGMA table_info(watch_parties)")
	if err != nil {
		return err
	}
	hasCol := false
	for rows.Next() {
		var cid int
		var name, ctype string
		var notnull int
		var dflt sql.NullString
		var pk int
		if err := rows.Scan(&cid, &name, &ctype, &notnull, &dflt, &pk); err != nil {
			rows.Close()
			return err
		}
		if name == "watchlist_id" {
			hasCol = true
		}
	}
	rows.Close()
	if err := rows.Err(); err != nil {
		return err
	}
	if !hasCol {
		if _, err := s.DB.ExecContext(ctx, "ALTER TABLE watch_parties ADD COLUMN watchlist_id TEXT"); err != nil {
			return err
		}
	}
	_, err = s.DB.ExecContext(ctx, `CREATE UNIQUE INDEX IF NOT EXISTS watch_parties_active_watchlist
		ON watch_parties(watchlist_id) WHERE status='active' AND watchlist_id IS NOT NULL`)
	return err
}

func (s *Store) migrateSavedRoomsToWatchlists(ctx context.Context) error {
	type legacyRoom struct {
		partyID string
		code    string
		raw     []byte
	}
	rooms, err := collect(ctx, s.DB, func(row scanner) (legacyRoom, error) {
		var r legacyRoom
		err := row.Scan(&r.partyID, &r.code, &r.raw)
		return r, err
	}, `SELECT p.id, p.code, p.data FROM watch_parties p
		WHERE p.status='active' AND p.watchlist_id IS NULL
		AND EXISTS (SELECT 1 FROM watch_party_saved_rooms sr WHERE sr.party_id=p.id)`)
	if err != nil || len(rooms) == 0 {
		return err
	}
	for _, r := range rooms {
		var p Party
		if err := json.Unmarshal(r.raw, &p); err != nil {
			continue
		}
		err := s.partyTransaction(ctx, func(tx *sql.Tx) error {
			// Skip if already migrated concurrently.
			var existing sql.NullString
			if err := tx.QueryRowContext(ctx, "SELECT watchlist_id FROM watch_parties WHERE id=?", r.partyID).Scan(&existing); err != nil {
				return err
			}
			if existing.Valid && existing.String != "" {
				return nil
			}
			wlID := newID()
			name := strings.TrimSpace(p.Name)
			if name == "" {
				name = strings.TrimSpace(p.Title)
			}
			if name == "" {
				name = "Shared Watchlist"
			}
			creator := p.CreatorSubject
			if creator == "" {
				creator = p.HostSubject
			}
			now := nowMS()
			createdAt := p.CreatedAt
			if createdAt == 0 {
				createdAt = now
			}
			code := p.Code
			if !partyCode.MatchString(code) {
				code = randomShareCode()
			}
			// Ensure unique code in watchlists.
			for range 16 {
				res, err := tx.ExecContext(ctx, `INSERT INTO watchlists(id,code,name,creator_subject,invite_version,seq,to_watch_count,watched_count,created_at,updated_at)
					VALUES(?,?,?,?,1,0,0,0,?,?) ON CONFLICT(code) DO NOTHING`,
					wlID, code, name, creator, createdAt, p.UpdatedAt)
				if err != nil {
					return err
				}
				if n, _ := res.RowsAffected(); n > 0 {
					break
				}
				code = randomShareCode()
			}

			// Copy saved room members.
			type savedRow struct {
				subject       string
				joinedAt      int64
				lastVisitedAt int64
			}
			members, err := collect(ctx, tx, func(row scanner) (savedRow, error) {
				var sr savedRow
				err := row.Scan(&sr.subject, &sr.joinedAt, &sr.lastVisitedAt)
				return sr, err
			}, "SELECT subject, joined_at, last_visited_at FROM watch_party_saved_rooms WHERE party_id=?", r.partyID)
			if err != nil {
				return err
			}
			for _, m := range members {
				role := "editor"
				if m.subject == creator {
					role = "owner"
				}
				displayName := lookupUserDisplayName(ctx, tx, m.subject)
				if _, err := tx.ExecContext(ctx, `INSERT INTO watchlist_members(watchlist_id,subject,role,display_name,joined_at,last_visited_at)
					VALUES(?,?,?,?,?,?) ON CONFLICT(watchlist_id,subject) DO NOTHING`,
					wlID, m.subject, role, displayName, m.joinedAt, m.lastVisitedAt); err != nil {
					return err
				}
			}

			// Copy queue items.
			queue, err := loadQueue(ctx, tx, r.partyID)
			if err != nil {
				return err
			}
			var seq int64
			for idx, item := range queue {
				seq++
				pos := float64(idx+1) * watchlistPositionStep
				canonical := canonicalizeMediaURL(item.MediaURL)
				addedAt := item.AddedAt
				if addedAt == 0 {
					addedAt = now
				}
				if _, err := tx.ExecContext(ctx, `INSERT INTO watchlist_items(
					id,watchlist_id,position,status,title,media_url,canonical_url,service,poster_url,
					added_by_subject,added_by_name,added_at,updated_at,seq,deleted)
					VALUES(?,?,?,'to_watch',?,?,?,?,?,?,?,?,?,?,0) ON CONFLICT(id) DO NOTHING`,
					item.ID, wlID, pos, item.Title, item.MediaURL, canonical, item.Service, item.PosterURL,
					item.AddedBySubject, item.AddedByName, addedAt, addedAt, seq); err != nil {
					return err
				}
			}
			if _, err := tx.ExecContext(ctx, "UPDATE watchlists SET seq=?, to_watch_count=? WHERE id=?", seq, len(queue), wlID); err != nil {
				return err
			}
			p.WatchlistID = &wlID
			data, err := json.Marshal(p)
			if err != nil {
				return err
			}
			_, err = tx.ExecContext(ctx, "UPDATE watch_parties SET watchlist_id=?, data=? WHERE id=?", wlID, string(data), r.partyID)
			return err
		})
		if err != nil {
			return err
		}
	}
	return nil
}

func randomShareCode() string {
	var code [6]byte
	_, _ = rand.Read(code[:])
	for i, b := range code {
		code[i] = codeAlphabet[int(b)%len(codeAlphabet)]
	}
	return string(code[:])
}

func canonicalizeMediaURL(raw string) string {
	u, err := url.Parse(strings.TrimSpace(raw))
	if err != nil || u.Hostname() == "" {
		return strings.ToLower(strings.TrimSpace(raw))
	}
	host := strings.ToLower(strings.TrimPrefix(u.Hostname(), "www."))
	host = strings.TrimPrefix(host, "m.")
	p := strings.TrimSuffix(path.Clean(u.Path), "/")

	switch {
	case host == "youtu.be":
		id := strings.TrimPrefix(p, "/")
		if slash := strings.IndexByte(id, '/'); slash >= 0 {
			id = id[:slash]
		}
		if id != "" {
			return "youtube:" + id
		}
	case host == "youtube.com" || host == "music.youtube.com":
		if p == "/watch" {
			if v := strings.TrimSpace(u.Query().Get("v")); v != "" {
				return "youtube:" + v
			}
		}
		for _, prefix := range []string{"/shorts/", "/live/", "/embed/"} {
			if strings.HasPrefix(p, prefix) {
				id := strings.TrimPrefix(p, prefix)
				if slash := strings.IndexByte(id, '/'); slash >= 0 {
					id = id[:slash]
				}
				if id != "" {
					return "youtube:" + id
				}
			}
		}
	case host == "netflix.com":
		for _, prefix := range []string{"/watch/", "/title/"} {
			if strings.HasPrefix(p, prefix) {
				id := strings.TrimPrefix(p, prefix)
				if slash := strings.IndexByte(id, '/'); slash >= 0 {
					id = id[:slash]
				}
				if id != "" {
					return "netflix:" + id
				}
			}
		}
	case host == "primevideo.com" || host == "amazon.com" || host == "amazon.in":
		for _, marker := range []string{"/detail/", "/dp/"} {
			if idx := strings.Index(p, marker); idx >= 0 {
				id := p[idx+len(marker):]
				if slash := strings.IndexByte(id, '/'); slash >= 0 {
					id = id[:slash]
				}
				if id != "" {
					return "primevideo:" + id
				}
			}
		}
	}

	// Generic normalization: strip common tracking/timestamp params.
	q := u.Query()
	for key := range q {
		lk := strings.ToLower(key)
		if strings.HasPrefix(lk, "utm_") || lk == "si" || lk == "t" || lk == "feature" || lk == "fbclid" || lk == "gclid" || lk == "ref" {
			q.Del(key)
		}
	}
	encoded := q.Encode()
	if encoded != "" {
		return host + p + "?" + encoded
	}
	return host + p
}

func (s *Store) lockWatchlist(watchlistID string) func() {
	return s.lockParty("wl:" + watchlistID)
}

func (s *Store) publishWatchlistList(subjects []string) {
	if s.Notify == nil || len(subjects) == 0 {
		return
	}
	seen := make(map[string]bool, len(subjects))
	for _, sub := range subjects {
		if sub != "" && !seen[sub] {
			seen[sub] = true
			s.Notify(accountTopic("watchlist:list", sub))
		}
	}
}

func watchlistMemberSubjects(ctx context.Context, db queryer, watchlistID string) ([]string, error) {
	return collect(ctx, db, func(row scanner) (string, error) {
		var sub string
		err := row.Scan(&sub)
		return sub, err
	}, "SELECT subject FROM watchlist_members WHERE watchlist_id=?", watchlistID)
}

func (s *Store) notifyWatchlistMembers(ctx context.Context, watchlistID string) {
	if watchlistID == "" || s.Notify == nil {
		return
	}
	subs, err := watchlistMemberSubjects(ctx, s.DB, watchlistID)
	if err == nil {
		s.publishWatchlistList(subs)
	}
}

func scanWatchlistItem(row scanner) (WatchlistItem, error) {
	var item WatchlistItem
	var service, poster, mediaType, note sql.NullString
	var tmdbID, watchedAt sql.NullInt64
	var deleted int
	err := row.Scan(
		&item.ID, &item.WatchlistID, &item.Position, &item.Status,
		&item.Title, &item.MediaURL, &item.CanonicalURL,
		&service, &poster, &tmdbID, &mediaType,
		&item.AddedBySubject, &item.AddedByName, &note,
		&item.AddedAt, &watchedAt, &item.UpdatedAt, &item.Seq, &deleted,
	)
	if err != nil {
		return item, err
	}
	if service.Valid {
		item.Service = &service.String
	}
	if poster.Valid {
		item.PosterURL = &poster.String
	}
	if tmdbID.Valid {
		item.TMDBID = &tmdbID.Int64
	}
	if mediaType.Valid {
		item.MediaType = &mediaType.String
	}
	if note.Valid {
		item.Note = &note.String
	}
	if watchedAt.Valid {
		item.WatchedAt = &watchedAt.Int64
	}
	item.Deleted = deleted != 0
	return item, nil
}

const selectWatchlistItemCols = `id, watchlist_id, position, status, title, media_url, canonical_url,
	service, poster_url, tmdb_id, media_type, added_by_subject, added_by_name, note,
	added_at, watched_at, updated_at, seq, deleted`

func (s *Store) watchlistCall(ctx context.Context, subject, fn string, raw json.RawMessage) (any, error) {
	name := strings.TrimPrefix(fn, "watchlist:")
	switch name {
	case "list":
		if err := Decode(raw, &struct{}{}); err != nil {
			return nil, err
		}
		return s.listWatchlists(ctx, subject)
	case "preview":
		var args struct {
			Code string `json:"code"`
		}
		if err := Decode(raw, &args, "code"); err != nil {
			return nil, err
		}
		return s.previewWatchlist(ctx, subject, normalizeCode(args.Code))
	case "detail":
		var args struct {
			WatchlistID string `json:"watchlistId"`
		}
		if err := Decode(raw, &args, "watchlistId"); err != nil {
			return nil, err
		}
		return s.watchlistDetail(ctx, subject, strings.TrimSpace(args.WatchlistID))
	case "changes":
		var args struct {
			WatchlistID string   `json:"watchlistId"`
			SinceSeq    *int64   `json:"sinceSeq"`
			Status      *string  `json:"status"`
			Limit       *int     `json:"limit"`
			AfterPos    *float64 `json:"afterPos"`
		}
		if err := Decode(raw, &args, "watchlistId"); err != nil {
			return nil, err
		}
		return s.watchlistChanges(ctx, subject, strings.TrimSpace(args.WatchlistID), args.SinceSeq, args.Status, args.Limit, args.AfterPos)
	case "create":
		var args struct {
			Name string `json:"name"`
		}
		if err := Decode(raw, &args, "name"); err != nil {
			return nil, err
		}
		return s.createWatchlist(ctx, subject, args.Name)
	case "joinByCode":
		var args struct {
			Code string `json:"code"`
		}
		if err := Decode(raw, &args, "code"); err != nil {
			return nil, err
		}
		return s.joinWatchlistByCode(ctx, subject, normalizeCode(args.Code))
	case "rename":
		var args struct {
			WatchlistID string `json:"watchlistId"`
			Name        string `json:"name"`
		}
		if err := Decode(raw, &args, "watchlistId", "name"); err != nil {
			return nil, err
		}
		return s.renameWatchlist(ctx, subject, strings.TrimSpace(args.WatchlistID), args.Name)
	case "addItem":
		var args struct {
			WatchlistID    string  `json:"watchlistId"`
			Title          string  `json:"title"`
			MediaURL       string  `json:"mediaUrl"`
			Service        *string `json:"service"`
			PosterURL      *string `json:"posterUrl"`
			TMDBID         *int64  `json:"tmdbId"`
			MediaType      *string `json:"mediaType"`
			Note           *string `json:"note"`
			AllowDuplicate *bool   `json:"allowDuplicate"`
			ToTop          *bool   `json:"toTop"`
		}
		if err := Decode(raw, &args, "watchlistId", "title", "mediaUrl"); err != nil {
			return nil, err
		}
		return s.addWatchlistItem(ctx, subject, strings.TrimSpace(args.WatchlistID), args.Title, args.MediaURL,
			args.Service, args.PosterURL, args.TMDBID, args.MediaType, args.Note,
			args.AllowDuplicate != nil && *args.AllowDuplicate, args.ToTop != nil && *args.ToTop)
	case "updateItem":
		var args struct {
			WatchlistID string  `json:"watchlistId"`
			ItemID      string  `json:"itemId"`
			Status      *string `json:"status"`
			Title       *string `json:"title"`
			Note        *string `json:"note"`
		}
		if err := Decode(raw, &args, "watchlistId", "itemId"); err != nil {
			return nil, err
		}
		return s.updateWatchlistItem(ctx, subject, strings.TrimSpace(args.WatchlistID), strings.TrimSpace(args.ItemID), args.Status, args.Title, args.Note)
	case "moveItem":
		var args struct {
			WatchlistID  string  `json:"watchlistId"`
			ItemID       string  `json:"itemId"`
			BeforeItemID *string `json:"beforeItemId"`
			AfterItemID  *string `json:"afterItemId"`
		}
		if err := Decode(raw, &args, "watchlistId", "itemId"); err != nil {
			return nil, err
		}
		return s.moveWatchlistItem(ctx, subject, strings.TrimSpace(args.WatchlistID), strings.TrimSpace(args.ItemID), args.BeforeItemID, args.AfterItemID)
	case "removeItem":
		var args struct {
			WatchlistID string `json:"watchlistId"`
			ItemID      string `json:"itemId"`
		}
		if err := Decode(raw, &args, "watchlistId", "itemId"); err != nil {
			return nil, err
		}
		return s.removeWatchlistItem(ctx, subject, strings.TrimSpace(args.WatchlistID), strings.TrimSpace(args.ItemID))
	case "rotateInvite":
		var args struct {
			WatchlistID string `json:"watchlistId"`
		}
		if err := Decode(raw, &args, "watchlistId"); err != nil {
			return nil, err
		}
		return s.rotateWatchlistInvite(ctx, subject, strings.TrimSpace(args.WatchlistID))
	case "leave":
		var args struct {
			WatchlistID string `json:"watchlistId"`
		}
		if err := Decode(raw, &args, "watchlistId"); err != nil {
			return nil, err
		}
		return s.leaveWatchlist(ctx, subject, strings.TrimSpace(args.WatchlistID))
	case "delete":
		var args struct {
			WatchlistID string `json:"watchlistId"`
		}
		if err := Decode(raw, &args, "watchlistId"); err != nil {
			return nil, err
		}
		return s.deleteWatchlist(ctx, subject, strings.TrimSpace(args.WatchlistID))
	case "startLive":
		var args struct {
			WatchlistID string  `json:"watchlistId"`
			PeerID      string  `json:"peerId"`
			DisplayName string  `json:"displayName"`
			Platform    string  `json:"platform"`
			ItemID      *string `json:"itemId"`
		}
		if err := Decode(raw, &args, "watchlistId", "peerId", "displayName", "platform"); err != nil {
			return nil, err
		}
		return s.startWatchlistLive(ctx, subject, strings.TrimSpace(args.WatchlistID), args.PeerID, args.DisplayName, args.Platform, args.ItemID)
	default:
		return nil, InputError("Unknown function.")
	}
}

func (s *Store) listWatchlists(ctx context.Context, subject string) ([]WatchlistSummary, error) {
	rows, err := s.DB.QueryContext(ctx, `
		SELECT w.id, w.code, w.name, m.role, w.to_watch_count, w.watched_count, w.seq,
		       m.last_visited_at, w.updated_at,
		       (SELECT count(*) FROM watchlist_members wm WHERE wm.watchlist_id=w.id),
		       p.code, p.data,
		       coalesce((SELECT count(*) FROM watch_party_members pm WHERE pm.party_id=p.id), 0)
		FROM watchlist_members m
		JOIN watchlists w ON w.id=m.watchlist_id
		LEFT JOIN watch_parties p ON p.watchlist_id=w.id AND p.status='active'
		WHERE m.subject=? AND w.deleted_at IS NULL
		ORDER BY (coalesce((SELECT count(*) FROM watch_party_members pm WHERE pm.party_id=p.id), 0) > 0) DESC,
		         w.updated_at DESC
		LIMIT 50`, subject)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	result := make([]WatchlistSummary, 0)
	for rows.Next() {
		var item WatchlistSummary
		var partyCode sql.NullString
		var partyRaw []byte
		if err := rows.Scan(
			&item.ID, &item.Code, &item.Name, &item.Role,
			&item.ToWatchCount, &item.WatchedCount, &item.Seq,
			&item.LastVisitedAt, &item.UpdatedAt, &item.MemberCount,
			&partyCode, &partyRaw, &item.LiveMemberCount,
		); err != nil {
			return nil, err
		}
		item.IsOwner = item.Role == "owner"
		if partyCode.Valid && partyCode.String != "" {
			code := partyCode.String
			item.ActivePartyCode = &code
			if len(partyRaw) > 0 {
				var p Party
				if json.Unmarshal(partyRaw, &p) == nil {
					item.IsPlaying = p.IsPlaying && item.LiveMemberCount > 0
					if strings.TrimSpace(p.Title) != "" {
						title := p.Title
						item.ActivePartyTitle = &title
					}
				}
			}
		}
		result = append(result, item)
	}
	return result, rows.Err()
}

func (s *Store) previewWatchlist(ctx context.Context, subject, code string) (any, error) {
	if !partyCode.MatchString(code) {
		return nil, nil
	}
	var id, name, creator string
	var toWatchCount, memberCount int
	err := s.DB.QueryRowContext(ctx, `
		SELECT w.id, w.name, w.creator_subject, w.to_watch_count,
		       (SELECT count(*) FROM watchlist_members wm WHERE wm.watchlist_id=w.id)
		FROM watchlists w WHERE w.code=? AND w.deleted_at IS NULL`, code).
		Scan(&id, &name, &creator, &toWatchCount, &memberCount)
	if errors.Is(err, sql.ErrNoRows) {
		return nil, nil
	}
	if err != nil {
		return nil, err
	}
	var dummy int
	alreadyMember := s.DB.QueryRowContext(ctx,
		"SELECT 1 FROM watchlist_members WHERE watchlist_id=? AND subject=?", id, subject).Scan(&dummy) == nil
	ownerName := lookupUserDisplayName(ctx, s.DB, creator)
	return map[string]any{
		"id":            id,
		"code":          code,
		"name":          name,
		"ownerName":     ownerName,
		"memberCount":   memberCount,
		"toWatchCount":  toWatchCount,
		"alreadyMember": alreadyMember,
	}, nil
}

func requireWatchlistMember(ctx context.Context, db queryer, watchlistID, subject string) (string, error) {
	var deletedAt sql.NullInt64
	if err := db.QueryRowContext(ctx, "SELECT deleted_at FROM watchlists WHERE id=?", watchlistID).Scan(&deletedAt); err != nil {
		if errors.Is(err, sql.ErrNoRows) {
			return "", errWatchlistMissing
		}
		return "", err
	}
	if deletedAt.Valid {
		return "", errWatchlistMissing
	}
	var role string
	err := db.QueryRowContext(ctx, "SELECT role FROM watchlist_members WHERE watchlist_id=? AND subject=?", watchlistID, subject).Scan(&role)
	if errors.Is(err, sql.ErrNoRows) {
		return "", errWatchlistMembership
	}
	return role, err
}

func (s *Store) watchlistDetail(ctx context.Context, subject, watchlistID string) (any, error) {
	if _, err := requireWatchlistMember(ctx, s.DB, watchlistID, subject); err != nil {
		if errors.Is(err, errWatchlistMissing) || errors.Is(err, errWatchlistMembership) {
			return nil, nil
		}
		return nil, err
	}
	list, err := s.listWatchlists(ctx, subject)
	if err != nil {
		return nil, err
	}
	var summary *WatchlistSummary
	for i := range list {
		if list[i].ID == watchlistID {
			summary = &list[i]
			break
		}
	}
	if summary == nil {
		return nil, nil
	}
	members, err := collect(ctx, s.DB, func(row scanner) (WatchlistMember, error) {
		var m WatchlistMember
		err := row.Scan(&m.Subject, &m.Role, &m.DisplayName, &m.JoinedAt, &m.LastVisitedAt)
		return m, err
	}, `SELECT subject, role, display_name, joined_at, last_visited_at
		FROM watchlist_members WHERE watchlist_id=? ORDER BY (role='owner') DESC, joined_at ASC`, watchlistID)
	if err != nil {
		return nil, err
	}
	return map[string]any{"watchlist": summary, "members": members}, nil
}

func (s *Store) watchlistChanges(ctx context.Context, subject, watchlistID string, sinceSeq *int64, status *string, limit *int, afterPos *float64) (any, error) {
	if _, err := requireWatchlistMember(ctx, s.DB, watchlistID, subject); err != nil {
		if errors.Is(err, errWatchlistMissing) || errors.Is(err, errWatchlistMembership) {
			return nil, nil
		}
		return nil, err
	}
	var currentSeq int64
	if err := s.DB.QueryRowContext(ctx, "SELECT seq FROM watchlists WHERE id=?", watchlistID).Scan(&currentSeq); err != nil {
		return nil, err
	}
	lim := 100
	if limit != nil && *limit > 0 && *limit <= 200 {
		lim = *limit
	}
	if sinceSeq != nil && *sinceSeq > 0 {
		items, err := collect(ctx, s.DB, scanWatchlistItem,
			`SELECT `+selectWatchlistItemCols+` FROM watchlist_items
			 WHERE watchlist_id=? AND seq>? ORDER BY seq ASC LIMIT ?`,
			watchlistID, *sinceSeq, lim+1)
		if err != nil {
			return nil, err
		}
		hasMore := len(items) > lim
		if hasMore {
			items = items[:lim]
		}
		return map[string]any{"items": items, "seq": currentSeq, "hasMore": hasMore, "delta": true}, nil
	}

	// Initial or paginated snapshot fetch.
	st := "all"
	if status != nil && (*status == "to_watch" || *status == "watched") {
		st = *status
	}
	var items []WatchlistItem
	var err error
	switch st {
	case "to_watch":
		if afterPos != nil {
			items, err = collect(ctx, s.DB, scanWatchlistItem,
				`SELECT `+selectWatchlistItemCols+` FROM watchlist_items
				 WHERE watchlist_id=? AND deleted=0 AND status='to_watch' AND position>?
				 ORDER BY position ASC LIMIT ?`, watchlistID, *afterPos, lim+1)
		} else {
			items, err = collect(ctx, s.DB, scanWatchlistItem,
				`SELECT `+selectWatchlistItemCols+` FROM watchlist_items
				 WHERE watchlist_id=? AND deleted=0 AND status='to_watch'
				 ORDER BY position ASC LIMIT ?`, watchlistID, lim+1)
		}
	case "watched":
		if afterPos != nil {
			items, err = collect(ctx, s.DB, scanWatchlistItem,
				`SELECT `+selectWatchlistItemCols+` FROM watchlist_items
				 WHERE watchlist_id=? AND deleted=0 AND status='watched' AND coalesce(watched_at, updated_at)<?
				 ORDER BY coalesce(watched_at, updated_at) DESC LIMIT ?`, watchlistID, int64(*afterPos), lim+1)
		} else {
			items, err = collect(ctx, s.DB, scanWatchlistItem,
				`SELECT `+selectWatchlistItemCols+` FROM watchlist_items
				 WHERE watchlist_id=? AND deleted=0 AND status='watched'
				 ORDER BY coalesce(watched_at, updated_at) DESC LIMIT ?`, watchlistID, lim+1)
		}
	default:
		items, err = collect(ctx, s.DB, scanWatchlistItem,
			`SELECT `+selectWatchlistItemCols+` FROM watchlist_items
			 WHERE watchlist_id=? AND deleted=0
			 ORDER BY (status='watched') ASC, position ASC LIMIT ?`, watchlistID, lim+1)
	}
	if err != nil {
		return nil, err
	}
	hasMore := len(items) > lim
	if hasMore {
		items = items[:lim]
	}
	return map[string]any{"items": items, "seq": currentSeq, "hasMore": hasMore, "delta": false}, nil
}

func (s *Store) createWatchlist(ctx context.Context, subject, rawName string) (any, error) {
	name, err := bounded(rawName, "watchlist name", 80)
	if err != nil {
		return nil, err
	}
	var count int
	if err := s.DB.QueryRowContext(ctx, `SELECT count(*) FROM watchlist_members m
		JOIN watchlists w ON w.id=m.watchlist_id WHERE m.subject=? AND w.deleted_at IS NULL`, subject).Scan(&count); err != nil {
		return nil, err
	}
	if count >= maxWatchlistsPerUser {
		return nil, InputError("You have reached the maximum number of shared watchlists.")
	}
	now := nowMS()
	id := newID()
	var code string
	err = s.partyTransaction(ctx, func(tx *sql.Tx) error {
		created := false
		for range 32 {
			code = randomShareCode()
			res, err := tx.ExecContext(ctx, `INSERT INTO watchlists(id,code,name,creator_subject,invite_version,seq,to_watch_count,watched_count,created_at,updated_at)
				VALUES(?,?,?,?,1,0,0,0,?,?) ON CONFLICT(code) DO NOTHING`,
				id, code, name, subject, now, now)
			if err != nil {
				return err
			}
			if n, _ := res.RowsAffected(); n > 0 {
				created = true
				break
			}
		}
		if !created {
			return InputError("Could not generate an invite code. Try again.")
		}
		displayName := lookupUserDisplayName(ctx, tx, subject)
		_, err := tx.ExecContext(ctx, `INSERT INTO watchlist_members(watchlist_id,subject,role,display_name,joined_at,last_visited_at)
			VALUES(?,?,'owner',?,?,?)`, id, subject, displayName, now, now)
		return err
	})
	if err != nil {
		return nil, err
	}
	s.publish(accountTopic("watchlist:list", subject))
	return map[string]any{"id": id, "code": code, "name": name}, nil
}

func (s *Store) joinWatchlistByCode(ctx context.Context, subject, code string) (any, error) {
	if !partyCode.MatchString(code) {
		return nil, errWatchlistMissing
	}
	var watchlistID, name string
	err := s.DB.QueryRowContext(ctx, "SELECT id, name FROM watchlists WHERE code=? AND deleted_at IS NULL", code).Scan(&watchlistID, &name)
	if errors.Is(err, sql.ErrNoRows) {
		return nil, errWatchlistMissing
	}
	if err != nil {
		return nil, err
	}
	unlock := s.lockWatchlist(watchlistID)
	defer unlock()

	now := nowMS()
	var notifySubjects []string
	var joined bool
	err = s.partyTransaction(ctx, func(tx *sql.Tx) error {
		var existingRole string
		err := tx.QueryRowContext(ctx, "SELECT role FROM watchlist_members WHERE watchlist_id=? AND subject=?", watchlistID, subject).Scan(&existingRole)
		if err == nil {
			_, err = tx.ExecContext(ctx, "UPDATE watchlist_members SET last_visited_at=? WHERE watchlist_id=? AND subject=?", now, watchlistID, subject)
			return err
		}
		if !errors.Is(err, sql.ErrNoRows) {
			return err
		}
		var memberCount int
		if err := tx.QueryRowContext(ctx, "SELECT count(*) FROM watchlist_members WHERE watchlist_id=?", watchlistID).Scan(&memberCount); err != nil {
			return err
		}
		if memberCount >= maxMembersPerList {
			return InputError("This shared watchlist is full.")
		}
		var userListCount int
		if err := tx.QueryRowContext(ctx, `SELECT count(*) FROM watchlist_members m
			JOIN watchlists w ON w.id=m.watchlist_id WHERE m.subject=? AND w.deleted_at IS NULL`, subject).Scan(&userListCount); err != nil {
			return err
		}
		if userListCount >= maxWatchlistsPerUser {
			return InputError("You have reached the maximum number of shared watchlists.")
		}
		displayName := lookupUserDisplayName(ctx, tx, subject)
		if _, err := tx.ExecContext(ctx, `INSERT INTO watchlist_members(watchlist_id,subject,role,display_name,joined_at,last_visited_at)
			VALUES(?,?,'editor',?,?,?)`, watchlistID, subject, displayName, now, now); err != nil {
			return err
		}
		joined = true
		notifySubjects, _ = watchlistMemberSubjects(ctx, tx, watchlistID)
		return nil
	})
	if err != nil {
		return nil, err
	}
	if joined {
		s.publish(watchlistTopic("detail", watchlistID))
		s.publishWatchlistList(notifySubjects)
	}
	return map[string]any{"id": watchlistID, "code": code, "name": name, "joined": joined}, nil
}

func (s *Store) renameWatchlist(ctx context.Context, subject, watchlistID, rawName string) (any, error) {
	name, err := bounded(rawName, "watchlist name", 80)
	if err != nil {
		return nil, err
	}
	unlock := s.lockWatchlist(watchlistID)
	defer unlock()

	now := nowMS()
	var notifySubjects []string
	var linkedPartyCode string
	err = s.partyTransaction(ctx, func(tx *sql.Tx) error {
		if _, err := requireWatchlistMember(ctx, tx, watchlistID, subject); err != nil {
			return err
		}
		if _, err := tx.ExecContext(ctx, "UPDATE watchlists SET name=?, updated_at=? WHERE id=?", name, now, watchlistID); err != nil {
			return err
		}
		// Keep any active linked watch party's name in sync.
		var partyRaw []byte
		if err := tx.QueryRowContext(ctx, "SELECT code, data FROM watch_parties WHERE watchlist_id=? AND status='active'", watchlistID).Scan(&linkedPartyCode, &partyRaw); err == nil {
			var p Party
			if json.Unmarshal(partyRaw, &p) == nil {
				p.Name = name
				_ = saveParty(ctx, tx, p)
			}
		}
		notifySubjects, _ = watchlistMemberSubjects(ctx, tx, watchlistID)
		return nil
	})
	if err != nil {
		return nil, err
	}
	s.publish(watchlistTopic("detail", watchlistID))
	s.publishWatchlistList(notifySubjects)
	if linkedPartyCode != "" {
		s.publish(partyTopic("state", linkedPartyCode), partyTopic("preview", linkedPartyCode))
	}
	return map[string]any{"id": watchlistID, "name": name}, nil
}

func (s *Store) addWatchlistItem(
	ctx context.Context, subject, watchlistID, rawTitle, rawMediaURL string,
	rawService, rawPosterURL *string, tmdbID *int64, rawMediaType, rawNote *string,
	allowDuplicate, toTop bool,
) (any, error) {
	title, err := bounded(rawTitle, "title", 300)
	if err != nil {
		return nil, err
	}
	mediaURL, err := validateURL(rawMediaURL, "media URL")
	if err != nil {
		return nil, err
	}
	var service, posterURL, mediaType, note *string
	if rawService != nil && strings.TrimSpace(*rawService) != "" {
		v, err := bounded(*rawService, "service", 64)
		if err != nil {
			return nil, err
		}
		service = &v
	}
	if rawPosterURL != nil && strings.TrimSpace(*rawPosterURL) != "" {
		v, err := validateURL(*rawPosterURL, "poster URL")
		if err != nil {
			return nil, err
		}
		posterURL = &v
	}
	if rawMediaType != nil && strings.TrimSpace(*rawMediaType) != "" {
		v := strings.TrimSpace(*rawMediaType)
		if v != "movie" && v != "tv" && v != "video" {
			return nil, InputError("Invalid media type.")
		}
		mediaType = &v
	}
	if rawNote != nil && strings.TrimSpace(*rawNote) != "" {
		v, err := bounded(*rawNote, "note", 300)
		if err != nil {
			return nil, err
		}
		note = &v
	}

	canonical := canonicalizeMediaURL(mediaURL)
	unlock := s.lockWatchlist(watchlistID)
	defer unlock()

	now := nowMS()
	var created WatchlistItem
	var duplicateItem *WatchlistItem
	var notifySubjects []string

	err = s.partyTransaction(ctx, func(tx *sql.Tx) error {
		if _, err := requireWatchlistMember(ctx, tx, watchlistID, subject); err != nil {
			return err
		}
		if !allowDuplicate && canonical != "" {
			existing, err := scanWatchlistItem(tx.QueryRowContext(ctx,
				`SELECT `+selectWatchlistItemCols+` FROM watchlist_items
				 WHERE watchlist_id=? AND deleted=0 AND status='to_watch' AND canonical_url=? LIMIT 1`,
				watchlistID, canonical))
			if err == nil {
				duplicateItem = &existing
				return nil
			}
			if !errors.Is(err, sql.ErrNoRows) {
				return err
			}
		}
		var toWatchCount int
		var seq int64
		if err := tx.QueryRowContext(ctx, "SELECT to_watch_count, seq FROM watchlists WHERE id=?", watchlistID).Scan(&toWatchCount, &seq); err != nil {
			return err
		}
		if toWatchCount >= maxToWatchPerList {
			return InputError("This watchlist has reached the 500 active item limit.")
		}

		var pos float64
		if toTop {
			var minPos sql.NullFloat64
			if err := tx.QueryRowContext(ctx,
				"SELECT min(position) FROM watchlist_items WHERE watchlist_id=? AND deleted=0 AND status='to_watch'",
				watchlistID).Scan(&minPos); err != nil {
				return err
			}
			if minPos.Valid {
				pos = minPos.Float64 - watchlistPositionStep
			} else {
				pos = watchlistPositionStep
			}
		} else {
			var maxPos sql.NullFloat64
			if err := tx.QueryRowContext(ctx,
				"SELECT max(position) FROM watchlist_items WHERE watchlist_id=? AND deleted=0 AND status='to_watch'",
				watchlistID).Scan(&maxPos); err != nil {
				return err
			}
			if maxPos.Valid {
				pos = maxPos.Float64 + watchlistPositionStep
			} else {
				pos = watchlistPositionStep
			}
		}

		seq++
		addedByName := lookupUserDisplayName(ctx, tx, subject)
		created = WatchlistItem{
			ID:             newID(),
			WatchlistID:    watchlistID,
			Position:       pos,
			Status:         "to_watch",
			Title:          title,
			MediaURL:       mediaURL,
			CanonicalURL:   canonical,
			Service:        service,
			PosterURL:      posterURL,
			TMDBID:         tmdbID,
			MediaType:      mediaType,
			AddedBySubject: subject,
			AddedByName:    addedByName,
			Note:           note,
			AddedAt:        now,
			UpdatedAt:      now,
			Seq:            seq,
			Deleted:        false,
		}
		if _, err := tx.ExecContext(ctx, `INSERT INTO watchlist_items(
			id,watchlist_id,position,status,title,media_url,canonical_url,service,poster_url,
			tmdb_id,media_type,added_by_subject,added_by_name,note,added_at,updated_at,seq,deleted)
			VALUES(?,?,?,'to_watch',?,?,?,?,?,?,?,?,?,?,?,?,?,0)`,
			created.ID, created.WatchlistID, created.Position, created.Title, created.MediaURL, created.CanonicalURL,
			created.Service, created.PosterURL, created.TMDBID, created.MediaType,
			created.AddedBySubject, created.AddedByName, created.Note, created.AddedAt, created.UpdatedAt, created.Seq); err != nil {
			return err
		}
		if _, err := tx.ExecContext(ctx,
			"UPDATE watchlists SET seq=?, to_watch_count=to_watch_count+1, updated_at=? WHERE id=?",
			seq, now, watchlistID); err != nil {
			return err
		}
		notifySubjects, _ = watchlistMemberSubjects(ctx, tx, watchlistID)
		return nil
	})
	if err != nil {
		return nil, err
	}
	if duplicateItem != nil {
		return map[string]any{"duplicate": true, "existingItem": duplicateItem}, nil
	}
	s.publish(watchlistTopic("changes", watchlistID))
	s.publishWatchlistList(notifySubjects)
	return map[string]any{"duplicate": false, "item": created}, nil
}

func (s *Store) updateWatchlistItem(ctx context.Context, subject, watchlistID, itemID string, status, title, note *string) (any, error) {
	unlock := s.lockWatchlist(watchlistID)
	defer unlock()

	now := nowMS()
	var updated WatchlistItem
	var notifySubjects []string

	err := s.partyTransaction(ctx, func(tx *sql.Tx) error {
		if _, err := requireWatchlistMember(ctx, tx, watchlistID, subject); err != nil {
			return err
		}
		item, err := scanWatchlistItem(tx.QueryRowContext(ctx,
			`SELECT `+selectWatchlistItemCols+` FROM watchlist_items WHERE id=? AND watchlist_id=? AND deleted=0`,
			itemID, watchlistID))
		if errors.Is(err, sql.ErrNoRows) {
			return InputError("Watchlist item not found.")
		}
		if err != nil {
			return err
		}

		oldStatus := item.Status
		if status != nil {
			if *status != "to_watch" && *status != "watched" {
				return InputError("Invalid status.")
			}
			item.Status = *status
			if item.Status == "watched" && item.WatchedAt == nil {
				item.WatchedAt = &now
			} else if item.Status == "to_watch" {
				item.WatchedAt = nil
			}
		}
		if title != nil {
			v, err := bounded(*title, "title", 300)
			if err != nil {
				return err
			}
			item.Title = v
		}
		if note != nil {
			trimmed := strings.TrimSpace(*note)
			if trimmed == "" {
				item.Note = nil
			} else {
				v, err := bounded(trimmed, "note", 300)
				if err != nil {
					return err
				}
				item.Note = &v
			}
		}

		var seq int64
		if err := tx.QueryRowContext(ctx, "SELECT seq FROM watchlists WHERE id=?", watchlistID).Scan(&seq); err != nil {
			return err
		}
		seq++
		item.Seq = seq
		item.UpdatedAt = now

		if _, err := tx.ExecContext(ctx,
			`UPDATE watchlist_items SET status=?, title=?, note=?, watched_at=?, updated_at=?, seq=? WHERE id=?`,
			item.Status, item.Title, item.Note, item.WatchedAt, item.UpdatedAt, item.Seq, item.ID); err != nil {
			return err
		}
		deltaToWatch, deltaWatched := 0, 0
		if oldStatus != item.Status {
			if item.Status == "watched" {
				deltaToWatch, deltaWatched = -1, 1
			} else {
				deltaToWatch, deltaWatched = 1, -1
			}
		}
		if _, err := tx.ExecContext(ctx,
			`UPDATE watchlists SET seq=?,
			 to_watch_count=max(0, to_watch_count+?),
			 watched_count=max(0, watched_count+?),
			 updated_at=? WHERE id=?`,
			seq, deltaToWatch, deltaWatched, now, watchlistID); err != nil {
			return err
		}
		updated = item
		notifySubjects, _ = watchlistMemberSubjects(ctx, tx, watchlistID)
		return nil
	})
	if err != nil {
		return nil, err
	}
	s.publish(watchlistTopic("changes", watchlistID))
	s.publishWatchlistList(notifySubjects)
	return updated, nil
}

func (s *Store) moveWatchlistItem(ctx context.Context, subject, watchlistID, itemID string, beforeItemID, afterItemID *string) (any, error) {
	unlock := s.lockWatchlist(watchlistID)
	defer unlock()

	now := nowMS()
	var newPos float64
	err := s.partyTransaction(ctx, func(tx *sql.Tx) error {
		if _, err := requireWatchlistMember(ctx, tx, watchlistID, subject); err != nil {
			return err
		}
		var exists int
		if err := tx.QueryRowContext(ctx,
			"SELECT 1 FROM watchlist_items WHERE id=? AND watchlist_id=? AND deleted=0", itemID, watchlistID).Scan(&exists); err != nil {
			if errors.Is(err, sql.ErrNoRows) {
				return InputError("Watchlist item not found.")
			}
			return err
		}

		var prevPos, nextPos *float64
		if afterItemID != nil && strings.TrimSpace(*afterItemID) != "" {
			var p float64
			if err := tx.QueryRowContext(ctx,
				"SELECT position FROM watchlist_items WHERE id=? AND watchlist_id=? AND deleted=0",
				strings.TrimSpace(*afterItemID), watchlistID).Scan(&p); err == nil {
				prevPos = &p
			}
		}
		if beforeItemID != nil && strings.TrimSpace(*beforeItemID) != "" {
			var p float64
			if err := tx.QueryRowContext(ctx,
				"SELECT position FROM watchlist_items WHERE id=? AND watchlist_id=? AND deleted=0",
				strings.TrimSpace(*beforeItemID), watchlistID).Scan(&p); err == nil {
				nextPos = &p
			}
		}

		needsRebalance := false
		switch {
		case prevPos != nil && nextPos != nil:
			if math.Abs(*nextPos-*prevPos) < minPositionGap {
				needsRebalance = true
			} else {
				newPos = (*prevPos + *nextPos) / 2.0
			}
		case prevPos != nil:
			// Place immediately after prevPos (before whatever currently follows prevPos).
			var afterNext sql.NullFloat64
			_ = tx.QueryRowContext(ctx,
				`SELECT min(position) FROM watchlist_items
				 WHERE watchlist_id=? AND deleted=0 AND status='to_watch' AND id!=? AND position>?`,
				watchlistID, itemID, *prevPos).Scan(&afterNext)
			if afterNext.Valid {
				if afterNext.Float64-*prevPos < minPositionGap {
					needsRebalance = true
				} else {
					newPos = (*prevPos + afterNext.Float64) / 2.0
				}
			} else {
				newPos = *prevPos + watchlistPositionStep
			}
		case nextPos != nil:
			// Place immediately before nextPos.
			var beforePrev sql.NullFloat64
			_ = tx.QueryRowContext(ctx,
				`SELECT max(position) FROM watchlist_items
				 WHERE watchlist_id=? AND deleted=0 AND status='to_watch' AND id!=? AND position<?`,
				watchlistID, itemID, *nextPos).Scan(&beforePrev)
			if beforePrev.Valid {
				if *nextPos-beforePrev.Float64 < minPositionGap {
					needsRebalance = true
				} else {
					newPos = (beforePrev.Float64 + *nextPos) / 2.0
				}
			} else {
				newPos = *nextPos - watchlistPositionStep
			}
		default:
			// Move to top.
			var minPos sql.NullFloat64
			_ = tx.QueryRowContext(ctx,
				"SELECT min(position) FROM watchlist_items WHERE watchlist_id=? AND deleted=0 AND status='to_watch' AND id!=?",
				watchlistID, itemID).Scan(&minPos)
			if minPos.Valid {
				newPos = minPos.Float64 - watchlistPositionStep
			} else {
				newPos = watchlistPositionStep
			}
		}

		var seq int64
		if err := tx.QueryRowContext(ctx, "SELECT seq FROM watchlists WHERE id=?", watchlistID).Scan(&seq); err != nil {
			return err
		}
		if needsRebalance {
			// Rare sparse rebalance: re-space all to_watch items cleanly.
			ids, err := collect(ctx, tx, func(row scanner) (string, error) {
				var id string
				err := row.Scan(&id)
				return id, err
			}, `SELECT id FROM watchlist_items WHERE watchlist_id=? AND deleted=0 AND status='to_watch' AND id!=? ORDER BY position ASC`,
				watchlistID, itemID)
			if err != nil {
				return err
			}
			insertIdx := len(ids)
			if beforeItemID != nil {
				for i, id := range ids {
					if id == strings.TrimSpace(*beforeItemID) {
						insertIdx = i
						break
					}
				}
			} else if afterItemID != nil {
				for i, id := range ids {
					if id == strings.TrimSpace(*afterItemID) {
						insertIdx = i + 1
						break
					}
				}
			} else {
				insertIdx = 0
			}
			ordered := make([]string, 0, len(ids)+1)
			ordered = append(ordered, ids[:insertIdx]...)
			ordered = append(ordered, itemID)
			ordered = append(ordered, ids[insertIdx:]...)
			for i, id := range ordered {
				seq++
				pos := float64(i+1) * watchlistPositionStep
				if id == itemID {
					newPos = pos
				}
				if _, err := tx.ExecContext(ctx, "UPDATE watchlist_items SET position=?, updated_at=?, seq=? WHERE id=?", pos, now, seq, id); err != nil {
					return err
				}
			}
		} else {
			seq++
			if _, err := tx.ExecContext(ctx, "UPDATE watchlist_items SET position=?, updated_at=?, seq=? WHERE id=?", newPos, now, seq, itemID); err != nil {
				return err
			}
		}
		_, err := tx.ExecContext(ctx, "UPDATE watchlists SET seq=?, updated_at=? WHERE id=?", seq, now, watchlistID)
		return err
	})
	if err != nil {
		return nil, err
	}
	s.publish(watchlistTopic("changes", watchlistID))
	return map[string]any{"itemId": itemID, "position": newPos}, nil
}

func (s *Store) removeWatchlistItem(ctx context.Context, subject, watchlistID, itemID string) (any, error) {
	unlock := s.lockWatchlist(watchlistID)
	defer unlock()

	now := nowMS()
	var notifySubjects []string
	var removed bool
	err := s.partyTransaction(ctx, func(tx *sql.Tx) error {
		if _, err := requireWatchlistMember(ctx, tx, watchlistID, subject); err != nil {
			return err
		}
		var status string
		err := tx.QueryRowContext(ctx,
			"SELECT status FROM watchlist_items WHERE id=? AND watchlist_id=? AND deleted=0",
			itemID, watchlistID).Scan(&status)
		if errors.Is(err, sql.ErrNoRows) {
			return nil
		}
		if err != nil {
			return err
		}
		var seq int64
		if err := tx.QueryRowContext(ctx, "SELECT seq FROM watchlists WHERE id=?", watchlistID).Scan(&seq); err != nil {
			return err
		}
		seq++
		if _, err := tx.ExecContext(ctx,
			"UPDATE watchlist_items SET deleted=1, updated_at=?, seq=? WHERE id=?",
			now, seq, itemID); err != nil {
			return err
		}
		deltaToWatch, deltaWatched := 0, 0
		if status == "to_watch" {
			deltaToWatch = -1
		} else {
			deltaWatched = -1
		}
		if _, err := tx.ExecContext(ctx,
			`UPDATE watchlists SET seq=?,
			 to_watch_count=max(0, to_watch_count+?),
			 watched_count=max(0, watched_count+?),
			 updated_at=? WHERE id=?`,
			seq, deltaToWatch, deltaWatched, now, watchlistID); err != nil {
			return err
		}
		removed = true
		notifySubjects, _ = watchlistMemberSubjects(ctx, tx, watchlistID)
		return nil
	})
	if err != nil {
		return nil, err
	}
	if removed {
		s.publish(watchlistTopic("changes", watchlistID))
		s.publishWatchlistList(notifySubjects)
	}
	return map[string]bool{"removed": removed}, nil
}

func (s *Store) rotateWatchlistInvite(ctx context.Context, subject, watchlistID string) (any, error) {
	unlock := s.lockWatchlist(watchlistID)
	defer unlock()

	now := nowMS()
	var newCode string
	var notifySubjects []string
	err := s.partyTransaction(ctx, func(tx *sql.Tx) error {
		role, err := requireWatchlistMember(ctx, tx, watchlistID, subject)
		if err != nil {
			return err
		}
		if role != "owner" {
			return errWatchlistOwnerOnly
		}
		for range 32 {
			candidate := randomShareCode()
			var exists int
			if err := tx.QueryRowContext(ctx, "SELECT 1 FROM watchlists WHERE code=?", candidate).Scan(&exists); errors.Is(err, sql.ErrNoRows) {
				newCode = candidate
				break
			}
		}
		if newCode == "" {
			return InputError("Could not generate a new invite code. Try again.")
		}
		if _, err := tx.ExecContext(ctx,
			"UPDATE watchlists SET code=?, invite_version=invite_version+1, updated_at=? WHERE id=?",
			newCode, now, watchlistID); err != nil {
			return err
		}
		notifySubjects, _ = watchlistMemberSubjects(ctx, tx, watchlistID)
		return nil
	})
	if err != nil {
		return nil, err
	}
	s.publish(watchlistTopic("detail", watchlistID))
	s.publishWatchlistList(notifySubjects)
	return map[string]string{"code": newCode}, nil
}

func (s *Store) leaveWatchlist(ctx context.Context, subject, watchlistID string) (any, error) {
	unlock := s.lockWatchlist(watchlistID)
	defer unlock()

	now := nowMS()
	var notifySubjects []string
	err := s.partyTransaction(ctx, func(tx *sql.Tx) error {
		role, err := requireWatchlistMember(ctx, tx, watchlistID, subject)
		if err != nil {
			return err
		}
		notifySubjects, _ = watchlistMemberSubjects(ctx, tx, watchlistID)
		if _, err := tx.ExecContext(ctx, "DELETE FROM watchlist_members WHERE watchlist_id=? AND subject=?", watchlistID, subject); err != nil {
			return err
		}
		var nextOwner string
		err = tx.QueryRowContext(ctx,
			"SELECT subject FROM watchlist_members WHERE watchlist_id=? ORDER BY joined_at ASC LIMIT 1",
			watchlistID).Scan(&nextOwner)
		if errors.Is(err, sql.ErrNoRows) {
			// Last member left -> soft-delete list.
			_, err = tx.ExecContext(ctx, "UPDATE watchlists SET deleted_at=?, updated_at=? WHERE id=?", now, now, watchlistID)
			return err
		}
		if err != nil {
			return err
		}
		if role == "owner" {
			if _, err := tx.ExecContext(ctx, "UPDATE watchlist_members SET role='owner' WHERE watchlist_id=? AND subject=?", watchlistID, nextOwner); err != nil {
				return err
			}
			_, err = tx.ExecContext(ctx, "UPDATE watchlists SET creator_subject=?, updated_at=? WHERE id=?", nextOwner, now, watchlistID)
			return err
		}
		return nil
	})
	if err != nil {
		return nil, err
	}
	s.publish(watchlistTopic("detail", watchlistID))
	s.publishWatchlistList(notifySubjects)
	return map[string]bool{"left": true}, nil
}

func (s *Store) deleteWatchlist(ctx context.Context, subject, watchlistID string) (any, error) {
	unlock := s.lockWatchlist(watchlistID)
	defer unlock()

	now := nowMS()
	var notifySubjects []string
	var linkedPartyCode string
	err := s.partyTransaction(ctx, func(tx *sql.Tx) error {
		role, err := requireWatchlistMember(ctx, tx, watchlistID, subject)
		if err != nil {
			return err
		}
		if role != "owner" {
			return errWatchlistOwnerOnly
		}
		notifySubjects, _ = watchlistMemberSubjects(ctx, tx, watchlistID)
		if _, err := tx.ExecContext(ctx, "UPDATE watchlists SET deleted_at=?, updated_at=? WHERE id=?", now, now, watchlistID); err != nil {
			return err
		}
		// End any active linked watch party.
		var partyRaw []byte
		if err := tx.QueryRowContext(ctx, "SELECT code, data FROM watch_parties WHERE watchlist_id=? AND status='active'", watchlistID).Scan(&linkedPartyCode, &partyRaw); err == nil {
			var p Party
			if json.Unmarshal(partyRaw, &p) == nil {
				p.end(now)
				_ = saveParty(ctx, tx, p)
				_, _ = tx.ExecContext(ctx, "DELETE FROM watch_party_saved_rooms WHERE party_id=?", p.ID)
			}
		}
		return nil
	})
	if err != nil {
		return nil, err
	}
	s.publish(watchlistTopic("detail", watchlistID), watchlistTopic("changes", watchlistID))
	s.publishWatchlistList(notifySubjects)
	if linkedPartyCode != "" {
		s.publish(partyTopic("state", linkedPartyCode), partyTopic("preview", linkedPartyCode))
	}
	return map[string]bool{"deleted": true}, nil
}

// startWatchlistLive idempotently finds or creates the active watch party bound to watchlistID
// and joins the caller as a live peer.
func (s *Store) startWatchlistLive(ctx context.Context, subject, watchlistID, peerID, displayName, platform string, itemID *string) (any, error) {
	if err := validatePeer(peerID); err != nil {
		return nil, err
	}
	unlockWL := s.lockWatchlist(watchlistID)

	var existingPartyCode string
	var listName string
	var initialItem *WatchlistItem

	err := s.partyTransaction(ctx, func(tx *sql.Tx) error {
		if _, err := requireWatchlistMember(ctx, tx, watchlistID, subject); err != nil {
			return err
		}
		if err := tx.QueryRowContext(ctx, "SELECT name FROM watchlists WHERE id=?", watchlistID).Scan(&listName); err != nil {
			return err
		}
		err := tx.QueryRowContext(ctx, "SELECT code FROM watch_parties WHERE watchlist_id=? AND status='active'", watchlistID).Scan(&existingPartyCode)
		if err != nil && !errors.Is(err, sql.ErrNoRows) {
			return err
		}
		if itemID != nil && strings.TrimSpace(*itemID) != "" {
			item, err := scanWatchlistItem(tx.QueryRowContext(ctx,
				`SELECT `+selectWatchlistItemCols+` FROM watchlist_items WHERE id=? AND watchlist_id=? AND deleted=0`,
				strings.TrimSpace(*itemID), watchlistID))
			if err == nil {
				initialItem = &item
			}
		} else if existingPartyCode == "" {
			item, err := scanWatchlistItem(tx.QueryRowContext(ctx,
				`SELECT `+selectWatchlistItemCols+` FROM watchlist_items
				 WHERE watchlist_id=? AND deleted=0 AND status='to_watch' ORDER BY position ASC LIMIT 1`,
				watchlistID))
			if err == nil {
				initialItem = &item
			}
		}
		return nil
	})
	if err != nil {
		unlockWL()
		return nil, err
	}

	if existingPartyCode != "" {
		unlockWL()
		// Join the existing live party.
		joinRes, err := s.partyMutation(ctx, subject, "join", partyArgs{
			Code:        existingPartyCode,
			PeerID:      peerID,
			DisplayName: displayName,
			Platform:    platform,
		})
		if err != nil {
			return nil, err
		}
		// If caller explicitly picked a specific item to start watching, switch to it.
		if initialItem != nil {
			id := initialItem.ID
			_, _ = s.partyMutation(ctx, subject, "playQueueItem", partyArgs{
				Code:   existingPartyCode,
				PeerID: peerID,
				ItemID: &id,
			})
		}
		s.notifyWatchlistMembers(ctx, watchlistID)
		return joinRes, nil
	}

	// Create a new active watch party bound to this watchlist.
	args := partyArgs{
		PeerID:      peerID,
		DisplayName: displayName,
		Platform:    platform,
		Name:        &listName,
		WatchlistID: &watchlistID,
	}
	if initialItem != nil {
		args.Title = &initialItem.Title
		args.MediaURL = &initialItem.MediaURL
		args.Service = initialItem.Service
		args.PosterURL = initialItem.PosterURL
		args.ItemID = &initialItem.ID
	}
	res, err := s.createParty(ctx, subject, args)
	unlockWL()
	if err != nil {
		return nil, err
	}
	s.notifyWatchlistMembers(ctx, watchlistID)
	return res, nil
}

// Helpers used by watchparty.go when a party is linked to a Shared Watchlist.

func markWatchlistItemWatchedTx(ctx context.Context, tx *sql.Tx, watchlistID, itemID string, now int64) (bool, error) {
	var status string
	err := tx.QueryRowContext(ctx,
		"SELECT status FROM watchlist_items WHERE id=? AND watchlist_id=? AND deleted=0",
		itemID, watchlistID).Scan(&status)
	if errors.Is(err, sql.ErrNoRows) || status == "watched" {
		return false, nil
	}
	if err != nil {
		return false, err
	}
	var seq int64
	if err := tx.QueryRowContext(ctx, "SELECT seq FROM watchlists WHERE id=?", watchlistID).Scan(&seq); err != nil {
		return false, err
	}
	seq++
	if _, err := tx.ExecContext(ctx,
		"UPDATE watchlist_items SET status='watched', watched_at=?, updated_at=?, seq=? WHERE id=?",
		now, now, seq, itemID); err != nil {
		return false, err
	}
	if _, err := tx.ExecContext(ctx,
		`UPDATE watchlists SET seq=?,
		 to_watch_count=max(0, to_watch_count-1),
		 watched_count=watched_count+1,
		 updated_at=? WHERE id=?`,
		seq, now, watchlistID); err != nil {
		return false, err
	}
	return true, nil
}

func loadWatchlistToWatchAsQueueTx(ctx context.Context, db queryer, watchlistID string) ([]QueueItem, error) {
	items, err := collect(ctx, db, scanWatchlistItem,
		`SELECT `+selectWatchlistItemCols+` FROM watchlist_items
		 WHERE watchlist_id=? AND deleted=0 AND status='to_watch' ORDER BY position ASC LIMIT 200`, watchlistID)
	if err != nil {
		return nil, err
	}
	out := make([]QueueItem, len(items))
	for i, it := range items {
		out[i] = it.toQueueItem()
	}
	return out, nil
}
