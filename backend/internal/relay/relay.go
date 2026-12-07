package relay

import (
	"container/list"
	"context"
	"database/sql"
	"encoding/json"
	"errors"
	"fmt"
	"hash/fnv"
	"io"
	"log"
	"net"
	"net/http"
	"net/url"
	"regexp"
	"sort"
	"strings"
	"sync"
	"time"

	"streamy/backend/internal/config"
	"streamy/backend/internal/store"
)

const (
	day           = 24 * time.Hour
	motnTTL       = 7 * day
	maxCachedBody = 900_000
	maxResponse   = 16 << 20
)

var tmdbRoutes = []struct {
	path *regexp.Regexp
	ttl  time.Duration
}{
	{regexp.MustCompile(`^search/multi$`), 6 * time.Hour},
	{regexp.MustCompile(`^genre/(movie|tv)/list$`), 7 * day},
	{regexp.MustCompile(`^discover/(movie|tv)$`), 6 * time.Hour},
	{regexp.MustCompile(`^watch/providers/(movie|tv)$`), 7 * day},
	{regexp.MustCompile(`^(movie|tv)/[0-9]+/watch/providers$`), 12 * time.Hour},
	{regexp.MustCompile(`^(movie|tv)/[0-9]+$`), day},
}
var motnRoute = regexp.MustCompile(`^(movie|tv)/[0-9]+$`)

type response struct {
	status int
	body   []byte
}

type entry struct {
	key      string
	response response
	expires  time.Time
}

type cache struct {
	mu    sync.Mutex
	order list.List
	items map[string]*list.Element
	bytes int
}

func (c *cache) get(key string) (response, bool) {
	c.mu.Lock()
	defer c.mu.Unlock()
	node := c.items[key]
	if node == nil {
		return response{}, false
	}
	value := node.Value.(entry)
	if !time.Now().Before(value.expires) {
		c.remove(node)
		return response{}, false
	}
	c.order.MoveToFront(node)
	return value.response, true
}

func (c *cache) remove(node *list.Element) {
	value := node.Value.(entry)
	delete(c.items, value.key)
	c.bytes -= len(value.response.body)
	c.order.Remove(node)
}

func (c *cache) put(key string, r response, expires time.Time) {
	if len(r.body) > maxCachedBody {
		return
	}
	c.mu.Lock()
	defer c.mu.Unlock()
	if node := c.items[key]; node != nil {
		c.remove(node)
	}
	c.items[key] = c.order.PushFront(entry{key, r, expires})
	c.bytes += len(r.body)
	for c.order.Len() > 512 || c.bytes > 32<<20 {
		c.remove(c.order.Back())
	}
}

type Relay struct {
	cfg       config.Config
	db        *sql.DB
	http      *http.Client
	cache     cache
	motnLocks [64]chan struct{}
}

func New(cfg config.Config, s *store.Store) *Relay {
	dialer := &net.Dialer{Timeout: 8 * time.Second, KeepAlive: 30 * time.Second}
	transport := http.DefaultTransport.(*http.Transport).Clone()
	transport.DialContext = func(ctx context.Context, network, addr string) (net.Conn, error) {
		if network == "tcp" {
			if conn, err := dialer.DialContext(ctx, "tcp6", addr); err == nil {
				return conn, nil
			}
			return dialer.DialContext(ctx, "tcp4", addr)
		}
		return dialer.DialContext(ctx, network, addr)
	}
	r := &Relay{
		cfg: cfg, db: s.DB, cache: cache{items: make(map[string]*list.Element)},
		http: &http.Client{
			Timeout:   12 * time.Second,
			Transport: transport,
			CheckRedirect: func(*http.Request, []*http.Request) error {
				return http.ErrUseLastResponse
			},
		},
	}
	for i := range r.motnLocks {
		r.motnLocks[i] = make(chan struct{}, 1)
	}
	return r
}

func write(w http.ResponseWriter, r response, maxAge time.Duration) {
	w.Header().Set("Content-Type", "application/json")
	w.Header().Set("Cache-Control", fmt.Sprintf("public, max-age=%d", int(maxAge.Seconds())))
	w.WriteHeader(r.status)
	_, _ = w.Write(r.body)
}

func fail(w http.ResponseWriter, status int, message string) {
	w.Header().Set("Content-Type", "application/json")
	w.Header().Set("Cache-Control", "no-store")
	w.WriteHeader(status)
	_ = json.NewEncoder(w).Encode(map[string]string{"error": message})
}

func (r *Relay) fetch(ctx context.Context, address, header, value string) (response, string, error) {
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, address, nil)
	if err != nil {
		return response{}, "", err
	}
	req.Header.Set(header, value)
	req.Header.Set("Accept", "application/json")
	resp, err := r.http.Do(req)
	// TMDB and MOTN sometimes reset a fresh connection; a GET is safe to send again.
	for attempt := 1; attempt < 3 && (err != nil || resp.StatusCode >= 500) && ctx.Err() == nil; attempt++ {
		if err == nil {
			resp.Body.Close()
		}
		time.Sleep(time.Duration(attempt) * 150 * time.Millisecond)
		resp, err = r.http.Do(req)
	}
	if err != nil {
		return response{}, "", err
	}
	defer resp.Body.Close()
	body, err := io.ReadAll(io.LimitReader(resp.Body, maxResponse+1))
	if err == nil && len(body) > maxResponse {
		err = errors.New("upstream response too large")
	}
	return response{resp.StatusCode, body}, resp.Header.Get("Retry-After"), err
}

func (r *Relay) TMDB(w http.ResponseWriter, req *http.Request) {
	path := strings.TrimPrefix(req.URL.Path, "/tmdb/3/")
	var ttl time.Duration
	for _, route := range tmdbRoutes {
		if route.path.MatchString(path) {
			ttl = route.ttl
			break
		}
	}
	if ttl == 0 {
		fail(w, 404, "Unsupported catalog path.")
		return
	}
	params, err := url.ParseQuery(req.URL.RawQuery)
	if err != nil {
		fail(w, 400, "Invalid query.")
		return
	}
	params.Del("api_key")
	for _, values := range params {
		sort.Strings(values)
	}
	query := params.Encode()
	if len(query) > 1_000 {
		fail(w, 414, "Query too long.")
		return
	}
	if r.cfg.TMDBToken == "" {
		fail(w, 503, "The catalog relay is not configured.")
		return
	}
	upstream := (&url.URL{Scheme: "https", Host: "api.themoviedb.org", Path: "/3/" + path, RawQuery: query}).String()
	key := "tmdb:" + upstream
	if hit, ok := r.cache.get(key); ok {
		write(w, hit, ttl)
		return
	}
	resp, _, err := r.fetch(req.Context(), upstream, "Authorization", "Bearer "+r.cfg.TMDBToken)
	if err != nil {
		if req.Context().Err() == nil {
			log.Printf("TMDB %s: %v", path, err)
		}
		fail(w, 502, "Catalog request failed.")
		return
	}
	if resp.status != 200 {
		status := 502
		if resp.status == 404 {
			status = 404
		}
		fail(w, status, "Catalog request failed.")
		return
	}
	r.cache.put(key, resp, time.Now().Add(10*time.Minute))
	write(w, resp, ttl)
}

func (r *Relay) motnCached(ctx context.Context, key string) (response, bool, error) {
	if hit, ok := r.cache.get(key); ok {
		return hit, true, nil
	}
	var hit response
	var expires int64
	err := r.db.QueryRowContext(ctx, `SELECT status,body,expires_at FROM relay_cache WHERE key=? AND expires_at>?`,
		key, time.Now().UnixMilli()).Scan(&hit.status, &hit.body, &expires)
	if errors.Is(err, sql.ErrNoRows) {
		return response{}, false, nil
	}
	if err != nil {
		return response{}, false, err
	}
	r.cache.put(key, hit, time.UnixMilli(expires))
	return hit, true, nil
}

func (r *Relay) MOTN(w http.ResponseWriter, req *http.Request) {
	id, err := url.PathUnescape(strings.TrimPrefix(req.URL.EscapedPath(), "/motn/shows/"))
	if err != nil || !motnRoute.MatchString(id) {
		fail(w, 404, "Unsupported title identifier.")
		return
	}
	ctx := req.Context()
	key := "motn:" + id
	// Serialize simultaneous cache misses for a title so they consume one quota slot.
	h := fnv.New32a()
	_, _ = h.Write([]byte(key))
	lock := r.motnLocks[h.Sum32()%uint32(len(r.motnLocks))]
	select {
	case lock <- struct{}{}:
		defer func() { <-lock }()
	case <-ctx.Done():
		return
	}
	hit, ok, err := r.motnCached(ctx, key)
	if err != nil {
		fail(w, 500, "Request failed.")
		return
	}
	if ok {
		w.Header().Set("X-Streamy-Cache", "hit")
		write(w, hit, 5*time.Minute)
		return
	}
	if r.cfg.MOTNAPIKey == "" {
		fail(w, 503, "The links relay is not configured.")
		return
	}
	if r.cfg.MOTNMonthlyCap <= 0 {
		budgetExceeded(w)
		return
	}
	res, err := r.db.ExecContext(ctx, `INSERT INTO relay_usage(service,month,count) VALUES('motn',?,1)
	 ON CONFLICT(service,month) DO UPDATE SET count=count+1 WHERE count<?`,
		time.Now().UTC().Format("2006-01"), r.cfg.MOTNMonthlyCap)
	if err != nil {
		fail(w, 500, "Request failed.")
		return
	}
	if count, _ := res.RowsAffected(); count == 0 {
		budgetExceeded(w)
		return
	}

	resp, retry, err := r.fetch(ctx, "https://api.movieofthenight.com/v4/shows/"+url.PathEscape(id)+"?series_granularity=show",
		"X-API-Key", r.cfg.MOTNAPIKey)
	if err != nil {
		fail(w, 502, "Link lookup failed.")
		return
	}
	switch resp.status {
	case 200, 404:
		if len(resp.body) <= maxCachedBody {
			expires := time.Now().Add(motnTTL)
			if _, err := r.db.ExecContext(ctx, `INSERT INTO relay_cache(key,status,body,expires_at) VALUES(?,?,?,?)
			 ON CONFLICT(key) DO UPDATE SET status=excluded.status,body=excluded.body,expires_at=excluded.expires_at`,
				key, resp.status, resp.body, expires.UnixMilli()); err != nil {
				fail(w, 500, "Request failed.")
				return
			}
			r.cache.put(key, resp, expires)
		}
		w.Header().Set("X-Streamy-Cache", "miss")
		write(w, resp, 5*time.Minute)
	case 429:
		if retry == "" {
			retry = "3600"
		}
		w.Header().Set("Retry-After", retry)
		fail(w, 429, "The link lookup service is rate limited.")
	default:
		fail(w, 502, "Link lookup failed.")
	}
}

func budgetExceeded(w http.ResponseWriter) {
	w.Header().Set("Retry-After", "86400")
	fail(w, 429, "The monthly link lookup budget is used up.")
}
