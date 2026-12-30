// Command gateway is the sandbox's LLM egress point. It accepts Anthropic
// API requests from the agent container and forwards them upstream.
//
// Credential modes:
//   - Injection (default, preferred): if ANTHROPIC_API_KEY in the
//     gateway's environment is a usable key, client credentials are
//     stripped and the gateway key is injected. The agent only ever
//     holds a dummy sentinel.
//   - Passthrough: if the gateway key is unset or the documented
//     placeholder, the client's own credential (e.g. saved via
//     OpenCode's in-TUI /connect) is forwarded untouched. Less safe
//     (the real key then lives in the agent container's state volume)
//     but lets users configure everything inside OpenCode itself.
//
// Upstream forwarding honours the standard proxy environment
// (HTTPS_PROXY/HTTP_PROXY/NO_PROXY, read by http.ProxyFromEnvironment),
// so setting UPSTREAM_PROXY in the sandbox .env routes LLM traffic
// through a host/LAN proxy via CONNECT — something nginx OSS cannot do.
// With no proxy set it connects directly from the gateway container,
// which (unlike the agent) has an egress network leg.
//
// Only /v1/* (and the legacy bare /messages alias) is proxied; everything
// else is 403. A per-IP token bucket mirrors the old nginx rate limit.
// Stdlib only, so the binary builds offline and audits in one sitting.
package main

import (
	"context"
	"fmt"
	"io"
	"log"
	"net"
	"net/http"
	"net/http/httputil"
	"net/url"
	"os"
	"os/signal"
	"strings"
	"sync"
	"syscall"
	"time"
)

const maxBodyBytes = 32 << 20 // 32 MiB, matches the old nginx limit

func getenv(key, def string) string {
	if v := os.Getenv(key); v != "" {
		return v
	}
	return def
}

// ---- per-IP token bucket (rate 60/min, burst 20, as before) ----
type bucket struct {
	tokens float64
	last   time.Time
}

type limiter struct {
	mu      sync.Mutex
	buckets map[string]*bucket
	rate    float64 // tokens per second
	burst   float64
}

func newLimiter(ratePerSec, burst float64) *limiter {
	return &limiter{buckets: map[string]*bucket{}, rate: ratePerSec, burst: burst}
}

func (l *limiter) allow(ip string) bool {
	l.mu.Lock()
	defer l.mu.Unlock()
	now := time.Now()
	if len(l.buckets) > 4096 { // opportunistic sweep, keeps the map bounded
		for k, b := range l.buckets {
			if now.Sub(b.last) > 10*time.Minute {
				delete(l.buckets, k)
			}
		}
	}
	b, ok := l.buckets[ip]
	if !ok {
		b = &bucket{tokens: l.burst, last: now}
		l.buckets[ip] = b
	}
	b.tokens += now.Sub(b.last).Seconds() * l.rate
	if b.tokens > l.burst {
		b.tokens = l.burst
	}
	b.last = now
	if b.tokens >= 1 {
		b.tokens--
		return true
	}
	return false
}

// ---- status-recording ResponseWriter (must keep Flush for SSE) ----
type statusWriter struct {
	http.ResponseWriter
	status int
	wrote  bool
}

func (w *statusWriter) WriteHeader(code int) {
	if !w.wrote {
		w.status = code
		w.wrote = true
	}
	w.ResponseWriter.WriteHeader(code)
}

func (w *statusWriter) Write(p []byte) (int, error) {
	if !w.wrote {
		w.WriteHeader(http.StatusOK)
	}
	return w.ResponseWriter.Write(p)
}

// Flush is required by httputil.ReverseProxy for streaming (SSE) responses.
func (w *statusWriter) Flush() {
	if f, ok := w.ResponseWriter.(http.Flusher); ok {
		f.Flush()
	}
}

func remoteIP(r *http.Request) string {
	ip, _, err := net.SplitHostPort(r.RemoteAddr)
	if err != nil {
		return r.RemoteAddr
	}
	return ip
}

func healthcheck() {
	c := &http.Client{Timeout: 3 * time.Second}
	resp, err := c.Get("http://127.0.0.1:" + getenv("PORT", "4000") + "/healthz")
	if err != nil {
		os.Exit(1)
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		os.Exit(1)
	}
}

func upstreamError(w http.ResponseWriter, r *http.Request, err error) {
	log.Printf("%s %s upstream error: %v", r.Method, r.URL.Path, err)
	w.WriteHeader(http.StatusBadGateway)
	io.WriteString(w, "bad gateway\n")
}

// makeAnthropicProxy builds the proxy for the Anthropic leg. The upstream
// host (including a non-default port) is preserved in the Host header so
// self-hosted endpoints like LiteLLM work on custom ports.
func makeAnthropicProxy(upstream *url.URL, apiKey string, inject bool, transport http.RoundTripper) *httputil.ReverseProxy {
	upstreamPath := strings.TrimSuffix(upstream.Path, "/")
	return &httputil.ReverseProxy{
		FlushInterval: -1, // flush every chunk: SSE streaming
		Transport:     transport,
		Director: func(req *http.Request) {
			req.URL.Scheme = upstream.Scheme
			req.URL.Host = upstream.Host
			if upstreamPath != "" {
				req.URL.Path = upstreamPath + req.URL.Path
			}
			req.Host = upstream.Host
			// Del canonicalizes case, so X-Api-Key/x-api-key variants go too.
			req.Header.Del("Cookie")
			req.Header.Del("Proxy-Authorization")
			if inject {
				// Strip anything the agent sent; inject the gateway key.
				req.Header.Del("Authorization")
				req.Header.Del("X-Api-Key")
				req.Header.Set("X-Api-Key", apiKey)
			}
			// Passthrough mode: leave the client's X-Api-Key/Authorization
			// untouched (it is whatever OpenCode saved via /connect, or
			// the dummy sentinel, which upstream will reject).
		},
		ErrorHandler: upstreamError,
	}
}

// makeOpenRouterProxy builds the proxy for /or/* -> OPENROUTER_UPSTREAM.
func makeOpenRouterProxy(upstream *url.URL, apiKey string, inject bool, transport http.RoundTripper) *httputil.ReverseProxy {
	upstreamPath := strings.TrimSuffix(upstream.Path, "/")
	return &httputil.ReverseProxy{
		FlushInterval: -1,
		Transport:     transport,
		Director: func(req *http.Request) {
			req.URL.Scheme = upstream.Scheme
			req.URL.Host = upstream.Host
			req.URL.Path = upstreamPath + strings.TrimPrefix(req.URL.Path, "/or")
			req.URL.RawPath = ""
			req.Host = upstream.Host
			req.Header.Del("Cookie")
			req.Header.Del("Proxy-Authorization")
			if inject {
				req.Header.Del("Authorization")
				req.Header.Del("X-Api-Key")
				req.Header.Set("Authorization", "Bearer "+apiKey)
			}
		},
		ErrorHandler: upstreamError,
	}
}

func newHandler(anthropicProxy, openRouterProxy http.Handler, lim *limiter) http.Handler {
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		sw := &statusWriter{ResponseWriter: w, status: http.StatusOK}
		path := r.URL.Path
		switch {
		case path == "/healthz":
			sw.WriteHeader(http.StatusOK)
			io.WriteString(sw, "ok\n")
			return
		case strings.HasPrefix(path, "/or/"):
			if !lim.allow(remoteIP(r)) {
				sw.WriteHeader(http.StatusTooManyRequests)
				io.WriteString(sw, "rate limited\n")
				log.Printf("%s %s %d %s rate-limited", r.Method, path, sw.status, remoteIP(r))
				return
			}
			if r.ContentLength > maxBodyBytes {
				sw.WriteHeader(http.StatusRequestEntityTooLarge)
				io.WriteString(sw, "too large\n")
				return
			}
			r.Body = http.MaxBytesReader(sw, r.Body, maxBodyBytes)
			openRouterProxy.ServeHTTP(sw, r)
			log.Printf("%s %s %d %s", r.Method, r.URL.Path, sw.status, remoteIP(r))
		case path == "/messages":
			// Legacy-baseURL alias: some OpenCode builds append /messages
			// to their configured baseURL.
			r.URL.Path = "/v1/messages"
			fallthrough
		case strings.HasPrefix(path, "/v1/"):
			if !lim.allow(remoteIP(r)) {
				sw.WriteHeader(http.StatusTooManyRequests)
				io.WriteString(sw, "rate limited\n")
				log.Printf("%s %s %d %s rate-limited", r.Method, path, sw.status, remoteIP(r))
				return
			}
			if r.ContentLength > maxBodyBytes {
				sw.WriteHeader(http.StatusRequestEntityTooLarge)
				io.WriteString(sw, "too large\n")
				return
			}
			r.Body = http.MaxBytesReader(sw, r.Body, maxBodyBytes)
			anthropicProxy.ServeHTTP(sw, r)
			log.Printf("%s %s %d %s", r.Method, r.URL.Path, sw.status, remoteIP(r))
		default:
			sw.WriteHeader(http.StatusForbidden)
			io.WriteString(sw, "denied\n")
			log.Printf("%s %s %d %s", r.Method, path, sw.status, remoteIP(r))
		}
	})
}

func main() {
	if len(os.Args) > 1 && os.Args[1] == "-healthcheck" {
		healthcheck()
		return
	}
	log.SetFlags(log.LstdFlags | log.LUTC)
	log.SetPrefix("gateway: ")

	apiKey := os.Getenv("ANTHROPIC_API_KEY")
	if apiKey == "" {
		log.Fatal("ANTHROPIC_API_KEY is not set")
	}
	// Injection mode requires a usable gateway key; the placeholder from
	// .env.example (or an empty value slipping through) means passthrough.
	inject := apiKey != "sk-ant-REPLACE_ME"
	upstreamStr := getenv("ANTHROPIC_UPSTREAM", "https://api.anthropic.com")
	upstream, err := url.Parse(upstreamStr)
	if err != nil || upstream.Host == "" || (upstream.Scheme != "http" && upstream.Scheme != "https") {
		log.Fatalf("invalid ANTHROPIC_UPSTREAM %q", upstreamStr)
	}

	// OpenRouter leg: /or/* -> OPENROUTER_UPSTREAM (default
	// https://openrouter.ai/api/v1). Same credential logic as the
	// Anthropic leg: inject OPENROUTER_API_KEY from the gateway env
	// when usable, otherwise pass the client's credential through
	// (in-TUI /connect saved key).
	orKey := os.Getenv("OPENROUTER_API_KEY")
	orInject := orKey != "" && orKey != "sk-or-REPLACE_ME"
	orUpstreamStr := getenv("OPENROUTER_UPSTREAM", "https://openrouter.ai/api/v1")
	orUpstream, err := url.Parse(orUpstreamStr)
	if err != nil || orUpstream.Host == "" || (orUpstream.Scheme != "http" && orUpstream.Scheme != "https") {
		log.Fatalf("invalid OPENROUTER_UPSTREAM %q", orUpstreamStr)
	}

	transport := &http.Transport{
		Proxy: http.ProxyFromEnvironment, // honours HTTPS_PROXY/NO_PROXY etc.
		DialContext: (&net.Dialer{
			Timeout:   10 * time.Second,
			KeepAlive: 30 * time.Second,
		}).DialContext,
		TLSHandshakeTimeout:   10 * time.Second,
		ExpectContinueTimeout: 1 * time.Second,
		MaxIdleConns:          32,
		IdleConnTimeout:       90 * time.Second,
		// No ResponseHeaderTimeout / total timeout: long generations and
		// SSE streams stay open (the old nginx read timeout was 900s idle).
	}

	lim := newLimiter(1, 20) // 60/min sustained, burst 20
	anthropicProxy := makeAnthropicProxy(upstream, apiKey, inject, transport)
	openRouterProxy := makeOpenRouterProxy(orUpstream, orKey, orInject, transport)
	handler := newHandler(anthropicProxy, openRouterProxy, lim)

	addr := ":" + getenv("PORT", "4000")
	proxyDesc := "direct"
	if p := os.Getenv("HTTPS_PROXY"); p != "" {
		if u, err := url.Parse(p); err == nil {
			proxyDesc = u.Redacted() // never log credentials unredacted
		} else {
			proxyDesc = "<set, unparseable>"
		}
	}
	authMode := "passthrough (client credential forwarded)"
	if inject {
		authMode = "injected (gateway key)"
	}
	orMode := "passthrough (client credential forwarded)"
	if orInject {
		orMode = "injected (gateway key)"
	}
	log.Printf("listening on %s upstream=%s proxy=%s auth=%s openrouter=%s auth=%s", addr, upstreamStr, proxyDesc, authMode, orUpstreamStr, orMode)
	srv := &http.Server{
		Addr:              addr,
		Handler:           handler,
		ReadHeaderTimeout: 10 * time.Second,
		// No WriteTimeout: SSE streams are long-lived.
	}

	ctx, stop := signal.NotifyContext(context.Background(), os.Interrupt, syscall.SIGTERM)
	defer stop()
	go func() {
		<-ctx.Done()
		shutdownCtx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
		defer cancel()
		_ = srv.Shutdown(shutdownCtx)
	}()

	fmt.Fprintln(os.Stderr, "gateway ready")
	if err := srv.ListenAndServe(); err != nil && err != http.ErrServerClosed {
		log.Fatal(err)
	}
}
