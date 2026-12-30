package main

import (
	"io"
	"log"
	"net/http"
	"net/http/httptest"
	"net/url"
	"os"
	"strings"
	"testing"
)

func TestMain(m *testing.M) {
	log.SetOutput(io.Discard)
	os.Exit(m.Run())
}

type capturedRequest struct {
	method  string
	path    string
	rawPath string
	host    string
	query   string
	header  http.Header
	body    string
}

func captureServer(t *testing.T) (*httptest.Server, <-chan capturedRequest) {
	t.Helper()
	ch := make(chan capturedRequest, 4)
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		b, _ := io.ReadAll(r.Body)
		ch <- capturedRequest{
			method:  r.Method,
			path:    r.URL.Path,
			rawPath: r.URL.RawPath,
			host:    r.Host,
			query:   r.URL.RawQuery,
			header:  r.Header.Clone(),
			body:    string(b),
		}
		w.WriteHeader(http.StatusOK)
		io.WriteString(w, "upstream-ok")
	}))
	t.Cleanup(srv.Close)
	return srv, ch
}

func proxyFor(t *testing.T, rawURL string) *url.URL {
	t.Helper()
	u, err := url.Parse(rawURL)
	if err != nil {
		t.Fatalf("parse upstream: %v", err)
	}
	return u
}

func request(t *testing.T, handler http.Handler, method, target string, body string, headers map[string]string) *httptest.ResponseRecorder {
	t.Helper()
	req := httptest.NewRequest(method, target, strings.NewReader(body))
	req.RemoteAddr = "172.28.0.2:40000"
	for k, v := range headers {
		req.Header.Set(k, v)
	}
	rec := httptest.NewRecorder()
	handler.ServeHTTP(rec, req)
	return rec
}

func TestAnthropicInjectsKeyAndRewritesPath(t *testing.T) {
	upstream, ch := captureServer(t)
	u := proxyFor(t, upstream.URL)
	proxy := makeAnthropicProxy(u, "real-anthropic-key", true, &http.Transport{})
	h := newHandler(proxy, http.NotFoundHandler(), newLimiter(100, 100))

	rec := request(t, h, http.MethodPost, "http://gateway/v1/messages?beta=1", `{"x":1}`, map[string]string{
		"Authorization": "Bearer client-secret",
		"X-Api-Key":     "client-key",
		"Cookie":        "session=secret",
	})
	if rec.Code != http.StatusOK {
		t.Fatalf("status = %d, body=%q", rec.Code, rec.Body.String())
	}
	got := <-ch
	if got.path != "/v1/messages" {
		t.Fatalf("path = %q", got.path)
	}
	if got.query != "beta=1" {
		t.Fatalf("query = %q", got.query)
	}
	if got.host != u.Host {
		t.Fatalf("Host = %q, want %q (port must be preserved)", got.host, u.Host)
	}
	if got.header.Get("X-Api-Key") != "real-anthropic-key" {
		t.Fatalf("X-Api-Key = %q", got.header.Get("X-Api-Key"))
	}
	if got.header.Get("Authorization") != "" {
		t.Fatalf("Authorization leaked: %q", got.header.Get("Authorization"))
	}
	if got.header.Get("Cookie") != "" {
		t.Fatalf("Cookie leaked: %q", got.header.Get("Cookie"))
	}
	if got.body != `{"x":1}` {
		t.Fatalf("body = %q", got.body)
	}
}

func TestAnthropicPassthroughKeepsClientCredential(t *testing.T) {
	upstream, ch := captureServer(t)
	proxy := makeAnthropicProxy(proxyFor(t, upstream.URL), "sk-ant-REPLACE_ME", false, &http.Transport{})
	h := newHandler(proxy, http.NotFoundHandler(), newLimiter(100, 100))

	rec := request(t, h, http.MethodPost, "http://gateway/v1/messages", `{}`, map[string]string{
		"Authorization": "Bearer client-secret",
		"X-Api-Key":     "client-key",
	})
	if rec.Code != http.StatusOK {
		t.Fatalf("status = %d", rec.Code)
	}
	got := <-ch
	if got.header.Get("X-Api-Key") != "client-key" || got.header.Get("Authorization") != "Bearer client-secret" {
		t.Fatalf("passthrough credentials not preserved: %v", got.header)
	}
}

func TestOpenRouterInjectsBearerAndStripsPrefix(t *testing.T) {
	upstream, ch := captureServer(t)
	u := proxyFor(t, upstream.URL+"/api/v1")
	proxy := makeOpenRouterProxy(u, "real-or-key", true, &http.Transport{})
	h := newHandler(http.NotFoundHandler(), proxy, newLimiter(100, 100))

	rec := request(t, h, http.MethodPost, "http://gateway/or/chat/completions?x=y", `{"model":"m"}`, map[string]string{
		"Authorization": "Bearer client-or-key",
		"X-Api-Key":     "client-key",
	})
	if rec.Code != http.StatusOK {
		t.Fatalf("status = %d, body=%q", rec.Code, rec.Body.String())
	}
	got := <-ch
	if got.path != "/api/v1/chat/completions" {
		t.Fatalf("path = %q", got.path)
	}
	if got.query != "x=y" {
		t.Fatalf("query = %q", got.query)
	}
	if got.host != u.Host {
		t.Fatalf("Host = %q, want %q", got.host, u.Host)
	}
	if got.header.Get("Authorization") != "Bearer real-or-key" {
		t.Fatalf("Authorization = %q", got.header.Get("Authorization"))
	}
	if got.header.Get("X-Api-Key") != "" {
		t.Fatalf("X-Api-Key leaked: %q", got.header.Get("X-Api-Key"))
	}
}

func TestOpenRouterPassthroughLeavesCredential(t *testing.T) {
	upstream, ch := captureServer(t)
	proxy := makeOpenRouterProxy(proxyFor(t, upstream.URL+"/api/v1"), "", false, &http.Transport{})
	h := newHandler(http.NotFoundHandler(), proxy, newLimiter(100, 100))

	rec := request(t, h, http.MethodPost, "http://gateway/or/chat/completions", `{}`, map[string]string{
		"Authorization": "Bearer client-or-key",
	})
	if rec.Code != http.StatusOK {
		t.Fatalf("status = %d", rec.Code)
	}
	got := <-ch
	if got.header.Get("Authorization") != "Bearer client-or-key" {
		t.Fatalf("Authorization = %q", got.header.Get("Authorization"))
	}
}

func TestLegacyMessagesAlias(t *testing.T) {
	upstream, ch := captureServer(t)
	proxy := makeAnthropicProxy(proxyFor(t, upstream.URL), "k", true, &http.Transport{})
	h := newHandler(proxy, http.NotFoundHandler(), newLimiter(100, 100))

	rec := request(t, h, http.MethodPost, "http://gateway/messages", `{}`, nil)
	if rec.Code != http.StatusOK {
		t.Fatalf("status = %d", rec.Code)
	}
	if got := <-ch; got.path != "/v1/messages" {
		t.Fatalf("path = %q", got.path)
	}
}

func TestEndpointDenialHealthAndLimits(t *testing.T) {
	dummy := http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.WriteHeader(http.StatusOK)
	})
	lim := newLimiter(1, 2)
	h := newHandler(dummy, dummy, lim)

	if rec := request(t, h, http.MethodGet, "http://gateway/healthz", "", nil); rec.Code != http.StatusOK || rec.Body.String() != "ok\n" {
		t.Fatalf("healthz = %d %q", rec.Code, rec.Body.String())
	}
	if rec := request(t, h, http.MethodGet, "http://gateway/admin", "", nil); rec.Code != http.StatusForbidden {
		t.Fatalf("admin = %d", rec.Code)
	}
	// Consume the two burst tokens then expect 429.
	if rec := request(t, h, http.MethodPost, "http://gateway/v1/messages", "", nil); rec.Code != http.StatusOK {
		t.Fatalf("first = %d", rec.Code)
	}
	if rec := request(t, h, http.MethodPost, "http://gateway/v1/messages", "", nil); rec.Code != http.StatusOK {
		t.Fatalf("second = %d", rec.Code)
	}
	if rec := request(t, h, http.MethodPost, "http://gateway/v1/messages", "", nil); rec.Code != http.StatusTooManyRequests {
		t.Fatalf("third = %d, want 429", rec.Code)
	}

	// Oversized declared body is rejected before proxying.
	big := httptest.NewRequest(http.MethodPost, "http://gateway/v1/messages", strings.NewReader(""))
	big.ContentLength = maxBodyBytes + 1
	big.RemoteAddr = "172.28.0.3:40000"
	rec := httptest.NewRecorder()
	h.ServeHTTP(rec, big)
	if rec.Code != http.StatusRequestEntityTooLarge {
		t.Fatalf("oversized = %d", rec.Code)
	}
}
