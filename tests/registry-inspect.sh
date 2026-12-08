#!/usr/bin/env bash
set -euo pipefail

# Host-only test for scripts/registry-inspect.sh: proves that immediate
# read-after-write registry checks survive transient GHCR propagation delays
# ("manifest unknown" right after push, or a stale moving tag right after
# `oras tag`) while still failing closed on persistent errors or wrong digests.
root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

mkdir -p "$tmp/bin"
export PATH="$tmp/bin:$PATH"
export COUNT="$tmp/count"
export LOG="$tmp/log"
export BODY="$tmp/body"
export STALE_BODY="$tmp/stale-body"

cat > "$tmp/bin/skopeo" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
if [[ "${1:-}" != "inspect" ]]; then
  echo "unexpected subcommand: ${1:-}" >&2
  exit 99
fi
printf 'skopeo %s\n' "$*" >> "$LOG"
count="$(cat "$COUNT" 2>/dev/null || echo 0)"
count=$((count + 1))
echo "$count" > "$COUNT"

if [[ "$count" -le "${FAIL_TIMES:-0}" ]]; then
  echo 'Error parsing image name: reading manifest in ghcr.io/projectbluefin/ps-printer-app: manifest unknown' >&2
  exit 1
fi
if [[ "$count" -le "${STALE_TIMES:-0}" ]]; then
  cat "$STALE_BODY"
  exit 0
fi
cat "$BODY"
EOF
chmod +x "$tmp/bin/skopeo"

helper="$root/scripts/registry-inspect.sh"
image="ghcr.io/projectbluefin/ps-printer-app"

# 1. Transient "manifest unknown" right after `oras manifest push` (issue #220):
# fails twice, succeeds on attempt 3, and preserves exact raw manifest bytes.
printf '{"schemaVersion":2,"mediaType":"application/vnd.oci.image.index.v1+json"}\n' > "$BODY"
digest="sha256:$(sha256sum "$BODY" | cut -d' ' -f1)"
echo 0 > "$COUNT"
: > "$LOG"
FAIL_TIMES=2 STALE_TIMES=0 REGISTRY_RETRY_DELAYS="0 0" \
  "$helper" --expect-digest "$digest" --raw --authfile "$tmp/auth.json" "docker://${image}@${digest}" > "$tmp/out"
[[ "$(cat "$COUNT")" -eq 3 ]] || { echo "expected 3 attempts, got $(cat "$COUNT")" >&2; exit 1; }
cmp -s "$BODY" "$tmp/out" || { echo "raw manifest bytes were altered on stdout" >&2; exit 1; }
grep -qxF "skopeo inspect --raw --authfile $tmp/auth.json docker://${image}@${digest}" "$LOG"

# Also preserve exact bytes and digest when the raw manifest has no trailing newline.
printf '{"schemaVersion":2}' > "$BODY"
digest_no_nl="sha256:$(sha256sum "$BODY" | cut -d' ' -f1)"
echo 0 > "$COUNT"
FAIL_TIMES=0 STALE_TIMES=0 REGISTRY_RETRY_DELAYS="" \
  "$helper" --expect-digest "$digest_no_nl" --raw "docker://${image}@${digest_no_nl}" > "$tmp/out"
cmp -s "$BODY" "$tmp/out" || { echo "no-newline raw manifest bytes were altered" >&2; exit 1; }

# 2. Moving tag propagation lag right after `oras tag`: attempt 1 still serves
# the previous digest, attempt 2 serves the newly tagged digest.
printf '{"old":true}\n' > "$STALE_BODY"
printf '{"new":true}\n' > "$BODY"
new_digest="sha256:$(sha256sum "$BODY" | cut -d' ' -f1)"
echo 0 > "$COUNT"
FAIL_TIMES=0 STALE_TIMES=1 REGISTRY_RETRY_DELAYS="0 0" \
  "$helper" --expect-digest "$new_digest" --raw "docker://${image}:20240504-20" > "$tmp/out"
[[ "$(cat "$COUNT")" -eq 2 ]] || { echo "expected 2 attempts for stale tag, got $(cat "$COUNT")" >&2; exit 1; }
cmp -s "$BODY" "$tmp/out"

# 3. Persistent "manifest unknown" across all attempts fails closed with no stdout.
echo 0 > "$COUNT"
if FAIL_TIMES=99 STALE_TIMES=0 REGISTRY_RETRY_DELAYS="0 0" \
  "$helper" --expect-digest "$new_digest" --raw "docker://${image}@${new_digest}" > "$tmp/out" 2> "$tmp/err"; then
  echo "persistent manifest unknown should have failed" >&2
  exit 1
fi
[[ "$(cat "$COUNT")" -eq 3 ]] || { echo "expected 3 attempts on failure, got $(cat "$COUNT")" >&2; exit 1; }
[[ ! -s "$tmp/out" ]] || { echo "failed inspect wrote to stdout" >&2; exit 1; }
grep -q 'manifest unknown' "$tmp/err"

# 4. Persistent digest mismatch across all attempts fails closed with no stdout.
echo 0 > "$COUNT"
if FAIL_TIMES=0 STALE_TIMES=99 REGISTRY_RETRY_DELAYS="0 0" \
  "$helper" --expect-digest "$new_digest" --raw "docker://${image}:20240504-20" > "$tmp/out" 2> "$tmp/err"; then
  echo "digest mismatch should have failed" >&2
  exit 1
fi
[[ "$(cat "$COUNT")" -eq 3 ]] || { echo "expected 3 attempts on digest mismatch, got $(cat "$COUNT")" >&2; exit 1; }
[[ ! -s "$tmp/out" ]] || { echo "mismatched inspect wrote to stdout" >&2; exit 1; }
grep -q 'manifest digest mismatch' "$tmp/err"

# 5. Plain `skopeo inspect` mode (e.g. `--no-tags` / `--config`) retries transient
# errors and keeps stdout clean JSON for `jq`.
printf '{"Architecture":"amd64"}\n' > "$BODY"
echo 0 > "$COUNT"
FAIL_TIMES=1 STALE_TIMES=0 REGISTRY_RETRY_DELAYS="0 0" \
  "$helper" --no-tags --authfile "$tmp/auth.json" "docker://${image}@${new_digest}" > "$tmp/out"
[[ "$(cat "$COUNT")" -eq 2 ]] || { echo "expected 2 attempts for plain inspect, got $(cat "$COUNT")" >&2; exit 1; }
[[ "$(python3 -c 'import json,sys; print(json.load(sys.stdin)["Architecture"])' < "$tmp/out")" == "amd64" ]]

# 6. Malformed CLI invocations exit 2 immediately without calling skopeo.
echo 0 > "$COUNT"
for bad in \
  "" \
  "--expect-digest not-a-digest --raw docker://${image}:stable" \
  "--expect-digest ${new_digest} --no-tags docker://${image}:stable"; do
  rc=0
  # shellcheck disable=SC2086
  "$helper" $bad >/dev/null 2>&1 || rc=$?
  [[ "$rc" -eq 2 ]] || { echo "expected exit 2 for '$bad', got $rc" >&2; exit 1; }
done
[[ "$(cat "$COUNT")" -eq 0 ]] || { echo "malformed invocation called skopeo" >&2; exit 1; }

echo 'registry-inspect retry OK'
