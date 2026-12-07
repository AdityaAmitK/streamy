package server

import (
	"context"
	"encoding/json"
	"errors"
	"io"
	"log"
	"net/http"
	"strings"
	"time"

	"streamy/backend/internal/adguard"
	"streamy/backend/internal/auth"
	"streamy/backend/internal/config"
	"streamy/backend/internal/realtime"
	"streamy/backend/internal/relay"
	"streamy/backend/internal/store"
)

type Server struct {
	cfg     config.Config
	auth    *auth.Verifier
	db      *store.Store
	hub     *realtime.Hub
	adguard *adguard.Service
}

func New(cfg config.Config, db *store.Store) *Server {
	verifier := auth.NewVerifier(cfg.FirebaseProjectID, cfg.FirebaseWebAPIKey, cfg.PhoneVerificationEnabled)
	if cfg.FirebaseServiceAccount != "" {
		if err := verifier.ConfigureAdmin(cfg.FirebaseServiceAccount); err != nil {
			log.Printf("Account deletion falls back to recent sign-in: %v", err)
		}
	}
	if cfg.AppleSignInKey != "" && cfg.AppleSignInKeyID != "" && cfg.APNSTeamID != "" {
		if err := verifier.ConfigureApple(cfg.APNSTeamID, cfg.AppleSignInKeyID, cfg.AppleClientID, cfg.AppleSignInKey); err != nil {
			log.Printf("Sign in with Apple token revocation is off: %v", err)
		}
	}
	s := &Server{cfg: cfg, auth: verifier, db: db, adguard: adguard.NewService(cfg.AdGuardDir)}
	s.hub = realtime.New(db, verifier, cfg.CORSOrigins, s.callRPC)
	db.Notify = s.hub.Publish
	return s
}

func (s *Server) CloseRealtime() { s.hub.Close() }

func (s *Server) Handler() http.Handler {
	mux := http.NewServeMux()
	proxy := relay.New(s.cfg, s.db)
	mux.HandleFunc("GET /healthz", func(w http.ResponseWriter, _ *http.Request) {
		writeJSON(w, http.StatusOK, map[string]bool{"ok": true})
	})
	mux.HandleFunc("GET /v1/auth/config", s.authConfig)
	mux.HandleFunc("POST /v1/auth/native-code", s.nativeCode)
	mux.HandleFunc("POST /v1/auth/token", s.token)
	mux.HandleFunc("POST /v1/auth/refresh", s.refresh)
	mux.HandleFunc("POST /v1/rpc", s.rpc)
	mux.HandleFunc("POST /v1/account/delete", s.deleteAccount)
	mux.HandleFunc("POST /v1/account/apple-token", s.saveAppleToken)
	mux.HandleFunc("POST /v1/track", s.track)
	mux.Handle("GET /v1/ws", s.hub)
	mux.HandleFunc("GET /v1/adguard/bundle", s.adguard.ServeBundle)
	mux.HandleFunc("GET /tmdb/3/", proxy.TMDB)
	mux.HandleFunc("GET /motn/shows/", s.requireAuth(proxy.MOTN))
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.Header().Add("Vary", "Origin")
		origin := r.Header.Get("Origin")
		if s.cfg.CORSOrigins[origin] {
			w.Header().Set("Access-Control-Allow-Origin", origin)
			w.Header().Set("Access-Control-Allow-Methods", "GET, POST, OPTIONS")
			w.Header().Set("Access-Control-Allow-Headers", "Content-Type, Authorization")
		}
		if r.Method == http.MethodOptions {
			w.WriteHeader(http.StatusNoContent)
			return
		}
		mux.ServeHTTP(w, r)
	})
}

func writeJSON(w http.ResponseWriter, status int, value any) {
	w.Header().Set("Content-Type", "application/json")
	w.Header().Set("Cache-Control", "no-store")
	w.WriteHeader(status)
	_ = json.NewEncoder(w).Encode(value)
}

func fail(w http.ResponseWriter, status int, err error) {
	body := map[string]string{"error": err.Error()}
	if errors.Is(err, auth.ErrPhoneVerificationNeeded) {
		status = http.StatusForbidden
		body["code"] = "phone_verification_required"
	} else if errors.Is(err, auth.ErrUnauthenticated) {
		status = http.StatusUnauthorized
	} else if errors.Is(err, auth.ErrRecentSignInRequired) {
		status = http.StatusForbidden
		body["code"] = "recent_sign_in_required"
	} else if errors.Is(err, auth.ErrAuthNotConfigured) {
		status = http.StatusServiceUnavailable
	}
	writeJSON(w, status, body)
}

func readBody(w http.ResponseWriter, r *http.Request, dst any, required ...string) bool {
	limit := int64(64 << 10)
	if r.URL.Path == "/v1/rpc" {
		limit = 8 << 20
	}
	body, err := io.ReadAll(http.MaxBytesReader(w, r.Body, limit))
	if err != nil {
		var max *http.MaxBytesError
		if errors.As(err, &max) {
			fail(w, http.StatusRequestEntityTooLarge, errors.New("Request body is too large."))
		} else {
			fail(w, http.StatusBadRequest, errors.New("Could not read request body."))
		}
		return false
	}
	if len(body) == 0 {
		fail(w, http.StatusBadRequest, errors.New("Missing request body."))
		return false
	}
	if err := store.Decode(body, dst, required...); err != nil {
		fail(w, http.StatusBadRequest, err)
		return false
	}
	return true
}

func (s *Server) authConfig(w http.ResponseWriter, _ *http.Request) {
	writeJSON(w, http.StatusOK, map[string]any{
		"firebase": map[string]string{
			"apiKey": s.cfg.FirebaseWebAPIKey, "authDomain": s.cfg.FirebaseAuthDomain,
			"projectId": s.cfg.FirebaseProjectID, "appId": s.cfg.FirebaseAppID,
		},
		"phoneVerificationEnabled": s.cfg.PhoneVerificationEnabled,
		"webAuthUrl":               strings.TrimRight(s.cfg.WebOrigin, "/") + "/auth/native",
	})
}

func (s *Server) nativeCode(w http.ResponseWriter, r *http.Request) {
	var body struct{ IDToken, RefreshToken, Challenge string }
	if !readBody(w, r, &body, "idToken", "refreshToken", "challenge") {
		return
	}
	code, err := s.auth.CreateNativeCode(r.Context(), body.IDToken, body.RefreshToken, body.Challenge)
	if err != nil {
		fail(w, http.StatusBadRequest, err)
		return
	}
	writeJSON(w, http.StatusOK, map[string]string{"code": code})
}

func (s *Server) token(w http.ResponseWriter, r *http.Request) {
	var body struct{ Code, CodeVerifier string }
	if !readBody(w, r, &body, "code", "codeVerifier") {
		return
	}
	reply, err := s.auth.ExchangeNativeCode(body.Code, body.CodeVerifier)
	if err != nil {
		fail(w, http.StatusBadRequest, err)
		return
	}
	writeJSON(w, http.StatusOK, reply)
}

func (s *Server) refresh(w http.ResponseWriter, r *http.Request) {
	var body struct{ RefreshToken string }
	if !readBody(w, r, &body, "refreshToken") {
		return
	}
	if strings.TrimSpace(body.RefreshToken) == "" {
		fail(w, http.StatusBadRequest, errors.New("Missing refresh token."))
		return
	}
	reply, status, err := s.auth.Refresh(r.Context(), body.RefreshToken)
	if err != nil {
		fail(w, status, err)
		return
	}
	writeJSON(w, http.StatusOK, reply)
}

// saveAppleToken exchanges the one-time Sign in with Apple authorization code from a sign-in for a refresh token and
// keeps it, so deleting the account later can revoke the Apple tokens without asking the person to sign in again.
func (s *Server) saveAppleToken(w http.ResponseWriter, r *http.Request) {
	identity, ok := s.bearerIdentity(w, r)
	if !ok {
		return
	}
	var body struct {
		AuthorizationCode string `json:"authorizationCode"`
	}
	if !readBody(w, r, &body) {
		return
	}
	code := strings.TrimSpace(body.AuthorizationCode)
	if code == "" || !s.auth.AppleConfigured() {
		writeJSON(w, http.StatusOK, map[string]bool{"saved": false})
		return
	}
	refresh, err := s.auth.ExchangeAppleCode(r.Context(), code)
	if err == nil {
		err = s.db.SaveAppleToken(r.Context(), identity.Subject, refresh)
	}
	if err != nil {
		log.Printf("Apple token for %s: %v", identity.Subject, err)
		fail(w, http.StatusBadGateway, errors.New("Sign in with Apple couldn't be linked. Try again."))
		return
	}
	writeJSON(w, http.StatusOK, map[string]bool{"saved": true})
}

func (s *Server) bearerIdentity(w http.ResponseWriter, r *http.Request) (auth.Identity, bool) {
	token := strings.Fields(r.Header.Get("Authorization"))
	if len(token) != 2 || !strings.EqualFold(token[0], "Bearer") {
		fail(w, http.StatusUnauthorized, auth.ErrUnauthenticated)
		return auth.Identity{}, false
	}
	identity, err := s.auth.VerifyToken(r.Context(), token[1], false)
	if err != nil {
		fail(w, http.StatusUnauthorized, err)
		return auth.Identity{}, false
	}
	return identity, true
}

// deleteAccount permanently deletes the signed-in account. With the Firebase service account configured the user is
// deleted server-side, so no fresh sign-in is needed; otherwise Firebase only deletes accounts signed in during the
// last few minutes, which is checked first. Sign in with Apple tokens are revoked (the kept refresh token, or a fresh
// authorization code the app sends), Streamy's data is deleted and recorded as deleted, and last the Firebase user
// goes. A request that fails part-way can be sent again: a deleted account may still call this.
func (s *Server) deleteAccount(w http.ResponseWriter, r *http.Request) {
	token := strings.Fields(r.Header.Get("Authorization"))
	if len(token) != 2 || !strings.EqualFold(token[0], "Bearer") {
		fail(w, http.StatusUnauthorized, auth.ErrUnauthenticated)
		return
	}
	var body struct {
		AppleAuthorizationCode string `json:"appleAuthorizationCode"`
	}
	if !readBody(w, r, &body) {
		return
	}
	identity, err := s.auth.VerifyToken(r.Context(), token[1], false)
	if err != nil {
		fail(w, http.StatusUnauthorized, err)
		return
	}
	admin := s.auth.CanDeleteWithoutSignIn()
	if !admin && time.Since(identity.AuthTime) > 4*time.Minute {
		fail(w, http.StatusForbidden, auth.ErrRecentSignInRequired)
		return
	}
	// Best effort: a revocation failure must not keep the account.
	if refresh := s.db.AppleToken(r.Context(), identity.Subject); refresh != "" {
		if err := s.auth.RevokeAppleRefreshToken(r.Context(), refresh); err != nil {
			log.Printf("Account deletion for %s: %v", identity.Subject, err)
		}
	} else if code := strings.TrimSpace(body.AppleAuthorizationCode); code != "" {
		if s.auth.AppleConfigured() {
			refresh, err := s.auth.ExchangeAppleCode(r.Context(), code)
			if err == nil {
				err = s.auth.RevokeAppleRefreshToken(r.Context(), refresh)
			}
			if err != nil {
				log.Printf("Account deletion for %s: %v", identity.Subject, err)
			}
		} else if err := s.auth.RevokeAppleToken(r.Context(), token[1], code); err != nil {
			log.Printf("Account deletion: %v", err)
		}
	}
	if err := s.db.DeleteAccount(r.Context(), identity.Subject); err != nil {
		log.Printf("Account deletion for %s: %v", identity.Subject, err)
		fail(w, http.StatusInternalServerError, errors.New("Your account couldn't be deleted. Try again."))
		return
	}
	if admin {
		err = s.auth.DeleteUserByID(r.Context(), identity.Subject)
	} else {
		err = s.auth.DeleteUser(r.Context(), token[1])
	}
	if err != nil {
		log.Printf("Account deletion for %s: %v", identity.Subject, err)
		if errors.Is(err, auth.ErrRecentSignInRequired) {
			fail(w, http.StatusForbidden, err)
		} else {
			fail(w, http.StatusBadGateway, errors.New("Your data was deleted, but the sign-in account couldn't be removed. Try again."))
		}
		return
	}
	writeJSON(w, http.StatusOK, map[string]bool{"deleted": true})
}

func (s *Server) track(w http.ResponseWriter, r *http.Request) {
	var body struct {
		Event string `json:"event"`
		Path  string `json:"path"`
	}
	if !readBody(w, r, &body, "event") {
		return
	}
	if err := s.db.TrackEvent(r.Context(), body.Event, body.Path); err != nil {
		fail(w, http.StatusBadRequest, err)
		return
	}
	writeJSON(w, http.StatusOK, map[string]bool{"ok": true})
}

func (s *Server) requireAuth(next http.HandlerFunc) http.HandlerFunc {
	return func(w http.ResponseWriter, r *http.Request) {
		token := strings.Fields(r.Header.Get("Authorization"))
		if len(token) != 2 || !strings.EqualFold(token[0], "Bearer") {
			fail(w, http.StatusUnauthorized, auth.ErrUnauthenticated)
			return
		}
		identity, err := s.auth.VerifyToken(r.Context(), token[1], false)
		if err != nil {
			fail(w, http.StatusUnauthorized, err)
			return
		}
		if identity.Subject == "" || !time.Now().Before(identity.ExpiresAt) {
			fail(w, http.StatusUnauthorized, auth.ErrUnauthenticated)
			return
		}
		if err := s.auth.RequireVerifiedPhone(identity); err != nil {
			fail(w, http.StatusForbidden, err)
			return
		}
		next(w, r)
	}
}

func (s *Server) rpc(w http.ResponseWriter, r *http.Request) {
	var body struct {
		Fn   string
		Args json.RawMessage
	}
	token := strings.Fields(r.Header.Get("Authorization"))
	if len(token) != 2 || !strings.EqualFold(token[0], "Bearer") {
		fail(w, http.StatusUnauthorized, auth.ErrUnauthenticated)
		return
	}
	if !readBody(w, r, &body, "fn") {
		return
	}
	identity, err := s.auth.VerifyToken(r.Context(), token[1], false)
	if err != nil {
		fail(w, http.StatusUnauthorized, err)
		return
	}
	value, err := s.callRPC(r.Context(), identity, body.Fn, body.Args)
	if err != nil {
		if store.IsInputError(err) {
			fail(w, http.StatusBadRequest, err)
		} else {
			fail(w, http.StatusInternalServerError, err)
		}
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{"value": value})
}

func (s *Server) callRPC(ctx context.Context, identity auth.Identity, fn string, args json.RawMessage) (any, error) {
	if identity.Subject == "" || !time.Now().Before(identity.ExpiresAt) {
		return nil, auth.ErrUnauthenticated
	}
	if fn != "users:me" {
		if err := s.auth.RequireVerifiedPhone(identity); err != nil {
			return nil, err
		}
	}
	if fn == "watchParty:getIceServers" {
		if err := store.Decode(args, &struct{}{}); err != nil {
			return nil, err
		}
		return s.iceServers(), nil
	}
	if fn == "admin:analytics" {
		email := strings.ToLower(strings.TrimSpace(identity.Email))
		if email == "" || !s.cfg.AdminEmails[email] {
			return nil, store.InputError("Admin access required.")
		}
		return s.db.AdminAnalytics(ctx)
	}
	value, err := s.db.Call(ctx, identity, fn, args)
	if err == nil || store.IsInputError(err) {
		return value, err
	}
	log.Printf("RPC %q: %v", fn, err)
	return nil, errors.New("Request failed.")
}

func (s *Server) iceServers() map[string]any {
	ice := []map[string]any{
		{"urls": "stun:stun.l.google.com:19302"},
		{"urls": "stun:stun1.l.google.com:19302"},
	}
	if len(s.cfg.TURNURLs) > 0 && s.cfg.TURNUsername != "" && s.cfg.TURNCredential != "" {
		ice = append(ice, map[string]any{"urls": s.cfg.TURNURLs, "username": s.cfg.TURNUsername, "credential": s.cfg.TURNCredential})
	}
	return map[string]any{"iceServers": ice}
}
