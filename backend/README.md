# Streamy API

The Go API stores accounts, sync edits, devices, play requests, relay data, and watch parties in SQLite with WAL. A single server process fans out changes over WebSockets and holds WebRTC signals in memory for up to five minutes.

## Build and run locally

From this directory with Go 1.24 or newer:

```sh
go mod tidy
go vet ./...
go build -o bin/streamy-api ./cmd/server
./bin/streamy-api
```

The default address is `127.0.0.1:8098` and the default database is `./data/streamy.db`. The server creates the database directory. It reads environment variables from the launching process. If you keep local values in `.env`, export them before starting the binary.

| Variable | Purpose |
| --- | --- |
| `ADDR`, `DB_PATH` | Listen address and SQLite database path |
| `WEB_ORIGIN` | Hosted web client origin and base for `/auth/native`. Defaults to `https://streamy.adityakinjawadekar.com`. |
| `EXTRA_CORS_ORIGINS` | Comma-separated additional browser origins |
| `FIREBASE_PROJECT_ID`, `FIREBASE_WEB_API_KEY`, `FIREBASE_AUTH_DOMAIN`, `FIREBASE_APP_ID` | Firebase app configuration for sign-in and native session refresh |
| `PHONE_VERIFICATION_ENABLED` | Requires a Firebase phone number claim for protected RPC and WebSocket auth. Defaults to false. |
| `TMDB_TOKEN` | TMDB read access token |
| `MOTN_API_KEY`, `MOTN_MONTHLY_CAP` | Movie of the Night key and monthly request cap. Defaults to 900. |
| `APNS_KEY`, `APNS_KEY_ID`, `APNS_TEAM_ID` | Optional APNs credentials. Set `APNS_KEY` to the contents of the Apple `.p8` key. |
| `FIREBASE_SERVICE_ACCOUNT` | Optional Firebase service account JSON or path readable by the service. Used for FCM HTTP v1 and to delete accounts server-side, so deleting an account needs no fresh sign-in. With `DynamicUser`, load the file with `LoadCredential=` and point this at `/run/credentials/streamy-api.service/<name>`. |
| `APPLE_SIGNIN_KEY`, `APPLE_SIGNIN_KEY_ID`, `APPLE_CLIENT_ID` | Optional Sign in with Apple key (PEM or `.p8` path), its key ID, and the app's bundle ID (default `com.aditya.streamy.mobile`). Uses `APNS_TEAM_ID`. The server keeps each Apple sign-in's refresh token and revokes it when the account is deleted. |
| `TURN_URLS`, `TURN_USERNAME`, `TURN_CREDENTIAL` | Optional TURN credentials. Separate multiple URLs with commas. |
| `ADGUARD_DIR` | Optional directory containing `adguard-rules.json`, `adguard-scriptlets.js`, and `google-ima3.js` to hot-override embedded AdGuard assets without rebuilding. |

## API

- `GET /healthz` returns `{"ok":true}`.
- `GET /v1/auth/config` serves Firebase settings and the native sign-in URL. The native bridge creates a PKCE-bound code with `POST /v1/auth/native-code`, exchanges it with `POST /v1/auth/token`, and refreshes sessions with `POST /v1/auth/refresh`.
- `POST /v1/rpc` accepts a Firebase bearer token and a JSON payload of `{"fn":"…","args":{}}`. Successful calls return `{"value":…}`.
- `GET /v1/ws` upgrades to WebSocket. Send an `auth` frame with a Firebase ID token, then `subscribe` or `unsubscribe` frames with subscription IDs. An `update` frame carries the current value. Send a new `auth` frame with the refreshed Firebase ID token before expiry and a `ping` frame for idle connections.
- `GET /v1/adguard/bundle` serves the consolidated AdGuard rules, redirect stubs, and scriptlets bundle (with `ETag` / `304 Not Modified`) for Windows, Mac, iOS, and Smart TV clients.
- `GET /tmdb/3/…` and `GET /motn/shows/…` proxy the allowlisted catalog and title endpoints.

## Deploy

Build for the server's Linux architecture and install the binary at `/opt/streamy/bin/streamy-api`. Install the systemd unit from `../deploy/streamy-api.service` and put production variables in the root-owned `/etc/streamy-api.env` with mode 0600. Systemd creates the database directory through `StateDirectory`.

Point the DNS record for `streamy-api.adityakinjawadekar.com` to the proxy host and provision the TLS certificate before enabling `../deploy/nginx-streamy-api.conf`. The nginx site terminates TLS and forwards HTTP and WebSocket connections to loopback port 8098. Add the web client hostname to Firebase Authentication's authorized domains and configure the same Firebase project in the web and native clients.

The database starts empty. Existing Convex records require a separate migration if they need to carry over.
