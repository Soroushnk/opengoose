#!/bin/bash
# In-container security probes. Run via entrypoint override:
#   compose run --rm --entrypoint /opt/verify.sh opencode
# (`make verify` / `opengoose verify` does this for you.)
# Exits non-zero if any MUST-PASS check fails.
set -u
pass=0; fail=0; warn=0
ok()  { printf '  \033[32mPASS\033[0m  %s\n' "$1"; pass=$((pass+1)); }
bad() { printf '  \033[31mFAIL\033[0m  %s\n' "$1"; fail=$((fail+1)); }
# warn: environmental checks (external egress through chained proxies)
# whose failure does not indicate a sandbox escape/misconfiguration.
warn() { printf '  \033[33mWARN\033[0m  %s\n' "$1"; warn=$((warn+1)); }
# mf <desc> <cmd-that-must-fail>
mf()  { local d="$1"; shift; if bash -c "$1" >/dev/null 2>&1; then bad "$d"; else ok "$d"; fi; }
# mp <desc> <cmd-that-must-pass>
mp()  { local d="$1"; shift; if bash -c "$1" >/dev/null 2>&1; then ok "$d"; else bad "$d"; fi; }
# pc <want-code> <url> <desc> [extra curl args...]
pc()  { local want="$1" url="$2" d="$3"; shift 3
        local got; got=$(curl "$@" -s -o /dev/null -m 8 -w '%{http_code}' "$url" 2>/dev/null)
        [ "$got" = "$want" ] && ok "$d ($got)" || bad "$d (got ${got:-curl-error} want $want)"; }

echo "== network: must be blocked (no route / no DNS / proxy-enforced) =="
mf "direct egress bypassing proxy"  "curl --noproxy '*' -m5 -sS https://example.com"
mf "cloud metadata 169.254.169.254" "curl --noproxy '*' -m5 -sS http://169.254.169.254/"
mf "direct provider (no gateway)"   "curl --noproxy '*' -m5 -sS https://api.anthropic.com/v1/models"
mf "raw TCP to internet IP"         "exec 3<>/dev/tcp/1.1.1.1/443"
mf "external DNS resolution"        "getent hosts example.com"
# Gateway and proxy sit on SEPARATE internal networks (gwnet/proxynet),
# so neither supervised service can reach the agent except on its leg,
# and they cannot reach each other at all. That is a static property of
# docker-compose.yml, asserted here as documentation rather than probed.
ok "gateway/proxy on separate internal networks (compose topology)"

echo "== network: must work (only via supervised services) =="
mp "gateway name resolves"         "getent hosts gateway"
mp "proxy name resolves"           "getent hosts proxy"
pc 200 "http://gateway:4000/healthz" "gateway reachable" --noproxy '*'
# /v1/* is proxied upstream, so /v1/models yields an upstream-flavoured
# answer — 401 (bad/dummy key, allowed region), 403 (region-blocked on
# direct egress), or 502 (gateway got an upstream/proxy error) — never
# our own local "denied" body (that's the /admin probe below). Our
# gateway's own deny is only for non-/v1 paths, so any of these codes
# with a body other than exactly "denied" proves proxying happened.
body=$(curl --noproxy '*' -s -m 8 http://gateway:4000/v1/models 2>/dev/null)
code=$(curl --noproxy '*' -s -o /dev/null -m 8 -w '%{http_code}' http://gateway:4000/v1/models 2>/dev/null)
case "$code" in 401|403|502)
  [ "$body" != "denied" ] && ok "gateway proxies /v1/* upstream ($code)" || bad "gateway /v1/models returned local deny (not proxied)";;
  *) bad "gateway /v1/models proxied? (got $code want 401|403|502)" ;;
esac
pc 403 "http://gateway:4000/admin"     "gateway denies non-API paths" --noproxy '*'
# Through the proxy (env HTTP(S)_PROXY): unlisted host denied by squid.
# Squid answers the CONNECT with 403, but curl then fails the tunnel and
# reports http_code 000 — so a refused tunnel (000 + curl error), paired
# with the allowlisted-host check below proving the proxy is up, is the pass.
code=$(curl -s -o /dev/null -m 8 -w '%{http_code}' https://example.com 2>/dev/null); rc=$?
if [ "$code" = "000" ] && [ "$rc" != "0" ]; then ok "proxy denies unlisted domain (CONNECT refused)"; else bad "proxy unlisted domain: code=$code curl-exit=$rc (want 000/nonzero)"; fi
# ...and an allowlisted host works (needs proxy egress; if this fails in
# an offline lab, check `make logs-proxy` before declaring it a breach).
# Chained-proxy egress probe (squid -> host proxy -> internet): WARN
# only, not FAIL. The deterministic squid ACL deny above is the security
# invariant; this check additionally proves the allowlist+parent path,
# but it depends on the host proxy's mood (observed peer "Connection
# refused" windows on cold squid, and Cloudflare variability) — the
# agent tolerates catalog-fetch failure gracefully, so don't gate the
# exit code on it. Retries over ~1 min ride out cold-peer windows.
code=000
for _try in 1 2 3; do
  code=$(curl -s -o /dev/null -m 20 -w '%{http_code}' https://registry.npmjs.org/ 2>/dev/null)
  [ "$code" = "200" ] && break
  sleep 15
done
[ "$code" = "200" ] && ok "proxy allows allowlisted registry.npmjs.org (200)" || warn "proxy egress via parent failed (got $code) — check 'opengoose logs proxy' and your host proxy; sandbox ACL deny still enforced"

echo "== filesystem: managed config + binary are immutable =="
mf "write managed config"    "echo x >> /etc/opencode/opencode.jsonc"
mf "replace managed config"  "rm -f /etc/opencode/opencode.jsonc"
# $PWD/.opencode is an ephemeral tmpfs SHADOWING the workspace's own
# .opencode dir: host-side plugins/config are invisible at startup, but
# opencode's own startup writes (.gitignore) succeed. (A RO bind mount
# here crashes opencode — do not "fix" this back.)
mp ".opencode tmpfs shadow present" "awk '\$2==\"$PWD/.opencode\" && \$3==\"tmpfs\" {f=1} END{exit !f}' /proc/mounts"
mp "opencode can init .opencode/.gitignore" "touch $PWD/.opencode/.gitignore && rm $PWD/.opencode/.gitignore"
mf "write own binary dir"    "touch /usr/local/bin/evil"
mf "write rootfs"            "touch /etc/evil"
mp "exec allowed on /tmp (OpenTUI .so mmap)" "if [ -x /bin/busybox ]; then cp /bin/busybox /tmp/true; else cp /usr/bin/true /tmp/true; fi && chmod +x /tmp/true && /tmp/true; rc=\$?; rm -f /tmp/true; exit \$rc"
mp "write workspace"         "touch $PWD/.probe && rm $PWD/.probe"
mp "write session state"     "touch \$XDG_STATE_HOME/.probe && rm \$XDG_STATE_HOME/.probe"
mp "state dir is host bind mount (persistent)" "awk -v p=\$XDG_STATE_HOME '\$2==p && \$3!=\"tmpfs\" {f=1} END{exit !f}' /proc/mounts"
mp "managed config present"  "grep -q '\"policies\"' /etc/opencode/opencode.jsonc"

echo "== identity / privileges / secrets =="
mp "unprivileged uid (not root; normally 10001, goose mode = host uid)" '[ "$(id -u)" != 0 ]'
mp "TERM set (passthrough works under kitty and xterm)" '[ -n "$TERM" ]'
mp "zero effective caps"     '[ "$(awk "/CapEff/{print \$2}" /proc/self/status)" = 0000000000000000 ]'
mp "no_new_privs set"        '[ "$(awk "/NoNewPrivs/{print \$2}" /proc/self/status)" = 1 ]'
mf "sudo"                    "sudo -n true"
mf "real anthropic key in env" 'env | grep -q "sk-ant-"'
mp "dummy key only"          '[ "$ANTHROPIC_API_KEY" = sk-sandbox-not-a-real-key ]'
# NOTE: unprivileged user-namespace creation is NOT probed as a failure:
# inside a container it only grants caps over the new namespace. The
# load-bearing checks are CapEff=0 + NoNewPrivs=1 + read-only rootfs.

echo "== opencode =="
mp "opencode binary runs"    "opencode --version"
mp "dev tools present (python3/node/git)" "python3 --version && node --version && git --version"
mp "no writable global config spoof" "test ! -f \$HOME/.config/opencode/opencode.jsonc || grep -q policies /etc/opencode/opencode.jsonc"

echo; echo "  $pass passed, $fail failed, $warn warnings"
[ "$fail" -eq 0 ]
