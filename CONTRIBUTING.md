# Contributing

Thanks for helping improve `opengoose`.

## Before you open a pull request

1. Run the fast checks:

   ```sh
   make test
   ```

   This runs shell syntax checks, Python unit tests under `tests/`, and
   `go vet` / `go test` for `gateway/`.

2. If you changed `policy/`, `proxy/`, `gateway/`, `docker-compose.yml`, or
   the image/entrypoint, run the container probes as well:

   ```sh
   make verify
   ```

   `make verify` builds the agent image, starts the gateway and proxy, and
   runs `/opt/verify.sh` inside the sandbox. Explain in the PR which probes
   you ran and any new probe you added.

3. If you changed packaging, build and lint the `.deb`:

   ```sh
   sudo apt install debhelper dpkg-dev lintian
   make deb
   lintian ../opengoose_*_all.deb
   ```

## Guidelines

- Keep the security boundary files small, auditable, and commented. Update
  `README.md` and `debian/opengoose.1` when behaviour, defaults, or limits
  change.
- Never commit `.opengoose/`, `.env`, credentials, or generated state. The
  `.opengoose/` tree can contain live `/connect` credentials.
- Add a unit test for logic in `bin/opengoose-pty.py`,
  `bin/opengoose-sessions.py`, or `gateway/main.go` when changing it; add or
  update a probe in `images/opencode/verify.sh` for boundary changes.
- Keep Docker/Podman parity in mind: prefer POSIX `sh` in `bin/opengoose` and
  the entrypoint, and avoid Docker-only compose assumptions where practical.
- Do not add capabilities, disable `no-new-privileges`, mount the container
  runtime socket, or broaden the squid allowlist without a clear threat-model
  justification.

## Reporting security issues

See `SECURITY.md`; do not open a public issue for sandbox boundary or
credential-handling vulnerabilities.
