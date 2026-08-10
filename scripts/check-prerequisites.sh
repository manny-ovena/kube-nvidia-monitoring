#!/usr/bin/env bash
set -Eeuo pipefail

failures=0

pass() {
  printf 'PASS: %s\n' "$1"
}

fail() {
  printf 'FAIL: %s\n' "$1" >&2
  failures=1
}

require_command() {
  local command_name=$1

  if command -v "$command_name" >/dev/null 2>&1; then
    pass "found $command_name"
  else
    fail "missing required command: $command_name"
  fi
}

if [[ -r /etc/os-release ]]; then
  # os-release is the distribution-supported source for ID and VERSION_ID.
  # shellcheck disable=SC1091
  . /etc/os-release
  if [[ ${ID:-} == "ubuntu" ]]; then
    pass "running Ubuntu ${VERSION_ID:-unknown}"
  else
    fail "Ubuntu is required; detected ${ID:-unknown}"
  fi
else
  fail "cannot read /etc/os-release"
fi

require_command apt-get
require_command curl
require_command sudo
require_command nvidia-smi

if command -v sudo >/dev/null 2>&1; then
  # Validate privilege escalation up front so the setup script can remain
  # non-interactive after it starts changing the host.
  if sudo -v; then
    pass "sudo access available"
  else
    fail "sudo access is required"
  fi
fi

if command -v nvidia-smi >/dev/null 2>&1; then
  if nvidia-smi -L >/dev/null 2>&1; then
    pass "NVIDIA driver is working"
  else
    fail "nvidia-smi cannot communicate with an NVIDIA GPU"
  fi
fi

if ((failures)); then
  printf '\nInstall or repair the NVIDIA driver before continuing. See the NVIDIA driver documentation.\n' >&2
  exit 1
fi

printf '\nAll prerequisites are satisfied.\n'
