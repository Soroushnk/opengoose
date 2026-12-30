# Changelog

The full package history (including pre-1.6 releases) lives in
[`debian/changelog`](debian/changelog). Recent highlights:

## 1.6.2

- Add `install.sh`: a curl-callable Debian/Ubuntu installer with Docker/Podman
  detection, prerequisite setup, Debian-package or `--local` user install, and
  `init`/`doctor` configuration.
- Read OpenCode 2.x host and sandbox credentials from the SQLite `credential`
  table, preferring active plain API-key entries and ignoring OAuth entries,
  with legacy `auth.json` fallback. Rotated host keys are picked up on the next
  opengoose launch.
- Fix Squid configuration permissions when chaining an upstream proxy
  (`0644` bind-mounted config for the non-root Squid process; host state
  directory stays `0700`) and avoid `cp -a` ownership errors when syncing state.
- Add installer and host credential import test coverage.

## 1.6.1

- Refresh unmodified per-user managed-policy copies on upgrade; back up and
  replace legacy pre-1.6 beta-seeded policy copies so the V2
  `policies`/`permissions` layers apply after upgrades.
- Rewrite README, manpage, and agent instructions for the current 1.6 V2
  policy, host-backed state, OpenRouter support, and GHCR image flow.
- Report Anthropic and OpenRouter key status separately; allow OpenRouter-only
  gateway configuration; support `OPENCODE_BASE_IMAGE` in `.env`; remove the
  stale npm version fallback.
- Keep the rendered squid config at `0600`, chain squid through
  admin-defaults `UPSTREAM_PROXY` as well, and keep state roots/mode parents
  at `0700` around bind-mounted leaf directories.
- Check the newest OpenCode GitHub release on every launch (latest channel
  remains the default), pull and rebuild automatically when it changes, and
  fall back cleanly to the newest locally built image offline or on failure.
- Let OpenCode choose the model/provider from its own config or TUI: removed
  the forced `OPENCODE_MODEL` default/policy override. Import the user's
  existing host OpenCode config once into sandbox state and borrow host
  `auth.json` API keys for gateway injection when `.env`/TUI credentials are
  not set.
- Gateway: preserve the upstream `Host` header with custom ports, graceful
  shutdown, and Go unit tests. Add Python unit tests and GitHub Actions CI.
- Add `SECURITY.md`, `CONTRIBUTING.md`, gateway restart policy, and ignore
  runtime `.opencode/` artifacts.

## 1.6.0

- Track the newest OpenCode release by default (`OPENCODE_CHANNEL=latest`) or
  pin the shipped digest (`pinned`).
- Move to stable OpenCode V2 (2.5.1) with the full V2 managed policy.
- Add OpenRouter routing through the gateway and host-backed state/config/
  cache persistence.

See `debian/changelog` for the complete list and earlier releases.
