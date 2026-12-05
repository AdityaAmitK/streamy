package adguard

import (
	"bytes"
	"compress/gzip"
	"context"
	"crypto/sha256"
	"embed"
	"encoding/hex"
	"encoding/json"
	"io"
	"log"
	"net/http"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"time"
)

//go:embed assets/adguard-rules.json assets/adguard-scriptlets.js assets/google-ima3.js
var embeddedAssets embed.FS

const (
	bundleSchemaVersion   = 1
	maxDynamicDomainRules = 2500
	refreshInterval       = 12 * time.Hour
)

var filterListURLs = []string{
	"https://filters.adtidy.org/extension/safari/filters/2_optimized.txt",
	"https://filters.adtidy.org/extension/safari/filters/11_optimized.txt",
}

// Built-in streaming services excluded from generic web-wide domain rules.
// Generic domain blocks without full @@...$domain= exceptions break OTT OTP sign-in
// (e.g. SonyLIV) and cause player hangs; these hosts rely on curated rules + redirects.
var streamingUnlessDomains = []string{
	"*sonyliv.com", "*zee5.com", "*fancode.com",
	"*hotstar.com", "*jiohotstar.com",
	"*netflix.com", "*primevideo.com", "*amazon.com", "*amazon.in", "*amazon.co.uk",
	"*youtube.com", "*youtu.be",
}

var imaStubHosts = []string{"sonyliv.com", "zee5.com", "fancode.com"}

var protectedHosts = map[string]bool{
	"netflix.com": true, "nflxvideo.net": true, "nflxso.net": true, "nflxext.com": true,
	"youtube.com": true, "youtu.be": true, "googlevideo.com": true, "ytimg.com": true, "ggpht.com": true, "accounts.google.com": true,
	"sonyliv.com": true, "sonypictures.com": true, "sliv.in": true, "wzrkt.com": true, "clevertap.com": true,
	"zee5.com": true, "fancode.com": true, "hotstar.com": true, "jiohotstar.com": true,
	"primevideo.com": true, "amazon.com": true, "amazon.in": true, "amazon.co.uk": true, "amazonvideo.com": true,
	"pv-cdn.net": true, "aiv-cdn.net": true, "aiv-delivery.net": true, "media-amazon.com": true, "ssl-images-amazon.com": true,
	"akamaized.net": true, "cloudfront.net": true, "fastly.net": true, "apple.com": true, "icloud.com": true,
	"recaptcha.net": true, "gstatic.com": true, "googleapis.com": true, "firebaseio.com": true,
}

const gptStubJS = `(()=>{const g=window.googletag=window.googletag||{};g.cmd=g.cmd||[];g.apiReady=true;` +
	`const slot={addService(){return this;},setTargeting(){return this;},defineSizeMapping(){return this;},setCollapseEmptyDiv(){return this;}};` +
	`const pubads={enableSingleRequest(){},collapseEmptyDivs(){},addEventListener(){},removeEventListener(){},setTargeting(){},clearTargeting(){},refresh(){},disableInitialLoad(){},setCentering(){}};` +
	`g.pubads=g.pubads||(()=>pubads);g.defineSlot=g.defineSlot||(()=>slot);g.defineOutOfPageSlot=g.defineOutOfPageSlot||(()=>slot);` +
	`g.enableServices=g.enableServices||(()=>{});g.display=g.display||(()=>{});g.destroySlots=g.destroySlots||(()=>true);` +
	`while(g.cmd.length){const fn=g.cmd.shift();if(typeof fn==='function'){try{fn();}catch(_){}}}` +
	`g.cmd.push=(fn)=>{if(typeof fn==='function'){try{fn();}catch(_){}}return 0;};})();`

const adsByGoogleStubJS = `(()=>{const a=window.adsbygoogle=window.adsbygoogle||[];a.loaded=true;a.push=()=>0;})();`

const emptyVastXML = `<?xml version="1.0" encoding="UTF-8"?><VAST version="3.0"/>`

type RedirectRule struct {
	URLFilter   string   `json:"urlFilter"`
	IfDomains   []string `json:"ifDomains,omitempty"`
	ContentType string   `json:"contentType"`
	Body        string   `json:"body"`
}

type Bundle struct {
	Version      int               `json:"version"`
	ETag         string            `json:"etag"`
	UpdatedAt    string            `json:"updatedAt"`
	RuleCount    int               `json:"ruleCount"`
	IMAStubHosts []string          `json:"imaStubHosts"`
	Rules        []json.RawMessage `json:"rules"`
	Redirects    []RedirectRule    `json:"redirects"`
	Scriptlets   string            `json:"scriptlets"`
	IMAStub      string            `json:"imaStub"`
}

// Service serves the consolidated AdGuard bundle for Windows, Mac, iOS, and Smart TV clients.
// If overrideDir is set, files in that directory override embedded defaults without rebuilding.
type Service struct {
	overrideDir string
	client      *http.Client

	mu          sync.RWMutex
	payload     []byte
	gzipPayload []byte
	etag        string
	lastRefresh time.Time
	refreshing  bool
	filterTexts []string
}

func NewService(overrideDir string) *Service {
	s := &Service{
		overrideDir: strings.TrimSpace(overrideDir),
		client:      &http.Client{Timeout: 20 * time.Second},
	}
	s.rebuildLocked(nil)
	return s
}

// ServeBundle serves GET /v1/adguard/bundle with ETag / 304 Not Modified support.
func (s *Service) ServeBundle(w http.ResponseWriter, r *http.Request) {
	s.maybeRefreshAsync()

	s.mu.RLock()
	payload := s.payload
	gzipPayload := s.gzipPayload
	etag := s.etag
	s.mu.RUnlock()

	if len(payload) == 0 {
		http.Error(w, `{"error":"AdGuard bundle unavailable"}`, http.StatusServiceUnavailable)
		return
	}

	w.Header().Set("Content-Type", "application/json; charset=utf-8")
	w.Header().Set("Cache-Control", "public, max-age=3600")
	w.Header().Set("ETag", etag)
	w.Header().Add("Vary", "Accept-Encoding")

	if match := strings.TrimSpace(r.Header.Get("If-None-Match")); match != "" && match == etag {
		w.WriteHeader(http.StatusNotModified)
		return
	}
	if len(gzipPayload) > 0 && strings.Contains(r.Header.Get("Accept-Encoding"), "gzip") {
		w.Header().Set("Content-Encoding", "gzip")
		w.WriteHeader(http.StatusOK)
		_, _ = w.Write(gzipPayload)
		return
	}
	w.WriteHeader(http.StatusOK)
	_, _ = w.Write(payload)
}

func (s *Service) maybeRefreshAsync() {
	s.mu.Lock()
	if s.refreshing || (!s.lastRefresh.IsZero() && time.Since(s.lastRefresh) < refreshInterval) {
		s.mu.Unlock()
		return
	}
	s.refreshing = true
	s.mu.Unlock()

	go func() {
		ctx, cancel := context.WithTimeout(context.Background(), 30*time.Second)
		defer cancel()
		texts := s.fetchFilterLists(ctx)

		s.mu.Lock()
		defer s.mu.Unlock()
		s.refreshing = false
		s.lastRefresh = time.Now().UTC()
		if len(texts) > 0 {
			s.filterTexts = texts
		}
		s.rebuildLocked(s.filterTexts)
	}()
}

func (s *Service) fetchFilterLists(ctx context.Context) []string {
	var out []string
	for _, rawURL := range filterListURLs {
		req, err := http.NewRequestWithContext(ctx, http.MethodGet, rawURL, nil)
		if err != nil {
			continue
		}
		req.Header.Set("User-Agent", "Streamy/1.0")
		resp, err := s.client.Do(req)
		if err != nil {
			log.Printf("adguard: fetch %s failed: %v", rawURL, err)
			continue
		}
		body, err := io.ReadAll(io.LimitReader(resp.Body, 8<<20))
		resp.Body.Close()
		if err != nil || resp.StatusCode < 200 || resp.StatusCode >= 300 {
			continue
		}
		if text := strings.TrimSpace(string(body)); text != "" {
			out = append(out, text)
		}
	}
	return out
}

func (s *Service) readAsset(name string) []byte {
	if s.overrideDir != "" {
		if data, err := os.ReadFile(filepath.Join(s.overrideDir, name)); err == nil && len(data) > 0 {
			return data
		}
	}
	data, _ := embeddedAssets.ReadFile("assets/" + name)
	return data
}

func (s *Service) rebuildLocked(filterTexts []string) {
	baseRulesJSON := s.readAsset("adguard-rules.json")
	scriptlets := string(s.readAsset("adguard-scriptlets.js"))
	imaStub := string(s.readAsset("google-ima3.js"))

	rules := BuildMergedRules(baseRulesJSON, filterTexts)
	redirects := buildRedirects(imaStub)

	bundle := Bundle{
		Version:      bundleSchemaVersion,
		UpdatedAt:    time.Now().UTC().Format(time.RFC3339),
		RuleCount:    len(rules),
		IMAStubHosts: append([]string(nil), imaStubHosts...),
		Rules:        rules,
		Redirects:    redirects,
		Scriptlets:   scriptlets,
		IMAStub:      imaStub,
	}

	// Compute deterministic ETag over the content fields (excluding UpdatedAt/ETag).
	hashInput, _ := json.Marshal(struct {
		Version      int               `json:"version"`
		IMAStubHosts []string          `json:"imaStubHosts"`
		Rules        []json.RawMessage `json:"rules"`
		Redirects    []RedirectRule    `json:"redirects"`
		Scriptlets   string            `json:"scriptlets"`
		IMAStub      string            `json:"imaStub"`
	}{
		Version:      bundle.Version,
		IMAStubHosts: bundle.IMAStubHosts,
		Rules:        bundle.Rules,
		Redirects:    bundle.Redirects,
		Scriptlets:   bundle.Scriptlets,
		IMAStub:      bundle.IMAStub,
	})
	sum := sha256.Sum256(hashInput)
	etag := `"` + hex.EncodeToString(sum[:16]) + `"`
	bundle.ETag = etag

	encoded, err := json.Marshal(bundle)
	if err != nil {
		log.Printf("adguard: marshal bundle failed: %v", err)
		return
	}
	var gzBuf bytes.Buffer
	if gw, gzErr := gzip.NewWriterLevel(&gzBuf, gzip.BestCompression); gzErr == nil {
		if _, wErr := gw.Write(encoded); wErr == nil && gw.Close() == nil {
			s.gzipPayload = gzBuf.Bytes()
		}
	}
	s.payload = encoded
	s.etag = etag
}

func buildRedirects(imaStub string) []RedirectRule {
	var out []RedirectRule
	if strings.TrimSpace(imaStub) != "" {
		out = append(out, RedirectRule{
			URLFilter:   `^https?://imasdk\.googleapis\.com/js/sdkloader/ima3\.js([?].*)?$`,
			IfDomains:   append([]string(nil), imaStubHosts...),
			ContentType: "application/javascript; charset=utf-8",
			Body:        imaStub,
		})
	}
	out = append(out,
		RedirectRule{
			URLFilter:   `^https?://(securepubads\.g\.doubleclick\.net|www\.googletagservices\.com)/tag/js/gpt\.js([?].*)?$`,
			ContentType: "application/javascript; charset=utf-8",
			Body:        gptStubJS,
		},
		RedirectRule{
			URLFilter:   `^https?://pagead2\.googlesyndication\.com/pagead/js/adsbygoogle\.js([?].*)?$`,
			ContentType: "application/javascript; charset=utf-8",
			Body:        adsByGoogleStubJS,
		},
		RedirectRule{
			URLFilter:   `^https?://(secure)?pubads\.g\.doubleclick\.net/gampad/ads([?].*)?$`,
			ContentType: "application/xml; charset=utf-8",
			Body:        emptyVastXML,
		},
	)
	return out
}

// BuildMergedRules merges curated base Safari Content Blocker JSON rules with simple
// domain rules from AdGuard filter lists, scoping dynamic rules with streamingUnlessDomains
// and keeping ignore-previous-rules at the end.
func BuildMergedRules(baseJSON []byte, filterTexts []string) []json.RawMessage {
	var rawEntries []json.RawMessage
	if err := json.Unmarshal(baseJSON, &rawEntries); err != nil {
		return nil
	}

	var blockRules []json.RawMessage
	var allowRules []json.RawMessage
	for _, entry := range rawEntries {
		var meta struct {
			Action struct {
				Type string `json:"type"`
			} `json:"action"`
		}
		if json.Unmarshal(entry, &meta) == nil && meta.Action.Type == "ignore-previous-rules" {
			allowRules = append(allowRules, entry)
		} else {
			blockRules = append(blockRules, entry)
		}
	}

	exceptionDomains := make(map[string]bool)
	for _, text := range filterTexts {
		for _, rawLine := range strings.Split(text, "\n") {
			line := strings.TrimSpace(rawLine)
			if !strings.HasPrefix(line, "@@||") {
				continue
			}
			body := line[4:]
			caret := strings.IndexByte(body, '^')
			if caret <= 0 {
				continue
			}
			exceptionDomains[strings.ToLower(body[:caret])] = true
		}
	}

	seen := make(map[string]bool)
	var dynamicRules []json.RawMessage

	for _, text := range filterTexts {
		for _, rawLine := range strings.Split(text, "\n") {
			if len(dynamicRules) >= maxDynamicDomainRules {
				break
			}
			line := strings.TrimSpace(rawLine)
			if !strings.HasPrefix(line, "||") {
				continue
			}
			body := line[2:]
			caret := strings.IndexByte(body, '^')
			if caret <= 0 {
				continue
			}
			domain := strings.ToLower(body[:caret])
			suffix := body[caret+1:]
			if suffix != "" && suffix != "$third-party" && suffix != "$all" {
				continue
			}
			if !isValidFilterDomain(domain) || isProtected(domain) || exceptionDomains[domain] || seen[domain] {
				continue
			}
			seen[domain] = true

			escaped := strings.ReplaceAll(domain, ".", `\.`)
			trigger := map[string]any{
				"url-filter":    `^https?://([a-z0-9-]+\.)?` + escaped + `(/|$)`,
				"unless-domain": streamingUnlessDomains,
			}
			if suffix != "$all" {
				trigger["load-type"] = []string{"third-party"}
			}
			ruleBytes, err := json.Marshal(map[string]any{
				"trigger": trigger,
				"action":  map[string]string{"type": "block"},
			})
			if err == nil {
				dynamicRules = append(dynamicRules, json.RawMessage(ruleBytes))
			}
		}
	}

	merged := make([]json.RawMessage, 0, len(blockRules)+len(dynamicRules)+len(allowRules))
	merged = append(merged, blockRules...)
	merged = append(merged, dynamicRules...)
	merged = append(merged, allowRules...)
	return merged
}

func isValidFilterDomain(domain string) bool {
	if len(domain) < 4 || len(domain) > 253 || !strings.ContainsRune(domain, '.') {
		return false
	}
	if strings.HasPrefix(domain, ".") || strings.HasSuffix(domain, ".") || strings.HasPrefix(domain, "-") || strings.Contains(domain, "..") {
		return false
	}
	for i := 0; i < len(domain); i++ {
		c := domain[i]
		ok := (c >= 'a' && c <= 'z') || (c >= '0' && c <= '9') || c == '-' || c == '.'
		if !ok {
			return false
		}
	}
	return true
}

func isProtected(domain string) bool {
	for host := range protectedHosts {
		if domain == host || strings.HasSuffix(domain, "."+host) {
			return true
		}
	}
	return false
}
