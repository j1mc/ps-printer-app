#!/usr/bin/env bash
set -euo pipefail

# Inspect a registry manifest or image with skopeo, retrying with backoff
# while GHCR finishes propagating a freshly pushed manifest or moved tag
# ("manifest unknown" or a stale tag digest immediately after push/tag).
#
# Usage:
#   scripts/registry-inspect.sh [--expect-digest sha256:<64-hex>] <skopeo-inspect-args...>
#
# REGISTRY_RETRY_DELAYS overrides the sleep seconds between attempts
# (default: "2 5 10 20 30", up to 6 attempts).
usage() {
  echo "usage: $0 [--expect-digest sha256:<64-hex>] <skopeo-inspect-args...>" >&2
  exit 2
}

expected_digest=""
if [[ "${1:-}" == "--expect-digest" ]]; then
  [[ $# -ge 3 ]] || usage
  expected_digest="$2"
  [[ "$expected_digest" =~ ^sha256:[0-9a-f]{64}$ ]] || {
    printf 'Invalid expected digest: %s\n' "$expected_digest" >&2
    exit 2
  }
  shift 2
  has_raw=0
  for arg in "$@"; do
    if [[ "$arg" == "--raw" ]]; then
      has_raw=1
      break
    fi
  done
  [[ "$has_raw" -eq 1 ]] || {
    echo "--expect-digest requires --raw" >&2
    exit 2
  }
fi
[[ $# -ge 1 ]] || usage

delays=(2 5 10 20 30)
if [[ "${REGISTRY_RETRY_DELAYS+set}" == "set" ]]; then
  read -r -a delays <<< "$REGISTRY_RETRY_DELAYS"
fi
total=$(( ${#delays[@]} + 1 ))

tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
out="$tmp/out"
err="$tmp/err"

attempt=1
while true; do
  rc=0
  skopeo inspect "$@" >"$out" 2>"$err" || rc=$?
  if [[ "$rc" -eq 0 ]]; then
    if [[ -z "$expected_digest" ]]; then
      cat "$out"
      exit 0
    fi
    actual_digest="sha256:$(sha256sum "$out" | cut -d' ' -f1)"
    if [[ "$actual_digest" == "$expected_digest" ]]; then
      cat "$out"
      exit 0
    fi
    rc=1
    printf 'manifest digest mismatch: expected %s, got %s\n' \
      "$expected_digest" "$actual_digest" >"$err"
  fi

  if [[ "$attempt" -ge "$total" ]]; then
    printf 'registry-inspect: failed after %d attempt(s):\n' "$total" >&2
    cat "$err" >&2
    exit "$rc"
  fi

  delay="${delays[$((attempt - 1))]}"
  printf 'registry-inspect: attempt %d/%d failed (exit %d); retrying in %ss: %s\n' \
    "$attempt" "$total" "$rc" "$delay" "$(tr '\n' ' ' <"$err")" >&2
  sleep "$delay"
  attempt=$((attempt + 1))
done
