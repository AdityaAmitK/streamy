package push

import (
	"bytes"
	"context"
	"crypto"
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/rand"
	"crypto/rsa"
	"crypto/sha256"
	"crypto/x509"
	"database/sql"
	"encoding/base64"
	"encoding/json"
	"encoding/pem"
	"errors"
	"fmt"
	"io"
	"log"
	"net/http"
	"net/url"
	"os"
	"regexp"
	"strconv"
	"strings"
	"sync"
	"time"

	"streamy/backend/internal/config"
	"streamy/backend/internal/store"
)

const fcmTokenURL = "https://oauth2.googleapis.com/token"

type cachedToken struct {
	mu      sync.Mutex
	value   string
	expires time.Time
}

type firebaseAccount struct {
	ProjectID   string `json:"project_id"`
	ClientEmail string `json:"client_email"`
	PrivateKey  string `json:"private_key"`
}

type Sender struct {
	http       *http.Client
	cfg        config.Config
	db         *store.Store
	apnsKey    *ecdsa.PrivateKey
	fcmKey     *rsa.PrivateKey
	fcmAccount firebaseAccount
	apns, fcm  cachedToken
}

func New(cfg config.Config, db *store.Store) (*Sender, error) {
	transport := http.DefaultTransport.(*http.Transport).Clone()
	transport.ForceAttemptHTTP2 = true
	transport.MaxIdleConnsPerHost = 8
	s := &Sender{cfg: cfg, db: db, http: &http.Client{Transport: transport, Timeout: 10 * time.Second,
		CheckRedirect: func(*http.Request, []*http.Request) error { return http.ErrUseLastResponse }}}
	if cfg.APNSKey != "" && cfg.APNSKeyID != "" && cfg.APNSTeamID != "" {
		body := regexp.MustCompile(`-----[A-Z ]+-----|\\n|\s`).ReplaceAllString(cfg.APNSKey, "")
		der, err := base64.StdEncoding.DecodeString(body)
		if err != nil {
			return nil, errors.New("invalid APNS_KEY encoding")
		}
		key, err := x509.ParsePKCS8PrivateKey(der)
		if err != nil {
			return nil, errors.New("invalid APNS_KEY")
		}
		s.apnsKey, _ = key.(*ecdsa.PrivateKey)
		if s.apnsKey == nil || s.apnsKey.Curve != elliptic.P256() {
			return nil, errors.New("APNS_KEY must use P-256")
		}
	}
	if cfg.FirebaseServiceAccount != "" {
		raw := []byte(cfg.FirebaseServiceAccount)
		if !strings.HasPrefix(cfg.FirebaseServiceAccount, "{") {
			var err error
			raw, err = os.ReadFile(cfg.FirebaseServiceAccount)
			if err != nil {
				return nil, fmt.Errorf("read FIREBASE_SERVICE_ACCOUNT: %w", err)
			}
		}
		if json.Unmarshal(raw, &s.fcmAccount) != nil || s.fcmAccount.ProjectID == "" || s.fcmAccount.ClientEmail == "" {
			return nil, errors.New("invalid FIREBASE_SERVICE_ACCOUNT")
		}
		block, _ := pem.Decode([]byte(s.fcmAccount.PrivateKey))
		if block == nil {
			return nil, errors.New("invalid FCM private key encoding")
		}
		key, err := x509.ParsePKCS8PrivateKey(block.Bytes)
		if err != nil {
			return nil, errors.New("invalid FCM private key")
		}
		s.fcmKey, _ = key.(*rsa.PrivateKey)
		if s.fcmKey == nil {
			return nil, errors.New("FCM private key must use RSA")
		}
	}
	return s, nil
}

func unsignedJWT(header, claims map[string]any) string {
	h, _ := json.Marshal(header)
	c, _ := json.Marshal(claims)
	return base64.RawURLEncoding.EncodeToString(h) + "." + base64.RawURLEncoding.EncodeToString(c)
}

func (s *Sender) apnsToken() (string, error) {
	s.apns.mu.Lock()
	defer s.apns.mu.Unlock()
	now := time.Now()
	if now.Before(s.apns.expires) {
		return s.apns.value, nil
	}
	unsigned := unsignedJWT(map[string]any{"alg": "ES256", "kid": s.cfg.APNSKeyID},
		map[string]any{"iss": s.cfg.APNSTeamID, "iat": now.Unix()})
	digest := sha256.Sum256([]byte(unsigned))
	r, v, err := ecdsa.Sign(rand.Reader, s.apnsKey, digest[:])
	if err != nil {
		return "", err
	}
	var sig [64]byte
	r.FillBytes(sig[:32])
	v.FillBytes(sig[32:])
	s.apns.value = unsigned + "." + base64.RawURLEncoding.EncodeToString(sig[:])
	s.apns.expires = now.Add(40 * time.Minute)
	return s.apns.value, nil
}

func (s *Sender) fcmToken(ctx context.Context) (string, error) {
	s.fcm.mu.Lock()
	defer s.fcm.mu.Unlock()
	now := time.Now()
	if now.Before(s.fcm.expires) {
		return s.fcm.value, nil
	}
	unsigned := unsignedJWT(map[string]any{"alg": "RS256", "typ": "JWT"}, map[string]any{
		"iss": s.fcmAccount.ClientEmail, "scope": "https://www.googleapis.com/auth/firebase.messaging",
		"aud": fcmTokenURL, "iat": now.Unix(), "exp": now.Add(time.Hour).Unix(),
	})
	digest := sha256.Sum256([]byte(unsigned))
	sig, err := rsa.SignPKCS1v15(rand.Reader, s.fcmKey, crypto.SHA256, digest[:])
	if err != nil {
		return "", err
	}
	form := url.Values{
		"grant_type": {"urn:ietf:params:oauth:grant-type:jwt-bearer"},
		"assertion":  {unsigned + "." + base64.RawURLEncoding.EncodeToString(sig)},
	}
	req, err := http.NewRequestWithContext(ctx, http.MethodPost, fcmTokenURL, strings.NewReader(form.Encode()))
	if err != nil {
		return "", err
	}
	req.Header.Set("Content-Type", "application/x-www-form-urlencoded")
	resp, err := s.http.Do(req)
	if err != nil {
		return "", err
	}
	defer resp.Body.Close()
	if resp.StatusCode != 200 {
		return "", fmt.Errorf("FCM OAuth HTTP %d", resp.StatusCode)
	}
	var token struct {
		AccessToken string `json:"access_token"`
		ExpiresIn   int    `json:"expires_in"`
	}
	if json.NewDecoder(io.LimitReader(resp.Body, 1<<20)).Decode(&token) != nil || token.AccessToken == "" {
		return "", errors.New("invalid FCM OAuth response")
	}
	s.fcm.value = token.AccessToken
	s.fcm.expires = now.Add(time.Duration(token.ExpiresIn-60) * time.Second)
	return s.fcm.value, nil
}

func (s *Sender) send(ctx context.Context, endpoint, token string, payload any, headers map[string]string) (int, []byte, error) {
	data, err := json.Marshal(payload)
	if err != nil {
		return 0, nil, err
	}
	req, err := http.NewRequestWithContext(ctx, http.MethodPost, endpoint, bytes.NewReader(data))
	if err != nil {
		return 0, nil, err
	}
	req.Header.Set("Authorization", "Bearer "+token)
	req.Header.Set("Content-Type", "application/json")
	for name, value := range headers {
		req.Header.Set(name, value)
	}
	resp, err := s.http.Do(req)
	if err != nil {
		return 0, nil, err
	}
	defer resp.Body.Close()
	body, err := io.ReadAll(io.LimitReader(resp.Body, 64<<10))
	return resp.StatusCode, body, err
}

func apnsEndpoint(environment, token string) string {
	host := "api.push.apple.com"
	if environment == "development" {
		host = "api.sandbox.push.apple.com"
	}
	return "https://" + host + "/3/device/" + url.PathEscape(token)
}

func (s *Sender) deliver(ctx context.Context, id string) error {
	target, err := s.db.PushTarget(ctx, id)
	if errors.Is(err, sql.ErrNoRows) {
		return nil
	}
	if err != nil {
		return err
	}
	if target.Token == "" {
		return nil
	}
	title := "Play on this device"
	if target.FromName != "" {
		title = "From " + target.FromName
	}
	alert := map[string]string{"title": title, "body": target.Title}
	switch target.Service {
	case "apns":
		if s.apnsKey == nil || target.Topic == "" {
			return nil
		}
		token, err := s.apnsToken()
		if err != nil {
			return err
		}
		payload := map[string]any{
			"aps":           map[string]any{"alert": alert, "sound": "default"},
			"playRequestId": id, "url": target.URL,
		}
		status, body, err := s.send(ctx, apnsEndpoint(target.Environment, target.Token), token, payload,
			map[string]string{"apns-topic": target.Topic, "apns-push-type": "alert", "apns-priority": "10",
				"apns-expiration": strconv.FormatInt(time.Now().Add(10*time.Minute).Unix(), 10)})
		if err != nil {
			return errors.New("APNs request failed")
		}
		var reply struct{ Reason string }
		_ = json.Unmarshal(body, &reply)
		if status == 410 || (status == 400 && reply.Reason == "BadDeviceToken") {
			return s.db.DropPushToken(ctx, target)
		}
		if status != 200 {
			return fmt.Errorf("APNs HTTP %d", status)
		}
	case "fcm":
		if s.fcmKey == nil {
			return nil
		}
		token, err := s.fcmToken(ctx)
		if err != nil {
			return err
		}
		payload := map[string]any{"message": map[string]any{
			"token":        target.Token,
			"notification": alert,
			"data":         map[string]string{"playRequestId": id, "url": target.URL},
			"android": map[string]any{
				"priority":     "high",
				"notification": map[string]string{"channel_id": "play_on_device"},
			},
		}}
		endpoint := "https://fcm.googleapis.com/v1/projects/" + url.PathEscape(s.fcmAccount.ProjectID) + "/messages:send"
		status, body, err := s.send(ctx, endpoint, token, payload, nil)
		if err != nil {
			return errors.New("FCM request failed")
		}
		if status == 404 && bytes.Contains(body, []byte(`"UNREGISTERED"`)) {
			return s.db.DropPushToken(ctx, target)
		}
		if status != 200 {
			return fmt.Errorf("FCM HTTP %d", status)
		}
	}
	return nil
}

func (s *Sender) Run(ctx context.Context, wake <-chan struct{}) {
	defer s.http.CloseIdleConnections()
	retry := time.NewTicker(time.Minute)
	defer retry.Stop()
	for ctx.Err() == nil {
		id, err := s.db.ClaimPush(ctx)
		if err == nil {
			if err := s.deliver(ctx, id); err != nil && ctx.Err() == nil {
				log.Printf("push delivery: %v", err)
			}
			continue
		}
		if !errors.Is(err, sql.ErrNoRows) && ctx.Err() == nil {
			log.Printf("claim pending push: %v", err)
		}
		select {
		case <-ctx.Done():
			return
		case <-wake:
		case <-retry.C:
		}
	}
}

func (s *Sender) Enabled() bool {
	return s.apnsKey != nil || s.fcmKey != nil
}
