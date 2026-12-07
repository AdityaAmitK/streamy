package config

import (
	"os"
	"strconv"
	"strings"
)

type Config struct {
	Addr                     string
	DBPath                   string
	WebOrigin                string
	CORSOrigins              map[string]bool
	AllowDevAuth             bool
	FirebaseProjectID        string
	FirebaseWebAPIKey        string
	FirebaseAuthDomain       string
	FirebaseAppID            string
	FirebaseServiceAccount   string // Optional JSON or file path: FCM HTTP v1 and server-side account deletion
	AppleSignInKey           string // Optional PEM or .p8 path: keeps and revokes Sign in with Apple tokens
	AppleSignInKeyID         string
	AppleClientID            string
	PhoneVerificationEnabled bool // Disabled by default until enabled via env
	TMDBToken                string
	MOTNAPIKey               string
	MOTNMonthlyCap           int
	APNSKey                  string
	APNSKeyID                string
	APNSTeamID               string
	TURNURLs                 []string
	TURNUsername             string
	TURNCredential           string
	AdGuardDir               string // Optional directory overriding embedded AdGuard rules/stubs/scriptlets
	AdminEmails              map[string]bool
}

func Load() Config {
	webOrigin := envOr("WEB_ORIGIN", "https://streamy.adityakinjawadekar.com")
	cors := map[string]bool{
		webOrigin:               true,
		"http://localhost:5173": true,
		"http://127.0.0.1:5173": true,
		"http://localhost:4173": true,
	}
	if extra := os.Getenv("EXTRA_CORS_ORIGINS"); extra != "" {
		for _, origin := range strings.Split(extra, ",") {
			if o := strings.TrimSpace(origin); o != "" {
				cors[o] = true
			}
		}
	}

	var turnURLs []string
	if raw := os.Getenv("TURN_URLS"); raw != "" {
		for _, u := range strings.Split(raw, ",") {
			if s := strings.TrimSpace(u); s != "" {
				turnURLs = append(turnURLs, s)
			}
		}
	}

	adminEmails := make(map[string]bool)
	if raw := os.Getenv("ADMIN_EMAILS"); raw != "" {
		for _, e := range strings.Split(raw, ",") {
			if s := strings.ToLower(strings.TrimSpace(e)); s != "" {
				adminEmails[s] = true
			}
		}
	}

	return Config{
		Addr:                     envOr("ADDR", "127.0.0.1:8098"),
		DBPath:                   envOr("DB_PATH", "./data/streamy.db"),
		WebOrigin:                webOrigin,
		CORSOrigins:              cors,
		AllowDevAuth:             envBool("ALLOW_DEV_AUTH", false),
		FirebaseProjectID:        strings.TrimSpace(os.Getenv("FIREBASE_PROJECT_ID")),
		FirebaseWebAPIKey:        strings.TrimSpace(os.Getenv("FIREBASE_WEB_API_KEY")),
		FirebaseAuthDomain:       strings.TrimSpace(os.Getenv("FIREBASE_AUTH_DOMAIN")),
		FirebaseAppID:            strings.TrimSpace(os.Getenv("FIREBASE_APP_ID")),
		FirebaseServiceAccount:   strings.TrimSpace(os.Getenv("FIREBASE_SERVICE_ACCOUNT")),
		AppleSignInKey:           strings.TrimSpace(os.Getenv("APPLE_SIGNIN_KEY")),
		AppleSignInKeyID:         strings.TrimSpace(os.Getenv("APPLE_SIGNIN_KEY_ID")),
		AppleClientID:            envOr("APPLE_CLIENT_ID", "com.aditya.streamy.mobile"),
		PhoneVerificationEnabled: envBool("PHONE_VERIFICATION_ENABLED", false),
		TMDBToken:                strings.TrimSpace(os.Getenv("TMDB_TOKEN")),
		MOTNAPIKey:               strings.TrimSpace(os.Getenv("MOTN_API_KEY")),
		MOTNMonthlyCap:           envInt("MOTN_MONTHLY_CAP", 900),
		APNSKey:                  os.Getenv("APNS_KEY"),
		APNSKeyID:                strings.TrimSpace(os.Getenv("APNS_KEY_ID")),
		APNSTeamID:               strings.TrimSpace(os.Getenv("APNS_TEAM_ID")),
		TURNURLs:                 turnURLs,
		TURNUsername:             strings.TrimSpace(os.Getenv("TURN_USERNAME")),
		TURNCredential:           strings.TrimSpace(os.Getenv("TURN_CREDENTIAL")),
		AdGuardDir:               strings.TrimSpace(os.Getenv("ADGUARD_DIR")),
		AdminEmails:              adminEmails,
	}
}

func envOr(key, fallback string) string {
	if v := strings.TrimSpace(os.Getenv(key)); v != "" {
		return v
	}
	return fallback
}

func envBool(key string, fallback bool) bool {
	v := strings.TrimSpace(strings.ToLower(os.Getenv(key)))
	if v == "" {
		return fallback
	}
	return v == "1" || v == "true" || v == "yes"
}

func envInt(key string, fallback int) int {
	if v := strings.TrimSpace(os.Getenv(key)); v != "" {
		if n, err := strconv.Atoi(v); err == nil {
			return n
		}
	}
	return fallback
}
