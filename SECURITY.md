# Security Policy

`opengoose` is a security boundary: the container/network topology, managed
policy, gateway credential handling, egress allowlist, and Debian packaging
are all security-relevant.

## Reporting a vulnerability

Please do **not** open a public issue for a vulnerability that weakens the
sandbox boundary, leaks credentials, or bypasses the gateway/proxy policy.
Use GitHub's private vulnerability reporting / Security Advisories for the
repository, or contact the maintainers privately. Include:

- affected version/commit and how you installed it (`.deb` or checkout),
- host OS, engine (Docker/Podman) and engine version,
- a minimal reproduction or description of the boundary that is crossed,
- whether credentials or host data were exposed.

## Scope and known limits

The threat model and honest limits are documented in `README.md` and enforced
by the load-bearing checks in `images/opencode/verify.sh`. In particular:

- Shell execution inside the agent container is intentionally allowed; the
  sandbox boundary is the container and network, not tool-level permissions.
- Allowlisting an egress domain authorises data exfiltration to that domain
  (CONNECT tunnels are opaque).
- The gateway does not cap spend or validate the JSON model field; use a
  dedicated, spend-limited provider key.
- Passthrough credentials saved via `/connect` live in the agent state
  volume and are readable by shell inside the sandbox; injection mode is the
  recommended mode.
- Docker-group membership is root-equivalent; rootless Podman is recommended
  for single-user workstations.

Run `make test` and `make verify` after modifying `policy/`, `proxy/`,
`gateway/`, or `docker-compose.yml`.
