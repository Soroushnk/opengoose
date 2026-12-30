# opengoose

Run [OpenCode](https://opencode.ai) — an AI coding agent that normally executes
with all of *your* authority — inside a locked-down container sandbox, and
install the whole setup as a Debian package.

By default the real provider keys stay in a separate gateway container (TUI
`/connect` passthrough is opt-in and documented below), the agent has no
route to the internet or external DNS, and only an explicit allowlist of
package-registry hosts is reachable through a CONNECT-only egress proxy.
Policy, gateway, egress, and state-layout choices are documented below; the
in-container probes in `images/opencode/verify.sh` check the load-bearing
ones.

## Architecture

```
opencode (unprivileged uid, RO rootfs, cap_drop ALL, no-new-privs, 4 GiB)
   │  gwnet (internal, no route, no external DNS)
   ├──► gateway 172.28.0.10:4000 ──egress──► api.anthropic.com / openrouter.ai
   │                                         [real API keys live HERE]
   │                                         └── optional UPSTREAM_PROXY (CONNECT)
   │  proxynet (internal, no route, no external DNS)
   └──► proxy   172.29.0.11:3128 ──egress──► allowlisted CONNECT only
                                              (registry.npmjs.org, pypi.org,
                                               files.pythonhosted.org, models.dev,
                                               models.opencode.ai)
```

Key properties:

- **Split internal networks.** `opencode` reaches `gateway` on `gwnet` and
  `proxy` on `proxynet`; the gateway and proxy cannot reach each other. Both
  agent networks are `internal: true` (no NAT, no default route, no external
  DNS). Docker's embedded DNS is disabled in the agent via
  `dns: ["127.0.0.1"]`.
- **Credentials.** The gateway strips client credentials and injects the real
  key in injection mode. The agent only holds dummy sentinels.
- **Managed policy.** `policy/opencode.jsonc` is mounted read-only at
  `/etc/opencode/opencode.jsonc` (highest precedence) and carries the V2
  `policies` hard-deny layer plus ordered `permissions` rules. See
  `policy/opencode.jsonc` for the exact provider lock, plugin disables,
  tool rules, and instructions.
- **Container hardening.** Read-only rootfs, `cap_drop: [ALL]`,
  `no-new-privileges`, resource limits, `json-file` log caps, ephemeral tmpfs
  over the workspace's `.opencode/` so a cloned repo cannot inject
  plugins/config through it.
- **Egress proxy.** Squid accepts only `CONNECT` to port 443 for allowlisted
  hosts; adding a host to `proxy/squid.conf` authorises exfiltration to it
  (tunnels are opaque), so review additions carefully.
- **Optional gVisor.** `--gvisor` / `compose.gvisor.yml` runs the agent under
  `runsc` when installed on the host; it adds a user-space kernel boundary and
  never adds `CAP_SYS_ADMIN` or `seccomp=unconfined`.
- **Debian package.** `make deb` builds a debhelper package with data in
  `/usr/share/opengoose`, wrapper `/usr/bin/opengoose`, admin defaults conffile
  `/etc/opengoose/defaults.conf`, and docs/manpage. It starts no service,
  pulls no image, adds no users to `docker`, and never touches host
  `/etc/opencode/`.

### Honest limits

- **Shell `allow` is arbitrary code execution inside the sandbox.** The
  container and network boundary is the real enforcement. Tool-layer rules
  (`.env` read deny, external-directory rules, etc.) are defence-in-depth;
  shell can bypass file-tool rules. Keep real secrets out of a workspace you
  open with `opengoose`.
- **Allowlisting a host authorises exfiltration to that host.** A CONNECT
  tunnel is opaque; any allowlisted registry/CDN can receive arbitrary bytes.
  Keep the squid allowlist minimal and review it like code.
- **Spend is not capped by the gateway.** The gateway forwards requests
  without validating the JSON `model` field. Use a dedicated, spend-limited
  provider key. For per-model budgets or virtual keys, point
  `ANTHROPIC_UPSTREAM` / `OPENROUTER_UPSTREAM` at LiteLLM or a similar router.
- **The gateway sees every prompt** (that is its job). Session state, logs,
  and saved `/connect` credentials persist on the host — treat them as
  sensitive.
- **State directory permissions.** Per-mode bind-mounted leaf directories are
  world-writable (`0777`) so the container uid can write when the host user
  differs; the state root and mode parent are `0700` to keep other local users
  out. This is designed for a single-user workstation; do not share a host
  account that can reach your state tree. Workspace files written in normal
  mode are owned by uid 10001 (`_apt`-like squatter); use goose mode or
  rootless Podman if you want host ownership.
- **Docker group membership is root-equivalent.** Prefer rootless **Podman**
  for a single-user workstation (`podman` / `podman-compose` is selected when
  Docker is unavailable, or force `OPS_ENGINE=podman`). Podman parity is
  best-effort but uses the same Compose topology.

## Requirements

- Linux with Docker (daemon + Compose v2 or `docker-compose`) or rootless
  Podman (`podman` + `podman-compose` or `podman compose`).
- Python 3 (used by the wrapper for release lookup, host config/auth import,
  `sessions`, and the pty bridge) and `curl` for `OPENCODE_CHANNEL=latest`
  release resolution.
- Optional: `gVisor` (`runsc`) for `--gvisor`; `debhelper` + `dpkg-dev` for
  building the `.deb`.

Debian package dependencies: `docker-cli | podman`, `docker-compose |
podman-compose`, `ca-certificates`, `python3`. `docker.io | podman` is
recommended as the engine if the CLI package does not pull it in.

## Install

### One-shot installer (Debian/Ubuntu)

```sh
curl -fsSL https://raw.githubusercontent.com/Soroushnk/opengoose/main/install.sh | bash
```

The installer detects Docker or Podman, installs missing prerequisite packages,
builds and installs the Debian package, then runs `opengoose init` and
`opengoose doctor` for the invoking user. It does not edit your host OpenCode
config or copy it into the package. Prefer running it as your normal user
(with `sudo` available for package installation); if you start directly as
root without `SUDO_USER`, state is initialized for root. Pass options after `--`:

```sh
curl -fsSL https://raw.githubusercontent.com/Soroushnk/opengoose/main/install.sh | bash -s -- --verify
```

For a no-sudo install under `~/.local` (bin, data, manpage; state still lives
under `~/.local/state/opengoose`), use `--local` (or `--prefix DIR` as root):

```sh
curl -fsSL https://raw.githubusercontent.com/Soroushnk/opengoose/main/install.sh | bash -s -- --local
```

Options: `--engine auto|docker|podman`, `--ref REF`, `--repo URL`,
`--src DIR` (build from a local checkout), `--user USER`, `--local`,
`--prefix DIR`, `--verify` (also pull the OpenCode image and run sandbox
probes), and `--help`. The same knobs are available as `OPENGOOSE_ENGINE`,
`OPENGOOSE_REF`, `OPENGOOSE_REPO_URL`, `OPENGOOSE_SRC`, `OPENGOOSE_USER`,
`OPENGOOSE_INSTALL_MODE=package|local`, `OPENGOOSE_PREFIX`, and
`OPENGOOSE_VERIFY=1`. A local install needs `~/.local/bin` on `PATH`.

### Debian package (manual)

Build the package first (see below) or install a built `.deb`:

```sh
sudo apt install ./opengoose_1.6.2-1_all.deb
opengoose init        # creates ~/.local/state/opengoose/ state
opengoose doctor
opengoose verify      # builds image, starts gateway+proxy, runs in-container probes
opengoose home        # TUI in dedicated workspace (~/opengoose-workspace)
```

Bare `opengoose` (or `opengoose home`) creates missing state on first run and
launches OpenCode without blocking on model/key setup. On first launch the
wrapper copies your existing `~/.config/opencode` config into the sandbox
(regular config files only; disabled with `OPS_IMPORT_HOST_CONFIG=0`) and uses
API keys from your host OpenCode credential store for gateway injection unless
`.env` or an in-sandbox `/connect` credential overrides them. You can also
configure the model/provider inside OpenCode's own TUI. Setting real
`ANTHROPIC_API_KEY`/`OPENROUTER_API_KEY` values in `.env` remains optional and
takes precedence (see "API key modes").

The package installs only under `/usr/share/opengoose`,
`/usr/bin/opengoose`, `/etc/opengoose/defaults.conf`, and the manpage/docs.
Per-user state lives under `${XDG_STATE_HOME:-~/.local/state}/opengoose/`.
`opengoose purge` interactively removes legacy Docker session-volume data;
host-backed state under the state directory is kept (delete it manually to
reset). `apt purge opengoose` removes package files; user data in `$HOME` is
left alone.

### From a checkout

```sh
make init       # creates .opengoose/.env (0600) and ./workspace
$EDITOR .opengoose/.env
make doctor
make verify
make run        # dedicated workspace (same as `opengoose home`)
```

State layout in a checkout: `.opengoose/` (env, rendered project copy,
host-backed state/cache) and `./workspace/` (default dedicated workspace).
Both are gitignored. Never publish `.opengoose/` — it contains your env and
saved credentials.

### Build the .deb yourself

```sh
sudo apt install debhelper dpkg-dev   # build deps (see debian/control)
make deb                              # -> ../opengoose_<version>_all.deb
lintian ../opengoose_*_all.deb        # optional, recommended
```

### OpenCode version and image updates

The agent image is built from OpenCode's official GHCR image
(`ghcr.io/anomalyco/opencode`). The wrapper resolves the base at build/launch
time via `OPENCODE_CHANNEL`:

- `latest` (default): the newest GitHub release tag is checked on every
  launch. When the release changes (or the locally built agent image is
  missing), the matching GHCR base image is pulled and the agent image is
  rebuilt automatically. The saved release cache is used only as an offline
  fallback, and a failed pull/rebuild falls back to the newest locally built
  image. This is not GHCR's `:latest` tag, which still points to V1.
- `pinned`: the digest shipped in `images/opencode/Dockerfile` (currently
  `2.5.1`, recorded in `opencode-version.txt`).

`OPENCODE_BASE_IMAGE` in `.env` or the shell overrides both channels verbatim.
`OPENCODE_VERSION` is a fallback/tag value seeded in `.env.example`; the
wrapper exports the resolved version when building/pulling. There is
deliberately no in-container auto-update (`"update": "disable"` in managed
policy).

To update the pinned release: update the digest in
`images/opencode/Dockerfile`, `opencode-version.txt`, and the seed in
`.env.example`/`etc/opengoose/defaults.conf` together; re-run `make test` and
`make verify`; rebuild the `.deb`. Session DBs from incompatible OpenCode
lineages may not migrate — back up or reset state if a new version crashes on
an old DB. Image builds fetch Alpine packages through your configured
upstream proxy when set (`build.network: host` + proxy build args).

## Usage

```sh
opengoose [--gvisor] <command> [args...]
opengoose                        # bare: cwd mode (goose), pass args to opencode
opengoose home                   # dedicated workspace (~/opengoose-workspace)
opengoose goose [args...]        # explicit cwd mode
opengoose run "fix the tests"    # opencode's `run` subcommand in cwd
opengoose doctor                 # engine/compose/env/key/policy diagnostics
opengoose verify                 # in-container security probes
opengoose logs [gateway|proxy]   # follow sidecar logs
opengoose sessions               # list sessions by directory (both modes)
opengoose sessions-remap <path>  # re-file legacy /work sessions (with backup)
opengoose build | up | shell | down | purge | pin | version
```

`--gvisor` applies to agent launches and needs `runsc` on the host.

### `opengoose` — run in the current directory (goose mode)

Bare `opengoose` (or `opengoose goose`) mounts your current directory as the
workspace at its **host path**, and runs the container as your host uid:gid so
files stay owned by you. Guardrails check the symlink-resolved path and refuse:

- `/` and paths shallower than depth 2;
- system trees (`/usr`, `/etc`, `/var`, `/opt`, `/boot`, `/proc`, `/sys`,
  `/dev`, `/run`, `/bin`, `/sbin`, `/lib`, ...) and anything under them;
- your home directory, ancestors of it, and sensitive trees under it
  (`~/.ssh`, `~/.gnupg`, `~/.aws`, `~/.config`, `~/.local`, `~/.cache`,
  `~/.docker`, `~/.kube`, `~/.password-store`).

Override the container uid with `OPS_USER=10001:10001` if you prefer maximum
isolation at the cost of uid-10001-owned files. The workspace's own
`.opencode/` is shadowed by an ephemeral tmpfs, so cloned-repo config/plugins
cannot inject. Keep real secrets out of directories you open with `opengoose`.

The TUI runs through `bin/opengoose-pty.py` on interactive launches. It
translates bare CR to Kitty Enter (`CSI 13;1u`) and forces `TERM=xterm-kitty`;
it also reconstructs the screen for SGR mouse-drag selection and copies the
selected text via host `wl-copy`/`xclip`/`xsel` or OSC52. Paste passes through
untouched. Terminal-native selection still works.

### API key modes and model/provider selection

`opengoose` never blocks on key or model setup. Model and provider selection
come from OpenCode's own config (`~/.config/opencode`, seeded once from your
host OpenCode install) or from the TUI (`/models`, `/connect`); there is no
forced model env flag. Credentials can come from three places, in precedence
order:

- **`.env` injection (safest explicit override):** set a real
  `ANTHROPIC_API_KEY` and/or `OPENROUTER_API_KEY` in your `.env` (mode 0600).
  The gateway strips client credentials and injects the real key; the agent
  holds only a dummy sentinel, and the real key never enters the agent
  container or its state.
- **Host OpenCode auth import:** if `.env` leaves a provider at its placeholder
  and the sandbox has no `/connect` credential for it, the wrapper reads the
  matching API key from your host OpenCode credential store —
  `~/.local/share/opencode/opencode.db` (the SQLite `credential` table used by
  OpenCode 2.x), falling back to legacy
  `~/.local/share/opencode/auth.json` — and passes it only to the gateway for
  injection (via the 0600 effective env file). The host store is opened
  read-only and never modified.
- **In-TUI `/connect` (passthrough):** connect inside the sandbox TUI. The
  credential is saved in the host-backed sandbox OpenCode credential store
  (`state/opencode/opencode.db` or legacy `state/opencode/auth.json`) and
  forwarded by the gateway. This puts the real key inside the agent's state
  tree, where shell can read it; injection is safer.

`opengoose doctor` reports per-provider auth source (`env`, `sandbox`, `host`,
or `none`) without printing values. The gateway startup log says
`auth=injected` or `auth=passthrough` for each leg. With no credential
configured, provider calls fail with 401 until you add one; the TUI still
opens offline. Anthropic and OpenRouter are the gateway-routed providers;
select a catalog model for one of them in the TUI or your OpenCode config.

### LLM traffic through your own proxy (`UPSTREAM_PROXY`)

The provider leg (gateway → provider, and the egress proxy's upstream chain)
can use a host/LAN forward proxy:

```sh
# in .opengoose/.env (checkout) or ~/.local/state/opengoose/.env (deb)
UPSTREAM_PROXY=http://host.docker.internal:7890
# UPSTREAM_PROXY=http://proxy.corp.example:3128
# UPSTREAM_PROXY=http://user:pass@proxy.corp.example:3128
```

`opengoose doctor` reports only whether it is set. The wrapper generates a
squid `cache_peer` parent in the rendered `proxy/squid.conf` copy (mode 0600
inside the private state tree) so allowlisted egress also chains through your
proxy. Sidecars are force-recreated on each launch so generated config is
current. The agent container never sees this value: its proxy env points at
the sandbox squid, and `NO_PROXY`/`no_proxy` covers
`gateway,proxy,localhost,127.0.0.1,::1`. The gateway honours
`HTTP(S)_PROXY`/`NO_PROXY` via Go's `http.ProxyFromEnvironment` (CONNECT for
HTTPS); credentials in the URL are redacted in logs.
`host.docker.internal` is wired with `extra_hosts: host-gateway`; bind a host
proxy to `0.0.0.0` if your engine cannot reach a loopback-only listener.

`ANTHROPIC_UPSTREAM` and `OPENROUTER_UPSTREAM` override the provider endpoints
(e.g. a self-hosted LiteLLM/Kong route) and combine with `UPSTREAM_PROXY`.
OpenRouter always goes through the gateway at `/or/*`; `openrouter.ai` is not
on the squid allowlist. The gateway preserves the upstream host/port in the
`Host` header, including non-default ports.

### Managed policy, global config, and MCP

The shipped managed policy is `/usr/share/opengoose/policy/opencode.jsonc`
(mounted read-only at `/etc/opencode/opencode.jsonc`). Effective policy
precedence is:

1. `$OPS_POLICY` (explicit override),
2. `/etc/opengoose/opencode.jsonc` (admin override, deb),
3. `$STATE/opencode.jsonc` (per-user copy seeded by the wrapper),
4. shipped policy fallback.

The per-user copy is created on first run/`init` so you can enable MCP or
adjust rules without editing package files. The wrapper records the shipped
copy in `$STATE/.policy.shipped.jsonc`: an **unmodified** per-user copy is
refreshed automatically on upgrades; a **user-edited** copy is preserved
(`opengoose doctor` flags custom overrides). On upgrade from the old beta
policy, a legacy auto-seeded copy is backed up as
`$STATE/opencode.jsonc.pre-1.6.bak` and replaced with the current policy.

OpenCode's global config lives at `home/<mode>/config/` (host), mounted at
`~/.config/opencode`. On first launch the wrapper seeds it once from your host
`~/.config/opencode` (regular files only, skipping symlinks and
`plugins`/`skills`/`node_modules`; set `OPS_IMPORT_HOST_CONFIG=0` to disable),
leaving the host tree untouched. Edit the sandbox copy freely—including from
the TUI—or edit the host config before first launch. The managed policy is
mounted read-only and is the highest precedence layer.

**MCP:** the shipped policy hard-denies `mcp.use` for `*` (and disables user
plugins, skills, webfetch/websearch, etc.). A workspace config defining `mcp`
still triggers a startup warning from `entrypoint.sh`; the project's
`.opencode/` directory is shadowed by tmpfs. To enable a specific MCP server
deliberately, edit your per-user override (`$STATE/opencode.jsonc`) to add an
`mcp.use` allow policy for that server and configure the server in OpenCode's
documented MCP config shape for the installed version. Keep local servers
proxy-exempt when they talk to localhost/LAN, or allowlist internet hosts they
need in `proxy/squid.conf`; remote MCP HTTPS goes through squid. Re-run
`opengoose verify` after policy changes and re-validate on OpenCode upgrades.

### Where sessions and state live (host-backed)

State, config, and cache are bind-mounted from the host and survive container
removal, `opengoose down`, and project-prefix changes:

| Container path | Host path (default) | Contents |
|---|---|---|
| `/home/agent/state` (`XDG_STATE_HOME`/`XDG_DATA_HOME`) | `~/.local/state/opengoose/home/<mode>/state` | Session DB and `/connect` credential store (`opencode/opencode.db`, legacy `auth.json`), logs, storage |
| `/home/agent/.config/opencode` | `…/home/<mode>/config` | Your global OpenCode config: models, providers, TUI settings, agents, commands (seeded once from host config) |
| `/home/agent/.cache/opencode` | `…/home/<mode>/cache` | Model catalog cache, downloaded tool/plugin caches |

`<mode>` is `normal` (uid 10001) or `goose` (host uid), kept separate so DB
files never cross uid ownership. In a checkout the base is
`.opengoose/home/<mode>/`; override with `OPS_HOST_HOME=/some/dir`. The state
tree root and mode parent use `0700`; leaf dirs are writable by the container
(see "Honest limits"). Files created in normal mode are owned by uid 10001.
Treat `state/opencode/opencode.db` and legacy `state/opencode/auth.json` as credential files if you use `/connect`.
First launch after upgrading from pre-host-bind versions copies existing
legacy Docker-volume state into the host dir (one-time, announced).
`opengoose purge` stops stacks and deletes legacy volumes only; delete
`home/<mode>/` manually to reset host-backed state.

### Customization points

- **Managed policy:** shipped `policy/opencode.jsonc`, admin
  `/etc/opengoose/opencode.jsonc`, or per-user `$STATE/opencode.jsonc` (see
  above). `OPS_POLICY` overrides the path entirely.
- **Egress allowlist:** `proxy/squid.conf` (`acl allowed dstdomain ...`). The
  `localnet` ACL must match `SANDBOX_PROXY_SUBNET` (both the normal and goose
  ranges).
- **Subnet conflicts:** override `SANDBOX_GW_SUBNET`/`SANDBOX_PROXY_SUBNET`
  and matching `SANDBOX_*_IP` values in `.env` / `defaults.conf`; update the
  squid `localnet` ACL.
- **Model/provider:** choose in OpenCode's global config or the TUI; both
  Anthropic and OpenRouter route through the gateway. There is no
  `OPENCODE_MODEL` override. For a different provider, change the managed
  policy allow/routing and the gateway upstream/config together; the gateway
  is Anthropic/OpenRouter-shaped by design.
- **Base image:** `OPENCODE_CHANNEL`, `OPENCODE_BASE_IMAGE`, pinned digest in
  `images/opencode/Dockerfile`.

## Files

```
docker-compose.yml / compose.gvisor.yml   sandbox topology (split internal networks)
policy/opencode.jsonc                     managed policy (RO at /etc/opencode/)
policy/AGENTS.md                          sandbox rules shown to the agent
images/opencode/Dockerfile                pinned OpenCode image (uid 10001, dev tools)
images/opencode/entrypoint.sh             home/catalog setup + MCP warning
images/opencode/verify.sh                 in-container security probes
gateway/{main.go,main_test.go,Dockerfile,go.mod}
                                          key-injecting LLM gateway (Go, stdlib only)
proxy/squid.conf                          CONNECT-only allowlist egress proxy
bin/opengoose                             wrapper: init/doctor/build/home/goose/verify/...
bin/opengoose-pty.py                      TUI pty bridge (Enter/paste/copy)
bin/opengoose-sessions.py                 session listing/remap tool
etc/opengoose/defaults.conf               admin defaults conffile (deb only)
debian/                                   debhelper source package (make deb)
tests/                                    Python unit tests
.github/workflows/ci.yml                  lint/unit tests/deb/compose CI
```

## Development

```sh
make test     # shell syntax, python unit tests, go vet/test
make verify   # builds image, starts gateway+proxy, runs verify.sh probes
make deb      # dpkg-buildpackage -us -uc -b
make pin      # print pulled image digests for pinning updates
make clean
```

Run `make test` and `make verify` (ideally in CI) after every change to
`policy/`, `proxy/`, `gateway/`, or `docker-compose.yml` — those files are the
security boundary. See `SECURITY.md` for reporting vulnerabilities and
`CONTRIBUTING.md` for contribution expectations.

## License

MIT — see `LICENSE`.
