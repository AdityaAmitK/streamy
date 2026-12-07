package auth

import (
	"context"
	"crypto"
	"crypto/ecdsa"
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
	"os"
	"strings"
	"sync"
	"time"
)

const (
	googleTokenURL = "https://oauth2.googleapis.com/token"
	appleTokenURL  = "https://appleid.apple.com/auth/token"
	appleRevokeURL = "https://appleid.apple.com/auth/revoke"
)

// admin holds the server credentials that delete Firebase users and revoke Sign in with Apple tokens without asking
// the person to sign in again.
type admin struct {
	mu          sync.Mutex
	clientEmail string
	key         *rsa.PrivateKey
	token       string
	expires     time.Time

	appleTeamID   string
	appleKeyID    string
	appleClientID string
	appleKey      *ecdsa.PrivateKey
}

func readKeyMaterial(value string) ([]byte, error) {
	value = strings.TrimSpace(value)
	if strings.HasPrefix(value, "{") || strings.HasPrefix(value, "-----") {
		return []byte(value), nil
	}
	return os.ReadFile(value)
}

// ConfigureAdmin loads a Firebase service account (JSON or a path to it) used to delete users server-side.
func (v *Verifier) ConfigureAdmin(serviceAccount string) error {
	raw, err := readKeyMaterial(serviceAccount)
	if err != nil {
		return fmt.Errorf("read FIREBASE_SERVICE_ACCOUNT: %w", err)
	}
	var account struct {
		ClientEmail string `json:"client_email"`
		PrivateKey  string `json:"private_key"`
	}
	if json.Unmarshal(raw, &account) != nil || account.ClientEmail == "" {
		return errors.New("invalid FIREBASE_SERVICE_ACCOUNT")
	}
	block, _ := pem.Decode([]byte(account.PrivateKey))
	if block == nil {
		return errors.New("invalid service account private key")
	}
	parsed, err := x509.ParsePKCS8PrivateKey(block.Bytes)
	if err != nil {
		return errors.New("invalid service account private key")
	}
	key, ok := parsed.(*rsa.PrivateKey)
	if !ok {
		return errors.New("service account key must use RSA")
	}
	v.admin.clientEmail, v.admin.key = account.ClientEmail, key
	return nil
}

// ConfigureApple loads the Sign in with Apple key (PEM or a path to the .p8) used to keep and revoke Apple tokens.
func (v *Verifier) ConfigureApple(teamID, keyID, clientID, key string) error {
	raw, err := readKeyMaterial(key)
	if err != nil {
		return fmt.Errorf("read APPLE_SIGNIN_KEY: %w", err)
	}
	block, _ := pem.Decode(raw)
	if block == nil {
		return errors.New("invalid APPLE_SIGNIN_KEY")
	}
	parsed, err := x509.ParsePKCS8PrivateKey(block.Bytes)
	if err != nil {
		return errors.New("invalid APPLE_SIGNIN_KEY")
	}
	ecKey, ok := parsed.(*ecdsa.PrivateKey)
	if !ok {
		return errors.New("APPLE_SIGNIN_KEY must be an EC key")
	}
	v.admin.appleTeamID, v.admin.appleKeyID, v.admin.appleClientID, v.admin.appleKey = teamID, keyID, clientID, ecKey
	return nil
}

// CanDeleteWithoutSignIn reports whether accounts are deleted server-side (no recent sign-in needed).
func (v *Verifier) CanDeleteWithoutSignIn() bool { return v.admin.key != nil && v.projectID != "" }

// AppleConfigured reports whether Apple tokens can be kept and revoked by the server.
func (v *Verifier) AppleConfigured() bool { return v.admin.appleKey != nil }

func encodeSegment(value any) string {
	data, _ := json.Marshal(value)
	return base64.RawURLEncoding.EncodeToString(data)
}

func (v *Verifier) adminToken(ctx context.Context) (string, error) {
	a := &v.admin
	a.mu.Lock()
	defer a.mu.Unlock()
	now := time.Now()
	if a.token != "" && now.Before(a.expires) {
		return a.token, nil
	}
	unsigned := encodeSegment(map[string]any{"alg": "RS256", "typ": "JWT"}) + "." + encodeSegment(map[string]any{
		"iss": a.clientEmail, "scope": "https://www.googleapis.com/auth/identitytoolkit https://www.googleapis.com/auth/firebase",
		"aud": googleTokenURL, "iat": now.Unix(), "exp": now.Add(time.Hour).Unix(),
	})
	digest := sha256.Sum256([]byte(unsigned))
	sig, err := rsa.SignPKCS1v15(rand.Reader, a.key, crypto.SHA256, digest[:])
	if err != nil {
		return "", err
	}
	form := url.Values{
		"grant_type": {"urn:ietf:params:oauth:grant-type:jwt-bearer"},
		"assertion":  {unsigned + "." + base64.RawURLEncoding.EncodeToString(sig)},
	}
	data, status, err := v.postForm(ctx, googleTokenURL, form)
	if err != nil {
		return "", err
	}
	var reply struct {
		AccessToken string `json:"access_token"`
		ExpiresIn   int    `json:"expires_in"`
	}
	if status != http.StatusOK || json.Unmarshal(data, &reply) != nil || reply.AccessToken == "" {
		return "", fmt.Errorf("service account token failed (%d)", status)
	}
	a.token, a.expires = reply.AccessToken, now.Add(time.Duration(reply.ExpiresIn-60)*time.Second)
	return a.token, nil
}

func (v *Verifier) postForm(ctx context.Context, endpoint string, form url.Values) ([]byte, int, error) {
	req, err := http.NewRequestWithContext(ctx, http.MethodPost, endpoint, strings.NewReader(form.Encode()))
	if err != nil {
		return nil, 0, err
	}
	req.Header.Set("Content-Type", "application/x-www-form-urlencoded")
	resp, err := v.httpClient.Do(req)
	if err != nil {
		return nil, 0, err
	}
	defer resp.Body.Close()
	data, _ := io.ReadAll(io.LimitReader(resp.Body, 1<<20))
	return data, resp.StatusCode, nil
}

// DeleteUserByID deletes a Firebase user with the service account, so no recent sign-in is needed.
func (v *Verifier) DeleteUserByID(ctx context.Context, uid string) error {
	token, err := v.adminToken(ctx)
	if err != nil {
		return err
	}
	payload, _ := json.Marshal(map[string]string{"localId": uid})
	endpoint := "https://identitytoolkit.googleapis.com/v1/projects/" + url.PathEscape(v.projectID) + "/accounts:delete"
	req, err := http.NewRequestWithContext(ctx, http.MethodPost, endpoint, strings.NewReader(string(payload)))
	if err != nil {
		return err
	}
	req.Header.Set("Content-Type", "application/json")
	req.Header.Set("Authorization", "Bearer "+token)
	resp, err := v.httpClient.Do(req)
	if err != nil {
		return err
	}
	defer resp.Body.Close()
	data, _ := io.ReadAll(io.LimitReader(resp.Body, 1<<20))
	if resp.StatusCode == http.StatusOK || strings.HasPrefix(firebaseErrorMessage(data), "USER_NOT_FOUND") {
		return nil
	}
	return fmt.Errorf("firebase account deletion failed (%d): %s", resp.StatusCode, firebaseErrorMessage(data))
}

func (v *Verifier) appleClientSecret() (string, error) {
	a := &v.admin
	now := time.Now()
	unsigned := encodeSegment(map[string]any{"alg": "ES256", "kid": a.appleKeyID}) + "." + encodeSegment(map[string]any{
		"iss": a.appleTeamID, "iat": now.Unix(), "exp": now.Add(5 * time.Minute).Unix(),
		"aud": "https://appleid.apple.com", "sub": a.appleClientID,
	})
	digest := sha256.Sum256([]byte(unsigned))
	r, s, err := ecdsa.Sign(rand.Reader, a.appleKey, digest[:])
	if err != nil {
		return "", err
	}
	var sig [64]byte
	r.FillBytes(sig[:32])
	s.FillBytes(sig[32:])
	return unsigned + "." + base64.RawURLEncoding.EncodeToString(sig[:]), nil
}

// ExchangeAppleCode trades a one-time Sign in with Apple authorization code for a refresh token, kept so the
// account's Apple tokens can be revoked when it is deleted.
func (v *Verifier) ExchangeAppleCode(ctx context.Context, code string) (string, error) {
	if !v.AppleConfigured() {
		return "", ErrAuthNotConfigured
	}
	secret, err := v.appleClientSecret()
	if err != nil {
		return "", err
	}
	data, status, err := v.postForm(ctx, appleTokenURL, url.Values{
		"client_id": {v.admin.appleClientID}, "client_secret": {secret},
		"code": {code}, "grant_type": {"authorization_code"},
	})
	if err != nil {
		return "", err
	}
	var reply struct {
		RefreshToken string `json:"refresh_token"`
		Error        string `json:"error"`
	}
	_ = json.Unmarshal(data, &reply)
	if status != http.StatusOK || reply.RefreshToken == "" {
		return "", fmt.Errorf("apple code exchange failed (%d): %s", status, reply.Error)
	}
	return reply.RefreshToken, nil
}

// RevokeAppleRefreshToken revokes a kept Sign in with Apple refresh token, as Apple requires on account deletion.
func (v *Verifier) RevokeAppleRefreshToken(ctx context.Context, refreshToken string) error {
	if !v.AppleConfigured() {
		return ErrAuthNotConfigured
	}
	secret, err := v.appleClientSecret()
	if err != nil {
		return err
	}
	_, status, err := v.postForm(ctx, appleRevokeURL, url.Values{
		"client_id": {v.admin.appleClientID}, "client_secret": {secret},
		"token": {refreshToken}, "token_type_hint": {"refresh_token"},
	})
	if err != nil {
		return err
	}
	if status != http.StatusOK {
		return fmt.Errorf("apple token revocation failed (%d)", status)
	}
	return nil
}
