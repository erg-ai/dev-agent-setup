#!/usr/bin/env bash
# Installs the agent toolchain at the versions pinned in VERSIONS_FILE.
# Idempotent: re-running skips anything already installed at its pin.
#
# Usage (as root): provision.sh VERSIONS_FILE [docker-prune]
# The script re-invokes itself as the agent user for per-user installs.
# The docker-prune phase installs only the weekly Docker prune timer.
set -euo pipefail

AGENT_USER=agent

log() { echo "provision: $*"; }
die() { echo "provision: ERROR: $*" >&2; exit 1; }

[[ $# -ge 1 ]] || die "usage: $0 VERSIONS_FILE"
VERSIONS_FILE=$(realpath "$1")
PHASE=${2:-root}
SCRIPT=$(realpath "${BASH_SOURCE[0]}")
REPO_DIR=$(dirname "$SCRIPT")
[[ -r $VERSIONS_FILE ]] || die "cannot read versions file $VERSIONS_FILE"
# shellcheck source=versions.env
source "$VERSIONS_FILE"

WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT

fetch() {
  local url=$1 dest=$2
  curl -fsSL --retry 3 -o "$dest" "$url" || die "download failed: $url (check network access from this machine)"
}

verify_sha256() {
  local file=$1 expected=$2 actual
  actual=$(sha256sum "$file" | cut -d' ' -f1)
  [[ $actual == "$expected" ]] || die "checksum mismatch for $(basename "$file"): expected $expected, got $actual. The download is corrupt or tampered with, or the pin in versions.env is wrong. Nothing from it was installed."
  log "sha256 ok: $(basename "$file")"
}

# Downloads a signing key file and refuses it unless its primary-key
# fingerprints are exactly the pinned space-separated list, in order.
fetch_key() {
  local url=$1 expected_fprs=$2 dest=$3 tmp fprs
  tmp=$WORK/key.$RANDOM
  fetch "$url" "$tmp"
  fprs=$(gpg --show-keys --with-colons "$tmp" 2>/dev/null \
    | awk -F: '$1=="pub"{p=1; next} p && $1=="fpr"{printf "%s%s", sep, $10; sep=" "; p=0}')
  [[ $fprs == "$expected_fprs" ]] || die "signing key from $url has primary fingerprint(s) [$fprs], expected [$expected_fprs]. Refusing to trust it."
  install -m 0644 "$tmp" "$dest"
  log "key ok: $url ($expected_fprs)"
}

# Container builds have no running systemd: there units are installed but
# not enabled.
has_systemd() { [[ -d /run/systemd/system ]]; }

install_docker_prune() {
  log "docker-prune timer"
  install -m 0755 "$REPO_DIR/docker-prune" /usr/local/sbin/docker-prune
  install -m 0644 "$REPO_DIR/docker-prune.service" "$REPO_DIR/docker-prune.timer" /etc/systemd/system/
  if has_systemd; then
    systemctl daemon-reload
    systemctl enable --now docker-prune.timer
  else
    log "systemd is not running: docker-prune.timer installed, not enabled"
  fi
}

root_phase() {
  [[ $EUID -eq 0 ]] || die "run as root: sudo $SCRIPT $VERSIONS_FILE"
  local arch codename
  arch=$(dpkg --print-architecture)
  [[ $arch == amd64 ]] || die "this machine is $arch; versions.env pins amd64 builds only"
  codename=$(sed -n 's/^VERSION_CODENAME=//p' /etc/os-release)
  [[ $codename == "$UBUNTU_CODENAME" ]] || die "this machine runs Ubuntu '$codename'; versions.env is for '$UBUNTU_CODENAME'"
  export DEBIAN_FRONTEND=noninteractive
  local apt_install=(apt-get install -y -q --no-install-recommends)

  log "base packages"
  apt-get update -q
  "${apt_install[@]}" ca-certificates curl gnupg git jq sudo xz-utils python3 libatomic1

  log "user $AGENT_USER"
  id "$AGENT_USER" >/dev/null 2>&1 || useradd --create-home --shell /bin/bash "$AGENT_USER"
  echo "$AGENT_USER ALL=(ALL) NOPASSWD:ALL" > "$WORK/sudoers"
  visudo -cqf "$WORK/sudoers" || die "generated sudoers entry failed visudo check"
  install -m 0440 "$WORK/sudoers" /etc/sudoers.d/90-agent

  log "apt repositories (docker, gh, tailscale)"
  install -d -m 0755 /etc/apt/keyrings
  fetch_key "$DOCKER_KEY_URL" "$DOCKER_KEY_FPR" /etc/apt/keyrings/docker.asc
  fetch_key "$GH_KEY_URL" "$GH_KEY_FPR" /etc/apt/keyrings/githubcli-archive-keyring.gpg
  fetch_key "$TAILSCALE_KEY_URL" "$TAILSCALE_KEY_FPR" /etc/apt/keyrings/tailscale-archive-keyring.gpg
  echo "deb [arch=amd64 signed-by=/etc/apt/keyrings/docker.asc] https://download.docker.com/linux/ubuntu $UBUNTU_CODENAME stable" \
    > /etc/apt/sources.list.d/docker.list
  echo "deb [arch=amd64 signed-by=/etc/apt/keyrings/githubcli-archive-keyring.gpg] https://cli.github.com/packages stable main" \
    > /etc/apt/sources.list.d/github-cli.list
  echo "deb [arch=amd64 signed-by=/etc/apt/keyrings/tailscale-archive-keyring.gpg] https://pkgs.tailscale.com/stable/ubuntu $UBUNTU_CODENAME main" \
    > /etc/apt/sources.list.d/tailscale.list
  apt-get update -q

  log "docker, gh, tailscale"
  "${apt_install[@]}" \
    "docker-ce=5:$DOCKER_CE_MAJOR.*" \
    "docker-ce-cli=5:$DOCKER_CE_MAJOR.*" \
    "containerd.io=$CONTAINERD_MAJOR.*" \
    docker-buildx-plugin \
    "docker-compose-plugin=$DOCKER_COMPOSE_PLUGIN_MAJOR.*" \
    gh \
    "tailscale=$TAILSCALE_MAJOR.*"
  usermod -aG docker "$AGENT_USER"
  install_docker_prune

  local go_dir=/opt/$GO_VERSION
  if [[ -x $go_dir/bin/go ]]; then
    log "go $GO_VERSION already installed"
  else
    log "go $GO_VERSION"
    fetch "$GO_URL" "$WORK/go.tar.gz"
    verify_sha256 "$WORK/go.tar.gz" "$GO_SHA256"
    tar -xzf "$WORK/go.tar.gz" -C "$WORK"
    mv "$WORK/go" "$go_dir"
  fi
  ln -sfn "$go_dir/bin/go" /usr/local/bin/go
  ln -sfn "$go_dir/bin/gofmt" /usr/local/bin/gofmt

  local node_dir=/opt/node-v$NODE_VERSION-linux-x64
  if [[ -x $node_dir/bin/node ]]; then
    log "node $NODE_VERSION already installed"
  else
    log "node $NODE_VERSION"
    fetch "$NODE_URL" "$WORK/node.tar.xz"
    verify_sha256 "$WORK/node.tar.xz" "$NODE_SHA256"
    tar -xJf "$WORK/node.tar.xz" -C "$WORK"
    mv "$WORK/node-v$NODE_VERSION-linux-x64" "$node_dir"
  fi
  local bin
  for bin in node npm npx; do
    ln -sfn "$node_dir/bin/$bin" /usr/local/bin/$bin
  done

  log "omnigent service and remote-access scripts"
  install -m 0644 "$REPO_DIR/omnigent.service" /etc/systemd/system/omnigent.service
  install -m 0755 "$REPO_DIR/enable-remote" "$REPO_DIR/verify-tailnet-isolation" /usr/local/bin/

  log "per-user installs as $AGENT_USER"
  sudo -u "$AGENT_USER" -H bash "$SCRIPT" "$VERSIONS_FILE" user
  if has_systemd; then
    systemctl daemon-reload
    systemctl enable --now omnigent.service
  else
    log "systemd is not running: omnigent.service installed, not enabled"
  fi
  log "done"
}

install_uv() {
  if [[ -x ~/.local/bin/uv && $(~/.local/bin/uv --version) == "uv $UV_VERSION "* ]]; then
    log "uv $UV_VERSION already installed"; return
  fi
  log "uv $UV_VERSION"
  fetch "$UV_URL" "$WORK/uv.tar.gz"
  verify_sha256 "$WORK/uv.tar.gz" "$UV_SHA256"
  tar -xzf "$WORK/uv.tar.gz" -C "$WORK"
  install -m 0755 "$WORK/uv-x86_64-unknown-linux-gnu/uv" "$WORK/uv-x86_64-unknown-linux-gnu/uvx" ~/.local/bin/
}

install_omnigent() {
  if grep -qx "omnigent v$OMNIGENT_VERSION" <<<"$(uv tool list 2>/dev/null)"; then
    log "omnigent $OMNIGENT_VERSION already installed"; return
  fi
  log "omnigent $OMNIGENT_VERSION"
  uv tool install --python /usr/bin/python3 "omnigent[$OMNIGENT_EXTRAS]==$OMNIGENT_VERSION"
}

install_claude() {
  local dest=~/.local/share/claude/versions/$CLAUDE_VERSION
  if [[ -x $dest ]]; then
    log "claude $CLAUDE_VERSION already installed"
  else
    log "claude $CLAUDE_VERSION"
    local base=$CLAUDE_RELEASES_URL/$CLAUDE_VERSION manifest_sum
    fetch_key "$CLAUDE_KEY_URL" "$CLAUDE_KEY_FPR" "$WORK/claude.asc"
    gpg --dearmor < "$WORK/claude.asc" > "$WORK/claude.gpg"
    fetch "$base/manifest.json" "$WORK/manifest.json"
    fetch "$base/manifest.json.sig" "$WORK/manifest.json.sig"
    gpgv --keyring "$WORK/claude.gpg" "$WORK/manifest.json.sig" "$WORK/manifest.json" \
      || die "Claude Code manifest signature did not verify against key $CLAUDE_KEY_FPR"
    manifest_sum=$(jq -r '.platforms["linux-x64"].checksum' "$WORK/manifest.json")
    [[ $manifest_sum == "$CLAUDE_SHA256" ]] \
      || die "signed Claude manifest lists linux-x64 checksum $manifest_sum but versions.env pins $CLAUDE_SHA256"
    fetch "$base/linux-x64/claude" "$WORK/claude"
    verify_sha256 "$WORK/claude" "$CLAUDE_SHA256"
    mkdir -p "$(dirname "$dest")"
    install -m 0755 "$WORK/claude" "$dest"
  fi
  ln -sfn "$dest" ~/.local/bin/claude
}

install_codex() {
  npm config set prefix "$HOME/.local"
  if [[ -x ~/.local/bin/codex && $(~/.local/bin/codex --version) == "codex-cli $CODEX_VERSION" ]]; then
    log "codex $CODEX_VERSION already installed"; return
  fi
  log "codex $CODEX_VERSION"
  npm install -g --no-fund --no-audit "@openai/codex@$CODEX_VERSION"
}

install_pi() {
  local root=~/.pi/agent/install
  local release=$root/releases/$PI_VERSION
  if [[ -x $release/node_modules/.bin/pi ]]; then
    log "pi $PI_VERSION already installed"
  else
    log "pi $PI_VERSION"
    local stage=$WORK/pi
    mkdir -p "$stage" "$root/releases"
    fetch "$PI_RELEASE_URL/package.json" "$stage/package.json"
    fetch "$PI_RELEASE_URL/package-lock.json" "$stage/package-lock.json"
    verify_sha256 "$stage/package.json" "$PI_PACKAGE_JSON_SHA256"
    verify_sha256 "$stage/package-lock.json" "$PI_PACKAGE_LOCK_SHA256"
    (cd "$stage" && npm ci --ignore-scripts --omit=dev --include=optional --no-fund --no-audit)
    rm -rf "$release"
    mv "$stage" "$release"
  fi
  echo "$PI_VERSION" > "$root/current-version"
  ln -sfn "$release/node_modules/.bin/pi" ~/.local/bin/pi
}

user_phase() {
  [[ $(id -un) == "$AGENT_USER" ]] || die "user phase must run as $AGENT_USER"
  mkdir -p ~/.local/bin
  export PATH=$HOME/.local/bin:$PATH
  install_uv
  install_omnigent
  install_claude
  install_codex
  install_pi
}


docker_prune_phase() {
  [[ $EUID -eq 0 ]] || die "run as root (sudo)"
  install_docker_prune
  log "done"
}

case $PHASE in
  root) root_phase ;;
  user) user_phase ;;
  docker-prune) docker_prune_phase ;;
  *) die "unknown phase '$PHASE' (expected root, user or docker-prune)" ;;
esac
