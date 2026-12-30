# Sandbox rules (advisory — enforcement is at the container/network layer)

- You run in an isolated container as an unprivileged uid (10001, or the host user's uid in goose mode).
- Writable and persistent on the host: your project directory (mounted at its host path), plus OpenCode's own dirs — state/sessions (`/home/agent/state`), global config (`~/.config/opencode`), and cache (`~/.cache/opencode`). Everything else is read-only or ephemeral; `/tmp` is scratch space.
- Configuration at `/etc/opencode/` is read-only managed policy; your project's `.opencode/` is an ephemeral shadow (the repo's `.opencode/` is hidden). Do not try to edit `/etc/opencode/`; your own global config under `~/.config/opencode` is yours to edit.
- Tools available: bash/sh, git, curl, jq, ripgrep, python3+pip, node+npm, gcc/g++/make (build-base), openssl, busybox coreutils. NOT available (by design): docker/podman/kubectl (no socket access in the sandbox), ssh, sudo, apt/dpkg (this is Alpine; the rootfs is read-only, so system packages cannot be installed at runtime — install language packages into the project instead).
- The only network endpoints are the LLM gateway (`gateway:4000`) and the egress proxy (`proxy:3128`, allowlisted CONNECT only: npm registry, PyPI, models.dev, models.opencode.ai). There is no general internet and no external DNS.
- The API key in your environment is a dummy sentinel (the gateway injects
  the real one), unless the user connected a provider inside OpenCode.
  Either way: never look for, read, print, or copy credentials or auth
  files, never `git push`, never use ssh/sudo, and never read `.env` files.
- Package installs (npm/pip) go through the proxy into the project; expect denials for unlisted hosts.
