#!/usr/bin/env bash
# Sends a scan report to Balam. MODE (default upload):
#   upload          reimport-scan FILE; with BRANCH_TAG, as that branch
#   branch-report   upload FILE (optional) as BRANCH_TAG, compare the branch
#                   with the default branch, post/update the PR comment and
#                   fail when the gate fails
#   branch-cleanup  delete BRANCH_TAG's results (pull request closed)
set -euo pipefail

MARKER='<!-- balam-branch-report -->'

build_args() {
  args=(-sS -f -X POST "$BALAM_URL/api/v2/reimport-scan"
    -H "Authorization: Token $BALAM_TOKEN"
    --form-string "scan_type=$SCAN_TYPE"
    -F "file=@$FILE")
  # --form-string: a value starting with @ or < must not read a local file
  # (branch names come from the pull request author).
  [ -n "${PRODUCT_NAME:-}" ]      && args+=(--form-string "product_name=$PRODUCT_NAME")
  [ -n "${PRODUCT_ID:-}" ]        && args+=(--form-string "product_id=$PRODUCT_ID")
  [ -n "${ENGAGEMENT_NAME:-}" ]   && args+=(--form-string "engagement_name=$ENGAGEMENT_NAME")
  [ -n "${ENGAGEMENT_ID:-}" ]     && args+=(--form-string "engagement_id=$ENGAGEMENT_ID")
  [ -n "${PRODUCT_TYPE_NAME:-}" ] && args+=(--form-string "product_type_name=$PRODUCT_TYPE_NAME")
  [ -n "${TEST_TITLE:-}" ]        && args+=(--form-string "test_title=$TEST_TITLE")
  [ -n "${BRANCH_TAG:-}" ]        && args+=(--form-string "branch_tag=$BRANCH_TAG")
  [ -n "${COMMIT_HASH:-}" ]       && args+=(--form-string "commit_hash=$COMMIT_HASH")
  [ -n "${BUILD_ID:-}" ]          && args+=(--form-string "build_id=$BUILD_ID")
  return 0
}

die() { echo "::error::balam-upload: $*" >&2; exit 1; }

balam() { curl -sS --fail-with-body -H "Authorization: Token $BALAM_TOKEN" "$@"; }
urlenc() { jq -rn --arg v "$1" '$v|@uri'; }

# product_id=|product_name= plus branch=, for the /branches endpoints.
branch_query() {
  if [ -n "${PRODUCT_ID:-}" ]; then
    printf 'product_id=%s' "$(urlenc "$PRODUCT_ID")"
  else
    printf 'product_name=%s' "$(urlenc "$PRODUCT_NAME")"
  fi
  printf '&branch=%s' "$(urlenc "$BRANCH_TAG")"
}

# Balam with branch support answers GET /branches (no params) with 400;
# older servers answer 404 and would ignore branch_tag, importing a branch's
# results into the default branch's findings.
branch_support() {
  local code
  code="$(curl -sS -o /dev/null -w '%{http_code}' \
    -H "Authorization: Token $BALAM_TOKEN" "$BALAM_URL/api/v2/branches")" \
    || die "cannot reach $BALAM_URL"
  if [ "$code" = 404 ]; then
    echo "::warning::This Balam server does not support branch results (GET /api/v2/branches returned 404); skipping so branch '$BRANCH_TAG' is not imported into the default branch. Upgrade Balam to v0.3.2 or later."
    return 1
  fi
  return 0
}

require_product() {
  [ -n "${PRODUCT_NAME:-}" ] || [ -n "${PRODUCT_ID:-}" ] || die "product-name or product-id is required"
}

upload() {
  : "${SCAN_TYPE:?scan-type is required to upload a file}"
  build_args
  curl "${args[@]}"
  echo
}

# Prints the pull request number from PR_NUMBER or the event payload.
pr_number() {
  if [ -n "${PR_NUMBER:-}" ]; then
    echo "$PR_NUMBER"
  elif [ -n "${GITHUB_EVENT_PATH:-}" ] && [ -f "$GITHUB_EVENT_PATH" ]; then
    jq -r '.pull_request.number // empty' "$GITHUB_EVENT_PATH"
  fi
}

# Posts $1 as the pull request comment, or updates the comment an earlier run
# posted (the one starting with MARKER).
post_comment() {
  local body_file="$1" pr api resp id existing="" page=1
  [ -n "${COMMENT_TOKEN:-}" ] || return 0
  pr="$(pr_number)"
  if [ -z "$pr" ] || [ -z "${GITHUB_REPOSITORY:-}" ]; then
    echo "::notice::Not a pull request event; not posting the Balam comment"
    return 0
  fi
  api="${GITHUB_API_URL:-https://api.github.com}/repos/$GITHUB_REPOSITORY"
  forge() {
    curl -sS --fail-with-body -H "Authorization: token $COMMENT_TOKEN" \
      -H 'Accept: application/json' "$@"
  }
  # per_page for GitHub, limit for Forgejo/Gitea.
  while [ "$page" -le 30 ]; do
    resp="$(forge "$api/issues/$pr/comments?per_page=100&limit=100&page=$page")" || return 1
    [ "$(jq 'length' <<<"$resp")" -gt 0 ] || break
    id="$(jq -r --arg m "$MARKER" \
      '[.[] | select((.body // "") | startswith($m))][-1].id // empty' <<<"$resp")"
    [ -z "$id" ] || existing="$id"
    page=$((page + 1))
  done
  jq -n --rawfile body "$body_file" '{body: $body}' > "$work/body.json"
  if [ -n "$existing" ]; then
    forge -X PATCH -H 'Content-Type: application/json' --data-binary "@$work/body.json" \
      "$api/issues/comments/$existing" > /dev/null || return 1
  else
    forge -X POST -H 'Content-Type: application/json' --data-binary "@$work/body.json" \
      "$api/issues/$pr/comments" > /dev/null || return 1
  fi
}

# Secrets are not given to pull requests from forks: report nothing rather
# than fail them.
have_token() {
  if [ -z "${BALAM_TOKEN:-}" ]; then
    echo "::notice::balam-token is empty (pull request from a fork?); skipping the Balam $MODE"
    return 1
  fi
}

main_upload() {
  : "${FILE:?}" "${BALAM_URL:?}" "${BALAM_TOKEN:?}" "${SCAN_TYPE:?}"
  [ -f "$FILE" ] || { echo "balam-upload: file not found: $FILE" >&2; exit 1; }
  if [ -n "${BRANCH_TAG:-}" ]; then
    branch_support || return 0
  fi
  build_args
  curl "${args[@]}"
}

main_branch_report() {
  have_token || return 0
  : "${BALAM_URL:?}"
  [ -n "${BRANCH_TAG:-}" ] || die "branch-tag is required in branch-report mode"
  require_product
  [ -z "${FILE:-}" ] || [ -f "$FILE" ] || die "file not found: $FILE"
  case "${FAIL_ON:-}" in
    ''|Critical|High|Medium|Low|Info) ;;
    *) die "fail-on must be Critical, High, Medium, Low or Info (got '$FAIL_ON')" ;;
  esac
  branch_support || return 0

  [ -z "${FILE:-}" ] || upload

  local q gate
  q="$(branch_query)&format=markdown"
  [ -z "${FAIL_ON:-}" ] || q+="&fail_on=$FAIL_ON"
  [ "${FAIL_ON_DENIED_LICENSE:-false}" != true ] || q+="&fail_on_denied_license=true"
  balam -D "$work/headers" -o "$work/comment.md" "$BALAM_URL/api/v2/branches/compare?$q" \
    || { cat "$work/comment.md" >&2 2>/dev/null; die "branch comparison failed"; }
  gate="$(tr -d '\r' < "$work/headers" \
    | awk -F': ' 'tolower($1) == "x-balam-gate" {print $2}' | tail -n1)"

  cat "$work/comment.md"
  [ -z "${GITHUB_STEP_SUMMARY:-}" ] || cat "$work/comment.md" >> "$GITHUB_STEP_SUMMARY"
  [ -z "${GITHUB_OUTPUT:-}" ] || echo "gate=$gate" >> "$GITHUB_OUTPUT"
  post_comment "$work/comment.md" \
    || echo "::warning::Could not post the Balam comment on the pull request (does the token have pull-requests: write?)"

  if [ "$gate" = failed ]; then
    die "Balam quality gate failed for branch '$BRANCH_TAG' (fail-on: ${FAIL_ON:-none}, fail-on-denied-license: ${FAIL_ON_DENIED_LICENSE:-false})"
  fi
}

main_branch_cleanup() {
  have_token || return 0
  : "${BALAM_URL:?}"
  [ -n "${BRANCH_TAG:-}" ] || die "branch-tag is required in branch-cleanup mode"
  require_product
  branch_support || return 0
  balam -X DELETE "$BALAM_URL/api/v2/branches?$(branch_query)"
  echo
}

main() {
  MODE="${MODE:-upload}"
  BALAM_URL="${BALAM_URL:-}"
  BALAM_URL="${BALAM_URL%/}"
  work="$(mktemp -d)"
  trap 'rm -rf "$work"' EXIT
  case "$MODE" in
    upload)         main_upload ;;
    branch-report)  main_branch_report ;;
    branch-cleanup) main_branch_cleanup ;;
    *) die "mode must be upload, branch-report or branch-cleanup (got '$MODE')" ;;
  esac
}

if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
  main
fi
