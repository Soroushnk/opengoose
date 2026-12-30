# Gateway image: tiny stdlib-only Go reverse proxy (see main.go).
# Builder is a digest-pinned Debian bookworm slim image with Debian's
# golang-go installed at build time. Runtime is scratch + CA roots only.
FROM node:22-bookworm-slim@sha256:bb1bfa8eeb0ecbb463fc52f1b689d147b73f53cc57ab6cf0d22eb27504e27070 AS builder
# Build-time proxy passthrough (see images/opencode/Dockerfile).
ARG HTTP_PROXY=
ARG HTTPS_PROXY=
ARG http_proxy=
ARG https_proxy=
ARG NO_PROXY=
ARG no_proxy=
RUN for i in 1 2 3; do apt-get update && apt-get install -y --no-install-recommends golang-go ca-certificates && break || sleep 5; done \
 && rm -rf /var/lib/apt/lists/*
WORKDIR /src
COPY gateway/go.mod gateway/main.go ./
RUN CGO_ENABLED=0 go build -trimpath -ldflags="-s -w" -o /gateway .

FROM scratch
COPY --from=builder /etc/ssl/certs/ca-certificates.crt /etc/ssl/certs/ca-certificates.crt
COPY --from=builder /gateway /gateway
USER 10001:10001
EXPOSE 4000
ENTRYPOINT ["/gateway"]
