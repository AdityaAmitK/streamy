package auth

import (
	"context"
	"crypto"
	"crypto/rand"
	"crypto/rsa"
	"crypto/sha256"
	"crypto/x509"
	"encoding/base64"
	"encoding/json"
	"encoding/pem"
	"errors"
	"fmt"
	"io"
	"net/http"
	"net/url"
	"regexp"
	"strconv"
	"strings"
	"sync"
	"time"
)

const firebaseCertsURL = "https://www.googleapis.com/robot/v1/metadata/x509/securetoken@system.gserviceaccount.com"

var pkceVerifier = regexp.MustCompile(`^[A-Za-z0-9._~-]{43,128}$`)

var (
	ErrUnauthenticated         = errors.New("Not signed in.")
	ErrPhoneVerificationNeeded = errors.New("Phone verification required.")
	ErrAuthNotConfigured       = errors.New("Sign-in is not configured.")
)

type Identity struct {
	Subject       string    `json:"id"`
	Email         string    `json:"email"`
	Name          string    `json:"name,omitempty"`
	PhoneNumber   string    `json:"phoneNumber,omitempty"`
	EmailVerified bool      `json:"emailVerified,omitempty"`
	ExpiresAt     time.Time `json:"-"`
	// When the person last actually signed in (refreshing tokens keeps it).
	AuthTime time.Time `json:"-"`
}

type SessionReply struct {
	AccessToken  string   `json:"accessToken"`
	RefreshToken string   `json:"refreshToken"`
	User         Identity `json:"user"`
}

type nativeCodeEntry struct {
	Session   SessionReply
	Challenge string
	ExpiresAt time.Time
}

// Verifier validates Firebase ID tokens locally using Google's cached X.509 certificates,
// exchanges native PKCE codes, and refreshes Firebase tokens.
type Verifier struct {
	projectID                string
	webAPIKey                string
	phoneVerificationEnabled bool
	httpClient               *http.Client

	certMu      sync.RWMutex
	certRefresh sync.Mutex
	certs       map[string]*rsa.PublicKey
	certsExpiry time.Time

	codeMu sync.Mutex
	codes  map[string]nativeCodeEntry

	admin admin
}

func NewVerifier(projectID, webAPIKey string, phoneVerificationEnabled bool) *Verifier {
	return &Verifier{
		projectID:                projectID,
		webAPIKey:                webAPIKey,
		phoneVerificationEnabled: phoneVerificationEnabled,
		httpClient:               &http.Client{Timeout: 10 * time.Second},
		certs:                    make(map[string]*rsa.PublicKey),
		codes:                    make(map[string]nativeCodeEntry),
	}
}

func (v *Verifier) PhoneVerificationEnabled() bool {
	return v.phoneVerificationEnabled
}

func (v *Verifier) RequireVerifiedPhone(id Identity) error {
	if v.phoneVerificationEnabled && strings.TrimSpace(id.PhoneNumber) == "" {
		return ErrPhoneVerificationNeeded
	}
	return nil
}

// VerifyToken checks a Firebase ID token locally in memory (zero network call on warm cache).
func (v *Verifier) VerifyToken(ctx context.Context, rawToken string, requirePhone bool) (Identity, error) {
	if v.projectID == "" {
		return Identity{}, ErrAuthNotConfigured
	}
	parts := strings.Split(strings.TrimSpace(rawToken), ".")
	if len(parts) != 3 {
		return Identity{}, ErrUnauthenticated
	}

	headerBytes, err := base64.RawURLEncoding.DecodeString(parts[0])
	if err != nil {
		return Identity{}, ErrUnauthenticated
	}
	var header struct {
		Alg string `json:"alg"`
		Kid string `json:"kid"`
	}
	if err := json.Unmarshal(headerBytes, &header); err != nil || header.Alg != "RS256" || header.Kid == "" {
		return Identity{}, ErrUnauthenticated
	}

	pubKey, err := v.publicKey(ctx, header.Kid)
	if err != nil {
		return Identity{}, ErrUnauthenticated
	}

	sigBytes, err := base64.RawURLEncoding.DecodeString(parts[2])
	if err != nil {
		return Identity{}, ErrUnauthenticated
	}
	digest := sha256.Sum256([]byte(parts[0] + "." + parts[1]))
	if err := rsa.VerifyPKCS1v15(pubKey, crypto.SHA256, digest[:], sigBytes); err != nil {
		return Identity{}, ErrUnauthenticated
	}

	payloadBytes, err := base64.RawURLEncoding.DecodeString(parts[1])
	if err != nil {
		return Identity{}, ErrUnauthenticated
	}
	var claims struct {
		Sub           string `json:"sub"`
		Aud           string `json:"aud"`
		Iss           string `json:"iss"`
		Exp           int64  `json:"exp"`
		Iat           int64  `json:"iat"`
		AuthTime      int64  `json:"auth_time"`
		Email         string `json:"email"`
		EmailVerified bool   `json:"email_verified"`
		Name          string `json:"name"`
		PhoneNumber   string `json:"phone_number"`
	}
	if err := json.Unmarshal(payloadBytes, &claims); err != nil {
		return Identity{}, ErrUnauthenticated
	}

	now := time.Now().Unix()
	expectedIssuer := "https://securetoken.google.com/" + v.projectID
	if claims.Sub == "" || claims.Aud != v.projectID || claims.Iss != expectedIssuer {
		return Identity{}, ErrUnauthenticated
	}
	if claims.Exp <= now || claims.Iat > now+300 {
		return Identity{}, ErrUnauthenticated
	}

	id := Identity{
		Subject:       claims.Sub,
		Email:         claims.Email,
		Name:          claims.Name,
		PhoneNumber:   claims.PhoneNumber,
		EmailVerified: claims.EmailVerified,
		ExpiresAt:     time.Unix(claims.Exp, 0),
		AuthTime:      time.Unix(claims.AuthTime, 0),
	}
	if requirePhone {
		return id, v.RequireVerifiedPhone(id)
	}
	return id, nil
}

func (v *Verifier) publicKey(ctx context.Context, kid string) (*rsa.PublicKey, error) {
	key, fresh := v.cachedKey(kid)
	if !fresh {
		v.certRefresh.Lock()
		defer v.certRefresh.Unlock()
		key, fresh = v.cachedKey(kid)
		if !fresh {
			if err := v.refreshCerts(ctx); err != nil {
				return nil, err
			}
			key, _ = v.cachedKey(kid)
		}
	}
	if key == nil {
		return nil, errors.New("unknown kid")
	}
	return key, nil
}

func (v *Verifier) cachedKey(kid string) (*rsa.PublicKey, bool) {
	v.certMu.RLock()
	defer v.certMu.RUnlock()
	return v.certs[kid], time.Now().Before(v.certsExpiry)
}

func (v *Verifier) refreshCerts(ctx context.Context) error {
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, firebaseCertsURL, nil)
	if err != nil {
		return err
	}
	resp, err := v.httpClient.Do(req)
	if err != nil {
		return err
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		return fmt.Errorf("firebase certs status %d", resp.StatusCode)
	}
	var raw map[string]string
	if err := json.NewDecoder(io.LimitReader(resp.Body, 1<<20)).Decode(&raw); err != nil {
		return err
	}
	parsed := make(map[string]*rsa.PublicKey, len(raw))
	for kid, pemStr := range raw {
		block, _ := pem.Decode([]byte(pemStr))
		if block == nil {
			continue
		}
		cert, err := x509.ParseCertificate(block.Bytes)
		if err != nil {
			continue
		}
		if pub, ok := cert.PublicKey.(*rsa.PublicKey); ok {
			parsed[kid] = pub
		}
	}

	ttl := 30 * time.Minute
	if cc := resp.Header.Get("Cache-Control"); cc != "" {
		for _, part := range strings.Split(cc, ",") {
			part = strings.TrimSpace(part)
			if strings.HasPrefix(part, "max-age=") {
				if sec, err := strconv.Atoi(strings.TrimPrefix(part, "max-age=")); err == nil && sec > 60 {
					ttl = time.Duration(sec) * time.Second
				}
			}
		}
	}

	v.certMu.Lock()
	v.certs = parsed
	v.certsExpiry = time.Now().Add(ttl)
	v.certMu.Unlock()
	return nil
}

// CreateNativeCode validates a Firebase ID token from the hosted web auth bridge and binds
// a short-lived one-time code to the native client's PKCE S256 challenge.
func (v *Verifier) CreateNativeCode(ctx context.Context, idToken, refreshToken, challenge string) (string, error) {
	if strings.TrimSpace(refreshToken) == "" || strings.TrimSpace(challenge) == "" {
		return "", errors.New("Missing sign-in parameters.")
	}
	decoded, err := base64.RawURLEncoding.Strict().DecodeString(challenge)
	if err != nil || len(decoded) != sha256.Size {
		return "", errors.New("Invalid sign-in challenge.")
	}
	identity, err := v.VerifyToken(ctx, idToken, true)
	if err != nil {
		return "", err
	}
	var buf [32]byte
	if _, err := rand.Read(buf[:]); err != nil {
		return "", err
	}
	code := base64.RawURLEncoding.EncodeToString(buf[:])

	now := time.Now()
	v.codeMu.Lock()
	for k, entry := range v.codes {
		if now.After(entry.ExpiresAt) {
			delete(v.codes, k)
		}
	}
	v.codes[code] = nativeCodeEntry{
		Session: SessionReply{
			AccessToken:  idToken,
			RefreshToken: refreshToken,
			User:         identity,
		},
		Challenge: challenge,
		ExpiresAt: now.Add(2 * time.Minute),
	}
	v.codeMu.Unlock()
	return code, nil
}

// ExchangeNativeCode verifies the PKCE verifier and consumes the one-time code.
func (v *Verifier) ExchangeNativeCode(code, codeVerifier string) (SessionReply, error) {
	if !pkceVerifier.MatchString(codeVerifier) {
		return SessionReply{}, errors.New("Invalid sign-in verification.")
	}
	v.codeMu.Lock()
	entry, ok := v.codes[code]
	if ok {
		delete(v.codes, code)
	}
	v.codeMu.Unlock()

	if !ok || time.Now().After(entry.ExpiresAt) {
		return SessionReply{}, errors.New("This sign-in link expired. Try signing in again.")
	}
	sum := sha256.Sum256([]byte(codeVerifier))
	expected := base64.RawURLEncoding.EncodeToString(sum[:])
	if expected != entry.Challenge {
		return SessionReply{}, errors.New("Invalid sign-in verification.")
	}
	return entry.Session, nil
}

// Refresh exchanges a Firebase refresh token for a fresh ID token via Google's Secure Token API.
func (v *Verifier) Refresh(ctx context.Context, refreshToken string) (SessionReply, int, error) {
	if v.webAPIKey == "" || v.projectID == "" {
		return SessionReply{}, http.StatusServiceUnavailable, ErrAuthNotConfigured
	}
	form := url.Values{
		"grant_type":    {"refresh_token"},
		"refresh_token": {refreshToken},
	}
	endpoint := "https://securetoken.googleapis.com/v1/token?key=" + url.QueryEscape(v.webAPIKey)
	req, err := http.NewRequestWithContext(ctx, http.MethodPost, endpoint, strings.NewReader(form.Encode()))
	if err != nil {
		return SessionReply{}, http.StatusInternalServerError, err
	}
	req.Header.Set("Content-Type", "application/x-www-form-urlencoded")

	resp, err := v.httpClient.Do(req)
	if err != nil {
		return SessionReply{}, http.StatusBadGateway, errors.New("Sign-in service failed.")
	}
	defer resp.Body.Close()
	body, _ := io.ReadAll(io.LimitReader(resp.Body, 1<<20))
	if resp.StatusCode != http.StatusOK {
		if resp.StatusCode == http.StatusBadRequest || resp.StatusCode == http.StatusUnauthorized || resp.StatusCode == http.StatusForbidden {
			return SessionReply{}, http.StatusUnauthorized, errors.New("Sign-in expired. Sign in again.")
		}
		return SessionReply{}, http.StatusBadGateway, errors.New("Sign-in service failed.")
	}

	var raw struct {
		IDToken      string `json:"id_token"`
		RefreshToken string `json:"refresh_token"`
	}
	if err := json.Unmarshal(body, &raw); err != nil || raw.IDToken == "" {
		return SessionReply{}, http.StatusBadGateway, errors.New("Sign-in service failed.")
	}
	identity, err := v.VerifyToken(ctx, raw.IDToken, false)
	if err != nil {
		return SessionReply{}, http.StatusUnauthorized, errors.New("Sign-in expired. Sign in again.")
	}
	return SessionReply{
		AccessToken:  raw.IDToken,
		RefreshToken: raw.RefreshToken,
		User:         identity,
	}, http.StatusOK, nil
}

// ErrRecentSignInRequired means Firebase only deletes an account shortly after its owner signed in.
var ErrRecentSignInRequired = errors.New("For your security, sign in again before deleting your account.")

// identityToolkit posts to Firebase Auth's REST API with the project's web API key.
func (v *Verifier) identityToolkit(ctx context.Context, path string, body map[string]any) ([]byte, int, error) {
	if v.webAPIKey == "" {
		return nil, 0, ErrAuthNotConfigured
	}
	payload, err := json.Marshal(body)
	if err != nil {
		return nil, 0, err
	}
	endpoint := "https://identitytoolkit.googleapis.com/" + path + "?key=" + url.QueryEscape(v.webAPIKey)
	req, err := http.NewRequestWithContext(ctx, http.MethodPost, endpoint, strings.NewReader(string(payload)))
	if err != nil {
		return nil, 0, err
	}
	req.Header.Set("Content-Type", "application/json")
	resp, err := v.httpClient.Do(req)
	if err != nil {
		return nil, 0, err
	}
	defer resp.Body.Close()
	data, _ := io.ReadAll(io.LimitReader(resp.Body, 1<<20))
	return data, resp.StatusCode, nil
}

// RevokeAppleToken revokes the Sign in with Apple tokens behind an authorization code, as Apple requires when an
// account is deleted. Needs the Apple provider's Team ID, Key ID and private key set in the Firebase console.
func (v *Verifier) RevokeAppleToken(ctx context.Context, idToken, authorizationCode string) error {
	data, status, err := v.identityToolkit(ctx, "v2/accounts:revokeToken", map[string]any{
		"providerId": "apple.com", "tokenType": "CODE", "token": authorizationCode, "idToken": idToken,
	})
	if err != nil {
		return err
	}
	if status != http.StatusOK {
		return fmt.Errorf("apple token revocation failed (%d): %s", status, firebaseErrorMessage(data))
	}
	return nil
}

// DeleteUser deletes the Firebase account behind a fresh ID token.
func (v *Verifier) DeleteUser(ctx context.Context, idToken string) error {
	data, status, err := v.identityToolkit(ctx, "v1/accounts:delete", map[string]any{"idToken": idToken})
	if err != nil {
		return err
	}
	if status == http.StatusOK {
		return nil
	}
	switch message := firebaseErrorMessage(data); {
	case strings.HasPrefix(message, "CREDENTIAL_TOO_OLD_LOGIN_AGAIN"), strings.HasPrefix(message, "TOKEN_EXPIRED"):
		return ErrRecentSignInRequired
	case strings.HasPrefix(message, "USER_NOT_FOUND"):
		return nil
	default:
		return fmt.Errorf("firebase account deletion failed (%d): %s", status, message)
	}
}

func firebaseErrorMessage(data []byte) string {
	var reply struct {
		Error struct {
			Message string `json:"message"`
		} `json:"error"`
	}
	_ = json.Unmarshal(data, &reply)
	return reply.Error.Message
}
