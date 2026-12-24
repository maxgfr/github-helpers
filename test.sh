#!/usr/bin/env bash
# =============================================================================
# github-helpers-test — unit tests for github-helpers
# Run: github-helpers-test
# =============================================================================
set -euo pipefail

SCRIPT_DIR="$(dirname "$(readlink -f "$0")")"
if [ -f "$SCRIPT_DIR/script.sh" ]; then
  SCRIPT_PATH="$SCRIPT_DIR/script.sh"
else
  SCRIPT_PATH="$SCRIPT_DIR/github-helpers"
fi
PASS=0 FAIL=0 TOTAL=0
unset TMP_DIR E2E_FAIL E2E_ERROR

RED=$'\033[0;31m' GREEN=$'\033[0;32m' YELLOW=$'\033[1;33m'
BOLD=$'\033[1m' DIM=$'\033[2m' NC=$'\033[0m'

# ── Test helpers ─────────────────────────────────────────────────────────────

assert_eq() {
  local label="$1" expected="$2" actual="$3"
  TOTAL=$((TOTAL + 1))
  if [ "$expected" = "$actual" ]; then
    PASS=$((PASS + 1))
    echo -e "  ${GREEN}PASS${NC} $label"
  else
    FAIL=$((FAIL + 1))
    echo -e "  ${RED}FAIL${NC} $label"
    echo -e "       expected: ${BOLD}${expected}${NC}"
    echo -e "       actual:   ${BOLD}${actual}${NC}"
  fi
}

assert_match() {
  local label="$1" pattern="$2" actual="$3"
  TOTAL=$((TOTAL + 1))
  if [[ "$actual" =~ $pattern ]]; then
    PASS=$((PASS + 1))
    echo -e "  ${GREEN}PASS${NC} $label"
  else
    FAIL=$((FAIL + 1))
    echo -e "  ${RED}FAIL${NC} $label"
    echo -e "       pattern:  ${BOLD}${pattern}${NC}"
    echo -e "       actual:   ${BOLD}${actual}${NC}"
  fi
}

assert_exit_code() {
  local label="$1" expected="$2" actual="$3"
  TOTAL=$((TOTAL + 1))
  if [ "$expected" -eq "$actual" ]; then
    PASS=$((PASS + 1))
    echo -e "  ${GREEN}PASS${NC} $label"
  else
    FAIL=$((FAIL + 1))
    echo -e "  ${RED}FAIL${NC} $label"
    echo -e "       expected exit: ${BOLD}${expected}${NC}"
    echo -e "       actual exit:   ${BOLD}${actual}${NC}"
  fi
}

# Source only the functions we need (skip main execution).
# We create a wrapper that sources the script in a subshell with main() stubbed.
setup_env() {
  # Reset filter globals
  FILTER_COMMIT_BEFORE=""
  FILTER_COMMIT_AFTER=""
  FILTER_ACTIVITY_BEFORE=""
  FILTER_ACTIVITY_AFTER=""
  FILTER_ARCHIVED=""
  FILTER_MODE="any"
  FROM_FILE=""
  OUT_FILE="unstar-repos.txt"
  SAVE_LIST=false
  AUTO_YES=false
  VERBOSE=false
  DRY_RUN=false
  NO_COLOR=1
  RED='' GREEN='' YELLOW='' CYAN='' BOLD='' DIM='' NC=''
  REASONS=()
}

# Source the script up to the main call (we override main/preflight_check)
source_helpers() {
  # Each sourcing makes its own temporary directory.
  [ -z "${TMP_DIR:-}" ] || rm -rf "$TMP_DIR"
  # Override functions that would exit or require gh
  eval "$(sed '
    s/^main "\$@"$/# main "$@"/
    s/^  if ! type -P gh/  if false \&\& type -P gh/
    s/^  if ! command -v jq/  if false \&\& command -v jq/
    s/^  if ! gh auth status/  if false \&\& gh auth status/
  ' "$SCRIPT_PATH")"
}

# =============================================================================
# TEST SUITES
# =============================================================================

echo -e "${BOLD}github-helpers test suite${NC}"
echo -e "${DIM}─────────────────────────────────────────────${NC}"
echo ""

# ── 1. need_arg ──────────────────────────────────────────────────────────────
echo -e "${BOLD}1. need_arg (missing argument guard)${NC}"

source_helpers
setup_env

# need_arg with a value should succeed
output=$(need_arg "--flag" "value" 2>&1) && rc=0 || rc=$?
assert_exit_code "need_arg with value succeeds" 0 $rc

# An option is not a value: "--out --dry-run" would lose the dry run
output=$(need_arg "--out" "--dry-run" 2>&1) && rc=0 || rc=$?
assert_exit_code "need_arg refuses an option as value" 1 $rc
output=$(need_arg "--comment" "-- closing" 2>&1) && rc=0 || rc=$?
assert_exit_code "need_arg takes a text that starts with dashes" 0 $rc

# need_arg with empty value should fail
output=$(need_arg "--flag" "" 2>&1) && rc=0 || rc=$?
assert_exit_code "need_arg with empty string fails" 1 $rc
assert_match "need_arg error mentions flag name" "flag.*requires" "$output"

# need_arg with no second arg should fail
output=$(need_arg "--flag" 2>&1) && rc=0 || rc=$?
assert_exit_code "need_arg with missing arg fails" 1 $rc

echo ""

# ── 2. cmd_unstar_parse_args ─────────────────────────────────────────────────
echo -e "${BOLD}2. cmd_unstar_parse_args${NC}"

setup_env
cmd_unstar_parse_args --commit-before 2024-01-01 --archived
assert_eq "commit-before parsed" "2024-01-01T00:00:00Z" "$FILTER_COMMIT_BEFORE"
assert_eq "archived flag parsed" "true" "$FILTER_ARCHIVED"

setup_env
cmd_unstar_parse_args --activity-after 2023-06-15 --not-archived --all
assert_eq "activity-after parsed" "2023-06-15T00:00:00Z" "$FILTER_ACTIVITY_AFTER"
assert_eq "not-archived parsed" "false" "$FILTER_ARCHIVED"
assert_eq "all mode parsed" "all" "$FILTER_MODE"

setup_env
cmd_unstar_parse_args --commit-before 2024-01-01 --dry-run --out results.txt
assert_eq "dry-run parsed" "true" "$DRY_RUN"
assert_eq "custom out-file parsed" "results.txt" "$OUT_FILE"

# Missing value should fail
setup_env
output=$(cmd_unstar_parse_args --commit-before 2>&1) && rc=0 || rc=$?
assert_exit_code "missing date value fails" 1 $rc
assert_match "error mentions flag" "commit-before.*requires" "$output"

# No filters should fail
setup_env
output=$(cmd_unstar_parse_args --dry-run 2>&1) && rc=0 || rc=$?
assert_exit_code "no filters fails" 1 $rc

# --save-list flag
setup_env
cmd_unstar_parse_args --archived --save-list
assert_eq "--save-list parsed" "true" "$SAVE_LIST"

# --out implies --save-list
setup_env
cmd_unstar_parse_args --archived --out mylist.txt
assert_eq "--out sets SAVE_LIST" "true" "$SAVE_LIST"
assert_eq "--out sets OUT_FILE" "mylist.txt" "$OUT_FILE"

# default: SAVE_LIST is false
setup_env
cmd_unstar_parse_args --archived
assert_eq "SAVE_LIST defaults to false" "false" "$SAVE_LIST"

echo ""

# ── 3. cmd_unstar_matches_filters ────────────────────────────────────────────
echo -e "${BOLD}3. cmd_unstar_matches_filters (filter logic)${NC}"

# archived filter
setup_env
FILTER_ARCHIVED="true"
cmd_unstar_matches_filters "owner/repo" "2024-01-01T00:00:00Z" "true" "2024-01-01T00:00:00Z" && result=0 || result=1
assert_exit_code "archived=true matches archived repo" 0 $result
assert_eq "archived reason set" "archived" "${REASONS[0]}"

setup_env
FILTER_ARCHIVED="true"
cmd_unstar_matches_filters "owner/repo" "2024-01-01T00:00:00Z" "false" "2024-01-01T00:00:00Z" && result=0 || result=1
assert_exit_code "archived=true rejects non-archived repo" 1 $result

# not-archived filter
setup_env
FILTER_ARCHIVED="false"
cmd_unstar_matches_filters "owner/repo" "2024-01-01T00:00:00Z" "false" "2024-01-01T00:00:00Z" && result=0 || result=1
assert_exit_code "not-archived matches non-archived repo" 0 $result
assert_eq "not-archived reason set" "not archived" "${REASONS[0]}"

# commit-before filter
setup_env
FILTER_COMMIT_BEFORE="2024-01-01T00:00:00Z"
cmd_unstar_matches_filters "owner/repo" "" "false" "2023-06-15T10:00:00Z" && result=0 || result=1
assert_exit_code "commit-before matches older commit" 0 $result

setup_env
FILTER_COMMIT_BEFORE="2024-01-01T00:00:00Z"
cmd_unstar_matches_filters "owner/repo" "" "false" "2024-06-15T10:00:00Z" && result=0 || result=1
assert_exit_code "commit-before rejects newer commit" 1 $result

# commit-before with no commit date (empty repo)
setup_env
FILTER_COMMIT_BEFORE="2024-01-01T00:00:00Z"
cmd_unstar_matches_filters "owner/repo" "" "false" "" && result=0 || result=1
assert_exit_code "commit-before matches empty commit date" 0 $result
assert_eq "reason for empty commit" "commit: none" "${REASONS[0]}"

# activity-after filter
setup_env
FILTER_ACTIVITY_AFTER="2024-01-01T00:00:00Z"
cmd_unstar_matches_filters "owner/repo" "2024-06-01T00:00:00Z" "false" "" && result=0 || result=1
assert_exit_code "activity-after matches newer push" 0 $result

setup_env
FILTER_ACTIVITY_AFTER="2024-01-01T00:00:00Z"
cmd_unstar_matches_filters "owner/repo" "2023-06-01T00:00:00Z" "false" "" && result=0 || result=1
assert_exit_code "activity-after rejects older push" 1 $result

# AND mode (--all): all filters must match
setup_env
FILTER_MODE="all"
FILTER_ARCHIVED="true"
FILTER_COMMIT_BEFORE="2024-01-01T00:00:00Z"
cmd_unstar_matches_filters "owner/repo" "" "true" "2023-06-15T00:00:00Z" && result=0 || result=1
assert_exit_code "all mode: both match → pass" 0 $result

setup_env
FILTER_MODE="all"
FILTER_ARCHIVED="true"
FILTER_COMMIT_BEFORE="2024-01-01T00:00:00Z"
cmd_unstar_matches_filters "owner/repo" "" "false" "2023-06-15T00:00:00Z" && result=0 || result=1
assert_exit_code "all mode: one misses → fail" 1 $result

# OR mode (--any): any filter match is enough
setup_env
FILTER_MODE="any"
FILTER_ARCHIVED="true"
FILTER_COMMIT_BEFORE="2024-01-01T00:00:00Z"
cmd_unstar_matches_filters "owner/repo" "" "false" "2023-06-15T00:00:00Z" && result=0 || result=1
assert_exit_code "any mode: one matches → pass" 0 $result

setup_env
FILTER_MODE="any"
FILTER_ARCHIVED="true"
FILTER_COMMIT_BEFORE="2024-01-01T00:00:00Z"
cmd_unstar_matches_filters "owner/repo" "" "false" "2025-06-15T00:00:00Z" && result=0 || result=1
assert_exit_code "any mode: none match → fail" 1 $result

echo ""

# ── 4. DRY_RUN global isolation ──────────────────────────────────────────────
echo -e "${BOLD}4. DRY_RUN global default${NC}"

# Set by the script itself: setup_env would only read back its own value.
DRY_RUN=unset AUTO_YES=unset VERBOSE=unset
source_helpers
assert_eq "DRY_RUN, AUTO_YES and VERBOSE start false" "false false false" "$DRY_RUN $AUTO_YES $VERBOSE"
setup_env

echo ""

# ── 7. Date validation in parse_args ─────────────────────────────────────────
echo -e "${BOLD}7. Date validation${NC}"

setup_env
output=$(cmd_unstar_parse_args --commit-before "not-a-date" 2>&1) && rc=0 || rc=$?
assert_exit_code "invalid date format rejected" 1 $rc
assert_match "error mentions invalid date" "invalid date" "$output"

setup_env
cmd_unstar_parse_args --commit-before "2024-06-15"
assert_eq "valid date accepted" "2024-06-15T00:00:00Z" "$FILTER_COMMIT_BEFORE"

echo ""

# ── 8. --from with missing file ──────────────────────────────────────────────
echo -e "${BOLD}8. --from file validation${NC}"

setup_env
output=$(cmd_unstar_parse_args --from "/tmp/nonexistent-file-$$" 2>&1) && rc=0 || rc=$?
assert_exit_code "--from with missing file fails" 1 $rc
assert_match "error mentions file not found" "file not found" "$output"

# --from with existing file should succeed
tmpfile=$(mktemp)
echo "owner/repo" > "$tmpfile"
setup_env
cmd_unstar_parse_args --from "$tmpfile"
assert_eq "--from with existing file succeeds" "$tmpfile" "$FROM_FILE"
rm -f "$tmpfile"

echo ""

# ── 11. Shared helpers ───────────────────────────────────────────────────────
echo -e "${BOLD}11. Shared helpers${NC}"
setup_env

# cutoff_date: exact values are time-dependent, so assert shape and ordering.
assert_match "cutoff_date emits an ISO-8601 Z timestamp" \
  '^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z$' "$(cutoff_date 30 days)"
assert_match "cutoff_date accepts months" \
  '^[0-9]{4}-[0-9]{2}-[0-9]{2}T' "$(cutoff_date 6 months)"
older=$(cutoff_date 2 days); newer=$(cutoff_date 1 days)
[[ "$older" < "$newer" ]] && ord=0 || ord=1
assert_exit_code "cutoff_date output sorts lexicographically by age" 0 $ord
(cutoff_date abc days) &>/dev/null && rc=0 || rc=1
assert_exit_code "cutoff_date rejects a non-numeric count" 1 $rc
(cutoff_date 5 weeks) &>/dev/null && rc=0 || rc=1
assert_exit_code "cutoff_date rejects an unknown unit" 1 $rc

# parse_size / human_bytes
assert_eq "parse_size plain bytes"    "100"        "$(parse_size 100)"
assert_eq "parse_size 500K"           "512000"     "$(parse_size 500K)"
assert_eq "parse_size 100MB"          "104857600"  "$(parse_size 100MB)"
assert_eq "parse_size fractional GiB" "1610612736" "$(parse_size 1.5GiB)"
(parse_size 12ZB) &>/dev/null && rc=0 || rc=1
assert_exit_code "parse_size rejects an unknown unit" 1 $rc
(parse_size "") &>/dev/null && rc=0 || rc=1
assert_exit_code "parse_size rejects an empty value" 1 $rc
assert_eq "human_bytes under 1K"  "512 B"   "$(human_bytes 512)"
assert_eq "human_bytes KB"        "1.0 KB"  "$(human_bytes 1024)"
assert_eq "human_bytes GB"        "1.2 GB"  "$(human_bytes 1288490188)"
assert_eq "human_bytes on garbage" "0 B"    "$(human_bytes abc)"

# count_lines: `grep -c '.' f || echo 0` prints "0\n0" on an empty file.
empty_file=$(mktemp); : > "$empty_file"
assert_eq "count_lines on an empty file is a single 0" "0" "$(count_lines "$empty_file")"
printf 'a\n\nb\n' > "$empty_file"
assert_eq "count_lines ignores blank lines" "2" "$(count_lines "$empty_file")"
assert_eq "count_lines on a missing file is 0" "0" "$(count_lines /nonexistent-zz)"
rm -f "$empty_file"

# confirm: honours --yes and --dry-run, and defaults to no.
setup_env
AUTO_YES=false DRY_RUN=false
confirm "x" </dev/null && rc=0 || rc=1
assert_exit_code "confirm defaults to no on empty input" 1 $rc
echo y | confirm "x" && rc=0 || rc=1
assert_exit_code "confirm accepts y" 0 $rc
echo n | confirm "x" && rc=0 || rc=1
assert_exit_code "confirm rejects n" 1 $rc
AUTO_YES=true DRY_RUN=false
confirm "x" </dev/null && rc=0 || rc=1
assert_exit_code "confirm auto-proceeds under --yes" 0 $rc
AUTO_YES=false DRY_RUN=true
confirm "x" </dev/null && rc=0 || rc=1
assert_exit_code "confirm auto-proceeds under --dry-run" 0 $rc
setup_env

# render_rows
ROWS='[{"a":"x","b":1},{"a":"y","b":2}]'
assert_eq "render_rows csv header follows key order" '"a","b"' "$(render_rows csv "$ROWS" | head -1)"
assert_eq "render_rows csv row" '"y","2"' "$(render_rows csv "$ROWS" | tail -1)"
assert_eq "render_rows md header" '| a | b |' "$(render_rows md "$ROWS" | head -1)"
assert_eq "render_rows on an empty array emits nothing" "" "$(render_rows csv '[]')"
assert_eq "render_rows flattens newlines in csv" '"a b","1"' \
  "$(render_rows csv '[{"a":"a\nb","b":1}]' | tail -1)"

echo ""

# ── 12. cleanup-forks: the fail-safe classifier ─────────────────────────────
echo -e "${BOLD}12. cleanup-forks fail-safe classifier${NC}"
setup_env
CUT="2026-01-01T00:00:00Z"
OLD="2025-01-01T00:00:00Z"
NEW="2026-07-01T00:00:00Z"
verdict() { cmd_cleanup_forks_cheap_verdict "$@" | cut -f1; }

CLEANUP_FORKS_INCLUDE_ORPHANS=false
CLEANUP_FORKS_INCLUDE_ARCHIVED=false
CLEANUP_FORKS_IGNORE_POPULARITY=false

assert_eq "clean, old, unpopular fork goes to the API probe" "PROBE" \
  "$(verdict u/a p/a false false false 0 0 0 "$OLD" "$OLD" "$CUT")"
assert_eq "orphan is protected by default" "PROTECTED" \
  "$(verdict u/a '' false false false 0 0 0 "$OLD" "$OLD" "$CUT")"
assert_eq "stars protect" "PROTECTED" \
  "$(verdict u/a p/a false false false 3 0 0 "$OLD" "$OLD" "$CUT")"
assert_eq "watchers protect" "PROTECTED" \
  "$(verdict u/a p/a false false false 0 0 1 "$OLD" "$OLD" "$CUT")"
assert_eq "being forked by others protects" "PROTECTED" \
  "$(verdict u/a p/a false false false 0 2 0 "$OLD" "$OLD" "$CUT")"
assert_eq "archived is protected by default" "PROTECTED" \
  "$(verdict u/a p/a true false false 0 0 0 "$OLD" "$OLD" "$CUT")"
assert_eq "locked repo is always protected" "PROTECTED" \
  "$(verdict u/a p/a false true false 0 0 0 "$OLD" "$OLD" "$CUT")"
assert_eq "a recent push protects" "PROTECTED" \
  "$(verdict u/a p/a false false false 0 0 0 "$NEW" "$OLD" "$CUT")"
assert_eq "a recent creation protects" "PROTECTED" \
  "$(verdict u/a p/a false false false 0 0 0 "$OLD" "$NEW" "$CUT")"
assert_eq "an empty star count is unreadable, not zero" "SKIPPED" \
  "$(verdict u/a p/a false false false '' 0 0 "$OLD" "$OLD" "$CUT")"
assert_eq "a null star count is unreadable" "SKIPPED" \
  "$(verdict u/a p/a false false false null 0 0 "$OLD" "$OLD" "$CUT")"
assert_eq "missing timestamps are unreadable" "SKIPPED" \
  "$(verdict u/a p/a false false false 0 0 0 '' '' "$CUT")"
assert_eq "a malformed record is skipped" "SKIPPED" \
  "$(verdict '' p/a false false false 0 0 0 "$OLD" "$OLD" "$CUT")"

CLEANUP_FORKS_INCLUDE_ORPHANS=true
assert_eq "--include-orphans lets an orphan reach the probe" "PROBE" \
  "$(verdict u/a '' false false false 0 0 0 "$OLD" "$OLD" "$CUT")"
CLEANUP_FORKS_INCLUDE_ORPHANS=false
CLEANUP_FORKS_IGNORE_POPULARITY=true
assert_eq "--ignore-popularity drops the star guard" "PROBE" \
  "$(verdict u/a p/a false false false 99 9 9 "$OLD" "$OLD" "$CUT")"
CLEANUP_FORKS_IGNORE_POPULARITY=false

# THE invariant: this function must never be able to authorise a deletion.
bad=0
for par in "" "p/a"; do for arch in true false; do for lock in true false; do
  for st in "" null -1 0 5 abc; do for pu in "" "$OLD" "$NEW"; do
    for orph in true false; do
      CLEANUP_FORKS_INCLUDE_ORPHANS=$orph
      [ "$(verdict u/a "$par" "$arch" "$lock" false "$st" 0 0 "$pu" '' "$CUT")" = "DELETABLE" ] \
        && bad=$((bad + 1))
    done
  done; done; done; done; done
assert_eq "cheap_verdict never emits DELETABLE (288 degenerate inputs)" "0" "$bad"
CLEANUP_FORKS_INCLUDE_ORPHANS=false

echo ""

# ── 13. Pure parsers ─────────────────────────────────────────────────────────
echo -e "${BOLD}13. Pure parsers${NC}"
setup_env
assert_eq "semver patch bump"                "patch"   "$(cmd_bulk_merge_bump_kind 'Bump lodash from 4.17.20 to 4.17.21')"
assert_eq "semver minor bump"                "minor"   "$(cmd_bulk_merge_bump_kind 'Bump actions/checkout from 3.1.0 to 3.2.0')"
assert_eq "semver major bump"                "major"   "$(cmd_bulk_merge_bump_kind 'Bump express from 4.18.2 to 5.0.0')"
assert_eq "semver bare major tags"           "major"   "$(cmd_bulk_merge_bump_kind 'bump actions/setup-node from 4 to 7')"
assert_eq "semver partial versions"          "minor"   "$(cmd_bulk_merge_bump_kind 'bump actions/checkout from 4 to 4.1')"
assert_eq "semver prerelease suffix"         "patch"   "$(cmd_bulk_merge_bump_kind 'Bump @types/node from 20.1.0-beta.1 to 20.1.1')"
assert_eq "semver grouped update is unknown" "unknown" "$(cmd_bulk_merge_bump_kind 'Bump the npm group with 3 updates')"
assert_eq "semver unrelated title"           "unknown" "$(cmd_bulk_merge_bump_kind 'Update README')"

# The batch query builder must omit compare() for orphans and pass names as
# GraphQL variables rather than interpolating them into the query text.
cmd_cleanup_forks_build_batch_query $'u/a\x1fp/a\x1fmain\x1fmain' $'u/b\x1f\x1f\x1fmain'
assert_eq "batch query has one alias per fork" "2" "$(printf '%s' "$CF_QUERY" | grep -c 'repository(owner:')"
assert_eq "batch query omits compare for the orphan" "1" "$(printf '%s' "$CF_QUERY" | grep -c 'compare(headRef:')"
assert_eq "repo names travel as GraphQL variables" "-f o0=u -f n0=a -f h0=p:main -f o1=u -f n1=b" "${CF_GQL_ARGS[*]}"
assert_match "batch meta records the parent per alias" '"f1":\{"nwo":"u/b","parent":""' "$CF_BATCH_META"

echo ""

# ── 14. inbox: classifier, --since, state ────────────────────────────────────
echo -e "${BOLD}14. inbox classifier, --since and state${NC}"
setup_env
inbox_reset() {
  INBOX_TARGET="" INBOX_REPO="" INBOX_TYPE="all" INBOX_SINCE="" INBOX_SINCE_TS=""
  INBOX_NO_SAVE=false INBOX_ARCHIVED=false INBOX_INCLUDE_FORKS=false
  INBOX_INCLUDE_BOTS=false INBOX_INCLUDE_MINE=false INBOX_LABEL=""
  INBOX_MAX=15 INBOX_LIMIT=1000 INBOX_FORMAT="text" INBOX_OUTPUT="" INBOX_OPEN=0
  INBOX_ORGS=() INBOX_EXCLUDE=() INBOX_ONLY=() INBOX_ALL=false
}
SINCE="2026-09-01T00:00:00Z"
OLDC="2026-06-01T00:00:00Z"   # created before the window
NEWC="2026-09-10T00:00:00Z"   # created inside it
# node <typename> <login> <author typename> <association> <created> <updated> [extra json]
node() {
  local extra="${7:-}"
  jq -nc --arg t "$1" --arg l "$2" --arg at "$3" --arg as "$4" --arg c "$5" --arg u "$6" --argjson x "${extra:-null}" '
    { __typename: $t, number: 1, title: "t", url: "https://x/\($l)/\($c)",
      createdAt: $c, updatedAt: $u, authorAssociation: $as,
      repository: {nameWithOwner: "me/r", isFork: false, isArchived: false},
      author: {login: $l, __typename: $at},
      labels: {nodes: []}, assignees: {totalCount: 0},
      comments: {totalCount: 0, nodes: []} }
    + (if $t == "PullRequest" then
        {isDraft: false, mergeable: "MERGEABLE", reviewDecision: null,
         reviews: {totalCount: 0, nodes: []},
         commits: {nodes: [{commit: {statusCheckRollup: {state: "SUCCESS"}}}]}}
       else {} end)
    + $x'
}
tags() { printf '[%s]' "$1" | cmd_inbox_classify me "$SINCE" | jq -r '.[0].tags | join(",")'; }
section() { printf '[%s]' "$1" | cmd_inbox_classify me "$SINCE" | jq -r '.[0].section // "none"'; }
inbox_reset

assert_match "bot detected by __typename" '(^|,)bot(,|$)' \
  "$(tags "$(node PullRequest renovate-x Bot NONE "$OLDC" "$OLDC")")"
assert_match "bot detected by [bot] suffix" '(^|,)bot(,|$)' \
  "$(tags "$(node Issue foo[bot] User NONE "$OLDC" "$OLDC")")"
assert_match "bot detected by the known list" '(^|,)bot(,|$)' \
  "$(tags "$(node Issue dependabot User NONE "$OLDC" "$OLDC")")"
INBOX_EXCLUDE=(SomeBotty)
assert_match "bot detected by --exclude-author, case-insensitively" '(^|,)bot(,|$)' \
  "$(tags "$(node Issue somebotty User NONE "$OLDC" "$OLDC")")"
INBOX_EXCLUDE=()
bot_free=$(tags "$(node Issue alice User NONE "$OLDC" "$OLDC")" | tr ',' '\n' | grep -cx bot || true)
assert_eq "a human author carries no bot tag" "0" "$bot_free"
assert_match "my own item is tagged mine" '(^|,)mine(,|$)' \
  "$(tags "$(node Issue me User OWNER "$OLDC" "$OLDC")")"

assert_eq "external issue with no reply is awaiting" "awaiting" \
  "$(section "$(node Issue alice User NONE "$OLDC" "$OLDC")")"
assert_eq "collaborator reply clears awaiting" "none" \
  "$(section "$(node Issue alice User NONE "$OLDC" "$OLDC" \
    '{"labels":{"nodes":[{"name":"bug"}]},"comments":{"totalCount":1,"nodes":[{"author":{"login":"bob","__typename":"User"},"authorAssociation":"COLLABORATOR","createdAt":"2026-06-02T00:00:00Z"}]}}')")"
assert_eq "my own reply clears awaiting" "none" \
  "$(section "$(node Issue alice User NONE "$OLDC" "$OLDC" \
    '{"labels":{"nodes":[{"name":"bug"}]},"comments":{"totalCount":1,"nodes":[{"author":{"login":"me","__typename":"User"},"authorAssociation":"NONE","createdAt":"2026-06-02T00:00:00Z"}]}}')")"
assert_eq "external follow-up after my reply is awaiting" "awaiting" \
  "$(section "$(node Issue alice User NONE "$OLDC" "$OLDC" \
    '{"labels":{"nodes":[{"name":"bug"}]},"comments":{"totalCount":2,"nodes":[{"author":{"login":"me","__typename":"User"},"authorAssociation":"OWNER","createdAt":"2026-06-02T00:00:00Z"},{"author":{"login":"alice","__typename":"User"},"authorAssociation":"NONE","createdAt":"2026-06-03T00:00:00Z"}]}}')")"
assert_eq "a trailing bot comment does not hide the human one" "awaiting" \
  "$(section "$(node Issue alice User NONE "$OLDC" "$OLDC" \
    '{"labels":{"nodes":[{"name":"bug"}]},"comments":{"totalCount":2,"nodes":[{"author":{"login":"alice","__typename":"User"},"authorAssociation":"NONE","createdAt":"2026-06-02T00:00:00Z"},{"author":{"login":"codecov","__typename":"Bot"},"authorAssociation":"NONE","createdAt":"2026-06-03T00:00:00Z"}]}}')")"
assert_eq "member-opened issue is not awaiting" "none" \
  "$(section "$(node Issue bob User MEMBER "$OLDC" "$OLDC" '{"labels":{"nodes":[{"name":"bug"}]}}')")"

# PRs opened by a collaborator so that "awaiting" does not mask "review".
assert_eq "green, mergeable, unreviewed PR is review-ready" "review" \
  "$(section "$(node PullRequest bob User COLLABORATOR "$OLDC" "$OLDC")")"
assert_eq "a PR without CI is review-ready" "review" \
  "$(section "$(node PullRequest bob User COLLABORATOR "$OLDC" "$OLDC" '{"commits":{"nodes":[{"commit":{"statusCheckRollup":null}}]}}')")"
assert_eq "a draft PR is not review-ready" "none" \
  "$(section "$(node PullRequest bob User COLLABORATOR "$OLDC" "$OLDC" '{"isDraft":true}')")"
assert_eq "a conflicting PR is not review-ready" "none" \
  "$(section "$(node PullRequest bob User COLLABORATOR "$OLDC" "$OLDC" '{"mergeable":"CONFLICTING"}')")"
assert_eq "a red PR is not review-ready" "none" \
  "$(section "$(node PullRequest bob User COLLABORATOR "$OLDC" "$OLDC" '{"commits":{"nodes":[{"commit":{"statusCheckRollup":{"state":"FAILURE"}}}]}}')")"
assert_match "a red PR is tagged ci-failing" '(^|,)ci-failing(,|$)' \
  "$(tags "$(node PullRequest bob User COLLABORATOR "$OLDC" "$OLDC" '{"commits":{"nodes":[{"commit":{"statusCheckRollup":{"state":"FAILURE"}}}]}}')")"
assert_eq "a PR I already reviewed is not review-ready" "none" \
  "$(section "$(node PullRequest bob User COLLABORATOR "$OLDC" "$OLDC" '{"reviews":{"totalCount":1,"nodes":[{"submittedAt":"2026-06-05T00:00:00Z"}]}}')")"
assert_eq "my review answers an external PR with no comments" "none" \
  "$(section "$(node PullRequest alice User NONE "$OLDC" "$OLDC" '{"reviews":{"totalCount":1,"nodes":[{"submittedAt":"2026-06-05T00:00:00Z"}]}}')")"

assert_eq "unlabelled, unassigned collaborator issue is untriaged" "untriaged" \
  "$(section "$(node Issue bob User COLLABORATOR "$OLDC" "$OLDC")")"
assert_eq "an assigned issue is triaged" "none" \
  "$(section "$(node Issue bob User COLLABORATOR "$OLDC" "$OLDC" '{"assignees":{"totalCount":1}}')")"

assert_eq "created inside the window is new" "new" \
  "$(section "$(node Issue bob User COLLABORATOR "$NEWC" "$NEWC" '{"labels":{"nodes":[{"name":"bug"}]}}')")"
assert_eq "updated inside the window is updated" "updated" \
  "$(section "$(node Issue bob User COLLABORATOR "$OLDC" "$NEWC" '{"labels":{"nodes":[{"name":"bug"}]}}')")"
new_and_upd=$(tags "$(node Issue bob User COLLABORATOR "$NEWC" "$NEWC")" | tr ',' '\n' | grep -cx updated || true)
assert_eq "new items are not also tagged updated" "0" "$new_and_upd"

# Selection: bots and my own items are hidden unless asked for.
MIX="[$(node Issue alice User NONE "$OLDC" "$OLDC"),$(node PullRequest dependabot Bot NONE "$OLDC" "$OLDC"),$(node Issue me User OWNER "$NEWC" "$NEWC")]"
sel() { printf '%s' "$MIX" | cmd_inbox_classify me "$SINCE" | cmd_inbox_select | jq -r 'map(.author) | join(",")'; }
assert_eq "select hides bots and my own items" "alice" "$(sel)"
INBOX_INCLUDE_BOTS=true INBOX_INCLUDE_MINE=true
assert_eq "--include-bots/--include-mine bring them back" "3" "$(printf '%s' "$MIX" | cmd_inbox_classify me "$SINCE" | cmd_inbox_select | jq length)"
INBOX_INCLUDE_BOTS=false INBOX_INCLUDE_MINE=false
INBOX_ONLY=(review)
assert_eq "--only drops the other sections" "0" "$(printf '%s' "$MIX" | cmd_inbox_classify me "$SINCE" | cmd_inbox_select | jq length)"
INBOX_ONLY=()

# --all: items matching no section are listed last, as "other".
QUIET="[$(node Issue bob User COLLABORATOR "$OLDC" "$OLDC" '{"labels":{"nodes":[{"name":"bug"}]}}'),$(node Issue alice User NONE "$OLDC" "$OLDC")]"
assert_eq "a quiet, triaged item is hidden by default" "1" \
  "$(printf '%s' "$QUIET" | cmd_inbox_classify me "$SINCE" | cmd_inbox_select | jq length)"
INBOX_ALL=true
assert_eq "--all lists it last, in an other section" "awaiting,other" \
  "$(printf '%s' "$QUIET" | cmd_inbox_classify me "$SINCE" | cmd_inbox_select | jq -r 'map(.section) | join(",")')"
assert_eq "--all still hides bots and my own items" "alice" "$(sel)"
INBOX_ALL=false

# Server-side bot exclusion: apps are spelt app/NAME in search.
INBOX_EXCLUDE=("ci-helper[bot]" "some-user")
excl=$(cmd_inbox_bot_exclusions)
assert_match "known bots are excluded as apps" '(^| )-author:app/dependabot( |$)' "$excl"
assert_match "an --exclude-author [bot] login becomes app/NAME" '(^| )-author:app/ci-helper( |$)' "$excl"
assert_match "a plain --exclude-author login is excluded as-is" '(^| )-author:some-user$' "$excl"
INBOX_EXCLUDE=()

# --since parsing
inbox_reset
cmd_inbox_parse_args --since 2026-01-02
assert_eq "--since DATE becomes midnight UTC" "2026-01-02T00:00:00Z" "$INBOX_SINCE_TS"
inbox_reset
cmd_inbox_parse_args --since 7
assert_match "--since N goes through cutoff_date" '^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9:]{8}Z$' "$INBOX_SINCE_TS"
inbox_reset
(cmd_inbox_parse_args --since abc) &>/dev/null && rc=0 || rc=1
assert_exit_code "--since rejects garbage" 1 $rc
(cmd_inbox_parse_args --since 2026-13-45x) &>/dev/null && rc=0 || rc=1
assert_exit_code "--since rejects a malformed date" 1 $rc
(cmd_inbox_parse_args --type foo) &>/dev/null && rc=0 || rc=1
assert_exit_code "--type rejects an unknown kind" 1 $rc
(cmd_inbox_parse_args --only nope) &>/dev/null && rc=0 || rc=1
assert_exit_code "--only rejects an unknown section" 1 $rc
(cmd_inbox_parse_args --repo nope) &>/dev/null && rc=0 || rc=1
assert_exit_code "--repo requires OWNER/NAME" 1 $rc
(cmd_inbox_parse_args --open x) &>/dev/null && rc=0 || rc=1
assert_exit_code "--open requires a whole number" 1 $rc

# State key is independent of --org order; state round-trips.
inbox_reset
INBOX_OWNERS=("user:me" "org:b" "org:a")
k1=$(cmd_inbox_state_key)
INBOX_OWNERS=("org:a" "user:me" "org:b")
k2=$(cmd_inbox_state_key)
assert_eq "state key is stable across --org order" "$k1" "$k2"
INBOX_TYPE="pr"
[ "$(cmd_inbox_state_key)" != "$k1" ] && rc=0 || rc=1
assert_exit_code "state key changes with --type" 0 $rc
INBOX_TYPE="all"

state_dir=$(mktemp -d)
XDG_STATE_HOME="$state_dir"
assert_eq "state read on a fresh install is empty" "" "$(cmd_inbox_state_read "$k1")"
cmd_inbox_state_write "$k1" "2026-09-01T10:00:00Z"
cmd_inbox_state_write "other" "2026-01-01T00:00:00Z"
assert_eq "state round-trips" "2026-09-01T10:00:00Z" "$(cmd_inbox_state_read "$k1")"
assert_eq "scopes do not overwrite each other" "2026-01-01T00:00:00Z" "$(cmd_inbox_state_read other)"
printf 'not json' > "${state_dir}/github-helpers/inbox.json"
assert_eq "a corrupt state file reads as empty" "" "$(cmd_inbox_state_read "$k1")"
rm -rf "$state_dir"
unset XDG_STATE_HOME

echo ""

# ── 15. branches: classifier, selection, --from round trip ──────────────────
echo -e "${BOLD}15. branches classifier and cleanup-branches review loop${NC}"
setup_env
BOLDD="2026-01-01T00:00:00Z"   # older than the stale cutoff below
BNEW="2026-09-20T00:00:00Z"
BCUT="2026-06-01T00:00:00Z"
# bref <name> <sha> <date> <compare.aheadBy> <compare.behindBy> [extra json]
# compare() runs FROM the branch: behindBy is the branch's own commits.
bref() {
  local extra="${6:-}"
  jq -nc --arg n "$1" --arg s "$2" --arg d "$3" --argjson a "$4" --argjson b "$5" --argjson x "${extra:-null}" '
    { name: $n, branchProtectionRule: null,
      target: {oid: $s, committedDate: $d, author: {user: {login: "me"}}},
      compare: {aheadBy: $a, behindBy: $b},
      associatedPullRequests: {nodes: []} } + $x'
}
# brepo <refs-json-array> [open-prs-json-array]
brepo() {
  jq -nc --argjson refs "$1" --argjson prs "${2:-[]}" '
    { nameWithOwner: "me/r", default: "main",
      pullRequests: {totalCount: ($prs | length), nodes: $prs},
      refs: {totalCount: ($refs | length), nodes: $refs} }'
}
MAIN=$(bref main m0 "$BNEW" 0 0)
# bclass <refs-json-array> [prs] [cutoff] -> "verdict" of the first non-default branch
bclass() { printf '[%s]' "$(brepo "$1" "${2:-[]}")" | cmd_branches_classify "${3:-}" | jq -r '.[0].verdict'; }
bfield() { printf '[%s]' "$(brepo "$1" "${2:-[]}")" | cmd_branches_classify "${4:-}" | jq -r ".[0].$3"; }
MERGED_PR='{"associatedPullRequests":{"nodes":[{"number":7,"url":"u7","state":"MERGED","headRefOid":"s1"}]}}'
CLOSED_PR='{"associatedPullRequests":{"nodes":[{"number":8,"url":"u8","state":"CLOSED","headRefOid":"s1"}]}}'

one=$(printf '[%s]' "$(brepo "[$MAIN,$(bref feat s1 "$BNEW" 12 3)]")" | cmd_branches_classify "")
assert_eq "the default branch is not listed" "1" "$(printf '%s' "$one" | jq length)"
assert_eq "ahead is compare.behindBy (inverted)" "3" "$(printf '%s' "$one" | jq '.[0].ahead')"
assert_eq "behind is compare.aheadBy (inverted)" "12" "$(printf '%s' "$one" | jq '.[0].behind')"
assert_eq "rows carry the default branch" "main" "$(printf '%s' "$one" | jq -r '.[0].default_branch')"
assert_eq "a branch with its own commits is ACTIVE" "ACTIVE" "$(printf '%s' "$one" | jq -r '.[0].verdict')"

assert_eq "0 ahead is MERGED" "MERGED" "$(bclass "[$(bref old s1 "$BOLDD" 40 0)]")"
assert_eq "a protection rule wins over everything" "PROTECTED" \
  "$(bclass "[$(bref rel s1 "$BOLDD" 40 0 '{"branchProtectionRule":{"pattern":"rel*"}}')]")"
assert_eq "head of an open PR is OPEN_PR" "OPEN_PR" \
  "$(bclass "[$(bref feat s1 "$BOLDD" 4 0)]" '[{"number":3,"url":"u3","headRefName":"feat","baseRefName":"main","headRepository":{"nameWithOwner":"me/r"}}]')"
assert_eq "base of an open PR is OPEN_PR, even at 0 ahead" "OPEN_PR" \
  "$(bclass "[$(bref stack s1 "$BOLDD" 4 0)]" '[{"number":4,"url":"u4","headRefName":"other","baseRefName":"stack","headRepository":{"nameWithOwner":"me/r"}}]')"
assert_eq "OPEN_PR reports the open PR" "#4 open" \
  "$(printf '[%s]' "$(brepo "[$(bref stack s1 "$BOLDD" 4 0)]" '[{"number":4,"url":"u4","headRefName":"other","baseRefName":"stack","headRepository":{"nameWithOwner":"me/r"}}]')" \
     | cmd_branches_classify "" | jq -r '"#\(.[0].pr) \(.[0].pr_state)"')"
assert_eq "a fork PR with the same head name does not protect" "MERGED" \
  "$(bclass "[$(bref feat s1 "$BOLDD" 4 0)]" '[{"number":5,"url":"u5","headRefName":"feat","baseRefName":"main","headRepository":{"nameWithOwner":"someone/r"}}]')"
assert_eq "a null comparison is UNKNOWN" "UNKNOWN" \
  "$(bclass "[$(bref odd s1 "$BOLDD" 0 0 '{"compare":null}')]")"
assert_eq "a missing commit is UNKNOWN" "UNKNOWN" \
  "$(bclass "[$(bref odd s1 "$BOLDD" 0 0 '{"target":null}')]")"
assert_eq "more open PRs than listed makes every branch UNKNOWN" "UNKNOWN" \
  "$(printf '[%s]' "$(brepo "[$(bref old s1 "$BOLDD" 40 0)]" | jq -c '.pullRequests.totalCount = 101')" | cmd_branches_classify "" | jq -r '.[0].verdict')"
assert_eq "unreadable open PRs make every branch UNKNOWN" "UNKNOWN" \
  "$(printf '[%s]' "$(brepo "[$(bref old s1 "$BOLDD" 40 0)]" | jq -c '.pullRequests = null')" | cmd_branches_classify "" | jq -r '.[0].verdict')"
assert_eq "merged PR, branch unchanged: PR_MERGED (squash)" "PR_MERGED" \
  "$(bclass "[$(bref sq s1 "$BNEW" 8 5 "$MERGED_PR")]")"
assert_eq "merged PR, commits pushed since: ACTIVE" "ACTIVE" \
  "$(bclass "[$(bref sq s2 "$BNEW" 8 5 "$MERGED_PR")]")"
assert_eq "closed PR, branch unchanged: PR_CLOSED" "PR_CLOSED" \
  "$(bclass "[$(bref cl s1 "$BNEW" 8 5 "$CLOSED_PR")]")"
assert_eq "closed PR, commits pushed since: ACTIVE" "ACTIVE" \
  "$(bclass "[$(bref cl s9 "$BNEW" 8 5 "$CLOSED_PR")]")"
assert_eq "an old branch is ACTIVE without a cutoff" "ACTIVE" "$(bclass "[$(bref st s1 "$BOLDD" 8 5)]")"
assert_eq "an old branch is STALE with a cutoff" "STALE" "$(bclass "[$(bref st s1 "$BOLDD" 8 5)]" '[]' "$BCUT")"
assert_eq "a recent branch is not STALE" "ACTIVE" "$(bclass "[$(bref st s1 "$BNEW" 8 5)]" '[]' "$BCUT")"
assert_eq "an open PR beats STALE" "OPEN_PR" \
  "$(bclass "[$(bref st s1 "$BOLDD" 8 5)]" '[{"number":3,"url":"u3","headRefName":"st","baseRefName":"main","headRepository":{"nameWithOwner":"me/r"}}]' "$BCUT")"
assert_eq "MERGED beats STALE" "MERGED" "$(bclass "[$(bref st s1 "$BOLDD" 8 0)]" '[]' "$BCUT")"
assert_eq "PR_MERGED rows carry the PR" "7 merged" \
  "$(printf '[%s]' "$(brepo "[$(bref sq s1 "$BNEW" 8 5 "$MERGED_PR")]")" | cmd_branches_classify "" | jq -r '"\(.[0].pr) \(.[0].pr_state)"')"

# THE invariant: nothing unresolved or in use can be classified as deletable.
bad=0
for extra in '{"compare":null}' '{"target":null}' '{"branchProtectionRule":{"pattern":"*"}}'; do
  for ap in '{}' "$MERGED_PR" "$CLOSED_PR"; do
    x=$(jq -nc --argjson a "$extra" --argjson b "$ap" '$b + $a')
    v=$(bclass "[$(bref b s1 "$BOLDD" 3 0 "$x")]" '[]' "$BCUT")
    case "$v" in MERGED|PR_MERGED|PR_CLOSED|STALE) bad=$((bad + 1)) ;; esac
  done
done
assert_eq "unresolved or protected branches are never deletable (9 cases)" "0" "$bad"

# Selection
assert_eq "default deletable set" "MERGED PR_MERGED PR_CLOSED" "$(cmd_branches_deletable_set false '')"
assert_eq "--strict keeps MERGED only" "MERGED" "$(cmd_branches_deletable_set true '')"
assert_eq "--stale-days adds STALE" "MERGED PR_MERGED PR_CLOSED STALE" "$(cmd_branches_deletable_set false 90)"
assert_eq "--strict --stale-days" "MERGED STALE" "$(cmd_branches_deletable_set true 90)"
SEL='[{"branch":"a","verdict":"MERGED"},{"branch":"b","verdict":"ACTIVE"},{"branch":"c","verdict":"PR_CLOSED"},{"branch":"release/1","verdict":"MERGED"}]'
assert_eq "select keeps the set's verdicts" "a,c,release/1" \
  "$(printf '%s' "$SEL" | cmd_branches_select "MERGED PR_CLOSED" | jq -r 'map(.branch) | join(",")')"
assert_eq "--exclude drops matching branches" "a,b,c" \
  "$(printf '%s' "$SEL" | cmd_branches_filter_exclude '^release/' | jq -r 'map(.branch) | join(",")')"
assert_eq "an empty --exclude keeps everything" "4" "$(printf '%s' "$SEL" | cmd_branches_filter_exclude '' | jq length)"
assert_eq "sort groups by repo, newest commit first" "x/a:new,x/a:old,x/b:mid" \
  "$(printf '%s' '[{"repo":"x/b","branch":"mid","last_commit":"2026-02-01"},{"repo":"x/a","branch":"old","last_commit":"2026-01-01"},{"repo":"x/a","branch":"new","last_commit":"2026-03-01"}]' \
     | cmd_branches_sort | jq -r 'map("\(.repo):\(.branch)") | join(",")')"

# Ref path encoding
assert_eq "ref path keeps slashes" "feat/foo" "$(cmd_branches_ref_path feat/foo)"
assert_eq "ref path encodes # and spaces" "feat/a%23b/c%20d" "$(cmd_branches_ref_path 'feat/a#b/c d')"

# Batch query: one alias per repo, names as variables, default branch as $h
cmd_branches_build_batch_query $'me/a\tmain' $'org/b\tdevelop'
assert_eq "branches batch has one alias per repo" "2" "$(printf '%s' "$BR_QUERY" | grep -c 'repository(owner:')"
assert_eq "branches batch passes names as variables" \
  "-f o0=me -f n0=a -f h0=main -f o1=org -f n1=b -f h1=develop" "${BR_GQL_ARGS[*]}"
assert_match "branches batch meta keeps the default branch" '"r1":\{"nwo":"org/b","default":"develop"\}' "$BR_BATCH_META"

# --from round trip: list -> re-verify
ROWS=$(jq -nc '[
  {repo:"me/r", branch:"feat/a#1", sha:"s1", verdict:"MERGED", reason:"no commit ahead of main"},
  {repo:"me/r", branch:"moved", sha:"s2-new", verdict:"MERGED", reason:"no commit ahead of main"},
  {repo:"me/r", branch:"reopened", sha:"s3", verdict:"OPEN_PR", reason:"head of open PR #9"}]')
list_file=$(mktemp)
{
  echo "# comment line"
  printf '%s' "$ROWS" | jq -c '[.[0], (.[1] | .sha = "s2-old"), (.[2] | .verdict = "MERGED")]' | cmd_cleanup_branches_to_tsv
  printf 'me/r\tgone\ts4\tMERGED\tx\r\n'
} > "$list_file"
assert_eq "list file is one TSV line per branch" "me/r	feat/a#1	s1	MERGED	no commit ahead of main" "$(sed -n 2p "$list_file")"
checked=$(printf '%s' "$ROWS" | cmd_cleanup_branches_reverify "$list_file" "MERGED PR_MERGED PR_CLOSED")
assert_eq "an unchanged branch is kept (# in its name is not a comment)" "feat/a#1" "$(printf '%s' "$checked" | jq -r '.keep | map(.branch) | join(",")')"
assert_eq "a branch whose SHA moved is skipped" "changed since the dry run" \
  "$(printf '%s' "$checked" | jq -r '.skip[] | select(.[0] == "me/r:moved") | .[1]')"
assert_match "a branch that got an open PR is skipped" '^was MERGED, now OPEN_PR' \
  "$(printf '%s' "$checked" | jq -r '.skip[] | select(.[0] == "me/r:reopened") | .[1]')"
assert_match "a branch that disappeared is skipped (CRLF tolerated)" 'gone' \
  "$(printf '%s' "$checked" | jq -r '.skip[] | select(.[0] == "me/r:gone") | .[1]')"
assert_eq "re-verify skips exactly the three changed branches" "3" "$(printf '%s' "$checked" | jq '.skip | length')"
rm -f "$list_file"

# Parsers
br_reset() {
  BRANCHES_TARGET="" BRANCHES_TARGET_FLAG="" BRANCHES_REPO="" BRANCHES_STALE_DAYS=""
  BRANCHES_EXCLUDE="" BRANCHES_LIMIT=1000 BRANCHES_FORMAT="text" BRANCHES_OUTPUT=""
  CLEANUP_BRANCHES_TARGET="" CLEANUP_BRANCHES_REPO="" CLEANUP_BRANCHES_STALE_DAYS=""
  CLEANUP_BRANCHES_EXCLUDE="" CLEANUP_BRANCHES_STRICT=false CLEANUP_BRANCHES_FROM=""
  CLEANUP_BRANCHES_OUT="cleanup-branches.txt" CLEANUP_BRANCHES_LIMIT=1000
}
br_reset
cmd_branches_parse_args --org acme --stale-days 30 --format json
assert_eq "branches --org sets the target" "acme --org" "${BRANCHES_TARGET} ${BRANCHES_TARGET_FLAG}"
assert_eq "branches --stale-days parsed" "30" "$BRANCHES_STALE_DAYS"
br_reset
(cmd_branches_parse_args --stale-days abc) &>/dev/null && rc=0 || rc=1
assert_exit_code "branches --stale-days rejects garbage" 1 $rc
(cmd_branches_parse_args --stale-days 0) &>/dev/null && rc=0 || rc=1
assert_exit_code "branches --stale-days rejects 0" 1 $rc
(cmd_branches_parse_args --format nope) &>/dev/null && rc=0 || rc=1
assert_exit_code "branches --format rejects an unknown format" 1 $rc
(cmd_branches_parse_args --repo nope) &>/dev/null && rc=0 || rc=1
assert_exit_code "branches --repo requires OWNER/NAME" 1 $rc
(cmd_branches_parse_args --exclude '([') &>/dev/null && rc=0 || rc=1
assert_exit_code "branches --exclude rejects an invalid regex" 1 $rc
(cmd_branches_parse_args --limit 0) &>/dev/null && rc=0 || rc=1
assert_exit_code "branches --limit rejects 0" 1 $rc
br_reset
cmd_cleanup_branches_parse_args --strict --stale-days 90 --merged --out x.txt
assert_eq "cleanup-branches --strict/--stale-days/--out parsed" "true 90 x.txt" \
  "${CLEANUP_BRANCHES_STRICT} ${CLEANUP_BRANCHES_STALE_DAYS} ${CLEANUP_BRANCHES_OUT}"
br_reset
(cmd_cleanup_branches_parse_args --stale-days abc) &>/dev/null && rc=0 || rc=1
assert_exit_code "cleanup-branches --stale-days rejects garbage" 1 $rc
(cmd_cleanup_branches_parse_args --from "/tmp/nonexistent-branches-$$") &>/dev/null && rc=0 || rc=1
assert_exit_code "cleanup-branches --from rejects a missing file" 1 $rc
(cmd_cleanup_branches_parse_args --repo nope) &>/dev/null && rc=0 || rc=1
assert_exit_code "cleanup-branches --repo requires OWNER/NAME" 1 $rc
br_reset
setup_env

# print_skips counts from the log: skip_note inside $(…) loses its increment.
skip_init
_=$(skip_note "a/b" "lost in a subshell")
print_skips 2>/dev/null
assert_eq "print_skips resyncs the count from the log" "1" "$SKIP_COUNT"
SKIP_LOG="" SKIP_COUNT=0

# ── 16. packages: classifier, filters, list round trip ──────────────────────
echo ""
echo -e "${BOLD}16. packages classifier and --from list${NC}"
# pkg <name> <type> <repo-name-or-empty> <visibility> <updated_at>
pkg() {
  jq -nc --arg n "$1" --arg t "$2" --arg r "$3" --arg v "$4" --arg u "$5" '
    { name: $n, package_type: $t, visibility: $v, updated_at: $u, html_url: "u",
      repository: (if $r == "" then null else {name: $r, full_name: "me/\($r)"} end) }'
}
PKGS="[$(pkg phone-torrent container swarmdeck public 2026-10-04T00:00:00Z),$(pkg swarmdeck container swarmdeck public 2026-10-04T00:00:00Z),$(pkg swarmdeck-lite container swarmdeck public 2026-10-04T00:00:00Z),$(pkg swarmdeck/server container swarmdeck private 2026-01-01T00:00:00Z),$(pkg lonely npm '' public 2025-01-01T00:00:00Z),$(pkg '@me/Tool' npm tool public 2026-02-01T00:00:00Z)]"
pstatus() { printf '%s' "$PKGS" | cmd_packages_classify | jq -r --arg n "$1" '.[] | select(.name == $n) | .status'; }
assert_eq "a package left under a repository's old name is a mismatch" "mismatch" "$(pstatus phone-torrent)"
assert_eq "a package named as its repository is ok" "ok" "$(pstatus swarmdeck)"
assert_eq "a variant holding the repository's name is ok" "ok" "$(pstatus swarmdeck-lite)"
assert_eq "a container under the repository's name is ok" "ok" "$(pstatus swarmdeck/server)"
assert_eq "no repository is orphaned" "orphaned" "$(pstatus lonely)"
assert_eq "an npm scope and case are not a mismatch" "ok" "$(pstatus '@me/Tool')"
assert_eq "rows sorted by type then name" "container/phone-torrent,container/swarmdeck,container/swarmdeck-lite,container/swarmdeck/server,npm/@me/Tool,npm/lonely" \
  "$(printf '%s' "$PKGS" | cmd_packages_classify | jq -r 'map("\(.type)/\(.name)") | join(",")')"
psel() { printf '%s' "$PKGS" | cmd_packages_classify | cmd_packages_select "$@" | jq -r 'map(.name) | join(",")'; }
assert_eq "--mismatch keeps the left-behind one" "phone-torrent" "$(psel false true '' '' '')"
assert_eq "--orphaned keeps the unlinked one" "lonely" "$(psel true false '' '' '')"
assert_eq "--untouched keeps the old ones" "swarmdeck/server,lonely" "$(psel false false 2026-02-01T00:00:00Z '' '')"
assert_eq "--match is a case-insensitive regex" "swarmdeck,swarmdeck-lite,swarmdeck/server" "$(psel false false '' '^SWARM' '')"
assert_eq "--visibility" "swarmdeck/server" "$(psel false false '' '' private)"
assert_eq "filters are ANDed" "" "$(psel true true '' '' '')"
# The list --dry-run writes is the list --from reads back, comments and all.
list_file=$(mktemp)
{
  printf '%s' "$PKGS" | cmd_packages_classify | cmd_packages_select false false '' '^(phone|swarmdeck/)' '' | cmd_packages_list_lines orgs/acme
  printf '# a comment\n\nusers/me/npm/@me/tool\nnuget/Some.Pkg   # kept by hand\r\nbogus/x\norgs/acme/bogus/x\nnoslash\n'
} > "$list_file"
assert_match "list lines say what each one is" '^orgs/acme/container/phone-torrent  # mismatch · public · me/swarmdeck · 0 version\(s\) · updated 2026-10-04$' "$(head -1 "$list_file")"
assert_eq "--from reads OWNER/TYPE/NAME, a slash in the name kept, junk and comments dropped" \
  "orgs/acme container phone-torrent|orgs/acme container swarmdeck/server|users/me npm @me/tool|- nuget Some.Pkg" \
  "$(cmd_packages_parse_list "$list_file" | tr '\t' ' ' | paste -sd'|' -)"
rm -f "$list_file"
# Parser
pk_reset() {
  PACKAGES_TARGET="" PACKAGES_TARGET_TYPE="" PACKAGES_TYPES="" PACKAGES_ORPHANED=false PACKAGES_MISMATCH=false
  PACKAGES_UNTOUCHED="" PACKAGES_MATCH="" PACKAGES_VISIBILITY="" PACKAGES_DELETE=false PACKAGES_FORMAT="text"
  PACKAGES_OUT="packages-delete.txt" PACKAGES_SAVE_LIST=false PACKAGES_FROM=""
}
pk_reset
cmd_packages_parse_args --org acme --type container --mismatch --delete
assert_eq "packages --org/--type/--mismatch/--delete parsed" "acme org container true true" \
  "${PACKAGES_TARGET} ${PACKAGES_TARGET_TYPE} ${PACKAGES_TYPES} ${PACKAGES_MISMATCH} ${PACKAGES_DELETE}"
pk_reset
(cmd_packages_parse_args --delete) &>/dev/null && rc=0 || rc=1
assert_exit_code "packages --delete refuses to run without a filter" 1 $rc
(cmd_packages_parse_args --type nope) &>/dev/null && rc=0 || rc=1
assert_exit_code "packages --type rejects an unknown type" 1 $rc
(cmd_packages_parse_args --visibility secret) &>/dev/null && rc=0 || rc=1
assert_exit_code "packages --visibility rejects an unknown one" 1 $rc
(cmd_packages_parse_args --untouched 0) &>/dev/null && rc=0 || rc=1
assert_exit_code "packages --untouched rejects 0" 1 $rc
(cmd_packages_parse_args --match '([') &>/dev/null && rc=0 || rc=1
assert_exit_code "packages --match rejects an invalid regex" 1 $rc
(cmd_packages_parse_args --mismatch --format json --delete) &>/dev/null && rc=0 || rc=1
assert_exit_code "packages --format is for reports, not deletions" 1 $rc
(cmd_packages_parse_args --from "$SCRIPT_PATH" --match x) &>/dev/null && rc=0 || rc=1
assert_exit_code "packages --from refuses filters it would ignore" 1 $rc
(cmd_packages_parse_args --from "/tmp/nonexistent-packages-$$") &>/dev/null && rc=0 || rc=1
assert_exit_code "packages --from rejects a missing file" 1 $rc
pk_reset

echo ""
# ── 17. download: normalisers, selection, paths, orphans ───────────────────
echo -e "${BOLD}17. download normalisers, selection and orphans${NC}"
REST='[{"full_name":"acme/api","visibility":"private","private":true,"archived":false,"fork":false,"size":760,"pushed_at":"2026-01-01T00:00:00Z","has_wiki":true},
       {"full_name":"me/old","private":false,"archived":true,"fork":false,"size":2},
       {"full_name":"me/fork","visibility":"public","archived":false,"fork":true,"size":9},
       {"full_name":"evil/..","visibility":"public","archived":false,"fork":false,"size":1},
       {"full_name":"evil/../x","visibility":"public","archived":false,"fork":false,"size":1}]'
GHL='[{"nameWithOwner":"ACME/api","visibility":"PRIVATE","isArchived":false,"isFork":false,"diskUsage":760,"pushedAt":"2026-01-01T00:00:00Z","hasWikiEnabled":true},
      {"nameWithOwner":"acme/web","visibility":"INTERNAL","isArchived":false,"isFork":false,"diskUsage":5,"pushedAt":"","hasWikiEnabled":false}]'
assert_eq "REST rows normalised, visibility derived from .private when absent" \
  '{"nwo":"me/old","visibility":"public","archived":true,"fork":false,"size_kb":2,"pushed_at":"","has_wiki":false}' \
  "$(printf '%s' "$REST" | cmd_download_from_rest | jq -c '.[1]')"
assert_eq "gh rows normalised, visibility lowercased" "internal 5" \
  "$(printf '%s' "$GHL" | cmd_download_from_gh | jq -r '.[1] | "\(.visibility) \(.size_kb)"')"
dsel() { { printf '%s' "$REST" | cmd_download_from_rest; printf '%s' "$GHL" | cmd_download_from_gh; } \
  | cmd_download_select "$1" "$2" "$3" | jq -r '[.[].nwo] | join(",")'; }
assert_eq "both sources merged, deduped case-insensitively, unsafe names dropped" "acme/api,acme/web,me/fork,me/old" "$(dsel '' '' '')"
assert_eq "--not-archived" "acme/api,acme/web,me/fork" "$(dsel false '' '')"
assert_eq "--source" "acme/api,acme/web,me/old" "$(dsel '' false '')"
assert_eq "--visibility private" "acme/api" "$(dsel '' '' private)"
assert_eq "empty input selects nothing" "0" "$(printf '' | cmd_download_select '' '' '' | jq 'length')"
assert_eq "mirror path" "d/acme/api.git" "$(cmd_download_path d acme/api false)"
assert_eq "checkout path" "d/acme/api" "$(cmd_download_path d acme/api true)"
assert_eq "SAML clone error is named" "SAML SSO not authorized for this org" \
  "$(cmd_download_git_reason "remote: The 'acme' organization has enabled or enforced SAML SSO.")"
assert_eq "missing repo is named" "not found or no access" "$(cmd_download_git_reason "remote: Repository not found.")"
assert_eq "prompt refused is an auth failure" "authentication failed" \
  "$(cmd_download_git_reason "fatal: could not read Username for 'https://github.com': terminal prompts disabled")"
# A git with translations says "Échec d'authentification", which no pattern knows.
assert_eq "git is run in English, whatever the user's language" "C" \
  "$(git() { printf '%s' "$LC_ALL"; }; export LC_ALL=fr_FR.UTF-8; cmd_download_git fetch)"
# Orphans: what is on disk but no longer listed, never .part or wikis.
odir=$(mktemp -d)
mkdir -p "$odir/acme/api.git" "$odir/acme/Gone.git" "$odir/acme/half.git.part" "$odir/acme/api.wiki.git" \
         "$odir/left-org/x.git" "$odir/acme/notarepo"
olist=$(mktemp); printf 'acme/API\nacme/web\n' > "$olist"
assert_eq "orphans under listed owners" "acme/Gone" "$(cmd_download_orphans "$odir" false "$olist" false | paste -sd, -)"
assert_eq "orphans under every owner dir in a full run" "acme/Gone,left-org/x" \
  "$(cmd_download_orphans "$odir" false "$olist" true | sort | paste -sd, -)"
mkdir -p "$odir/co/kept/.git" "$odir/co/plain"
printf 'co/other\n' > "$olist"
assert_eq "checkout orphans need a .git" "co/kept" "$(cmd_download_orphans "$odir" true "$olist" false | paste -sd, -)"
rm -rf "$odir" "$olist"
# Index: merged with the previous one, a failure keeps the last good sync.
idir=$(mktemp -d); irows=$(mktemp); ires=$(mktemp)
printf '%s' "$GHL" | cmd_download_from_gh > "$irows"
printf '%s\n' '{"nwo":"ACME/api","status":"cloned","checked_at":"t1","synced_at":"t1"}' '{"nwo":"other/x","status":"cloned","synced_at":"t0"}' > "$ires"
printf '{"repos":[{"nwo":"other/x","status":"cloned","synced_at":"t0"}]}' > "$idir/index.json"
cmd_download_write_index "$idir" "$irows" "$ires"
printf '%s\n' '{"nwo":"ACME/api","status":"failed","checked_at":"t2"}' > "$ires"
cmd_download_write_index "$idir" "$irows" "$ires"
assert_eq "index keeps earlier owners and the last good sync on failure" "ACME/api:failed:t1:t2,other/x:cloned:t0:" \
  "$(jq -r '[.repos[] | "\(.nwo):\(.status):\(.synced_at):\(.checked_at // "")"] | join(",")' "$idir/index.json")"
rm -rf "$idir" "$irows" "$ires"
# Parser
dl_reset() {
  DOWNLOAD_DIR="github-repos" DOWNLOAD_OWNERS="" DOWNLOAD_REPO="" DOWNLOAD_MINE=false DOWNLOAD_ARCHIVED=""
  DOWNLOAD_FORK="" DOWNLOAD_VISIBILITY="" DOWNLOAD_CHECKOUT=false DOWNLOAD_WIKIS=false DOWNLOAD_LIMIT=0 DRY_RUN=false
}
dl_reset
cmd_download_parse_args --org acme --user octocat --source --checkout --dir /x
assert_eq "download --org/--user accumulate, flags parsed" "acme octocat false true /x" \
  "${DOWNLOAD_OWNERS} ${DOWNLOAD_FORK} ${DOWNLOAD_CHECKOUT} ${DOWNLOAD_DIR}"
dl_reset
for bad in "--repo nope" "--repo a/b --org c" "--mine --org c" "--visibility secret" "--limit x" "--org ../x" "--bogus"; do
  # shellcheck disable=SC2086
  (cmd_download_parse_args $bad) &>/dev/null && rc=0 || rc=1
  assert_exit_code "download rejects: ${bad}" 1 $rc
done
dl_reset

echo ""
# ── 18. auth failure diagnosis ──────────────────────────────────────────────
echo -e "${BOLD}18. auth failure diagnosis${NC}"

# Each scenario stubs gh in a subshell: GH_TOKEN_OK says whether a token is
# stored, GH_RESET is what the rate_limit jq filter prints (empty = quota left).
auth_scenario() {
  (
    GH_TOKEN_OK="$1" GH_RESET="$2"
    gh() {
      case "$1 $2" in
        "auth token")     [ "$GH_TOKEN_OK" = true ] ;;
        "api rate_limit") [ -n "$GH_RESET" ] && echo "$GH_RESET"; return 0 ;;
        "api user")       return 1 ;;
        *)                return 1 ;;
      esac
    }
    "$3" 2>&1
  )
}

output=$(auth_scenario false "" auth_failure_die) && rc=0 || rc=$?
assert_exit_code "no token: auth_failure_die exits" 1 $rc
assert_match "no token: asks for gh auth login" "not logged in" "$output"

output=$(auth_scenario true "22:30" auth_failure_die) && rc=0 || rc=$?
assert_exit_code "rate limited: auth_failure_die exits" 1 $rc
assert_match "rate limited: names the limit and reset time" "rate limit exhausted \(resets at 22:30\)" "$output"

output=$(auth_scenario true "" auth_failure_die) && rc=0 || rc=$?
assert_match "rejected token: points at gh auth status" "could not validate its token" "$output"

output=$(auth_scenario true "22:30" get_username) && rc=0 || rc=$?
assert_match "get_username: explains an exhausted rate limit" "rate limit exhausted" "$output"

output=$(auth_scenario true "" get_username) && rc=0 || rc=$?
assert_match "get_username: generic failure otherwise" "could not detect authenticated user" "$output"

# ── status: token state and rate-limit rows ──
assert_eq "status: success is valid" "valid" "$(cmd_status_token_state success "")"
assert_eq "status: a rate-limit error is not a bad token" "rate-limited" \
  "$(cmd_status_token_state error "HTTP 403: API rate limit exceeded for user ID 1.")"
assert_eq "status: any other error is a rejected token" "rejected" "$(cmd_status_token_state error "HTTP 401: Bad credentials")"
assert_eq "status: no host is logged out" "logged-out" "$(cmd_status_token_state logged-out "")"

rl='{"resources":{
  "scim":{"limit":15000,"used":0,"remaining":15000,"reset":1000},
  "search":{"limit":30,"used":0,"remaining":30,"reset":1000},
  "graphql":{"limit":5000,"used":12,"remaining":4988,"reset":3000},
  "audit_log":{"limit":1750,"used":3,"remaining":1747,"reset":1000},
  "core":{"limit":5000,"used":5000,"remaining":0,"reset":1090}}}'
assert_eq "status: main buckets first, then used ones" "core graphql search audit_log" \
  "$(cmd_status_rows "$rl" 1000 false | jq -r 'map(.bucket) | join(" ")')"
assert_eq "status: --all keeps untouched buckets" "5" "$(cmd_status_rows "$rl" 1000 true | jq 'length')"
assert_eq "status: reset rounded up to the minute" "2" \
  "$(cmd_status_rows "$rl" 1000 false | jq '.[0].reset_in_min')"
assert_eq "status: a past reset never goes negative" "0" \
  "$(cmd_status_rows "$rl" 5000 false | jq '.[0].reset_in_min')"
(cmd_status_parse_args --format xml) &>/dev/null && rc=0 || rc=1
assert_exit_code "status rejects a bad --format" 1 $rc
STATUS_FORMAT="text"

echo ""

# ── 19. workflow-status: classifier, latest-run rows, parser ────────────────
echo -e "${BOLD}19. workflow-status classifier and latest-run rows${NC}"

ws() { cmd_workflow_status_classify "$1" "$2"; }
assert_eq "ws: failure is red" "red" "$(ws completed failure)"
assert_eq "ws: timed_out is red" "red" "$(ws completed timed_out)"
assert_eq "ws: startup_failure is red" "red" "$(ws completed startup_failure)"
assert_eq "ws: success is green" "green" "$(ws completed success)"
for s in queued in_progress waiting requested pending; do
  assert_eq "ws: status ${s} is pending" "pending" "$(ws "$s" "")"
done
for c in cancelled skipped neutral action_required stale; do
  assert_eq "ws: ${c} is other" "other" "$(ws completed "$c")"
done
assert_eq "ws: no status, no conclusion is other" "other" "$(ws "" "")"

rv() { cmd_workflow_status_repo_verdict "$(printf '%s\n' "$@" | jq -R '{verdict: .}' | jq -sc '.')"; }
assert_eq "ws repo: any red wins" "red" "$(rv green pending red other)"
assert_eq "ws repo: pending beats green" "pending" "$(rv green pending other)"
assert_eq "ws repo: green beats other" "green" "$(rv other green)"
assert_eq "ws repo: only other" "other" "$(rv other other)"
assert_eq "ws repo: no rows is no-ci" "no-ci" "$(cmd_workflow_status_repo_verdict '[]')"

assert_eq "ws age: minutes" "5m ago" "$(cmd_workflow_status_age 300)"
assert_eq "ws age: hours" "3h ago" "$(cmd_workflow_status_age 10800)"
assert_eq "ws age: days" "2d ago" "$(cmd_workflow_status_age 172800)"
assert_eq "ws age: clock skew never goes negative" "0m ago" "$(cmd_workflow_status_age -30)"

# Commit aaa (older) and bbb (head) on main, ccc on a feature branch.
# On aaa: CI and Lint failed. On bbb: CI failed then passed on a later run,
# Release failed; Lint no longer runs on main (trigger changed), so its old
# failure must not count. Workflow 3 is disabled. Run 99 comes from a fork
# whose branch is also called main, and is the newest run of all.
own='{"full_name":"acme/app"}'
runs=$(jq -nc --argjson own "$own" '{total_count: 8, workflow_runs: [
  {id: 10, workflow_id: 1, name: "CI",      head_branch: "main",    head_sha: "aaaaaaaaaa", event: "push", status: "completed", conclusion: "failure", created_at: "2026-01-01T00:00:00Z", html_url: "u10", head_repository: $own},
  {id: 20, workflow_id: 2, name: "Lint",    head_branch: "main",    head_sha: "aaaaaaaaaa", event: "push", status: "completed", conclusion: "failure", created_at: "2026-01-01T00:00:00Z", html_url: "u20", head_repository: $own},
  {id: 11, workflow_id: 1, name: "CI",      head_branch: "main",    head_sha: "bbbbbbbbbb", event: "push", status: "completed", conclusion: "failure", created_at: "2026-01-02T00:00:00Z", html_url: "u11", head_repository: $own},
  {id: 14, workflow_id: 1, name: "CI",      head_branch: "main",    head_sha: "bbbbbbbbbb", event: "workflow_dispatch", status: "completed", conclusion: "success", created_at: "2026-01-02T01:00:00Z", html_url: "u14", head_repository: $own},
  {id: 40, workflow_id: 4, name: "Release", head_branch: "main",    head_sha: "bbbbbbbbbb", event: "push", status: "completed", conclusion: "failure", created_at: "2026-01-02T00:00:00Z", html_url: "u40", head_repository: $own},
  {id: 30, workflow_id: 3, name: "Old",     head_branch: "main",    head_sha: "dddddddddd", event: "push", status: "completed", conclusion: "failure", created_at: "2026-01-04T00:00:00Z", html_url: "u30", head_repository: $own},
  {id: 12, workflow_id: 1, name: "CI",      head_branch: "feature", head_sha: "cccccccccc", event: "push", status: "completed", conclusion: "failure", created_at: "2026-01-03T00:00:00Z", html_url: "u12", head_repository: $own},
  {id: 99, workflow_id: 1, name: "CI",      head_branch: "main",    head_sha: "eeeeeeeeee", event: "pull_request", status: "completed", conclusion: "failure", created_at: "2026-01-05T00:00:00Z", html_url: "u99", head_repository: {full_name: "evil/app"}}
]}')
main_runs=$(printf '%s' "$runs" | jq -c '.workflow_runs |= map(select(.head_branch == "main"))')

rows=$(cmd_workflow_status_rows acme/app "$main_runs" '[1,2,4]')
assert_eq "ws rows: only the head commit's checks count" "CI Release" "$(printf '%s' "$rows" | jq -r 'map(.workflow) | join(" ")')"
assert_eq "ws rows: newest run per workflow on the head commit" "u14 u40" "$(printf '%s' "$rows" | jq -r 'map(.url) | join(" ")')"
assert_eq "ws rows: verdicts" "green red" "$(printf '%s' "$rows" | jq -r 'map(.verdict) | join(" ")')"
assert_eq "ws rows: short head sha" "bbbbbbb" "$(printf '%s' "$rows" | jq -r '.[0].sha')"
assert_eq "ws rows: key order for render_rows" "repo,workflow,branch,sha,event,status,conclusion,verdict,created_at,url" \
  "$(printf '%s' "$rows" | jq -r '.[0] | keys_unsorted | join(",")')"
assert_eq "ws rows: a workflow that stopped running on the branch keeps no old failure" "0" \
  "$(printf '%s' "$rows" | jq '[.[] | select(.workflow == "Lint")] | length')"
assert_eq "ws rows: disabled workflow and fork run do not pick the head commit" "bbbbbbb" \
  "$(cmd_workflow_status_rows acme/app "$main_runs" '[1,2,4]' | jq -r 'map(.sha) | unique | join(" ")')"
assert_eq "ws rows: repo name compared case-insensitively" "2" \
  "$(cmd_workflow_status_rows Acme/App "$main_runs" '[1,2,4]' | jq 'length')"
assert_eq "ws rows: workflow name from the workflow list wins" "Ship" \
  "$(cmd_workflow_status_rows acme/app "$main_runs" '[{"id":4,"name":"Ship"}]' | jq -r '.[0].workflow')"
assert_eq "ws rows: a bare runs array is accepted" "2" \
  "$(cmd_workflow_status_rows acme/app "$(printf '%s' "$main_runs" | jq -c '.workflow_runs')" '[1,2,4]' | jq 'length')"
assert_eq "ws rows: a lone fork run yields nothing" "0" \
  "$(cmd_workflow_status_rows acme/app "$(printf '%s' "$runs" | jq -c '.workflow_runs |= map(select(.id == 99))')" '[1]' | jq 'length')"

rows=$(cmd_workflow_status_rows acme/app "$runs" '[1,2,4]')
assert_eq "ws rows --all-branches: head-commit checks per branch" "CI/feature/red CI/main/green Release/main/red" \
  "$(printf '%s' "$rows" | jq -r 'map("\(.workflow)/\(.branch)/\(.verdict)") | join(" ")')"

wfs='[{"id":1,"name":"CI","path":".github/workflows/ci.yml","state":"active"},
  {"id":2,"name":"Old","path":".github/workflows/old.yml","state":"disabled_manually"},
  {"id":3,"name":"Dependabot Updates","path":"dynamic/dependabot/dependabot-updates","state":"active"}]'
assert_eq "ws active: dynamic and disabled workflows dropped by default" "1" \
  "$(cmd_workflow_status_active "$wfs" false | jq -r 'map(.id) | join(" ")')"
assert_eq "ws active: --include-dynamic keeps dynamic workflows" "1 3" \
  "$(cmd_workflow_status_active "$wfs" true | jq -r 'map(.id) | join(" ")')"

verdicts='[{"repo":"b/green","verdict":"green"},{"repo":"a/red","verdict":"red"}]'
sorted=$(cmd_workflow_status_sort '[{"repo":"b/green","verdict":"green","workflow":"x","branch":"main"},
  {"repo":"a/red","verdict":"green","workflow":"a","branch":"main"},
  {"repo":"a/red","verdict":"red","workflow":"z","branch":"main"}]' "$verdicts")
assert_eq "ws sort: red repos first, red rows first" "a/red:z a/red:a b/green:x" \
  "$(printf '%s' "$sorted" | jq -r 'map("\(.repo):\(.workflow)") | join(" ")')"

cmd_workflow_status_parse_args --org acme --all-branches --include-forks --failed --format json --exit-code --limit 5 --include-dynamic
assert_eq "ws parse: flags land in globals" "acme true true true json true 5 true" \
  "${WORKFLOW_STATUS_TARGET} ${WORKFLOW_STATUS_ALL_BRANCHES} ${WORKFLOW_STATUS_INCLUDE_FORKS} ${WORKFLOW_STATUS_FAILED} ${WORKFLOW_STATUS_FORMAT} ${WORKFLOW_STATUS_EXIT_CODE} ${WORKFLOW_STATUS_LIMIT} ${WORKFLOW_STATUS_INCLUDE_DYNAMIC}"
WORKFLOW_STATUS_FORMAT="text" WORKFLOW_STATUS_LIMIT=1000
for bad in "--format xml" "--limit abc" "--limit 0" "--repo nope" "--bogus"; do
  # shellcheck disable=SC2086
  (cmd_workflow_status_parse_args $bad) &>/dev/null && rc=0 || rc=1
  assert_exit_code "ws parse rejects ${bad}" 1 $rc
done
WORKFLOW_STATUS_TARGET="" WORKFLOW_STATUS_ALL_BRANCHES=false WORKFLOW_STATUS_INCLUDE_FORKS=false
WORKFLOW_STATUS_FAILED=false WORKFLOW_STATUS_EXIT_CODE=false WORKFLOW_STATUS_INCLUDE_DYNAMIC=false

echo ""
# ── 20. Commands end to end, against a fake gh ──────────────────────────────
# The whole script runs with a fake `gh` first in PATH: canned answers, every
# write logged, nothing leaves the machine.
echo -e "${BOLD}20. commands against a fake gh${NC}"

E2E=$(mktemp -d)
mkdir -p "$E2E/bin" "$E2E/data" "$E2E/work"
cat > "$E2E/bin/gh" <<'FAKE_GH'
#!/usr/bin/env bash
# Answers GET from $E2E/data/<path with _>.json, cut to per_page unless
# --paginate; logs every write in $E2E/log. Like gh, prints the error body on
# stdout. E2E_FAIL (regex on "METHOD path" or the command) answers E2E_ERROR.
# A file named X.next replaces X once X has been served: the state of GitHub
# changing while a prompt waits. The fields sent are kept in $E2E/fields.
fail() { printf '{"message":"%s"}' "${1%% (*}"; echo "gh: $1" >&2; exit 1; }
broken() { [ -n "${E2E_FAIL:-}" ] && [[ "$1" =~ $E2E_FAIL ]]; }
slice() { jq -c --argjson n "$2" 'if type == "array" then .[:$n]
  else with_entries(if (.value | type) == "array" then .value |= .[:$n] else . end) end' "$1"; }
answer() { if [ -n "$1" ]; then jq -r "$1"; else cat; fi; }
served() { if [ -f "$1.next" ]; then mv "$1.next" "$1"; fi; }
[ "$1" = auth ] && { echo token; exit 0; }
if [ "$1" = api ]; then
  shift; method="" path="" jq="" n=30 all=false fields=false headers=false raw=false
  while [ $# -gt 0 ]; do
    case "$1" in
      -X|--method) method="$2"; shift 2 ;;
      -q|--jq) jq="$2"; shift 2 ;;
      -f|-F) fields=true; printf '%s\n' "$2" >> "$E2E/fields"; shift 2 ;;
      --input) fields=true; cat >> "$E2E/fields"; shift 2 ;;
      -H) case "$2" in *octet-stream*) raw=true ;; esac; shift 2 ;;
      --paginate) all=true; shift ;;
      -i) headers=true; shift ;;
      -*) shift ;;
      *) path="${1#/}"; shift ;;
    esac
  done
  if [ -z "$method" ]; then
    if $fields; then method=POST; else method=GET; fi
  fi
  [[ "$path" != *[?\&]branch=* ]] || echo "$path" >> "$E2E/fields"
  broken "$method $path" && fail "${E2E_ERROR:-Server Error (HTTP 502)}"
  $headers && { echo "X-Oauth-Scopes: repo, delete_repo, read:packages, delete:packages"; exit 0; }
  if [ "$path" = graphql ]; then answer "$jq" < "$E2E/data/graphql.json"; served "$E2E/data/graphql.json"; exit; fi
  if [ "$method" != GET ]; then echo "$method $path" >> "$E2E/log"; exit 0; fi
  file="${path%%\?*}"; file="$E2E/data/${file//\//_}.json"
  [ -f "$file" ] || fail "Not Found (HTTP 404)"
  if $raw; then cat "$file"; exit; fi   # a release asset, whatever it holds
  [[ "$path" =~ per_page=([0-9]+) ]] && n="${BASH_REMATCH[1]}"
  $all && n=100000
  slice "$file" "$n" | answer "$jq"
  served "$file"
  exit
fi
broken "$1 $2" && { echo "gh: Server Error (HTTP 502)" >&2; exit 1; }
case "$1 $2" in
  "repo clone") mkdir -p "$4" && echo ref > "$4/HEAD" ;;
  "repo view"|"repo list"|"pr list"|"issue list")
    file="$E2E/data/$1_$2.json" jq="" n=30 search=false
    while [ $# -gt 0 ]; do
      case "$1" in
        --limit) n="$2" ;;
        -q|--jq) jq="$2" ;;
        --repo) other="${file%.json}.${2//\//_}.json"; [ ! -f "$other" ] || file="$other" ;;
        --archived|--no-archived|--language|--topic|--label) search=true ;;
      esac
      shift
    done
    # The real gh answers these through GitHub's search, 1000 results at most.
    if $search && [ "$n" -gt 1000 ]; then n=1000; fi
    slice "$file" "$n" | answer "$jq"
    served "$file" ;;
  *) echo "$*" >> "$E2E/log" ;;
esac
FAKE_GH
# A fake git: a clone is a directory with a HEAD file, a bundle a file.
# E2E_GIT_FAIL (regex on the arguments) makes it fail with E2E_GIT_ERROR.
cat > "$E2E/bin/git" <<'FAKE_GIT'
#!/usr/bin/env bash
while :; do case "$1" in -c) shift 2 ;; -C) dir="$2"; shift 2 ;; *) break ;; esac; done
if [ -n "${E2E_GIT_FAIL:-}" ] && [[ "$*" =~ $E2E_GIT_FAIL ]]; then
  echo "${E2E_GIT_ERROR:-fatal: the remote end hung up}" >&2; exit 128
fi
case "$1" in
  clone)
    for last in "$@"; do :; done
    case "${E2E_WIKI:-$*}" in *.wiki.git*) echo "remote: Repository not found." >&2; exit 128 ;; esac
    mkdir -p "$last" && echo ref > "$last/HEAD" ;;
  for-each-ref) echo "abc refs/heads/main" ;;
  bundle) cd "$dir" && echo "bundle of $dir" > "$3" ;;
  push) echo "git $*" >> "$E2E/log" ;;
esac
FAKE_GIT
# A base64 that wraps its lines, as GNU coreutils does.
cat > "$E2E/bin/base64" <<'FAKE_BASE64'
#!/usr/bin/env bash
PATH="${PATH#*:}" base64 "$@" | fold -w 76
echo
FAKE_BASE64
chmod +x "$E2E/bin/gh" "$E2E/bin/git" "$E2E/bin/base64"
mkdir -p "$E2E/tmp" "$E2E/home"

old="2020-01-01T00:00:00Z"
echo '{"login":"me"}' > "$E2E/data/user.json"
jq -n --arg d "$old" '[range(2) | {nameWithOwner: "me/r\(.)", name: "r\(.)", pushedAt: $d, isArchived: false, description: "d",
  licenseInfo: {spdxId: "MIT", name: "MIT"}, primaryLanguage: {name: "Go"}, repositoryTopics: [{name: "t"}],
  defaultBranchRef: {name: "main"}}]' > "$E2E/data/repo_list.json"
jq -n --arg d "$old" '[{number: 1, headRefName: "develop", isCrossRepository: true}, {number: 2, headRefName: "topic", isCrossRepository: false}]
  | map(. + {title: "t", updatedAt: $d, isDraft: false, headRefOid: "s1", labels: []})' > "$E2E/data/pr_list.json"
echo '{"object":{"sha":"s1"}}' > "$E2E/data/repos_me_r0_git_ref_heads_topic.json"
jq -n --arg d "$old" '[range(250) | {number: (. + 1), title: "t", updatedAt: $d, labels: []}]' > "$E2E/data/issue_list.json"
echo '[{"name":"bug","color":"f00","description":""},{"name":"docs","color":"0f0","description":""}]' > "$E2E/data/repos_me_r0_labels.json"
jq -n --arg d "$old" '[{name: "app", package_type: "container", visibility: "public", created_at: $d, updated_at: $d}]' > "$E2E/data/users_me_packages.json"
jq -n '[range(130) | {id: ., name: "v\(.)", created_at: "2020-01-01T00:\(. / 60 | floor | tostring | if length < 2 then "0" + . else . end):\(. % 60 | tostring | if length < 2 then "0" + . else . end)Z"}]' \
  > "$E2E/data/users_me_packages_container_app_versions.json"
for r in r0 r1; do
  k="$E2E/data/repos_me_${r}"
  jq -n --arg r "$r" '{full_name: "me/\($r)", default_branch: "main"}' > "$k.json"
  jq -n '{total_count: 45, secrets: [range(45) | {name: "S\(.)"}]}' > "${k}_actions_secrets.json"
  echo '{"total_count":0,"variables":[]}' > "${k}_actions_variables.json"
  jq -n '[range(40) | {active: true, config: {url: "https://x"}, events: ["push"], last_response: {code: 200}}]' > "${k}_hooks.json"
  jq -n '[range(120) | {login: "u\(.)", role_name: "read"}]' > "${k}_collaborators.json"
  jq -n '[range(120) | {security_vulnerability: {severity: "high", package: {name: "p"}}}]' > "${k}_dependabot_alerts.json"
  jq -n --arg d "$old" '[range(130) | {id: ., tag_name: "v\(.)", prerelease: false, created_at: $d}]' > "${k}_releases.json"
  echo '{"required_pull_request_reviews":{"required_approving_review_count":6}}' > "${k}_branches_main_protection.json"
  echo '{"name":"README.md"}' > "${k}_readme.json"
done
echo "a/b" > "$E2E/work/stars.txt"
echo "abc123" > "$E2E/work/gists.txt"
echo "users/me/container/app" > "$E2E/work/packages.txt"
echo "someone" > "$E2E/work/follows.txt"

# e2e <args...> — sets output, rc and writes (number of writes sent). Runs under
# the shell that runs this file, so `/bin/bash ./test.sh` tests Bash 3.2.
e2e() {
  : > "$E2E/log"; : > "$E2E/fields"
  output=$(cd "$E2E/work" && E2E="$E2E" HOME="$E2E/home" TMPDIR="$E2E/tmp" PATH="$E2E/bin:$PATH" GH_RETRY_SLEEP=0 GH_RETRY_MAX=2 NO_COLOR=1 \
    "$BASH" "$SCRIPT_PATH" "$@" 2>&1 </dev/null) && rc=0 || rc=$?
  writes=$(count_lines "$E2E/log")
}

# --dry-run writes nothing, whatever the route to the deletion.
while IFS= read -r args; do
  # shellcheck disable=SC2086
  e2e $args --dry-run
  assert_eq "dry run writes nothing: ${args}" "0 writes, exit 0" "${writes} writes, exit ${rc}"
done <<'DRY_RUNS'
unstar --from stars.txt
gist --from gists.txt
packages --from packages.txt
follow-audit --from follows.txt
archive-repos
bulk-topic --add x
sync-labels --from me/r0 --user me
rename-default-branch --from main --to trunk
dependabot-enable
release-cleanup --user me
stale-issues --user me --close --comment bye
pr-cleanup --user me --close --comment bye
pr-cleanup --user me --close --delete-branch
bulk-settings --user me --disable-wiki
cleanup-packages --user me --type container
repo-template --from me/r0 --sync-settings --sync-labels --sync-protection
branch-protection --enforce
DRY_RUNS

# Without --yes and without a terminal answer, nothing is written either.
for args in "unstar --from stars.txt" "gist --from gists.txt" "packages --from packages.txt" "follow-audit --from follows.txt" \
            "release-cleanup --user me" "cleanup-packages --user me --type container"; do
  # shellcheck disable=SC2086
  e2e $args
  assert_eq "no answer to the prompt writes nothing: ${args}" "0" "$writes"
done

# gh() is the backstop: no write leaves under --dry-run.
for args in "api --method DELETE x" "api -X PUT x" "api x -f a=b" "repo delete a/b --yes" "pr merge 1" "issue close 1"; do
  # shellcheck disable=SC2086
  gh_is_write $args && rc=0 || rc=1
  assert_exit_code "gh_is_write: ${args}" 0 $rc
done
for args in "api x" "api -X GET x -f a=b" "api graphql -f query=q" "repo list me" "pr list" "auth status"; do
  # shellcheck disable=SC2086
  gh_is_write $args && rc=0 || rc=1
  assert_exit_code "gh_is_write is false: ${args}" 1 $rc
done

# Pagination: every page counts.
e2e secret-audit;                              assert_match "secret-audit reads every page" "Total secrets: +90" "$output"
e2e webhook-audit;                             assert_match "webhook-audit reads every page" "Total webhooks: +80" "$output"
e2e vulnerability-check;                       assert_match "vulnerability-check reads every page" "High: +240" "$output"
e2e collaborator-audit --org me;               assert_match "collaborator-audit reads every page" "Total collaborators: +240" "$output"
e2e release-cleanup --repo me/r0 --keep 5 -y;  assert_eq "release-cleanup deletes past the first page" "125" "$writes"
e2e stale-issues --repo me/r0 --type issue --close -y
assert_eq "stale-issues closes past 200 issues" "250" "$writes"
e2e cleanup-packages --user me --type container --keep 5 -y
assert_eq "cleanup-packages keeps the newest versions" "125 deleted, v125 kept" \
  "${writes} deleted, $(grep -q 'versions/125$' "$E2E/log" && echo v125 deleted || echo v125 kept)"

# An API error is never an empty list, and never a green light to write.
export E2E_FAIL='GET repos/me/r1/'
for args in secret-audit webhook-audit vulnerability-check "collaborator-audit --org me" repo-audit branch-protection \
            "release-cleanup --user me --dry-run" "dependabot-enable --dry-run"; do
  # shellcheck disable=SC2086
  e2e $args
  assert_match "an unreadable repo is reported: ${args}" "Skipped: 1" "$output"
done
e2e branch-protection --enforce -y
assert_eq "branch-protection leaves an unreadable repo alone" "0" "$(grep -c me/r1 "$E2E/log" || true)"
e2e dependabot-enable -y
assert_eq "dependabot-enable leaves an unreadable repo alone" "PUT repos/me/r0/contents/.github/dependabot.yml" "$(cat "$E2E/log")"
E2E_FAIL='^(pr|issue) list|versions|search/|^repo list'
for args in "stale-issues --repo me/r0" "pr-cleanup --repo me/r0" "cleanup-packages --user me --type container --dry-run"; do
  # shellcheck disable=SC2086
  e2e $args
  assert_match "a failed listing is reported: ${args}" "Skipped: [12]" "$output"
done
e2e activity-report --format json
assert_eq "activity-report fails instead of reporting zeros" "1" "$rc"
assert_match "activity-report says why" "Error: activity-report" "$output"
unset E2E_FAIL
mv "$E2E/data/repos_me_r1_branches_main_protection.json" "$E2E/work/"
E2E_FAIL='r1/branches/main/protection' E2E_ERROR='Branch not protected (HTTP 404)'; export E2E_FAIL E2E_ERROR
e2e branch-protection --enforce --dry-run
assert_match "branch-protection still finds an unprotected branch" "WOULD PROTECT me/r1" "$output"
unset E2E_FAIL E2E_ERROR

# A quiet run goes through every repository.
cp "$E2E/data/repos_me_r0_labels.json" "$E2E/data/repos_me_other_labels.json"
e2e sync-labels --from me/other --user me -y
assert_eq "sync-labels reaches every repository" "4 writes, exit 0" "${writes} writes, exit ${rc}"
e2e pr-cleanup --user me --close --dry-run
assert_match "pr-cleanup reaches every repository" "me/r1.*DRY RUN" "$output"
E2E_FAIL='^issue comment'; export E2E_FAIL
e2e stale-issues --user me --type issue --close --comment bye -y
assert_eq "a refused comment does not stop stale-issues" "500 closed, exit 0" "${writes} closed, exit ${rc}"
unset E2E_FAIL

# The head branch of a fork's PR may share its name with a branch of the
# target repository: that one is not the PR's to delete.
e2e pr-cleanup --repo me/r0 --close --delete-branch -y
assert_eq "pr-cleanup deletes only branches of the repository itself" "DELETE repos/me/r0/git/refs/heads/topic" \
  "$(grep DELETE "$E2E/log")"

# Empty fields keep their column: a fork whose upstream is gone has three.
jq -n --arg d "$old" '{data: {repositoryOwner: {repositories: {totalCount: 1, pageInfo: {hasNextPage: false}, nodes: [
  {nameWithOwner: "me/orphan", isArchived: false, isLocked: false, isEmpty: false, diskUsage: 1, stargazerCount: 0, forkCount: 0,
   watchers: {totalCount: 0}, pushedAt: $d, createdAt: $d, defaultBranchRef: {name: "main", target: {oid: "abc"}}, parent: null}]}}}}' \
  > "$E2E/data/graphql.json"
e2e cleanup-forks --dry-run --verbose
assert_match "cleanup-forks recognizes an orphan" "orphan: upstream unavailable" "$output"
# The saved list is replaced while the prompt waits.
jq '.data.f0 = {refs: {totalCount: 1, nodes: [{name: "main", associatedPullRequests: {nodes: []}}]}}' "$E2E/data/graphql.json" > "$E2E/work/probe.json"
mv "$E2E/work/probe.json" "$E2E/data/graphql.json"
: > "$E2E/log"
{ for _ in {1..100}; do [ -s "$E2E/work/review.txt" ] && break; sleep 0.1; done; echo me/other > "$E2E/work/review.txt"; printf 'y\ny\n'; } \
  | (cd "$E2E/work" && E2E="$E2E" HOME="$E2E/home" TMPDIR="$E2E/tmp" PATH="$E2E/bin:$PATH" "$BASH" "$SCRIPT_PATH" \
      cleanup-forks --include-orphans --out review.txt) >/dev/null 2>&1 && rc=0 || rc=$?
assert_eq "cleanup-forks deletes nothing that it did not show" "exit 1: " "exit ${rc}: $(cat "$E2E/log")"
e2e cleanup-forks --include-orphans --out review.txt -y
assert_eq "cleanup-forks --out saves the list and deletes it" "repo delete me/orphan --yes, me/orphan" "$(cat "$E2E/log"), $(cat "$E2E/work/review.txt")"
e2e sync-forks
assert_match "sync-forks skips a fork without upstream" "me/orphan .no upstream" "$output"
assert_eq "sync-forks writes nothing for it" "0" "$writes"
jq -n '{full_name: "me/fork", default_branch: "trunk", archived: false, parent: {full_name: "up/fork", default_branch: "main"}}' \
  > "$E2E/data/repos_me_fork.json"
e2e sync-forks --repo me/fork --dry-run
assert_match "sync-forks --repo reads the default branch" "WOULD SYNC me/fork .trunk <- up/fork" "$output"

echo ""
# ── 21. The script does what it showed, and nothing else ────────────────────
echo -e "${BOLD}21. exact selections, kept data, complete reports${NC}"

# run_printed <pattern> — runs the command the last output told the user to run.
run_printed() {
  local cmd
  cmd=$(printf '%s\n' "$output" | sed -n "s/^ *github-helpers \($1.*\)/\1/p" | tail -n 1)
  # shellcheck disable=SC2086
  eval "e2e $cmd $2"
}

# unstar: the list goes to --out only when asked for, and the counters survive
# the loops that fill them.
jq -n --arg d "$old" '{data: {user: {starredRepositories: {totalCount: 3, pageInfo: {hasNextPage: false}, edges:
  [["a/one", true], ["a/two", true], ["a/three", false]] | map({node: {nameWithOwner: .[0], pushedAt: $d, isArchived: .[1], defaultBranchRef: null}})}}}}' \
  > "$E2E/data/graphql.json"
e2e unstar --archived -y
assert_eq "unstar without --save-list writes no list" "2 writes, no list" \
  "${writes} writes, $([ -e "$E2E/work/unstar-repos.txt" ] && echo list || echo no list)"
assert_match "unstar counts what it did" "Unstarred: 2.*Failed: 0" "$output"
e2e unstar --archived --out kept.txt -y
assert_eq "unstar --out saves the list" "a/one a/two" "$(paste -sd' ' - < "$E2E/work/kept.txt")"
e2e unstar --archived --dry-run
assert_eq "unstar --dry-run saves the list and unstars nothing" "0 writes: a/one a/two" \
  "${writes} writes: $(paste -sd' ' - < "$E2E/work/unstar-repos.txt")"
e2e unstar --from unstar-repos.txt --not-archived -y
assert_eq "unstar --from refuses filters it would ignore" "0 writes, exit 1" "${writes} writes, exit ${rc}"

# File contents go to the API as one line, whatever base64 does.
mv "$E2E/data/repos_me_r0.json" "$E2E/work/r0.json"
jq '.[:1]' "$E2E/data/repo_list.json" > "$E2E/data/one.json" && mv "$E2E/data/repo_list.json" "$E2E/work/" && mv "$E2E/data/one.json" "$E2E/data/repo_list.json"
e2e dependabot-enable --ecosystems gomod,github-actions -y
assert_eq "dependabot-enable sends its file on a single base64 line" "version: 2, 2 fields" \
  "$(sed -n 's/^content=//p' "$E2E/fields" | jq -Rr '@base64d' | head -n 1), $(count_lines "$E2E/fields") fields"
mv "$E2E/work/repo_list.json" "$E2E/data/"; mv "$E2E/work/r0.json" "$E2E/data/repos_me_r0.json"

# packages: the list says whose package it is.
jq -n --arg d "$old" '[{name: "app", package_type: "container", visibility: "public", created_at: $d, updated_at: $d}]' > "$E2E/data/orgs_team_packages.json"
echo '[{"id":1}]' > "$E2E/data/orgs_team_packages_container_app_versions.json"
e2e packages --org team --type container --orphaned --delete --dry-run
run_printed packages -y
assert_eq "packages --from deletes the package of the listed owner" "DELETE orgs/team/packages/container/app" "$(cat "$E2E/log")"
e2e packages --org team --type container --mismatch --delete --dry-run
e2e packages --from packages-delete.txt -y
assert_eq "a preview without a match leaves no older list to delete" "0" "$writes"
e2e packages --from packages.txt -y
assert_eq "packages --from deletes your own through /user" "DELETE user/packages/container/app" "$(cat "$E2E/log")"
echo "container/app  # an old list" > "$E2E/work/old-packages.txt"
e2e packages --from old-packages.txt -y
assert_eq "packages refuses a list without owners" "0 writes, exit 1" "${writes} writes, exit ${rc}"
assert_match "and says how to use it" "does not say who owns container/app. Add --user NAME or --org NAME" "$output"
e2e packages --from old-packages.txt --org team -y
assert_eq "packages reads an old list when told its owner" "DELETE orgs/team/packages/container/app" "$(cat "$E2E/log")"
e2e packages --from packages.txt --org team -y
assert_eq "packages refuses an owner the list contradicts" "0 writes, exit 1" "${writes} writes, exit ${rc}"

# release-cleanup: a release published while the prompt waits is not deleted.
jq -n '[{id: 1, tag_name: "v1", created_at: "2020-01-01T00:00:00Z"}, {id: 2, tag_name: "v2", created_at: "2020-01-02T00:00:00Z"}]' > "$E2E/data/repos_me_x_releases.json"
jq '. + [{id: 3, tag_name: "v3", created_at: "2020-01-03T00:00:00Z"}]' "$E2E/data/repos_me_x_releases.json" > "$E2E/data/repos_me_x_releases.json.next"
e2e release-cleanup --repo me/x --keep 1 -y
assert_eq "release-cleanup deletes the releases it listed" "DELETE repos/me/x/releases/1" "$(cat "$E2E/log")"
e2e release-cleanup --repo me/x --keep 1
assert_match "release-cleanup lists them before asking" "v2 .*v1 " "$(printf '%s' "$output" | tr '\n' ' ')"

# pr-cleanup and stale-issues list before asking, then act on that list.
cp "$E2E/data/pr_list.json" "$E2E/work/pr_list.json"
jq 'map(.number += 10)' "$E2E/work/pr_list.json" > "$E2E/data/pr_list.json.next"
e2e pr-cleanup --repo me/r0 --close -y
assert_eq "pr-cleanup closes the pull requests it listed" "pr close 1 --repo me/r0,pr close 2 --repo me/r0" "$(paste -sd, - < "$E2E/log")"
cp "$E2E/work/pr_list.json" "$E2E/data/pr_list.json"
e2e pr-cleanup --repo me/r0 --close
assert_match "pr-cleanup shows them before asking" "#1 .*#2 .*Cancelled" "$(printf '%s' "$output" | tr '\n' ' ')"
e2e stale-issues --repo me/r0 --type pr --close
assert_match "stale-issues shows them before asking" "#1.*#2.*Cancelled" "$(printf '%s' "$output" | tr '\n' ' ')"
echo '{"object":{"sha":"pushed-since"}}' > "$E2E/data/repos_me_r0_git_ref_heads_topic.json"
e2e pr-cleanup --repo me/r0 --close --delete-branch -y
assert_eq "pr-cleanup keeps a branch that moved since it was listed" "0" "$(grep -c DELETE "$E2E/log" || true)"

# An empty first repository does not end the sweep.
echo '[]' > "$E2E/data/pr_list.me_r0.json"
e2e pr-cleanup --user me --close --dry-run
assert_eq "pr-cleanup goes past a repository without stale PRs" "exit 0, me/r1 #1" \
  "exit ${rc}, $(printf '%s\n' "$output" | sed -n '/me\/r1/,$p' | tr '\n' ' ' | sed -E 's/^ *(me\/r1).*WOULD CLOSE (#1) .*/\1 \2/')"
rm "$E2E/data/pr_list.me_r0.json"

# Past 10,000 issues, and past the 1000 results of GitHub's search.
cp "$E2E/data/issue_list.json" "$E2E/work/"
jq -nc --arg d "$old" '[range(10001) | {number: (. + 1), title: "t", labels: [{name: "Bug"}],
  updatedAt: (if . == 10000 then $d else "2999-01-01T00:00:00Z" end)}]' > "$E2E/data/issue_list.json"
e2e stale-issues --repo me/r0 --type issue --close --dry-run
assert_match "stale-issues reads past 10000 issues" "WOULD CLOSE #10001" "$output"
e2e stale-issues --repo me/r0 --type issue --label bug --close --dry-run
assert_match "stale-issues --label reads past the search cap" "WOULD CLOSE #10001" "$output"
e2e stale-issues --repo me/r0 --type issue --label other --close --dry-run
assert_eq "stale-issues --label still filters" "0" "$(printf '%s\n' "$output" | grep -c 'WOULD CLOSE' || true)"
mv "$E2E/work/issue_list.json" "$E2E/data/"
cp "$E2E/data/repo_list.json" "$E2E/work/"
jq -nc '[range(1200) | {nameWithOwner: "me/r\(.)", isArchived: (. < 100)}]' > "$E2E/data/repo_list.json"
repos_seen() { (export E2E PATH="$E2E/bin:$PATH"; gh_repos me --source "$@" 2>&1) | tail -n "${LAST:-1}"; }
assert_eq "every active repo is listed past the search cap" "1100" "$(repos_seen --no-archived | jq length)"
assert_eq "--limit applies after the archive filter" "1050 me/r100" "$(repos_seen --no-archived --limit 1050 | jq -r '"\(length) \(.[0].nameWithOwner)"')"
assert_match "a list cut by GitHub's search is reported" "stops at 1000" "$(LAST=2 repos_seen --no-archived --language Go)"
assert_match "a list cut by --limit is reported" "limited to 500 repos" "$(LAST=2 repos_seen --no-archived --limit 500)"
mv "$E2E/work/repo_list.json" "$E2E/data/"

# run-cleanup: "#" ends a URL, and "&" starts another parameter.
e2e run-cleanup --repo me/r0 --branch 'fix/a&b#12' --conclusion failure --dry-run
assert_eq "run-cleanup asks for the whole branch name" "branch=fix%2Fa%26b%2312" "$(grep -o 'branch=.*' "$E2E/fields" || true)"

# cleanup-branches: the listed verdict is part of what was approved.
branch_state() { # <sha> <behindBy> <pr state>
  jq -n --arg sha "$1" --argjson ahead "$2" --arg pr "$3" '{data: {r0: {nameWithOwner: "me/r0", pullRequests: {totalCount: 0, nodes: []},
    refs: {totalCount: 1, nodes: [{name: "old", branchProtectionRule: null, target: {oid: $sha, committedDate: "2020-01-01T00:00:00Z", author: null},
      compare: {aheadBy: 1, behindBy: $ahead}, associatedPullRequests: {nodes: [{number: 7, url: "u", state: $pr, headRefOid: $sha}]}}]}}}}'
}
echo '{"object":{"sha":"s1"}}' > "$E2E/data/repos_me_r0_git_ref_heads_old.json"
branch_state s1 0 MERGED > "$E2E/data/graphql.json"
e2e cleanup-branches --repo me/r0 --strict --dry-run
assert_match "the printed command keeps --strict" "cleanup-branches --strict --from" "$output"
e2e cleanup-branches --from cleanup-branches.txt -y
assert_eq "cleanup-branches --from deletes an unchanged branch" "DELETE repos/me/r0/git/refs/heads/old" "$(cat "$E2E/log")"
branch_state s1 3 CLOSED > "$E2E/data/graphql.json"
e2e cleanup-branches --from cleanup-branches.txt -y
assert_eq "cleanup-branches --from keeps a branch whose verdict changed" "0" "$writes"
assert_match "and says what changed" "was MERGED, now PR_CLOSED" "$output$(e2e cleanup-branches --from cleanup-branches.txt -y -v; echo "$output")"
branch_state s1 0 MERGED > "$E2E/data/graphql.json"
e2e cleanup-branches --from cleanup-branches.txt --repo me/other -y
assert_eq "cleanup-branches --from honours --repo" "0" "$writes"
echo '{"object":{"sha":"s2"}}' > "$E2E/data/repos_me_r0_git_ref_heads_old.json"
e2e cleanup-branches --from cleanup-branches.txt -y
assert_eq "cleanup-branches keeps a branch pushed to while the prompt waited" "0" "$writes"

# follow-audit: the whitelist holds with --from, whoever edited the files.
printf 'someone\r\n@Friend\nother # why not\n' > "$E2E/work/follows.txt"
printf '# keep\r\n@SomeOne\r\nfriend\r\n' > "$E2E/work/keep.txt"
e2e follow-audit --from follows.txt --exclude keep.txt -y
assert_eq "follow-audit --from never unfollows an excluded login" "DELETE user/following/other" "$(cat "$E2E/log")"
e2e follow-audit --from follows.txt --limit 1 -y
assert_eq "follow-audit --from refuses filters it would ignore" "0 writes, exit 1" "${writes} writes, exit ${rc}"
e2e gist --from gists.txt --empty -y
assert_eq "gist --from refuses filters it would ignore" "0 writes, exit 1" "${writes} writes, exit ${rc}"

# invite-cleanup: --repo, --org and --older-than narrow what is accepted.
jq -n --arg d "$old" '[{id: 1, repository: {full_name: "friend/project"}, inviter: {login: "friend"}, permissions: "write", created_at: $d},
  {id: 2, repository: {full_name: "Team/tool"}, inviter: {login: "boss"}, permissions: "write", created_at: $d}]' > "$E2E/data/user_repository_invitations.json"
echo '[{"state":"pending","role":"member","organization":{"login":"team"}},{"state":"pending","role":"member","organization":{"login":"stranger"}}]' \
  > "$E2E/data/user_memberships_orgs.json"
invites_accepted() { e2e invite-cleanup --accept -y "$@"; paste -sd, - < "$E2E/log"; }
assert_eq "invite-cleanup --repo accepts that repository only" "PATCH user/repository_invitations/1" "$(invites_accepted --repo friend/project)"
assert_eq "invite-cleanup --org accepts that organization only" "PATCH user/repository_invitations/2,PATCH user/memberships/orgs/team" "$(invites_accepted --org team)"
assert_eq "invite-cleanup --older-than leaves an invitation without a date" "PATCH user/repository_invitations/1,PATCH user/repository_invitations/2" "$(invites_accepted --older-than 30)"
assert_eq "invite-cleanup without a filter accepts them all" "4" "$(invites_accepted | tr , '\n' | wc -l | tr -d ' ')"

# cleanup-forks --no-verify: shown, counted and deleted are the same list.
printf '# a comment\nme/a  # note\n\nme/b\n' > "$E2E/work/forks.txt"
e2e cleanup-forks --from forks.txt --no-verify -y
assert_eq "cleanup-forks --no-verify deletes the listed names" "repo delete me/a --yes,repo delete me/b --yes" "$(paste -sd, - < "$E2E/log")"
assert_match "and shows them" " me/a.* me/b" "$(printf '%s' "$output" | tr '\n' ' ')"

e2e cleanup-forks --from forks.txt --no-verify --out --dry-run -y
assert_eq "a forgotten file name does not turn a dry run into a deletion" "0 writes, exit 1" "${writes} writes, exit ${rc}"

# notifications: --limit limits what is marked, and so does the listing time.
jq -n --arg d "$old" '[range(3) | {id: "\(.)", reason: "mention", unread: true, updated_at: $d, subject: {type: "Issue", title: "t"}, repository: {full_name: "me/r"}}]' > "$E2E/data/notifications.json"
e2e notifications --mark-read --limit 2 -y
assert_eq "notifications --limit marks only what it listed" "PATCH notifications/threads/0,PATCH notifications/threads/1" "$(paste -sd, - < "$E2E/log")"
assert_match "and says it was cut" "limited to 2 of 3" "$output"
e2e notifications --mark-read -y
assert_eq "notifications marks a full list in one request" "PUT notifications" "$(cat "$E2E/log")"

# bulk-merge: GitHub refuses the merge if the PR moved since it was listed.
jq 'map(. + {mergeable: "MERGEABLE", mergeStateStatus: "CLEAN", title: "Bump a from 1.0.0 to 1.0.1"}) | .[:1]' "$E2E/work/pr_list.json" > "$E2E/data/pr_list.json"
e2e bulk-merge --repo me/r0 -y
assert_eq "bulk-merge merges the commit it listed" "pr merge 1 --repo me/r0 --squash --match-head-commit s1" "$(cat "$E2E/log")"
jq '.[0] as $p | [["BLOCKED", 1], ["BEHIND", 2], ["HAS_HOOKS", 3], ["UNSTABLE", 4]] | map(. as $s | $p | .mergeStateStatus = $s[0] | .number = $s[1])' \
  "$E2E/data/pr_list.json" > "$E2E/work/states.json" && mv "$E2E/work/states.json" "$E2E/data/pr_list.json"
e2e bulk-merge --repo me/r0 --no-checks -y
assert_eq "bulk-merge --no-checks goes past the states it never merges" "3 4, exit 0" \
  "$(sed 's/^pr merge \([0-9]*\) .*/\1/' "$E2E/log" | paste -sd' ' -), exit ${rc}"
cp "$E2E/work/pr_list.json" "$E2E/data/pr_list.json"

# download and mirror never remove what they did not create.
echo '{"nameWithOwner":"me/x","visibility":"PUBLIC","diskUsage":1}' > "$E2E/data/repo_view.json"
mkdir -p "$E2E/work/d/me/x.part"; echo unsaved > "$E2E/work/d/me/x.part/notes"
export E2E_GIT_FAIL='^clone'
e2e download --repo me/x --checkout --dir d -y
assert_eq "download keeps a neighbour named like its old temporary folder" "exit 2, unsaved" "exit ${rc}, $(cat "$E2E/work/d/me/x.part/notes" 2>&1)"
assert_eq "and leaves nothing of a failed clone" "x.part" "$(ls -A "$E2E/work/d/me")"
unset E2E_GIT_FAIL
e2e download --repo me/x --checkout --dir d -y
assert_eq "download moves a complete clone into place" "x x.part" "$(ls -A "$E2E/work/d/me" | paste -sd' ' -)"

mkdir -p "$E2E/work/d2/me"; echo notes > "$E2E/work/d2/me/x"
e2e download --repo me/x --checkout --dir d2 -y
assert_eq "download keeps a file that has the name of a repository" "exit 2, notes" "exit ${rc}, $(cat "$E2E/work/d2/me/x" 2>&1)"

mkdir -p "$E2E/work/m/r0.git"; echo mine > "$E2E/work/m/r0.git/HEAD"
jq '. + {name: "r0"}' "$E2E/data/repos_me_r0.json" > "$E2E/work/r0.json" && mv "$E2E/work/r0.json" "$E2E/data/repos_me_r0.json"
E2E_FAIL='^repo clone'; export E2E_FAIL
e2e mirror --repo me/r0 --dir m --target 'git@example.invalid:org/{name}.git' -y
assert_eq "mirror keeps an existing repository and reports the failure" "exit 2, mine" "exit ${rc}, $(cat "$E2E/work/m/r0.git/HEAD" 2>&1)"
unset E2E_FAIL
e2e mirror --repo me/r0 --dir m --target 'https://bot:DUMMY@example.invalid/org/{name}.git' -y
assert_eq "mirror pushes, and keeps it all the same" "exit 0, git push --mirror https://bot:DUMMY@example.invalid/org/r0.git, mine, r0.git" \
  "exit ${rc}, $(cat "$E2E/log"), $(cat "$E2E/work/m/r0.git/HEAD"), $(ls -A "$E2E/work/m")"
assert_eq "mirror keeps the credentials of its target off the screen" "0" "$(printf '%s' "$output" | grep -c DUMMY || true)"

# webhook-audit: a URL can be a credential, and any 2xx is a success.
jq -n '[{id: 5, active: true, config: {url: "https://user:DUMMY@x.test/a?token=DUMMY&plain#DUMMY"}, events: ["push"], last_response: {code: 204}},
        {id: 6, active: true, config: {url: "https://x.test/b"}, events: [], last_response: {code: 500}},
        {id: 7, active: false, config: {url: "https://x.test/c"}, events: [], last_response: {code: 200}},
        {id: 8, active: true, config: {url: "https://x.test/d"}, events: [], last_response: {code: null}}]' > "$E2E/data/repos_me_h_hooks.json"
e2e webhook-audit --repo me/h -v
assert_eq "webhook-audit prints no credential" "0" "$(printf '%s' "$output" | grep -c DUMMY || true)"
assert_match "webhook-audit still names the endpoint" "https://[*]{3}@x.test/a[?]token=[*]{3}&[*]{3}#[*]{3}" "$output"
assert_match "webhook-audit counts a 204 as a success" "Inactive/failing: +2" "$output"
assert_eq "a Slack URL is masked after /services/" "https://hooks.slack.com/services/***/***/***" "$(redact_url https://hooks.slack.com/services/T0/B0/abc path)"
assert_eq "a long random segment is masked" "https://x.test/v1/***/run" "$(redact_url https://x.test/v1/a1b2c3d4e5f6a7b8c9d0/run path)"
assert_eq "an ordinary path stays readable" "https://ci.test:8443/generic-webhook-trigger/invoke" "$(redact_url https://ci.test:8443/generic-webhook-trigger/invoke path)"
assert_eq "an SSH target is left as it is" "git@gitlab.com:org/{name}.git" "$(redact_url 'git@gitlab.com:org/{name}.git')"

# activity-report: both dates count, and a partial search says so.
cp "$E2E/data/repo_list.json" "$E2E/work/"
echo '[{"nameWithOwner":"me/a","pushedAt":"2025-06-30T22:00:00Z"},{"nameWithOwner":"me/b","pushedAt":"2026-01-05T00:00:00Z"},{"nameWithOwner":"me/c","pushedAt":"2025-01-01T00:00:00Z"}]' > "$E2E/data/repo_list.json"
echo '{"total_count":4,"incomplete_results":true}' > "$E2E/data/search_issues.json"
report() { (cd "$E2E/work" && E2E="$E2E" PATH="$E2E/bin:$PATH" "$BASH" "$SCRIPT_PATH" activity-report --since 2025-06-01 --until 2025-06-30 "$@" 2>"$E2E/err"); }
assert_eq "activity-report respects --until and flags partial results" '{"total":3,"active":1,"pushed_later":1} true 4' \
  "$(report --format json | jq -r '"\(.repos | tojson) \(.incomplete_results) \(.pull_requests.opened)"')"
assert_match "and warns about them" "counts are too low" "$(cat "$E2E/err")"
echo '{"total_count":4,"incomplete_results":false}' > "$E2E/data/search_issues.json"
assert_eq "activity-report is silent about a complete search" "incomplete_results,false|" "$(report --format csv | tail -n 1)|$(cat "$E2E/err")"
mv "$E2E/work/repo_list.json" "$E2E/data/"

# traffic: a day is recorded once, so only when it is over.
traffic_days() { jq -n --arg k "$1" '[range(9; -1; -1) | (now - . * 86400) | strftime("%Y-%m-%dT00:00:00Z")] | {($k): map({timestamp: ., count: 1, uniques: 1})}'; }
traffic_days views > "$E2E/data/repos_me_r0_traffic_views.json"; traffic_days clones > "$E2E/data/repos_me_r0_traffic_clones.json"
e2e traffic --repo me/r0 --format csv --out traffic.csv --append
assert_eq "traffic --append leaves out the current day" "9 rows, 0 today" \
  "$(($(count_lines "$E2E/work/traffic.csv") - 1)) rows, $(grep -c "$(date -u +%Y-%m-%d)" "$E2E/work/traffic.csv" || true) today"
sed -i.bak '$d' "$E2E/work/traffic.csv"
e2e traffic --repo me/r0 --format csv --out traffic.csv --append
assert_match "traffic --append adds a day once it is over" "Appended 1 new" "$output"

# backup: what could not be saved is retried, and never passes for complete.
echo '{"full_name":"me/b"}' > "$E2E/data/repos_me_b.json"
for a in issues pulls issues_comments pulls_comments labels milestones; do echo '[]' > "$E2E/data/repos_me_b_${a}.json"; done
echo '[{"tag_name":"v1","assets":[{"id":7,"name":"tool.bin","size":7},{"id":8,"name":"short.bin","size":999}]}]' > "$E2E/data/repos_me_b_releases.json"
echo '"other"' > "$E2E/data/repos_me_b_releases_assets_8.json"
e2e backup --repo me/b --no-git --out bk
e2e backup --verify bk
assert_eq "backup --verify passes a complete backup" "0" "$rc"
e2e backup --repo me/b --assets --no-git --out bk --resume
assert_match "backup --resume goes back for assets it was not asked for before" "PARTIAL.*me/b" "$output"
assert_eq "a download that stops short is not kept" "" "$(ls -A "$E2E/work/bk/me/b/releases/v1")"
e2e backup --verify bk
assert_eq "backup --verify refuses a backup without its assets" "exit 2, me/b (assets)" "exit ${rc}, $(printf '%s\n' "$output" | sed -n 's/^ *INCOMPLETE //p')"
echo '"asset"' > "$E2E/data/repos_me_b_releases_assets_7.json"
echo '[{"tag_name":"v1","assets":[{"id":7,"name":"tool.bin","size":8}]}]' > "$E2E/data/repos_me_b_releases.json"
e2e backup --repo me/b --assets --no-git --out bk --resume
assert_match "backup --resume retries them" "OK.*me/b" "$output"
e2e backup --verify bk
assert_eq "backup --verify then passes" "0" "$rc"
e2e backup --repo me/b --assets --no-git --out bk --resume
assert_match "and --resume has nothing left to do" "SKIP.*me/b" "$output"
echo changed > "$E2E/work/bk/me/b/releases/v1/tool.bin"
e2e backup --verify bk
assert_match "backup --verify covers the assets" "MISMATCH .*tool.bin" "$output"
# A journal written before assets were tracked calls that repository done.
echo '{"nwo":"me/b","status":"ok","backed_up_at":"x","files":[],"artifacts":{}}' > "$E2E/work/bk/.repos.jsonl"
rm "$E2E/work/bk/me/b/releases/v1/tool.bin"
e2e backup --repo me/b --assets --no-git --out bk --resume
assert_eq "an old journal does not hide missing assets" "\"asset\"" "$(cat "$E2E/work/bk/me/b/releases/v1/tool.bin")"
# A feature turned off (410) is not a failure.
rm "$E2E/data/repos_me_b_issues.json"
E2E_FAIL='GET repos/me/b/issues[?]' E2E_ERROR='Issues are disabled for this repo (HTTP 410)'; export E2E_FAIL E2E_ERROR
e2e backup --repo me/b --no-git --out bk2
assert_match "a disabled feature leaves a backup complete" "OK.*me/b" "$output"
unset E2E_FAIL E2E_ERROR
echo '[]' > "$E2E/data/repos_me_b_issues.json"
# Git data: a failed clone keeps the previous copy, bundle or mirror.
e2e backup --repo me/b --no-metadata --mirror --out bk3
echo first > "$E2E/work/bk3/me/b/repo.git/HEAD"
E2E_FAIL='^repo clone'; export E2E_FAIL
e2e backup --repo me/b --no-metadata --mirror --out bk3
unset E2E_FAIL
assert_eq "a failed mirror keeps the previous one" "exit 2, first, repo.git" "exit ${rc}, $(cat "$E2E/work/bk3/me/b/repo.git/HEAD"), $(ls -A "$E2E/work/bk3/me/b")"
e2e backup --repo me/b --no-metadata --mirror --out bk3
assert_eq "a new mirror replaces it" "exit 0, ref, repo.git" "exit ${rc}, $(cat "$E2E/work/bk3/me/b/repo.git/HEAD"), $(ls -A "$E2E/work/bk3/me/b")"
echo '[{"id":"g1"}]' > "$E2E/data/gists.json"
export E2E_GIT_FAIL='gist.github.com'
e2e backup --repo me/b --no-git --gists --out bk4
e2e backup --verify bk4
assert_eq "backup --verify reports gists that were not saved" "exit 2, gists (1 not saved)" "exit ${rc}, $(printf '%s\n' "$output" | sed -n 's/^ *INCOMPLETE //p')"
unset E2E_GIT_FAIL
e2e backup --repo me/b --no-git --gists --resume --out bk4
e2e backup --verify bk4
assert_eq "a resumed run saves them" "exit 0, gist.bundle" "exit ${rc}, $(ls -A "$E2E/work/bk4/gists/g1")"

# A relative --out, the default, is not looked up inside the clone.
e2e backup --repo me/b --no-metadata --out bk5
assert_eq "backup saves the git history in a relative directory" "exit 0, repo.bundle" "exit ${rc}, $(ls -A "$E2E/work/bk5/me/b")"

# Without --resume, everything is saved again.
export E2E_WIKI=yes
e2e backup --repo me/b --no-metadata --gists --out bk6
echo old > "$E2E/work/bk6/me/b/wiki.bundle"; echo old > "$E2E/work/bk6/gists/g1/gist.bundle"
e2e backup --repo me/b --no-metadata --gists --out bk6
assert_eq "a new backup refreshes the wiki and the gists" "0" "$(cat "$E2E/work/bk6/me/b/wiki.bundle" "$E2E/work/bk6/gists/g1/gist.bundle" | grep -c old || true)"
unset E2E_WIKI

# A refresh that failed is not made up for by the copy it was to replace.
e2e backup --repo me/b --mirror --out bk7
E2E_FAIL='^repo clone|GET repos/me/b/labels'; export E2E_FAIL
e2e backup --repo me/b --mirror --out bk7
e2e backup --repo me/b --mirror --out bk7 --resume
unset E2E_FAIL
assert_match "backup --resume does not take the previous copy for a refreshed one" "PARTIAL.*me/b" "$output"
e2e backup --verify bk7
assert_eq "and --verify names what is behind" "exit 2, me/b (labels, git)" "exit ${rc}, $(printf '%s\n' "$output" | sed -n 's/^ *INCOMPLETE //p')"
e2e backup --repo me/b --mirror --out bk7 --resume
assert_match "backup --resume then refreshes it" "OK.*me/b" "$output"
e2e backup --verify bk7
assert_eq "and the backup is complete" "0" "$rc"

# --verify reads the backup it is given, wherever it is now.
e2e backup --repo me/b --no-git --out bk8
mkdir "$E2E/work/moved"; cp -R "$E2E/work/bk8" "$E2E/work/moved/copy"
echo damaged > "$E2E/work/moved/copy/me/b/issues.json"
e2e backup --verify moved/copy
assert_eq "backup --verify sees a damaged copy" "exit 2, moved/copy/me/b/issues.json" "exit ${rc}, $(printf '%s\n' "$output" | sed -n 's/^ *MISMATCH *//p')"
mv "$E2E/work/bk8" "$E2E/work/moved/bk8"
e2e backup --verify moved/bk8
assert_eq "backup --verify passes a backup that moved" "0" "$rc"

# What has no checksum in the manifest has to be there all the same.
e2e backup --repo me/b --no-metadata --mirror --gists --out bk9
e2e backup --verify bk9
assert_eq "backup --verify passes a mirror and gists" "0" "$rc"
rm -rf "$E2E/work/bk9/me/b/repo.git" "$E2E/work/bk9/gists/g1/gist.bundle"
e2e backup --verify bk9
assert_eq "backup --verify reports them once gone" "exit 2, bk9/me/b/repo.git bk9/gists/g1/gist.bundle" \
  "exit ${rc}, $(printf '%s\n' "$output" | sed -n 's/^ *MISSING *//p' | paste -sd' ' -)"

# A checksum file uploaded again has the size of the first one.
echo '[{"tag_name":"v1","assets":[{"id":7,"name":"sums","size":8}]}]' > "$E2E/data/repos_me_b_releases.json"
e2e backup --repo me/b --assets --no-git --out bk10
echo '"ASSET"' > "$E2E/data/repos_me_b_releases_assets_9.json"
echo '[{"tag_name":"v1","assets":[{"id":9,"name":"sums","size":8}]}]' > "$E2E/data/repos_me_b_releases.json"
e2e backup --repo me/b --assets --no-git --out bk10
assert_eq "backup downloads an asset replaced by one of the same size" '"ASSET"' "$(cat "$E2E/work/bk10/me/b/releases/v1/sums")"

# A repository configured with the other extension Dependabot reads has enough.
echo '{}' > "$E2E/data/repos_me_r0_contents_.github_dependabot.yaml.json"
e2e dependabot-enable -y
assert_eq "dependabot-enable adds nothing beside a dependabot.yaml" "PUT repos/me/r1/contents/.github/dependabot.yml" "$(cat "$E2E/log")"
rm "$E2E/data/repos_me_r0_contents_.github_dependabot.yaml.json"

# A license names its owner and its year, as the button on GitHub does.
cp "$E2E/data/repo_list.json" "$E2E/work/repo_list.json"
jq 'map(.licenseInfo = null)' "$E2E/work/repo_list.json" > "$E2E/data/repo_list.json"
echo '{"login":"me","name":"Me & \\1 Co"}' > "$E2E/data/users_me.json"
echo '{"body":"Copyright (c) [year] [fullname]\n[project] [projecturl]\nThe rest\n"}' > "$E2E/data/licenses_X.json"
e2e license-check --add --template X -y
assert_eq "license-check fills the placeholders" \
  "Copyright (c) $(date +%Y) Me & \\1 Co|r0 https://github.com/me/r0|The rest" \
  "$(sed -n 's/^content=//p' "$E2E/fields" | head -n 1 | jq -Rr '@base64d' | paste -sd'|' -)"
echo '{"login":"me","name":null}' > "$E2E/data/users_me.json"
e2e license-check --add --template X -y
assert_match "license-check signs with the login when there is no name" "[0-9]{4} me\$" \
  "$(sed -n 's/^content=//p' "$E2E/fields" | head -n 1 | jq -Rr '@base64d' | head -n 1)"
echo '{"body":"Copyright (c) [year] [fullname] ([email])\n"}' > "$E2E/data/licenses_X.json"
e2e license-check --add --template X -y
assert_eq "license-check refuses a template it cannot fill" "0 writes, exit 1" "${writes} writes, exit ${rc}"
mv "$E2E/work/repo_list.json" "$E2E/data/repo_list.json"

# The gists follow the same rule.
echo '[{"id":"g1"}]' > "$E2E/data/gists.json"
e2e backup --repo me/b --no-git --gists --out bk11
echo old > "$E2E/work/bk11/gists/g1/gist.bundle"
export E2E_GIT_FAIL='gist.github.com'
e2e backup --repo me/b --no-git --gists --out bk11
e2e backup --repo me/b --no-git --gists --out bk11 --resume
e2e backup --verify bk11
assert_eq "backup --resume does not take the previous copy of a gist for a refreshed one" "exit 2, gists (1 not saved)" \
  "exit ${rc}, $(printf '%s\n' "$output" | sed -n 's/^ *INCOMPLETE //p')"
unset E2E_GIT_FAIL
e2e backup --repo me/b --no-git --gists --out bk11 --resume
assert_eq "backup --resume then refreshes the gist" "0, gist.bundle" \
  "$(grep -c old "$E2E/work/bk11/gists/g1/gist.bundle" || true), $(ls -A "$E2E/work/bk11/gists/g1")"

# clone-org --pull never touches the repository around a plain directory, and
# says what keeps a checkout from being updated.
cp "$E2E/data/repo_list.json" "$E2E/work/repo_list.json"
jq 'map(.sshUrl = "git@github.com:\(.nameWithOwner).git")' "$E2E/work/repo_list.json" > "$E2E/data/repo_list.json"
mkdir -p "$E2E/work/repos/r0/.git" "$E2E/work/repos/r1"
e2e clone-org --user me --dir repos --pull -y
assert_match "clone-org --pull updates a checkout" "PULLED +me/r0" "$output"
assert_match "clone-org --pull leaves a plain directory alone" "FAILED +me/r1 \(not a git checkout" "$output"
rmdir "$E2E/work/repos/r1"
E2E_GIT_FAIL='^pull' E2E_GIT_ERROR='error: Your local changes to the following files would be overwritten by merge:'; export E2E_GIT_FAIL E2E_GIT_ERROR
e2e clone-org --user me --dir repos --pull -y
assert_match "clone-org --pull says that local changes are in the way" "FAILED +me/r0 \(local changes" "$output"
E2E_GIT_ERROR='fatal: Not possible to fast-forward, aborting.'
e2e clone-org --user me --dir repos --pull -y
assert_match "clone-org --pull says that there are local commits" "FAILED +me/r0 \(local commits" "$output"
unset E2E_GIT_FAIL E2E_GIT_ERROR
mv "$E2E/work/repo_list.json" "$E2E/data/repo_list.json"

# Every run cleans up behind itself.
assert_eq "no temporary file is left behind" "" "$(ls -A "$E2E/tmp")"

rm -rf "$E2E"
echo ""

# ── 10. Script syntax check ─────────────────────────────────────────────────
echo -e "${BOLD}10. Script integrity${NC}"

bash -n "$SCRIPT_PATH" 2>/dev/null && syntax_ok=0 || syntax_ok=1
assert_exit_code "bash -n syntax check passes" 0 $syntax_ok

# Verify need_arg is present in all shift 2 lines
shift2_total=$(grep -c 'shift 2 ;;' "$SCRIPT_PATH")
needarg_total=$(grep -c 'need_arg.*shift 2 ;;' "$SCRIPT_PATH")
assert_eq "all shift-2 cases have need_arg guard (${needarg_total}/${shift2_total})" "$shift2_total" "$needarg_total"

# Verify no local variables in EXIT traps
bad_traps=$(grep -c "trap.*rm.*\"\$[a-z]" "$SCRIPT_PATH" || true)
assert_eq "no traps referencing bare local vars" "0" "$bad_traps"

# Confirmations must go through confirm(); the only `read -rp` left is its own.
raw_prompts=$(grep -c 'read -rp' "$SCRIPT_PATH" || true)
assert_eq "no hand-rolled confirmation prompts" "1" "$raw_prompts"

# Repo deletion is irreversible: keep it to a single, reviewable call site.
delete_sites=$(grep -c 'gh repo delete' "$SCRIPT_PATH" || true)
assert_eq "exactly one 'gh repo delete' call site" "1" "$delete_sites"

# The original bug: GNU `date --iso-8601=seconds` emits `+00:00` where BSD
# emits `Z`. Every consumer compares lexicographically against GitHub's `Z`
# timestamps and `+` sorts before `Z`, so results were skewed on Linux only.
iso_flag=$(grep -c -- '--iso-8601' "$SCRIPT_PATH" || true)
assert_eq "no --iso-8601 date formatting" "0" "$iso_flag"

# ISO-8601 `Z` timestamps come from exactly two places: the two branches of
# cutoff_date (N units ago) and `date -u` for "now". Anything else would be a
# new hand-rolled, platform-dependent date computation.
# `+FORMAT` produces a timestamp; `-jf FORMAT` parses one, so only the former
# counts as date arithmetic.
produced=$(grep -c 'date .*+"\?%Y-%m-%dT%H:%M:%SZ' "$SCRIPT_PATH" | tr -d ' ')
now_stamps=$(grep -c 'date -u +%Y-%m-%dT%H:%M:%SZ' "$SCRIPT_PATH" | tr -d ' ')
assert_eq "ISO-Z arithmetic lives only in cutoff_date" "2" "$((produced - now_stamps))"

# Every dispatched command must have a matching usage function.
missing_usage=0
while IFS= read -r fn; do
  grep -q "^${fn%_main}_usage()" "$SCRIPT_PATH" || { missing_usage=$((missing_usage + 1)); echo "       no usage for $fn"; }
done < <(grep -oE 'cmd_[a-z_]+_main' "$SCRIPT_PATH" | sort -u)
assert_eq "every command has a usage function" "0" "$missing_usage"

# The agent skill lists every command, no other, and stays short.
SKILL="$(dirname "$SCRIPT_PATH")/skills/github-helpers/SKILL.md"
assert_eq "SKILL.md lists exactly the dispatched commands" \
  "$(grep -oE 'cmd_[a-z_]+_main "' "$SCRIPT_PATH" | sed 's/^cmd_//; s/_main "$//' | tr _ - | sort -u)" \
  "$(sed -nE 's/^\| `([a-z-]+)`.*/\1/p' "$SKILL" | sort -u)"
assert_eq "SKILL.md stays under 10 KB" "yes" "$([ "$(wc -c < "$SKILL")" -lt 10240 ] && echo yes || echo no)"
desc_len=$(sed -n 's/^description: //p' "$SKILL" | wc -m | tr -d ' ')
assert_eq "SKILL.md description stays under 400 characters" "yes" "$([ "$desc_len" -le 401 ] && echo yes || echo "$desc_len")"

# New commands must not install their own EXIT trap: it would replace the
# global tmp_cleanup one and leak every file allocated through tmp_new.
own_traps=$(grep -c "trap .* EXIT" "$SCRIPT_PATH" || true)
assert_eq "a single EXIT trap" "1" "$own_traps"

echo ""

# ── Results ──────────────────────────────────────────────────────────────────
echo -e "${DIM}─────────────────────────────────────────────${NC}"
if [ "$FAIL" -eq 0 ]; then
  echo -e "${GREEN}${BOLD}All ${TOTAL} tests passed!${NC}"
else
  echo -e "${RED}${BOLD}${FAIL}/${TOTAL} tests failed${NC}"
fi

exit "$FAIL"
