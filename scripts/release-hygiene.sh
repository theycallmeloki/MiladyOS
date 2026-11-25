#!/usr/bin/env bash
# Release-hygiene gate for public platform repositories.
#
# This is the cheap, dependency-free half of the boundary enforcement: it
# checks the tracked tree for private key material, Clive-specific
# identifiers, the operator's live ingress/registry domain, and evidence of
# private-repository access in the scanner workflow. Secret detection itself
# lives in scripts/secret-scan.sh and the pinned gitleaks release it
# downloads.
#
# Exit status: 0 when clean (warnings allowed), 1 on a blocking finding.
# Keep this script runnable on a bare runner with only git, grep, and bash.

set -euo pipefail

cd "$(git rev-parse --show-toplevel)"

policy="docs/security/public-private-boundary.md"
workflow=".github/workflows/security.yml"
self="scripts/release-hygiene.sh"
gitleaks_config=".gitleaks.toml"
baseline="scripts/release-hygiene-baseline.txt"

fail=0
warn=0

fail_msg() {
  printf 'FAIL: %s\n' "$*" >&2
  fail=1
}

warn_msg() {
  printf 'WARN: %s\n' "$*" >&2
  warn=1
}

if ! git rev-parse --is-inside-work-tree >/dev/null 2>&1; then
  echo "release-hygiene: not inside a git work tree" >&2
  exit 2
fi

# ---------------------------------------------------------------------------
# 1. No tracked private-key or credential-shaped files.
# ---------------------------------------------------------------------------
while IFS= read -r path; do
  [ -n "$path" ] || continue
  case "$path" in
    # Owner decision: retain the existing Nebula node key in this public
    # repository so current MiladyOS nodes keep matching their certificates.
    # It is known compromised; do not use it for a new identity and do not
    # let it hide any other key material.
    certs/miladyos.key)
      warn_msg "retained exposed Nebula private key (owner decision; treat as compromised)"
      ;;
    *.key|*.pem|*.p12|*.pfx|id_rsa|*/id_rsa|id_ed25519|*/id_ed25519|.env|*/.env|.env.*|*/.env.*|kubeconfig|*/kubeconfig|kubeconfig.*|*/kubeconfig.*)
      fail_msg "tracked credential-shaped file: $path"
      ;;
  esac
done < <(git ls-files)

# ---------------------------------------------------------------------------
# 2. No Clive-specific business identifiers in tracked content.
#
# The policy document and this script necessarily discuss the forbidden
# classes; they are excluded so the policy itself does not trip the gate.
# ---------------------------------------------------------------------------
excluded=(
  ":(exclude)${self}"
  ":(exclude)${gitleaks_config}"
  ":(exclude)${policy}"
  # Owner decision: this exact key is retained; the file-type check below
  # warns, and content scanning must not report the same known exception.
  ":(exclude)certs/miladyos.key"
)

scan_blocking() {
  local label="$1" pattern="$2" hits unexpected hit path
  hits=$(git grep -InE -i -- "$pattern" -- . "${excluded[@]}" 2>/dev/null || true)
  [ -n "$hits" ] || return 0

  unexpected=""
  while IFS= read -r hit; do
    [ -n "$hit" ] || continue
    path="${hit%%:*}"
    if [ -f "$baseline" ] && awk -v p="$path" '$1 == p { found = 1 } END { exit !found }' "$baseline"; then
      continue
    fi
    unexpected="${unexpected}${hit}"$'\n'
  done <<< "$hits"

  if [ -n "$unexpected" ]; then
    printf '%s' "$unexpected" | head -n 20 >&2
    fail_msg "$label"
  else
    warn_msg "$label: known residual recorded in ${baseline}"
  fi
}

scan_blocking "Clive-specific domain or registry name" \
  'clive\.technology|clivetech|registry\.clive'
scan_blocking "private Clive repository name" \
  'pemqual|self-hosted-k8s-private'
scan_blocking "Clive program-economics evidence" \
  'forward[ _-]?irr|program[ _-]?irr|incremental[ _-]?roic|supplier[ _-](quote|evidence)|customer[ _-]evidence|data[ _-]room'
scan_blocking "live operator ingress/registry domain" \
  'transparentlyrotatableproxy'
scan_blocking "private key block" \
  '-----BEGIN [A-Z0-9 ]*PRIVATE KEY-----'

# ---------------------------------------------------------------------------
# 2b. The residual ledger must stay an accountable debt list.
#
# Every entry names its tracked path, an owner, and a reason. Without this
# check a bare path would silently become a blanket exception: the gate would
# accept any future leak in that file. Entries for paths that are no longer
# tracked are rejected so the ledger cannot grow stale.
# ---------------------------------------------------------------------------
if [ -f "$baseline" ]; then
  while IFS= read -r line; do
    case "$line" in
      ''|'#'*) continue ;;
    esac
    path="$(printf '%s\n' "$line" | awk '{print $1}')"
    reason="${line#*\#}"
    if ! printf '%s' "$reason" | grep -qE 'owner:[[:space:]]*[^|[:space:]]'; then
      fail_msg "residual ledger entry has no owner: $path"
    fi
    if ! printf '%s' "$reason" | grep -qE 'reason:[[:space:]]*[^|[:space:]]'; then
      fail_msg "residual ledger entry has no reason: $path"
    fi
    if ! git ls-files --error-unmatch -- "$path" >/dev/null 2>&1; then
      fail_msg "residual ledger entry is not a tracked path: $path"
    fi
  done < "$baseline"
fi

# ---------------------------------------------------------------------------
# 3. The scanner workflow must be fork-safe: no repository secrets and no
#    private-repository checkout. Publishing workflows may use their own
#    registry credentials; this check is scoped to the scanner workflow.
# ---------------------------------------------------------------------------
if [ ! -f "$workflow" ]; then
  fail_msg "missing secret-scan/release-hygiene workflow: $workflow"
else
  if grep -nE '\$\{\{[[:space:]]*secrets\.|pull_request_target|(^|[[:space:]])repository:[[:space:]]' "$workflow" >&2; then
    fail_msg "scanner workflow uses a repository secret, pull_request_target, or a private-repository checkout"
  fi
fi

# ---------------------------------------------------------------------------
# 4. The policy and both enforcement scripts must exist.
# ---------------------------------------------------------------------------
[ -s "$policy" ] || fail_msg "missing boundary policy: $policy"
[ -s "$self" ] || fail_msg "missing hygiene script: $self"
[ -s "scripts/secret-scan.sh" ] || fail_msg "missing secret-scan.sh"
[ -s "$baseline" ] || fail_msg "missing residual ledger: $baseline"

# ---------------------------------------------------------------------------
# 5. Warnings: reference LAN addresses and mutable image references are not
#    secrets, but they are private-deployment-shaped and should be reviewed
#    whenever they are added. Existing reference manifests are allowed.
# ---------------------------------------------------------------------------
private_pattern='(^|[^0-9A-Za-z._=-])(192\.168\.[0-9]{1,3}\.[0-9]{1,3}|10\.[0-9]{1,3}\.[0-9]{1,3}\.[0-9]{1,3}|172\.(1[6-9]|2[0-9]|3[01])\.[0-9]{1,3}\.[0-9]{1,3})([^0-9A-Za-z._=-]|$)'
addr_hits=$(git grep -InE -- "$private_pattern" -- . "${excluded[@]}" \
  ':(exclude)AutoDidact/vendor/**' 2>/dev/null || true)
if [ -n "$addr_hits" ]; then
  count=$(printf '%s\n' "$addr_hits" | wc -l | tr -d ' ')
  printf '%s\n' "$addr_hits" | head -n 10 >&2
  warn_msg "$count tracked line(s) contain a private RFC1918 address (review new ones; reference-deployment defaults are allowed)"
fi

if [ "$fail" -ne 0 ]; then
  echo "release-hygiene: FAILED" >&2
  exit 1
fi

if [ "$warn" -ne 0 ]; then
  echo "release-hygiene: passed with warnings"
else
  echo "release-hygiene: passed"
fi
