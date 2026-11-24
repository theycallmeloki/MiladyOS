#!/usr/bin/env bash
# Pinned secret scan for public platform repositories.
#
# Downloads a fixed gitleaks release, verifies its published checksum, and
# runs it against the working tree or a commit range. No repository secret,
# private repository, or network service beyond the public GitHub release is
# required, so a fork can run the same command unchanged.
#
# Usage:
#   scripts/secret-scan.sh --tree
#   scripts/secret-scan.sh --range origin/main..HEAD
#   scripts/secret-scan.sh                 # --tree only
#
# Environment:
#   SECRET_SCAN_RANGE  optional git range; also accepted instead of --range
#   GITLEAKS_VERSION   override only for a deliberate, reviewed upgrade

set -euo pipefail

cd "$(git rev-parse --show-toplevel)"

GITLEAKS_VERSION="${GITLEAKS_VERSION:-8.30.1}"
mode="tree"
range="${SECRET_SCAN_RANGE:-}"

while [ "$#" -gt 0 ]; do
  case "$1" in
    --tree)
      mode="tree"
      ;;
    --range)
      shift
      [ "$#" -gt 0 ] || { echo "secret-scan: --range needs a value" >&2; exit 2; }
      range="$1"
      ;;
    --range=*)
      range="${1#--range=}"
      ;;
    -h|--help)
      sed -n '2,20p' "$0"
      exit 0
      ;;
    *)
      echo "secret-scan: unknown argument: $1" >&2
      exit 2
      ;;
  esac
  shift
done

case "$(uname -s)-$(uname -m)" in
  Linux-x86_64)
    asset="linux_x64"
    checksum="551f6fc83ea457d62a0d98237cbad105af8d557003051f41f3e7ca7b3f2470eb"
    ;;
  Linux-aarch64|Linux-arm64)
    asset="linux_arm64"
    checksum="e4a487ee7ccd7d3a7f7ec08657610aa3606637dab924210b3aee62570fb4b080"
    ;;
  Darwin-arm64)
    asset="darwin_arm64"
    checksum="b40ab0ae55c505963e365f271a8d3846efbc170aa17f2607f13df610a9aeb6a5"
    ;;
  Darwin-x86_64)
    asset="darwin_x64"
    checksum="dfe101a4db2255fc85120ac7f3d25e4342c3c20cf749f2c20a18081af1952709"
    ;;
  *)
    echo "secret-scan: unsupported platform $(uname -s)/$(uname -m)" >&2
    exit 2
    ;;
esac

cache_root="${XDG_CACHE_HOME:-${HOME}/.cache}"
bin_dir="${cache_root}/gitleaks/${GITLEAKS_VERSION}"
bin="${bin_dir}/gitleaks"

verify_sha256() {
  local file="$1" want="$2"
  if command -v sha256sum >/dev/null 2>&1; then
    printf '%s  %s\n' "$want" "$file" | sha256sum -c - >/dev/null
  elif command -v shasum >/dev/null 2>&1; then
    printf '%s  %s\n' "$want" "$file" | shasum -a 256 -c - >/dev/null
  else
    echo "secret-scan: no sha256sum or shasum available" >&2
    return 2
  fi
}

if [ ! -x "$bin" ]; then
  mkdir -p "$bin_dir"
  tmp="$(mktemp -d)"
  trap 'rm -rf "$tmp"' EXIT
  url="https://github.com/gitleaks/gitleaks/releases/download/v${GITLEAKS_VERSION}/gitleaks_${GITLEAKS_VERSION}_${asset}.tar.gz"
  echo "secret-scan: fetching pinned gitleaks ${GITLEAKS_VERSION} (${asset})"
  curl -fsSL "$url" -o "${tmp}/gitleaks.tar.gz"
  verify_sha256 "${tmp}/gitleaks.tar.gz" "$checksum"
  tar -xzf "${tmp}/gitleaks.tar.gz" -C "$tmp" gitleaks
  install -m 0755 "${tmp}/gitleaks" "$bin"
  rm -rf "$tmp"
  trap - EXIT
fi

common=(--config .gitleaks.toml --redact --no-banner --exit-code 1)

echo "secret-scan: scanning working tree"
"$bin" dir . "${common[@]}"

if [ -n "$range" ]; then
  echo "secret-scan: scanning commit range ${range}"
  "$bin" git . "${common[@]}" --log-opts="$range"
fi

echo "secret-scan: clean"
