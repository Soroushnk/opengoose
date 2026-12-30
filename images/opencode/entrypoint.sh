#!/bin/sh
set -eu
# Cross-uid tolerance for the sandbox-private state/cache dirs only
# (state volume may be written by uid 10001 in normal mode or the host
# uid in goose mode across runs). Scoped to this mkdir phase: the agent
# process itself runs with a normal umask so files it creates in a
# bind-mounted project stay conventionally permissioned.
umask 000
mkdir -p "$HOME/.cache/opencode" \
         "${XDG_STATE_HOME:-$HOME/.local/state}/opencode" \
         "${XDG_DATA_HOME:-$HOME/.local/share}/opencode" \
         "$HOME/.config/opencode"
umask 022
# Seed the offline-baked model catalog (v1 cache layout). Best-effort:
# current opencode ships a bundled catalog and can refresh models.dev
# through the egress proxy, so a miss here is not fatal.
if [ -f /opt/catalog/api.json ] && [ ! -f "$HOME/.cache/opencode/models.json" ]; then
  cp /opt/catalog/api.json "$HOME/.cache/opencode/models.json" 2>/dev/null || true
fi
export GIT_TERMINAL_PROMPT=0
export GIT_ASKPASS=/bin/true
# Managed policy denies mcp.use unless an override enables it. Still warn
# loudly when a workspace config defines MCP servers so unexpected files are
# not silently accepted (or silently blocked without explanation).
for f in ./opencode.json ./opencode.jsonc; do
  if [ -f "$f" ] && grep -q '"mcp"' "$f" 2>/dev/null; then
    echo "WARNING: $f defines MCP servers. Managed policy denies mcp.use unless overridden; audit this file before continuing." >&2
  fi
done
exec "$@"
