package adguard

import (
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
)

func TestServeBundleAndETag(t *testing.T) {
	svc := NewService("")
	// Prevent external HTTP calls during unit test.
	svc.mu.Lock()
	svc.refreshing = true
	svc.mu.Unlock()

	rec := httptest.NewRecorder()
	req := httptest.NewRequest(http.MethodGet, "/v1/adguard/bundle", nil)
	svc.ServeBundle(rec, req)

	if rec.Code != http.StatusOK {
		t.Fatalf("expected 200, got %d", rec.Code)
	}
	etag := rec.Header().Get("ETag")
	if etag == "" {
		t.Fatal("expected ETag header")
	}

	var bundle Bundle
	if err := json.Unmarshal(rec.Body.Bytes(), &bundle); err != nil {
		t.Fatalf("decode bundle: %v", err)
	}
	if bundle.Version != bundleSchemaVersion {
		t.Fatalf("expected version %d, got %d", bundleSchemaVersion, bundle.Version)
	}
	if len(bundle.Rules) == 0 {
		t.Fatal("expected non-empty rules")
	}
	if len(bundle.Redirects) < 4 {
		t.Fatalf("expected at least 4 redirects, got %d", len(bundle.Redirects))
	}
	if !strings.Contains(bundle.IMAStub, "GoogleIma3") {
		t.Fatal("expected IMAStub to include GoogleIma3")
	}
	if !strings.Contains(bundle.Scriptlets, "__streamyAdGuardInstalled") {
		t.Fatal("expected Scriptlets to include __streamyAdGuardInstalled")
	}

	// WebKit WKContentRuleList rejects disjunctions ('|') in url-filter regexes.
	for i, raw := range bundle.Rules {
		var entry struct {
			Trigger struct {
				URLFilter string `json:"url-filter"`
			} `json:"trigger"`
		}
		if err := json.Unmarshal(raw, &entry); err != nil {
			t.Fatalf("rule %d unmarshal: %v", i, err)
		}
		if strings.Contains(entry.Trigger.URLFilter, "|") {
			t.Fatalf("rule %d contains unsupported WebKit disjunction '|': %s", i, entry.Trigger.URLFilter)
		}
	}

	// Second request with If-None-Match should return 304.
	rec2 := httptest.NewRecorder()
	req2 := httptest.NewRequest(http.MethodGet, "/v1/adguard/bundle", nil)
	req2.Header.Set("If-None-Match", etag)
	svc.ServeBundle(rec2, req2)
	if rec2.Code != http.StatusNotModified {
		t.Fatalf("expected 304, got %d", rec2.Code)
	}
}

func TestBuildMergedRulesScopesDynamicRulesWithUnlessDomain(t *testing.T) {
	base := []byte(`[
		{"trigger":{"url-filter":"^https?://ads\\.example\\.com/"},"action":{"type":"block"}},
		{"trigger":{"url-filter":"^https?://allow\\.example\\.com/"},"action":{"type":"ignore-previous-rules"}}
	]`)
	filter := strings.Join([]string{
		"||tracker.bad.com^",
		"||sonyliv.com^",
		"||exempt.bad.com^",
		"@@||exempt.bad.com^",
	}, "\n")

	merged := BuildMergedRules(base, []string{filter})
	if len(merged) != 3 {
		t.Fatalf("expected 3 rules (1 base block + 1 dynamic + 1 allow), got %d", len(merged))
	}

	// Dynamic rule at index 1 must include unless-domain with *sonyliv.com.
	if !strings.Contains(string(merged[1]), `"unless-domain"`) || !strings.Contains(string(merged[1]), `"*sonyliv.com"`) {
		t.Fatalf("expected dynamic rule to include unless-domain with *sonyliv.com, got %s", string(merged[1]))
	}
	// Allow rule must stay last.
	if !strings.Contains(string(merged[2]), `"ignore-previous-rules"`) {
		t.Fatalf("expected allow rule last, got %s", string(merged[2]))
	}
}
