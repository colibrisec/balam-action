#!/usr/bin/env bash
# Branch support: runs upload.sh against a stub curl that records each call
# and answers like Balam and the GitHub API.
set -euo pipefail
cd "$(dirname "$0")/.."

fail=0
contains() {
  case "$3" in
    *"$2"*) ;;
    *) echo "FAIL: $1 — expected to find '$2'" >&2; fail=1 ;;
  esac
}
not_contains() {
  case "$3" in
    *"$2"*) echo "FAIL: $1 — did not expect to find '$2'" >&2; fail=1 ;;
  esac
}

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
mkdir "$tmp/bin"
report="$tmp/report.json"
echo '{}' > "$report"

cat > "$tmp/bin/curl" <<'STUB'
#!/usr/bin/env bash
# Logs "METHOD URL" plus the raw arguments, then answers from STUB_* vars.
method=GET url="" out="" hdr="" wfmt=""
argv=("$@")
while [ $# -gt 0 ]; do
  case "$1" in
    -X) method="$2"; shift ;;
    -o) out="$2"; shift ;;
    -D) hdr="$2"; shift ;;
    -w) wfmt="$2"; shift ;;
    -H|-F|--form-string|--data-binary) shift ;;
    http*) url="$1" ;;
  esac
  shift
done
{ echo "CALL $method $url"; printf 'ARG %s\n' "${argv[@]}"; } >> "$CURL_LOG"
code=200 body='{}' headers=""
default_products='{"results":[{"id":"p-uuid-1","name":"my app"}]}'
case "$method $url" in
  "GET "*/api/v2/branches)            code="${STUB_PROBE:-400}" ;;
  "POST "*/api/v2/reimport-scan)      body='{"test_id":"t1"}' ;;
  "GET "*/api/v2/branches/compare\?*)
    headers="X-Balam-Gate: ${STUB_GATE:-passed}"
    body=$'<!-- balam-branch-report -->\n## Balam: branch report' ;;
  "DELETE "*/api/v2/branches\?*)      body='{"findings_deleted":3}' ;;
  "GET "*/api/v2/products\?*)
    body="${STUB_PRODUCTS:-$default_products}" ;;
  "POST "*/api/v2/import-sbom)        body='{"components":1}' ;;
  "GET "*/user)
    if [ "${STUB_USER:-}" = fail ]; then code=403 body='{"message":"Resource not accessible by integration"}'
    else body="{\"login\":\"${STUB_USER:-balam-bot}\"}"; fi ;;
  "GET "*/comments\?*page=1)          body="${STUB_COMMENTS:-[]}" ;;
  "GET "*/comments\?*)                body='[]' ;;
esac
[ -z "$hdr" ] || printf 'HTTP/1.1 %s OK\r\n%s\r\n\r\n' "$code" "$headers" > "$hdr"
if [ -n "$wfmt" ]; then
  [ -z "$out" ] || printf '%s' "$body" > "$out"
  printf '%s' "$code"
elif [ -n "$out" ]; then
  printf '%s' "$body" > "$out"
else
  printf '%s' "$body"
fi
# --fail-with-body: exit 22 on HTTP errors.
[ -n "$wfmt" ] || [ "$code" -lt 400 ] || exit 22
STUB
chmod +x "$tmp/bin/curl"

event="$tmp/event.json"
echo '{"pull_request":{"number":7}}' > "$event"

# run <env assignments...>: runs upload.sh with a fresh log; sets $log, $rc, $out.
run() {
  export CURL_LOG="$tmp/curl.log"
  : > "$CURL_LOG"
  : > "$tmp/output"
  rc=0
  out="$(env -i PATH="$tmp/bin:$PATH" HOME="$HOME" CURL_LOG="$CURL_LOG" \
    BALAM_URL="https://balam.example.com/" BALAM_TOKEN="tok" \
    PRODUCT_NAME="my app" GITHUB_REPOSITORY="org/repo" \
    GITHUB_API_URL="https://api.github.test" GITHUB_EVENT_PATH="$event" \
    GITHUB_OUTPUT="$tmp/output" "$@" bash upload.sh 2>&1)" || rc=$?
  log="$(cat "$CURL_LOG")"
}

# --- build_args: branch fields only when set, never through -F ---
FILE="$report" BALAM_URL="https://b" BALAM_TOKEN="tok" SCAN_TYPE="Trivy Scan"
source upload.sh
BRANCH_TAG="" COMMIT_HASH="" BUILD_ID="" build_args
a="${args[*]}"
not_contains "no branch_tag when empty" "branch_tag=" "$a"
not_contains "no commit_hash when empty" "commit_hash=" "$a"
not_contains "no build_id when empty" "build_id=" "$a"
BRANCH_TAG="@/etc/passwd" COMMIT_HASH="abc123" BUILD_ID="99" build_args
a="${args[*]}"
contains "branch_tag as string" "--form-string branch_tag=@/etc/passwd" "$a"
contains "commit_hash" "--form-string commit_hash=abc123" "$a"
contains "build_id" "--form-string build_id=99" "$a"
not_contains "branch_tag not via -F" "-F branch_tag" "$a"

# --- upload without branch-tag: no probe, unchanged behaviour ---
run FILE="$report" SCAN_TYPE="Trivy Scan"
[ "$rc" -eq 0 ] || { echo "FAIL: plain upload rc=$rc: $out" >&2; fail=1; }
not_contains "no probe without branch-tag" "CALL GET https://balam.example.com/api/v2/branches" "$log"
contains "plain upload posts" "CALL POST https://balam.example.com/api/v2/reimport-scan" "$log"

# --- upload with branch-tag on a branch-aware server ---
run FILE="$report" SCAN_TYPE="Trivy Scan" BRANCH_TAG="feature/x" COMMIT_HASH="abc" BUILD_ID="5"
[ "$rc" -eq 0 ] || { echo "FAIL: branch upload rc=$rc: $out" >&2; fail=1; }
contains "probes branch support" "CALL GET https://balam.example.com/api/v2/branches" "$log"
contains "uploads branch_tag" "ARG branch_tag=feature/x" "$log"
contains "uploads commit_hash" "ARG commit_hash=abc" "$log"

# --- upload with branch-tag on an older server: skipped, not imported ---
run FILE="$report" SCAN_TYPE="Trivy Scan" BRANCH_TAG="feature/x" STUB_PROBE=404
[ "$rc" -eq 0 ] || { echo "FAIL: old-server upload should skip, rc=$rc" >&2; fail=1; }
contains "old server warning" "::warning::" "$out"
not_contains "old server: no import" "reimport-scan" "$log"

# --- branch-report: upload, compare, new comment, gate passed ---
run MODE=branch-report FILE="$report" SCAN_TYPE="OJO Scan" BRANCH_TAG="feature/x" \
  FAIL_ON=High FAIL_ON_DENIED_LICENSE=true COMMENT_TOKEN=ghtok
[ "$rc" -eq 0 ] || { echo "FAIL: branch-report rc=$rc: $out" >&2; fail=1; }
contains "report uploads" "ARG branch_tag=feature/x" "$log"
contains "compare query" "CALL GET https://balam.example.com/api/v2/branches/compare?product_name=my%20app&branch=feature%2Fx&format=markdown&fail_on=High&fail_on_denied_license=true" "$log"
contains "lists PR comments" "CALL GET https://api.github.test/repos/org/repo/issues/7/comments?" "$log"
contains "posts new comment" "CALL POST https://api.github.test/repos/org/repo/issues/7/comments" "$log"
contains "prints markdown" "## Balam: branch report" "$out"
contains "gate output" "gate=passed" "$(cat "$tmp/output")"

# --- branch-report: updates the earlier comment in place ---
run MODE=branch-report BRANCH_TAG="feature/x" COMMENT_TOKEN=ghtok \
  STUB_COMMENTS='[{"id":41,"body":"lgtm","user":{"login":"alice"}},{"id":42,"body":"<!-- balam-branch-report -->\nold","user":{"login":"balam-bot"}}]'
[ "$rc" -eq 0 ] || { echo "FAIL: branch-report update rc=$rc: $out" >&2; fail=1; }
not_contains "no file, no upload" "reimport-scan" "$log"
contains "patches existing comment" "CALL PATCH https://api.github.test/repos/org/repo/issues/comments/42" "$log"
not_contains "no new comment" "CALL POST https://api.github.test" "$log"

# --- comment ownership ---
others='[{"id":50,"body":"<!-- balam-branch-report -->\nplanted","user":{"login":"mallory"}}]'
run MODE=branch-report BRANCH_TAG="feature/x" COMMENT_TOKEN=ghtok STUB_COMMENTS="$others"
not_contains "never edits another user's marker comment" "CALL PATCH" "$log"
contains "posts its own comment instead" "CALL POST https://api.github.test/repos/org/repo/issues/7/comments" "$log"

mine='[{"id":60,"body":"<!-- balam-branch-report -->\nold","user":{"login":"balam-bot"}}]'
run MODE=branch-report BRANCH_TAG="feature/x" COMMENT_TOKEN=ghtok STUB_USER=fail STUB_COMMENTS="$mine"
contains "user lookup on the forge API" "CALL GET https://api.github.test/user" "$log"
not_contains "unknown user: no edit" "CALL PATCH" "$log"
contains "unknown user: new comment" "CALL POST https://api.github.test/repos/org/repo/issues/7/comments" "$log"

bot='[{"id":70,"body":"<!-- balam-branch-report -->\nold","user":{"login":"github-actions[bot]"}}]'
run MODE=branch-report BRANCH_TAG="feature/x" COMMENT_TOKEN=ghtok ACTIONS_TOKEN=ghtok \
  STUB_USER=fail STUB_COMMENTS="$bot"
contains "Actions token edits github-actions[bot]'s comment" "CALL PATCH https://api.github.test/repos/org/repo/issues/comments/70" "$log"

run MODE=branch-report BRANCH_TAG="feature/x" COMMENT_TOKEN=ghtok ACTIONS_TOKEN=ghtok \
  FORGEJO_ACTIONS=true STUB_USER=fail STUB_COMMENTS="$bot"
not_contains "no github-actions[bot] fallback on Forgejo" "CALL PATCH" "$log"

# --- pr-number overrides the event (workflow_run) ---
run MODE=branch-report BRANCH_TAG="feature/x" COMMENT_TOKEN=ghtok PR_NUMBER=12 GITHUB_EVENT_PATH=""
contains "comments on pr-number" "CALL POST https://api.github.test/repos/org/repo/issues/12/comments" "$log"

# --- SBOM ---
sbom="$tmp/sbom.cdx.json"
echo '{"bomFormat":"CycloneDX"}' > "$sbom"

run SBOM_FILE="$sbom"
[ "$rc" -eq 0 ] || { echo "FAIL: sbom-only upload rc=$rc: $out" >&2; fail=1; }
contains "looks up product by name" "CALL GET https://balam.example.com/api/v2/products?limit=200" "$log"
contains "imports sbom" "CALL POST https://balam.example.com/api/v2/import-sbom" "$log"
contains "sbom product_id" "ARG product_id=p-uuid-1" "$log"
not_contains "sbom default branch: no branch_tag" "branch_tag=" "$log"
not_contains "sbom-only: no scan import" "reimport-scan" "$log"
not_contains "sbom without branch: no probe" "CALL GET https://balam.example.com/api/v2/branches" "$log"

run FILE="$report" SCAN_TYPE="Trivy Scan" SBOM_FILE="$sbom" BRANCH_TAG="feature/x" \
  PRODUCT_ID="0b6c6d8e-1111-4222-8333-444455556666"
[ "$rc" -eq 0 ] || { echo "FAIL: scan+sbom upload rc=$rc: $out" >&2; fail=1; }
not_contains "product-id: no product lookup" "api/v2/products" "$log"
contains "sbom product_id from input" "ARG product_id=0b6c6d8e-1111-4222-8333-444455556666" "$log"
order="$(grep -o 'CALL [A-Z]* [^ ]*/api/v2/[a-z-]*' "$CURL_LOG" | awk '{print $3}' | sed 's|.*/api/v2/||' | tr '\n' ' ')"
contains "scan before sbom" "branches reimport-scan import-sbom" "$order"
sbom_args="$(sed -n '/import-sbom/,$p' "$CURL_LOG")"
contains "sbom branch_tag" "ARG branch_tag=feature/x" "$sbom_args"
contains "sbom file via -F" "ARG file=@$sbom" "$sbom_args"

run SBOM_FILE="$sbom" STUB_PRODUCTS='{"results":[{"id":"x","name":"my app 2"}]}'
[ "$rc" -ne 0 ] || { echo "FAIL: unknown product should fail the sbom upload" >&2; fail=1; }
contains "unknown product message" "not found" "$out"
not_contains "unknown product: no sbom import" "import-sbom" "$log"

run SBOM_FILE="$sbom" BRANCH_TAG="feature/x" STUB_PROBE=404
[ "$rc" -eq 0 ] || { echo "FAIL: old-server sbom should skip, rc=$rc" >&2; fail=1; }
not_contains "old server: no sbom import" "import-sbom" "$log"

run MODE=branch-report BRANCH_TAG="feature/x" SBOM_FILE="$sbom"
[ "$rc" -eq 0 ] || { echo "FAIL: branch-report with sbom rc=$rc: $out" >&2; fail=1; }
order="$(grep -o 'CALL [A-Z]* [^ ?]*' "$CURL_LOG" | sed 's|.*/api/v2/||' | tr '\n' ' ')"
contains "sbom before compare" "import-sbom branches/compare" "$order"

run SBOM_FILE="$tmp/missing.json"
[ "$rc" -ne 0 ] || { echo "FAIL: missing sbom-file should fail" >&2; fail=1; }

run
[ "$rc" -ne 0 ] || { echo "FAIL: upload with neither file nor sbom-file should fail" >&2; fail=1; }

# --- branch-report: no token = no comment ---
run MODE=branch-report BRANCH_TAG="feature/x" COMMENT_TOKEN=""
not_contains "no comment without token" "api.github.test" "$log"

# --- branch-report: gate failed fails the step, after commenting ---
run MODE=branch-report BRANCH_TAG="feature/x" FAIL_ON=Critical COMMENT_TOKEN=ghtok STUB_GATE=failed
[ "$rc" -ne 0 ] || { echo "FAIL: failed gate should fail the step" >&2; fail=1; }
contains "gate error" "quality gate failed" "$out"
contains "comments before failing" "CALL POST https://api.github.test/repos/org/repo/issues/7/comments" "$log"
contains "gate output failed" "gate=failed" "$(cat "$tmp/output")"

# --- branch-report: bad fail-on rejected before any call ---
run MODE=branch-report BRANCH_TAG="feature/x" FAIL_ON=Severe
[ "$rc" -ne 0 ] || { echo "FAIL: bad fail-on should fail" >&2; fail=1; }
[ -z "$log" ] || { echo "FAIL: bad fail-on made calls: $log" >&2; fail=1; }

# --- branch-report: branch-tag required ---
run MODE=branch-report
[ "$rc" -ne 0 ] || { echo "FAIL: branch-report without branch-tag should fail" >&2; fail=1; }

# --- branch modes skip when the token is empty (fork pull requests) ---
run MODE=branch-report BRANCH_TAG="feature/x" BALAM_TOKEN=""
[ "$rc" -eq 0 ] || { echo "FAIL: empty token should skip, rc=$rc" >&2; fail=1; }
[ -z "$log" ] || { echo "FAIL: empty token made calls" >&2; fail=1; }

# --- branch-report on an older server: skipped ---
run MODE=branch-report BRANCH_TAG="feature/x" FILE="$report" SCAN_TYPE="OJO Scan" STUB_PROBE=404
[ "$rc" -eq 0 ] || { echo "FAIL: old-server report should skip, rc=$rc" >&2; fail=1; }
not_contains "old server: no import in report" "reimport-scan" "$log"
not_contains "old server: no compare" "compare" "$log"

# --- branch-cleanup ---
run MODE=branch-cleanup BRANCH_TAG="feature/x" PRODUCT_ID="0b6c6d8e-1111-4222-8333-444455556666" PRODUCT_NAME=""
[ "$rc" -eq 0 ] || { echo "FAIL: cleanup rc=$rc: $out" >&2; fail=1; }
contains "deletes branch" "CALL DELETE https://balam.example.com/api/v2/branches?product_id=0b6c6d8e-1111-4222-8333-444455556666&branch=feature%2Fx" "$log"

# --- unknown mode ---
run MODE=bogus
[ "$rc" -ne 0 ] || { echo "FAIL: unknown mode should fail" >&2; fail=1; }

if [ "$fail" -eq 0 ]; then
  echo "OK"
else
  exit 1
fi
