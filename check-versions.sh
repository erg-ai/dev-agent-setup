#!/usr/bin/env bash
# Checks that every tool reports the version pinned in VERSIONS_FILE.
# Run as the agent user. Exits non-zero listing every mismatch.
#
# Usage: check-versions.sh VERSIONS_FILE
set -euo pipefail

[[ $# -eq 1 ]] || { echo "usage: $0 VERSIONS_FILE" >&2; exit 2; }
# shellcheck source=versions.env
source "$1"
export PATH=$HOME/.local/bin:$PATH

failures=0

# expect GLOB CMD...: the first line of CMD's output must match GLOB.
expect() {
  local glob=$1 out
  shift
  if ! out=$("$@" 2>&1); then
    echo "FAIL $*: command failed: $out"; failures=$((failures + 1)); return
  fi
  out=${out%%$'\n'*}
  # shellcheck disable=SC2053 # glob match is intended
  if [[ $out == $glob ]]; then
    echo "ok   $*: $out"
  else
    echo "FAIL $*: got '$out', want '$glob'"; failures=$((failures + 1))
  fi
}

expect "Docker version $DOCKER_CE_MAJOR.*, build *" docker --version
expect "containerd containerd v$CONTAINERD_MAJOR.*" containerd --version
expect "Docker Compose version v$DOCKER_COMPOSE_PLUGIN_MAJOR.*" docker compose version
expect "gh version *" gh --version
expect "go version $GO_VERSION linux/amd64" go version
expect "git version *" git --version
expect "v$NODE_VERSION" node --version
expect "uv $UV_VERSION *" uv --version
expect "omnigent $OMNIGENT_VERSION *" omni --version
expect "$CLAUDE_VERSION (Claude Code)" claude --version
expect "codex-cli $CODEX_VERSION" codex --version
expect "$PI_VERSION" pi --version
expect "$TAILSCALE_MAJOR.*" tailscale version

if [[ " $(id -nG) " == *" docker "* ]]; then
  echo "ok   $(id -un) is in the docker group"
else
  echo "FAIL $(id -un) is not in the docker group"; failures=$((failures + 1))
fi
if sudo -n true 2>/dev/null; then
  echo "ok   passwordless sudo"
else
  echo "FAIL passwordless sudo is not configured"; failures=$((failures + 1))
fi

if ((failures > 0)); then
  echo "$failures check(s) failed" >&2
  exit 1
fi
echo "all checks passed"
