# Base: OpenCode's OWN published image (ghcr.io/anomalyco/opencode).
# Default below is pinned by digest to v2.5.1 (stable V2); the wrapper's
# OPENCODE_CHANNEL=latest resolution overrides BASE_IMAGE at build time
# with the newest GitHub release tag (see bin/opengoose
# resolve_base_image). Alpine + single static binary at
# /usr/local/bin/opencode, ENTRYPOINT ["opencode"].
# We layer only what the official image lacks for agent work
# (git/bash/jq/curl/tini, python3+pip, nodejs+npm, build-base, openssl)
# plus our sandbox entrypoint/verify/gitconfig. Docker/podman/kubectl/
# ssh are deliberately absent — socket/credential access would defeat
# the sandbox.
ARG BASE_IMAGE=ghcr.io/anomalyco/opencode@sha256:74533198ef795e10c1c9ba5379cf3df6c4ca7368574560c5cddfb0d926803f7e
FROM ${BASE_IMAGE:-ghcr.io/anomalyco/opencode@sha256:74533198ef795e10c1c9ba5379cf3df6c4ca7368574560c5cddfb0d926803f7e}
ARG OPENCODE_VERSION=
# Proxy for apk/curl at BUILD time (passed from UPSTREAM_PROXY/the
# builder's environment by compose; reaches a host proxy either as
# 127.0.0.1:<port> under --network=host or host.docker.internal).
ARG HTTP_PROXY=
ARG HTTPS_PROXY=
ARG http_proxy=
ARG https_proxy=
ARG NO_PROXY=
ARG no_proxy=

# NOTE: builds run with `--network=host` (compose build.network) so this
# step can reach a proxy on the builder host (127.0.0.1:<port>); apk then
# uses the HTTP(S)_PROXY build args above. RUN --network=host is rejected
# by this BuildKit, hence the compose-level setting.
RUN apk add --no-cache git bash jq curl ca-certificates tini python3 py3-pip nodejs npm build-base openssl

# uid 10001 agent (Alpine adduser). chmod 0777 on the state dir so the
# state volume also works when the container runs as the host uid
# (opengoose mode); the volume is sandbox-private.
RUN addgroup -g 10001 agent \
 && adduser -D -u 10001 -G agent -h /home/agent -s /bin/bash agent \
 && mkdir -p /home/agent/.cache/opencode \
             /home/agent/state \
             /home/agent/.config/opencode \
             /work /etc/opencode /opt/catalog \
 && chown -R agent:agent /home/agent /work \
 && chmod 0777 /home/agent/state

# Bake the model catalog at BUILD time (network exists here, not at
# runtime). Best-effort: if the fetch fails the image still builds and
# opencode falls back to its bundled catalog / proxy refresh.
RUN curl -fsSL --max-time 30 https://models.dev/api.json -o /opt/catalog/api.json \
 || echo "WARNING: models.dev catalog fetch failed; relying on bundled catalog" >&2

# /etc/opencode/opencode.json(c) itself is NOT baked in: compose mounts
# the managed policy read-only at runtime, so policy updates do not
# require an image rebuild.
COPY images/opencode/gitconfig /etc/gitconfig
COPY images/opencode/entrypoint.sh /usr/local/sbin/entrypoint.sh
COPY images/opencode/verify.sh /opt/verify.sh
RUN chmod 0755 /usr/local/sbin/entrypoint.sh /opt/verify.sh

ENV HOME=/home/agent \
    XDG_CACHE_HOME=/home/agent/.cache \
    XDG_STATE_HOME=/home/agent/state \
    XDG_DATA_HOME=/home/agent/state

USER 10001:10001
# Fallback only: compose overrides WORKDIR with the workspace host path.
WORKDIR /work
ENTRYPOINT ["/sbin/tini", "--", "/usr/local/sbin/entrypoint.sh"]
CMD ["opencode"]
