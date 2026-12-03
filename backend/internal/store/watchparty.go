package store

import (
	"context"
	"crypto/rand"
	"database/sql"
	"encoding/json"
	"errors"
	"net/url"
	"regexp"
	"strings"
	"time"
)

const (
	codeAlphabet      = "ABCDEFGHJKLMNPQRSTUVWXYZ23456789"
	memberTimeout     = 2 * time.Minute
	signalTimeout     = 5 * time.Minute
	emptyPartyTimeout = 10 * time.Minute
	partyRetention    = 24 * time.Hour
)

var partyCode = regexp.MustCompile("^[A-HJ-NP-Z2-9]{6}$")

type Party struct {
	ID                      string  `json:"id"`
	Code                    string  `json:"code"`
	HostSubject             string  `json:"hostSubject"`
	HostName                string  `json:"hostName"`
	HostPeerID              string  `json:"hostPeerId"`
	Title                   string  `json:"title"`
	MediaURL                string  `json:"mediaUrl"`
	Service                 *string `json:"service,omitempty"`
	PosterURL               *string `json:"posterUrl,omitempty"`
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
	Title, MediaURL, Service, PosterURL    *string
	PositionSec, BaseVersion, PlaybackRate *float64
	ClientUpdatedAt                        *int64 `json:"clientUpdatedAt"`
	IsPlaying, AllowParticipantControl     *bool
	NewHostPeerID                          *string
	ReportedPositionSec                    *float64
	ReportedPlaying                        *bool
	Body                                   string
	Kind                                   *string
	VoiceJoined, VoiceMuted                bool
	FromPeerID, ToPeerID, Payload          string
	SignalIDs                              []string
}

type partyOperation struct {
	required, optional string
}

var partyOperations = map[string]partyOperation{
	"create":         {"peerId displayName platform title mediaUrl", "service posterUrl positionSec isPlaying allowParticipantControl"},
	"join":           {"code peerId displayName platform", ""},
	"preview":        {"code", ""},
	"state":          {"code peerId", ""},
	"leave":          {"code peerId", ""},
	"end":            {"code peerId", ""},
	"syncPlayback":   {"code peerId isPlaying positionSec", "baseVersion playbackRate title mediaUrl service posterUrl clientUpdatedAt"},
	"updateSettings": {"code peerId", "allowParticipantControl newHostPeerId"},
	"heartbeat":      {"code peerId", "reportedPositionSec reportedPlaying"},
	"messages":       {"code peerId", ""},
	"sendMessage":    {"code peerId body", "kind"},
	"setVoiceState":  {"code peerId voiceJoined voiceMuted", ""},
	"sendSignal":     {"code fromPeerId toPeerId kind payload", ""},
	"signals":        {"code peerId", ""},
	"ackSignals":     {"code peerId signalIds", ""},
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
	case "macos", "ios", "ipados", "android", "web":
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

func promote(ctx context.Context, tx *sql.Tx, p *Party, m Member) error {
	p.setHost(m)
	m.Role = "host"
	return saveMember(ctx, tx, m)
}

func createParty(ctx context.Context, tx *sql.Tx, subject string, a partyArgs, now int64) (Party, error) {
	author, err := a.author(subject)
	if err != nil {
		return Party{}, err
	}
	p := Party{ID: newID(), PlaybackRate: 1, StateVersion: 1, UpdatedAt: now, UpdatedBy: subject,
		UpdatedByPeerID: a.PeerID, Status: "active", CreatedAt: now}
	m := Member{ID: newID(), PeerID: a.PeerID, Author: author, Role: "host", LastSeenAt: now}
	p.setHost(m)
	if err := mediaPatch(&p, a); err != nil {
		return Party{}, err
	}
	if a.PositionSec != nil {
		p.PositionSec = *a.PositionSec
	}
	if p.PositionSec < 0 {
		return Party{}, InputError("Invalid playback position.")
	}
	if a.IsPlaying != nil {
		p.IsPlaying = *a.IsPlaying
	}
	if a.AllowParticipantControl != nil {
		p.AllowParticipantControl = *a.AllowParticipantControl
	}

	for range 32 {
		var code [6]byte
		_, _ = rand.Read(code[:])
		for i, b := range code {
			code[i] = codeAlphabet[int(b)%len(codeAlphabet)]
		}
		p.Code = string(code[:])
		data, err := json.Marshal(p)
		if err != nil {
			return Party{}, err
		}
		res, err := tx.ExecContext(ctx, "INSERT INTO watch_parties(data,id,code) VALUES(?,?,?) ON CONFLICT(code) DO NOTHING",
			string(data), p.ID, p.Code)
		if err != nil {
			return Party{}, err
		}
		if n, _ := res.RowsAffected(); n == 0 {
			continue
		}
		if err := insertMember(ctx, tx, p.ID, m); err != nil {
			return Party{}, err
		}
		return p, addMessage(ctx, tx, p.ID, author, "system", m.DisplayName+" started the watch party.", now)
	}
	return Party{}, InputError("Could not generate a party code. Try again.")
}

func joinedParty(p Party, peerID string) any {
	return map[string]string{"partyId": p.ID, "code": p.Code, "peerId": peerID}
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

	s.partyMu.Lock()
	defer s.partyMu.Unlock()
	switch name {
	case "preview", "state", "messages":
		return s.partyRead(ctx, subject, name, a)
	case "signals", "sendSignal", "ackSignals":
		return s.signalCall(ctx, subject, name, a)
	default:
		return s.partyMutation(ctx, subject, name, a)
	}
}

func lookupParty(ctx context.Context, db queryer, code string) (Party, error) {
	if !partyCode.MatchString(code) {
		return Party{}, sql.ErrNoRows
	}
	return document[Party](db.QueryRowContext(ctx, "SELECT data FROM watch_parties WHERE code=?", code))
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
		var n int
		if err := s.DB.QueryRowContext(ctx, "SELECT count(*) FROM watch_party_members WHERE party_id=?", p.ID).Scan(&n); err != nil {
			return nil, err
		}
		result := map[string]any{"code": p.Code, "title": p.Title, "hostName": p.HostName, "memberCount": n, "status": p.Status}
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
		return map[string]any{"party": p, "members": members, "serverNow": now}, err
	case "messages":
		return collect(ctx, s.DB, document[Message], `SELECT data FROM
		 (SELECT rowid,created_at,data FROM watch_party_messages WHERE party_id=?
		 ORDER BY created_at DESC,rowid DESC LIMIT 100) ORDER BY created_at,rowid`, p.ID)
	}
	return nil, nil
}

type signalMember struct {
	subject     string
	voiceJoined bool
}

type signalParty struct {
	active  bool
	members map[string]signalMember
}

func (s *Store) signalParty(ctx context.Context, code string) (signalParty, error) {
	if cached, ok := s.signalAccess[code]; ok {
		return cached, nil
	}
	p, err := lookupParty(ctx, s.DB, code)
	if errors.Is(err, sql.ErrNoRows) {
		return signalParty{}, errPartyMissing
	}
	if err != nil {
		return signalParty{}, err
	}
	members, err := collect(ctx, s.DB, document[Member], "SELECT data FROM watch_party_members WHERE party_id=?", p.ID)
	if err != nil {
		return signalParty{}, err
	}
	access := signalParty{active: p.Status == "active", members: make(map[string]signalMember, len(members))}
	for _, member := range members {
		access.members[member.PeerID] = signalMember{subject: member.Subject, voiceJoined: member.VoiceJoined}
	}
	s.signalAccess[code] = access
	return access, nil
}

func (s *Store) signalCall(ctx context.Context, subject, name string, a partyArgs) (any, error) {
	party, err := s.signalParty(ctx, a.Code)
	if err != nil {
		return nil, err
	}
	if err := validatePeer(a.PeerID); err != nil {
		return nil, err
	}
	member, ok := party.members[a.PeerID]
	if !ok || member.subject != subject {
		return nil, errPartyMembership
	}
	now := nowMS()
	switch name {
	case "signals":
		result := make([]Signal, 0)
		cutoff := now - signalTimeout.Milliseconds()
		for _, signal := range s.signals[a.Code] {
			if signal.ToPeerID == a.PeerID && signal.CreatedAt > cutoff {
				result = append(result, signal)
				if len(result) == 100 {
					break
				}
			}
		}
		return result, nil
	case "sendSignal":
		if !party.active {
			return nil, errPartyInactive
		}
		kind := *a.Kind
		switch kind {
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
		to, ok := party.members[a.ToPeerID]
		if !ok {
			return nil, InputError("The signal recipient is no longer in the watch party.")
		}
		if kind != "bye" && (!member.voiceJoined || !to.voiceJoined) {
			return nil, InputError("Both peers must join voice before exchanging signals.")
		}
		s.signals[a.Code] = append(s.signals[a.Code], Signal{newID(), a.PeerID, a.ToPeerID, kind, a.Payload, now})
		s.publish(partyTopic("signals", a.Code))
	case "ackSignals":
		ids := make(map[string]bool, len(a.SignalIDs))
		for _, id := range a.SignalIDs {
			ids[id] = true
		}
		if s.removeSignals(a.Code, func(signal Signal) bool { return signal.ToPeerID == a.PeerID && ids[signal.ID] }) {
			s.publish(partyTopic("signals", a.Code))
		}
	}
	return nil, nil
}

func (s *Store) removeSignals(code string, remove func(Signal) bool) bool {
	old := s.signals[code]
	kept := old[:0]
	for _, signal := range old {
		if !remove(signal) {
			kept = append(kept, signal)
		}
	}
	clear(old[len(kept):])
	if len(kept) == 0 {
		delete(s.signals, code)
	} else {
		s.signals[code] = kept
	}
	return len(kept) != len(old)
}

func (s *Store) partyMutation(ctx context.Context, subject, name string, a partyArgs) (any, error) {
	var p Party
	var result any
	var topics []string
	var clearIncoming, clearOutgoing string
	now := nowMS()
	err := s.transaction(ctx, func(tx *sql.Tx) error {
		var err error
		if name == "create" {
			p, err = createParty(ctx, tx, subject, a, now)
			if err != nil {
				return err
			}
			result = joinedParty(p, a.PeerID)
			topics = []string{"preview", "state", "messages", "signals"}
			return nil
		}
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
		if name == "join" {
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
				if existing.VoiceJoined {
					clearIncoming = existing.PeerID
				}
				existing.Author, existing.VoiceJoined, existing.VoiceMuted, existing.LastSeenAt = author, false, false, now
				if err := saveMember(ctx, tx, existing); err != nil {
					return err
				}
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
				if err := addMessage(ctx, tx, p.ID, author, "system", author.DisplayName+" joined the watch party.", now); err != nil {
					return err
				}
			default:
				return err
			}
			result = joinedParty(p, a.PeerID)
			topics = []string{"preview", "state", "messages", "signals"}
			return nil
		}

		m, err := ownedMember(ctx, tx, p, subject, a.PeerID)
		if err != nil {
			return err
		}
		if name != "leave" && name != "heartbeat" && p.Status != "active" {
			return errPartyInactive
		}
		if (name == "end" || name == "updateSettings") && m.Role != "host" {
			return InputError("Only the host can do this.")
		}
		switch name {
		case "leave":
			clearIncoming, clearOutgoing = m.PeerID, m.PeerID
			if _, err := tx.ExecContext(ctx, "DELETE FROM watch_party_members WHERE id=?", m.ID); err != nil {
				return err
			}
			if p.Status == "active" && m.Role == "host" {
				next, err := firstMember(ctx, tx, p.ID)
				switch {
				case errors.Is(err, sql.ErrNoRows):
					p.end(now)
				case err != nil:
					return err
				default:
					if err := promote(ctx, tx, &p, next); err != nil {
						return err
					}
				}
				if err := saveParty(ctx, tx, p); err != nil {
					return err
				}
			}
			topics = []string{"preview", "state", "messages", "signals"}
		case "end":
			p.end(now)
			if err := saveParty(ctx, tx, p); err != nil {
				return err
			}
			if err := addMessage(ctx, tx, p.ID, m.Author, "system", m.DisplayName+" ended the watch party.", now); err != nil {
				return err
			}
			topics = []string{"preview", "state", "messages"}
		case "syncPlayback":
			if !p.AllowParticipantControl && m.Role != "host" {
				return InputError("Only the host can control playback.")
			}
			if (a.MediaURL != nil || a.Title != nil) && m.Role != "host" {
				return InputError("Only the host can change the media.")
			}
			if a.BaseVersion != nil && float64(p.StateVersion) > *a.BaseVersion && p.UpdatedByPeerID != m.PeerID {
				result = playbackResult(p, false)
				return nil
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
			if err := mediaPatch(&p, a); err != nil {
				return err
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
			result = playbackResult(p, true)
			topics = []string{"state"}
			if a.Title != nil || a.MediaURL != nil || a.Service != nil || a.PosterURL != nil {
				topics = append(topics, "preview")
			}
		case "updateSettings":
			if a.NewHostPeerID != nil {
				target, err := memberByPeer(ctx, tx, p.ID, *a.NewHostPeerID)
				if errors.Is(err, sql.ErrNoRows) || (err == nil && target.LastSeenAt < now-memberTimeout.Milliseconds()) {
					return InputError("The new host must be an active member of the watch party.")
				}
				if err != nil {
					return err
				}
				if target.ID != m.ID {
					m.Role = "participant"
					if err := saveMember(ctx, tx, m); err != nil {
						return err
					}
					if err := promote(ctx, tx, &p, target); err != nil {
						return err
					}
					topics = append(topics, "preview")
				}
			}
			if a.AllowParticipantControl != nil {
				p.AllowParticipantControl = *a.AllowParticipantControl
			}
			if err := saveParty(ctx, tx, p); err != nil {
				return err
			}
			topics = append(topics, "state")
		case "heartbeat":
			if a.ReportedPositionSec != nil {
				if *a.ReportedPositionSec < 0 {
					return InputError("Invalid playback position.")
				}
				m.ReportedPositionSec = a.ReportedPositionSec
			}
			if a.ReportedPlaying != nil {
				m.ReportedPlaying = a.ReportedPlaying
			}
			m.LastSeenAt = now
			if err := saveMember(ctx, tx, m); err != nil {
				return err
			}
			topics = []string{"state"}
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
			if err := addMessage(ctx, tx, p.ID, m.Author, kind, body, now); err != nil {
				return err
			}
			topics = []string{"messages"}
		case "setVoiceState":
			m.VoiceJoined, m.VoiceMuted, m.LastSeenAt = a.VoiceJoined, a.VoiceMuted, now
			if err := saveMember(ctx, tx, m); err != nil {
				return err
			}
			if !m.VoiceJoined {
				clearIncoming = m.PeerID
			}
			topics = []string{"state"}
		}
		return nil
	})
	if err != nil {
		return nil, err
	}
	switch name {
	case "create", "join", "leave", "end", "setVoiceState":
		delete(s.signalAccess, p.Code)
	}
	if (clearIncoming != "" || clearOutgoing != "") && s.removeSignals(p.Code, func(signal Signal) bool {
		return signal.ToPeerID == clearIncoming || signal.FromPeerID == clearOutgoing
	}) {
		topics = append(topics, "signals")
	}
	for _, topic := range topics {
		s.publish(partyTopic(topic, p.Code))
	}
	return result, nil
}

func playbackResult(p Party, applied bool) any {
	return map[string]any{"stateVersion": p.StateVersion, "updatedAt": p.UpdatedAt, "applied": applied}
}

func (s *Store) PruneParties(ctx context.Context) error {
	s.partyMu.Lock()
	defer s.partyMu.Unlock()
	now := nowMS()
	memberCutoff := now - memberTimeout.Milliseconds()
	dayCutoff := now - partyRetention.Milliseconds()
	touched := make(map[string]string)
	type expiredMember struct {
		Member
		PartyID, Code string
	}
	var stale []expiredMember
	var removed []Party
	err := s.transaction(ctx, func(tx *sql.Tx) error {
		var err error
		stale, err = collect(ctx, tx, func(row scanner) (expiredMember, error) {
			var m expiredMember
			var raw []byte
			err := row.Scan(&raw, &m.PartyID, &m.Code)
			if err == nil {
				err = json.Unmarshal(raw, &m.Member)
			}
			return m, err
		}, `SELECT m.data,m.party_id,p.code FROM watch_party_members m JOIN watch_parties p ON p.id=m.party_id
		 WHERE m.last_seen_at<? ORDER BY m.last_seen_at LIMIT 100`, memberCutoff)
		if err != nil {
			return err
		}
		hosts := make(map[string]string)
		for _, m := range stale {
			if _, err := tx.ExecContext(ctx, "DELETE FROM watch_party_members WHERE id=?", m.ID); err != nil {
				return err
			}
			touched[m.PartyID] = m.Code
			if m.Role == "host" {
				hosts[m.PartyID] = m.Code
			}
		}
		for id, code := range hosts {
			p, err := lookupParty(ctx, tx, code)
			if err != nil {
				return err
			}
			if p.Status != "active" {
				continue
			}
			next, err := firstMember(ctx, tx, id)
			if errors.Is(err, sql.ErrNoRows) {
				continue
			}
			if err != nil {
				return err
			}
			if err := promote(ctx, tx, &p, next); err != nil {
				return err
			}
			if err := saveParty(ctx, tx, p); err != nil {
				return err
			}
		}
		idle, err := collect(ctx, tx, document[Party], `SELECT data FROM watch_parties p WHERE status='active'
		  AND created_at>=? AND updated_at<? AND NOT EXISTS
		   (SELECT 1 FROM watch_party_members m WHERE m.party_id=p.id) LIMIT 200`, dayCutoff, now-emptyPartyTimeout.Milliseconds())
		if err != nil {
			return err
		}
		old, err := collect(ctx, tx, document[Party], `SELECT data FROM watch_parties p WHERE status='active'
		  AND created_at<? AND NOT EXISTS
		   (SELECT 1 FROM watch_party_members m WHERE m.party_id=p.id AND m.last_seen_at>=?) LIMIT 200`, dayCutoff, memberCutoff)
		if err != nil {
			return err
		}
		for _, p := range append(idle, old...) {
			p.end(now)
			if err := saveParty(ctx, tx, p); err != nil {
				return err
			}
			touched[p.ID] = p.Code
		}
		ended, err := collect(ctx, tx, document[Party], `SELECT data FROM watch_parties WHERE status='ended'
		  AND coalesce(ended_at,updated_at)<? ORDER BY ended_at LIMIT 5`, dayCutoff)
		if err != nil {
			return err
		}
		for _, p := range ended {
			childrenRemain := false
			for _, table := range []string{"watch_party_members", "watch_party_messages"} {
				result, err := tx.ExecContext(ctx, "DELETE FROM "+table+" WHERE rowid IN (SELECT rowid FROM "+table+
					" WHERE party_id=? ORDER BY rowid LIMIT 10)", p.ID)
				if err != nil {
					return err
				}
				if n, _ := result.RowsAffected(); n == 10 {
					childrenRemain = true
				}
			}
			if !childrenRemain {
				if _, err := tx.ExecContext(ctx, "DELETE FROM watch_parties WHERE id=?", p.ID); err != nil {
					return err
				}
				removed = append(removed, p)
			}
			touched[p.ID] = p.Code
		}
		return nil
	})
	for code := range s.signals {
		if s.removeSignals(code, func(signal Signal) bool { return signal.CreatedAt <= now-signalTimeout.Milliseconds() }) {
			s.publish(partyTopic("signals", code))
		}
	}
	if err != nil {
		return err
	}
	for _, m := range stale {
		s.removeSignals(m.Code, func(signal Signal) bool { return signal.ToPeerID == m.PeerID || signal.FromPeerID == m.PeerID })
	}
	for _, p := range removed {
		delete(s.signals, p.Code)
	}
	for _, code := range touched {
		delete(s.signalAccess, code)
		for _, name := range []string{"preview", "state", "messages", "signals"} {
			s.publish(partyTopic(name, code))
		}
	}
	return nil
}
