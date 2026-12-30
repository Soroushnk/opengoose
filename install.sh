#!/usr/bin/env bash
# One-shot opengoose installer for Debian/Ubuntu.
#
# Typical use:
#   curl -fsSL https://raw.githubusercontent.com/Soroushnk/opengoose/main/install.sh | bash
#
# It installs missing build/runtime packages, builds the .deb from the
# selected repo ref, installs it with dpkg/apt, and initializes per-user
# state with `opengoose init` + `opengoose doctor`.
#
# Options (use: curl ... | bash -s -- [options]):
#   --engine auto|docker|podman   Container engine (default: auto)
#   --ref REF                     Git ref/branch to build (default: main)
#   --repo URL                    Git repo URL
#   --src DIR                     Build from an existing local checkout
#   --user USER                   User whose state should be initialized
#   --local                       Install under ~/.local instead of via dpkg
#   --prefix DIR                  Prefix for --local (default: ~/.local)
#   --verify                      Also pull/build the image and run sandbox probes
#   -h, --help                    Show this help
set -euo pipefail

REPO_URL=${OPENGOOSE_REPO_URL:-https://github.com/Soroushnk/opengoose.git}
REPO_REF=${OPENGOOSE_REF:-main}
REPO_SRC=${OPENGOOSE_SRC:-}
ENGINE=${OPENGOOSE_ENGINE:-auto}
TARGET_USER=${OPENGOOSE_USER:-}
RUN_VERIFY=${OPENGOOSE_VERIFY:-0}
INSTALL_MODE=${OPENGOOSE_INSTALL_MODE:-package}
PREFIX=${OPENGOOSE_PREFIX:-}
DOCKER_GROUP_ADDED=0
BUILD_ROOT=""
SUDO=""
TARGET_HOME=""
CAN_USE_ENGINE=1

usage() {
  cat <<'EOF'
Usage: install.sh [options]
       curl -fsSL https://raw.githubusercontent.com/Soroushnk/opengoose/main/install.sh | bash

Installs opengoose from source (Debian package by default, or --local)
and initializes per-user state.

Options:
  --engine auto|docker|podman   Container engine (default: auto)
  --ref REF                     Git ref/branch to build (default: main)
  --repo URL                    Git repository URL
  --src DIR                     Build from an existing local checkout
  --user USER                   User whose state should be initialized
  --local                       Install under ~/.local instead of via dpkg
  --prefix DIR                  Prefix for --local (default: ~/.local)
  --verify                      Build/pull the OpenCode image and run probes
  -h, --help                    Show this help

Environment equivalents:
  OPENGOOSE_ENGINE, OPENGOOSE_REF, OPENGOOSE_REPO_URL, OPENGOOSE_SRC,
  OPENGOOSE_USER, OPENGOOSE_VERIFY=1, OPENGOOSE_INSTALL_MODE=package|local,
  OPENGOOSE_PREFIX
EOF
}

log()  { printf '==> %s\n' "$*"; }
warn() { printf 'warning: %s\n' "$*" >&2; }
die()  { printf 'error: %s\n' "$*" >&2; exit 1; }

while [ $# -gt 0 ]; do
  case "$1" in
    --engine) [ $# -ge 2 ] || die "--engine needs a value"; ENGINE=$2; shift 2 ;;
    --ref)    [ $# -ge 2 ] || die "--ref needs a value"; REPO_REF=$2; shift 2 ;;
    --repo)   [ $# -ge 2 ] || die "--repo needs a value"; REPO_URL=$2; shift 2 ;;
    --src)    [ $# -ge 2 ] || die "--src needs a value"; REPO_SRC=$2; shift 2 ;;
    --user)   [ $# -ge 2 ] || die "--user needs a value"; TARGET_USER=$2; shift 2 ;;
    --local)  INSTALL_MODE=local; shift ;;
    --prefix) [ $# -ge 2 ] || die "--prefix needs a value"; PREFIX=$2; INSTALL_MODE=local; shift 2 ;;
    --verify) RUN_VERIFY=1; shift ;;
    -h|--help) usage; exit 0 ;;
    *) die "unknown option: $1 (try --help)" ;;
  esac
done

case "$ENGINE" in
  auto|docker|podman) ;;
  *) die "invalid --engine '$ENGINE' (use auto, docker or podman)" ;;
esac
case "$INSTALL_MODE" in
  package|local) ;;
  *) die "invalid install mode '$INSTALL_MODE' (use package or local)" ;;
esac

cleanup() {
  if [ -n "$BUILD_ROOT" ]; then rm -rf "$BUILD_ROOT"; fi
}
trap cleanup EXIT

# ---- privileges and target user ---------------------------------------
if [ "$(id -u)" -eq 0 ]; then
  SUDO=""
  if [ -z "$TARGET_USER" ]; then
    TARGET_USER=${SUDO_USER:-root}
  fi
else
  if [ "$INSTALL_MODE" = package ]; then
    command -v sudo >/dev/null 2>&1 || die "run as root, install sudo, or use --local"
    SUDO="sudo"
  elif command -v sudo >/dev/null 2>&1; then
    SUDO="sudo"
  fi
  if [ -z "$TARGET_USER" ]; then
    TARGET_USER=$(id -un)
  fi
fi
id "$TARGET_USER" >/dev/null 2>&1 || die "unknown user: $TARGET_USER"
if [ "$INSTALL_MODE" = local ] && [ "$TARGET_USER" != "$(id -un)" ]; then
  die "--local installs for the invoking user ($(id -un)); omit --user or drop --local"
fi
if [ "$TARGET_USER" = "$(id -un)" ] && [ -n "${HOME:-}" ]; then
  TARGET_HOME=$HOME
else
  TARGET_HOME=$(getent passwd "$TARGET_USER" | cut -d: -f6)
fi
[ -n "$TARGET_HOME" ] || TARGET_HOME="/home/$TARGET_USER"

run_as_target() {
  if [ "$(id -u)" -eq 0 ] && [ "$TARGET_USER" != root ]; then
    runuser -u "$TARGET_USER" -- env HOME="$TARGET_HOME" USER="$TARGET_USER" "$@"
  else
    "$@"
  fi
}

# ---- OS / apt prerequisites -------------------------------------------
[ -r /etc/os-release ] || die "cannot detect OS (/etc/os-release missing)"
# shellcheck disable=SC1091
. /etc/os-release
case " ${ID:-} ${ID_LIKE:-} " in
  *" debian "*|*" ubuntu "*) ;;
  *) die "this installer supports Debian/Ubuntu only (detected: ${PRETTY_NAME:-unknown})" ;;
esac
command -v apt-get >/dev/null 2>&1 || die "apt-get is required"
command -v dpkg >/dev/null 2>&1 || die "dpkg is required"

APT_ENV=(env DEBIAN_FRONTEND=noninteractive)

apt_install() {
  [ $# -gt 0 ] || return 0
  if [ "$(id -u)" -ne 0 ] && [ -z "$SUDO" ]; then
    die "missing packages ($*) and sudo is unavailable; install them first"
  fi
  log "Installing packages: $*"
  $SUDO "${APT_ENV[@]}" apt-get update -qq
  $SUDO "${APT_ENV[@]}" apt-get install -y "$@"
}

missing_packages() {
  local pkg
  for pkg in "$@"; do
    dpkg -s "$pkg" >/dev/null 2>&1 || printf '%s\n' "$pkg"
  done
}

if [ "$INSTALL_MODE" = package ]; then
  REQ_PKGS=(ca-certificates curl git python3 debhelper dpkg-dev)
else
  REQ_PKGS=(ca-certificates curl git python3)
fi
mapfile -t NEED_PKGS < <(missing_packages "${REQ_PKGS[@]}")
if [ "${#NEED_PKGS[@]}" -gt 0 ]; then
  apt_install "${NEED_PKGS[@]}"
fi

# ---- container engine -------------------------------------------------
docker_compose_ok() {
  docker compose version >/dev/null 2>&1 || command -v docker-compose >/dev/null 2>&1
}

podman_compose_ok() {
  podman compose version >/dev/null 2>&1 || command -v podman-compose >/dev/null 2>&1
}

start_docker() {
  docker info >/dev/null 2>&1 && return 0
  if command -v systemctl >/dev/null 2>&1 && [ -d /run/systemd/system ]; then
    $SUDO systemctl enable --now docker >/dev/null 2>&1 || $SUDO systemctl start docker >/dev/null 2>&1 || true
  elif command -v service >/dev/null 2>&1; then
    $SUDO service docker start >/dev/null 2>&1 || true
  fi
  local i=0
  while [ "$i" -lt 15 ]; do
    docker info >/dev/null 2>&1 && return 0
    sleep 1
    i=$((i + 1))
  done
  return 1
}

ensure_docker() {
  local missing=()
  command -v docker >/dev/null 2>&1 || missing+=(docker.io)
  docker_compose_ok || missing+=(docker-compose)
  if [ "${#missing[@]}" -gt 0 ]; then
    apt_install "${missing[@]}"
  fi
  if [ "$TARGET_USER" != root ] && getent group docker >/dev/null 2>&1; then
    if ! id -nG "$TARGET_USER" | tr ' ' '\n' | grep -qx docker; then
      log "Adding $TARGET_USER to the docker group (root-equivalent; re-login needed for future shells)"
      $SUDO usermod -aG docker "$TARGET_USER"
      DOCKER_GROUP_ADDED=1
    fi
  fi
  if ! start_docker; then
    if [ "$(id -u)" -eq 0 ]; then
      warn "Docker daemon is not running; start it manually (systemctl start docker) before using opengoose"
    else
      CAN_USE_ENGINE=0
      warn "Docker daemon is not accessible yet; start it and re-login, then run 'opengoose doctor'"
    fi
  fi
}

ensure_podman() {
  local missing=()
  command -v podman >/dev/null 2>&1 || missing+=(podman)
  if ! podman_compose_ok; then
    missing+=(podman-compose)
  fi
  if [ "${#missing[@]}" -gt 0 ]; then
    apt_install "${missing[@]}"
  fi
}

log "Selecting container engine"
case "$ENGINE" in
  auto)
    if command -v docker >/dev/null 2>&1 || [ -S /var/run/docker.sock ] || { command -v systemctl >/dev/null 2>&1 && systemctl list-unit-files docker.service 2>/dev/null | grep -q '^docker\.service'; }; then
      ENGINE=docker
      ensure_docker
    elif command -v podman >/dev/null 2>&1; then
      ENGINE=podman
      ensure_podman
    else
      ENGINE=docker
      ensure_docker
    fi
    ;;
  docker) ensure_docker ;;
  podman) ensure_podman ;;
esac

if [ "$ENGINE" = docker ] && ! docker_compose_ok; then
  die "docker compose is unavailable after install; install the docker-compose plugin/package"
fi
if [ "$ENGINE" = podman ] && ! podman_compose_ok; then
  die "podman compose is unavailable after install; install podman-compose"
fi
log "Using engine: $ENGINE"

# If the installer runs as a non-root user who was just added to the docker
# group, this process does not have the new group yet. Try a group-scoped
# command for setup; otherwise tell the user to re-login.
target_can_run_engine() {
  if [ "$CAN_USE_ENGINE" = 0 ]; then
    return 1
  fi
  if [ "$ENGINE" = docker ]; then
    if [ "$(id -u)" -eq 0 ] && [ "$TARGET_USER" != root ]; then
      runuser -u "$TARGET_USER" -- env HOME="$TARGET_HOME" USER="$TARGET_USER" docker info >/dev/null 2>&1
    else
      docker info >/dev/null 2>&1
    fi
  else
    if [ "$(id -u)" -eq 0 ] && [ "$TARGET_USER" != root ]; then
      runuser -u "$TARGET_USER" -- env HOME="$TARGET_HOME" USER="$TARGET_USER" podman info >/dev/null 2>&1
    else
      podman info >/dev/null 2>&1
    fi
  fi
}

if [ "$DOCKER_GROUP_ADDED" = 1 ] && [ "$(id -u)" -ne 0 ]; then
  CAN_USE_ENGINE=0
  warn "your new docker group is active for new logins only; log out/in, then run 'opengoose doctor'"
elif ! target_can_run_engine; then
  CAN_USE_ENGINE=0
  warn "$ENGINE is not usable by $TARGET_USER yet; run 'opengoose doctor' after fixing engine access"
fi

# ---- source, build and install ---------------------------------------
command -v git >/dev/null 2>&1 || die "git is required to fetch the source"
BUILD_ROOT=$(mktemp -d "${TMPDIR:-/tmp}/opengoose-install.XXXXXX")
mkdir -p "$BUILD_ROOT/src"

if [ -n "$REPO_SRC" ]; then
  [ -f "$REPO_SRC/docker-compose.yml" ] && [ -f "$REPO_SRC/debian/control" ] \
    || die "--src must point to an opengoose checkout"
  log "Copying local checkout: $REPO_SRC"
  (
    cd "$REPO_SRC"
    tar \
      --exclude='./.git' \
      --exclude='./.opengoose' \
      --exclude='./workspace' \
      --exclude='./.opencode' \
      --exclude='./.env' \
      --exclude='./.env.effective' \
      --exclude='__pycache__' \
      --exclude='./debian/.debhelper' \
      --exclude='./debian/opengoose' \
      --exclude='./debian/files' \
      --exclude='./debian/debhelper-build-stamp' \
      -cf - .
  ) | tar -C "$BUILD_ROOT/src" --no-same-owner -xf -
else
  log "Fetching $REPO_URL ($REPO_REF)"
  GIT_TERMINAL_PROMPT=0 git clone --depth 1 --branch "$REPO_REF" "$REPO_URL" "$BUILD_ROOT/src" >/dev/null 2>&1 \
    || die "could not clone $REPO_URL (ref: $REPO_REF)"
fi

if [ "$INSTALL_MODE" = package ]; then
  log "Building Debian package"
  if ! (
    cd "$BUILD_ROOT/src"
    dpkg-buildpackage -us -uc -b >"$BUILD_ROOT/build.log" 2>&1
  ); then
    tail -n 60 "$BUILD_ROOT/build.log" >&2 || true
    die "Debian package build failed"
  fi
  DEB=$(find "$BUILD_ROOT" -maxdepth 1 -name 'opengoose_*_all.deb' -print -quit)
  [ -n "$DEB" ] || die "package build did not produce a .deb"
  log "Installing $(basename "$DEB")"
  if ! $SUDO "${APT_ENV[@]}" dpkg -i "$DEB" >/dev/null; then
    $SUDO "${APT_ENV[@]}" apt-get install -f -y
  fi
else
  PREFIX=${PREFIX:-$TARGET_HOME/.local}
  case "$PREFIX" in
    /*) ;;
    *) die "--prefix must be an absolute path" ;;
  esac
  [ "$(id -u)" -eq 0 ] || [ "$PREFIX" = "$HOME/.local" ] || [ "$PREFIX" = "$TARGET_HOME/.local" ] \
    || die "a custom --prefix requires root"
  SRC=$BUILD_ROOT/src
  log "Installing opengoose into $PREFIX"
  mkdir -p \
    "$PREFIX/bin" \
    "$PREFIX/share/opengoose/bin" \
    "$PREFIX/share/man/man1" \
    "$PREFIX/share/doc/opengoose"
  cp "$SRC/bin/opengoose" "$PREFIX/bin/opengoose"
  chmod 0755 "$PREFIX/bin/opengoose"
  cp "$SRC/bin/opengoose-pty.py" "$SRC/bin/opengoose-sessions.py" "$PREFIX/share/opengoose/bin/"
  chmod 0755 "$PREFIX/share/opengoose/bin/opengoose-pty.py" "$PREFIX/share/opengoose/bin/opengoose-sessions.py"
  for _f in docker-compose.yml compose.gvisor.yml opencode-version.txt .env.example; do
    cp "$SRC/$_f" "$PREFIX/share/opengoose/$_f"
  done
  cp "$SRC/opencode-version.txt" "$PREFIX/share/opengoose/VERSION"
  rm -rf "$PREFIX/share/opengoose/gateway" "$PREFIX/share/opengoose/proxy" \
    "$PREFIX/share/opengoose/policy" "$PREFIX/share/opengoose/images"
  cp -R "$SRC/gateway" "$SRC/proxy" "$SRC/policy" "$SRC/images" "$PREFIX/share/opengoose/"
  cp "$SRC/debian/opengoose.1" "$PREFIX/share/man/man1/opengoose.1"
  for _f in README.md SECURITY.md CONTRIBUTING.md CHANGELOG.md; do
    if [ -f "$SRC/$_f" ]; then cp "$SRC/$_f" "$PREFIX/share/doc/opengoose/$_f"; fi
  done
  for _d in "$PREFIX/share/opengoose/gateway" "$PREFIX/share/opengoose/proxy" "$PREFIX/share/opengoose/policy" "$PREFIX/share/opengoose/images"; do
    chmod -R u+rwX,go+rX "$_d"
  done
fi

# ---- per-user initialization -----------------------------------------
OPS_BIN=opengoose
TARGET_PATH=${PATH:-/usr/local/bin:/usr/bin:/bin}
if [ "$INSTALL_MODE" = local ]; then
  case ":$TARGET_PATH:" in
    *":$PREFIX/bin:"*) ;;
    *) TARGET_PATH="$PREFIX/bin:$TARGET_PATH" ;;
  esac
  OPS_BIN=$PREFIX/bin/opengoose
fi
if [ "$CAN_USE_ENGINE" = 1 ]; then
  log "Initializing opengoose state for $TARGET_USER"
  run_as_target env PATH="$TARGET_PATH" OPS_ENGINE="$ENGINE" "$OPS_BIN" init
  log "Running doctor for $TARGET_USER"
  run_as_target env PATH="$TARGET_PATH" OPS_ENGINE="$ENGINE" "$OPS_BIN" doctor
else
  log "Initializing opengoose state for $TARGET_USER (engine check deferred)"
  run_as_target env PATH="$TARGET_PATH" "$OPS_BIN" init
fi

if [ "$RUN_VERIFY" = 1 ]; then
  if [ "$CAN_USE_ENGINE" = 1 ]; then
    log "Building/pulling the OpenCode image and running sandbox probes (this can take a while)"
    run_as_target env PATH="$TARGET_PATH" OPS_ENGINE="$ENGINE" "$OPS_BIN" verify
  else
    warn "skipping --verify because $TARGET_USER cannot access $ENGINE yet; re-login and run 'opengoose verify'"
  fi
fi

cat <<EOF

opengoose is installed.

Next steps:
  - Configure the model/provider in OpenCode's config or TUI (/connect).
  - Run: opengoose home    (dedicated workspace)
         opengoose         (current directory, goose mode)
  - If you were just added to the docker group, log out and back in first.
EOF
if [ "$INSTALL_MODE" = local ]; then
  case ":${PATH:-}:" in
    *":$PREFIX/bin:"*) ;;
    *) printf '  - Add %s/bin to your PATH first.\n' "$PREFIX" ;;
  esac
fi
