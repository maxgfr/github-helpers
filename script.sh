#!/usr/bin/env bash
set -euo pipefail

# =============================================================================
# github-helpers — GitHub maintenance toolkit
# Subcommands:
#   Cleanup & maintenance: unstar, cleanup-forks (forks), sync-forks,
#     cleanup-branches, archive-repos, release-cleanup, pr-cleanup,
#     cleanup-packages, packages (pkgs), stale-issues, cache-cleanup, artifact-cleanup,
#     run-cleanup, gist (gists), notifications (notifs), invite-cleanup
#   Audit & visibility: repo-audit (audit), stats, workflow-status (ci),
#     secret-audit, license-check, vulnerability-check, branch-protection,
#     webhook-audit, collaborator-audit, activity-report, traffic, org-audit,
#     follow-audit (follow), inbox (recap), branches (branch-status),
#     status
#   Bulk operations: clone-org, bulk-topic, sync-labels, export-stars,
#     rename-default-branch, dependabot-enable, mirror, bulk-settings,
#     repo-template, bulk-merge, backup, download (dl)
# =============================================================================

VERSION="1.10.7"

# ── Colors ───────────────────────────────────────────────────────────────────
RED=$'\033[0;31m'
GREEN=$'\033[0;32m'
YELLOW=$'\033[1;33m'
CYAN=$'\033[0;36m'
BOLD=$'\033[1m'
DIM=$'\033[2m'
NC=$'\033[0m'

# ── Auto-detect: disable colors if not a TTY or NO_COLOR is set ─────────────
# See https://no-color.org/
if [ ! -t 1 ] || [ "${NO_COLOR:-}" != "" ]; then
  RED='' GREEN='' YELLOW='' CYAN='' BOLD='' DIM='' NC=''
fi

disable_colors() {
  RED='' GREEN='' YELLOW='' CYAN='' BOLD='' DIM='' NC=''
}

# ── Shared state ─────────────────────────────────────────────────────────────
AUTO_YES=false
VERBOSE=false
DRY_RUN=false

# =============================================================================
# SHARED UTILITIES
# =============================================================================

die() {
  echo -e "${RED}Error: $1${NC}" >&2
  exit 1
}

need_arg() {
  [ -n "${2:-}" ] || die "$1 requires a value"
  # "--out --dry-run": the file name was forgotten, and --dry-run would be lost.
  if [[ "$2" =~ ^--[a-z][a-z-]*$ ]]; then die "$1 requires a value, not the option $2"; fi
}

# gh_is_write <gh args...> — 0 when the call changes something on GitHub.
gh_is_write() {
  case "${2:-}" in
    delete|archive|edit|close|comment|merge|create|rename|sync) [ "$1" != api ] && return 0 ;;
  esac
  [ "${1:-}" = api ] || return 1
  local method="" fields=false path=""
  shift
  while [ $# -gt 0 ]; do
    case "$1" in
      -X|--method)                              method="${2:-}"; shift ;;
      -f|-F|--field|--raw-field|--input)        fields=true; shift ;;
      -q|--jq|-H|--header|-t|--template|--cache) shift ;;
      -*) ;;
      *) path="$1" ;;
    esac
    [ $# -gt 0 ] && shift
  done
  [ "$path" != graphql ] || return 1   # queries only: this script sends no mutation
  if [ -n "$method" ]; then
    [ "$method" != GET ]
  else
    $fields                            # gh api switches to POST when given fields
  fi
}

# Every gh call goes through here. Commands stop before their writes under
# --dry-run; this is the backstop for the one that forgets.
gh() {
  if $DRY_RUN && gh_is_write "$@"; then
    echo "dry run: refused gh $*" >&2
    return 1
  fi
  command gh "$@"
}

preflight_tools() {
  if ! type -P gh &>/dev/null; then
    die "gh CLI is required (https://cli.github.com)"
  fi
  if ! command -v jq &>/dev/null; then
    die "jq is required (brew install jq)"
  fi
}

preflight_check() {
  preflight_tools
  if ! gh auth status &>/dev/null; then
    auth_failure_die
  fi
}

# rate_limit_note — a sentence when the REST core quota is exhausted, nothing
# otherwise. GET /rate_limit does not count against the quota, so asking is free.
rate_limit_note() {
  local reset
  reset=$(gh api rate_limit --jq \
    'select(.resources.core.remaining == 0) | .resources.core.reset | strflocaltime("%H:%M")' \
    2>/dev/null) || return 0
  [ -n "$reset" ] || return 0
  echo "GitHub API rate limit exhausted (resets at ${reset}). Your login is fine: wait for the reset."
}

# gh auth status fails for three different reasons: no token, an exhausted rate
# limit (GitHub answers 403 and gh reports the token as invalid), or a token
# that is really rejected. Telling them apart saves a pointless re-login.
auth_failure_die() {
  local note
  if ! gh auth token &>/dev/null; then
    die "not logged in. Run 'gh auth login' first."
  fi
  note=$(rate_limit_note)
  if [ -n "$note" ]; then
    die "$note"
  fi
  die "gh could not validate its token (rejected, or GitHub unreachable). Run 'gh auth status' for details."
}

get_username() {
  local user note
  user=$(gh api user -q '.login' 2>/dev/null)
  if [ -z "$user" ]; then
    note=$(rate_limit_note)
    if [ -n "$note" ]; then
      die "$note"
    fi
    die "could not detect authenticated user"
  fi
  echo "$user"
}

warn() {
  echo -e "${YELLOW}Warning: $1${NC}" >&2
}

# tsv_fields < TSV — turn tabs into \x1f for `IFS=$'\x1f' read`. Tab is IFS
# whitespace, so read merges the tabs around an empty field and every later
# column moves left. Use it whenever a column other than the last can be empty.
tsv_fields() { tr '\t' '\037'; }

# count_lines <file> — number of non-blank lines, always a single integer.
# `grep -c '.' f || echo 0` is wrong: on an empty file grep prints 0 AND exits
# 1, so the fallback fires too and the caller gets "0\n0".
count_lines() {
  [ -f "$1" ] || { printf '0'; return 0; }
  awk 'NF {n++} END {printf "%d", n + 0}' "$1"
}

# ── Temp file registry ───────────────────────────────────────────────────────
# One EXIT trap for the whole script. New commands must NOT install their own
# EXIT trap (it would replace this one); they allocate through tmp_new instead.
# The directory is created here and not in tmp_new, which runs inside $(…): a
# variable set there would be lost, and the file never removed.
TMP_DIR=$(mktemp -d "${TMPDIR:-/tmp}/github-helpers.XXXXXX")
PART_DIR=""

tmp_new() {
  mktemp "${TMP_DIR}/f.XXXXXX"
}

tmp_cleanup() {
  part_drop
  rm -rf "$TMP_DIR"
}

trap tmp_cleanup EXIT

# ── Filling a directory that may already exist ───────────────────────────────
# A clone is written in a directory mktemp has just created next to its
# destination, so no existing path is ever removed to make room for it, and it
# moves into place only once complete. Call part_new outside $(…): it returns
# its path in PART_DIR.
part_new() {
  local parent
  parent=$(dirname "$1")
  mkdir -p "$parent" && PART_DIR=$(mktemp -d "${parent}/.github-helpers.XXXXXX")
}

part_drop() {
  if [ -n "$PART_DIR" ]; then rm -rf "$PART_DIR"; fi
  PART_DIR=""
}

# part_install <name in PART_DIR> <destination> — the previous destination goes
# away only after the new one is in place.
part_install() {
  if [ -e "$2" ]; then
    mv "$2" "${PART_DIR}/.previous" || return 1
    if ! mv "${PART_DIR}/$1" "$2"; then
      mv "${PART_DIR}/.previous" "$2"
      return 1
    fi
  else
    mv "${PART_DIR}/$1" "$2" || return 1
  fi
  part_drop
}

# same_name <a> <b> — GitHub logins and repository names ignore case.
same_name() {
  [ "$(printf '%s' "$1" | tr '[:upper:]' '[:lower:]')" = "$(printf '%s' "$2" | tr '[:upper:]' '[:lower:]')" ]
}

# list_entries <file> — the entries of a review list or a whitelist: the first
# word of each line, without comments, blank lines and carriage returns.
list_entries() {
  tr -d '\r' < "$1" | sed 's/#.*//' | awk 'NF {print $1}'
}

# list_none <file> — nothing matched: the list an earlier preview left there is
# not the result of this one, and --from must not act on it.
list_none() {
  if [ -f "$1" ]; then : > "$1"; fi
}

# ── URLs ─────────────────────────────────────────────────────────────────────
# redact_url <url> — the URL without its credentials: user:password@, query
# values and fragment.
# redact_url <url> path — also masks the path segments that carry a token:
# those after /services/, /webhooks/, /hooks/… (Slack, Discord, Teams) and any
# long one that mixes in digits or capitals.
redact_url() {
  jq -rn --arg u "$1" --arg mode "${2:-}" '
    def mask_query: split("&") | map(if contains("=") then sub("=.*"; "=***") else "***" end) | join("&");
    def mask_path:
      split("/") | reduce .[] as $s ({out: [], after: false};
        if $s == "" then .out += [$s]
        elif .after or ($s | test("^[A-Za-z0-9_@.~+=%:-]{16,}$") and test("[0-9A-Z]")) then .out += ["***"]
        else .out += [$s] | .after = ($s | test("^(services|webhooks?|hooks?)$"; "i")) end)
      | .out | join("/");
    ($u | split("#")) as $f
    | ($f[0] | split("?")) as $q
    | ($q[0] | sub("(?<s>^[A-Za-z][A-Za-z0-9+.-]*://)[^/]*@"; "\(.s)***@")) as $base
    | (if $mode == "path" and ($base | test("^[A-Za-z][A-Za-z0-9+.-]*://"))
       then ($base | capture("^(?<root>[A-Za-z][A-Za-z0-9+.-]*://[^/]*)(?<path>.*)$") | .root + (.path | mask_path))
       else $base end)
      + (if ($q | length) > 1 then "?" + ($q[1:] | join("?") | mask_query) else "" end)
      + (if ($f | length) > 1 then "#***" else "" end)'
}

# ── Confirmation ─────────────────────────────────────────────────────────────
# confirm "<prompt>" — returns 0 to proceed, 1 to abort.
# Auto-proceeds under --yes and under --dry-run.
# ALWAYS call from a conditional context:  if ! confirm "..."; then ... fi
# A bare `confirm "..."` would trip `set -e` when the user declines.
confirm() {
  local prompt="${1:-Continue?}"
  if $DRY_RUN || $AUTO_YES; then
    return 0
  fi
  local reply=""
  read -rp "${prompt} [y/N] " reply || reply=""
  [[ "$reply" =~ ^[Yy]$ ]]
}

# ── Dates ────────────────────────────────────────────────────────────────────
# cutoff_date <n> <days|months|years> — ISO-8601 UTC timestamp, N units ago.
# BSD (macOS) `date -v` first, GNU `date -d` fallback. Both emit the trailing
# `Z` form, so lexicographic comparison against GitHub timestamps is valid.
cutoff_date() {
  local n="${1:-}" unit="${2:-days}" suffix word
  case "$unit" in
    d|day|days)     suffix="d"; word="days"   ;;
    m|month|months) suffix="m"; word="months" ;;
    y|year|years)   suffix="y"; word="years"  ;;
    *) die "cutoff_date: unknown unit '${unit}' (use days, months or years)" ;;
  esac
  [[ "$n" =~ ^[0-9]+$ ]] || die "cutoff_date: '${n}' is not a whole number"
  if date -u -v-1d +%Y >/dev/null 2>&1; then
    date -u -v-"${n}${suffix}" +"%Y-%m-%dT%H:%M:%SZ"
  else
    date -u -d "${n} ${word} ago" +"%Y-%m-%dT%H:%M:%SZ"
  fi
}

# ── Sizes ────────────────────────────────────────────────────────────────────
# parse_size <str> — "100", "500K", "100MB", "1.5GiB" -> bytes (base 1024).
parse_size() {
  local input="${1:-}" num unit mult
  [ -n "$input" ] || die "parse_size: empty size"
  input="${input// /}"
  num="${input%%[A-Za-z]*}"
  unit="${input#"$num"}"
  [[ "$num" =~ ^[0-9]+([.][0-9]+)?$ ]] || die "parse_size: invalid size: $1"
  case "$(printf '%s' "$unit" | tr '[:lower:]' '[:upper:]')" in
    ""|B)     mult=1 ;;
    K|KB|KIB) mult=1024 ;;
    M|MB|MIB) mult=1048576 ;;
    G|GB|GIB) mult=1073741824 ;;
    T|TB|TIB) mult=1099511627776 ;;
    *) die "parse_size: unknown unit '${unit}' in '$1' (use B, KB, MB, GB, TB)" ;;
  esac
  LC_ALL=C awk -v n="$num" -v m="$mult" 'BEGIN { printf "%d\n", (n * m) }'
}

# human_bytes <n> — bytes -> "1.2 GB". LC_ALL=C so the decimal separator is a dot.
human_bytes() {
  local b="${1:-0}"
  [[ "$b" =~ ^[0-9]+$ ]] || { printf '0 B'; return 0; }
  LC_ALL=C awk -v b="$b" 'BEGIN {
    split("B KB MB GB TB PB", u, " ")
    i = 1
    while (b >= 1024 && i < 6) { b /= 1024; i++ }
    if (i == 1) printf "%d %s", b, u[i]
    else        printf "%.1f %s", b, u[i]
  }'
}

# ── Degraded access: note, continue, summarize ───────────────────────────────
SKIP_LOG=""
SKIP_COUNT=0
SKIP_HINT_SHOWN=false

skip_init() {
  SKIP_LOG=$(tmp_new)
  SKIP_COUNT=0
  SKIP_HINT_SHOWN=false
}

# skip_note <target> <reason> — record a non-fatal skip. Never aborts.
skip_note() {
  SKIP_COUNT=$((SKIP_COUNT + 1))
  [ -n "$SKIP_LOG" ] && printf '%s\t%s\n' "$1" "$2" >> "$SKIP_LOG"
  $VERBOSE && echo -e "    ${YELLOW}SKIP${NC} $1 ${DIM}($2)${NC}" >&2
  return 0
}

# scope_hint <scopes> — actionable hint, printed at most once per run.
# Deliberately not a pre-flight check: fine-grained PATs report no scopes at
# all, so pre-checking produces false negatives.
scope_hint() {
  $SKIP_HINT_SHOWN && return 0
  SKIP_HINT_SHOWN=true
  echo -e "  ${DIM}hint: gh auth refresh -h github.com -s $1${NC}" >&2
  return 0
}

print_skips() {
  # skip_note often runs inside $(…), where the increment dies with the
  # subshell. The log file survives, so it is the source of truth.
  [ -n "$SKIP_LOG" ] && SKIP_COUNT=$(count_lines "$SKIP_LOG")
  [ "${SKIP_COUNT:-0}" -eq 0 ] && return 0
  echo -e "  ${YELLOW}Skipped: ${BOLD}${SKIP_COUNT}${NC}" >&2
  cut -f2 "$SKIP_LOG" | sort | uniq -c | sort -rn | while read -r n reason; do
    echo -e "    ${DIM}${n}x ${reason}${NC}" >&2
  done
  if $VERBOSE; then
    echo -e "  ${DIM}Details:${NC}" >&2
    sed 's/^/    /' "$SKIP_LOG" >&2
  fi
  return 0
}

# ── GitHub API wrappers ──────────────────────────────────────────────────────
GH_RETRY_MAX="${GH_RETRY_MAX:-4}"      # total attempts
GH_RETRY_SLEEP="${GH_RETRY_SLEEP:-2}"  # seconds, doubled each attempt

# gh_api_retry <gh api args...>
# Behaves like `gh api`: stdout is the body, exit code is gh's.
# Retries only on secondary rate limits, 429/5xx and transport errors.
# Also retries GraphQL RATE_LIMITED, which arrives as HTTP 200 with an error
# in the body. Never swallows a real error: on give-up it re-emits the body on
# stdout (so partial GraphQL data stays usable) and gh's stderr on stderr.
gh_api_retry() {
  local attempt=1 rc out err errfile wait limited
  errfile=$(mktemp)
  while :; do
    rc=0
    out=$(gh api "$@" 2>"$errfile") || rc=$?
    limited=false
    case "$out" in *'"RATE_LIMITED"'*) limited=true ;; esac
    if [ "$rc" -eq 0 ] && ! $limited; then
      rm -f "$errfile"
      printf '%s' "$out"
      return 0
    fi
    err=$(cat "$errfile" 2>/dev/null || true)
    if [ "$attempt" -lt "$GH_RETRY_MAX" ] && { $limited || printf '%s' "$err" | grep -qiE \
        'secondary rate limit|rate limit|abuse detection|submitted too quickly|retry after|HTTP (429|50[0-4])|timeout|connection reset|unexpected EOF'; }; then
      wait=$(( GH_RETRY_SLEEP * (2 ** (attempt - 1)) ))
      warn "gh api transient failure (attempt ${attempt}/${GH_RETRY_MAX}); retrying in ${wait}s"
      sleep "$wait"
      attempt=$((attempt + 1))
      continue
    fi
    rm -f "$errfile"
    printf '%s' "$out"
    [ -n "$err" ] && printf '%s\n' "$err" >&2
    [ "$rc" -eq 0 ] && rc=1
    return "$rc"
  done
}

# gh_api_try <label> <gh api args...>
# stdout = body on success. Returns 1 after recording a skip on failure.
# ALWAYS call as:  json=$(gh_api_try "lbl" ...) || continue
gh_api_try() {
  local label="$1"; shift
  local body rc=0 errfile err reason
  errfile=$(mktemp)
  body=$(gh_api_retry "$@" 2>"$errfile") || rc=$?
  if [ "$rc" -eq 0 ]; then
    rm -f "$errfile"
    printf '%s' "$body"
    return 0
  fi
  err=$(cat "$errfile" 2>/dev/null || true)
  rm -f "$errfile"
  case "$err" in
    *SAML*|*saml*)              reason="SAML SSO not authorized for this org" ;;
    *"HTTP 401"*)               reason="not authenticated (401)" ;;
    *"HTTP 403"*|*Forbidden*)   reason="forbidden - missing scope or permission (403)" ;;
    *"HTTP 404"*|*"Not Found"*) reason="not found or no access (404)" ;;
    *"HTTP 410"*)               reason="feature disabled (410)" ;;
    *"HTTP 422"*)               reason="rejected (422) - ruleset or validation" ;;
    *"HTTP 5"*)                 reason="GitHub server error" ;;
    *)                          reason="request failed" ;;
  esac
  skip_note "$label" "$reason"
  return 1
}

# gh_paginate <label> <path> [jq-selector] — full pagination as one JSON array.
# The selector defaults to '.[]' for endpoints that return a bare array; pass
# e.g. '.artifacts[]' for the ones that wrap it in an object.
# Always include per_page=100 in <path>: --paginate does not raise gh's
# default page size of 30.
gh_paginate() {
  local label="$1" path="$2" selector="${3:-.[]}" raw
  raw=$(gh_api_try "$label" "$path" --paginate --jq "$selector") || return 1
  printf '%s' "$raw" | jq -s '.'
}

# gh_exists <label> <path> — 0 when the path exists, 1 when GitHub answers 404,
# 2 (recorded as a skip) when the answer is neither: an outage or a refusal is
# not an absence.
gh_exists() {
  local err rc=0
  err=$(gh_api_retry "$2" --silent 2>&1 >/dev/null) || rc=$?
  [ "$rc" -eq 0 ] && return 0
  case "$err" in *"HTTP 404"*) return 1 ;; esac
  skip_note "$1" "could not be checked"
  return 2
}

# gh_list <label> <gh issue|pr list args...> — the JSON list; on failure a skip
# is recorded and nothing is printed.
gh_list() {
  local label="$1"; shift
  gh "$@" 2>/dev/null || { skip_note "$label" "could not be listed"; return 1; }
}

# dry_run_stop <what> — ends a --from run under --dry-run, after the list was
# shown and before anything is asked or sent.
dry_run_stop() {
  $DRY_RUN || return 0
  echo -e "${YELLOW}DRY RUN — $1.${NC}"
  exit 0
}

# resolve_repo_list <target> <repo-or-empty> <limit> <label> -> file path
# Emits a temp file of nameWithOwner lines; gh_repos warns when it is capped.
resolve_repo_list() {
  local target="$1" single="$2" limit="$3" label="$4" f
  f=$(tmp_new)
  if [ -n "$single" ]; then
    printf '%s\n' "$single" > "$f"
  else
    list_repos "$target" "$limit" --no-archived > "$f" \
      || die "${label}: failed to list repos for ${target}"
  fi
  printf '%s' "$f"
}

# token_scopes — the token's comma-separated OAuth scopes; empty when GitHub
# does not say (fine-grained PAT / GitHub App). Costs one core request.
token_scopes() {
  gh api user -i 2>/dev/null | tr -d '\r' \
    | awk 'tolower($1) == "x-oauth-scopes:" { sub(/^[^:]*:[ ]*/, ""); print; exit }'
}

# require_scope <scope> — 0 if the token carries it, or if scopes are
# unknowable (fine-grained PAT / GitHub App emit no X-Oauth-Scopes header).
require_scope() {
  local want="$1" scopes
  scopes=$(token_scopes) || scopes=""
  [ -z "$scopes" ] && return 0
  case ",${scopes// /}," in
    *",${want},"*) return 0 ;;
    *) return 1 ;;
  esac
}

# ── Repo listing ─────────────────────────────────────────────────────────────
# "Everything", for the --limit of gh's list commands: they page through until
# the end, or until this number.
GH_ALL=1000000

# gh_repos <owner> <gh repo list flags...> — the JSON array of an owner's repos.
# gh answers --archived, --no-archived, --language, --topic and --visibility
# internal through GitHub's search, which stops at 1000 results without a word.
# The archive filter is therefore applied here when more are wanted; the others
# cannot be, so a list cut there is reported, like one cut by --limit.
gh_repos() {
  local owner="$1" fields="nameWithOwner" archived="" limit="$GH_ALL" ask search=false filter=false json n
  shift
  local -a args=()
  while [ $# -gt 0 ]; do
    case "$1" in
      --json)        fields="$2"; shift ;;
      --limit)       limit="$2"; shift ;;
      --archived)    archived=true ;;
      --no-archived) archived=false ;;
      --language|--topic)
        search=true; args+=("$1" "$2"); shift ;;
      --visibility)
        [ "$2" != internal ] || search=true
        args+=("$1" "$2"); shift ;;
      *)             args+=("$1") ;;
    esac
    shift
  done

  ask="$limit"
  if [ -n "$archived" ]; then
    if $search || [ "$limit" -le 1000 ]; then
      search=true
      if $archived; then args+=(--archived); else args+=(--no-archived); fi
    else
      filter=true
      ask="$GH_ALL"
      fields="${fields},isArchived"
    fi
  fi

  json=$(gh repo list "$owner" --json "$fields" --limit "$ask" "${args[@]+"${args[@]}"}" 2>/dev/null) || return 1
  if $filter; then
    json=$(printf '%s' "$json" | jq -c --argjson want "$archived" --argjson limit "$limit" \
      'map(select((.isArchived // false) == $want)) | .[:$limit]')
  fi
  n=$(printf '%s' "$json" | jq 'length')
  if [ "$n" -ge "$limit" ]; then
    warn "limited to ${limit} repos — raise it with --limit"
  elif $search && [ "$n" -ge 1000 ]; then
    warn "GitHub's search stops at 1000 repos: those of ${owner} past that number are not covered"
  fi
  printf '%s\n' "$json"
}

# list_repos <target> <limit> [extra gh repo list flags...] -> nameWithOwner lines
list_repos() {
  local target="$1" limit="$2" json
  shift 2
  json=$(gh_repos "$target" --limit "$limit" "$@") || return 1
  printf '%s' "$json" | jq -r '.[].nameWithOwner'
}

# ── Output ───────────────────────────────────────────────────────────────────
hr() {
  echo -e "${DIM}─────────────────────────────────────────────${NC}"
}

# header "Title" — use `header "Title" >&2` in commands that render to stdout.
header() {
  echo -e "${BOLD}${CYAN}$1${NC} ${DIM}v${VERSION}${NC}"
  hr
}

# render_rows <json|csv|md> <json-array-of-flat-objects>
# Column order and headers come from the first object's key order.
render_rows() {
  local format="$1" rows="$2"
  case "$format" in
    json) printf '%s\n' "$rows" | jq '.' ;;
    csv)  printf '%s\n' "$rows" | jq -r '
            if length == 0 then empty else
              (.[0] | keys_unsorted) as $k
              | ($k | @csv),
                (.[] as $r | [$k[] | $r[.] |
                   if . == null then "" elif type == "string" then gsub("[\r\n]+"; " ") else tostring end
                 ] | @csv)
            end' ;;
    md)   printf '%s\n' "$rows" | jq -r '
            if length == 0 then empty else
              (.[0] | keys_unsorted) as $k
              | "| " + ($k | join(" | ")) + " |",
                "|" + ($k | map("---") | join("|")) + "|",
                (.[] as $r | "| " + ([$k[] | $r[.] |
                   if . == null then "" elif type == "string" then gsub("[\r\n]+"; " ") | gsub("\\|"; "/") else tostring end
                 ] | join(" | ")) + " |")
            end' ;;
    *) die "unknown format: ${format}" ;;
  esac
}

# write_output <file-or-empty> <content>
write_output() {
  if [ -n "$1" ]; then
    printf '%s\n' "$2" > "$1"
    echo -e "${GREEN}Done!${NC} Saved to ${BOLD}$1${NC}" >&2
  else
    printf '%s\n' "$2"
  fi
}

# ── Git ──────────────────────────────────────────────────────────────────────
# git_mirror_clone <owner/name> <dest_dir>
# Uses `gh repo clone` so gh's credential helper handles private repos; a raw
# https:// URL fails on private repos unless the user ran `gh auth setup-git`.
git_mirror_clone() {
  gh repo clone "$1" "$2" -- --mirror --quiet
}

# git_bundle_from_mirror <mirror_dir> <bundle_path> — rc 2 when the repo is empty
# (`git bundle create` refuses to create a bundle with no refs).
git_bundle_from_mirror() {
  if [ "$(git -C "$1" for-each-ref --count=1 | wc -l | tr -d ' ')" -eq 0 ]; then
    return 2
  fi
  # Git runs in the mirror: a relative destination would be looked up there.
  local dest="$2"
  case "$dest" in /*) ;; *) dest="${PWD}/${dest}" ;; esac
  git -C "$1" bundle create "$dest" --all HEAD >/dev/null 2>&1
}

sha256_of() {
  if command -v shasum &>/dev/null; then
    shasum -a 256 "$1" | awk '{print $1}'
  else
    sha256sum "$1" | awk '{print $1}'
  fi
}

# ── Top-level usage ──────────────────────────────────────────────────────────
usage() {
  cat <<EOF
${BOLD}github-helpers${NC} ${DIM}v${VERSION}${NC} — GitHub maintenance toolkit

${BOLD}USAGE${NC}
  github-helpers <command> [options]

${BOLD}COMMANDS${NC}
  ${BOLD}Cleanup & maintenance${NC}
  unstar              Clean up your GitHub stars (filter & bulk-unstar)
  cleanup-forks       Audit forks; delete only those with zero activity
  sync-forks          Update your forks from their upstream
  cleanup-branches    Delete merged, squash-merged or stale branches
  archive-repos       Archive inactive repos in batch
  release-cleanup     Delete old releases
  pr-cleanup          Find and close abandoned pull requests
  cleanup-packages    Delete old GitHub Package versions
  packages            List packages, flag orphaned or renamed ones, delete whole ones
  stale-issues        Find and close stale issues/PRs
  cache-cleanup       Purge GitHub Actions caches (10 GB/repo quota)
  artifact-cleanup    Delete GitHub Actions artifacts
  run-cleanup         Delete old workflow runs (and their logs)
  gist                List, export and bulk-delete your gists
  notifications       Triage and bulk-clear your notification inbox
  invite-cleanup      List, accept or decline pending invitations

  ${BOLD}Audit & visibility${NC}
  repo-audit          Scan repos for missing LICENSE, README, description, topics
  stats               Quick GitHub profile stats dashboard
  workflow-status     Red CI across your repos (head-commit checks)
  secret-audit        List secrets and env vars across repos
  license-check       Check and add LICENSE files
  vulnerability-check Audit Dependabot vulnerability alerts
  branch-protection   Audit or enforce branch protection rules
  webhook-audit       List webhooks across repos
  collaborator-audit  Audit outside collaborators and permissions
  org-audit           Org-level security and membership posture
  follow-audit        Who follows you back, and who does not
  activity-report     Generate activity summary for a period
  traffic             Snapshot repo views and clones (14-day window)
  inbox               What is waiting on you: replies, reviews, new issues
  branches            Open branches, ahead/behind the default branch
  status              Login, token scopes and API rate limits (free to run)

  ${BOLD}Bulk operations${NC}
  clone-org           Clone all repos from a GitHub org or user
  bulk-topic          Add or remove topics across multiple repos
  sync-labels         Sync issue labels from a template repo
  export-stars        Export starred repos to JSON/CSV/Markdown
  rename-default-branch  Rename default branch across repos
  dependabot-enable   Enable Dependabot on repos
  mirror              Mirror repos to another remote
  bulk-settings       Apply repo settings in batch
  bulk-merge          Merge green dependency-update PRs in batch
  repo-template       Sync settings from a template repo
  backup              Export repos and their metadata locally
  download            Download every repo you can access, keep it in sync

${BOLD}FLAGS${NC}
  --no-color    Disable colored output
  --version     Show version
  --help        Show this help

${BOLD}EXAMPLES${NC}
  github-helpers unstar --archived --dry-run
  github-helpers forks --report
  github-helpers cleanup-forks --older-than 180 --dry-run
  github-helpers stats --org my-company
  github-helpers repo-audit --language Shell
  github-helpers bulk-topic --add cli --language Shell --dry-run
  github-helpers clone-org --org my-company --ssh --pull

Run ${BOLD}github-helpers <command> --help${NC} for command-specific help.
EOF
}

# =============================================================================
# COMMAND: unstar
# =============================================================================

# ── Defaults ─────────────────────────────────────────────────────────────────
FILTER_COMMIT_BEFORE=""
FILTER_COMMIT_AFTER=""
FILTER_ACTIVITY_BEFORE=""
FILTER_ACTIVITY_AFTER=""
FILTER_ARCHIVED=""
FILTER_MODE="any"
FROM_FILE=""
OUT_FILE="unstar-repos.txt"
SAVE_LIST=false

cmd_unstar_usage() {
  cat <<EOF
${BOLD}github-helpers unstar${NC} ${DIM}v${VERSION}${NC} — Clean up your GitHub stars

${BOLD}USAGE${NC}
  github-helpers unstar [options]
  github-helpers unstar --from <file>

${BOLD}FILTERS${NC} (combine as many as needed)
  --commit-before DATE    Last commit was BEFORE this date  (YYYY-MM-DD)
  --commit-after  DATE    Last commit was AFTER this date   (YYYY-MM-DD)
  --activity-before DATE  Last push was BEFORE this date    (YYYY-MM-DD)
  --activity-after  DATE  Last push was AFTER this date     (YYYY-MM-DD)
  --archived              Include only archived repos
  --not-archived          Include only non-archived repos

${BOLD}LOGIC${NC}
  --any                   Match repos where ANY filter hits  (OR, default)
  --all                   Match repos where ALL filters hit  (AND)

${BOLD}I/O${NC}
  --dry-run               Preview only — saves list to file, no unstar
  --out FILE              Save matched repos to FILE (default: unstar-repos.txt)
                          Implies --save-list when used without --dry-run
  --save-list             Save the matched repos list (even without --dry-run)
  --from FILE             Skip fetch — unstar repos from a previous dry-run file

${BOLD}FLAGS${NC}
  -y, --yes               Skip confirmation prompt
  -v, --verbose           Show details for every repo (reasons, dates)
  -h, --help              Show this help

${BOLD}WORKFLOW${NC}
  1. Preview:  github-helpers unstar --commit-before 2024-01-01 --archived --dry-run -v
  2. Edit:     vim unstar-repos.txt
  3. Execute:  github-helpers unstar --from unstar-repos.txt

${BOLD}EXAMPLES${NC}
  # Unstar repos with no commit since 2024 OR archived (dry-run)
  github-helpers unstar --commit-before 2024-01-01 --archived --dry-run

  # Same but ALL must match (AND)
  github-helpers unstar --all --commit-before 2024-01-01 --archived --dry-run

  # Execute from a previous dry-run
  github-helpers unstar --from unstar-repos.txt

  # One-shot: unstar all archived repos
  github-helpers unstar --archived -y
EOF
  exit 0
}

cmd_unstar_parse_args() {
  if [ $# -eq 0 ]; then
    cmd_unstar_usage
  fi

  while [ $# -gt 0 ]; do
    case "$1" in
      --commit-before)   need_arg "--commit-before" "${2:-}"; FILTER_COMMIT_BEFORE="${2}T00:00:00Z"; shift 2 ;;
      --commit-after)    need_arg "--commit-after" "${2:-}"; FILTER_COMMIT_AFTER="${2}T00:00:00Z";  shift 2 ;;
      --activity-before) need_arg "--activity-before" "${2:-}"; FILTER_ACTIVITY_BEFORE="${2}T00:00:00Z"; shift 2 ;;
      --activity-after)  need_arg "--activity-after" "${2:-}"; FILTER_ACTIVITY_AFTER="${2}T00:00:00Z"; shift 2 ;;
      --archived)        FILTER_ARCHIVED="true";  shift ;;
      --not-archived)    FILTER_ARCHIVED="false"; shift ;;
      --any)             FILTER_MODE="any"; shift ;;
      --all)             FILTER_MODE="all"; shift ;;
      --from)            need_arg "--from" "${2:-}"; FROM_FILE="$2"; shift 2 ;;
      --out)             need_arg "--out" "${2:-}"; OUT_FILE="$2"; SAVE_LIST=true; shift 2 ;;
      --save-list)       SAVE_LIST=true; shift ;;
      --dry-run)         DRY_RUN=true;  shift ;;
      -y|--yes)          AUTO_YES=true; shift ;;
      -v|--verbose)      VERBOSE=true;  shift ;;
      -h|--help)         cmd_unstar_usage ;;
      *) die "unstar: unknown option: $1" ;;
    esac
  done

  # --from mode: no filters needed
  if [ -n "$FROM_FILE" ]; then
    if [ ! -f "$FROM_FILE" ]; then
      die "file not found: ${FROM_FILE}"
    fi
    if [ -n "${FILTER_COMMIT_BEFORE}${FILTER_COMMIT_AFTER}${FILTER_ACTIVITY_BEFORE}${FILTER_ACTIVITY_AFTER}${FILTER_ARCHIVED}" ]; then
      die "unstar: --from unstars exactly the repos listed, filters do not apply to it"
    fi
    return 0
  fi

  if [ -z "$FILTER_COMMIT_BEFORE" ] && [ -z "$FILTER_COMMIT_AFTER" ] \
    && [ -z "$FILTER_ACTIVITY_BEFORE" ] && [ -z "$FILTER_ACTIVITY_AFTER" ] \
    && [ -z "$FILTER_ARCHIVED" ]; then
    die "unstar: at least one filter is required (or use --from <file>)"
  fi

  # Validate date formats
  for date_label in "commit-before:$FILTER_COMMIT_BEFORE" "commit-after:$FILTER_COMMIT_AFTER" \
                    "activity-before:$FILTER_ACTIVITY_BEFORE" "activity-after:$FILTER_ACTIVITY_AFTER"; do
    label="${date_label%%:*}"
    val="${date_label#*:}"
    [ -z "$val" ] && continue
    if [[ ! "$val" =~ ^[0-9]{4}-(0[1-9]|1[0-2])-(0[1-9]|[12][0-9]|3[01])T[0-9]{2}:[0-9]{2}:[0-9]{2}Z$ ]]; then
      die "invalid date for --${label}: ${val%%T*}"
    fi
  done
}

# ── Filtering helpers ────────────────────────────────────────────────────────
declare -a REASONS

cmd_unstar_matches_filters() {
  local repo="$1" pushed_at="$2" archived="$3" last_commit="$4"
  REASONS=()

  local active=0 passed=0

  # --archived / --not-archived
  if [ -n "$FILTER_ARCHIVED" ]; then
    active=$((active + 1))
    if [ "$FILTER_ARCHIVED" = "true" ] && [ "$archived" = "true" ]; then
      passed=$((passed + 1))
      REASONS+=("archived")
    elif [ "$FILTER_ARCHIVED" = "false" ] && [ "$archived" != "true" ]; then
      passed=$((passed + 1))
      REASONS+=("not archived")
    fi
  fi

  # --activity-before (pushed_at)
  if [ -n "$FILTER_ACTIVITY_BEFORE" ]; then
    active=$((active + 1))
    if [ -z "$pushed_at" ]; then
      passed=$((passed + 1))
      REASONS+=("push: unknown")
    elif [[ ! "$pushed_at" > "$FILTER_ACTIVITY_BEFORE" ]]; then
      passed=$((passed + 1))
      REASONS+=("push: ${pushed_at%%T*}")
    fi
  fi

  # --activity-after (pushed_at)
  if [ -n "$FILTER_ACTIVITY_AFTER" ]; then
    active=$((active + 1))
    if [ -n "$pushed_at" ] && [[ ! "$pushed_at" < "$FILTER_ACTIVITY_AFTER" ]]; then
      passed=$((passed + 1))
      REASONS+=("push: ${pushed_at%%T*}")
    fi
  fi

  # --commit-before
  if [ -n "$FILTER_COMMIT_BEFORE" ]; then
    active=$((active + 1))
    if [ -z "$last_commit" ]; then
      passed=$((passed + 1))
      REASONS+=("commit: none")
    elif [[ ! "$last_commit" > "$FILTER_COMMIT_BEFORE" ]]; then
      passed=$((passed + 1))
      REASONS+=("commit: ${last_commit%%T*}")
    fi
  fi

  # --commit-after
  if [ -n "$FILTER_COMMIT_AFTER" ]; then
    active=$((active + 1))
    if [ -n "$last_commit" ] && [[ ! "$last_commit" < "$FILTER_COMMIT_AFTER" ]]; then
      passed=$((passed + 1))
      REASONS+=("commit: ${last_commit%%T*}")
    fi
  fi

  # Combine based on mode
  if [ "$FILTER_MODE" = "any" ]; then
    [ "$passed" -gt 0 ]
  else
    [ "$passed" -eq "$active" ]
  fi
}

# ── Fetch starred repos via GraphQL (batch) ──────────────────────────────────
cmd_unstar_fetch_starred_repos() {
  local username="$1"
  local has_next="true" total_fetched=0
  local -a cursor_arg=("-F" "cursor=null")

  while [ "$has_next" = "true" ]; do
    local result
    result=$(gh api graphql -f query='
      query($login: String!, $cursor: String) {
        user(login: $login) {
          starredRepositories(first: 100, after: $cursor) {
            totalCount
            edges {
              node {
                nameWithOwner
                pushedAt
                isArchived
                defaultBranchRef {
                  target {
                    ... on Commit {
                      committedDate
                    }
                  }
                }
              }
            }
            pageInfo {
              hasNextPage
              endCursor
            }
          }
        }
      }' -f login="$username" "${cursor_arg[@]}") || {
      die "GraphQL request failed. Check your network and gh auth."
    }

    # Check for GraphQL-level errors
    local gql_error
    gql_error=$(echo "$result" | jq -r '.errors[0].message // empty' 2>/dev/null)
    if [ -n "$gql_error" ]; then
      die "GitHub API: ${gql_error}"
    fi

    # Output each repo as TSV: name  pushed_at  archived  committed_date
    echo "$result" | jq -r '
      .data.user.starredRepositories.edges[] |
      [
        .node.nameWithOwner,
        (.node.pushedAt // ""),
        (.node.isArchived | tostring),
        (.node.defaultBranchRef.target.committedDate // "")
      ] | @tsv'

    local count total_count
    count=$(echo "$result" | jq '.data.user.starredRepositories.edges | length')
    total_fetched=$((total_fetched + count))
    total_count=$(echo "$result" | jq '.data.user.starredRepositories.totalCount')
    echo -e "  ${DIM}Fetched ${total_fetched}/${total_count} starred repos...${NC}" >&2

    has_next=$(echo "$result" | jq -r '.data.user.starredRepositories.pageInfo.hasNextPage')
    local end_cursor
    end_cursor=$(echo "$result" | jq -r '.data.user.starredRepositories.pageInfo.endCursor // empty')
    if [ -z "$end_cursor" ]; then
      break
    fi
    cursor_arg=("-f" "cursor=${end_cursor}")
  done
}

# ── Unstar from list ─────────────────────────────────────────────────────────
cmd_unstar_do_unstar() {
  # A copy: what was shown is what is unstarred, even if the file changes
  # while the prompt waits.
  local list_file total
  list_file=$(tmp_new)
  list_entries "$1" > "$list_file"
  total=$(count_lines "$list_file")

  if [ "$total" -eq 0 ]; then
    echo -e "${GREEN}No repos to unstar.${NC}"
    exit 0
  fi

  echo -e "${YELLOW}${total} repos to unstar${NC}"
  echo ""

  echo -e "${BOLD}Repos:${NC}"
  while IFS= read -r repo; do
    [ -z "$repo" ] && continue
    echo -e "  ${DIM}•${NC} $repo"
  done < "$list_file"
  echo ""

  dry_run_stop "no repos were unstarred"
  if ! confirm "Unstar all $total repos?"; then
    echo "Cancelled."
    exit 0
  fi

  local count=0 failed=0
  while IFS= read -r repo; do
    [ -z "$repo" ] && continue
    if gh api --method DELETE "/user/starred/$repo" &>/dev/null; then
      count=$((count + 1))
    else
      failed=$((failed + 1))
      echo -e "  ${RED}FAILED${NC}: $repo"
    fi
    local progress=$((count + failed))
    if [ $((progress % 25)) -eq 0 ] && [ "$progress" -gt 0 ]; then
      echo -e "  ${DIM}[${progress}/${total}]...${NC}"
    fi
  done < "$list_file"

  echo ""
  echo -e "${GREEN}Done!${NC} Unstarred: ${BOLD}${count}${NC}, Failed: ${BOLD}${failed}${NC}"
}

# ── Unstar main ──────────────────────────────────────────────────────────────
cmd_unstar_main() {
  cmd_unstar_parse_args "$@"
  preflight_check

  local USERNAME
  USERNAME=$(get_username)

  echo -e "${BOLD}${CYAN}GitHub Star Cleanup${NC} ${DIM}v${VERSION}${NC}"
  echo -e "${DIM}─────────────────────────────────────────────${NC}"
  echo -e "  User: ${BOLD}${USERNAME}${NC}"

  # ── --from mode: skip fetch, unstar directly ────────────────────────────
  if [ -n "$FROM_FILE" ]; then
    echo -e "  From: ${BOLD}${FROM_FILE}${NC}"
    echo ""
    cmd_unstar_do_unstar "$FROM_FILE"
    exit 0
  fi

  # ── Filter mode ─────────────────────────────────────────────────────────
  local -a active_filters=()
  [ -n "$FILTER_COMMIT_BEFORE" ]   && active_filters+=("commit before ${FILTER_COMMIT_BEFORE%%T*}")
  [ -n "$FILTER_COMMIT_AFTER" ]    && active_filters+=("commit after ${FILTER_COMMIT_AFTER%%T*}")
  [ -n "$FILTER_ACTIVITY_BEFORE" ] && active_filters+=("activity before ${FILTER_ACTIVITY_BEFORE%%T*}")
  [ -n "$FILTER_ACTIVITY_AFTER" ]  && active_filters+=("activity after ${FILTER_ACTIVITY_AFTER%%T*}")
  [ "$FILTER_ARCHIVED" = "true" ]  && active_filters+=("archived only")
  [ "$FILTER_ARCHIVED" = "false" ] && active_filters+=("not archived")

  local mode_label="ALL match"
  local mode_join=" AND "
  if [ "$FILTER_MODE" = "any" ]; then
    mode_label="ANY match"
    mode_join=" OR "
  fi
  local filters_display
  filters_display=$(IFS="$mode_join"; echo "${active_filters[*]}")

  echo -e "  Filters: ${filters_display} ${DIM}(${mode_label})${NC}"
  if $DRY_RUN; then
    echo -e "  Mode:    ${YELLOW}DRY RUN${NC} (no changes)"
  fi
  echo ""

  # ── Fetch all starred repos ──────────────────────────────────────────────
  local DATAFILE MATCHFILE RESULTFILE
  DATAFILE=$(tmp_new)
  MATCHFILE=$(tmp_new)
  RESULTFILE=$(tmp_new)

  echo -e "${DIM}Fetching starred repos...${NC}"
  cmd_unstar_fetch_starred_repos "$USERNAME" > "$DATAFILE"
  echo ""

  # ── Apply filters ────────────────────────────────────────────────────────
  local total_fetched=0 matched=0 skipped=0

  while IFS=$'\x1f' read -r repo pushed_at archived last_commit; do
    [ -z "$repo" ] && continue
    total_fetched=$((total_fetched + 1))

    if cmd_unstar_matches_filters "$repo" "$pushed_at" "$archived" "$last_commit"; then
      echo "$repo" >> "$MATCHFILE"
      matched=$((matched + 1))

      if $VERBOSE; then
        local reason_str
        reason_str=$(IFS=', '; echo "${REASONS[*]}")
        printf "  ${GREEN}✓${NC} %-45s ${DIM}%s${NC}\n" "$repo" "$reason_str"
      fi
    else
      skipped=$((skipped + 1))
      if $VERBOSE; then
        printf "  ${DIM}✗ %-45s${NC}\n" "$repo"
      fi
    fi
  done < <(tsv_fields < "$DATAFILE")

  echo ""

  # ── Results ──────────────────────────────────────────────────────────────
  local total
  total=$(sort -u "$MATCHFILE" | awk 'NF {n++} END {printf "%d", n + 0}')

  if [ "$total" -eq 0 ]; then
    if $DRY_RUN || $SAVE_LIST; then list_none "$OUT_FILE"; fi
    echo -e "${GREEN}No repos matched your filters. Your stars are clean!${NC}"
    exit 0
  fi

  echo -e "${YELLOW}Found ${total} repos matching your filters${NC} (scanned ${total_fetched}, skipped ${skipped})"
  echo ""

  sort -u "$MATCHFILE" | grep '.' > "$RESULTFILE"
  if $DRY_RUN || $SAVE_LIST; then
    cp "$RESULTFILE" "$OUT_FILE"
  fi

  if ! $VERBOSE; then
    echo -e "${BOLD}Repos to unstar:${NC}"
    while IFS= read -r repo; do
      echo -e "  ${DIM}•${NC} $repo"
    done < "$RESULTFILE"
    echo ""
  fi

  # ── Dry-run stop ─────────────────────────────────────────────────────────
  if $DRY_RUN; then
    echo -e "${YELLOW}DRY RUN — no repos were unstarred.${NC}"
    echo -e "List saved to: ${BOLD}${OUT_FILE}${NC} (${total} repos)"
    echo ""
    echo -e "Edit the file to remove repos you want to keep, then run:"
    echo -e "  ${BOLD}github-helpers unstar --from ${OUT_FILE}${NC}"
    exit 0
  fi

  # ── Confirm & unstar ────────────────────────────────────────────────────
  if ! confirm "Unstar all $total repos?"; then
    echo "Cancelled."
    exit 0
  fi

  local count=0 failed=0
  while IFS= read -r repo; do
    [ -z "$repo" ] && continue
    if gh api --method DELETE "/user/starred/$repo" &>/dev/null; then
      count=$((count + 1))
    else
      failed=$((failed + 1))
      echo -e "  ${RED}FAILED${NC}: $repo"
    fi
    local progress=$((count + failed))
    if [ $((progress % 25)) -eq 0 ] && [ "$progress" -gt 0 ]; then
      echo -e "  ${DIM}[${progress}/${total}]...${NC}"
    fi
  done < "$RESULTFILE"

  echo ""
  echo -e "${GREEN}Done!${NC} Unstarred: ${BOLD}${count}${NC}, Failed: ${BOLD}${failed}${NC}"
  if $SAVE_LIST; then
    echo -e "List saved to: ${BOLD}${OUT_FILE}${NC}"
  fi
}

# =============================================================================
# COMMAND: clone-org
# =============================================================================

# ── Defaults ─────────────────────────────────────────────────────────────────
CLONE_ORG_TARGET=""
CLONE_ORG_TARGET_TYPE=""
CLONE_ORG_DIR="."
CLONE_ORG_DRY_RUN=false
CLONE_ORG_SSH=false
CLONE_ORG_PULL=false
CLONE_ORG_ARCHIVED=""
CLONE_ORG_FORK=""
CLONE_ORG_VISIBILITY=""
CLONE_ORG_LANGUAGE=""
CLONE_ORG_TOPIC=""
CLONE_ORG_LIMIT=0

cmd_clone_org_usage() {
  cat <<EOF
${BOLD}github-helpers clone-org${NC} ${DIM}v${VERSION}${NC} — Clone all repos from a GitHub org or user

${BOLD}USAGE${NC}
  github-helpers clone-org --org NAME [options]
  github-helpers clone-org --user NAME [options]

${BOLD}TARGET${NC} (one is required)
  --org NAME              GitHub organization name
  --user NAME             GitHub username

${BOLD}OPTIONS${NC}
  --dir PATH              Clone destination directory (default: current dir)
  --ssh                   Clone via SSH instead of HTTPS
  --pull                  Pull existing repos instead of skipping them
  --archived              Only archived repos
  --not-archived          Only non-archived repos
  --fork                  Only forked repos
  --source                Only non-fork (source) repos
  --visibility TYPE       Filter by visibility: public, private, internal
  --language LANG         Filter by primary language (e.g. Go, TypeScript)
  --topic TOPIC           Filter by topic
  --limit N               Maximum number of repos (default: all)
  --dry-run               List repos without cloning
  -y, --yes               Skip confirmation prompt
  -v, --verbose           Show detailed output
  -h, --help              Show this help

${BOLD}EXAMPLES${NC}
  # List all repos in an org (dry-run)
  github-helpers clone-org --org my-company --dry-run

  # Clone all non-archived repos via SSH
  github-helpers clone-org --org my-company --ssh --not-archived

  # Clone only Go source repos from a user
  github-helpers clone-org --user octocat --source --language Go

  # Clone into a specific directory, pull existing
  github-helpers clone-org --org my-company --dir ~/projects --pull

  # Clone only public repos, no confirmation
  github-helpers clone-org --org my-company --visibility public -y
EOF
  exit 0
}

cmd_clone_org_parse_args() {
  if [ $# -eq 0 ]; then
    cmd_clone_org_usage
  fi

  while [ $# -gt 0 ]; do
    case "$1" in
      --org)           need_arg "--org" "${2:-}"; CLONE_ORG_TARGET="$2"; CLONE_ORG_TARGET_TYPE="org"; shift 2 ;;
      --user)          need_arg "--user" "${2:-}"; CLONE_ORG_TARGET="$2"; CLONE_ORG_TARGET_TYPE="user"; shift 2 ;;
      --dir)           need_arg "--dir" "${2:-}"; CLONE_ORG_DIR="$2"; shift 2 ;;
      --ssh)           CLONE_ORG_SSH=true; shift ;;
      --pull)          CLONE_ORG_PULL=true; shift ;;
      --archived)      CLONE_ORG_ARCHIVED="true"; shift ;;
      --not-archived)  CLONE_ORG_ARCHIVED="false"; shift ;;
      --fork)          CLONE_ORG_FORK="true"; shift ;;
      --source)        CLONE_ORG_FORK="false"; shift ;;
      --visibility)    need_arg "--visibility" "${2:-}"; CLONE_ORG_VISIBILITY="$2"; shift 2 ;;
      --language)      need_arg "--language" "${2:-}"; CLONE_ORG_LANGUAGE="$2"; shift 2 ;;
      --topic)         need_arg "--topic" "${2:-}"; CLONE_ORG_TOPIC="$2"; shift 2 ;;
      --limit)         need_arg "--limit" "${2:-}"; CLONE_ORG_LIMIT="$2"; shift 2 ;;
      --dry-run)       CLONE_ORG_DRY_RUN=true; shift ;;
      -y|--yes)        AUTO_YES=true; shift ;;
      -v|--verbose)    VERBOSE=true; shift ;;
      -h|--help)       cmd_clone_org_usage ;;
      *) die "clone-org: unknown option: $1" ;;
    esac
  done

  if [ -z "$CLONE_ORG_TARGET" ]; then
    die "clone-org: --org NAME or --user NAME is required"
  fi

  if [ "$CLONE_ORG_LIMIT" != "0" ] && ! [[ "$CLONE_ORG_LIMIT" =~ ^[0-9]+$ ]]; then
    die "clone-org: --limit must be a number"
  fi
}

cmd_clone_org_list_repos() {
  local limit="${CLONE_ORG_LIMIT}"
  if [ "$limit" -eq 0 ]; then
    limit="$GH_ALL"
  fi

  local -a flags=("--json" "nameWithOwner,sshUrl,url,isArchived,isFork,name" "--limit" "$limit")

  if [ "$CLONE_ORG_ARCHIVED" = "true" ]; then
    flags+=("--archived")
  elif [ "$CLONE_ORG_ARCHIVED" = "false" ]; then
    flags+=("--no-archived")
  fi

  if [ "$CLONE_ORG_FORK" = "true" ]; then
    flags+=("--fork")
  elif [ "$CLONE_ORG_FORK" = "false" ]; then
    flags+=("--source")
  fi

  if [ -n "$CLONE_ORG_VISIBILITY" ]; then
    flags+=("--visibility" "$CLONE_ORG_VISIBILITY")
  fi

  if [ -n "$CLONE_ORG_LANGUAGE" ]; then
    flags+=("--language" "$CLONE_ORG_LANGUAGE")
  fi

  if [ -n "$CLONE_ORG_TOPIC" ]; then
    flags+=("--topic" "$CLONE_ORG_TOPIC")
  fi

  gh_repos "$CLONE_ORG_TARGET" "${flags[@]}" || {
    die "Failed to list repos for '${CLONE_ORG_TARGET}'. Check the name and your permissions."
  }
}

cmd_clone_org_main() {
  cmd_clone_org_parse_args "$@"
  preflight_check

  local target_label="Org"
  [ "$CLONE_ORG_TARGET_TYPE" = "user" ] && target_label="User"

  echo -e "${BOLD}${CYAN}Clone Repos${NC} ${DIM}v${VERSION}${NC}"
  echo -e "${DIM}─────────────────────────────────────────────${NC}"
  echo -e "  ${target_label}:  ${BOLD}${CLONE_ORG_TARGET}${NC}"
  echo -e "  Dir:  ${BOLD}$(cd "$CLONE_ORG_DIR" 2>/dev/null && pwd || echo "$CLONE_ORG_DIR")${NC}"
  local proto="HTTPS"
  $CLONE_ORG_SSH && proto="SSH"
  echo -e "  Proto: ${BOLD}${proto}${NC}"
  $CLONE_ORG_PULL && echo -e "  Pull:  ${BOLD}yes${NC} (update existing repos)"
  if $CLONE_ORG_DRY_RUN; then
    echo -e "  Mode:  ${YELLOW}DRY RUN${NC} (no changes)"
  fi

  # Show active filters
  local -a filters=()
  [ "$CLONE_ORG_ARCHIVED" = "true" ]  && filters+=("archived")
  [ "$CLONE_ORG_ARCHIVED" = "false" ] && filters+=("not-archived")
  [ "$CLONE_ORG_FORK" = "true" ]      && filters+=("forks only")
  [ "$CLONE_ORG_FORK" = "false" ]     && filters+=("source only")
  [ -n "$CLONE_ORG_VISIBILITY" ]      && filters+=("${CLONE_ORG_VISIBILITY}")
  [ -n "$CLONE_ORG_LANGUAGE" ]        && filters+=("lang:${CLONE_ORG_LANGUAGE}")
  [ -n "$CLONE_ORG_TOPIC" ]           && filters+=("topic:${CLONE_ORG_TOPIC}")
  if [ ${#filters[@]} -gt 0 ]; then
    local filters_str
    filters_str=$(IFS=', '; echo "${filters[*]}")
    echo -e "  Filters: ${DIM}${filters_str}${NC}"
  fi
  echo ""

  # ── Fetch repo list ─────────────────────────────────────────────────────
  echo -e "${DIM}Fetching repository list...${NC}"
  local repos_json
  repos_json=$(cmd_clone_org_list_repos)

  local total
  total=$(echo "$repos_json" | jq 'length')

  if [ "$total" -eq 0 ]; then
    echo -e "${GREEN}No repositories found matching your filters.${NC}"
    exit 0
  fi

  echo -e "${YELLOW}Found ${total} repositories${NC}"
  echo ""

  # ── Display list ────────────────────────────────────────────────────────
  echo -e "${BOLD}Repos:${NC}"
  echo "$repos_json" | jq -r '.[] | [.nameWithOwner, (.isArchived | tostring), (.isFork | tostring)] | @tsv' | \
    while IFS=$'\t' read -r nwo archived is_fork; do
      local tags=""
      [ "$archived" = "true" ] && tags+=" ${DIM}(archived)${NC}"
      [ "$is_fork" = "true" ]  && tags+=" ${DIM}(fork)${NC}"
      echo -e "  ${DIM}•${NC} ${nwo}${tags}"
    done
  echo ""

  # ── Dry-run stop ────────────────────────────────────────────────────────
  if $CLONE_ORG_DRY_RUN; then
    echo -e "${YELLOW}DRY RUN — no repos were cloned.${NC}"
    exit 0
  fi

  # ── Confirm ─────────────────────────────────────────────────────────────
  local action="Clone"
  $CLONE_ORG_PULL && action="Clone/pull"
  if ! confirm "${action} ${total} repos into ${CLONE_ORG_DIR}?"; then
    echo "Cancelled."
    exit 0
  fi

  # ── Create target directory ─────────────────────────────────────────────
  mkdir -p "$CLONE_ORG_DIR"

  # ── Clone loop ──────────────────────────────────────────────────────────
  local repo_list
  repo_list=$(tmp_new)

  echo "$repos_json" | jq -r '.[] | [.nameWithOwner, .sshUrl, .name] | @tsv' > "$repo_list"

  local cloned=0 pulled=0 skip=0 failed=0 idx=0
  while IFS=$'\t' read -r nwo ssh_url repo_name; do
    idx=$((idx + 1))
    local target_dir="${CLONE_ORG_DIR}/${repo_name}"
    local prefix="${DIM}[${idx}/${total}]${NC}"

    if [ -d "$target_dir" ]; then
      if $CLONE_ORG_PULL; then
        # In a plain directory git would pull the repository that contains it.
        # Fast-forward only, no autostash: local work stays as it is.
        local pull_err="not a git checkout"
        if [ -e "${target_dir}/.git" ] \
           && pull_err=$(LC_ALL=C git -C "$target_dir" -c merge.autoStash=false pull --ff-only --quiet 2>&1 >/dev/null </dev/null); then
          pulled=$((pulled + 1))
          echo -e "  ${prefix} ${CYAN}PULLED${NC}  ${nwo}"
        else
          case "$pull_err" in
            *"would be overwritten"*) pull_err="local changes in the way" ;;
            *"fast-forward"*)         pull_err="local commits" ;;
            "not a git checkout")     ;;
            *)                        pull_err="pull" ;;
          esac
          failed=$((failed + 1))
          echo -e "  ${prefix} ${RED}FAILED${NC}  ${nwo} (${pull_err}, left as it is)"
        fi
      else
        skip=$((skip + 1))
        $VERBOSE && echo -e "  ${prefix} ${DIM}SKIP${NC}    ${nwo} (already exists)"
      fi
      continue
    fi

    if $CLONE_ORG_SSH; then
      if git clone --quiet "$ssh_url" "$target_dir" 2>/dev/null; then
        cloned=$((cloned + 1))
        echo -e "  ${prefix} ${GREEN}CLONED${NC}  ${nwo}"
      else
        failed=$((failed + 1))
        echo -e "  ${prefix} ${RED}FAILED${NC}  ${nwo}"
      fi
    else
      if gh repo clone "$nwo" "$target_dir" -- --quiet 2>/dev/null; then
        cloned=$((cloned + 1))
        echo -e "  ${prefix} ${GREEN}CLONED${NC}  ${nwo}"
      else
        failed=$((failed + 1))
        echo -e "  ${prefix} ${RED}FAILED${NC}  ${nwo}"
      fi
    fi
  done < "$repo_list"

  echo ""
  local summary="${GREEN}Done!${NC} Cloned: ${BOLD}${cloned}${NC}"
  if $CLONE_ORG_PULL; then
    summary+=", Pulled: ${BOLD}${pulled}${NC}"
  fi
  summary+=", Skipped: ${BOLD}${skip}${NC}, Failed: ${BOLD}${failed}${NC}"
  echo -e "$summary"
}

# =============================================================================
# COMMAND: cleanup-forks
# =============================================================================

# ── Defaults ─────────────────────────────────────────────────────────────────
CLEANUP_FORKS_TARGET=""
CLEANUP_FORKS_TARGET_TYPE=""
CLEANUP_FORKS_OLDER_THAN=30
CLEANUP_FORKS_LIMIT=1000
CLEANUP_FORKS_MAX_BRANCHES=100
CLEANUP_FORKS_BATCH=10
CLEANUP_FORKS_IGNORE_PRS=false
CLEANUP_FORKS_IGNORE_POPULARITY=false
CLEANUP_FORKS_DEFAULT_BRANCH_ONLY=false
CLEANUP_FORKS_INCLUDE_ARCHIVED=false
CLEANUP_FORKS_INCLUDE_ORPHANS=false
CLEANUP_FORKS_REPORT=false
CLEANUP_FORKS_FORMAT="table"
CLEANUP_FORKS_OUT="cleanup-forks.txt"
CLEANUP_FORKS_SAVE_LIST=false
CLEANUP_FORKS_FROM=""
CLEANUP_FORKS_NO_VERIFY=false

cmd_cleanup_forks_usage() {
  cat <<EOF
${BOLD}github-helpers cleanup-forks${NC} ${DIM}v${VERSION}${NC} — Audit forks, delete only the inactive ones
                                        ${DIM}(alias: github-helpers forks)${NC}

${BOLD}USAGE${NC}
  github-helpers cleanup-forks [options]
  github-helpers cleanup-forks --report -v
  github-helpers cleanup-forks --from cleanup-forks.txt

${BOLD}TARGET${NC}
  --user NAME             Target user (default: authenticated user)
  --org NAME              Target organization
  --limit N               Max forks to examine (default: ${CLEANUP_FORKS_LIMIT})

${BOLD}PROTECTION${NC} (all ON by default — a fork is KEPT if any signal fires)
  --older-than N          Only consider forks untouched for N days (default: ${CLEANUP_FORKS_OLDER_THAN})
  --ignore-open-prs       Do NOT protect forks that have an open pull request
  --ignore-popularity     Do NOT protect forks with stars / watchers / forks
  --default-branch-only   Only inspect the default branch (ignore other branches)
  --include-archived      Also consider archived forks
  --include-orphans       Also consider forks whose upstream is gone or private
                          ${DIM}(divergence CANNOT be verified — extra confirmation)${NC}
  --max-branches N        Protect, without verifying, above N branches (max 100)

${BOLD}I/O${NC}
  --report                Audit only — classify every fork, never delete
  --format FORMAT         Report format: table, json, csv (default: table)
  --out FILE              Save deletion candidates to FILE
                          (default: ${CLEANUP_FORKS_OUT}; implies --save-list)
  --save-list             Save the candidate list even outside --dry-run
  --from FILE             Skip scanning — delete the repos listed in FILE
  --no-verify             With --from, skip re-checking protections ${DIM}(dangerous)${NC}

${BOLD}FLAGS${NC}
  --dry-run               Preview only — saves the candidate list, deletes nothing
  -y, --yes               Skip confirmation prompt
  -v, --verbose           Show protected forks and per-branch detail
  -h, --help              Show this help

${BOLD}WORKFLOW${NC}
  1. Audit:    github-helpers cleanup-forks --report -v
  2. Preview:  github-helpers cleanup-forks --dry-run
  3. Edit:     vim ${CLEANUP_FORKS_OUT}
  4. Execute:  github-helpers cleanup-forks --from ${CLEANUP_FORKS_OUT}

${BOLD}EXAMPLES${NC}
  github-helpers forks --report
  github-helpers cleanup-forks --older-than 180 --dry-run
  github-helpers cleanup-forks --org my-company --older-than 365 --dry-run
  github-helpers cleanup-forks --default-branch-only --ignore-popularity -y

${BOLD}NOTE${NC}
  Deleting a fork permanently closes any open pull request opened from it.
  Deletion requires the 'delete_repo' token scope:
    gh auth refresh -h github.com -s delete_repo
EOF
  exit 0
}

cmd_cleanup_forks_parse_args() {
  while [ $# -gt 0 ]; do
    case "$1" in
      --user)                     need_arg "--user" "${2:-}"; CLEANUP_FORKS_TARGET="$2"; CLEANUP_FORKS_TARGET_TYPE="user"; shift 2 ;;
      --org)                      need_arg "--org" "${2:-}"; CLEANUP_FORKS_TARGET="$2"; CLEANUP_FORKS_TARGET_TYPE="org"; shift 2 ;;
      --limit)                    need_arg "--limit" "${2:-}"; CLEANUP_FORKS_LIMIT="$2"; shift 2 ;;
      --older-than)               need_arg "--older-than" "${2:-}"; CLEANUP_FORKS_OLDER_THAN="$2"; shift 2 ;;
      --max-branches)             need_arg "--max-branches" "${2:-}"; CLEANUP_FORKS_MAX_BRANCHES="$2"; shift 2 ;;
      --format)                   need_arg "--format" "${2:-}"; CLEANUP_FORKS_FORMAT="$2"; shift 2 ;;
      --out)                      need_arg "--out" "${2:-}"; CLEANUP_FORKS_OUT="$2"; CLEANUP_FORKS_SAVE_LIST=true; shift 2 ;;
      --from)                     need_arg "--from" "${2:-}"; CLEANUP_FORKS_FROM="$2"; shift 2 ;;
      --ignore-open-prs)          CLEANUP_FORKS_IGNORE_PRS=true; shift ;;
      --ignore-popularity|--ignore-stars) CLEANUP_FORKS_IGNORE_POPULARITY=true; shift ;;
      --default-branch-only)      CLEANUP_FORKS_DEFAULT_BRANCH_ONLY=true; shift ;;
      --include-archived)         CLEANUP_FORKS_INCLUDE_ARCHIVED=true; shift ;;
      --include-orphans)          CLEANUP_FORKS_INCLUDE_ORPHANS=true; shift ;;
      --report)                   CLEANUP_FORKS_REPORT=true; shift ;;
      --save-list)                CLEANUP_FORKS_SAVE_LIST=true; shift ;;
      --no-verify)                CLEANUP_FORKS_NO_VERIFY=true; shift ;;
      --dry-run)                  DRY_RUN=true; shift ;;
      -y|--yes)                   AUTO_YES=true; shift ;;
      -v|--verbose)               VERBOSE=true; shift ;;
      -h|--help)                  cmd_cleanup_forks_usage ;;
      *) die "cleanup-forks: unknown option: $1" ;;
    esac
  done

  case "$CLEANUP_FORKS_FORMAT" in
    table|json|csv) ;;
    *) die "cleanup-forks: invalid --format '${CLEANUP_FORKS_FORMAT}' (use table, json or csv)" ;;
  esac
  [[ "$CLEANUP_FORKS_OLDER_THAN" =~ ^[0-9]+$ ]] || die "cleanup-forks: --older-than must be a whole number of days"
  [[ "$CLEANUP_FORKS_LIMIT" =~ ^[0-9]+$ ]] || die "cleanup-forks: --limit must be a whole number"
  [[ "$CLEANUP_FORKS_MAX_BRANCHES" =~ ^[0-9]+$ ]] || die "cleanup-forks: --max-branches must be a whole number"

  # A single GraphQL page tops out at 100 refs, so anything above that cannot
  # be verified exhaustively. Clamp rather than silently judge partial data.
  if [ "$CLEANUP_FORKS_MAX_BRANCHES" -gt 100 ]; then
    CLEANUP_FORKS_MAX_BRANCHES=100
  fi

  if $CLEANUP_FORKS_REPORT && [ -n "$CLEANUP_FORKS_FROM" ]; then
    die "cleanup-forks: --report and --from are mutually exclusive"
  fi
  if [ -n "$CLEANUP_FORKS_FROM" ] && [ ! -f "$CLEANUP_FORKS_FROM" ]; then
    die "cleanup-forks: file not found: ${CLEANUP_FORKS_FROM}"
  fi
}

# ── Cheap classifier (pure: no network, no side effects) ─────────────────────
# cmd_cleanup_forks_cheap_verdict <nwo> <parent> <archived> <locked> <empty>
#                                 <stars> <forks> <watchers> <pushed> <created> <cutoff>
# echoes "<VERDICT>\t<reason>"; VERDICT is PROTECTED, SKIPPED or PROBE.
#
# INVARIANT: this function can never emit DELETABLE. Anything it cannot read
# becomes SKIPPED, so a missing or malformed value is never a deletion.
cmd_cleanup_forks_cheap_verdict() {
  local nwo="$1" parent="$2" archived="$3" locked="$4" empty="$5" \
        stars="$6" forks="$7" watchers="$8" pushed="$9" created="${10}" cutoff="${11}"

  if [ -z "$nwo" ]; then
    printf 'SKIPPED\tmalformed record\n'; return 0
  fi

  # An unreadable counter means the record is corrupt -> skip, never delete.
  local f
  for f in "$stars" "$forks" "$watchers"; do
    if [[ ! "$f" =~ ^[0-9]+$ ]]; then
      printf 'SKIPPED\tunreadable metadata\n'; return 0
    fi
  done

  if [ "$locked" = "true" ]; then
    printf 'PROTECTED\tlocked (migration in progress)\n'; return 0
  fi

  # Orphan: upstream deleted, turned private, or otherwise inaccessible.
  # Divergence cannot be computed, so this is never deletable by default.
  if [ -z "$parent" ] && ! $CLEANUP_FORKS_INCLUDE_ORPHANS; then
    printf 'PROTECTED\torphan: upstream unavailable (use --include-orphans)\n'; return 0
  fi

  if [ "$archived" = "true" ] && ! $CLEANUP_FORKS_INCLUDE_ARCHIVED; then
    printf 'PROTECTED\tarchived (use --include-archived)\n'; return 0
  fi

  if ! $CLEANUP_FORKS_IGNORE_POPULARITY; then
    if [ "$stars" -gt 0 ];    then printf 'PROTECTED\t%s star(s)\n' "$stars"; return 0; fi
    if [ "$watchers" -gt 0 ]; then printf 'PROTECTED\t%s watcher(s)\n' "$watchers"; return 0; fi
    if [ "$forks" -gt 0 ];    then printf 'PROTECTED\tforked %s time(s) by others\n' "$forks"; return 0; fi
  fi

  # ISO-8601 UTC sorts lexicographically, so [[ > ]] is a valid date compare.
  if [ -n "$cutoff" ]; then
    if [ -z "$pushed" ] && [ -z "$created" ]; then
      printf 'SKIPPED\tno timestamps\n'; return 0
    fi
    if [ -n "$pushed" ] && [[ "$pushed" > "$cutoff" ]]; then
      printf 'PROTECTED\tpushed %s (within --older-than)\n' "${pushed%%T*}"; return 0
    fi
    if [ -n "$created" ] && [[ "$created" > "$cutoff" ]]; then
      printf 'PROTECTED\tcreated %s (within --older-than)\n' "${created%%T*}"; return 0
    fi
  fi

  printf 'PROBE\t\n'
}

# ── Phase 1: fork metadata sweep (shared with sync-forks) ────────────────────
# cmd_forks_fetch_meta <login> <limit> -> 15-column TSV on stdout
#   1 nameWithOwner        6 fork default branch oid   11 forkCount
#   2 parent nameWithOwner 7 isArchived                12 watchers
#   3 parent default ref   8 isLocked                  13 pushedAt
#   4 parent default oid   9 isEmpty                   14 createdAt
#   5 fork default branch 10 stargazerCount            15 diskUsage
# Costs 1 GraphQL point per 100 forks. Works for both users and orgs:
# repositoryOwner resolves either without an inline fragment.
cmd_forks_fetch_meta() {
  local login="$1" limit="${2:-1000}"
  local has_next="true" fetched=0 page=100 rc result gql_error count total
  local -a cursor_arg=("-F" "cursor=null")

  while [ "$has_next" = "true" ]; do
    page=$(( limit - fetched ))
    [ "$page" -gt 100 ] && page=100
    if [ "$page" -le 0 ]; then break; fi

    rc=0
    result=$(gh_api_retry graphql -f query='
      query($login: String!, $cursor: String, $page: Int!) {
        repositoryOwner(login: $login) {
          repositories(first: $page, isFork: true, ownerAffiliations: [OWNER],
                       after: $cursor, orderBy: {field: PUSHED_AT, direction: DESC}) {
            totalCount
            pageInfo { hasNextPage endCursor }
            nodes {
              nameWithOwner
              isArchived
              isLocked
              isEmpty
              diskUsage
              stargazerCount
              forkCount
              watchers { totalCount }
              pushedAt
              createdAt
              defaultBranchRef { name target { ... on Commit { oid } } }
              parent {
                nameWithOwner
                defaultBranchRef { name target { ... on Commit { oid } } }
              }
            }
          }
        }
      }' -f login="$login" -F page="$page" "${cursor_arg[@]}") || rc=$?

    # A partial failure still carries usable data plus an errors[] array, so
    # never `|| die` here: report and keep whatever resolved.
    gql_error=$(printf '%s' "$result" | jq -r '.errors[0].message // empty' 2>/dev/null || true)
    if [ -n "$gql_error" ]; then
      warn "GitHub API: ${gql_error}"
    fi
    if [ "$rc" -ne 0 ] && [ -z "$gql_error" ]; then
      die "GraphQL request failed. Check your network and gh auth."
    fi
    if ! printf '%s' "$result" | jq -e '.data.repositoryOwner' >/dev/null 2>&1; then
      die "cleanup-forks: no such user or organization: ${login}"
    fi

    printf '%s' "$result" | jq -r '
      .data.repositoryOwner.repositories.nodes[]? | [
        .nameWithOwner,
        (.parent.nameWithOwner // ""),
        (.parent.defaultBranchRef.name // ""),
        (.parent.defaultBranchRef.target.oid // ""),
        (.defaultBranchRef.name // ""),
        (.defaultBranchRef.target.oid // ""),
        (.isArchived | tostring),
        (.isLocked | tostring),
        (.isEmpty | tostring),
        (.stargazerCount | tostring),
        (.forkCount | tostring),
        (.watchers.totalCount | tostring),
        (.pushedAt // ""),
        (.createdAt // ""),
        ((.diskUsage // 0) | tostring)
      ] | @tsv'

    count=$(printf '%s' "$result" | jq '.data.repositoryOwner.repositories.nodes | length' 2>/dev/null || echo 0)
    total=$(printf '%s' "$result" | jq '.data.repositoryOwner.repositories.totalCount' 2>/dev/null || echo 0)
    fetched=$((fetched + count))
    [ "$count" -gt 0 ] && echo -e "  ${DIM}Fetched ${fetched}/${total} forks...${NC}" >&2

    has_next=$(printf '%s' "$result" | jq -r '.data.repositoryOwner.repositories.pageInfo.hasNextPage' 2>/dev/null || echo false)
    local end_cursor
    end_cursor=$(printf '%s' "$result" | jq -r '.data.repositoryOwner.repositories.pageInfo.endCursor // empty' 2>/dev/null || true)
    [ -z "$end_cursor" ] && break
    if [ "$fetched" -ge "$limit" ]; then
      if [ "$total" -gt "$fetched" ]; then
        warn "limited to ${fetched} of ${total} forks — raise it with --limit"
      fi
      break
    fi
    cursor_arg=("-f" "cursor=${end_cursor}")
  done
}

# ── Phase 2: aliased batch probe ─────────────────────────────────────────────
# Builds one GraphQL document covering N forks. Repo names travel as GraphQL
# variables, never interpolated into the query text.
# Sets CF_QUERY, CF_GQL_ARGS (gh api argv) and CF_BATCH_META (jq --argjson
# payload). These are globals rather than a return value on purpose: a command
# substitution would run this in a subshell and drop every assignment.
CF_QUERY=""
CF_GQL_ARGS=()
CF_BATCH_META=""
cmd_cleanup_forks_build_batch_query() {
  local -a items=("$@")
  local i=0 decls="" body="" meta="" nwo parent parent_ref owner name alias
  CF_GQL_ARGS=()

  for entry in "${items[@]}"; do
    IFS=$'\x1f' read -r nwo parent parent_ref _fork_ref <<< "$entry"
    alias="f${i}"
    owner="${nwo%%/*}"
    name="${nwo#*/}"
    decls="${decls}\$o${i}: String!, \$n${i}: String!, "
    CF_GQL_ARGS+=("-f" "o${i}=${owner}" "-f" "n${i}=${name}")

    local compare_field=""
    if [ -n "$parent" ] && [ -n "$parent_ref" ]; then
      decls="${decls}\$h${i}: String!, "
      CF_GQL_ARGS+=("-f" "h${i}=${parent%%/*}:${parent_ref}")
      compare_field="compare(headRef: \$h${i}) { aheadBy behindBy status }"
    fi

    body="${body}
  ${alias}: repository(owner: \$o${i}, name: \$n${i}) {
    nameWithOwner
    refs(refPrefix: \"refs/heads/\", first: 100) {
      totalCount
      nodes {
        name
        ${compare_field}
        associatedPullRequests(states: [OPEN], first: 10) {
          totalCount
          nodes { number isDraft baseRepository { nameWithOwner } }
        }
      }
    }
  }"
    meta="${meta}$(jq -nc --arg k "$alias" --arg nwo "$nwo" --arg parent "$parent" \
      --arg def "$_fork_ref" '{key:$k, value:{nwo:$nwo, parent:$parent, default:$def}}')"$'\n'
    i=$((i + 1))
  done

  decls="${decls%, }"
  CF_BATCH_META=$(printf '%s' "$meta" | jq -sc 'from_entries')
  CF_QUERY=$(printf 'query(%s) {%s\n}\n' "$decls" "$body")
}

# cmd_cleanup_forks_probe_batch <entry...> -> "<VERDICT>\t<nwo>\t<reason>" lines
cmd_cleanup_forks_probe_batch() {
  local rc=0 result
  cmd_cleanup_forks_build_batch_query "$@"

  result=$(gh_api_retry graphql -f query="$CF_QUERY" "${CF_GQL_ARGS[@]}") || rc=$?
  if [ -z "$result" ]; then
    # Total failure: every fork in the batch is unverified, so none is deletable.
    printf '%s' "$CF_BATCH_META" | jq -r '.[] | ["SKIPPED", .nwo, "API error: batch request failed"] | @tsv'
    return 0
  fi

  printf '%s' "$result" | jq -r \
    --argjson meta "$CF_BATCH_META" \
    --argjson opt "$(jq -nc \
        --argjson maxBranches "$CLEANUP_FORKS_MAX_BRANCHES" \
        --argjson ignorePrs "$CLEANUP_FORKS_IGNORE_PRS" \
        --argjson defaultOnly "$CLEANUP_FORKS_DEFAULT_BRANCH_ONLY" \
        '{maxBranches:$maxBranches, ignorePrs:$ignorePrs, defaultOnly:$defaultOnly}')" '
    # NOTE: compare() is evaluated FROM the fork ref, so the names are inverted:
    #   compare.behindBy == commits the FORK branch has that the parent lacks  <- "ahead"
    #   compare.aheadBy  == commits the parent has that the fork branch lacks  <- "behind"
    # Verified: fork branch with 1 own commit -> GraphQL behindBy=1, and
    # REST /compare/main...user:branch -> ahead_by=1.
    def classify($m; $o):
      if . == null then ["SKIPPED", "API error: repository unreadable"]
      elif ((.refs.totalCount // 0) > $o.maxBranches) then
        ["PROTECTED", "\(.refs.totalCount) branches (> --max-branches \($o.maxBranches)), not verified"]
      else
        (.refs.nodes // []) as $refs
        | [ $refs[] | .associatedPullRequests.nodes[]? ] as $prs
        | if (($o.ignorePrs | not) and (($prs | length) > 0)) then
            ($prs | map(select(.baseRepository.nameWithOwner != $m.nwo))) as $up
            | if ($up | length) > 0 then
                ["PROTECTED", "open PR " + ($up | map("#\(.number)->\(.baseRepository.nameWithOwner)") | join(", "))]
              else
                ["PROTECTED", "\($prs | length) open PR(s) (internal)"]
              end
          else
            (if $o.defaultOnly then [ $refs[] | select(.name == $m.default) ] else $refs end) as $c
            | if ($c | length) == 0 then ["SKIPPED", "no branches resolved"]
              elif ($m.parent == "") then
                (if ($c | length) == 1
                 then ["DELETABLE", "orphan; 1 branch, no open PRs - divergence UNVERIFIED"]
                 else ["PROTECTED", "orphan with \($c | length) branches - divergence UNVERIFIED"]
                 end)
              elif (([ $c[] | select(.compare == null) ] | length) > 0) then
                ["SKIPPED", "compare failed on: " + ([ $c[] | select(.compare == null) | .name ] | join(", "))]
              else
                ([ $c[] | {n: .name, a: .compare.behindBy} ] | max_by(.a)) as $top
                | if (($top.a // 0) > 0)
                  then ["PROTECTED", "\($top.a) commit(s) ahead on \($top.n)"]
                  else ["DELETABLE", "0 ahead on \($c | length) branch(es)"]
                  end
              end
          end
      end;

    . as $resp
    | ([ ($resp.errors // [])[] | select(.path != null) | .path[0] ] | unique) as $failed
    | ($resp.data // {}) as $data
    | [ $meta | keys[] ]
    | map(
        . as $k
        | $meta[$k] as $m
        | (if ($failed | index($k)) then ["SKIPPED", "API error on this repository"]
           else ($data[$k] | classify($m; $opt)) end) as $v
        | [$v[0], $m.nwo, $v[1]] | @tsv
      ) | .[]'
}

# ── Rendering ────────────────────────────────────────────────────────────────
# Escape sequences are allowed in the printf FORMAT string but never in an
# argument to a padded conversion, which is what breaks column alignment.
cmd_cleanup_forks_row() {
  printf "  %s%-9s%s %-45s %s%s%s\n" "$1" "$2" "$NC" "$3" "$DIM" "$4" "$NC"
}

cmd_cleanup_forks_render() {
  local class_file="$1" total="$2"

  if [ "$CLEANUP_FORKS_FORMAT" != "table" ]; then
    local rows
    rows=$(jq -R -s 'split("\n") | map(select(length > 0) | split("\t")
             | {verdict: .[0], repo: .[1], reason: .[2]})' < "$class_file")
    render_rows "$CLEANUP_FORKS_FORMAT" "$rows"
    return 0
  fi

  echo ""
  printf "  ${BOLD}%-9s %-45s %s${NC}\n" "STATUS" "REPOSITORY" "REASON"
  printf "  ${DIM}%-9s %-45s %s${NC}\n" "─────────" "─────────────────────────────────────────────" "──────────────────────────"

  local verdict nwo reason
  # DELETE first (next to the prompt), then SKIP (a warning the user must see),
  # then PROTECT (only under -v or --report; the counts suffice otherwise).
  while IFS=$'\t' read -r verdict nwo reason; do
    [ "$verdict" = "DELETABLE" ] && cmd_cleanup_forks_row "$YELLOW" "DELETE" "$nwo" "$reason"
  done < "$class_file"
  while IFS=$'\t' read -r verdict nwo reason; do
    [ "$verdict" = "SKIPPED" ] && cmd_cleanup_forks_row "$RED" "SKIP" "$nwo" "$reason"
  done < "$class_file"
  if $VERBOSE || $CLEANUP_FORKS_REPORT; then
    while IFS=$'\t' read -r verdict nwo reason; do
      [ "$verdict" = "PROTECTED" ] && cmd_cleanup_forks_row "$GREEN" "PROTECT" "$nwo" "$reason"
    done < "$class_file"
  fi

  local n_prot n_del n_skip n_orph
  n_prot=$(awk -F'\t' '$1=="PROTECTED"' "$class_file" | wc -l | tr -d ' ')
  n_del=$(awk -F'\t' '$1=="DELETABLE"' "$class_file" | wc -l | tr -d ' ')
  n_skip=$(awk -F'\t' '$1=="SKIPPED"' "$class_file" | wc -l | tr -d ' ')
  n_orph=$(grep -c 'orphan' "$class_file" || true)
  echo ""
  echo -e "  ${BOLD}${total}${NC} forks   •   ${GREEN}PROTECTED ${n_prot}${NC}   •   ${YELLOW}DELETABLE ${n_del}${NC}   •   ${RED}SKIPPED ${n_skip}${NC}   •   ${DIM}ORPHANS ${n_orph}${NC}"
}

# ── Deletion ─────────────────────────────────────────────────────────────────
cmd_cleanup_forks_delete() {
  local list_file="$1"
  local deleted=0 fail=0 repo

  while IFS= read -r repo; do
    [ -z "$repo" ] && continue
    if gh repo delete "$repo" --yes 2>/dev/null; then
      deleted=$((deleted + 1))
      echo -e "  ${GREEN}DELETED${NC}  $repo"
    else
      fail=$((fail + 1))
      echo -e "  ${RED}FAILED${NC}   $repo"
    fi
  done < "$list_file"

  echo ""
  echo -e "${GREEN}Done!${NC} Deleted: ${BOLD}${deleted}${NC}, Failed: ${BOLD}${fail}${NC}"
}

cmd_cleanup_forks_main() {
  cmd_cleanup_forks_parse_args "$@"
  preflight_check
  skip_init

  if ! $CLEANUP_FORKS_REPORT && ! require_scope "delete_repo"; then
    warn "your token has no 'delete_repo' scope — deletions will fail with 403."
    warn "run: gh auth refresh -h github.com -s delete_repo"
  fi

  if [ -z "$CLEANUP_FORKS_TARGET" ]; then
    CLEANUP_FORKS_TARGET=$(get_username)
    CLEANUP_FORKS_TARGET_TYPE="user"
  fi

  # Chrome goes to stderr whenever stdout carries a machine-readable payload.
  local out=1
  [ "$CLEANUP_FORKS_FORMAT" != "table" ] && out=2

  {
    header "Fork Cleanup"
    echo -e "  Target:      ${BOLD}${CLEANUP_FORKS_TARGET}${NC}"
  } >&$out

  local cutoff=""
  if [ "$CLEANUP_FORKS_OLDER_THAN" -gt 0 ]; then
    cutoff=$(cutoff_date "$CLEANUP_FORKS_OLDER_THAN" days)
    echo -e "  Older than:  ${BOLD}${CLEANUP_FORKS_OLDER_THAN}${NC} days (before ${cutoff%%T*})" >&$out
  fi

  local -a protections=()
  $CLEANUP_FORKS_IGNORE_PRS         || protections+=("open PRs")
  $CLEANUP_FORKS_DEFAULT_BRANCH_ONLY && protections+=("default branch only") || protections+=("all branches")
  $CLEANUP_FORKS_IGNORE_POPULARITY  || protections+=("popularity")
  $CLEANUP_FORKS_INCLUDE_ARCHIVED   || protections+=("archived")
  $CLEANUP_FORKS_INCLUDE_ORPHANS    || protections+=("orphans")
  local prot_str
  prot_str=$(printf '%s, ' "${protections[@]}")
  {
    echo -e "  Protections: ${BOLD}${prot_str%, }${NC}"
    $DRY_RUN && echo -e "  Mode:        ${YELLOW}DRY RUN${NC}"
    $CLEANUP_FORKS_REPORT && echo -e "  Mode:        ${CYAN}REPORT (read-only)${NC}"
    echo ""
  } >&$out

  # ── --from --no-verify: straight to deletion, no scan ──────────────────────
  if [ -n "$CLEANUP_FORKS_FROM" ] && $CLEANUP_FORKS_NO_VERIFY; then
    warn "--no-verify: protections are NOT re-checked for the listed repos"
    local n_from from_file
    from_file=$(tmp_new)
    list_entries "$CLEANUP_FORKS_FROM" | sort -u > "$from_file"
    n_from=$(count_lines "$from_file")
    [ "$n_from" -eq 0 ] && { echo -e "${GREEN}Nothing to delete.${NC}"; exit 0; }
    sed 's/^/  /' "$from_file"
    if $DRY_RUN; then
      echo -e "${YELLOW}DRY RUN — no forks were deleted.${NC}"; exit 0
    fi
    if ! confirm "Delete ${n_from} fork(s) WITHOUT verification? This is irreversible."; then
      echo "Cancelled."; exit 0
    fi
    cmd_cleanup_forks_delete "$from_file"
    exit 0
  fi

  # ── Phase 1 ────────────────────────────────────────────────────────────────
  local meta_file class_file probe_file
  meta_file=$(tmp_new); class_file=$(tmp_new); probe_file=$(tmp_new)

  echo -e "${DIM}Fetching forks...${NC}" >&$out
  cmd_forks_fetch_meta "$CLEANUP_FORKS_TARGET" "$CLEANUP_FORKS_LIMIT" > "$meta_file"

  # --from restricts the scan to the listed repos, but still re-verifies them:
  # a list from last week may name a fork that has since gained a pull request.
  if [ -n "$CLEANUP_FORKS_FROM" ]; then
    local want_file kept_file
    want_file=$(tmp_new); kept_file=$(tmp_new)
    list_entries "$CLEANUP_FORKS_FROM" | sort -u > "$want_file"
    awk -F'\t' 'NR==FNR {want[$1]; next} $1 in want' "$want_file" "$meta_file" > "$kept_file"
    local missing
    missing=$(awk -F'\t' 'NR==FNR {have[$1]; next} !($1 in have)' "$kept_file" "$want_file" || true)
    if [ -n "$missing" ]; then
      while IFS= read -r m; do
        [ -n "$m" ] && skip_note "$m" "not a fork of ${CLEANUP_FORKS_TARGET} (or already gone)"
      done <<< "$missing"
    fi
    mv "$kept_file" "$meta_file"
  fi

  local total
  total=$(count_lines "$meta_file")
  if [ "$total" -eq 0 ]; then
    if [ -z "$CLEANUP_FORKS_FROM" ] && { $DRY_RUN || $CLEANUP_FORKS_SAVE_LIST; } && ! $CLEANUP_FORKS_REPORT; then
      list_none "$CLEANUP_FORKS_OUT"
    fi
    echo -e "${GREEN}No forks found.${NC}" >&$out
    print_skips
    exit 0
  fi

  # ── Cheap pass (no network) ────────────────────────────────────────────────
  # `done < file`, never a pipe: a subshell would lose everything written here.
  local nwo parent parent_ref parent_oid fork_ref fork_oid archived locked empty \
        stars forks watchers pushed created disk verdict reason
  while IFS=$'\x1f' read -r nwo parent parent_ref parent_oid fork_ref fork_oid \
                          archived locked empty stars forks watchers pushed created disk; do
    IFS=$'\t' read -r verdict reason < <(cmd_cleanup_forks_cheap_verdict \
      "$nwo" "$parent" "$archived" "$locked" "$empty" \
      "$stars" "$forks" "$watchers" "$pushed" "$created" "$cutoff")
    if [ "$verdict" = "PROBE" ]; then
      printf '%s\x1f%s\x1f%s\x1f%s\n' "$nwo" "$parent" "$parent_ref" "$fork_ref" >> "$probe_file"
    else
      printf '%s\t%s\t%s\n' "$verdict" "$nwo" "$reason" >> "$class_file"
    fi
  done < <(tsv_fields < "$meta_file")

  # ── Phase 2 (batched GraphQL) ──────────────────────────────────────────────
  local n_probe
  n_probe=$(count_lines "$probe_file")
  if [ "$n_probe" -gt 0 ]; then
    local batches=$(( (n_probe + CLEANUP_FORKS_BATCH - 1) / CLEANUP_FORKS_BATCH ))
    echo -e "  ${DIM}Probing ${n_probe} candidate forks (${batches} batch(es))...${NC}" >&$out
    local -a batch=()
    local entry
    while IFS= read -r entry; do
      [ -z "$entry" ] && continue
      batch+=("$entry")
      if [ "${#batch[@]}" -ge "$CLEANUP_FORKS_BATCH" ]; then
        cmd_cleanup_forks_probe_batch "${batch[@]}" >> "$class_file"
        batch=()
      fi
    done < "$probe_file"
    if [ "${#batch[@]}" -gt 0 ]; then
      cmd_cleanup_forks_probe_batch "${batch[@]}" >> "$class_file"
    fi
  fi

  # Every skip is a fork we could NOT verify. Say so out loud.
  while IFS=$'\t' read -r verdict nwo reason; do
    [ "$verdict" = "SKIPPED" ] && warn "${nwo}: ${reason} — skipped, will NOT be deleted"
  done < "$class_file"

  cmd_cleanup_forks_render "$class_file" "$total"

  if $CLEANUP_FORKS_REPORT; then
    print_skips
    exit 0
  fi

  # ── Candidate list ─────────────────────────────────────────────────────────
  # The saved list is a copy: another run may write it while the prompt waits.
  local cand_file saved_file=""
  cand_file=$(tmp_new)
  awk -F'\t' '$1=="DELETABLE" {print $2}' "$class_file" | sort -u > "$cand_file"
  if $DRY_RUN || $CLEANUP_FORKS_SAVE_LIST; then
    saved_file="$CLEANUP_FORKS_OUT"
    cp "$cand_file" "$saved_file"
  fi

  local n_cand
  n_cand=$(count_lines "$cand_file")
  if [ "$n_cand" -eq 0 ]; then
    echo ""
    echo -e "${GREEN}Nothing to clean up — every fork is protected.${NC}"
    print_skips
    exit 0
  fi

  if $DRY_RUN; then
    echo ""
    echo -e "${YELLOW}DRY RUN — no forks were deleted.${NC}"
    echo -e "List saved to: ${BOLD}${saved_file}${NC}"
    echo -e "Review it, then run:"
    # --from re-checks every fork with the options of its own run: without the
    # same target and opt-outs it would keep all or part of this list.
    local again="github-helpers cleanup-forks"
    [ "$CLEANUP_FORKS_TARGET_TYPE" = "org" ] && again="${again} --org ${CLEANUP_FORKS_TARGET}"
    [ "$CLEANUP_FORKS_OLDER_THAN" = 30 ] || again="${again} --older-than ${CLEANUP_FORKS_OLDER_THAN}"
    $CLEANUP_FORKS_IGNORE_PRS          && again="${again} --ignore-open-prs"
    $CLEANUP_FORKS_IGNORE_POPULARITY   && again="${again} --ignore-popularity"
    $CLEANUP_FORKS_DEFAULT_BRANCH_ONLY && again="${again} --default-branch-only"
    $CLEANUP_FORKS_INCLUDE_ARCHIVED    && again="${again} --include-archived"
    $CLEANUP_FORKS_INCLUDE_ORPHANS     && again="${again} --include-orphans"
    echo -e "  ${BOLD}${again} --from ${saved_file}${NC}"
    print_skips
    exit 0
  fi

  # ── Orphan gate: unverifiable divergence gets its own confirmation ─────────
  local orphan_count orphan_file
  orphan_file=$(tmp_new)
  awk -F'\t' '$1=="DELETABLE" && $3 ~ /orphan/ {print $2}' "$class_file" | sort -u > "$orphan_file"
  orphan_count=$(count_lines "$orphan_file")
  if [ "$orphan_count" -gt 0 ]; then
    echo ""
    warn "${orphan_count} candidate(s) are orphaned forks — their commit divergence could NOT be verified."
    if ! confirm "Include ${orphan_count} UNVERIFIED orphan fork(s) in the deletion?"; then
      local trimmed
      trimmed=$(tmp_new)
      grep -vxF -f "$orphan_file" "$cand_file" > "$trimmed" || true
      mv "$trimmed" "$cand_file"
      if [ -n "$saved_file" ]; then cp "$cand_file" "$saved_file"; fi
      n_cand=$(count_lines "$cand_file")
      echo -e "  ${DIM}Orphans excluded — ${n_cand} candidate(s) left.${NC}"
      [ "$n_cand" -eq 0 ] && { echo -e "${GREEN}Nothing left to delete.${NC}"; print_skips; exit 0; }
    fi
  fi

  echo ""
  if ! confirm "Delete ${n_cand} fork(s)? This is irreversible and closes any open PR from them."; then
    echo "Cancelled."
    exit 0
  fi
  if [ -n "$saved_file" ] && ! cmp -s "$cand_file" "$saved_file"; then
    die "cleanup-forks: ${saved_file} changed while the prompt waited, nothing was deleted. Run it again with --from ${saved_file}"
  fi

  cmd_cleanup_forks_delete "$cand_file"
  print_skips
}

# =============================================================================
# COMMAND: archive-repos
# =============================================================================

cmd_archive_repos_usage() {
  cat <<EOF
${BOLD}github-helpers archive-repos${NC} ${DIM}v${VERSION}${NC} — Archive inactive repos in batch

${BOLD}USAGE${NC}
  github-helpers archive-repos [options]

${BOLD}OPTIONS${NC}
  --user NAME             Target user (default: authenticated user)
  --org NAME              Target organization
  --inactive-months N     Repos with no push in N months (default: 12)
  --language LANG         Filter by primary language
  --topic TOPIC           Filter by topic
  --dry-run               List repos without archiving
  -y, --yes               Skip confirmation prompt
  -v, --verbose           Show detailed output
  -h, --help              Show this help

${BOLD}EXAMPLES${NC}
  github-helpers archive-repos --inactive-months 24 --dry-run
  github-helpers archive-repos --org my-company --inactive-months 12 -y
EOF
  exit 0
}

cmd_archive_repos_main() {
  local target="" target_type="" inactive_months=12 language="" topic="" dry_run=false

  while [ $# -gt 0 ]; do
    case "$1" in
      --user)             need_arg "--user" "${2:-}"; target="$2"; target_type="user"; shift 2 ;;
      --org)              need_arg "--org" "${2:-}"; target="$2"; target_type="org"; shift 2 ;;
      --inactive-months)  need_arg "--inactive-months" "${2:-}"; inactive_months="$2"; shift 2 ;;
      --language)         need_arg "--language" "${2:-}"; language="$2"; shift 2 ;;
      --topic)            need_arg "--topic" "${2:-}"; topic="$2"; shift 2 ;;
      --dry-run)          dry_run=true; DRY_RUN=true; shift ;;
      -y|--yes)           AUTO_YES=true; shift ;;
      -v|--verbose)       VERBOSE=true; shift ;;
      -h|--help)          cmd_archive_repos_usage ;;
      *) die "archive-repos: unknown option: $1" ;;
    esac
  done

  preflight_check

  if [ -z "$target" ]; then
    target=$(get_username)
    target_type="user"
  fi

  local cutoff
  cutoff=$(cutoff_date "$inactive_months" months)

  echo -e "${BOLD}${CYAN}Archive Repos${NC} ${DIM}v${VERSION}${NC}"
  echo -e "${DIM}─────────────────────────────────────────────${NC}"
  echo -e "  Target:   ${BOLD}${target}${NC}"
  echo -e "  Inactive: ${BOLD}>${inactive_months} months${NC} (before ${cutoff%%T*})"
  if $dry_run; then
    echo -e "  Mode:     ${YELLOW}DRY RUN${NC}"
  fi
  echo ""

  echo -e "${DIM}Fetching repos...${NC}"
  local -a flags=("--json" "nameWithOwner,pushedAt,isArchived" "--no-archived" "--source" "--limit" "$GH_ALL")
  [ -n "$language" ] && flags+=("--language" "$language")
  [ -n "$topic" ]    && flags+=("--topic" "$topic")

  local repos_json
  repos_json=$(gh_repos "$target" "${flags[@]}") || die "Failed to list repos"

  # Filter by inactivity
  local inactive_json
  inactive_json=$(echo "$repos_json" | jq --arg cutoff "$cutoff" '[.[] | select(.pushedAt < $cutoff)]')

  local total
  total=$(echo "$inactive_json" | jq 'length')

  if [ "$total" -eq 0 ]; then
    echo -e "${GREEN}No inactive repos found. Everything is active!${NC}"
    exit 0
  fi

  echo -e "${YELLOW}Found ${total} inactive repos${NC}"
  echo ""

  echo -e "${BOLD}Repos to archive:${NC}"
  echo "$inactive_json" | jq -r '.[] | [.nameWithOwner, .pushedAt] | @tsv' | \
    while IFS=$'\t' read -r nwo pushed; do
      echo -e "  ${DIM}•${NC} ${nwo} ${DIM}(last push: ${pushed%%T*})${NC}"
    done
  echo ""

  if $dry_run; then
    echo -e "${YELLOW}DRY RUN — no repos were archived.${NC}"
    exit 0
  fi

  if ! confirm "Archive ${total} repos?"; then
    echo "Cancelled."
    exit 0
  fi

  local archived=0 fail=0
  while IFS= read -r nwo; do
    if gh repo archive "$nwo" --yes 2>/dev/null; then
      archived=$((archived + 1))
      echo -e "  ${GREEN}ARCHIVED${NC}  $nwo"
    else
      fail=$((fail + 1))
      echo -e "  ${RED}FAILED${NC}    $nwo"
    fi
  done < <(echo "$inactive_json" | jq -r '.[].nameWithOwner')

  echo ""
  echo -e "${GREEN}Done!${NC} Archived: ${BOLD}${archived}${NC}, Failed: ${BOLD}${fail}${NC}"
}

# =============================================================================
# COMMAND: repo-audit
# =============================================================================

cmd_repo_audit_usage() {
  cat <<EOF
${BOLD}github-helpers repo-audit${NC} ${DIM}v${VERSION}${NC} — Scan repos for common issues

${BOLD}USAGE${NC}
  github-helpers repo-audit [options]

${BOLD}OPTIONS${NC}
  --user NAME             Target user (default: authenticated user)
  --org NAME              Target organization
  --language LANG         Filter by primary language
  --topic TOPIC           Filter by topic
  --limit N               Max repos to scan (default: all)
  -v, --verbose           Show passing checks too
  -h, --help              Show this help

${BOLD}CHECKS${NC}
  - Missing description
  - Missing LICENSE file
  - Missing README file
  - No default branch protection
  - No topics assigned

${BOLD}EXAMPLES${NC}
  github-helpers repo-audit
  github-helpers repo-audit --org my-company
  github-helpers repo-audit --language Shell -v
EOF
  exit 0
}

cmd_repo_audit_main() {
  local target="" target_type="" language="" topic="" limit="$GH_ALL"

  while [ $# -gt 0 ]; do
    case "$1" in
      --user)      need_arg "--user" "${2:-}"; target="$2"; target_type="user"; shift 2 ;;
      --org)       need_arg "--org" "${2:-}"; target="$2"; target_type="org"; shift 2 ;;
      --language)  need_arg "--language" "${2:-}"; language="$2"; shift 2 ;;
      --topic)     need_arg "--topic" "${2:-}"; topic="$2"; shift 2 ;;
      --limit)     need_arg "--limit" "${2:-}"; limit="$2"; shift 2 ;;
      -v|--verbose) VERBOSE=true; shift ;;
      -h|--help)   cmd_repo_audit_usage ;;
      *) die "repo-audit: unknown option: $1" ;;
    esac
  done

  preflight_check

  if [ -z "$target" ]; then
    target=$(get_username)
    target_type="user"
  fi

  echo -e "${BOLD}${CYAN}Repo Audit${NC} ${DIM}v${VERSION}${NC}"
  echo -e "${DIM}─────────────────────────────────────────────${NC}"
  echo -e "  Target: ${BOLD}${target}${NC}"
  echo ""

  echo -e "${DIM}Fetching repos...${NC}"
  local -a flags=("--json" "nameWithOwner,description,licenseInfo,hasWikiEnabled,repositoryTopics,defaultBranchRef" "--source" "--no-archived" "--limit" "$limit")
  [ -n "$language" ] && flags+=("--language" "$language")
  [ -n "$topic" ]    && flags+=("--topic" "$topic")

  local repos_json
  repos_json=$(gh_repos "$target" "${flags[@]}") || die "Failed to list repos"

  local total
  total=$(echo "$repos_json" | jq 'length')

  echo -e "Scanning ${BOLD}${total}${NC} repos..."
  echo ""

  skip_init
  local issues_total=0 repos_with_issues=0

  echo "$repos_json" | jq -c '.[]' | while IFS= read -r repo; do
    local nwo desc license topics
    nwo=$(echo "$repo" | jq -r '.nameWithOwner')
    desc=$(echo "$repo" | jq -r '.description // ""')
    license=$(echo "$repo" | jq -r '.licenseInfo.spdxId // ""')
    topics=$(echo "$repo" | jq -r '.repositoryTopics | length')

    local -a warnings=()

    [ -z "$desc" ] && warnings+=("no description")
    [ -z "$license" ] || [ "$license" = "NOASSERTION" ] && warnings+=("no license")
    [ "$topics" -eq 0 ] && warnings+=("no topics")

    # Check README via API
    local readme_rc=0
    gh_exists "$nwo" "repos/${nwo}/readme" </dev/null || readme_rc=$?
    [ "$readme_rc" -eq 1 ] && warnings+=("no README")

    if [ ${#warnings[@]} -gt 0 ]; then
      repos_with_issues=$((repos_with_issues + 1))
      issues_total=$((issues_total + ${#warnings[@]}))
      local warning_str
      warning_str=$(IFS=', '; echo "${warnings[*]}")
      echo -e "  ${YELLOW}!${NC} ${BOLD}${nwo}${NC} — ${warning_str}"
    elif $VERBOSE; then
      echo -e "  ${GREEN}✓${NC} ${nwo}"
    fi
  done

  echo ""
  echo -e "${BOLD}Audit complete.${NC}"
  print_skips
}

# =============================================================================
# COMMAND: stats
# =============================================================================

cmd_stats_usage() {
  cat <<EOF
${BOLD}github-helpers stats${NC} ${DIM}v${VERSION}${NC} — Quick GitHub profile stats

${BOLD}USAGE${NC}
  github-helpers stats [options]

${BOLD}OPTIONS${NC}
  --user NAME             Target user (default: authenticated user)
  --org NAME              Target organization
  -h, --help              Show this help

${BOLD}EXAMPLES${NC}
  github-helpers stats
  github-helpers stats --org my-company
EOF
  exit 0
}

cmd_stats_main() {
  local target="" target_type=""

  while [ $# -gt 0 ]; do
    case "$1" in
      --user) need_arg "--user" "${2:-}"; target="$2"; target_type="user"; shift 2 ;;
      --org)  need_arg "--org" "${2:-}"; target="$2"; target_type="org"; shift 2 ;;
      -h|--help) cmd_stats_usage ;;
      *) die "stats: unknown option: $1" ;;
    esac
  done

  preflight_check

  if [ -z "$target" ]; then
    target=$(get_username)
    target_type="user"
  fi

  echo -e "${BOLD}${CYAN}GitHub Stats${NC} ${DIM}v${VERSION}${NC}"
  echo -e "${DIM}─────────────────────────────────────────────${NC}"
  echo -e "  Target: ${BOLD}${target}${NC}"
  echo ""

  echo -e "${DIM}Fetching repos...${NC}"
  local repos_json
  repos_json=$(gh_repos "$target" --json nameWithOwner,stargazerCount,forkCount,primaryLanguage,isArchived,isFork,pushedAt --limit "$GH_ALL" --source) || die "Failed to list repos"

  local total stars forks archived languages most_starred least_active
  total=$(echo "$repos_json" | jq 'length')
  stars=$(echo "$repos_json" | jq '[.[].stargazerCount] | add // 0')
  forks=$(echo "$repos_json" | jq '[.[].forkCount] | add // 0')
  archived=$(echo "$repos_json" | jq '[.[] | select(.isArchived)] | length')

  echo ""
  echo -e "  ${BOLD}Repos:${NC}     $total (${archived} archived)"
  echo -e "  ${BOLD}Stars:${NC}     $stars"
  echo -e "  ${BOLD}Forks:${NC}     $forks"
  echo ""

  echo -e "  ${BOLD}Top languages:${NC}"
  echo "$repos_json" | jq -r '[.[] | .primaryLanguage.name // "None"] | group_by(.) | map({lang: .[0], count: length}) | sort_by(-.count) | .[:8][] | "    \(.count)\t\(.lang)"' | \
    while IFS=$'\t' read -r count lang; do
      printf "    ${CYAN}%-4s${NC} %s\n" "$count" "$lang"
    done
  echo ""

  echo -e "  ${BOLD}Most starred:${NC}"
  echo "$repos_json" | jq -r 'sort_by(-.stargazerCount) | .[:5][] | "    \(.stargazerCount)\t\(.nameWithOwner)"' | \
    while IFS=$'\t' read -r count nwo; do
      printf "    ${YELLOW}★ %-4s${NC} %s\n" "$count" "$nwo"
    done
  echo ""

  echo -e "  ${BOLD}Least active (source, non-archived):${NC}"
  echo "$repos_json" | jq -r '[.[] | select(.isArchived | not)] | sort_by(.pushedAt) | .[:5][] | "    \(.pushedAt[:10])\t\(.nameWithOwner)"' | \
    while IFS=$'\t' read -r date nwo; do
      echo -e "    ${DIM}${date}${NC}  ${nwo}"
    done
  echo ""
}

# =============================================================================
# COMMAND: bulk-topic
# =============================================================================

cmd_bulk_topic_usage() {
  cat <<EOF
${BOLD}github-helpers bulk-topic${NC} ${DIM}v${VERSION}${NC} — Add or remove topics in batch

${BOLD}USAGE${NC}
  github-helpers bulk-topic --add TOPIC [options]
  github-helpers bulk-topic --remove TOPIC [options]

${BOLD}ACTION${NC} (one required)
  --add TOPIC             Add topic to matching repos
  --remove TOPIC          Remove topic from matching repos

${BOLD}OPTIONS${NC}
  --user NAME             Target user (default: authenticated user)
  --org NAME              Target organization
  --language LANG         Filter repos by language
  --topic TOPIC           Filter repos by existing topic
  --pattern PATTERN       Filter repos by name pattern (grep regex)
  --dry-run               Preview changes without applying
  -y, --yes               Skip confirmation prompt
  -v, --verbose           Show detailed output
  -h, --help              Show this help

${BOLD}EXAMPLES${NC}
  github-helpers bulk-topic --add shell --language Shell --dry-run
  github-helpers bulk-topic --remove deprecated --topic deprecated -y
  github-helpers bulk-topic --add cli --pattern "^maxgfr/(git-|package-)" --dry-run
EOF
  exit 0
}

cmd_bulk_topic_main() {
  local action="" topic_value="" target="" target_type="" language="" filter_topic="" pattern="" dry_run=false

  while [ $# -gt 0 ]; do
    case "$1" in
      --add)       need_arg "--add" "${2:-}"; action="add"; topic_value="$2"; shift 2 ;;
      --remove)    need_arg "--remove" "${2:-}"; action="remove"; topic_value="$2"; shift 2 ;;
      --user)      need_arg "--user" "${2:-}"; target="$2"; target_type="user"; shift 2 ;;
      --org)       need_arg "--org" "${2:-}"; target="$2"; target_type="org"; shift 2 ;;
      --language)  need_arg "--language" "${2:-}"; language="$2"; shift 2 ;;
      --topic)     need_arg "--topic" "${2:-}"; filter_topic="$2"; shift 2 ;;
      --pattern)   need_arg "--pattern" "${2:-}"; pattern="$2"; shift 2 ;;
      --dry-run)   dry_run=true; DRY_RUN=true; shift ;;
      -y|--yes)    AUTO_YES=true; shift ;;
      -v|--verbose) VERBOSE=true; shift ;;
      -h|--help)   cmd_bulk_topic_usage ;;
      *) die "bulk-topic: unknown option: $1" ;;
    esac
  done

  [ -z "$action" ] && die "bulk-topic: --add or --remove is required"
  [ -z "$topic_value" ] && die "bulk-topic: topic value is required"

  preflight_check

  if [ -z "$target" ]; then
    target=$(get_username)
    target_type="user"
  fi

  echo -e "${BOLD}${CYAN}Bulk Topic${NC} ${DIM}v${VERSION}${NC}"
  echo -e "${DIM}─────────────────────────────────────────────${NC}"
  echo -e "  Action: ${BOLD}${action} '${topic_value}'${NC}"
  echo -e "  Target: ${BOLD}${target}${NC}"
  if $dry_run; then
    echo -e "  Mode:   ${YELLOW}DRY RUN${NC}"
  fi
  echo ""

  local -a flags=("--json" "nameWithOwner,repositoryTopics" "--limit" "$GH_ALL" "--source" "--no-archived")
  [ -n "$language" ]     && flags+=("--language" "$language")
  [ -n "$filter_topic" ] && flags+=("--topic" "$filter_topic")

  local repos_json
  repos_json=$(gh_repos "$target" "${flags[@]}") || die "Failed to list repos"

  # Apply pattern filter
  if [ -n "$pattern" ]; then
    repos_json=$(echo "$repos_json" | jq --arg p "$pattern" '[.[] | select(.nameWithOwner | test($p))]')
  fi

  local total
  total=$(echo "$repos_json" | jq 'length')

  if [ "$total" -eq 0 ]; then
    echo -e "${GREEN}No repos matched your filters.${NC}"
    exit 0
  fi

  echo -e "Found ${BOLD}${total}${NC} repos"
  echo ""

  # Filter: for --add, skip repos that already have the topic; for --remove, skip repos without it
  local filtered_repos
  if [ "$action" = "add" ]; then
    filtered_repos=$(echo "$repos_json" | jq --arg t "$topic_value" '[.[] | select([.repositoryTopics[].name] | index($t) | not)]')
  else
    filtered_repos=$(echo "$repos_json" | jq --arg t "$topic_value" '[.[] | select([.repositoryTopics[].name] | index($t))]')
  fi

  local count
  count=$(echo "$filtered_repos" | jq 'length')

  if [ "$count" -eq 0 ]; then
    echo -e "${GREEN}No repos need changes.${NC}"
    exit 0
  fi

  echo -e "${YELLOW}${count} repos to update:${NC}"
  echo "$filtered_repos" | jq -r '.[].nameWithOwner' | while IFS= read -r nwo; do
    echo -e "  ${DIM}•${NC} $nwo"
  done
  echo ""

  if $dry_run; then
    echo -e "${YELLOW}DRY RUN — no changes made.${NC}"
    exit 0
  fi

  if ! confirm "$([ "$action" = add ] && echo Add || echo Remove) topic '${topic_value}' on ${count} repos?"; then
    echo "Cancelled."
    exit 0
  fi

  local success=0 fail=0
  while IFS= read -r nwo; do
    if gh repo edit "$nwo" --"${action}-topic" "$topic_value" 2>/dev/null; then
      success=$((success + 1))
      echo -e "  ${GREEN}OK${NC}     $nwo"
    else
      fail=$((fail + 1))
      echo -e "  ${RED}FAILED${NC} $nwo"
    fi
  done < <(echo "$filtered_repos" | jq -r '.[].nameWithOwner')

  echo ""
  echo -e "${GREEN}Done!${NC} Success: ${BOLD}${success}${NC}, Failed: ${BOLD}${fail}${NC}"
}

# =============================================================================
# COMMAND: branches
# =============================================================================

# ── Defaults ─────────────────────────────────────────────────────────────────
BRANCHES_TARGET=""
BRANCHES_TARGET_FLAG=""
BRANCHES_REPO=""
BRANCHES_STALE_DAYS=""
BRANCHES_EXCLUDE=""
BRANCHES_LIMIT=1000
BRANCHES_FORMAT="text"
BRANCHES_OUTPUT=""
BRANCHES_BATCH=10
BRANCHES_CMD="branches"   # prefix for messages; cleanup-branches shares the scan

cmd_branches_usage() {
  cat <<EOF
${BOLD}github-helpers branches${NC} ${DIM}v${VERSION}${NC} — Open branches and their distance to the default branch
                                        ${DIM}(alias: github-helpers branch-status)${NC}

${BOLD}USAGE${NC}
  github-helpers branches [options]

${BOLD}SCOPE${NC} ${DIM}(default: your non-archived source repos)${NC}
  --user NAME             Scan this user's repos instead of yours
  --org NAME              Scan an organization's repos
  --repo OWNER/NAME       Only this repository
  --exclude REGEX         Hide branches whose name matches REGEX
  --limit N               Max repos to scan (default: 1000)

${BOLD}VERDICTS${NC} ${DIM}(first match wins)${NC}
  PROTECTED               Covered by a branch protection rule
  OPEN_PR                 Head or base of an open pull request
  UNKNOWN                 Could not be compared or verified
  MERGED                  No commit ahead of the default branch
  PR_MERGED               Last PR merged, branch unchanged since ${DIM}(squash/rebase merge)${NC}
  PR_CLOSED               Last PR closed unmerged, branch unchanged since
  STALE                   No commit in --stale-days N days
  ACTIVE                  Everything else
  --stale-days N          Label branches untouched for N days as STALE

${BOLD}OUTPUT${NC}
  --format FORMAT         text, json, csv or md (default: text)
  --output FILE           Write the report to FILE
  -v, --verbose           Show skipped repositories
  -h, --help              Show this help

${BOLD}EXAMPLES${NC}
  github-helpers branches
  github-helpers branches --org my-company --stale-days 90
  github-helpers branch-status --repo maxgfr/github-helpers
  github-helpers branches --format json | jq '.[] | select(.behind > 50)'

${BOLD}NOTE${NC}
  One GraphQL request per ${BRANCHES_BATCH} repositories. ↑ counts commits ahead of the
  default branch, ↓ commits behind. MERGED, PR_MERGED and PR_CLOSED (plus STALE
  with --stale-days) are what ${BOLD}github-helpers cleanup-branches${NC} deletes.
EOF
  exit 0
}

cmd_branches_parse_args() {
  while [ $# -gt 0 ]; do
    case "$1" in
      --user)       need_arg "--user" "${2:-}"; BRANCHES_TARGET="$2"; BRANCHES_TARGET_FLAG="--user"; shift 2 ;;
      --org)        need_arg "--org" "${2:-}"; BRANCHES_TARGET="$2"; BRANCHES_TARGET_FLAG="--org"; shift 2 ;;
      --repo)       need_arg "--repo" "${2:-}"; BRANCHES_REPO="$2"; shift 2 ;;
      --stale-days) need_arg "--stale-days" "${2:-}"; BRANCHES_STALE_DAYS="$2"; shift 2 ;;
      --exclude)    need_arg "--exclude" "${2:-}"; BRANCHES_EXCLUDE="$2"; shift 2 ;;
      --limit)      need_arg "--limit" "${2:-}"; BRANCHES_LIMIT="$2"; shift 2 ;;
      --format)     need_arg "--format" "${2:-}"; BRANCHES_FORMAT="$2"; shift 2 ;;
      --output)     need_arg "--output" "${2:-}"; BRANCHES_OUTPUT="$2"; shift 2 ;;
      -v|--verbose) VERBOSE=true; shift ;;
      -h|--help)    cmd_branches_usage ;;
      *) die "branches: unknown option: $1" ;;
    esac
  done
  case "$BRANCHES_FORMAT" in text|json|csv|md) ;; *) die "branches: invalid --format '${BRANCHES_FORMAT}' (use text, json, csv or md)" ;; esac
  cmd_branches_validate branches "$BRANCHES_REPO" "$BRANCHES_STALE_DAYS" "$BRANCHES_EXCLUDE" "$BRANCHES_LIMIT"
}

# cmd_branches_validate <cmd> <repo> <stale-days> <exclude> <limit> — the scope
# flags branches and cleanup-branches have in common.
cmd_branches_validate() {
  if [ -n "$2" ] && ! [[ "$2" =~ ^[^/[:space:]]+/[^/[:space:]]+$ ]]; then
    die "$1: --repo must be OWNER/NAME"
  fi
  if [ -n "$3" ] && { ! [[ "$3" =~ ^[0-9]+$ ]] || [ "$3" -eq 0 ]; }; then
    die "$1: --stale-days must be a positive whole number"
  fi
  if [ -n "$4" ] && ! jq -n --arg re "$4" '"" | test($re)' >/dev/null 2>&1; then
    die "$1: --exclude is not a valid regular expression: $4"
  fi
  if ! [[ "$5" =~ ^[0-9]+$ ]] || [ "$5" -eq 0 ]; then
    die "$1: --limit must be a positive whole number"
  fi
  return 0
}

# ── Repositories ─────────────────────────────────────────────────────────────
# cmd_branches_list_repos <owner> <limit> <out> — appends "nwo<TAB>default".
# Empty repositories have no default branch to compare against and are left out.
cmd_branches_list_repos() {
  local owner="$1" limit="$2" out="$3" json
  json=$(gh_repos "$owner" --json nameWithOwner,defaultBranchRef \
           --source --no-archived --limit "$limit") \
    || die "${BRANCHES_CMD}: failed to list repos for ${owner}"
  printf '%s' "$json" | jq -r '.[] | select(.defaultBranchRef.name != null)
    | [.nameWithOwner, .defaultBranchRef.name] | @tsv' >> "$out"
}

# cmd_branches_lookup_repo <nwo> <out> — one repository (--repo, --from).
cmd_branches_lookup_repo() {
  local def
  def=$(gh_api_try "$1" "repos/$1" --jq '.default_branch // empty' </dev/null) || return 0
  if [ -z "$def" ]; then
    skip_note "$1" "empty repository"
    return 0
  fi
  printf '%s\t%s\n' "$1" "$def" >> "$2"
}

# ── Batched GraphQL probe ────────────────────────────────────────────────────
# Same pattern as cmd_cleanup_forks_build_batch_query: one aliased document
# for N repos, names passed as GraphQL variables, results returned through
# globals because a command substitution would drop them.
BR_QUERY=""
BR_GQL_ARGS=()
BR_BATCH_META=""
cmd_branches_build_batch_query() {
  local i=0 decls="" body="" meta="" entry nwo def
  BR_GQL_ARGS=()
  for entry in "$@"; do
    IFS=$'\t' read -r nwo def <<< "$entry"
    decls="${decls}\$o${i}: String!, \$n${i}: String!, \$h${i}: String!, "
    BR_GQL_ARGS+=("-f" "o${i}=${nwo%%/*}" "-f" "n${i}=${nwo#*/}" "-f" "h${i}=${def}")
    body="${body}
  r${i}: repository(owner: \$o${i}, name: \$n${i}) {
    nameWithOwner
    pullRequests(states: OPEN, first: 100) {
      totalCount
      nodes { number url headRefName baseRefName headRepository { nameWithOwner } }
    }
    refs(refPrefix: \"refs/heads/\", first: 100) {
      totalCount
      nodes {
        name
        branchProtectionRule { pattern }
        target { ... on Commit { oid committedDate author { user { login } } } }
        compare(headRef: \$h${i}) { aheadBy behindBy }
        associatedPullRequests(first: 1, orderBy: {field: UPDATED_AT, direction: DESC}) {
          nodes { number url state headRefOid }
        }
      }
    }
  }"
    meta="${meta}$(jq -nc --arg k "r${i}" --arg nwo "$nwo" --arg def "$def" \
      '{key:$k, value:{nwo:$nwo, default:$def}}')"$'\n'
    i=$((i + 1))
  done
  decls="${decls%, }"
  BR_BATCH_META=$(printf '%s' "$meta" | jq -sc 'from_entries')
  BR_QUERY=$(printf 'query(%s) {%s\n}\n' "$decls" "$body")
}

# cmd_branches_probe_batch <out> <"nwo<TAB>default">... — appends one JSON
# repository object per line to <out>, with its default branch as .default.
# A repository that did not fully resolve is skip_note'd and left out, so none
# of its branches is ever classified, let alone deleted. An error under
# compare() only nulls that comparison, which the classifier reads as UNKNOWN.
cmd_branches_probe_batch() {
  local out="$1"; shift
  local result="" entry tag a b
  cmd_branches_build_batch_query "$@"
  result=$(gh_api_retry graphql -f query="$BR_QUERY" "${BR_GQL_ARGS[@]}" 2>/dev/null </dev/null) || true

  if ! printf '%s' "$result" | jq -e '.data | type == "object"' >/dev/null 2>&1; then
    # Total failure. One slow repository can time the whole batch out, so
    # retry them one by one before giving up on any.
    if [ "$#" -gt 1 ]; then
      for entry in "$@"; do cmd_branches_probe_batch "$out" "$entry"; done
    else
      skip_note "${1%%$'\t'*}" "API error: $(printf '%s' "$result" \
        | jq -r '(.errors[0].message // "request failed") | .[0:100]' 2>/dev/null || echo "request failed")"
    fi
    return 0
  fi

  while IFS=$'\t' read -r tag a b; do
    case "$tag" in
      REPO) printf '%s\n' "$a" >> "$out" ;;
      SKIP) skip_note "$a" "$b" ;;
      WARN) warn "$a" ;;
    esac
  done < <(printf '%s' "$result" | jq -r --argjson meta "$BR_BATCH_META" '
    def clean: gsub("[\t\r\n]+"; " ");
    (.errors // []) as $errs | .data as $d
    | $meta | to_entries[] | .key as $k | .value as $m
    | ([ $errs[] | select(.path != null and .path[0] == $k
                          and (.path | any(. == "compare") | not)) ] | first) as $err
    | if $d[$k] == null or $err != null then
        "SKIP\t\($m.nwo)\t\(($err.message // "not found or no access") | clean | .[0:100])"
      else
        ($d[$k] + {default: $m.default}) as $r
        | "REPO\t\($r | tojson)",
          (if ($r.refs.totalCount // 0) > 100
           then "WARN\t\($m.nwo): \($r.refs.totalCount) branches, only the first 100 are listed" else empty end),
          (if ($r.pullRequests.totalCount // 0) > 100
           then "WARN\t\($m.nwo): over 100 open PRs, none of its branches will be deleted" else empty end)
      end')
}

# ── Classification (pure) ────────────────────────────────────────────────────
# cmd_branches_classify <stale-cutoff-iso-or-empty>
# stdin: JSON array of repository objects as cmd_branches_probe_batch writes
# them. stdout: JSON array, one flat object per branch other than the default:
# {repo, default_branch, branch, ahead, behind, sha, last_commit, age_days,
#  author, pr, pr_state, pr_url, verdict, reason}.
# Fail safe: the first three verdicts are checked first and can never be
# deleted; a deletable verdict is only reached once every input is resolved.
cmd_branches_classify() {
  jq -c --arg cutoff "${1:-}" '
    # NOTE: compare() is evaluated FROM the branch, so the names are inverted:
    #   compare.behindBy == commits the branch has that the default lacks  <- "ahead"
    #   compare.aheadBy  == commits the default has that the branch lacks  <- "behind"
    # Same verified inversion as in cmd_cleanup_forks_probe_batch.
    [ .[] | select(. != null) | . as $r
      | ($r.pullRequests == null
         or ($r.pullRequests.totalCount // 0) > (($r.pullRequests.nodes // []) | length)) as $prs_partial
      | [ ($r.pullRequests.nodes // [])[] | select(. != null) ] as $open
      | ($r.refs.nodes // [])[] | select(. != null and .name != $r.default) | . as $b
      | ($b.target.oid // null) as $sha
      | ($b.target.committedDate // null) as $date
      | ($b.compare.behindBy // null) as $ahead
      | ($b.compare.aheadBy // null) as $behind
      | ([ $open[] | select(.headRefName == $b.name
             and (.headRepository.nameWithOwner // "") == $r.nameWithOwner) ] | first) as $head_of
      | ([ $open[] | select(.baseRefName == $b.name) ] | first) as $base_of
      | ((($b.associatedPullRequests.nodes // []) | first) // null) as $last
      | ($last != null and $sha != null and $last.headRefOid == $sha) as $unmoved
      | (if $b.branchProtectionRule != null then
           ["PROTECTED", "protection rule \($b.branchProtectionRule.pattern)"]
         elif $head_of != null then ["OPEN_PR", "head of open PR #\($head_of.number)"]
         elif $base_of != null then ["OPEN_PR", "base of open PR #\($base_of.number)"]
         elif $prs_partial then ["UNKNOWN", "open PRs not fully listed"]
         elif $sha == null or $date == null then ["UNKNOWN", "branch commit unreadable"]
         elif $ahead == null or $behind == null then ["UNKNOWN", "no comparison with \($r.default)"]
         elif $ahead == 0 then ["MERGED", "no commit ahead of \($r.default)"]
         elif $unmoved and $last.state == "MERGED" then
           ["PR_MERGED", "PR #\($last.number) merged, branch unchanged since"]
         elif $unmoved and $last.state == "CLOSED" then
           ["PR_CLOSED", "PR #\($last.number) closed unmerged, branch unchanged since"]
         elif $cutoff != "" and $date < $cutoff then ["STALE", "no commit since \($date[0:10])"]
         elif $last != null and $last.state == "MERGED" then
           ["ACTIVE", "commits pushed after PR #\($last.number) was merged"]
         else ["ACTIVE", "\($ahead) commit(s) ahead"]
         end) as $v
      | ($head_of // $base_of) as $open_pr
      | ($open_pr // $last) as $pr
      | { repo: $r.nameWithOwner,
          default_branch: $r.default,
          branch: $b.name,
          ahead: $ahead,
          behind: $behind,
          sha: $sha,
          last_commit: $date,
          age_days: (if $date == null then null
                     else (try (((now - ($date | fromdateiso8601)) / 86400) | floor) catch null) end),
          author: ($b.target.author.user.login // null),
          pr: ($pr.number // null),
          pr_state: (if $open_pr != null then "open"
                     elif $last != null then ($last.state | ascii_downcase) else null end),
          pr_url: ($pr.url // null),
          verdict: $v[0],
          reason: $v[1] } ]'
}

# cmd_branches_deletable_set <strict:true|false> <stale-days-or-empty>
# The verdicts cleanup-branches deletes, space-separated.
cmd_branches_deletable_set() {
  local set="MERGED PR_MERGED PR_CLOSED"
  [ "$1" = "true" ] && set="MERGED"
  [ -n "${2:-}" ] && set="${set} STALE"
  printf '%s' "$set"
}

# cmd_branches_select <set> — stdin: classified rows. stdout: those whose
# verdict is in <set>.
cmd_branches_select() {
  jq -c --arg set "$1" '($set | split(" ")) as $s | map(select(.verdict as $v | $s | any(. == $v)))'
}

# cmd_branches_filter_exclude <regex-or-empty> — stdin/stdout: rows.
cmd_branches_filter_exclude() {
  jq -c --arg re "$1" 'if $re == "" then . else map(select(.branch | test($re) | not)) end'
}

# cmd_branches_sort — grouped by repo, most recent commit first.
cmd_branches_sort() {
  jq -c 'group_by(.repo) | map(sort_by(.last_commit // "") | reverse) | add // []'
}

# cmd_branches_ref_path <branch> — URL-encode each path segment, keep the
# slashes: DELETE repos/R/git/refs/heads/feat/a%23b.
cmd_branches_ref_path() {
  jq -rn --arg b "$1" '$b | split("/") | map(@uri) | join("/")'
}

# cmd_branches_delete <nwo> <branch> <sha> — deletes the branch if it still
# points at the commit that was listed. Returns 2 when it moved: its new
# commits were never shown to anyone. GitHub has no conditional delete, so the
# check comes right before.
cmd_branches_delete() {
  local path now
  path=$(cmd_branches_ref_path "$2")
  now=$(gh_api_try "$1:$2" "repos/$1/git/ref/heads/${path}" --jq '.object.sha' </dev/null) || return 1
  if [ "$now" != "$3" ]; then
    skip_note "$1:$2" "moved since it was listed"
    return 2
  fi
  # A 403/422 (ruleset, missing permission) is a skip, not an abort.
  gh_api_try "$1:$2" --method DELETE "repos/$1/git/refs/heads/${path}" >/dev/null </dev/null
}

# ── Scan ─────────────────────────────────────────────────────────────────────
# cmd_branches_resolve_repos <owner> <repo-or-empty> <limit> <out>
cmd_branches_resolve_repos() {
  if [ -n "$2" ]; then
    cmd_branches_lookup_repo "$2" "$4"
  else
    cmd_branches_list_repos "$1" "$3" "$4"
  fi
}

# cmd_branches_scan <repos-tsv> <cutoff> <out> — probes every repository and
# writes the classified rows (one JSON array) to <out>.
cmd_branches_scan() {
  local repos="$1" cutoff="$2" out="$3" raw n done_n=0 entry
  local -a batch=()
  raw=$(tmp_new)
  n=$(count_lines "$repos")
  echo -e "  ${DIM}Scanning ${n} repo(s), ${BRANCHES_BATCH} per request...${NC}" >&2
  while IFS= read -r entry; do
    [ -z "$entry" ] && continue
    batch+=("$entry")
    if [ "${#batch[@]}" -ge "$BRANCHES_BATCH" ]; then
      cmd_branches_probe_batch "$raw" "${batch[@]}"
      done_n=$((done_n + ${#batch[@]}))
      $VERBOSE && echo -e "  ${DIM}${done_n}/${n}${NC}" >&2
      batch=()
    fi
  done < "$repos"
  if [ "${#batch[@]}" -gt 0 ]; then
    cmd_branches_probe_batch "$raw" "${batch[@]}"
  fi
  jq -s '.' "$raw" | cmd_branches_classify "$cutoff" > "$out"
}

# ── Rendering ────────────────────────────────────────────────────────────────
# cmd_branches_render_text <rows> <deletable-set> [hint] — grouped by repo.
cmd_branches_render_text() {
  local rows="$1" set="$2" hint="${3:-}" total width
  total=$(printf '%s' "$rows" | jq 'length')
  if [ "$total" -eq 0 ]; then
    echo -e "${GREEN}No branches besides the default ones.${NC}"
    return 0
  fi

  width=$(printf '%s' "$rows" | jq '[.[].branch | length] | max | if . > 40 then 40 elif . < 12 then 12 else . end')
  local cur="" repo default branch ahead behind age pr verdict b_pad a_pad h_pad age_pad pr_pad color
  while IFS=$'\t' read -r repo default branch ahead behind age pr verdict; do
    if [ "$repo" != "$cur" ]; then
      [ -n "$cur" ] && echo ""
      echo -e "${BOLD}${repo}${NC}  ${DIM}(${default})${NC}"
      cur="$repo"
    fi
    # Pad first, colour after: a colour code inside %-Ns breaks the column.
    # Only ASCII goes through a padded conversion (printf counts bytes).
    if [ "${#branch}" -gt "$width" ]; then
      printf -v b_pad "%-$((width - 1))s…" "${branch:0:$((width - 1))}"
    else
      printf -v b_pad "%-${width}s" "$branch"
    fi
    printf -v a_pad   '%-4s' "$ahead"
    printf -v h_pad   '%-5s' "$behind"
    printf -v age_pad '%5s'  "${age}d"
    printf -v pr_pad  '%-12s' "$pr"
    [ "$pr" = "-" ] && pr_pad="—${pr_pad:1}"
    case "$verdict" in
      ACTIVE)    color="$GREEN" ;;
      OPEN_PR)   color="$CYAN" ;;
      PROTECTED) color="$DIM" ;;
      UNKNOWN)   color="$RED" ;;
      *)         color="$YELLOW" ;;
    esac
    printf '  %s  %s↑%s ↓%s%s %s  %s  %s%s%s\n' "$b_pad" "$DIM" "$a_pad" "$h_pad" "$NC" \
      "$age_pad" "$pr_pad" "$color" "$verdict" "$NC"
  done < <(printf '%s' "$rows" | jq -r '.[] | [
      .repo, .default_branch, .branch,
      (.ahead // "?" | tostring), (.behind // "?" | tostring), (.age_days // "?" | tostring),
      (if .pr != null then "#\(.pr) \(.pr_state)" else "-" end), .verdict ] | @tsv')

  echo ""
  hr
  local summary cleanable
  summary=$(printf '%s' "$rows" | jq -r --arg set "$set" '
    def count(f): map(select(f)) | length;
    . as $rows | ($set | split(" ")) as $s
    | ([ "\($rows | count(.verdict == "ACTIVE")) active",
         "\($rows | count(.verdict == "OPEN_PR")) open PR",
         "\($rows | count(.verdict as $v | $s | any(. == $v))) cleanable",
         "\($rows | count(.verdict == "PROTECTED")) protected",
         "\($rows | count(.verdict == "UNKNOWN")) unknown" ]
       | map(select(startswith("0 ") | not)) | join(" · ")) as $parts
    | "\($rows | length) branch(es) in \([$rows[].repo] | unique | length) repo(s): \($parts)"')
  echo -e "  ${summary}"
  cleanable=$(printf '%s' "$rows" | cmd_branches_select "$set" | jq 'length')
  if [ "$cleanable" -gt 0 ] && [ -n "$hint" ]; then
    echo -e "  ${DIM}→${NC} ${BOLD}${hint}${NC}"
  fi
  return 0
}

cmd_branches_main() {
  cmd_branches_parse_args "$@"
  preflight_check
  skip_init
  BRANCHES_CMD="branches"

  local owner cutoff="" set
  if [ -n "$BRANCHES_TARGET" ]; then owner="$BRANCHES_TARGET"; else owner=$(get_username); fi
  if [ -n "$BRANCHES_STALE_DAYS" ]; then cutoff=$(cutoff_date "$BRANCHES_STALE_DAYS" days); fi
  set=$(cmd_branches_deletable_set false "$BRANCHES_STALE_DAYS")

  {
    header "Branches"
    if [ -n "$BRANCHES_REPO" ]; then
      echo -e "  Repo:    ${BOLD}${BRANCHES_REPO}${NC}"
    else
      echo -e "  Owner:   ${BOLD}${owner}${NC} ${DIM}(non-archived source repos)${NC}"
    fi
    [ -n "$cutoff" ] && echo -e "  Stale:   ${BOLD}${BRANCHES_STALE_DAYS}${NC} days (before ${cutoff%%T*})"
    [ -n "$BRANCHES_EXCLUDE" ] && echo -e "  Exclude: ${BOLD}${BRANCHES_EXCLUDE}${NC}"
    echo ""
  } >&2

  local repos classified rows
  repos=$(tmp_new); classified=$(tmp_new)
  cmd_branches_resolve_repos "$owner" "$BRANCHES_REPO" "$BRANCHES_LIMIT" "$repos"
  if [ "$(count_lines "$repos")" -eq 0 ]; then
    echo -e "${GREEN}No repositories to scan.${NC}" >&2
    print_skips
    return 0
  fi
  cmd_branches_scan "$repos" "$cutoff" "$classified"
  echo "" >&2
  rows=$(cmd_branches_filter_exclude "$BRANCHES_EXCLUDE" < "$classified" | cmd_branches_sort)

  if [ "$BRANCHES_FORMAT" = "text" ]; then
    local hint="github-helpers cleanup-branches" report
    if [ -n "$BRANCHES_REPO" ]; then
      hint="${hint} --repo ${BRANCHES_REPO}"
    elif [ -n "$BRANCHES_TARGET" ]; then
      hint="${hint} ${BRANCHES_TARGET_FLAG} ${BRANCHES_TARGET}"
    fi
    [ -n "$BRANCHES_STALE_DAYS" ] && hint="${hint} --stale-days ${BRANCHES_STALE_DAYS}"
    [ -n "$BRANCHES_EXCLUDE" ] && hint="${hint} --exclude $(printf '%q' "$BRANCHES_EXCLUDE")"
    hint="${hint} --dry-run"
    report=$(cmd_branches_render_text "$rows" "$set" "$hint")
    if [ -n "$BRANCHES_OUTPUT" ]; then
      # Plain text in a file: strip the colour codes.
      write_output "$BRANCHES_OUTPUT" "$(printf '%s\n' "$report" | sed $'s/\033\\[[0-9;]*m//g')"
    else
      printf '%s\n' "$report"
    fi
  elif [ "$(printf '%s' "$rows" | jq 'length')" -eq 0 ] && [ "$BRANCHES_FORMAT" != "json" ]; then
    echo -e "${GREEN}No branches besides the default ones.${NC}" >&2
  else
    write_output "$BRANCHES_OUTPUT" "$(render_rows "$BRANCHES_FORMAT" "$rows")"
  fi

  print_skips
  return 0
}

# =============================================================================
# COMMAND: cleanup-branches
# =============================================================================

# ── Defaults ─────────────────────────────────────────────────────────────────
CLEANUP_BRANCHES_TARGET=""
CLEANUP_BRANCHES_REPO=""
CLEANUP_BRANCHES_STALE_DAYS=""
CLEANUP_BRANCHES_EXCLUDE=""
CLEANUP_BRANCHES_STRICT=false
CLEANUP_BRANCHES_FROM=""
CLEANUP_BRANCHES_OUT="cleanup-branches.txt"
CLEANUP_BRANCHES_LIMIT=1000

cmd_cleanup_branches_usage() {
  cat <<EOF
${BOLD}github-helpers cleanup-branches${NC} ${DIM}v${VERSION}${NC} — Delete merged, squash-merged or stale branches

${BOLD}USAGE${NC}
  github-helpers cleanup-branches [options]

${BOLD}TARGET${NC} ${DIM}(default: your non-archived source repos)${NC}
  --repo OWNER/REPO       Single repository
  --org NAME              All repos in organization
  --user NAME             All repos for user
  --limit N               Max repos to scan (default: 1000)

${BOLD}WHAT IS DELETED${NC} ${DIM}(see github-helpers branches for the verdicts)${NC}
  ${DIM}default${NC}                 MERGED, PR_MERGED and PR_CLOSED
  --merged                Same as the default ${DIM}(kept for compatibility)${NC}
  --strict                MERGED only: no commit ahead of the default branch
  --stale-days N          Also delete STALE branches: no commit in N days
  --exclude REGEX         Never touch branches matching REGEX
  ${DIM}Never deleted: the default branch, protected branches, and any branch that${NC}
  ${DIM}is the head or base of an open pull request.${NC}

${BOLD}REVIEW LOOP${NC}
  --dry-run               Preview and write the list to --out, delete nothing
  --out FILE              List file (default: ${CLEANUP_BRANCHES_OUT})
  --from FILE             Delete the branches listed in FILE, after re-checking
                          each one: a branch that moved or changed verdict is skipped
  -y, --yes               Skip confirmation prompt
  -v, --verbose           Show detailed output
  -h, --help              Show this help

${BOLD}EXAMPLES${NC}
  github-helpers cleanup-branches --dry-run
  github-helpers cleanup-branches --from cleanup-branches.txt
  github-helpers cleanup-branches --repo maxgfr/my-repo --strict
  github-helpers cleanup-branches --org my-company --exclude "^(release|hotfix)/" --dry-run
  github-helpers cleanup-branches --stale-days 180 -y

${BOLD}NOTE${NC}
  A deleted branch can be restored from the SHA in the list file or the output:
  gh api repos/OWNER/REPO/git/refs -f ref=refs/heads/BRANCH -f sha=SHA
EOF
  exit 0
}

cmd_cleanup_branches_parse_args() {
  while [ $# -gt 0 ]; do
    case "$1" in
      --repo)        need_arg "--repo" "${2:-}"; CLEANUP_BRANCHES_REPO="$2"; shift 2 ;;
      --org)         need_arg "--org" "${2:-}"; CLEANUP_BRANCHES_TARGET="$2"; shift 2 ;;
      --user)        need_arg "--user" "${2:-}"; CLEANUP_BRANCHES_TARGET="$2"; shift 2 ;;
      --merged)      shift ;;
      --strict)      CLEANUP_BRANCHES_STRICT=true; shift ;;
      --stale-days)  need_arg "--stale-days" "${2:-}"; CLEANUP_BRANCHES_STALE_DAYS="$2"; shift 2 ;;
      --exclude)     need_arg "--exclude" "${2:-}"; CLEANUP_BRANCHES_EXCLUDE="$2"; shift 2 ;;
      --from)        need_arg "--from" "${2:-}"; CLEANUP_BRANCHES_FROM="$2"; shift 2 ;;
      --out)         need_arg "--out" "${2:-}"; CLEANUP_BRANCHES_OUT="$2"; shift 2 ;;
      --limit)       need_arg "--limit" "${2:-}"; CLEANUP_BRANCHES_LIMIT="$2"; shift 2 ;;
      --dry-run)     DRY_RUN=true; shift ;;
      -y|--yes)      AUTO_YES=true; shift ;;
      -v|--verbose)  VERBOSE=true; shift ;;
      -h|--help)     cmd_cleanup_branches_usage ;;
      *) die "cleanup-branches: unknown option: $1" ;;
    esac
  done
  cmd_branches_validate cleanup-branches "$CLEANUP_BRANCHES_REPO" "$CLEANUP_BRANCHES_STALE_DAYS" \
    "$CLEANUP_BRANCHES_EXCLUDE" "$CLEANUP_BRANCHES_LIMIT"
  if [ -n "$CLEANUP_BRANCHES_FROM" ] && [ ! -f "$CLEANUP_BRANCHES_FROM" ]; then
    die "cleanup-branches: file not found: ${CLEANUP_BRANCHES_FROM}"
  fi
  return 0
}

# cmd_cleanup_branches_to_tsv — stdin: rows. stdout: the list file format,
# "repo<TAB>branch<TAB>sha<TAB>verdict<TAB>reason", one branch per line.
cmd_cleanup_branches_to_tsv() {
  jq -r '.[] | [.repo, .branch, .sha, .verdict, .reason] | @tsv'
}

# cmd_cleanup_branches_reverify <list-file> <set> — stdin: freshly classified
# rows. stdout: {keep: [rows], skip: [[target, reason]]}. A listed branch is
# kept only if it still points at the listed commit, still has the listed
# verdict (when the line gives one) AND is still in <set>.
# Lines starting with # are comments; a branch name may itself contain one.
cmd_cleanup_branches_reverify() {
  jq -c --rawfile list "$1" --arg set "$2" '
    ($set | split(" ")) as $s
    | . as $rows
    | [ $list | gsub("\r"; "") | split("\n")[]
        | select(length > 0 and (startswith("#") | not))
        | split("\t") | select(length >= 3)
        | {repo: .[0], branch: .[1], sha: .[2], verdict: (.[3] // "")} ] | unique_by([.repo, .branch])
    | reduce .[] as $w ({keep: [], skip: []};
        ([ $rows[] | select(.repo == $w.repo and .branch == $w.branch) ] | first) as $c
        | "\($w.repo):\($w.branch)" as $t
        | if $c == null then .skip += [[$t, "branch gone, or excluded from this run"]]
          elif $c.sha != $w.sha then .skip += [[$t, "changed since the dry run"]]
          elif $w.verdict != "" and $c.verdict != $w.verdict then
            .skip += [[$t, "was \($w.verdict), now \($c.verdict): \($c.reason)"]]
          elif ($c.verdict as $v | $s | any(. == $v) | not) then
            .skip += [[$t, "now \($c.verdict): \($c.reason)"]]
          else .keep += [$c] end)'
}

cmd_cleanup_branches_main() {
  cmd_cleanup_branches_parse_args "$@"
  preflight_check
  skip_init
  BRANCHES_CMD="cleanup-branches"

  local owner="" cutoff="" set
  if [ -z "$CLEANUP_BRANCHES_REPO" ] && [ -z "$CLEANUP_BRANCHES_FROM" ]; then
    if [ -n "$CLEANUP_BRANCHES_TARGET" ]; then owner="$CLEANUP_BRANCHES_TARGET"; else owner=$(get_username); fi
  fi
  if [ -n "$CLEANUP_BRANCHES_STALE_DAYS" ]; then
    cutoff=$(cutoff_date "$CLEANUP_BRANCHES_STALE_DAYS" days)
  fi
  set=$(cmd_branches_deletable_set "$CLEANUP_BRANCHES_STRICT" "$CLEANUP_BRANCHES_STALE_DAYS")

  header "Cleanup Branches"
  if [ -n "$CLEANUP_BRANCHES_FROM" ]; then
    echo -e "  From:    ${BOLD}${CLEANUP_BRANCHES_FROM}${NC} ${DIM}(every branch re-checked)${NC}"
  elif [ -n "$CLEANUP_BRANCHES_REPO" ]; then
    echo -e "  Repo:    ${BOLD}${CLEANUP_BRANCHES_REPO}${NC}"
  else
    echo -e "  Owner:   ${BOLD}${owner}${NC} ${DIM}(non-archived source repos)${NC}"
  fi
  echo -e "  Delete:  ${BOLD}${set// /, }${NC}"
  [ -n "$cutoff" ] && echo -e "  Stale:   before ${BOLD}${cutoff%%T*}${NC}"
  [ -n "$CLEANUP_BRANCHES_EXCLUDE" ] && echo -e "  Exclude: ${BOLD}${CLEANUP_BRANCHES_EXCLUDE}${NC}"
  $DRY_RUN && echo -e "  Mode:    ${YELLOW}DRY RUN${NC}"
  echo ""

  # ── Scan ───────────────────────────────────────────────────────────────────
  local repos classified rows r
  repos=$(tmp_new); classified=$(tmp_new)
  if [ -n "$CLEANUP_BRANCHES_FROM" ]; then
    # Only the repositories named in the list, and each one scanned afresh. The
    # target options narrow it further.
    while IFS= read -r r; do
      [ -n "$r" ] || continue
      if [ -n "$CLEANUP_BRANCHES_REPO" ] && ! same_name "$r" "$CLEANUP_BRANCHES_REPO"; then continue; fi
      if [ -n "$CLEANUP_BRANCHES_TARGET" ] && ! same_name "${r%%/*}" "$CLEANUP_BRANCHES_TARGET"; then continue; fi
      cmd_branches_lookup_repo "$r" "$repos"
    done < <(awk -F'\t' '!/^#/ && NF >= 3 {print $1}' "$CLEANUP_BRANCHES_FROM" | tr -d '\r' | sort -u)
  else
    cmd_branches_resolve_repos "$owner" "$CLEANUP_BRANCHES_REPO" "$CLEANUP_BRANCHES_LIMIT" "$repos"
  fi
  if [ "$(count_lines "$repos")" -eq 0 ]; then
    echo -e "${GREEN}No repositories to scan.${NC}"
    print_skips
    exit 0
  fi
  cmd_branches_scan "$repos" "$cutoff" "$classified"
  rows=$(cmd_branches_filter_exclude "$CLEANUP_BRANCHES_EXCLUDE" < "$classified")

  # ── Candidates ─────────────────────────────────────────────────────────────
  local cand target reason
  if [ -n "$CLEANUP_BRANCHES_FROM" ]; then
    local checked
    checked=$(printf '%s' "$rows" | cmd_cleanup_branches_reverify "$CLEANUP_BRANCHES_FROM" "$set")
    while IFS=$'\t' read -r target reason; do
      [ -n "$target" ] && skip_note "$target" "$reason"
    done < <(printf '%s' "$checked" | jq -r '.skip[] | @tsv')
    cand=$(printf '%s' "$checked" | jq -c '.keep' | cmd_branches_sort)
  else
    cand=$(printf '%s' "$rows" | cmd_branches_select "$set" | cmd_branches_sort)
  fi

  local n_cand n_repos n_kept
  n_cand=$(printf '%s' "$cand" | jq 'length')
  n_repos=$(printf '%s' "$cand" | jq '[.[].repo] | unique | length')
  n_kept=$(( $(printf '%s' "$rows" | jq 'length') - n_cand ))
  echo ""
  if [ "$n_cand" -eq 0 ]; then
    if $DRY_RUN && [ -z "$CLEANUP_BRANCHES_FROM" ]; then list_none "$CLEANUP_BRANCHES_OUT"; fi
    echo -e "${GREEN}Nothing to clean up — no branch is deletable.${NC}"
    [ "$n_kept" -gt 0 ] && echo -e "  ${DIM}${n_kept} branch(es) kept — see github-helpers branches${NC}"
    print_skips
    exit 0
  fi

  cmd_branches_render_text "$cand" "$set"
  [ "$n_kept" -gt 0 ] && [ -z "$CLEANUP_BRANCHES_FROM" ] \
    && echo -e "  ${DIM}${n_kept} other branch(es) kept — see github-helpers branches${NC}"

  if $DRY_RUN; then
    # The second run applies its own options too: give it those of this one.
    local again="github-helpers cleanup-branches"
    $CLEANUP_BRANCHES_STRICT && again="${again} --strict"
    [ -n "$CLEANUP_BRANCHES_STALE_DAYS" ] && again="${again} --stale-days ${CLEANUP_BRANCHES_STALE_DAYS}"
    [ -n "$CLEANUP_BRANCHES_EXCLUDE" ] && again="${again} --exclude $(printf '%q' "$CLEANUP_BRANCHES_EXCLUDE")"
    again="${again} --from ${CLEANUP_BRANCHES_OUT}"
    {
      echo "# github-helpers cleanup-branches — delete the lines of the branches to keep, then run:"
      printf '#   %s\n' "$again"
      echo "# Each branch is re-checked first; one that moved or changed verdict since this list is skipped."
      printf '# repo\tbranch\tsha\tverdict\treason\n'
      printf '%s' "$cand" | cmd_cleanup_branches_to_tsv
    } > "$CLEANUP_BRANCHES_OUT"
    echo ""
    echo -e "${YELLOW}DRY RUN — no branches were deleted.${NC}"
    echo -e "List saved to: ${BOLD}${CLEANUP_BRANCHES_OUT}${NC}"
    echo -e "Review it, then run:"
    printf '  %s%s%s\n' "$BOLD" "$again" "$NC"
    print_skips
    exit 0
  fi

  echo ""
  if ! confirm "Delete ${n_cand} branch(es) across ${n_repos} repo(s)?"; then
    echo "Cancelled."
    print_skips
    exit 0
  fi

  # ── Deletion ───────────────────────────────────────────────────────────────
  local list repo branch sha verdict rc deleted=0 failed=0
  list=$(tmp_new)
  printf '%s' "$cand" | cmd_cleanup_branches_to_tsv > "$list"
  while IFS=$'\t' read -r repo branch sha verdict reason; do
    [ -z "$repo" ] && continue
    rc=0
    cmd_branches_delete "$repo" "$branch" "$sha" || rc=$?
    case "$rc" in
      0) deleted=$((deleted + 1)); echo -e "  ${GREEN}DELETED${NC}  ${repo}  ${branch}  ${DIM}${sha}${NC}" ;;
      2) echo -e "  ${YELLOW}KEPT${NC}     ${repo}  ${branch}  ${DIM}(moved since it was listed)${NC}" ;;
      *) failed=$((failed + 1)); echo -e "  ${RED}FAILED${NC}   ${repo}  ${branch}" ;;
    esac
  done < "$list"

  echo ""
  echo -e "${GREEN}Done!${NC} Deleted: ${BOLD}${deleted}${NC}, Failed: ${BOLD}${failed}${NC}"
  if [ "$deleted" -gt 0 ]; then
    echo -e "  ${DIM}Deleted by mistake? Restore it from the SHA above:${NC}"
    echo -e "  ${DIM}gh api repos/OWNER/REPO/git/refs -f ref=refs/heads/BRANCH -f sha=SHA${NC}"
  fi
  print_skips
}

# =============================================================================
# COMMAND: workflow-status — red CI across your repos
# =============================================================================

# ── Defaults ─────────────────────────────────────────────────────────────────
WORKFLOW_STATUS_TARGET=""
WORKFLOW_STATUS_REPO=""
WORKFLOW_STATUS_LIMIT=1000
WORKFLOW_STATUS_INCLUDE_FORKS=false
WORKFLOW_STATUS_ALL_BRANCHES=false
WORKFLOW_STATUS_FAILED=false
WORKFLOW_STATUS_FORMAT="text"
WORKFLOW_STATUS_OUTPUT=""
WORKFLOW_STATUS_EXIT_CODE=false
WORKFLOW_STATUS_INCLUDE_DYNAMIC=false

# jq definitions shared by every filter below, so the classification lives in
# exactly one place.
#   ws_verdict      run object -> red | green | pending | other
#   ws_rank         verdict    -> sort rank (red first, no-ci last)
#   ws_repo_verdict row array  -> the repo's verdict (no-ci when empty)
#   ws_age          seconds    -> "12m ago", "5h ago", "3d ago"
WORKFLOW_STATUS_JQ='
def ws_verdict:
  (.status // "") as $s | (.conclusion // "") as $c
  | if ($c == "failure" or $c == "timed_out" or $c == "startup_failure") then "red"
    elif $c == "success" then "green"
    elif ($s != "" and $s != "completed") then "pending"
    else "other" end;
def ws_rank: {"red": 0, "pending": 1, "green": 2, "other": 3, "no-ci": 4}[.] // 5;
def ws_repo_verdict:
  map(.verdict) as $v
  | if ($v | length) == 0 then "no-ci"
    elif ($v | any(. == "red")) then "red"
    elif ($v | any(. == "pending")) then "pending"
    elif ($v | any(. == "green")) then "green"
    else "other" end;
def ws_age:
  (if . < 0 then 0 else . end) as $s
  | if $s < 3600 then "\($s / 60 | floor)m ago"
    elif $s < 86400 then "\($s / 3600 | floor)h ago"
    else "\($s / 86400 | floor)d ago" end;
def ws_own($repo):
  (if type == "object" then (.workflow_runs // []) else . end)
  | map(select(((.head_repository.full_name // "") | ascii_downcase) == ($repo | ascii_downcase)));
def ws_active: map(if type == "object" then . else {id: ., name: null} end);
'

# Trimmed runs payload: the runs API returns ~5 KB per run, we keep ~300 bytes.
WORKFLOW_STATUS_RUNS_JQ='{total_count, workflow_runs: [.workflow_runs[] | {id, workflow_id, name, path,
  head_branch, head_sha, event, status, conclusion, created_at, html_url,
  head_repository: {full_name: .head_repository.full_name}}]}'

cmd_workflow_status_usage() {
  cat <<EOF
${BOLD}github-helpers workflow-status${NC} ${DIM}v${VERSION}${NC} — Red CI across your repos (head-commit checks)
                                        ${DIM}(alias: github-helpers ci)${NC}

${BOLD}USAGE${NC}
  github-helpers workflow-status [options]

${BOLD}SCOPE${NC} ${DIM}(default: your non-archived source repos)${NC}
  --user NAME             Scan this user's repos instead of yours
  --org NAME              Scan an organization's repos
  --repo OWNER/NAME       Only this repository
  --include-forks         Include forks ${DIM}(excluded by default)${NC}
  --limit N               Max repos to scan (default: ${WORKFLOW_STATUS_LIMIT})
  --all-branches          Head-commit checks of every branch, instead of the
                          default branch only
  --include-dynamic       Also count GitHub-managed workflows (Dependabot
                          Updates, CodeQL default setup, Pages builds...)

${BOLD}VERDICTS${NC} ${DIM}(per run; a repo takes its worst one, in this order)${NC}
  red                     failure, timed_out or startup_failure
  pending                 queued, in progress, waiting or requested
  green                   success
  other                   cancelled, skipped, neutral, action_required, stale
  no-ci                   No active workflow, or none ever ran on the branch

${BOLD}OUTPUT${NC}
  --failed                Keep only red repos (text) or red runs (json/csv/md)
  --format FORMAT         text, json, csv or md (default: text)
  --output FILE           Write the report to FILE
  --exit-code             Exit 1 when at least one repo is red ${DIM}(cron, CI)${NC}
  -v, --verbose           Also list green, pending and other workflows
  -h, --help              Show this help

${BOLD}EXAMPLES${NC}
  github-helpers ci
  github-helpers workflow-status --org my-company --failed
  github-helpers ci --all-branches -v
  github-helpers ci --repo maxgfr/github-helpers --all-branches
  github-helpers ci --failed --format json | jq -r '.[].url'
  github-helpers ci --exit-code >/dev/null 2>&1 || echo "some CI is red"

${BOLD}NOTE${NC}
  A repo is judged on the checks of its head commit, like the check mark on
  GitHub's commit list: the newest commit of the branch that has runs (a
  [skip ci] commit has none and is passed over), latest run per workflow on
  it. A workflow that no longer runs on the branch (trigger changed,
  branches-ignore, paths filter) cannot keep an old failure alive.
  Costs ~2 core requests per repo with CI (workflows + runs), 1 without.
  Disabled workflows are ignored, so an old failure of one never counts.
  GitHub-managed "dynamic" workflows (Dependabot Updates, CodeQL default setup,
  Pages builds) are ignored too: they are not your CI and never show on the
  commits of the branch. Use --include-dynamic to count them.
  Runs triggered from forks (a fork PR whose branch is also "main") are ignored.
  --all-branches looks at the 100 most recent runs of each repo.
EOF
  exit 0
}

cmd_workflow_status_parse_args() {
  while [ $# -gt 0 ]; do
    case "$1" in
      --user)          need_arg "--user" "${2:-}"; WORKFLOW_STATUS_TARGET="$2"; shift 2 ;;
      --org)           need_arg "--org" "${2:-}"; WORKFLOW_STATUS_TARGET="$2"; shift 2 ;;
      --repo)          need_arg "--repo" "${2:-}"; WORKFLOW_STATUS_REPO="$2"; shift 2 ;;
      --limit)         need_arg "--limit" "${2:-}"; WORKFLOW_STATUS_LIMIT="$2"; shift 2 ;;
      --format)        need_arg "--format" "${2:-}"; WORKFLOW_STATUS_FORMAT="$2"; shift 2 ;;
      --output)        need_arg "--output" "${2:-}"; WORKFLOW_STATUS_OUTPUT="$2"; shift 2 ;;
      --include-forks) WORKFLOW_STATUS_INCLUDE_FORKS=true; shift ;;
      --all-branches)  WORKFLOW_STATUS_ALL_BRANCHES=true; shift ;;
      --failed)        WORKFLOW_STATUS_FAILED=true; shift ;;
      --exit-code)     WORKFLOW_STATUS_EXIT_CODE=true; shift ;;
      --include-dynamic) WORKFLOW_STATUS_INCLUDE_DYNAMIC=true; shift ;;
      -v|--verbose)    VERBOSE=true; shift ;;
      -h|--help)       cmd_workflow_status_usage ;;
      *) die "workflow-status: unknown option: $1" ;;
    esac
  done
  case "$WORKFLOW_STATUS_FORMAT" in
    text|json|csv|md) ;;
    *) die "workflow-status: invalid --format '${WORKFLOW_STATUS_FORMAT}' (use text, json, csv or md)" ;;
  esac
  if ! [[ "$WORKFLOW_STATUS_LIMIT" =~ ^[0-9]+$ ]] || [ "$WORKFLOW_STATUS_LIMIT" -eq 0 ]; then
    die "workflow-status: --limit must be a positive whole number"
  fi
  if [ -n "$WORKFLOW_STATUS_REPO" ] && ! [[ "$WORKFLOW_STATUS_REPO" =~ ^[^/[:space:]]+/[^/[:space:]]+$ ]]; then
    die "workflow-status: --repo must be OWNER/NAME"
  fi
  return 0
}

# ── Pure helpers ─────────────────────────────────────────────────────────────
# cmd_workflow_status_classify <status> <conclusion> -> red|green|pending|other
cmd_workflow_status_classify() {
  jq -nr --arg s "${1:-}" --arg c "${2:-}" "${WORKFLOW_STATUS_JQ}"' {status: $s, conclusion: $c} | ws_verdict'
}

# cmd_workflow_status_repo_verdict <rows-json> -> red|pending|green|other|no-ci
cmd_workflow_status_repo_verdict() {
  printf '%s' "$1" | jq -r "${WORKFLOW_STATUS_JQ}"' ws_repo_verdict'
}

# cmd_workflow_status_age <seconds> -> "3d ago"
cmd_workflow_status_age() {
  jq -nr --argjson s "$1" "${WORKFLOW_STATUS_JQ}"' $s | ws_age'
}

# cmd_workflow_status_rows <repo> <runs-json> <active-workflows-json>
# The checks of each branch's head commit, as flat rows: per branch, the
# newest commit that has runs (a [skip ci] commit has none and is passed
# over), then the newest run per workflow on that commit. This is what the
# check mark on GitHub's commit list shows: a workflow that no longer runs on
# the branch (trigger changed, branches-ignore) cannot keep an old failure.
# <runs-json> is a runs API payload (object with .workflow_runs, or a bare
# array), newest first or not. <active-workflows-json> lists the workflows to
# judge, as ids or as {id, name} objects; the name, when given, wins over the
# run's own (a Dependabot run is named after its update). Runs whose head
# repository is another one (fork PRs) and runs of workflows not in the list
# are dropped before the head commit is chosen.
cmd_workflow_status_rows() {
  local repo="$1" runs="$2" active="$3"
  printf '%s' "$runs" | jq -c --arg repo "$repo" --argjson active "$active" \
    "${WORKFLOW_STATUS_JQ}"'
    ($active | ws_active) as $wf
    | ws_own($repo)
    | map(.workflow_id as $w | ($wf | map(select(.id == $w)) | first) as $d
          | select($d != null) | . + {wf_name: $d.name})
    | group_by(.head_branch // "")
    | map((max_by([.created_at, .id]).head_sha) as $head
          | map(select(.head_sha == $head))
          | group_by(.workflow_id)
          | map(max_by([.created_at, .id])))
    | add // []
    | map({repo: $repo,
           workflow: (.wf_name // .name // .path // "?"),
           branch: (.head_branch // ""),
           sha: ((.head_sha // "")[0:7]),
           event: (.event // ""),
           status: (.status // ""),
           conclusion: (.conclusion // ""),
           verdict: ws_verdict,
           created_at: (.created_at // ""),
           url: (.html_url // "")})
    | sort_by(.workflow, .branch)'
}

# cmd_workflow_status_active <workflows-json> <include-dynamic:true|false>
# -> [{id, name}] of the workflows to judge: active ones, minus GitHub-managed
# "dynamic" workflows (path dynamic/...: Dependabot Updates, CodeQL default
# setup, Pages builds) unless <include-dynamic> is true.
cmd_workflow_status_active() {
  printf '%s' "$1" | jq -c --argjson dyn "$2" '[.[] | select(.state == "active")
    | select($dyn or ((.path // "") | startswith("dynamic/") | not)) | {id, name}]'
}

# cmd_workflow_status_sort <rows-json> <verdicts-json> — rows ordered like the
# repos (red first), then red rows first inside a repo.
cmd_workflow_status_sort() {
  printf '%s' "$1" | jq -c --argjson repos "$2" "${WORKFLOW_STATUS_JQ}"'
    ($repos | map({key: .repo, value: (.verdict | ws_rank)}) | from_entries) as $r
    | sort_by(($r[.repo] // 9), .repo, (.verdict | ws_rank), .workflow, .branch)'
}

# ── Repositories ─────────────────────────────────────────────────────────────
# cmd_workflow_status_list_repos <owner> <limit> <out> — "nwo<TAB>default"
# lines; the default branch comes free with the listing. An empty repository
# has no default branch and an empty second field.
cmd_workflow_status_list_repos() {
  local owner="$1" limit="$2" out="$3" json
  local -a extra=(--no-archived)
  $WORKFLOW_STATUS_INCLUDE_FORKS || extra+=(--source)
  json=$(gh_repos "$owner" --json nameWithOwner,defaultBranchRef \
           "${extra[@]}" --limit "$limit") \
    || die "workflow-status: failed to list repos for ${owner}"
  printf '%s' "$json" | jq -r '.[] | [.nameWithOwner, (.defaultBranchRef.name // "")] | @tsv' >> "$out"
}

# cmd_workflow_status_lookup_repo <nwo> <out> — one repository (--repo).
cmd_workflow_status_lookup_repo() {
  local info
  info=$(gh_api_try "$1" "repos/$1" --jq '[.full_name, (.default_branch // "")] | @tsv' </dev/null) || return 0
  printf '%s\n' "$info" >> "$2"
}

# ── Scan ─────────────────────────────────────────────────────────────────────
# cmd_workflow_status_scan_repo <nwo> <default-branch> <rows-out> <verdicts-out>
# Appends the repo's rows (one JSON array) to <rows-out> and
# "nwo<TAB>branch<TAB>verdict" to <verdicts-out>. A failed request records a
# skip and leaves both files untouched.
cmd_workflow_status_scan_repo() {
  local nwo="$1" def="$2" rows_out="$3" verdicts_out="$4"
  local workflows active runs rows branch_q branch
  if [ -z "$def" ]; then
    printf '%s\t\tno-ci\n' "$nwo" >> "$verdicts_out"
    return 0
  fi
  workflows=$(gh_paginate "$nwo" "repos/${nwo}/actions/workflows?per_page=100" '.workflows[]' </dev/null) || return 0
  active=$(cmd_workflow_status_active "$workflows" "$WORKFLOW_STATUS_INCLUDE_DYNAMIC")
  if [ "$active" = "[]" ]; then
    printf '%s\t%s\tno-ci\n' "$nwo" "$def" >> "$verdicts_out"
    return 0
  fi

  # The newest runs come first, so the head commit's runs are on this page.
  if $WORKFLOW_STATUS_ALL_BRANCHES; then
    runs=$(gh_api_try "$nwo" "repos/${nwo}/actions/runs?per_page=100" \
             --jq "$WORKFLOW_STATUS_RUNS_JQ" </dev/null) || return 0
    branch="*"
  else
    branch_q=$(jq -rn --arg b "$def" '$b | @uri')
    runs=$(gh_api_try "$nwo" "repos/${nwo}/actions/runs?branch=${branch_q}&per_page=100" \
             --jq "$WORKFLOW_STATUS_RUNS_JQ" </dev/null) || return 0
    branch="$def"
  fi
  rows=$(cmd_workflow_status_rows "$nwo" "$runs" "$active")

  printf '%s\n' "$rows" >> "$rows_out"
  printf '%s\t%s\t%s\n' "$nwo" "$branch" "$(cmd_workflow_status_repo_verdict "$rows")" >> "$verdicts_out"
}

# ── Rendering ────────────────────────────────────────────────────────────────
# cmd_workflow_status_render_text <repos-json> <rows-json> [<all-rows-json>] —
# one line per repo, red workflows (every workflow with -v) listed under it.
# The "N/M red" counts come from <all-rows-json> (defaults to <rows-json>), so
# --failed still reports how many workflows each repo has.
cmd_workflow_status_render_text() {
  local repos="$1" rows="$2" all_rows="${3:-$2}" width
  if [ "$(printf '%s' "$repos" | jq 'length')" -eq 0 ]; then
    if $WORKFLOW_STATUS_FAILED; then
      echo -e "${GREEN}No red CI.${NC}"
    else
      echo -e "${GREEN}No repositories scanned.${NC}"
    fi
    return 0
  fi
  width=$(printf '%s' "$repos" | jq '[.[].repo | length] | (max // 10) | if . > 50 then 50 else . end')

  # Fields are joined with US (0x1f), not a tab: tab is IFS whitespace, so
  # an empty field (an empty repo has no branch) would shift the others.
  local kind a b c d e f url icon color label_pad repo_pad wf_pad res_pad age_pad detail unit
  while IFS=$'\x1f' read -r kind a b c d e f url; do
    if [ "$kind" = "R" ]; then
      # a=repo b=branch c=verdict d=red e=total
      case "$c" in
        red)     icon="✗"; color="$RED" ;;
        pending) icon="◌"; color="$YELLOW" ;;
        green)   icon="✓"; color="$GREEN" ;;
        other)   icon="○"; color="$DIM" ;;
        *)       icon="·"; color="$DIM" ;;
      esac
      # Pad first, colour after: a colour code inside %-Ns breaks the column.
      printf -v label_pad '%-9s' "$c"
      printf -v repo_pad "%-${width}s" "$a"
      [ "$b" = "*" ] && b="all branches"
      unit="workflow(s)"
      $WORKFLOW_STATUS_ALL_BRANCHES && unit="workflow/branch pair(s)"
      detail=""
      if [ "$c" = "red" ]; then
        detail="${d}/${e} red"
      elif [ "$e" -gt 0 ]; then
        detail="${e} ${unit}"
      fi
      echo -e "  ${color}${icon} ${label_pad}${NC} ${BOLD}${repo_pad}${NC}  ${DIM}${b}${detail:+  ${detail}}${NC}"
    else
      # a=workflow b=branch c=result d=verdict e=age f=date
      case "$d" in
        red)     icon="✗"; color="$RED" ;;
        pending) icon="◌"; color="$YELLOW" ;;
        green)   icon="✓"; color="$GREEN" ;;
        *)       icon="○"; color="$DIM" ;;
      esac
      # Branch last and unpadded: Dependabot branch names run past 60 chars.
      [ "${#a}" -gt 40 ] && a="${a:0:39}…"
      printf -v wf_pad  '%-40s' "$a"
      printf -v res_pad '%-16s' "$c"
      printf -v age_pad '%-9s'  "$e"
      echo -e "      ${color}${icon}${NC} ${wf_pad} ${color}${res_pad}${NC} ${DIM}${age_pad} ${f}${NC}  ${b}"
      if [ "$d" = "red" ]; then
        echo -e "        ${DIM}${url}${NC}"
      fi
    fi
  done < <(jq -rn --argjson repos "$repos" --argjson rows "$rows" --argjson allrows "$all_rows" \
             --argjson all "$VERBOSE" "${WORKFLOW_STATUS_JQ}"'
    ($rows | group_by(.repo) | map({key: .[0].repo, value: .}) | from_entries) as $by
    | ($allrows | group_by(.repo) | map({key: .[0].repo, value: .}) | from_entries) as $byall
    | $repos[] as $r
    | ($by[$r.repo] // []) as $rs
    | ($byall[$r.repo] // []) as $ra
    | (["R", $r.repo,
        ($r.branch + (if $r.branch != "*" and ($ra | length) > 0 and ($ra[0].sha // "") != ""
                      then " @ " + $ra[0].sha else "" end)),
        $r.verdict,
        ([$ra[] | select(.verdict == "red")] | length | tostring),
        ($ra | length | tostring), "", ""] | join("\u001f")),
      ($rs[] | select($all or .verdict == "red")
       | ["W", .workflow, .branch,
          (if .status == "completed" then .conclusion else .status end),
          .verdict,
          (if .created_at == "" then "?" else (now - (.created_at | fromdateiso8601)) | ws_age end),
          (.created_at | split("T")[0]),
          .url] | join("\u001f"))')
  return 0
}

cmd_workflow_status_main() {
  cmd_workflow_status_parse_args "$@"
  preflight_check
  skip_init

  local owner="" scope
  if [ -z "$WORKFLOW_STATUS_REPO" ]; then
    if [ -n "$WORKFLOW_STATUS_TARGET" ]; then owner="$WORKFLOW_STATUS_TARGET"; else owner=$(get_username); fi
  fi
  if $WORKFLOW_STATUS_ALL_BRANCHES; then scope="head-commit checks of every branch"; else scope="head-commit checks of the default branch"; fi

  {
    header "Workflow Status"
    if [ -n "$WORKFLOW_STATUS_REPO" ]; then
      echo -e "  Repo:   ${BOLD}${WORKFLOW_STATUS_REPO}${NC}"
    elif $WORKFLOW_STATUS_INCLUDE_FORKS; then
      echo -e "  Owner:  ${BOLD}${owner}${NC} ${DIM}(non-archived repos, forks included)${NC}"
    else
      echo -e "  Owner:  ${BOLD}${owner}${NC} ${DIM}(non-archived source repos)${NC}"
    fi
    echo -e "  Scope:  ${BOLD}${scope}${NC}"
    echo ""
  } >&2

  local repos rows_file verdicts_file n i=0 nwo def
  repos=$(tmp_new); rows_file=$(tmp_new); verdicts_file=$(tmp_new)
  if [ -n "$WORKFLOW_STATUS_REPO" ]; then
    cmd_workflow_status_lookup_repo "$WORKFLOW_STATUS_REPO" "$repos"
  else
    cmd_workflow_status_list_repos "$owner" "$WORKFLOW_STATUS_LIMIT" "$repos"
  fi
  n=$(count_lines "$repos")
  if [ "$n" -eq 0 ]; then
    echo -e "${GREEN}No repositories to scan.${NC}" >&2
    print_skips
    return 0
  fi

  echo -e "  ${DIM}Scanning ${n} repo(s), ~2 requests each...${NC}" >&2
  while IFS=$'\t' read -r nwo def; do
    [ -z "$nwo" ] && continue
    i=$((i + 1))
    if $VERBOSE; then
      echo -e "  ${DIM}[${i}/${n}] ${nwo}${NC}" >&2
    elif [ -t 2 ]; then
      printf '\r  %s[%d/%d] %s%s\033[K' "$DIM" "$i" "$n" "$nwo" "$NC" >&2
    fi
    cmd_workflow_status_scan_repo "$nwo" "$def" "$rows_file" "$verdicts_file"
  done < "$repos"
  if ! $VERBOSE && [ -t 2 ]; then printf '\r\033[K' >&2; fi
  echo "" >&2

  local verdicts rows all_rows shown_repos
  verdicts=$(jq -Rn "${WORKFLOW_STATUS_JQ}"'
    [inputs | select(length > 0) | split("\t") | {repo: .[0], branch: .[1], verdict: .[2]}]
    | sort_by((.verdict | ws_rank), .repo)' < "$verdicts_file")
  rows=$(jq -s 'add // []' "$rows_file")
  rows=$(cmd_workflow_status_sort "$rows" "$verdicts")
  all_rows="$rows"
  shown_repos="$verdicts"
  if $WORKFLOW_STATUS_FAILED; then
    rows=$(printf '%s' "$rows" | jq -c 'map(select(.verdict == "red"))')
    shown_repos=$(printf '%s' "$verdicts" | jq -c 'map(select(.verdict == "red"))')
  fi

  if [ "$WORKFLOW_STATUS_FORMAT" = "text" ]; then
    local report
    report=$(cmd_workflow_status_render_text "$shown_repos" "$rows" "$all_rows")
    if [ -n "$WORKFLOW_STATUS_OUTPUT" ]; then
      # Plain text in a file: strip the colour codes.
      write_output "$WORKFLOW_STATUS_OUTPUT" "$(printf '%s\n' "$report" | sed $'s/\033\\[[0-9;]*m//g')"
    else
      printf '%s\n' "$report"
    fi
  elif [ "$(printf '%s' "$rows" | jq 'length')" -eq 0 ] && [ "$WORKFLOW_STATUS_FORMAT" != "json" ]; then
    echo -e "${GREEN}No workflow runs to report.${NC}" >&2
  else
    write_output "$WORKFLOW_STATUS_OUTPUT" "$(render_rows "$WORKFLOW_STATUS_FORMAT" "$rows")"
  fi

  local scanned red pending green other noci summary
  read -r scanned red pending green other noci < <(printf '%s' "$verdicts" | jq -r '
    [length] + ([ "red", "pending", "green", "other", "no-ci" ] as $k
                | [ $k[] as $v | [.[] | select(.verdict == $v)] | length ]) | @tsv')
  summary="${BOLD}${scanned}${NC} repos scanned · ${RED}${red} red${NC} · ${YELLOW}${pending} pending${NC} · ${GREEN}${green} green${NC}"
  [ "$other" -gt 0 ] && summary="${summary} · ${other} other"
  summary="${summary} · ${noci} without CI"
  {
    echo ""
    hr
    echo -e "  ${summary}"
  } >&2
  print_skips

  if $WORKFLOW_STATUS_EXIT_CODE && [ "$red" -gt 0 ]; then
    exit 1
  fi
  return 0
}

# =============================================================================
# COMMAND: sync-labels
# =============================================================================

cmd_sync_labels_usage() {
  cat <<EOF
${BOLD}github-helpers sync-labels${NC} ${DIM}v${VERSION}${NC} — Sync labels from a template repo

${BOLD}USAGE${NC}
  github-helpers sync-labels --from OWNER/REPO --to OWNER/REPO [options]
  github-helpers sync-labels --from OWNER/REPO --org NAME [options]

${BOLD}OPTIONS${NC}
  --from OWNER/REPO       Source repo with template labels
  --to OWNER/REPO         Single target repo
  --org NAME              Apply to all repos in org
  --user NAME             Apply to all repos for user
  --dry-run               Preview changes without applying
  -y, --yes               Skip confirmation prompt
  -v, --verbose           Show detailed output
  -h, --help              Show this help

${BOLD}EXAMPLES${NC}
  github-helpers sync-labels --from maxgfr/template --to maxgfr/my-repo --dry-run
  github-helpers sync-labels --from maxgfr/template --org my-company -y
EOF
  exit 0
}

cmd_sync_labels_main() {
  local from_repo="" to_repo="" to_target="" to_type="" dry_run=false

  while [ $# -gt 0 ]; do
    case "$1" in
      --from)      need_arg "--from" "${2:-}"; from_repo="$2"; shift 2 ;;
      --to)        need_arg "--to" "${2:-}"; to_repo="$2"; to_type="repo"; shift 2 ;;
      --org)       need_arg "--org" "${2:-}"; to_target="$2"; to_type="org"; shift 2 ;;
      --user)      need_arg "--user" "${2:-}"; to_target="$2"; to_type="user"; shift 2 ;;
      --dry-run)   dry_run=true; DRY_RUN=true; shift ;;
      -y|--yes)    AUTO_YES=true; shift ;;
      -v|--verbose) VERBOSE=true; shift ;;
      -h|--help)   cmd_sync_labels_usage ;;
      *) die "sync-labels: unknown option: $1" ;;
    esac
  done

  [ -z "$from_repo" ] && die "sync-labels: --from is required"
  [ -z "$to_repo" ] && [ -z "$to_target" ] && die "sync-labels: --to, --org, or --user is required"

  preflight_check

  echo -e "${BOLD}${CYAN}Sync Labels${NC} ${DIM}v${VERSION}${NC}"
  echo -e "${DIM}─────────────────────────────────────────────${NC}"
  echo -e "  From: ${BOLD}${from_repo}${NC}"
  if $dry_run; then
    echo -e "  Mode: ${YELLOW}DRY RUN${NC}"
  fi
  echo ""

  # Fetch source labels
  echo -e "${DIM}Fetching labels from ${from_repo}...${NC}"
  local source_labels
  source_labels=$(gh api "repos/${from_repo}/labels" --paginate --jq '.[] | {name, color, description}' 2>/dev/null) || die "Failed to fetch labels from ${from_repo}"

  local label_count
  label_count=$(echo "$source_labels" | jq -s 'length')
  echo -e "Found ${BOLD}${label_count}${NC} labels"
  echo ""

  # Build target list
  local -a targets=()
  if [ "$to_type" = "repo" ]; then
    targets=("$to_repo")
  else
    local repos_json
    repos_json=$(gh_repos "$to_target" --json nameWithOwner --source --no-archived --limit "$GH_ALL") || die "Failed to list repos"
    while IFS= read -r nwo; do
      [ "$nwo" = "$from_repo" ] && continue
      targets+=("$nwo")
    done < <(echo "$repos_json" | jq -r '.[].nameWithOwner')
  fi

  echo -e "Target repos: ${BOLD}${#targets[@]}${NC}"

  if $dry_run; then
    echo ""
    echo -e "${BOLD}Labels to sync:${NC}"
    echo "$source_labels" | jq -rs '.[] | "  • \(.name) (#\(.color))"'
    echo ""
    echo -e "${YELLOW}DRY RUN — no labels were synced.${NC}"
    exit 0
  fi

  if [ "${#targets[@]}" -eq 0 ]; then
    echo -e "${GREEN}No target repos found.${NC}"
    exit 0
  fi
  printf '  %s\n' "${targets[@]}"
  if ! confirm "Sync ${label_count} labels to ${#targets[@]} repos?"; then
    echo "Cancelled."
    exit 0
  fi

  echo ""
  for target_nwo in "${targets[@]}"; do
    echo -e "  ${BOLD}${target_nwo}${NC}"

    echo "$source_labels" | jq -c '.' | while IFS= read -r label; do
      local name color desc
      name=$(echo "$label" | jq -r '.name')
      color=$(echo "$label" | jq -r '.color')
      desc=$(echo "$label" | jq -r '.description // ""')

      # Try to update existing, create if not found
      local encoded_name
      encoded_name=$(printf '%s' "$name" | jq -sRr @uri)
      if gh api --method PATCH "repos/${target_nwo}/labels/${encoded_name}" \
        -f color="$color" -f description="$desc" &>/dev/null; then
        ! $VERBOSE || echo -e "    ${CYAN}UPDATED${NC} $name"
      elif gh api --method POST "repos/${target_nwo}/labels" \
        -f name="$name" -f color="$color" -f description="$desc" &>/dev/null; then
        ! $VERBOSE || echo -e "    ${GREEN}CREATED${NC} $name"
      else
        echo -e "    ${RED}FAILED${NC}  $name"
      fi
    done
  done

  echo ""
  echo -e "${GREEN}Done!${NC}"
}

# =============================================================================
# COMMAND: export-stars
# =============================================================================

# ── Defaults ─────────────────────────────────────────────────────────────────
EXPORT_STARS_FORMAT="json"
EXPORT_STARS_OUT=""

cmd_export_stars_usage() {
  cat <<EOF
${BOLD}github-helpers export-stars${NC} ${DIM}v${VERSION}${NC} — Export starred repos to JSON/CSV/Markdown

${BOLD}USAGE${NC}
  github-helpers export-stars [options]

${BOLD}OPTIONS${NC}
  --format FORMAT         Output format: json, csv, md (default: json)
  --out FILE              Output file (default: stdout)
  -v, --verbose           Show progress during fetch
  -h, --help              Show this help

${BOLD}EXAMPLES${NC}
  github-helpers export-stars --format json --out stars.json
  github-helpers export-stars --format csv --out stars.csv
  github-helpers export-stars --format md -v
EOF
  exit 0
}

cmd_export_stars_parse_args() {
  while [ $# -gt 0 ]; do
    case "$1" in
      --format)    need_arg "--format" "${2:-}"; EXPORT_STARS_FORMAT="$2"; shift 2 ;;
      --out)       need_arg "--out" "${2:-}"; EXPORT_STARS_OUT="$2"; shift 2 ;;
      -v|--verbose) VERBOSE=true; shift ;;
      -h|--help)   cmd_export_stars_usage ;;
      *) die "export-stars: unknown option: $1" ;;
    esac
  done

  case "$EXPORT_STARS_FORMAT" in
    json|csv|md) ;;
    *) die "export-stars: --format must be json, csv, or md (got: ${EXPORT_STARS_FORMAT})" ;;
  esac
}

cmd_export_stars_fetch() {
  local username="$1"
  local has_next="true" total_fetched=0
  local -a cursor_arg=("-F" "cursor=null")
  local all_json="[]"

  while [ "$has_next" = "true" ]; do
    local result
    result=$(gh api graphql -f query='
      query($login: String!, $cursor: String) {
        user(login: $login) {
          starredRepositories(first: 100, after: $cursor) {
            totalCount
            edges {
              node {
                nameWithOwner
                description
                url
                primaryLanguage { name }
                stargazerCount
                pushedAt
                isArchived
              }
            }
            pageInfo {
              hasNextPage
              endCursor
            }
          }
        }
      }' -f login="$username" "${cursor_arg[@]}") || {
      die "GraphQL request failed. Check your network and gh auth."
    }

    local gql_error
    gql_error=$(echo "$result" | jq -r '.errors[0].message // empty' 2>/dev/null)
    if [ -n "$gql_error" ]; then
      die "GitHub API: ${gql_error}"
    fi

    # Extract repos and append to all_json
    local page_repos
    page_repos=$(echo "$result" | jq '[.data.user.starredRepositories.edges[].node | {
      nameWithOwner,
      description: (.description // ""),
      url,
      primaryLanguage: (.primaryLanguage.name // ""),
      stargazerCount,
      pushedAt: (.pushedAt // ""),
      isArchived
    }]')
    all_json=$(echo "$all_json" "$page_repos" | jq -s '.[0] + .[1]')

    local count total_count
    count=$(echo "$result" | jq '.data.user.starredRepositories.edges | length')
    total_fetched=$((total_fetched + count))
    total_count=$(echo "$result" | jq '.data.user.starredRepositories.totalCount')

    if $VERBOSE; then
      echo -e "  ${DIM}Fetched ${total_fetched}/${total_count} starred repos...${NC}" >&2
    fi

    has_next=$(echo "$result" | jq -r '.data.user.starredRepositories.pageInfo.hasNextPage')
    local end_cursor
    end_cursor=$(echo "$result" | jq -r '.data.user.starredRepositories.pageInfo.endCursor // empty')
    if [ -z "$end_cursor" ]; then
      break
    fi
    cursor_arg=("-f" "cursor=${end_cursor}")
  done

  echo "$all_json"
}

cmd_export_stars_main() {
  cmd_export_stars_parse_args "$@"
  preflight_check

  local USERNAME
  USERNAME=$(get_username)

  echo -e "${BOLD}${CYAN}Export Stars${NC} ${DIM}v${VERSION}${NC}" >&2
  echo -e "${DIM}─────────────────────────────────────────────${NC}" >&2
  echo -e "  User:   ${BOLD}${USERNAME}${NC}" >&2
  echo -e "  Format: ${BOLD}${EXPORT_STARS_FORMAT}${NC}" >&2
  if [ -n "$EXPORT_STARS_OUT" ]; then
    echo -e "  Output: ${BOLD}${EXPORT_STARS_OUT}${NC}" >&2
  fi
  echo "" >&2

  echo -e "${DIM}Fetching starred repos...${NC}" >&2
  local stars_json
  stars_json=$(cmd_export_stars_fetch "$USERNAME")

  local total
  total=$(echo "$stars_json" | jq 'length')
  echo -e "${GREEN}Fetched ${total} starred repos.${NC}" >&2

  local output=""

  case "$EXPORT_STARS_FORMAT" in
    json)
      output=$(echo "$stars_json" | jq '.')
      ;;
    csv)
      output=$(echo "$stars_json" | jq -r '
        ["nameWithOwner","description","url","primaryLanguage","stargazerCount","pushedAt","isArchived"],
        (.[] | [
          .nameWithOwner,
          (.description | gsub(","; " ") | gsub("\n"; " ")),
          .url,
          .primaryLanguage,
          (.stargazerCount | tostring),
          .pushedAt,
          (.isArchived | tostring)
        ]) | @csv')
      ;;
    md)
      output=$(echo "$stars_json" | jq -r '
        "| Repository | Description | Language | Stars | Last Push | Archived |",
        "| --- | --- | --- | ---: | --- | --- |",
        (.[] | "| [\(.nameWithOwner)](\(.url)) | \(.description | gsub("\\|"; "/") | gsub("\n"; " ") | .[0:80]) | \(.primaryLanguage) | \(.stargazerCount) | \(.pushedAt | .[0:10]) | \(.isArchived) |")')
      ;;
  esac

  if [ -n "$EXPORT_STARS_OUT" ]; then
    echo "$output" > "$EXPORT_STARS_OUT"
    echo -e "${GREEN}Done!${NC} Saved to ${BOLD}${EXPORT_STARS_OUT}${NC}" >&2
  else
    echo "$output"
  fi
}

# =============================================================================
# COMMAND: rename-default-branch
# =============================================================================

# ── Defaults ─────────────────────────────────────────────────────────────────
RENAME_BRANCH_FROM="master"
RENAME_BRANCH_TO="main"
RENAME_BRANCH_TARGET=""
RENAME_BRANCH_TARGET_TYPE=""
RENAME_BRANCH_REPO=""

cmd_rename_default_branch_usage() {
  cat <<EOF
${BOLD}github-helpers rename-default-branch${NC} ${DIM}v${VERSION}${NC} — Rename default branch across repos

${BOLD}USAGE${NC}
  github-helpers rename-default-branch [options]

${BOLD}OPTIONS${NC}
  --from NAME             Current branch name (default: master)
  --to NAME               New branch name (default: main)
  --user NAME             Target user (default: authenticated user)
  --org NAME              Target organization
  --repo OWNER/REPO       Single repo to rename
  --dry-run               Preview changes without applying
  -y, --yes               Skip confirmation prompt
  -v, --verbose           Show detailed output
  -h, --help              Show this help

${BOLD}EXAMPLES${NC}
  github-helpers rename-default-branch --dry-run
  github-helpers rename-default-branch --from master --to main -y
  github-helpers rename-default-branch --repo myuser/myrepo --dry-run
  github-helpers rename-default-branch --org my-company --dry-run
EOF
  exit 0
}

cmd_rename_default_branch_parse_args() {
  while [ $# -gt 0 ]; do
    case "$1" in
      --from)      need_arg "--from" "${2:-}"; RENAME_BRANCH_FROM="$2"; shift 2 ;;
      --to)        need_arg "--to" "${2:-}"; RENAME_BRANCH_TO="$2"; shift 2 ;;
      --user)      need_arg "--user" "${2:-}"; RENAME_BRANCH_TARGET="$2"; RENAME_BRANCH_TARGET_TYPE="user"; shift 2 ;;
      --org)       need_arg "--org" "${2:-}"; RENAME_BRANCH_TARGET="$2"; RENAME_BRANCH_TARGET_TYPE="org"; shift 2 ;;
      --repo)      need_arg "--repo" "${2:-}"; RENAME_BRANCH_REPO="$2"; shift 2 ;;
      --dry-run)   DRY_RUN=true; shift ;;
      -y|--yes)    AUTO_YES=true; shift ;;
      -v|--verbose) VERBOSE=true; shift ;;
      -h|--help)   cmd_rename_default_branch_usage ;;
      *) die "rename-default-branch: unknown option: $1" ;;
    esac
  done

  if [ "$RENAME_BRANCH_FROM" = "$RENAME_BRANCH_TO" ]; then
    die "rename-default-branch: --from and --to cannot be the same"
  fi
}

cmd_rename_default_branch_main() {
  cmd_rename_default_branch_parse_args "$@"
  preflight_check

  echo -e "${BOLD}${CYAN}Rename Default Branch${NC} ${DIM}v${VERSION}${NC}"
  echo -e "${DIM}─────────────────────────────────────────────${NC}"
  echo -e "  Rename: ${BOLD}${RENAME_BRANCH_FROM}${NC} → ${BOLD}${RENAME_BRANCH_TO}${NC}"
  if $DRY_RUN; then
    echo -e "  Mode:   ${YELLOW}DRY RUN${NC}"
  fi
  echo ""

  # Build list of repos
  local repos_json
  if [ -n "$RENAME_BRANCH_REPO" ]; then
    repos_json=$(gh api "repos/${RENAME_BRANCH_REPO}" --jq '[{nameWithOwner: .full_name, defaultBranch: .default_branch}]' 2>/dev/null) \
      || die "Failed to fetch repo: ${RENAME_BRANCH_REPO}"
  else
    if [ -z "$RENAME_BRANCH_TARGET" ]; then
      RENAME_BRANCH_TARGET=$(get_username)
      RENAME_BRANCH_TARGET_TYPE="user"
    fi
    echo -e "  Target: ${BOLD}${RENAME_BRANCH_TARGET}${NC}"
    echo ""
    echo -e "${DIM}Fetching repos...${NC}"
    repos_json=$(gh_repos "$RENAME_BRANCH_TARGET" --json nameWithOwner,defaultBranchRef --source --no-archived --limit "$GH_ALL") \
      || die "Failed to list repos"
    # Normalize field name
    repos_json=$(echo "$repos_json" | jq '[.[] | {nameWithOwner, defaultBranch: .defaultBranchRef.name}]')
  fi

  # Filter to repos whose default branch matches --from
  local matching_json
  matching_json=$(echo "$repos_json" | jq --arg from "$RENAME_BRANCH_FROM" '[.[] | select(.defaultBranch == $from)]')

  local total
  total=$(echo "$matching_json" | jq 'length')

  if [ "$total" -eq 0 ]; then
    echo -e "${GREEN}No repos found with default branch '${RENAME_BRANCH_FROM}'. Nothing to rename.${NC}"
    exit 0
  fi

  local skipped
  skipped=$(echo "$repos_json" | jq --arg from "$RENAME_BRANCH_FROM" '[.[] | select(.defaultBranch != $from)] | length')

  echo -e "${YELLOW}Found ${total} repos with default branch '${RENAME_BRANCH_FROM}'${NC} (skipped ${skipped} already on other branches)"
  echo ""

  echo -e "${BOLD}Repos to rename:${NC}"
  echo "$matching_json" | jq -r '.[].nameWithOwner' | while IFS= read -r nwo; do
    echo -e "  ${DIM}•${NC} ${nwo}"
  done
  echo ""

  if $DRY_RUN; then
    echo -e "${YELLOW}DRY RUN — no branches were renamed.${NC}"
    exit 0
  fi

  if ! confirm "Rename default branch on ${total} repos?"; then
    echo "Cancelled."
    exit 0
  fi

  local success=0 fail=0
  while IFS= read -r nwo; do
    # Rename the branch
    if gh api -X POST "repos/${nwo}/branches/${RENAME_BRANCH_FROM}/rename" \
      -f new_name="$RENAME_BRANCH_TO" &>/dev/null; then
      # Update default branch
      if gh api -X PATCH "repos/${nwo}" -f default_branch="$RENAME_BRANCH_TO" &>/dev/null; then
        success=$((success + 1))
        echo -e "  ${GREEN}RENAMED${NC}  ${nwo}: ${RENAME_BRANCH_FROM} → ${RENAME_BRANCH_TO}"
      else
        fail=$((fail + 1))
        echo -e "  ${YELLOW}PARTIAL${NC}  ${nwo}: branch renamed but default not updated"
      fi
    else
      fail=$((fail + 1))
      echo -e "  ${RED}FAILED${NC}   ${nwo}"
    fi
  done < <(echo "$matching_json" | jq -r '.[].nameWithOwner')

  echo ""
  echo -e "${GREEN}Done!${NC} Success: ${BOLD}${success}${NC}, Failed: ${BOLD}${fail}${NC}"
}

# =============================================================================
# COMMAND: secret-audit
# =============================================================================

# ── Defaults ─────────────────────────────────────────────────────────────────
SECRET_AUDIT_TARGET=""
SECRET_AUDIT_TARGET_TYPE=""
SECRET_AUDIT_REPO=""
SECRET_AUDIT_LIMIT=0

cmd_secret_audit_usage() {
  cat <<EOF
${BOLD}github-helpers secret-audit${NC} ${DIM}v${VERSION}${NC} — List secrets and env vars across repos

${BOLD}USAGE${NC}
  github-helpers secret-audit [options]

${BOLD}OPTIONS${NC}
  --user NAME             Target user (default: authenticated user)
  --org NAME              Target organization
  --repo OWNER/REPO       Single repo to audit
  --limit N               Max repos to scan (default: all)
  -v, --verbose           Show repos even if they have no secrets
  -h, --help              Show this help

${BOLD}EXAMPLES${NC}
  github-helpers secret-audit
  github-helpers secret-audit --org my-company --limit 50
  github-helpers secret-audit --repo myuser/myrepo
  github-helpers secret-audit -v
EOF
  exit 0
}

cmd_secret_audit_parse_args() {
  while [ $# -gt 0 ]; do
    case "$1" in
      --user)      need_arg "--user" "${2:-}"; SECRET_AUDIT_TARGET="$2"; SECRET_AUDIT_TARGET_TYPE="user"; shift 2 ;;
      --org)       need_arg "--org" "${2:-}"; SECRET_AUDIT_TARGET="$2"; SECRET_AUDIT_TARGET_TYPE="org"; shift 2 ;;
      --repo)      need_arg "--repo" "${2:-}"; SECRET_AUDIT_REPO="$2"; shift 2 ;;
      --limit)     need_arg "--limit" "${2:-}"; SECRET_AUDIT_LIMIT="$2"; shift 2 ;;
      -v|--verbose) VERBOSE=true; shift ;;
      -h|--help)   cmd_secret_audit_usage ;;
      *) die "secret-audit: unknown option: $1" ;;
    esac
  done
}

cmd_secret_audit_main() {
  cmd_secret_audit_parse_args "$@"
  preflight_check

  echo -e "${BOLD}${CYAN}Secret Audit${NC} ${DIM}v${VERSION}${NC}"
  echo -e "${DIM}─────────────────────────────────────────────${NC}"

  # Build repo list
  local repo_list
  if [ -n "$SECRET_AUDIT_REPO" ]; then
    repo_list="$SECRET_AUDIT_REPO"
    echo -e "  Repo: ${BOLD}${SECRET_AUDIT_REPO}${NC}"
  else
    if [ -z "$SECRET_AUDIT_TARGET" ]; then
      SECRET_AUDIT_TARGET=$(get_username)
      SECRET_AUDIT_TARGET_TYPE="user"
    fi
    echo -e "  Target: ${BOLD}${SECRET_AUDIT_TARGET}${NC}"
    echo ""
    echo -e "${DIM}Fetching repos...${NC}"

    local -a flags=("--json" "nameWithOwner" "--limit")
    if [ "$SECRET_AUDIT_LIMIT" -gt 0 ] 2>/dev/null; then
      flags+=("$SECRET_AUDIT_LIMIT")
    else
      flags+=("$GH_ALL")
    fi

    repo_list=$(gh_repos "$SECRET_AUDIT_TARGET" "${flags[@]}" --no-archived \
      | jq -r '.[].nameWithOwner') || die "Failed to list repos"
  fi
  echo ""

  skip_init
  local total_repos=0 repos_with_secrets=0 total_secrets=0 total_variables=0

  while IFS= read -r nwo; do
    [ -z "$nwo" ] && continue
    total_repos=$((total_repos + 1))

    # Fetch secrets
    local secrets_json
    secrets_json=$(gh_paginate "$nwo secrets" "repos/${nwo}/actions/secrets?per_page=100" '.secrets[]' </dev/null) || continue
    local secret_count
    secret_count=$(echo "$secrets_json" | jq 'length')

    # Fetch variables
    local vars_json
    vars_json=$(gh_paginate "$nwo variables" "repos/${nwo}/actions/variables?per_page=100" '.variables[]' </dev/null) || vars_json="[]"
    local var_count
    var_count=$(echo "$vars_json" | jq 'length')

    total_secrets=$((total_secrets + secret_count))
    total_variables=$((total_variables + var_count))

    if [ "$secret_count" -eq 0 ] && [ "$var_count" -eq 0 ]; then
      if $VERBOSE; then
        echo -e "  ${DIM}${nwo}: no secrets or variables${NC}"
      fi
      continue
    fi

    repos_with_secrets=$((repos_with_secrets + 1))

    echo -e "  ${BOLD}${nwo}${NC}"

    if [ "$secret_count" -gt 0 ]; then
      echo -e "    ${YELLOW}Secrets (${secret_count}):${NC}"
      echo "$secrets_json" | jq -r '.[].name' | while IFS= read -r name; do
        echo -e "      ${DIM}•${NC} ${name}"
      done
    fi

    if [ "$var_count" -gt 0 ]; then
      echo -e "    ${CYAN}Variables (${var_count}):${NC}"
      echo "$vars_json" | jq -r '.[] | "\(.name)=\(.value)"' | while IFS= read -r line; do
        local vname="${line%%=*}"
        local vvalue="${line#*=}"
        echo -e "      ${DIM}•${NC} ${vname} ${DIM}= ${vvalue}${NC}"
      done
    fi

    echo ""
  done <<< "$repo_list"

  echo -e "${DIM}─────────────────────────────────────────────${NC}"
  echo -e "${BOLD}Summary:${NC}"
  echo -e "  Repos scanned:      ${BOLD}${total_repos}${NC}"
  echo -e "  Repos with secrets: ${BOLD}${repos_with_secrets}${NC}"
  echo -e "  Total secrets:      ${BOLD}${total_secrets}${NC}"
  echo -e "  Total variables:    ${BOLD}${total_variables}${NC}"
  print_skips
  echo ""
}

# =============================================================================
# COMMAND: license-check
# =============================================================================

# ── Defaults ─────────────────────────────────────────────────────────────────
LICENSE_CHECK_TARGET=""
LICENSE_CHECK_TARGET_TYPE=""
LICENSE_CHECK_TEMPLATE=""
LICENSE_CHECK_ADD=false

cmd_license_check_usage() {
  cat <<EOF
${BOLD}github-helpers license-check${NC} ${DIM}v${VERSION}${NC} — Check and add LICENSE files

${BOLD}USAGE${NC}
  github-helpers license-check [options]

${BOLD}OPTIONS${NC}
  --user NAME             Target user (default: authenticated user)
  --org NAME              Target organization
  --template SPDX         License template to add (e.g., MIT, Apache-2.0)
  --add                   Add missing licenses (requires --template)
  --dry-run               Preview changes without applying
  -y, --yes               Skip confirmation prompt
  -v, --verbose           Show detailed output
  -h, --help              Show this help

${BOLD}EXAMPLES${NC}
  # List license status for all your repos
  github-helpers license-check

  # Check an org's repos
  github-helpers license-check --org my-company

  # Preview adding MIT license to repos missing one
  github-helpers license-check --add --template MIT --dry-run

  # Add MIT license to repos missing one
  github-helpers license-check --add --template MIT -y
EOF
  exit 0
}

cmd_license_check_parse_args() {
  while [ $# -gt 0 ]; do
    case "$1" in
      --user)       need_arg "--user" "${2:-}"; LICENSE_CHECK_TARGET="$2"; LICENSE_CHECK_TARGET_TYPE="user"; shift 2 ;;
      --org)        need_arg "--org" "${2:-}"; LICENSE_CHECK_TARGET="$2"; LICENSE_CHECK_TARGET_TYPE="org"; shift 2 ;;
      --template)   need_arg "--template" "${2:-}"; LICENSE_CHECK_TEMPLATE="$2"; shift 2 ;;
      --add)        LICENSE_CHECK_ADD=true; shift ;;
      --dry-run)    DRY_RUN=true; shift ;;
      -y|--yes)     AUTO_YES=true; shift ;;
      -v|--verbose) VERBOSE=true; shift ;;
      -h|--help)    cmd_license_check_usage ;;
      *) die "license-check: unknown option: $1" ;;
    esac
  done

  if $LICENSE_CHECK_ADD && [ -z "$LICENSE_CHECK_TEMPLATE" ]; then
    die "license-check: --add requires --template"
  fi
}

cmd_license_check_main() {
  cmd_license_check_parse_args "$@"
  preflight_check

  if [ -z "$LICENSE_CHECK_TARGET" ]; then
    LICENSE_CHECK_TARGET=$(get_username)
    LICENSE_CHECK_TARGET_TYPE="user"
  fi

  echo -e "${BOLD}${CYAN}License Check${NC} ${DIM}v${VERSION}${NC}"
  echo -e "${DIM}─────────────────────────────────────────────${NC}"
  echo -e "  Target: ${BOLD}${LICENSE_CHECK_TARGET}${NC}"
  if $LICENSE_CHECK_ADD; then
    echo -e "  Action: ${BOLD}Add '${LICENSE_CHECK_TEMPLATE}' to repos missing a license${NC}"
  fi
  if $DRY_RUN; then
    echo -e "  Mode:   ${YELLOW}DRY RUN${NC}"
  fi
  echo ""

  echo -e "${DIM}Fetching repos...${NC}"
  local repos_json
  repos_json=$(gh_repos "$LICENSE_CHECK_TARGET" --json nameWithOwner,licenseInfo --source --no-archived --limit "$GH_ALL") \
    || die "Failed to list repos"

  local total
  total=$(echo "$repos_json" | jq 'length')

  if [ "$total" -eq 0 ]; then
    echo -e "${GREEN}No repos found.${NC}"
    exit 0
  fi

  echo -e "Found ${BOLD}${total}${NC} repos"
  echo ""

  # Categorize repos
  local with_license=0 without_license=0
  local -a missing_nwos=()

  printf "  ${BOLD}%-45s %s${NC}\n" "Repository" "License"
  printf "  %-45s %s\n" "─────────────────────────────────────────────" "──────────────────"

  echo "$repos_json" | jq -c '.[]' | while IFS= read -r repo; do
    local nwo license_name
    nwo=$(echo "$repo" | jq -r '.nameWithOwner')
    license_name=$(echo "$repo" | jq -r '.licenseInfo.name // empty')

    if [ -n "$license_name" ]; then
      printf "  %-45s ${GREEN}%s${NC}\n" "$nwo" "$license_name"
    else
      printf "  %-45s ${RED}%s${NC}\n" "$nwo" "NONE"
    fi
  done

  # Get counts and missing list outside subshell
  with_license=$(echo "$repos_json" | jq '[.[] | select(.licenseInfo.name != null and .licenseInfo.name != "")] | length')
  without_license=$(echo "$repos_json" | jq '[.[] | select(.licenseInfo.name == null or .licenseInfo.name == "")] | length')

  echo ""
  echo -e "${BOLD}Summary:${NC} ${GREEN}${with_license} with license${NC}, ${RED}${without_license} missing${NC}"
  echo ""

  # If not adding, stop here
  if ! $LICENSE_CHECK_ADD; then
    exit 0
  fi

  if [ "$without_license" -eq 0 ]; then
    echo -e "${GREEN}All repos have licenses. Nothing to add.${NC}"
    exit 0
  fi

  # Fetch license template
  echo -e "${DIM}Fetching license template '${LICENSE_CHECK_TEMPLATE}'...${NC}"
  local license_body
  license_body=$(gh api "licenses/${LICENSE_CHECK_TEMPLATE}" --jq '.body' 2>/dev/null) \
    || die "Failed to fetch license template '${LICENSE_CHECK_TEMPLATE}'. Use a valid SPDX ID (e.g., MIT, Apache-2.0, GPL-3.0)."

  if [ -z "$license_body" ]; then
    die "License template '${LICENSE_CHECK_TEMPLATE}' returned empty body."
  fi

  # GitHub sends the template with its placeholders: fill them, or refuse. What
  # is between brackets in the instructions at the end of some texts stays.
  local holder
  holder=$(gh api "users/${LICENSE_CHECK_TARGET}" --jq '.name // .login' 2>/dev/null) || holder=""
  license_body=$(jq -rn --arg body "$license_body" --arg year "$(date +%Y)" \
    --arg holder "${holder:-$LICENSE_CHECK_TARGET}" '
    $body | split("[year]") | join($year) | split("[fullname]") | join($holder)')
  case "$license_body" in
    *"[email]"*|*"[login]"*|*"[description]"*)
      die "License template '${LICENSE_CHECK_TEMPLATE}' needs details this command does not have: add it from GitHub." ;;
  esac

  # Get list of repos missing licenses
  local missing_repos
  missing_repos=$(echo "$repos_json" | jq -r '.[] | select(.licenseInfo.name == null or .licenseInfo.name == "") | .nameWithOwner')

  echo -e "${YELLOW}Will add '${LICENSE_CHECK_TEMPLATE}' license to ${without_license} repos:${NC}"
  echo "$missing_repos" | while IFS= read -r nwo; do
    echo -e "  ${DIM}•${NC} ${nwo}"
  done
  echo ""

  if $DRY_RUN; then
    echo -e "${YELLOW}DRY RUN — no licenses were added.${NC}"
    exit 0
  fi

  if ! confirm "Add '${LICENSE_CHECK_TEMPLATE}' license to ${without_license} repos?"; then
    echo "Cancelled."
    exit 0
  fi

  local encoded_body
  local success=0 fail=0
  while IFS= read -r nwo; do
    [ -z "$nwo" ] && continue
    encoded_body=$(jq -jn --arg body "$license_body" --arg nwo "$nwo" '
      $body | split("[projecturl]") | join("https://github.com/" + $nwo)
      | split("[project]") | join($nwo | split("/")[1])' | base64 | tr -d '\n')
    if gh api -X PUT "repos/${nwo}/contents/LICENSE" \
      -f message="Add ${LICENSE_CHECK_TEMPLATE} license" \
      -f content="$encoded_body" &>/dev/null; then
      success=$((success + 1))
      echo -e "  ${GREEN}ADDED${NC}   ${nwo}"
    else
      fail=$((fail + 1))
      echo -e "  ${RED}FAILED${NC}  ${nwo}"
    fi
  done <<< "$missing_repos"

  echo ""
  echo -e "${GREEN}Done!${NC} Added: ${BOLD}${success}${NC}, Failed: ${BOLD}${fail}${NC}"
}

# =============================================================================
# COMMAND: dependabot-enable
# =============================================================================

# ── Defaults ─────────────────────────────────────────────────────────────────
DEPENDABOT_TARGET=""
DEPENDABOT_TARGET_TYPE=""
DEPENDABOT_ECOSYSTEMS=""
DEPENDABOT_SCHEDULE="weekly"

cmd_dependabot_enable_usage() {
  cat <<EOF
${BOLD}github-helpers dependabot-enable${NC} ${DIM}v${VERSION}${NC} — Enable Dependabot on repos

${BOLD}USAGE${NC}
  github-helpers dependabot-enable [options]

${BOLD}OPTIONS${NC}
  --user NAME             Target user (default: authenticated user)
  --org NAME              Target organization
  --ecosystems LIST       Comma-separated: npm,pip,docker,github-actions,
                          bundler,cargo,composer,gomod,maven,nuget
                          (default: auto-detect from repo languages)
  --schedule FREQ         Update frequency: daily, weekly, monthly
                          (default: weekly)
  --dry-run               Preview changes without applying
  -y, --yes               Skip confirmation prompt
  -v, --verbose           Show detailed output
  -h, --help              Show this help

${BOLD}EXAMPLES${NC}
  github-helpers dependabot-enable --dry-run
  github-helpers dependabot-enable --ecosystems npm,github-actions --schedule daily
  github-helpers dependabot-enable --org my-company --dry-run
EOF
  exit 0
}

cmd_dependabot_enable_parse_args() {
  while [ $# -gt 0 ]; do
    case "$1" in
      --user)        need_arg "--user" "${2:-}"; DEPENDABOT_TARGET="$2"; DEPENDABOT_TARGET_TYPE="user"; shift 2 ;;
      --org)         need_arg "--org" "${2:-}"; DEPENDABOT_TARGET="$2"; DEPENDABOT_TARGET_TYPE="org"; shift 2 ;;
      --ecosystems)  need_arg "--ecosystems" "${2:-}"; DEPENDABOT_ECOSYSTEMS="$2"; shift 2 ;;
      --schedule)    need_arg "--schedule" "${2:-}"; DEPENDABOT_SCHEDULE="$2"; shift 2 ;;
      --dry-run)     DRY_RUN=true; shift ;;
      -y|--yes)      AUTO_YES=true; shift ;;
      -v|--verbose)  VERBOSE=true; shift ;;
      -h|--help)     cmd_dependabot_enable_usage ;;
      *) die "dependabot-enable: unknown option: $1" ;;
    esac
  done

  case "$DEPENDABOT_SCHEDULE" in
    daily|weekly|monthly) ;;
    *) die "dependabot-enable: --schedule must be daily, weekly, or monthly (got: ${DEPENDABOT_SCHEDULE})" ;;
  esac
}

cmd_dependabot_enable_detect_ecosystem() {
  local language="$1"
  case "$language" in
    JavaScript|TypeScript|CoffeeScript) echo "npm" ;;
    Python)          echo "pip" ;;
    Ruby)            echo "bundler" ;;
    Go)              echo "gomod" ;;
    Rust)            echo "cargo" ;;
    Java|Kotlin|Scala) echo "maven" ;;
    PHP)             echo "composer" ;;
    C#|F#|"Visual Basic .NET") echo "nuget" ;;
    Dockerfile)      echo "docker" ;;
    Elixir)          echo "mix" ;;
    Swift)           echo "swift" ;;
    *)               echo "" ;;
  esac
}

cmd_dependabot_enable_build_config() {
  local schedule="$1"
  shift
  local ecosystems=("$@")

  local config="version: 2\nupdates:"
  for eco in "${ecosystems[@]}"; do
    local directory="/"
    config="${config}\n  - package-ecosystem: \"${eco}\""
    config="${config}\n    directory: \"${directory}\""
    config="${config}\n    schedule:"
    config="${config}\n      interval: \"${schedule}\""
  done

  echo -e "$config"
}

cmd_dependabot_enable_main() {
  cmd_dependabot_enable_parse_args "$@"
  preflight_check

  if [ -z "$DEPENDABOT_TARGET" ]; then
    DEPENDABOT_TARGET=$(get_username)
    DEPENDABOT_TARGET_TYPE="user"
  fi

  echo -e "${BOLD}${CYAN}Dependabot Enable${NC} ${DIM}v${VERSION}${NC}"
  echo -e "${DIM}─────────────────────────────────────────────${NC}"
  echo -e "  Target:   ${BOLD}${DEPENDABOT_TARGET}${NC}"
  echo -e "  Schedule: ${BOLD}${DEPENDABOT_SCHEDULE}${NC}"
  if [ -n "$DEPENDABOT_ECOSYSTEMS" ]; then
    echo -e "  Ecosystems: ${BOLD}${DEPENDABOT_ECOSYSTEMS}${NC}"
  else
    echo -e "  Ecosystems: ${BOLD}auto-detect${NC}"
  fi
  if $DRY_RUN; then
    echo -e "  Mode:     ${YELLOW}DRY RUN${NC}"
  fi
  echo ""

  echo -e "${DIM}Fetching repos...${NC}"
  local repos_json
  repos_json=$(gh_repos "$DEPENDABOT_TARGET" --json nameWithOwner,primaryLanguage --source --no-archived --limit "$GH_ALL") \
    || die "Failed to list repos"

  local total
  total=$(echo "$repos_json" | jq 'length')

  if [ "$total" -eq 0 ]; then
    echo -e "${GREEN}No repos found.${NC}"
    exit 0
  fi

  echo -e "Found ${BOLD}${total}${NC} repos"
  echo ""

  # Check each repo for existing dependabot config
  skip_init
  local list_file
  list_file=$(tmp_new)
  local to_enable=0 already=0 skipped=0
  local -a enable_repos=()
  local -a enable_ecosystems=()

  while IFS= read -r repo; do
    local nwo lang
    nwo=$(echo "$repo" | jq -r '.nameWithOwner')
    lang=$(echo "$repo" | jq -r '.primaryLanguage.name // empty')

    # Check if a configuration already exists, under either name
    local config_rc config
    for config in dependabot.yml dependabot.yaml; do
      config_rc=0
      gh_exists "$nwo" "repos/${nwo}/contents/.github/${config}" </dev/null || config_rc=$?
      [ "$config_rc" -eq 1 ] || break
    done
    if [ "$config_rc" -eq 0 ]; then
      already=$((already + 1))
      $VERBOSE && echo -e "  ${DIM}SKIP${NC}  ${nwo} ${DIM}(already has ${config})${NC}"
      continue
    fi
    [ "$config_rc" -eq 1 ] || continue

    # Determine ecosystems
    local -a repo_ecosystems=()
    if [ -n "$DEPENDABOT_ECOSYSTEMS" ]; then
      IFS=',' read -ra repo_ecosystems <<< "$DEPENDABOT_ECOSYSTEMS"
    else
      # Auto-detect from language
      if [ -n "$lang" ]; then
        local detected
        detected=$(cmd_dependabot_enable_detect_ecosystem "$lang")
        if [ -n "$detected" ]; then
          repo_ecosystems+=("$detected")
        fi
      fi
      # Always include github-actions
      repo_ecosystems+=("github-actions")
    fi

    if [ ${#repo_ecosystems[@]} -eq 0 ]; then
      skipped=$((skipped + 1))
      $VERBOSE && echo -e "  ${DIM}SKIP${NC}  ${nwo} ${DIM}(no ecosystem detected)${NC}"
      continue
    fi

    local eco_list
    eco_list=$(IFS=','; echo "${repo_ecosystems[*]}")

    to_enable=$((to_enable + 1))
    echo -e "  ${YELLOW}ENABLE${NC} ${nwo} ${DIM}(${eco_list})${NC}"

    # Store for later processing
    echo "${nwo}|${eco_list}" >> "$list_file"
  done < <(echo "$repos_json" | jq -c '.[]')

  echo ""
  print_skips

  if [ ! -s "$list_file" ]; then
    echo -e "${GREEN}Nothing to enable: ${already} repos already have Dependabot configured.${NC}"
    exit 0
  fi

  local enable_count
  enable_count=$(wc -l < "$list_file" | tr -d ' ')

  if $DRY_RUN; then
    echo -e "${YELLOW}DRY RUN — no dependabot.yml files were created.${NC}"
    exit 0
  fi

  if ! confirm "Enable Dependabot on ${enable_count} repos?"; then
    echo "Cancelled."
    exit 0
  fi

  echo ""
  local success=0 fail=0
  while IFS='|' read -r nwo eco_list; do
    [ -z "$nwo" ] && continue

    IFS=',' read -ra ecosystems <<< "$eco_list"
    local config_content
    config_content=$(cmd_dependabot_enable_build_config "$DEPENDABOT_SCHEDULE" "${ecosystems[@]}")

    local encoded_content
    encoded_content=$(echo -e "$config_content" | base64 | tr -d '\n')

    if gh api -X PUT "repos/${nwo}/contents/.github/dependabot.yml" \
      -f message="Enable Dependabot updates" \
      -f content="$encoded_content" &>/dev/null; then
      success=$((success + 1))
      echo -e "  ${GREEN}CREATED${NC}  ${nwo}"
    else
      fail=$((fail + 1))
      echo -e "  ${RED}FAILED${NC}   ${nwo}"
    fi
  done < "$list_file"

  echo ""
  echo -e "${GREEN}Done!${NC} Created: ${BOLD}${success}${NC}, Failed: ${BOLD}${fail}${NC}"
}

# =============================================================================
# COMMAND: mirror
# =============================================================================

# ── Defaults ─────────────────────────────────────────────────────────────────
MIRROR_REPO=""
MIRROR_TARGET=""
MIRROR_TARGET_TYPE=""
MIRROR_URL_TEMPLATE=""
MIRROR_DIR="/tmp/gh-mirror"

cmd_mirror_usage() {
  cat <<EOF
${BOLD}github-helpers mirror${NC} ${DIM}v${VERSION}${NC} — Mirror repos to another remote

${BOLD}USAGE${NC}
  github-helpers mirror --target URL_TEMPLATE [options]

${BOLD}OPTIONS${NC}
  --repo OWNER/REPO       Single source repo
  --user NAME             All repos from user (default: authenticated user)
  --org NAME              All repos from organization
  --target URL_TEMPLATE   Target URL with {name} placeholder
                          (e.g., git@gitlab.com:myorg/{name}.git)
  --dir PATH              Where the temporary bare clones go; what it already
                          holds is left alone (default: /tmp/gh-mirror)
  --dry-run               Preview changes without applying
  -y, --yes               Skip confirmation prompt
  -v, --verbose           Show detailed output
  -h, --help              Show this help

${BOLD}EXAMPLES${NC}
  # Mirror a single repo to GitLab
  github-helpers mirror --repo myuser/myrepo --target "git@gitlab.com:myorg/{name}.git"

  # Mirror all user repos (dry-run)
  github-helpers mirror --target "git@gitlab.com:myorg/{name}.git" --dry-run

  # Mirror an org's repos
  github-helpers mirror --org my-company --target "git@gitlab.com:backup/{name}.git" -y

${BOLD}NOTE${NC}
  Exits 2 if any repo could not be mirrored.
EOF
  exit 0
}

cmd_mirror_parse_args() {
  while [ $# -gt 0 ]; do
    case "$1" in
      --repo)      need_arg "--repo" "${2:-}"; MIRROR_REPO="$2"; shift 2 ;;
      --user)      need_arg "--user" "${2:-}"; MIRROR_TARGET="$2"; MIRROR_TARGET_TYPE="user"; shift 2 ;;
      --org)       need_arg "--org" "${2:-}"; MIRROR_TARGET="$2"; MIRROR_TARGET_TYPE="org"; shift 2 ;;
      --target)    need_arg "--target" "${2:-}"; MIRROR_URL_TEMPLATE="$2"; shift 2 ;;
      --dir)       need_arg "--dir" "${2:-}"; MIRROR_DIR="$2"; shift 2 ;;
      --dry-run)   DRY_RUN=true; shift ;;
      -y|--yes)    AUTO_YES=true; shift ;;
      -v|--verbose) VERBOSE=true; shift ;;
      -h|--help)   cmd_mirror_usage ;;
      *) die "mirror: unknown option: $1" ;;
    esac
  done

  if [ -z "$MIRROR_URL_TEMPLATE" ]; then
    die "mirror: --target URL_TEMPLATE is required"
  fi

  if [[ "$MIRROR_URL_TEMPLATE" != *"{name}"* ]]; then
    die "mirror: --target must contain {name} placeholder (e.g., git@gitlab.com:myorg/{name}.git)"
  fi
}

cmd_mirror_main() {
  cmd_mirror_parse_args "$@"
  preflight_check

  if ! command -v git &>/dev/null; then
    die "git is required for mirror"
  fi

  echo -e "${BOLD}${CYAN}Mirror Repos${NC} ${DIM}v${VERSION}${NC}"
  echo -e "${DIM}─────────────────────────────────────────────${NC}"
  # A token in the URL stays off the screen.
  local shown_template
  shown_template=$(redact_url "$MIRROR_URL_TEMPLATE")
  echo -e "  Target template: ${BOLD}${shown_template}${NC}"
  echo -e "  Clone dir:       ${BOLD}${MIRROR_DIR}${NC}"
  if $DRY_RUN; then
    echo -e "  Mode:            ${YELLOW}DRY RUN${NC}"
  fi
  echo ""

  # Build repo list
  local repo_list_json
  if [ -n "$MIRROR_REPO" ]; then
    repo_list_json=$(gh api "repos/${MIRROR_REPO}" --jq '[{nameWithOwner: .full_name, name: .name, clone_url: .clone_url, ssh_url: .ssh_url}]' 2>/dev/null) \
      || die "Failed to fetch repo: ${MIRROR_REPO}"
  else
    if [ -z "$MIRROR_TARGET" ]; then
      MIRROR_TARGET=$(get_username)
      MIRROR_TARGET_TYPE="user"
    fi
    echo -e "  Source: ${BOLD}${MIRROR_TARGET}${NC}"
    echo ""
    echo -e "${DIM}Fetching repos...${NC}"
    repo_list_json=$(gh_repos "$MIRROR_TARGET" --json nameWithOwner,name,url --source --no-archived --limit "$GH_ALL") \
      || die "Failed to list repos"
  fi

  local total
  total=$(echo "$repo_list_json" | jq 'length')

  if [ "$total" -eq 0 ]; then
    echo -e "${GREEN}No repos found.${NC}"
    exit 0
  fi

  echo -e "Found ${BOLD}${total}${NC} repos to mirror"
  echo ""

  echo -e "${BOLD}Repos:${NC}"
  echo "$repo_list_json" | jq -r '.[] | .nameWithOwner' | while IFS= read -r nwo; do
    local repo_name="${nwo#*/}"
    echo -e "  ${DIM}•${NC} ${nwo} → ${DIM}${shown_template//\{name\}/$repo_name}${NC}"
  done
  echo ""

  if $DRY_RUN; then
    echo -e "${YELLOW}DRY RUN — no repos were mirrored.${NC}"
    exit 0
  fi

  if ! confirm "Mirror ${total} repos?"; then
    echo "Cancelled."
    exit 0
  fi

  local success=0 fail=0
  while IFS=$'\t' read -r nwo repo_name; do
    [ -z "$nwo" ] && continue

    local target_url="${MIRROR_URL_TEMPLATE//\{name\}/$repo_name}"
    local shown_url="${shown_template//\{name\}/$repo_name}"

    echo -e "  ${BOLD}${nwo}${NC}"

    # Clone bare
    $VERBOSE && echo -e "    ${DIM}Cloning bare...${NC}"
    part_new "${MIRROR_DIR}/${repo_name}.git" || die "mirror: cannot write in ${MIRROR_DIR}"
    if ! git_mirror_clone "$nwo" "${PART_DIR}/repo.git" 2>/dev/null; then
      part_drop
      fail=$((fail + 1))
      echo -e "    ${RED}FAILED${NC} (clone)"
      continue
    fi

    # Push mirror
    $VERBOSE && echo -e "    ${DIM}Pushing to ${shown_url}...${NC}"
    if git -C "${PART_DIR}/repo.git" push --mirror "$target_url" 2>/dev/null; then
      success=$((success + 1))
      echo -e "    ${GREEN}MIRRORED${NC} → ${shown_url}"
    else
      fail=$((fail + 1))
      echo -e "    ${RED}FAILED${NC} (push to ${shown_url})"
    fi

    part_drop
  done < <(echo "$repo_list_json" | jq -r '.[] | "\(.nameWithOwner)\t\(.name)"')

  echo ""
  echo -e "${GREEN}Done!${NC} Mirrored: ${BOLD}${success}${NC}, Failed: ${BOLD}${fail}${NC}"
  [ "$fail" -eq 0 ] || exit 2
}

# =============================================================================
# COMMAND: release-cleanup
# =============================================================================

# ── Defaults ─────────────────────────────────────────────────────────────────
RELEASE_CLEANUP_REPO=""
RELEASE_CLEANUP_TARGET=""
RELEASE_CLEANUP_TARGET_TYPE=""
RELEASE_CLEANUP_KEEP=5
RELEASE_CLEANUP_PRE_ONLY=false

cmd_release_cleanup_usage() {
  cat <<EOF
${BOLD}github-helpers release-cleanup${NC} ${DIM}v${VERSION}${NC} — Delete old releases

${BOLD}USAGE${NC}
  github-helpers release-cleanup [options]

${BOLD}OPTIONS${NC}
  --repo OWNER/REPO       Single repo (required if no --user/--org)
  --user NAME             All repos from user
  --org NAME              All repos from organization
  --keep N                Number of releases to keep (default: 5)
  --pre-only              Only delete pre-releases
  --dry-run               Preview deletions without applying
  -y, --yes               Skip confirmation prompt
  -v, --verbose           Show detailed output
  -h, --help              Show this help

${BOLD}EXAMPLES${NC}
  github-helpers release-cleanup --repo myuser/myrepo --keep 3 --dry-run
  github-helpers release-cleanup --repo myuser/myrepo --pre-only --keep 0
  github-helpers release-cleanup --org my-company --keep 10 --dry-run
  github-helpers release-cleanup --repo myuser/myrepo --keep 5 -y
EOF
  exit 0
}

cmd_release_cleanup_parse_args() {
  while [ $# -gt 0 ]; do
    case "$1" in
      --repo)       need_arg "--repo" "${2:-}"; RELEASE_CLEANUP_REPO="$2"; shift 2 ;;
      --user)       need_arg "--user" "${2:-}"; RELEASE_CLEANUP_TARGET="$2"; RELEASE_CLEANUP_TARGET_TYPE="user"; shift 2 ;;
      --org)        need_arg "--org" "${2:-}"; RELEASE_CLEANUP_TARGET="$2"; RELEASE_CLEANUP_TARGET_TYPE="org"; shift 2 ;;
      --keep)       need_arg "--keep" "${2:-}"; RELEASE_CLEANUP_KEEP="$2"; shift 2 ;;
      --pre-only)   RELEASE_CLEANUP_PRE_ONLY=true; shift ;;
      --dry-run)    DRY_RUN=true; shift ;;
      -y|--yes)     AUTO_YES=true; shift ;;
      -v|--verbose) VERBOSE=true; shift ;;
      -h|--help)    cmd_release_cleanup_usage ;;
      *) die "release-cleanup: unknown option: $1" ;;
    esac
  done

  if [ -z "$RELEASE_CLEANUP_REPO" ] && [ -z "$RELEASE_CLEANUP_TARGET" ]; then
    die "release-cleanup: --repo, --user, or --org is required"
  fi

  if ! [[ "$RELEASE_CLEANUP_KEEP" =~ ^[0-9]+$ ]]; then
    die "release-cleanup: --keep must be a non-negative number"
  fi
}

# cmd_release_cleanup_collect <nwo> <out> — appends the releases to delete,
# "nwo<TAB>id<TAB>tag<TAB>pre-release<TAB>date". What is deleted is this list
# and nothing else: a release published while the prompt waits is not in it.
cmd_release_cleanup_collect() {
  local nwo="$1" out="$2" json rows
  $VERBOSE && echo -e "  ${DIM}Fetching releases for ${nwo}...${NC}"
  json=$(gh_paginate "$nwo" "repos/${nwo}/releases?per_page=100" </dev/null) || return 0
  rows=$(printf '%s' "$json" | jq -r --arg nwo "$nwo" \
    --argjson keep "$RELEASE_CLEANUP_KEEP" --argjson pre "$RELEASE_CLEANUP_PRE_ONLY" '
    map(select(($pre | not) or .prerelease == true))
    | sort_by(.created_at) | reverse | .[$keep:][]
    | [$nwo, (.id | tostring), .tag_name, (.prerelease | tostring), .created_at[:10]] | @tsv')
  if [ -z "$rows" ]; then
    $VERBOSE && echo -e "  ${DIM}${nwo}: nothing to delete${NC}"
    return 0
  fi
  printf '%s\n' "$rows" >> "$out"
}

cmd_release_cleanup_main() {
  cmd_release_cleanup_parse_args "$@"
  preflight_check

  echo -e "${BOLD}${CYAN}Release Cleanup${NC} ${DIM}v${VERSION}${NC}"
  echo -e "${DIM}─────────────────────────────────────────────${NC}"
  echo -e "  Keep:     ${BOLD}${RELEASE_CLEANUP_KEEP}${NC} latest releases"
  if $RELEASE_CLEANUP_PRE_ONLY; then
    echo -e "  Filter:   ${BOLD}pre-releases only${NC}"
  fi
  if $DRY_RUN; then
    echo -e "  Mode:     ${YELLOW}DRY RUN${NC}"
  fi
  echo ""

  # Build repo list
  local repo_nwos
  if [ -n "$RELEASE_CLEANUP_REPO" ]; then
    repo_nwos="$RELEASE_CLEANUP_REPO"
  else
    if [ -z "$RELEASE_CLEANUP_TARGET" ]; then
      RELEASE_CLEANUP_TARGET=$(get_username)
      RELEASE_CLEANUP_TARGET_TYPE="user"
    fi
    echo -e "  Target: ${BOLD}${RELEASE_CLEANUP_TARGET}${NC}"
    echo ""
    echo -e "${DIM}Fetching repos...${NC}"
    repo_nwos=$(gh_repos "$RELEASE_CLEANUP_TARGET" --json nameWithOwner --source --no-archived --limit "$GH_ALL" \
      | jq -r '.[].nameWithOwner') || die "Failed to list repos"
  fi
  echo ""

  skip_init
  local list_file nwo
  list_file=$(tmp_new)
  while IFS= read -r nwo; do
    [ -z "$nwo" ] && continue
    cmd_release_cleanup_collect "$nwo" "$list_file"
  done <<< "$repo_nwos"

  print_skips
  local total repo_count
  total=$(count_lines "$list_file")
  if [ "$total" -eq 0 ]; then
    echo -e "${GREEN}No releases to clean up.${NC}"
    exit 0
  fi

  repo_count=$(cut -f1 "$list_file" | sort -u | wc -l | tr -d ' ')
  echo -e "${YELLOW}Found ${total} releases to delete across ${repo_count} repos${NC}"
  echo ""

  local id tag pre created cur="" verb="${DIM}•${NC}" pre_label
  $DRY_RUN && verb="${YELLOW}WOULD DELETE${NC}"
  while IFS=$'\t' read -r nwo id tag pre created; do
    if [ "$nwo" != "$cur" ]; then
      echo -e "  ${BOLD}${nwo}${NC}"
      cur="$nwo"
    fi
    pre_label=""
    [ "$pre" = "true" ] && pre_label=" ${YELLOW}(pre-release)${NC}"
    echo -e "    ${verb} ${tag} ${DIM}(${created})${NC}${pre_label}"
  done < "$list_file"
  echo ""

  if $DRY_RUN; then
    echo -e "${YELLOW}DRY RUN — no releases were deleted.${NC}"
    exit 0
  fi
  if ! confirm "Delete ${total} releases?"; then
    echo "Cancelled."
    exit 0
  fi
  echo ""

  local deleted=0 fail=0
  while IFS=$'\t' read -r nwo id tag pre created; do
    if gh api -X DELETE "repos/${nwo}/releases/${id}" &>/dev/null </dev/null; then
      deleted=$((deleted + 1))
      echo -e "  ${GREEN}DELETED${NC}  ${nwo} ${tag} ${DIM}(${created})${NC}"
    else
      fail=$((fail + 1))
      echo -e "  ${RED}FAILED${NC}   ${nwo} ${tag}"
    fi
  done < "$list_file"

  echo ""
  echo -e "${GREEN}Done!${NC} Deleted: ${BOLD}${deleted}${NC}, Failed: ${BOLD}${fail}${NC}"
}

# =============================================================================
# COMMAND: vulnerability-check
# =============================================================================

# ── Defaults ─────────────────────────────────────────────────────────────────
VULN_CHECK_TARGET=""
VULN_CHECK_TARGET_TYPE=""
VULN_CHECK_REPO=""
VULN_CHECK_SEVERITY=""
VULN_CHECK_LIMIT="$GH_ALL"

cmd_vulnerability_check_usage() {
  cat <<EOF
${BOLD}github-helpers vulnerability-check${NC} ${DIM}v${VERSION}${NC} — Audit Dependabot vulnerability alerts

${BOLD}USAGE${NC}
  github-helpers vulnerability-check [options]

${BOLD}OPTIONS${NC}
  --repo OWNER/REPO       Single repo
  --user NAME             Target user (default: authenticated user)
  --org NAME              Target organization
  --severity LEVEL        Filter: critical, high, medium, low
  --limit N               Max repos to scan (default: all)
  -v, --verbose           Show individual alert details
  -h, --help              Show this help

${BOLD}EXAMPLES${NC}
  github-helpers vulnerability-check
  github-helpers vulnerability-check --org my-company --severity critical
  github-helpers vulnerability-check --repo myuser/myrepo -v
EOF
  exit 0
}

cmd_vulnerability_check_parse_args() {
  while [ $# -gt 0 ]; do
    case "$1" in
      --repo)      need_arg "--repo" "${2:-}"; VULN_CHECK_REPO="$2"; shift 2 ;;
      --user)      need_arg "--user" "${2:-}"; VULN_CHECK_TARGET="$2"; VULN_CHECK_TARGET_TYPE="user"; shift 2 ;;
      --org)       need_arg "--org" "${2:-}"; VULN_CHECK_TARGET="$2"; VULN_CHECK_TARGET_TYPE="org"; shift 2 ;;
      --severity)  need_arg "--severity" "${2:-}"; VULN_CHECK_SEVERITY="$2"; shift 2 ;;
      --limit)     need_arg "--limit" "${2:-}"; VULN_CHECK_LIMIT="$2"; shift 2 ;;
      -v|--verbose) VERBOSE=true; shift ;;
      -h|--help)   cmd_vulnerability_check_usage ;;
      *) die "vulnerability-check: unknown option: $1" ;;
    esac
  done
}

cmd_vulnerability_check_main() {
  cmd_vulnerability_check_parse_args "$@"
  preflight_check

  echo -e "${BOLD}${CYAN}Vulnerability Check${NC} ${DIM}v${VERSION}${NC}"
  echo -e "${DIM}─────────────────────────────────────────────${NC}"

  local repo_list
  if [ -n "$VULN_CHECK_REPO" ]; then
    repo_list="$VULN_CHECK_REPO"
    echo -e "  Repo: ${BOLD}${VULN_CHECK_REPO}${NC}"
  else
    if [ -z "$VULN_CHECK_TARGET" ]; then
      VULN_CHECK_TARGET=$(get_username)
      VULN_CHECK_TARGET_TYPE="user"
    fi
    echo -e "  Target: ${BOLD}${VULN_CHECK_TARGET}${NC}"
    [ -n "$VULN_CHECK_SEVERITY" ] && echo -e "  Severity: ${BOLD}${VULN_CHECK_SEVERITY}${NC}"
    echo ""
    echo -e "${DIM}Fetching repos...${NC}"
    repo_list=$(gh_repos "$VULN_CHECK_TARGET" --json nameWithOwner --source --no-archived --limit "${VULN_CHECK_LIMIT:-$GH_ALL}" \
      | jq -r '.[].nameWithOwner') || die "Failed to list repos"
  fi
  echo ""

  skip_init
  local total_repos=0 repos_with_vulns=0
  local total_critical=0 total_high=0 total_medium=0 total_low=0

  while IFS= read -r nwo; do
    [ -z "$nwo" ] && continue
    total_repos=$((total_repos + 1))

    local query="state=open&per_page=100"
    [ -n "$VULN_CHECK_SEVERITY" ] && query="${query}&severity=${VULN_CHECK_SEVERITY}"

    local alerts_json
    alerts_json=$(gh_paginate "$nwo" "repos/${nwo}/dependabot/alerts?${query}" </dev/null) || continue

    local alert_count
    alert_count=$(echo "$alerts_json" | jq 'if type == "array" then length else 0 end')

    if [ "$alert_count" -eq 0 ]; then
      $VERBOSE && echo -e "  ${GREEN}✓${NC} ${nwo}"
      continue
    fi

    repos_with_vulns=$((repos_with_vulns + 1))

    local critical high medium low
    critical=$(echo "$alerts_json" | jq '[.[] | select(.security_vulnerability.severity == "critical")] | length')
    high=$(echo "$alerts_json" | jq '[.[] | select(.security_vulnerability.severity == "high")] | length')
    medium=$(echo "$alerts_json" | jq '[.[] | select(.security_vulnerability.severity == "medium")] | length')
    low=$(echo "$alerts_json" | jq '[.[] | select(.security_vulnerability.severity == "low")] | length')

    total_critical=$((total_critical + critical))
    total_high=$((total_high + high))
    total_medium=$((total_medium + medium))
    total_low=$((total_low + low))

    local severity_str=""
    [ "$critical" -gt 0 ] && severity_str+="${RED}${critical} critical${NC} "
    [ "$high" -gt 0 ] && severity_str+="${YELLOW}${high} high${NC} "
    [ "$medium" -gt 0 ] && severity_str+="${CYAN}${medium} medium${NC} "
    [ "$low" -gt 0 ] && severity_str+="${DIM}${low} low${NC} "

    echo -e "  ${YELLOW}!${NC} ${BOLD}${nwo}${NC} — ${severity_str}"

    if $VERBOSE; then
      echo "$alerts_json" | jq -r '.[] | "\(.security_vulnerability.severity)\t\(.security_advisory.summary // .security_vulnerability.package.name)"' | \
        while IFS=$'\t' read -r sev summary; do
          case "$sev" in
            critical) echo -e "      ${RED}●${NC} ${summary}" ;;
            high)     echo -e "      ${YELLOW}●${NC} ${summary}" ;;
            medium)   echo -e "      ${CYAN}●${NC} ${summary}" ;;
            *)        echo -e "      ${DIM}●${NC} ${summary}" ;;
          esac
        done
    fi
  done <<< "$repo_list"

  echo ""
  echo -e "${DIM}─────────────────────────────────────────────${NC}"
  echo -e "${BOLD}Summary:${NC}"
  echo -e "  Repos scanned:      ${BOLD}${total_repos}${NC}"
  echo -e "  Repos with alerts:  ${BOLD}${repos_with_vulns}${NC}"
  if [ $((total_critical + total_high + total_medium + total_low)) -gt 0 ]; then
    echo -e "  Critical:           ${RED}${total_critical}${NC}"
    echo -e "  High:               ${YELLOW}${total_high}${NC}"
    echo -e "  Medium:             ${CYAN}${total_medium}${NC}"
    echo -e "  Low:                ${DIM}${total_low}${NC}"
  fi
  print_skips   # alerts disabled, no access, or an API error: not checked
  echo ""
}

# =============================================================================
# COMMAND: branch-protection
# =============================================================================

# ── Defaults ─────────────────────────────────────────────────────────────────
BRANCH_PROT_TARGET=""
BRANCH_PROT_TARGET_TYPE=""
BRANCH_PROT_REPO=""
BRANCH_PROT_ENFORCE=false
BRANCH_PROT_REVIEWS=1
BRANCH_PROT_STATUS_CHECKS=false
BRANCH_PROT_NO_FORCE_PUSH=true

cmd_branch_protection_usage() {
  cat <<EOF
${BOLD}github-helpers branch-protection${NC} ${DIM}v${VERSION}${NC} — Audit or enforce branch protection rules

${BOLD}USAGE${NC}
  github-helpers branch-protection [options]

${BOLD}OPTIONS${NC}
  --repo OWNER/REPO       Single repo
  --user NAME             Target user (default: authenticated user)
  --org NAME              Target organization
  --enforce               Apply protection rules (default: audit only)
  --require-reviews N     Required approving reviews (default: 1)
  --require-status-checks Require status checks to pass
  --allow-force-push      Allow force push (default: disallow)
  --dry-run               Preview enforcement changes
  -y, --yes               Skip confirmation prompt
  -v, --verbose           Show detailed protection info
  -h, --help              Show this help

${BOLD}EXAMPLES${NC}
  github-helpers branch-protection
  github-helpers branch-protection --org my-company
  github-helpers branch-protection --enforce --require-reviews 2 --dry-run
  github-helpers branch-protection --repo myuser/myrepo --enforce -y
EOF
  exit 0
}

cmd_branch_protection_parse_args() {
  while [ $# -gt 0 ]; do
    case "$1" in
      --repo)                   need_arg "--repo" "${2:-}"; BRANCH_PROT_REPO="$2"; shift 2 ;;
      --user)                   need_arg "--user" "${2:-}"; BRANCH_PROT_TARGET="$2"; BRANCH_PROT_TARGET_TYPE="user"; shift 2 ;;
      --org)                    need_arg "--org" "${2:-}"; BRANCH_PROT_TARGET="$2"; BRANCH_PROT_TARGET_TYPE="org"; shift 2 ;;
      --enforce)                BRANCH_PROT_ENFORCE=true; shift ;;
      --require-reviews)        need_arg "--require-reviews" "${2:-}"; BRANCH_PROT_REVIEWS="$2"; shift 2 ;;
      --require-status-checks)  BRANCH_PROT_STATUS_CHECKS=true; shift ;;
      --allow-force-push)       BRANCH_PROT_NO_FORCE_PUSH=false; shift ;;
      --dry-run)                DRY_RUN=true; shift ;;
      -y|--yes)                 AUTO_YES=true; shift ;;
      -v|--verbose)             VERBOSE=true; shift ;;
      -h|--help)                cmd_branch_protection_usage ;;
      *) die "branch-protection: unknown option: $1" ;;
    esac
  done
}

cmd_branch_protection_main() {
  cmd_branch_protection_parse_args "$@"
  preflight_check

  echo -e "${BOLD}${CYAN}Branch Protection${NC} ${DIM}v${VERSION}${NC}"
  echo -e "${DIM}─────────────────────────────────────────────${NC}"

  local repo_list
  if [ -n "$BRANCH_PROT_REPO" ]; then
    repo_list="$BRANCH_PROT_REPO"
    echo -e "  Repo: ${BOLD}${BRANCH_PROT_REPO}${NC}"
  else
    if [ -z "$BRANCH_PROT_TARGET" ]; then
      BRANCH_PROT_TARGET=$(get_username)
      BRANCH_PROT_TARGET_TYPE="user"
    fi
    echo -e "  Target: ${BOLD}${BRANCH_PROT_TARGET}${NC}"
    echo ""
    echo -e "${DIM}Fetching repos...${NC}"
    repo_list=$(gh_repos "$BRANCH_PROT_TARGET" --json nameWithOwner --source --no-archived --limit "$GH_ALL" \
      | jq -r '.[].nameWithOwner') || die "Failed to list repos"
  fi
  if $BRANCH_PROT_ENFORCE; then
    echo -e "  Mode: ${YELLOW}ENFORCE${NC}"
    echo -e "  Reviews: ${BOLD}${BRANCH_PROT_REVIEWS}${NC}"
    $BRANCH_PROT_STATUS_CHECKS && echo -e "  Status checks: ${BOLD}required${NC}"
    $BRANCH_PROT_NO_FORCE_PUSH && echo -e "  Force push: ${BOLD}disallowed${NC}"
    if $DRY_RUN; then
      echo -e "  Run: ${YELLOW}DRY RUN${NC}"
    fi
  else
    echo -e "  Mode: ${BOLD}audit${NC}"
  fi
  echo ""

  skip_init
  local total_repos=0 protected=0 unprotected=0 tmpfile
  tmpfile=$(tmp_new)

  while IFS= read -r nwo; do
    [ -z "$nwo" ] && continue
    total_repos=$((total_repos + 1))

    # Get default branch
    local default_branch
    default_branch=$(gh api "repos/${nwo}" --jq '.default_branch' 2>/dev/null) || {
      echo -e "  ${RED}FAILED${NC}  ${nwo} ${DIM}(could not fetch repo info)${NC}"
      continue
    }

    # Check protection. Only GitHub's own "Branch not protected" means there is
    # none: anything else (outage, missing admin right, private repo on a free
    # plan) is unknown, and --enforce must not overwrite rules it cannot see.
    local prot_json prot_rc=0
    prot_json=$(gh_api_retry "repos/${nwo}/branches/${default_branch}/protection" 2>&1 </dev/null) || prot_rc=$?
    if [ "$prot_rc" -ne 0 ] && [[ "$prot_json" != *"Branch not protected"* ]]; then
      skip_note "$nwo" "protection could not be read"
      echo -e "  ${YELLOW}?${NC} ${BOLD}${nwo}${NC} — protection could not be read, left alone"
      continue
    fi
    if [ "$prot_rc" -eq 0 ]; then
      protected=$((protected + 1))
      if $VERBOSE; then
        local reviews_required force_push_allowed
        reviews_required=$(echo "$prot_json" | jq -r '.required_pull_request_reviews.required_approving_review_count // "none"')
        force_push_allowed=$(echo "$prot_json" | jq -r '.allow_force_pushes.enabled // false')
        echo -e "  ${GREEN}✓${NC} ${nwo} ${DIM}(${default_branch}: reviews=${reviews_required}, force-push=${force_push_allowed})${NC}"
      fi
    else
      unprotected=$((unprotected + 1))
      echo "${nwo}|${default_branch}" >> "$tmpfile"
      echo -e "  ${YELLOW}!${NC} ${BOLD}${nwo}${NC} — ${RED}no protection${NC} on ${default_branch}"
    fi
  done <<< "$repo_list"

  echo ""

  # Enforce mode
  if $BRANCH_PROT_ENFORCE && [ -s "$tmpfile" ]; then
    local enforce_count
    enforce_count=$(wc -l < "$tmpfile" | tr -d ' ')
    echo -e "${YELLOW}${enforce_count} repos need protection${NC}"
    echo ""

    if ! confirm "Apply branch protection to ${enforce_count} repos?"; then
      echo "Cancelled."
      exit 0
    fi
    echo ""

    while IFS='|' read -r nwo branch; do
      [ -z "$nwo" ] && continue

      if $DRY_RUN; then
        echo -e "  ${YELLOW}WOULD PROTECT${NC} ${nwo} (${branch})"
        continue
      fi

      local payload
      payload=$(jq -n \
        --argjson reviews "$BRANCH_PROT_REVIEWS" \
        --argjson status_checks "$BRANCH_PROT_STATUS_CHECKS" \
        --argjson no_force_push "$BRANCH_PROT_NO_FORCE_PUSH" \
        '{
          required_pull_request_reviews: { required_approving_review_count: $reviews, dismiss_stale_reviews: false },
          enforce_admins: true,
          required_status_checks: (if $status_checks then { strict: true, contexts: [] } else null end),
          restrictions: null,
          allow_force_pushes: (if $no_force_push then false else true end),
          allow_deletions: false
        }')

      if gh api -X PUT "repos/${nwo}/branches/${branch}/protection" --input - <<< "$payload" &>/dev/null; then
        echo -e "  ${GREEN}PROTECTED${NC} ${nwo} (${branch})"
      else
        echo -e "  ${RED}FAILED${NC}    ${nwo}"
      fi
    done < "$tmpfile"

    echo ""
  fi

  echo -e "${DIM}─────────────────────────────────────────────${NC}"
  echo -e "${BOLD}Summary:${NC}"
  echo -e "  Repos scanned:    ${BOLD}${total_repos}${NC}"
  echo -e "  Protected:        ${GREEN}${protected}${NC}"
  echo -e "  Unprotected:      ${YELLOW}${unprotected}${NC}"
  print_skips
  if $DRY_RUN && $BRANCH_PROT_ENFORCE; then
    echo ""
    echo -e "${YELLOW}DRY RUN — no changes were applied.${NC}"
  fi
  echo ""
}

# =============================================================================
# COMMAND: stale-issues
# =============================================================================

# ── Defaults ─────────────────────────────────────────────────────────────────
STALE_ISSUES_TARGET=""
STALE_ISSUES_TARGET_TYPE=""
STALE_ISSUES_REPO=""
STALE_ISSUES_DAYS=90
STALE_ISSUES_TYPE="all"
STALE_ISSUES_LABEL=""
STALE_ISSUES_CLOSE=false
STALE_ISSUES_COMMENT=""

cmd_stale_issues_usage() {
  cat <<EOF
${BOLD}github-helpers stale-issues${NC} ${DIM}v${VERSION}${NC} — Find and close stale issues and PRs

${BOLD}USAGE${NC}
  github-helpers stale-issues [options]

${BOLD}OPTIONS${NC}
  --repo OWNER/REPO       Single repo
  --user NAME             Target user (default: authenticated user)
  --org NAME              Target organization
  --days N                Days without activity (default: 90)
  --type TYPE             Filter: issue, pr, all (default: all)
  --label LABEL           Filter by label
  --close                 Close stale issues/PRs
  --comment TEXT           Comment before closing (requires --close)
  --dry-run               Preview actions without applying
  -y, --yes               Skip confirmation prompt
  -v, --verbose           Show detailed output
  -h, --help              Show this help

${BOLD}EXAMPLES${NC}
  github-helpers stale-issues --repo myuser/myrepo --days 180
  github-helpers stale-issues --org my-company --type pr --days 60
  github-helpers stale-issues --repo myuser/myrepo --close --comment "Closing as stale" --dry-run
EOF
  exit 0
}

cmd_stale_issues_parse_args() {
  while [ $# -gt 0 ]; do
    case "$1" in
      --repo)      need_arg "--repo" "${2:-}"; STALE_ISSUES_REPO="$2"; shift 2 ;;
      --user)      need_arg "--user" "${2:-}"; STALE_ISSUES_TARGET="$2"; STALE_ISSUES_TARGET_TYPE="user"; shift 2 ;;
      --org)       need_arg "--org" "${2:-}"; STALE_ISSUES_TARGET="$2"; STALE_ISSUES_TARGET_TYPE="org"; shift 2 ;;
      --days)      need_arg "--days" "${2:-}"; STALE_ISSUES_DAYS="$2"; shift 2 ;;
      --type)      need_arg "--type" "${2:-}"; STALE_ISSUES_TYPE="$2"; shift 2 ;;
      --label)     need_arg "--label" "${2:-}"; STALE_ISSUES_LABEL="$2"; shift 2 ;;
      --close)     STALE_ISSUES_CLOSE=true; shift ;;
      --comment)   need_arg "--comment" "${2:-}"; STALE_ISSUES_COMMENT="$2"; shift 2 ;;
      --dry-run)   DRY_RUN=true; shift ;;
      -y|--yes)    AUTO_YES=true; shift ;;
      -v|--verbose) VERBOSE=true; shift ;;
      -h|--help)   cmd_stale_issues_usage ;;
      *) die "stale-issues: unknown option: $1" ;;
    esac
  done
}

# cmd_stale_issues_collect <nwo> <cutoff> <out> — appends the stale items,
# "nwo<TAB>issue|pr<TAB>number<TAB>last activity<TAB>title". The label is matched
# here: given to gh, it goes through GitHub's search, which stops at 1000.
cmd_stale_issues_collect() {
  local nwo="$1" cutoff="$2" out="$3" kind json
  for kind in issue pr; do
    [ "$STALE_ISSUES_TYPE" = "all" ] || [ "$STALE_ISSUES_TYPE" = "$kind" ] || continue
    json=$(gh_list "${nwo} ${kind}s" "$kind" list --repo "$nwo" --state open \
      --json number,title,updatedAt,labels --limit "$GH_ALL" </dev/null) || continue
    printf '%s' "$json" | jq -r --arg nwo "$nwo" --arg kind "$kind" --arg cutoff "$cutoff" \
      --arg label "$STALE_ISSUES_LABEL" '
      ($label | ascii_downcase | split(",") | map(gsub("^ +| +$"; "") | select(length > 0))) as $want
      | .[] | select(.updatedAt < $cutoff)
      | select(($want - [.labels[]?.name | ascii_downcase]) == [])
      | [$nwo, $kind, (.number | tostring), .updatedAt[:10], .title] | @tsv' >> "$out"
  done
  return 0
}

cmd_stale_issues_main() {
  cmd_stale_issues_parse_args "$@"
  preflight_check

  echo -e "${BOLD}${CYAN}Stale Issues${NC} ${DIM}v${VERSION}${NC}"
  echo -e "${DIM}─────────────────────────────────────────────${NC}"
  echo -e "  Stale after: ${BOLD}${STALE_ISSUES_DAYS}${NC} days"
  echo -e "  Type:        ${BOLD}${STALE_ISSUES_TYPE}${NC}"
  if $STALE_ISSUES_CLOSE; then
    echo -e "  Action:      ${YELLOW}close${NC}"
  else
    echo -e "  Action:      ${BOLD}list only${NC}"
  fi
  if $DRY_RUN; then
    echo -e "  Mode:        ${YELLOW}DRY RUN${NC}"
  fi
  echo ""

  local cutoff
  cutoff=$(cutoff_date "$STALE_ISSUES_DAYS" days)

  local repo_list
  if [ -n "$STALE_ISSUES_REPO" ]; then
    repo_list="$STALE_ISSUES_REPO"
  else
    if [ -z "$STALE_ISSUES_TARGET" ]; then
      STALE_ISSUES_TARGET=$(get_username)
      STALE_ISSUES_TARGET_TYPE="user"
    fi
    echo -e "  Target: ${BOLD}${STALE_ISSUES_TARGET}${NC}"
    echo ""
    echo -e "${DIM}Fetching repos...${NC}"
    repo_list=$(gh_repos "$STALE_ISSUES_TARGET" --json nameWithOwner --source --no-archived --limit "$GH_ALL" \
      | jq -r '.[].nameWithOwner') || die "Failed to list repos"
  fi
  echo ""

  skip_init
  local list_file nwo kind number updated title word
  list_file=$(tmp_new)
  while IFS= read -r nwo; do
    [ -z "$nwo" ] && continue
    cmd_stale_issues_collect "$nwo" "$cutoff" "$list_file"
  done <<< "$repo_list"

  # The whole list first: the prompt is about these items and no other.
  while IFS= read -r nwo; do
    [ -z "$nwo" ] && continue
    echo -e "  ${BOLD}${nwo}${NC}"
    while IFS=$'\t' read -r _ kind number updated title; do
      word="issue"; [ "$kind" = pr ] && word="PR"
      if $STALE_ISSUES_CLOSE && $DRY_RUN; then
        echo -e "      ${YELLOW}WOULD CLOSE${NC} #${number} ${DIM}(${word}, last activity ${updated})${NC} ${title}"
      else
        echo -e "      ${DIM}#${number}${NC} ${title} ${DIM}(${word}, last activity ${updated})${NC}"
      fi
    done < <(awk -F'\t' -v r="$nwo" '$1 == r' "$list_file")
  done <<< "$repo_list"
  echo ""
  print_skips

  local total closed=0 fail=0
  total=$(count_lines "$list_file")
  if $DRY_RUN; then
    echo -e "${YELLOW}DRY RUN — no changes were applied.${NC}"
    exit 0
  fi
  if ! $STALE_ISSUES_CLOSE || [ "$total" -eq 0 ]; then
    echo -e "${GREEN}Done!${NC} ${total} stale"
    exit 0
  fi
  if ! confirm "Close ${total} stale issue(s)/PR(s)?"; then
    echo "Cancelled."
    exit 0
  fi

  while IFS=$'\t' read -r nwo kind number updated title; do
    if [ -n "$STALE_ISSUES_COMMENT" ]; then
      gh "$kind" comment "$number" --repo "$nwo" --body "$STALE_ISSUES_COMMENT" &>/dev/null </dev/null \
        || warn "${nwo}#${number}: comment not posted"
    fi
    if gh "$kind" close "$number" --repo "$nwo" &>/dev/null </dev/null; then
      closed=$((closed + 1))
      echo -e "  ${GREEN}CLOSED${NC} ${nwo}#${number} ${DIM}(${updated})${NC} ${title}"
    else
      fail=$((fail + 1))
      echo -e "  ${RED}FAILED${NC} ${nwo}#${number} ${title}"
    fi
  done < "$list_file"

  echo ""
  echo -e "${GREEN}Done!${NC} Closed: ${BOLD}${closed}${NC}, Failed: ${BOLD}${fail}${NC}"
}

# =============================================================================
# COMMAND: bulk-settings
# =============================================================================

# ── Defaults ─────────────────────────────────────────────────────────────────
BULK_SETTINGS_TARGET=""
BULK_SETTINGS_TARGET_TYPE=""
BULK_SETTINGS_LANGUAGE=""
BULK_SETTINGS_TOPIC=""
BULK_SETTINGS_PATTERN=""
BULK_SETTINGS_WIKI=""
BULK_SETTINGS_ISSUES=""
BULK_SETTINGS_PROJECTS=""
BULK_SETTINGS_DISCUSSIONS=""
BULK_SETTINGS_AUTO_MERGE=""
BULK_SETTINGS_DELETE_BRANCH=""

cmd_bulk_settings_usage() {
  cat <<EOF
${BOLD}github-helpers bulk-settings${NC} ${DIM}v${VERSION}${NC} — Apply repo settings in batch

${BOLD}USAGE${NC}
  github-helpers bulk-settings <setting-flags> [options]

${BOLD}SETTINGS${NC}
  --enable-wiki               Enable wiki
  --disable-wiki              Disable wiki
  --enable-issues             Enable issues
  --disable-issues            Disable issues
  --enable-projects           Enable projects
  --disable-projects          Disable projects
  --enable-discussions        Enable discussions
  --disable-discussions       Disable discussions
  --enable-auto-merge         Enable auto-merge
  --disable-auto-merge        Disable auto-merge
  --enable-delete-branch      Enable delete branch on merge
  --disable-delete-branch     Disable delete branch on merge

${BOLD}OPTIONS${NC}
  --user NAME             Target user (default: authenticated user)
  --org NAME              Target organization
  --language LANG         Filter by primary language
  --topic TOPIC           Filter by topic
  --pattern PATTERN       Filter by repo name (grep regex)
  --dry-run               Preview changes without applying
  -y, --yes               Skip confirmation prompt
  -v, --verbose           Show detailed output
  -h, --help              Show this help

${BOLD}EXAMPLES${NC}
  github-helpers bulk-settings --disable-wiki --language TypeScript --dry-run
  github-helpers bulk-settings --enable-delete-branch --enable-auto-merge --org my-company
  github-helpers bulk-settings --disable-projects --disable-wiki --topic archived --dry-run
EOF
  exit 0
}

cmd_bulk_settings_parse_args() {
  while [ $# -gt 0 ]; do
    case "$1" in
      --user)                   need_arg "--user" "${2:-}"; BULK_SETTINGS_TARGET="$2"; BULK_SETTINGS_TARGET_TYPE="user"; shift 2 ;;
      --org)                    need_arg "--org" "${2:-}"; BULK_SETTINGS_TARGET="$2"; BULK_SETTINGS_TARGET_TYPE="org"; shift 2 ;;
      --language)               need_arg "--language" "${2:-}"; BULK_SETTINGS_LANGUAGE="$2"; shift 2 ;;
      --topic)                  need_arg "--topic" "${2:-}"; BULK_SETTINGS_TOPIC="$2"; shift 2 ;;
      --pattern)                need_arg "--pattern" "${2:-}"; BULK_SETTINGS_PATTERN="$2"; shift 2 ;;
      --enable-wiki)            BULK_SETTINGS_WIKI=true; shift ;;
      --disable-wiki)           BULK_SETTINGS_WIKI=false; shift ;;
      --enable-issues)          BULK_SETTINGS_ISSUES=true; shift ;;
      --disable-issues)         BULK_SETTINGS_ISSUES=false; shift ;;
      --enable-projects)        BULK_SETTINGS_PROJECTS=true; shift ;;
      --disable-projects)       BULK_SETTINGS_PROJECTS=false; shift ;;
      --enable-discussions)     BULK_SETTINGS_DISCUSSIONS=true; shift ;;
      --disable-discussions)    BULK_SETTINGS_DISCUSSIONS=false; shift ;;
      --enable-auto-merge)      BULK_SETTINGS_AUTO_MERGE=true; shift ;;
      --disable-auto-merge)     BULK_SETTINGS_AUTO_MERGE=false; shift ;;
      --enable-delete-branch)   BULK_SETTINGS_DELETE_BRANCH=true; shift ;;
      --disable-delete-branch)  BULK_SETTINGS_DELETE_BRANCH=false; shift ;;
      --dry-run)                DRY_RUN=true; shift ;;
      -y|--yes)                 AUTO_YES=true; shift ;;
      -v|--verbose)             VERBOSE=true; shift ;;
      -h|--help)                cmd_bulk_settings_usage ;;
      *) die "bulk-settings: unknown option: $1" ;;
    esac
  done

  if [ -z "$BULK_SETTINGS_WIKI" ] && [ -z "$BULK_SETTINGS_ISSUES" ] && \
     [ -z "$BULK_SETTINGS_PROJECTS" ] && [ -z "$BULK_SETTINGS_DISCUSSIONS" ] && \
     [ -z "$BULK_SETTINGS_AUTO_MERGE" ] && [ -z "$BULK_SETTINGS_DELETE_BRANCH" ]; then
    die "bulk-settings: at least one --enable-* or --disable-* flag is required"
  fi
}

cmd_bulk_settings_main() {
  cmd_bulk_settings_parse_args "$@"
  preflight_check

  echo -e "${BOLD}${CYAN}Bulk Settings${NC} ${DIM}v${VERSION}${NC}"
  echo -e "${DIM}─────────────────────────────────────────────${NC}"

  echo -e "  ${BOLD}Changes:${NC}"
  [ -n "$BULK_SETTINGS_WIKI" ]          && echo -e "    Wiki:             ${BOLD}${BULK_SETTINGS_WIKI}${NC}"
  [ -n "$BULK_SETTINGS_ISSUES" ]        && echo -e "    Issues:           ${BOLD}${BULK_SETTINGS_ISSUES}${NC}"
  [ -n "$BULK_SETTINGS_PROJECTS" ]      && echo -e "    Projects:         ${BOLD}${BULK_SETTINGS_PROJECTS}${NC}"
  [ -n "$BULK_SETTINGS_DISCUSSIONS" ]   && echo -e "    Discussions:      ${BOLD}${BULK_SETTINGS_DISCUSSIONS}${NC}"
  [ -n "$BULK_SETTINGS_AUTO_MERGE" ]    && echo -e "    Auto-merge:       ${BOLD}${BULK_SETTINGS_AUTO_MERGE}${NC}"
  [ -n "$BULK_SETTINGS_DELETE_BRANCH" ] && echo -e "    Delete branch:    ${BOLD}${BULK_SETTINGS_DELETE_BRANCH}${NC}"
  if $DRY_RUN; then
    echo -e "  Mode: ${YELLOW}DRY RUN${NC}"
  fi
  echo ""

  if [ -z "$BULK_SETTINGS_TARGET" ]; then
    BULK_SETTINGS_TARGET=$(get_username)
    BULK_SETTINGS_TARGET_TYPE="user"
  fi
  echo -e "  Target: ${BOLD}${BULK_SETTINGS_TARGET}${NC}"
  echo ""

  echo -e "${DIM}Fetching repos...${NC}"
  local -a flags=("--json" "nameWithOwner" "--source" "--no-archived" "--limit" "$GH_ALL")
  [ -n "$BULK_SETTINGS_LANGUAGE" ] && flags+=("--language" "$BULK_SETTINGS_LANGUAGE")
  [ -n "$BULK_SETTINGS_TOPIC" ]    && flags+=("--topic" "$BULK_SETTINGS_TOPIC")

  local repo_list
  repo_list=$(gh_repos "$BULK_SETTINGS_TARGET" "${flags[@]}" \
    | jq -r '.[].nameWithOwner') || die "Failed to list repos"

  if [ -n "$BULK_SETTINGS_PATTERN" ]; then
    repo_list=$(echo "$repo_list" | grep -E "$BULK_SETTINGS_PATTERN" || true)
  fi

  local total
  total=$(printf '%s\n' "$repo_list" | awk 'NF {n++} END {printf "%d", n + 0}')

  if [ "$total" -eq 0 ]; then
    echo -e "${GREEN}No repos found.${NC}"
    exit 0
  fi

  echo -e "Found ${BOLD}${total}${NC} repos"
  echo ""

  if ! $DRY_RUN; then
    printf '%s\n' "$repo_list" | sed '/^$/d; s/^/  /'
    echo ""
  fi
  if ! confirm "Apply settings to ${total} repos?"; then
    echo "Cancelled."
    exit 0
  fi
  echo ""

  # Build API args (use -F for JSON booleans)
  local -a api_args=()
  [ -n "$BULK_SETTINGS_WIKI" ]          && api_args+=("-F" "has_wiki=${BULK_SETTINGS_WIKI}")
  [ -n "$BULK_SETTINGS_ISSUES" ]        && api_args+=("-F" "has_issues=${BULK_SETTINGS_ISSUES}")
  [ -n "$BULK_SETTINGS_PROJECTS" ]      && api_args+=("-F" "has_projects=${BULK_SETTINGS_PROJECTS}")
  [ -n "$BULK_SETTINGS_DISCUSSIONS" ]   && api_args+=("-F" "has_discussions=${BULK_SETTINGS_DISCUSSIONS}")
  [ -n "$BULK_SETTINGS_AUTO_MERGE" ]    && api_args+=("-F" "allow_auto_merge=${BULK_SETTINGS_AUTO_MERGE}")
  [ -n "$BULK_SETTINGS_DELETE_BRANCH" ] && api_args+=("-F" "delete_branch_on_merge=${BULK_SETTINGS_DELETE_BRANCH}")

  local success=0 fail=0
  while IFS= read -r nwo; do
    [ -z "$nwo" ] && continue

    if $DRY_RUN; then
      echo -e "  ${YELLOW}WOULD UPDATE${NC} ${nwo}"
      continue
    fi

    if gh api -X PATCH "repos/${nwo}" "${api_args[@]}" &>/dev/null; then
      success=$((success + 1))
      echo -e "  ${GREEN}UPDATED${NC} ${nwo}"
    else
      fail=$((fail + 1))
      echo -e "  ${RED}FAILED${NC}  ${nwo}"
    fi
  done <<< "$repo_list"

  echo ""
  if $DRY_RUN; then
    echo -e "${YELLOW}DRY RUN — no changes were applied.${NC}"
  else
    echo -e "${GREEN}Done!${NC} Updated: ${BOLD}${success}${NC}, Failed: ${BOLD}${fail}${NC}"
  fi
}

# =============================================================================
# COMMAND: webhook-audit
# =============================================================================

# ── Defaults ─────────────────────────────────────────────────────────────────
WEBHOOK_AUDIT_TARGET=""
WEBHOOK_AUDIT_TARGET_TYPE=""
WEBHOOK_AUDIT_REPO=""
WEBHOOK_AUDIT_LIMIT="$GH_ALL"

cmd_webhook_audit_usage() {
  cat <<EOF
${BOLD}github-helpers webhook-audit${NC} ${DIM}v${VERSION}${NC} — List webhooks across repos

${BOLD}USAGE${NC}
  github-helpers webhook-audit [options]

${BOLD}OPTIONS${NC}
  --repo OWNER/REPO       Single repo
  --user NAME             Target user (default: authenticated user)
  --org NAME              Target organization
  --limit N               Max repos to scan (default: all)
  -v, --verbose           Show the id, event list and last response
  -h, --help              Show this help

${BOLD}EXAMPLES${NC}
  github-helpers webhook-audit
  github-helpers webhook-audit --org my-company -v
  github-helpers webhook-audit --repo myuser/myrepo

${BOLD}NOTE${NC}
  Logins, query values and token-like path segments of a URL are shown as ***.
  Read the full URL with: gh api repos/OWNER/REPO/hooks/ID
EOF
  exit 0
}

cmd_webhook_audit_parse_args() {
  while [ $# -gt 0 ]; do
    case "$1" in
      --repo)      need_arg "--repo" "${2:-}"; WEBHOOK_AUDIT_REPO="$2"; shift 2 ;;
      --user)      need_arg "--user" "${2:-}"; WEBHOOK_AUDIT_TARGET="$2"; WEBHOOK_AUDIT_TARGET_TYPE="user"; shift 2 ;;
      --org)       need_arg "--org" "${2:-}"; WEBHOOK_AUDIT_TARGET="$2"; WEBHOOK_AUDIT_TARGET_TYPE="org"; shift 2 ;;
      --limit)     need_arg "--limit" "${2:-}"; WEBHOOK_AUDIT_LIMIT="$2"; shift 2 ;;
      -v|--verbose) VERBOSE=true; shift ;;
      -h|--help)   cmd_webhook_audit_usage ;;
      *) die "webhook-audit: unknown option: $1" ;;
    esac
  done
}

cmd_webhook_audit_main() {
  cmd_webhook_audit_parse_args "$@"
  preflight_check

  echo -e "${BOLD}${CYAN}Webhook Audit${NC} ${DIM}v${VERSION}${NC}"
  echo -e "${DIM}─────────────────────────────────────────────${NC}"

  local repo_list
  if [ -n "$WEBHOOK_AUDIT_REPO" ]; then
    repo_list="$WEBHOOK_AUDIT_REPO"
    echo -e "  Repo: ${BOLD}${WEBHOOK_AUDIT_REPO}${NC}"
  else
    if [ -z "$WEBHOOK_AUDIT_TARGET" ]; then
      WEBHOOK_AUDIT_TARGET=$(get_username)
      WEBHOOK_AUDIT_TARGET_TYPE="user"
    fi
    echo -e "  Target: ${BOLD}${WEBHOOK_AUDIT_TARGET}${NC}"
    echo ""
    echo -e "${DIM}Fetching repos...${NC}"
    repo_list=$(gh_repos "$WEBHOOK_AUDIT_TARGET" --json nameWithOwner --source --no-archived --limit "${WEBHOOK_AUDIT_LIMIT:-$GH_ALL}" \
      | jq -r '.[].nameWithOwner') || die "Failed to list repos"
  fi
  echo ""

  skip_init
  local total_repos=0 repos_with_hooks=0 total_hooks=0 inactive_hooks=0

  while IFS= read -r nwo; do
    [ -z "$nwo" ] && continue
    total_repos=$((total_repos + 1))

    local hooks_json
    hooks_json=$(gh_paginate "$nwo" "repos/${nwo}/hooks?per_page=100" </dev/null) || continue

    local hook_count
    hook_count=$(echo "$hooks_json" | jq 'if type == "array" then length else 0 end')

    if [ "$hook_count" -eq 0 ]; then
      $VERBOSE && echo -e "  ${DIM}${nwo}: no webhooks${NC}"
      continue
    fi

    repos_with_hooks=$((repos_with_hooks + 1))
    total_hooks=$((total_hooks + hook_count))

    echo -e "  ${BOLD}${nwo}${NC} ${DIM}(${hook_count} hooks)${NC}"

    # Any 2xx is a delivery the receiver accepted; no response yet is no failure.
    local id active code state url events status_icon
    while IFS=$'\t' read -r id active code state url events; do
      case "$state" in
        ok)      status_icon="${GREEN}●${NC}" ;;
        failing) status_icon="${YELLOW}●${NC}"; inactive_hooks=$((inactive_hooks + 1)) ;;
        *)       status_icon="${RED}●${NC}"; inactive_hooks=$((inactive_hooks + 1)) ;;
      esac
      # A webhook URL is often a credential in itself.
      echo -e "    ${status_icon} $(redact_url "$url" path)"
      if $VERBOSE; then
        echo -e "      ${DIM}Id: ${id}${NC}"
        echo -e "      ${DIM}Events: ${events}${NC}"
        echo -e "      ${DIM}Active: ${active}, Last response: ${code}${NC}"
      fi
    done < <(printf '%s' "$hooks_json" | jq -r '.[]
      | (.last_response.code // 0) as $code
      | [(.id // "?" | tostring), (.active | tostring), ($code | tostring),
         (if .active == false then "inactive" elif $code == 0 or ($code >= 200 and $code < 300) then "ok" else "failing" end),
         (.config.url // "unknown"), ((.events // []) | join(", "))] | @tsv')
    echo ""
  done <<< "$repo_list"

  echo -e "${DIM}─────────────────────────────────────────────${NC}"
  echo -e "${BOLD}Summary:${NC}"
  echo -e "  Repos scanned:      ${BOLD}${total_repos}${NC}"
  echo -e "  Repos with hooks:   ${BOLD}${repos_with_hooks}${NC}"
  echo -e "  Total webhooks:     ${BOLD}${total_hooks}${NC}"
  echo -e "  Inactive/failing:   ${YELLOW}${inactive_hooks}${NC}"
  print_skips
  echo ""
}

# =============================================================================
# COMMAND: cleanup-packages
# =============================================================================

# ── Defaults ─────────────────────────────────────────────────────────────────
CLEANUP_PKG_TARGET=""
CLEANUP_PKG_TARGET_TYPE=""
CLEANUP_PKG_TYPE=""
CLEANUP_PKG_PACKAGE=""
CLEANUP_PKG_KEEP=5

cmd_cleanup_packages_usage() {
  cat <<EOF
${BOLD}github-helpers cleanup-packages${NC} ${DIM}v${VERSION}${NC} — Delete old GitHub Package versions

${BOLD}USAGE${NC}
  github-helpers cleanup-packages [options]

${BOLD}OPTIONS${NC}
  --user NAME             Target user (default: authenticated user)
  --org NAME              Target organization
  --type TYPE             Package type: npm, maven, rubygems, docker, nuget, container (required)
  --package NAME          Specific package name (default: all)
  --keep N                Versions to keep per package (default: 5)
  --dry-run               Preview deletions without applying
  -y, --yes               Skip confirmation prompt
  -v, --verbose           Show detailed output
  -h, --help              Show this help

${BOLD}EXAMPLES${NC}
  github-helpers cleanup-packages --type container --keep 3 --dry-run
  github-helpers cleanup-packages --org my-company --type npm --keep 10
  github-helpers cleanup-packages --type container --package myapp --keep 1
EOF
  exit 0
}

cmd_cleanup_packages_parse_args() {
  while [ $# -gt 0 ]; do
    case "$1" in
      --user)      need_arg "--user" "${2:-}"; CLEANUP_PKG_TARGET="$2"; CLEANUP_PKG_TARGET_TYPE="user"; shift 2 ;;
      --org)       need_arg "--org" "${2:-}"; CLEANUP_PKG_TARGET="$2"; CLEANUP_PKG_TARGET_TYPE="org"; shift 2 ;;
      --type)      need_arg "--type" "${2:-}"; CLEANUP_PKG_TYPE="$2"; shift 2 ;;
      --package)   need_arg "--package" "${2:-}"; CLEANUP_PKG_PACKAGE="$2"; shift 2 ;;
      --keep)      need_arg "--keep" "${2:-}"; CLEANUP_PKG_KEEP="$2"; shift 2 ;;
      --dry-run)   DRY_RUN=true; shift ;;
      -y|--yes)    AUTO_YES=true; shift ;;
      -v|--verbose) VERBOSE=true; shift ;;
      -h|--help)   cmd_cleanup_packages_usage ;;
      *) die "cleanup-packages: unknown option: $1" ;;
    esac
  done

  [ -n "$CLEANUP_PKG_TYPE" ] || die "cleanup-packages: --type is required"
  [[ "$CLEANUP_PKG_KEEP" =~ ^[0-9]+$ ]] || die "cleanup-packages: --keep must be a non-negative number"
}

cmd_cleanup_packages_main() {
  cmd_cleanup_packages_parse_args "$@"
  preflight_check

  if [ -z "$CLEANUP_PKG_TARGET" ]; then
    CLEANUP_PKG_TARGET=$(get_username)
    CLEANUP_PKG_TARGET_TYPE="user"
  fi

  echo -e "${BOLD}${CYAN}Cleanup Packages${NC} ${DIM}v${VERSION}${NC}"
  echo -e "${DIM}─────────────────────────────────────────────${NC}"
  echo -e "  Target: ${BOLD}${CLEANUP_PKG_TARGET}${NC}"
  echo -e "  Type:   ${BOLD}${CLEANUP_PKG_TYPE}${NC}"
  echo -e "  Keep:   ${BOLD}${CLEANUP_PKG_KEEP}${NC} versions"
  if $DRY_RUN; then
    echo -e "  Mode:   ${YELLOW}DRY RUN${NC}"
  fi
  echo ""

  # Build API base path
  local api_base
  if [ "$CLEANUP_PKG_TARGET_TYPE" = "org" ]; then
    api_base="orgs/${CLEANUP_PKG_TARGET}"
  else
    api_base="users/${CLEANUP_PKG_TARGET}"
  fi

  echo -e "${DIM}Fetching packages...${NC}"
  local packages_json
  if [ -n "$CLEANUP_PKG_PACKAGE" ]; then
    packages_json=$(gh api "${api_base}/packages/${CLEANUP_PKG_TYPE}/$(jq -rn --arg n "$CLEANUP_PKG_PACKAGE" '$n | @uri')" 2>/dev/null \
      | jq '[.]') || die "Failed to fetch package: ${CLEANUP_PKG_PACKAGE}"
  else
    packages_json=$(gh_paginate "packages" "${api_base}/packages?package_type=${CLEANUP_PKG_TYPE}&per_page=100") \
      || die "Failed to list packages"
  fi

  local pkg_count
  pkg_count=$(echo "$packages_json" | jq 'length')

  if [ "$pkg_count" -eq 0 ]; then
    echo -e "${GREEN}No packages found.${NC}"
    exit 0
  fi

  echo -e "Found ${BOLD}${pkg_count}${NC} packages"
  echo ""

  # First pass: what would go, as "package<TAB>id<TAB>label<TAB>date".
  skip_init
  local list_file pkg_name encoded_name versions_json ver_count total=0
  list_file=$(tmp_new)
  while IFS= read -r pkg_name; do
    [ -z "$pkg_name" ] && continue
    encoded_name=$(jq -rn --arg n "$pkg_name" '$n | @uri')
    versions_json=$(gh_paginate "$pkg_name" \
      "${api_base}/packages/${CLEANUP_PKG_TYPE}/${encoded_name}/versions?per_page=100" </dev/null) || continue
    ver_count=$(printf '%s' "$versions_json" | jq 'length')
    if [ "$ver_count" -le "$CLEANUP_PKG_KEEP" ]; then
      $VERBOSE && echo -e "  ${DIM}${pkg_name}: ${ver_count} versions (keeping all)${NC}"
      continue
    fi
    echo -e "  ${BOLD}${pkg_name}${NC}: ${ver_count} versions, $((ver_count - CLEANUP_PKG_KEEP)) to delete"
    printf '%s' "$versions_json" | jq -r --arg pkg "$pkg_name" --argjson keep "$CLEANUP_PKG_KEEP" '
      sort_by(.created_at) | reverse | .[$keep:][]
      | [$pkg, (.id | tostring), (.metadata.container.tags[0] // .name // "unknown"), .created_at[:10]] | @tsv' >> "$list_file"
  done < <(printf '%s' "$packages_json" | jq -r '.[].name')
  print_skips

  total=$(count_lines "$list_file")
  if [ "$total" -eq 0 ]; then
    echo -e "${GREEN}No versions to clean up.${NC}"
    exit 0
  fi
  if [ "$CLEANUP_PKG_TYPE" = container ]; then
    warn "a multi-platform image stores one untagged version per platform: deleting those breaks its tag"
  fi

  local ver_id ver_name created deleted=0 fail=0
  if $DRY_RUN; then
    while IFS=$'\t' read -r pkg_name ver_id ver_name created; do
      echo -e "    ${YELLOW}WOULD DELETE${NC} ${pkg_name} ${ver_name} ${DIM}(${created})${NC}"
    done < "$list_file"
    echo ""
    echo -e "${YELLOW}DRY RUN — no versions were deleted.${NC}"
    exit 0
  fi

  if ! confirm "Delete ${total} version(s), keeping the ${CLEANUP_PKG_KEEP} newest per package? This is permanent."; then
    echo "Cancelled."
    exit 0
  fi
  echo ""

  while IFS=$'\t' read -r pkg_name ver_id ver_name created; do
    encoded_name=$(jq -rn --arg n "$pkg_name" '$n | @uri')
    if gh api -X DELETE "${api_base}/packages/${CLEANUP_PKG_TYPE}/${encoded_name}/versions/${ver_id}" &>/dev/null </dev/null; then
      deleted=$((deleted + 1))
      echo -e "    ${GREEN}DELETED${NC} ${pkg_name} ${ver_name} ${DIM}(${created})${NC}"
    else
      fail=$((fail + 1))
      echo -e "    ${RED}FAILED${NC}  ${pkg_name} ${ver_name}"
    fi
  done < "$list_file"

  echo ""
  echo -e "${GREEN}Done!${NC} Deleted: ${BOLD}${deleted}${NC}, Failed: ${BOLD}${fail}${NC}"
}

# =============================================================================
# COMMAND: packages
# =============================================================================

# ── Defaults ─────────────────────────────────────────────────────────────────
PACKAGES_TARGET=""
PACKAGES_TARGET_TYPE=""
PACKAGES_TYPES=""
PACKAGES_ORPHANED=false
PACKAGES_MISMATCH=false
PACKAGES_UNTOUCHED=""
PACKAGES_MATCH=""
PACKAGES_VISIBILITY=""
PACKAGES_DELETE=false
PACKAGES_FORMAT="text"
PACKAGES_OUT="packages-delete.txt"
PACKAGES_SAVE_LIST=false
PACKAGES_FROM=""
PACKAGES_ALL_TYPES="container npm maven rubygems docker nuget"

cmd_packages_usage() {
  cat <<EOF
${BOLD}github-helpers packages${NC} ${DIM}v${VERSION}${NC} — List your packages, flag the orphaned and the renamed, delete whole ones

${BOLD}USAGE${NC}
  github-helpers packages [filters]
  github-helpers packages [filters] --delete --dry-run
  github-helpers packages --from ${PACKAGES_OUT}

${BOLD}TARGET${NC}
  --user NAME             Target user (default: authenticated user)
  --org NAME              Target organization
  --type TYPE             container, npm, maven, rubygems, docker or nuget (default: all)

${BOLD}FILTERS${NC} (combined with AND)
  --orphaned              Linked to no repository (never linked, or the repository is gone)
  --mismatch              Linked to a repository whose name is not in the package's name —
                          typically what a repository rename leaves behind under the old name
  --untouched N           Not updated in N days
  --match PATTERN         Regex on the package name
  --visibility VIS        public, private or internal

${BOLD}ACTION${NC}
  --delete                Delete the matched packages, every version ${DIM}(needs at least one filter)${NC}

${BOLD}I/O${NC}
  --dry-run               Preview only — writes an annotated list, deletes nothing
  --out FILE              List file (default: ${PACKAGES_OUT}), or report file with --format
  --save-list             Save the list even outside --dry-run
  --from FILE             Delete the packages listed in FILE, one users/NAME/TYPE/PACKAGE or
                          orgs/NAME/TYPE/PACKAGE per line (comments after # are ignored).
                          Lines without an owner, as older versions wrote them, need
                          --user or --org
  --format FORMAT         text, json, csv or md (default: text)

${BOLD}FLAGS${NC}
  -y, --yes               Skip confirmation prompt
  -v, --verbose           Show skipped types and requests
  -h, --help              Show this help

${BOLD}WORKFLOW${NC}
  1. Preview:  github-helpers packages --mismatch --delete --dry-run
  2. Edit:     vim ${PACKAGES_OUT}
  3. Execute:  github-helpers packages --from ${PACKAGES_OUT}

${BOLD}EXAMPLES${NC}
  github-helpers packages
  github-helpers packages --type container --format md
  github-helpers packages --org my-company --orphaned
  github-helpers packages --match '^old-name$' --delete --dry-run

${BOLD}NOTE${NC}
  Deleting a package deletes every version of it, for good, and its name
  cannot be reused for 30 days. GitHub refuses to delete a public package
  with more than 5,000 downloads; such a package is reported as failed.
  Needs the read:packages scope, and delete:packages to delete.
  To trim old versions and keep the package, use cleanup-packages.
EOF
  exit 0
}

cmd_packages_parse_args() {
  while [ $# -gt 0 ]; do
    case "$1" in
      --user)       need_arg "--user" "${2:-}"; PACKAGES_TARGET="$2"; PACKAGES_TARGET_TYPE="user"; shift 2 ;;
      --org)        need_arg "--org" "${2:-}"; PACKAGES_TARGET="$2"; PACKAGES_TARGET_TYPE="org"; shift 2 ;;
      --type)       need_arg "--type" "${2:-}"; PACKAGES_TYPES="$2"; shift 2 ;;
      --untouched)  need_arg "--untouched" "${2:-}"; PACKAGES_UNTOUCHED="$2"; shift 2 ;;
      --match)      need_arg "--match" "${2:-}"; PACKAGES_MATCH="$2"; shift 2 ;;
      --visibility) need_arg "--visibility" "${2:-}"; PACKAGES_VISIBILITY="$2"; shift 2 ;;
      --out)        need_arg "--out" "${2:-}"; PACKAGES_OUT="$2"; PACKAGES_SAVE_LIST=true; shift 2 ;;
      --from)       need_arg "--from" "${2:-}"; PACKAGES_FROM="$2"; shift 2 ;;
      --format)     need_arg "--format" "${2:-}"; PACKAGES_FORMAT="$2"; shift 2 ;;
      --orphaned)   PACKAGES_ORPHANED=true; shift ;;
      --mismatch)   PACKAGES_MISMATCH=true; shift ;;
      --delete)     PACKAGES_DELETE=true; shift ;;
      --save-list)  PACKAGES_SAVE_LIST=true; shift ;;
      --dry-run)    DRY_RUN=true; shift ;;
      -y|--yes)     AUTO_YES=true; shift ;;
      -v|--verbose) VERBOSE=true; shift ;;
      -h|--help)    cmd_packages_usage ;;
      *) die "packages: unknown option: $1" ;;
    esac
  done

  case "$PACKAGES_FORMAT" in
    text|json|csv|md) ;;
    *) die "packages: invalid --format '${PACKAGES_FORMAT}' (use text, json, csv or md)" ;;
  esac
  if [ -n "$PACKAGES_TYPES" ]; then
    case " ${PACKAGES_ALL_TYPES} " in
      *" ${PACKAGES_TYPES} "*) ;;
      *) die "packages: invalid --type '${PACKAGES_TYPES}' (use ${PACKAGES_ALL_TYPES// /, })" ;;
    esac
  fi
  case "$PACKAGES_VISIBILITY" in
    ""|public|private|internal) ;;
    *) die "packages: invalid --visibility '${PACKAGES_VISIBILITY}' (use public, private or internal)" ;;
  esac
  [ -n "$PACKAGES_UNTOUCHED" ] && { [[ "$PACKAGES_UNTOUCHED" =~ ^[1-9][0-9]*$ ]] || die "packages: --untouched must be a whole number of days"; }

  if [ -n "$PACKAGES_FROM" ]; then
    [ -f "$PACKAGES_FROM" ] || die "packages: file not found: ${PACKAGES_FROM}"
    if [ -n "${PACKAGES_TYPES}${PACKAGES_UNTOUCHED}${PACKAGES_MATCH}${PACKAGES_VISIBILITY}" ] || $PACKAGES_ORPHANED || $PACKAGES_MISMATCH; then
      die "packages: --from deletes exactly the packages listed, filters do not apply to it"
    fi
    PACKAGES_DELETE=true
    return 0
  fi

  if [ -n "$PACKAGES_MATCH" ]; then
    jq -n --arg p "$PACKAGES_MATCH" '"" | test($p; "i")' >/dev/null 2>&1 \
      || die "packages: --match is not a valid regex: ${PACKAGES_MATCH}"
  fi
  if [ "$PACKAGES_FORMAT" != "text" ] && { $PACKAGES_DELETE || $DRY_RUN; }; then
    die "packages: --format is for reporting — drop --delete/--dry-run"
  fi

  local nfilters=0
  $PACKAGES_ORPHANED && nfilters=$((nfilters + 1))
  $PACKAGES_MISMATCH && nfilters=$((nfilters + 1))
  [ -n "$PACKAGES_UNTOUCHED" ] && nfilters=$((nfilters + 1))
  [ -n "$PACKAGES_MATCH" ] && nfilters=$((nfilters + 1))
  [ -n "$PACKAGES_VISIBILITY" ] && nfilters=$((nfilters + 1))
  if $PACKAGES_DELETE && [ "$nfilters" -eq 0 ]; then
    die "packages: --delete requires at least one filter (refusing to delete every package)"
  fi
  return 0
}

# cmd_packages_classify — stdin: the packages API's objects (one array, any
# types); stdout: flat rows with a status. Pure, so it is unit-tested.
#   orphaned  no repository linked (never linked, or the repository is gone)
#   mismatch  linked, but no part of its name holds the repository's name:
#             "old-name" linked to "new-name" — what a rename leaves behind —
#             where "new-name-lite" and "new-name/server" are variants, and fine
#   ok        anything else
cmd_packages_classify() {
  jq -c 'map(
    (.repository.name // "" | ascii_downcase) as $repo
    | (.name | ascii_downcase | ltrimstr("@") | split("/")) as $parts
    | { type: .package_type, name, visibility,
        repository: (.repository.full_name // ""),
        versions: (.version_count // 0),
        updated: ((.updated_at // "")[0:10]), updated_at: (.updated_at // ""),
        status: (if $repo == "" then "orphaned"
                 elif ($parts | any(contains($repo))) | not then "mismatch"
                 else "ok" end),
        url: (.html_url // "") })
    | sort_by(.type, .name)'
}

# cmd_packages_select <orphaned> <mismatch> <untouched-cutoff> <regex> <visibility>
# stdin: classified rows; stdout: the rows every given filter keeps (AND).
cmd_packages_select() {
  jq -c --argjson orph "$1" --argjson mis "$2" --arg cut "$3" --arg pat "$4" --arg vis "$5" '
    map(select($orph == false or .status == "orphaned"))
    | map(select($mis == false or .status == "mismatch"))
    | map(select($cut == "" or (.updated_at != "" and .updated_at < $cut)))
    | map(select($pat == "" or (.name | test($pat; "i"))))
    | map(select($vis == "" or .visibility == $vis))'
}

# cmd_packages_list_lines <users/NAME|orgs/NAME> — stdin: rows; stdout: the
# annotated list --from reads. Each line carries the owner: the same package
# name often exists on an account and on its organization.
cmd_packages_list_lines() {
  jq -r --arg owner "$1" '.[] | "\($owner)/\(.type)/\(.name)  # \(.status) · \(.visibility) · \(if .repository == "" then "no repository" else .repository end) · \(.versions) version(s) · updated \(.updated)"'
}

# cmd_packages_parse_list <file> — "OWNER<TAB>TYPE<TAB>NAME" per package, OWNER
# being users/NAME, orgs/NAME, or "-" for a line that gives none. Comments and
# blank lines dropped, CRLF tolerated, the type checked. A container name may
# itself hold slashes: everything after the type is the name.
cmd_packages_parse_list() {
  list_entries "$1" | awk -v types=" ${PACKAGES_ALL_TYPES} " '
    {
      entry = $1; owner = "-"
      if (match(entry, "^(users|orgs)/[^/]+/")) {
        owner = substr(entry, 1, RLENGTH - 1); entry = substr(entry, RLENGTH + 1)
      }
      slash = index(entry, "/")
      if (slash < 2) next
      type = substr(entry, 1, slash - 1); name = substr(entry, slash + 1)
      if (name == "" || index(types, " " type " ") == 0) next
      print owner "\t" type "\t" name
    }'
}

# cmd_packages_base <login> — the API path of a target's packages: /user for your own (it also lists the
# private ones), /users/NAME or /orgs/NAME otherwise.
cmd_packages_base() {
  if [ "$PACKAGES_TARGET_TYPE" = "org" ]; then
    printf 'orgs/%s' "$PACKAGES_TARGET"
  elif [ -z "$PACKAGES_TARGET" ] || same_name "$PACKAGES_TARGET" "$1"; then
    printf 'user'
  else
    printf 'users/%s' "$PACKAGES_TARGET"
  fi
}

# cmd_packages_owner <login> — the target, as the review list spells it.
cmd_packages_owner() {
  if [ "$PACKAGES_TARGET_TYPE" = "org" ]; then
    printf 'orgs/%s' "$PACKAGES_TARGET"
  else
    printf 'users/%s' "${PACKAGES_TARGET:-$1}"
  fi
}

# cmd_packages_delete_from <list-file> <login>
cmd_packages_delete_from() {
  local list_file="$1" me="$2" entries parsed total deleted=0 fail=0 owner type name base target="" encoded body rc
  entries=$(tmp_new); parsed=$(tmp_new)
  cmd_packages_parse_list "$list_file" > "$parsed"
  # The owner is the one written on the line. --user or --org names it for the
  # lines that have none, and must agree with the others.
  [ -n "$PACKAGES_TARGET" ] && target=$(cmd_packages_owner "$me")
  while IFS=$'\t' read -r owner type name; do
    if [ "$owner" = "-" ]; then
      [ -n "$target" ] || die "packages: ${list_file} does not say who owns ${type}/${name}. Add --user NAME or --org NAME if every line has the same owner, or write the list again with --dry-run"
      owner="$target"
    elif [ -n "$target" ] && ! same_name "$owner" "$target"; then
      die "packages: ${list_file} lists ${owner}/${type}/${name}, which is not a package of ${target}"
    fi
    printf '%s\t%s\t%s\n' "$owner" "$type" "$name" >> "$entries"
  done < "$parsed"
  total=$(count_lines "$entries")
  if [ "$total" -eq 0 ]; then
    echo -e "${GREEN}No packages to delete.${NC}"
    exit 0
  fi
  echo -e "${YELLOW}${total} package(s) to delete${NC}"
  tr '\t' '/' < "$entries" | sed 's/^/  /'
  echo ""
  if ! require_scope "delete:packages"; then
    warn "this token has no delete:packages scope: every deletion will be refused"
    scope_hint "read:packages,delete:packages"
  fi
  dry_run_stop "nothing deleted"
  if ! confirm "Delete ${total} package(s), every version of each? This is permanent."; then
    echo "Cancelled."
    exit 0
  fi
  while IFS=$'\t' read -r owner type name; do
    base="$owner"
    if same_name "$owner" "users/${me}"; then base="user"; fi
    encoded=$(jq -rn --arg n "$name" '$n | @uri')
    rc=0
    body=$(gh_api_retry -X DELETE "${base}/packages/${type}/${encoded}" 2>&1) || rc=$?
    if [ "$rc" -eq 0 ]; then
      deleted=$((deleted + 1))
      echo -e "  ${GREEN}DELETED${NC}  ${owner}/${type}/${name}"
    else
      fail=$((fail + 1))
      case "$body" in
        *5000*|*"5,000"*) echo -e "  ${RED}FAILED${NC}   ${owner}/${type}/${name} ${DIM}(public with over 5,000 downloads: only GitHub support can delete it)${NC}" ;;
        *"HTTP 403"*)     echo -e "  ${RED}FAILED${NC}   ${owner}/${type}/${name} ${DIM}(forbidden: delete:packages scope, or admin rights on the package)${NC}"; scope_hint "read:packages,delete:packages" ;;
        *"HTTP 404"*)     echo -e "  ${RED}FAILED${NC}   ${owner}/${type}/${name} ${DIM}(not found: already gone, or not this target's)${NC}" ;;
        *)                echo -e "  ${RED}FAILED${NC}   ${owner}/${type}/${name}" ;;
      esac
    fi
  done < "$entries"
  echo ""
  echo -e "${GREEN}Done!${NC} Deleted: ${BOLD}${deleted}${NC}, Failed: ${BOLD}${fail}${NC}"
  [ "$fail" -eq 0 ]
}

cmd_packages_main() {
  cmd_packages_parse_args "$@"
  preflight_check
  skip_init

  local out=1
  [ "$PACKAGES_FORMAT" != "text" ] && out=2
  local base me
  me=$(get_username)
  base=$(cmd_packages_base "$me")

  { header "Packages"; } >&$out

  if [ -n "$PACKAGES_FROM" ]; then
    echo -e "  From: ${BOLD}${PACKAGES_FROM}${NC}"
    echo ""
    cmd_packages_delete_from "$PACKAGES_FROM" "$me"
    exit $?
  fi

  local cutoff=""
  [ -n "$PACKAGES_UNTOUCHED" ] && cutoff=$(cutoff_date "$PACKAGES_UNTOUCHED" days)
  local types="${PACKAGES_TYPES:-$PACKAGES_ALL_TYPES}"

  {
    echo -e "  Target:   ${BOLD}${PACKAGES_TARGET:-$me}${NC}"
    echo -e "  Types:    ${BOLD}${types}${NC}"
    $PACKAGES_ORPHANED && echo -e "  Filter:   ${BOLD}orphaned${NC}"
    $PACKAGES_MISMATCH && echo -e "  Filter:   ${BOLD}name not its repository's${NC}"
    [ -n "$cutoff" ] && echo -e "  Updated:  ${BOLD}before ${cutoff%%T*}${NC}"
    [ -n "$PACKAGES_MATCH" ] && echo -e "  Match:    ${BOLD}${PACKAGES_MATCH}${NC}"
    [ -n "$PACKAGES_VISIBILITY" ] && echo -e "  Filter:   ${BOLD}${PACKAGES_VISIBILITY} only${NC}"
    $DRY_RUN && echo -e "  Mode:     ${YELLOW}DRY RUN${NC}"
    echo ""
    echo -e "${DIM}Fetching packages...${NC}"
  } >&$out

  # One listing per type: the API has no "every type" listing. A type the
  # token cannot read is a skip, not the end of the sweep.
  local raw type part
  raw=$(tmp_new)
  printf '[]' > "$raw"
  for type in $types; do
    part=$(gh_paginate "${type} packages" "${base}/packages?package_type=${type}&per_page=100") || continue
    jq -s '.[0] + .[1]' "$raw" <(printf '%s' "$part") > "${raw}.next" && mv "${raw}.next" "$raw"
  done
  # gh_paginate runs in $(…), where the skip count dies: the log is what remains.
  if grep -q '403' "$SKIP_LOG" 2>/dev/null; then
    scope_hint "read:packages"
  fi

  local rows total
  rows=$(cmd_packages_classify < "$raw" \
    | cmd_packages_select "$PACKAGES_ORPHANED" "$PACKAGES_MISMATCH" "$cutoff" "$PACKAGES_MATCH" "$PACKAGES_VISIBILITY")
  total=$(printf '%s' "$rows" | jq 'length')

  # The listing gives no version count for containers: asked per package kept,
  # one page of 100 at most ("100+" past that).
  if [ "$total" -gt 0 ]; then
    local counts n vt vn
    counts=$(tmp_new)
    while IFS=$'\t' read -r vt vn; do
      n=$(gh_api_try "${vt}/${vn} versions" "${base}/packages/${vt}/$(jq -rn --arg n "$vn" '$n | @uri')/versions?per_page=100" --jq 'length') || n=""
      [ "$n" = "100" ] && n="100+"
      printf '%s\t%s\t%s\n' "$vt" "$vn" "${n:-?}" >> "$counts"
    done < <(printf '%s' "$rows" | jq -r '.[] | [.type, .name] | @tsv')
    rows=$(printf '%s' "$rows" | jq -c --rawfile c "$counts" '
      ($c | split("\n") | map(select(length > 0) | split("\t") | {key: "\(.[0])/\(.[1])", value: .[2]}) | from_entries) as $v
      | map(.versions = ($v["\(.type)/\(.name)"] // .versions | tostring))')
  fi
  if [ "$total" -eq 0 ]; then
    if $PACKAGES_DELETE && { $DRY_RUN || $PACKAGES_SAVE_LIST; }; then list_none "$PACKAGES_OUT"; fi
    echo -e "${GREEN}No packages match.${NC}" >&$out
    print_skips
    exit 0
  fi

  # ── Report mode ────────────────────────────────────────────────────────────
  if [ "$PACKAGES_FORMAT" != "text" ]; then
    local outfile=""
    $PACKAGES_SAVE_LIST && outfile="$PACKAGES_OUT"
    write_output "$outfile" "$(render_rows "$PACKAGES_FORMAT" "$(printf '%s' "$rows" | jq 'map(del(.updated_at))')")"
    print_skips
    exit 0
  fi

  echo ""
  echo -e "${YELLOW}${total} package(s)${NC}"
  echo -e "  ${DIM}$(printf '%s' "$rows" | jq -r 'group_by(.status) | map("\(.[0].status): \(length)") | join("   ")')${NC}"
  echo ""
  local line
  printf -v line "  %-10s %-32s %-9s %-9s %-11s %-30s %s" "TYPE" "NAME" "STATUS" "VIS" "UPDATED" "REPOSITORY" "VERSIONS"
  echo -e "${BOLD}${line}${NC}"
  local t n s v u r c colour
  while IFS=$'\t' read -r t n s v u r c; do
    printf -v line "  %-10s %-32s %-9s %-9s %-11s %-30s %s" "$t" "${n:0:32}" "$s" "$v" "$u" "${r:0:30}" "$c"
    colour=""
    case "$s" in orphaned|mismatch) colour="$YELLOW" ;; esac
    echo -e "${colour}${line}${NC}"
  done < <(printf '%s' "$rows" | jq -r '.[] | [.type, .name, .status, .visibility, .updated, (if .repository == "" then "-" else .repository end), (.versions | tostring)] | @tsv')
  echo ""

  if ! $PACKAGES_DELETE; then
    print_skips
    exit 0
  fi

  # ── Deletion path: the list says what each one is, a bare name tells nothing ─
  local list_file
  if $DRY_RUN || $PACKAGES_SAVE_LIST; then
    list_file="$PACKAGES_OUT"
  else
    list_file=$(tmp_new)
  fi
  printf '%s' "$rows" | cmd_packages_list_lines "$(cmd_packages_owner "$me")" > "$list_file"

  if $DRY_RUN; then
    echo -e "${YELLOW}DRY RUN — nothing deleted.${NC} Review ${BOLD}${list_file}${NC}, then:"
    echo -e "  github-helpers packages --from ${list_file}"
    print_skips
    exit 0
  fi

  print_skips
  cmd_packages_delete_from "$list_file" "$me"
}

# =============================================================================
# COMMAND: collaborator-audit
# =============================================================================

# ── Defaults ─────────────────────────────────────────────────────────────────
COLLAB_AUDIT_TARGET=""
COLLAB_AUDIT_TARGET_TYPE=""
COLLAB_AUDIT_PERMISSION=""
COLLAB_AUDIT_LIMIT="$GH_ALL"

cmd_collaborator_audit_usage() {
  cat <<EOF
${BOLD}github-helpers collaborator-audit${NC} ${DIM}v${VERSION}${NC} — Audit outside collaborators and permissions

${BOLD}USAGE${NC}
  github-helpers collaborator-audit [options]

${BOLD}OPTIONS${NC}
  --org NAME              Target organization
  --user NAME             Target user
  --permission LEVEL      Filter: admin, write, read
  --limit N               Max repos to scan (default: all)
  -v, --verbose           Show repos with no outside collaborators
  -h, --help              Show this help

${BOLD}EXAMPLES${NC}
  github-helpers collaborator-audit --org my-company
  github-helpers collaborator-audit --org my-company --permission admin
  github-helpers collaborator-audit --user myuser
EOF
  exit 0
}

cmd_collaborator_audit_parse_args() {
  while [ $# -gt 0 ]; do
    case "$1" in
      --org)        need_arg "--org" "${2:-}"; COLLAB_AUDIT_TARGET="$2"; COLLAB_AUDIT_TARGET_TYPE="org"; shift 2 ;;
      --user)       need_arg "--user" "${2:-}"; COLLAB_AUDIT_TARGET="$2"; COLLAB_AUDIT_TARGET_TYPE="user"; shift 2 ;;
      --permission) need_arg "--permission" "${2:-}"; COLLAB_AUDIT_PERMISSION="$2"; shift 2 ;;
      --limit)      need_arg "--limit" "${2:-}"; COLLAB_AUDIT_LIMIT="$2"; shift 2 ;;
      -v|--verbose) VERBOSE=true; shift ;;
      -h|--help)    cmd_collaborator_audit_usage ;;
      *) die "collaborator-audit: unknown option: $1" ;;
    esac
  done

  [ -n "$COLLAB_AUDIT_TARGET" ] || die "collaborator-audit: --org or --user is required"
}

cmd_collaborator_audit_main() {
  cmd_collaborator_audit_parse_args "$@"
  preflight_check

  echo -e "${BOLD}${CYAN}Collaborator Audit${NC} ${DIM}v${VERSION}${NC}"
  echo -e "${DIM}─────────────────────────────────────────────${NC}"
  echo -e "  Target: ${BOLD}${COLLAB_AUDIT_TARGET}${NC}"
  [ -n "$COLLAB_AUDIT_PERMISSION" ] && echo -e "  Permission: ${BOLD}${COLLAB_AUDIT_PERMISSION}${NC}"
  echo ""

  echo -e "${DIM}Fetching repos...${NC}"
  local repo_list
  repo_list=$(gh_repos "$COLLAB_AUDIT_TARGET" --json nameWithOwner --source --no-archived --limit "${COLLAB_AUDIT_LIMIT:-$GH_ALL}" \
    | jq -r '.[].nameWithOwner') || die "Failed to list repos"
  echo ""

  skip_init
  local total_repos=0 repos_with_collabs=0 total_collabs=0

  while IFS= read -r nwo; do
    [ -z "$nwo" ] && continue
    total_repos=$((total_repos + 1))

    local query="affiliation=outside&per_page=100"
    [ -n "$COLLAB_AUDIT_PERMISSION" ] && query="${query}&permission=${COLLAB_AUDIT_PERMISSION}"

    local collabs_json
    collabs_json=$(gh_paginate "$nwo" "repos/${nwo}/collaborators?${query}" </dev/null) || continue

    local collab_count
    collab_count=$(echo "$collabs_json" | jq 'if type == "array" then length else 0 end')

    if [ "$collab_count" -eq 0 ]; then
      $VERBOSE && echo -e "  ${DIM}${nwo}: no outside collaborators${NC}"
      continue
    fi

    repos_with_collabs=$((repos_with_collabs + 1))
    total_collabs=$((total_collabs + collab_count))

    echo -e "  ${BOLD}${nwo}${NC} ${DIM}(${collab_count} collaborators)${NC}"

    echo "$collabs_json" | jq -c '.[]' | while IFS= read -r collab; do
      local login role_name
      login=$(echo "$collab" | jq -r '.login')
      role_name=$(echo "$collab" | jq -r '.role_name // "unknown"')

      local perm_color
      case "$role_name" in
        admin) perm_color="$RED" ;;
        write|maintain) perm_color="$YELLOW" ;;
        *)     perm_color="$DIM" ;;
      esac

      echo -e "    ${perm_color}${role_name}${NC}\t${login}"
    done
    echo ""
  done <<< "$repo_list"

  echo -e "${DIM}─────────────────────────────────────────────${NC}"
  echo -e "${BOLD}Summary:${NC}"
  echo -e "  Repos scanned:            ${BOLD}${total_repos}${NC}"
  echo -e "  Repos with collaborators: ${BOLD}${repos_with_collabs}${NC}"
  echo -e "  Total collaborators:      ${BOLD}${total_collabs}${NC}"
  print_skips
  echo ""
}

# =============================================================================
# COMMAND: repo-template
# =============================================================================

# ── Defaults ─────────────────────────────────────────────────────────────────
REPO_TEMPLATE_FROM=""
REPO_TEMPLATE_TARGET=""
REPO_TEMPLATE_TARGET_TYPE=""
REPO_TEMPLATE_LANGUAGE=""
REPO_TEMPLATE_TOPIC=""
REPO_TEMPLATE_SYNC_SETTINGS=false
REPO_TEMPLATE_SYNC_LABELS=false
REPO_TEMPLATE_SYNC_PROTECTION=false

cmd_repo_template_usage() {
  cat <<EOF
${BOLD}github-helpers repo-template${NC} ${DIM}v${VERSION}${NC} — Sync settings from a template repo

${BOLD}USAGE${NC}
  github-helpers repo-template --from OWNER/REPO [options]

${BOLD}OPTIONS${NC}
  --from OWNER/REPO       Template repo to copy from (required)
  --user NAME             Target user (default: authenticated user)
  --org NAME              Target organization
  --language LANG         Filter target repos by language
  --topic TOPIC           Filter target repos by topic
  --sync-settings         Sync repo settings (wiki, issues, projects, etc.)
  --sync-labels           Sync issue labels
  --sync-protection       Sync branch protection rules
  --all                   Sync everything (settings + labels + protection)
  --dry-run               Preview changes without applying
  -y, --yes               Skip confirmation prompt
  -v, --verbose           Show detailed output
  -h, --help              Show this help

${BOLD}EXAMPLES${NC}
  github-helpers repo-template --from myuser/template --sync-labels --dry-run
  github-helpers repo-template --from myuser/template --all --org my-company
  github-helpers repo-template --from myuser/template --sync-settings --topic typescript
EOF
  exit 0
}

cmd_repo_template_parse_args() {
  while [ $# -gt 0 ]; do
    case "$1" in
      --from)            need_arg "--from" "${2:-}"; REPO_TEMPLATE_FROM="$2"; shift 2 ;;
      --user)            need_arg "--user" "${2:-}"; REPO_TEMPLATE_TARGET="$2"; REPO_TEMPLATE_TARGET_TYPE="user"; shift 2 ;;
      --org)             need_arg "--org" "${2:-}"; REPO_TEMPLATE_TARGET="$2"; REPO_TEMPLATE_TARGET_TYPE="org"; shift 2 ;;
      --language)        need_arg "--language" "${2:-}"; REPO_TEMPLATE_LANGUAGE="$2"; shift 2 ;;
      --topic)           need_arg "--topic" "${2:-}"; REPO_TEMPLATE_TOPIC="$2"; shift 2 ;;
      --sync-settings)   REPO_TEMPLATE_SYNC_SETTINGS=true; shift ;;
      --sync-labels)     REPO_TEMPLATE_SYNC_LABELS=true; shift ;;
      --sync-protection) REPO_TEMPLATE_SYNC_PROTECTION=true; shift ;;
      --all)             REPO_TEMPLATE_SYNC_SETTINGS=true; REPO_TEMPLATE_SYNC_LABELS=true; REPO_TEMPLATE_SYNC_PROTECTION=true; shift ;;
      --dry-run)         DRY_RUN=true; shift ;;
      -y|--yes)          AUTO_YES=true; shift ;;
      -v|--verbose)      VERBOSE=true; shift ;;
      -h|--help)         cmd_repo_template_usage ;;
      *) die "repo-template: unknown option: $1" ;;
    esac
  done

  [ -z "$REPO_TEMPLATE_FROM" ] && die "repo-template: --from is required"

  if ! $REPO_TEMPLATE_SYNC_SETTINGS && ! $REPO_TEMPLATE_SYNC_LABELS && ! $REPO_TEMPLATE_SYNC_PROTECTION; then
    die "repo-template: at least one --sync-* flag or --all is required"
  fi
}

cmd_repo_template_main() {
  cmd_repo_template_parse_args "$@"
  preflight_check

  echo -e "${BOLD}${CYAN}Repo Template${NC} ${DIM}v${VERSION}${NC}"
  echo -e "${DIM}─────────────────────────────────────────────${NC}"
  echo -e "  Template: ${BOLD}${REPO_TEMPLATE_FROM}${NC}"
  echo -e "  Sync:"
  $REPO_TEMPLATE_SYNC_SETTINGS   && echo -e "    ${BOLD}settings${NC}"
  $REPO_TEMPLATE_SYNC_LABELS     && echo -e "    ${BOLD}labels${NC}"
  $REPO_TEMPLATE_SYNC_PROTECTION && echo -e "    ${BOLD}branch protection${NC}"
  if $DRY_RUN; then
    echo -e "  Mode: ${YELLOW}DRY RUN${NC}"
  fi
  echo ""

  # Fetch template repo config
  echo -e "${DIM}Reading template repo...${NC}"

  local template_settings="" template_labels="" template_protection=""

  if $REPO_TEMPLATE_SYNC_SETTINGS; then
    template_settings=$(gh api "repos/${REPO_TEMPLATE_FROM}" --jq '{
      has_wiki, has_issues, has_projects, has_discussions,
      allow_auto_merge, delete_branch_on_merge, allow_squash_merge,
      allow_merge_commit, allow_rebase_merge
    }' 2>/dev/null) || die "Failed to fetch template settings"
    $VERBOSE && echo -e "  ${DIM}Settings loaded${NC}"
  fi

  if $REPO_TEMPLATE_SYNC_LABELS; then
    template_labels=$(gh api "repos/${REPO_TEMPLATE_FROM}/labels" --paginate 2>/dev/null) \
      || die "Failed to fetch template labels"
    local label_count
    label_count=$(echo "$template_labels" | jq 'length')
    $VERBOSE && echo -e "  ${DIM}${label_count} labels loaded${NC}"
  fi

  if $REPO_TEMPLATE_SYNC_PROTECTION; then
    local template_branch
    template_branch=$(gh api "repos/${REPO_TEMPLATE_FROM}" --jq '.default_branch' 2>/dev/null)
    template_protection=$(gh api "repos/${REPO_TEMPLATE_FROM}/branches/${template_branch}/protection" 2>/dev/null) || {
      echo -e "  ${YELLOW}Warning: template repo has no branch protection rules${NC}"
      REPO_TEMPLATE_SYNC_PROTECTION=false
    }
  fi
  echo ""

  # Get target repos
  if [ -z "$REPO_TEMPLATE_TARGET" ]; then
    REPO_TEMPLATE_TARGET=$(get_username)
    REPO_TEMPLATE_TARGET_TYPE="user"
  fi

  echo -e "  Target: ${BOLD}${REPO_TEMPLATE_TARGET}${NC}"
  echo ""

  local -a flags=("--json" "nameWithOwner" "--source" "--no-archived" "--limit" "$GH_ALL")
  [ -n "$REPO_TEMPLATE_LANGUAGE" ] && flags+=("--language" "$REPO_TEMPLATE_LANGUAGE")
  [ -n "$REPO_TEMPLATE_TOPIC" ]    && flags+=("--topic" "$REPO_TEMPLATE_TOPIC")

  local repo_list
  repo_list=$(gh_repos "$REPO_TEMPLATE_TARGET" "${flags[@]}" \
    | jq -r '.[].nameWithOwner') || die "Failed to list repos"

  # Exclude template repo itself
  repo_list=$(echo "$repo_list" | grep -v "^${REPO_TEMPLATE_FROM}$" || true)

  local total
  total=$(printf '%s\n' "$repo_list" | awk 'NF {n++} END {printf "%d", n + 0}')

  if [ "$total" -eq 0 ]; then
    echo -e "${GREEN}No target repos found.${NC}"
    exit 0
  fi

  echo -e "Found ${BOLD}${total}${NC} target repos"
  echo ""

  if ! $DRY_RUN; then
    printf '%s\n' "$repo_list" | sed '/^$/d; s/^/  /'
    echo ""
  fi
  if ! confirm "Apply template to ${total} repos?"; then
    echo "Cancelled."
    exit 0
  fi
  echo ""

  while IFS= read -r nwo; do
    [ -z "$nwo" ] && continue
    echo -e "  ${BOLD}${nwo}${NC}"

    # Sync settings
    if $REPO_TEMPLATE_SYNC_SETTINGS; then
      if $DRY_RUN; then
        echo -e "    ${YELLOW}WOULD SYNC${NC} settings"
      else
        if gh api -X PATCH "repos/${nwo}" --input - <<< "$template_settings" &>/dev/null; then
          echo -e "    ${GREEN}SYNCED${NC} settings"
        else
          echo -e "    ${RED}FAILED${NC} settings"
        fi
      fi
    fi

    # Sync labels
    if $REPO_TEMPLATE_SYNC_LABELS; then
      if $DRY_RUN; then
        echo -e "    ${YELLOW}WOULD SYNC${NC} labels"
      else
        echo "$template_labels" | jq -c '.[]' | while IFS= read -r label; do
          local lname lcolor ldesc
          lname=$(echo "$label" | jq -r '.name')
          lcolor=$(echo "$label" | jq -r '.color')
          ldesc=$(echo "$label" | jq -r '.description // ""')

          # URL-encode label name for API path (spaces, special chars)
          local encoded_lname
          encoded_lname=$(printf '%s' "$lname" | jq -sRr @uri)

          # Try to update first, then create
          if ! gh api -X PATCH "repos/${nwo}/labels/${encoded_lname}" \
            -f color="$lcolor" -f description="$ldesc" &>/dev/null; then
            gh api -X POST "repos/${nwo}/labels" \
              -f name="$lname" -f color="$lcolor" -f description="$ldesc" &>/dev/null || true
          fi
        done
        echo -e "    ${GREEN}SYNCED${NC} labels"
      fi
    fi

    # Sync branch protection
    if $REPO_TEMPLATE_SYNC_PROTECTION; then
      local target_branch
      target_branch=$(gh api "repos/${nwo}" --jq '.default_branch' 2>/dev/null) || {
        echo -e "    ${RED}FAILED${NC} branch protection (repository could not be read)"
        continue
      }

      if $DRY_RUN; then
        echo -e "    ${YELLOW}WOULD SYNC${NC} branch protection (${target_branch})"
      else
        local prot_payload
        prot_payload=$(echo "$template_protection" | jq '{
          required_pull_request_reviews: (if .required_pull_request_reviews then {
            required_approving_review_count: .required_pull_request_reviews.required_approving_review_count,
            dismiss_stale_reviews: .required_pull_request_reviews.dismiss_stale_reviews
          } else null end),
          required_status_checks: (if .required_status_checks then {
            strict: .required_status_checks.strict,
            contexts: .required_status_checks.contexts
          } else null end),
          enforce_admins: .enforce_admins.enabled,
          restrictions: null,
          allow_force_pushes: .allow_force_pushes.enabled,
          allow_deletions: .allow_deletions.enabled
        }')

        if gh api -X PUT "repos/${nwo}/branches/${target_branch}/protection" --input - <<< "$prot_payload" &>/dev/null; then
          echo -e "    ${GREEN}SYNCED${NC} branch protection (${target_branch})"
        else
          echo -e "    ${RED}FAILED${NC} branch protection"
        fi
      fi
    fi
  done <<< "$repo_list"

  echo ""
  if $DRY_RUN; then
    echo -e "${YELLOW}DRY RUN — no changes were applied.${NC}"
  else
    echo -e "${GREEN}Done!${NC}"
  fi
}

# =============================================================================
# COMMAND: pr-cleanup
# =============================================================================

# ── Defaults ─────────────────────────────────────────────────────────────────
PR_CLEANUP_TARGET=""
PR_CLEANUP_TARGET_TYPE=""
PR_CLEANUP_REPO=""
PR_CLEANUP_DAYS=90
PR_CLEANUP_DRAFT_ONLY=false
PR_CLEANUP_CLOSE=false
PR_CLEANUP_COMMENT=""
PR_CLEANUP_DELETE_BRANCH=false

cmd_pr_cleanup_usage() {
  cat <<EOF
${BOLD}github-helpers pr-cleanup${NC} ${DIM}v${VERSION}${NC} — Find and close abandoned pull requests

${BOLD}USAGE${NC}
  github-helpers pr-cleanup [options]

${BOLD}OPTIONS${NC}
  --repo OWNER/REPO       Single repo
  --user NAME             Target user (default: authenticated user)
  --org NAME              Target organization
  --days N                Days without activity (default: 90)
  --draft-only            Only target draft PRs
  --close                 Close abandoned PRs
  --comment TEXT           Comment before closing (requires --close)
  --delete-branch         Delete head branch after closing
  --dry-run               Preview actions without applying
  -y, --yes               Skip confirmation prompt
  -v, --verbose           Show detailed output
  -h, --help              Show this help

${BOLD}EXAMPLES${NC}
  github-helpers pr-cleanup --repo myuser/myrepo --days 60
  github-helpers pr-cleanup --org my-company --draft-only --days 30
  github-helpers pr-cleanup --repo myuser/myrepo --close --delete-branch --dry-run
EOF
  exit 0
}

cmd_pr_cleanup_parse_args() {
  while [ $# -gt 0 ]; do
    case "$1" in
      --repo)           need_arg "--repo" "${2:-}"; PR_CLEANUP_REPO="$2"; shift 2 ;;
      --user)           need_arg "--user" "${2:-}"; PR_CLEANUP_TARGET="$2"; PR_CLEANUP_TARGET_TYPE="user"; shift 2 ;;
      --org)            need_arg "--org" "${2:-}"; PR_CLEANUP_TARGET="$2"; PR_CLEANUP_TARGET_TYPE="org"; shift 2 ;;
      --days)           need_arg "--days" "${2:-}"; PR_CLEANUP_DAYS="$2"; shift 2 ;;
      --draft-only)     PR_CLEANUP_DRAFT_ONLY=true; shift ;;
      --close)          PR_CLEANUP_CLOSE=true; shift ;;
      --comment)        need_arg "--comment" "${2:-}"; PR_CLEANUP_COMMENT="$2"; shift 2 ;;
      --delete-branch)  PR_CLEANUP_DELETE_BRANCH=true; shift ;;
      --dry-run)        DRY_RUN=true; shift ;;
      -y|--yes)         AUTO_YES=true; shift ;;
      -v|--verbose)     VERBOSE=true; shift ;;
      -h|--help)        cmd_pr_cleanup_usage ;;
      *) die "pr-cleanup: unknown option: $1" ;;
    esac
  done
}

# cmd_pr_cleanup_collect <nwo> <cutoff> <out> — appends the stale pull requests,
# "nwo<TAB>number<TAB>last activity<TAB>draft<TAB>own branch<TAB>head commit<TAB>head branch<TAB>title".
# A fork's branch may share its name with one of this repository's: it is not
# an own branch, and never deleted.
cmd_pr_cleanup_collect() {
  local nwo="$1" cutoff="$2" out="$3" json
  json=$(gh_list "$nwo" pr list --repo "$nwo" --state open \
    --json number,title,updatedAt,isDraft,headRefName,headRefOid,isCrossRepository --limit "$GH_ALL" </dev/null) || return 0
  printf '%s' "$json" | jq -r --arg nwo "$nwo" --arg cutoff "$cutoff" --argjson draft "$PR_CLEANUP_DRAFT_ONLY" '
    .[] | select(.updatedAt < $cutoff) | select(($draft | not) or .isDraft == true)
    | [$nwo, (.number | tostring), .updatedAt[:10], (.isDraft == true | tostring),
       (.isCrossRepository == false | tostring), (.headRefOid // "-"), .headRefName, .title] | @tsv' >> "$out"
}

cmd_pr_cleanup_main() {
  cmd_pr_cleanup_parse_args "$@"
  preflight_check

  echo -e "${BOLD}${CYAN}PR Cleanup${NC} ${DIM}v${VERSION}${NC}"
  echo -e "${DIM}─────────────────────────────────────────────${NC}"
  echo -e "  Stale after: ${BOLD}${PR_CLEANUP_DAYS}${NC} days"
  $PR_CLEANUP_DRAFT_ONLY && echo -e "  Filter:      ${BOLD}draft only${NC}"
  if $PR_CLEANUP_CLOSE; then
    echo -e "  Action:      ${YELLOW}close${NC}"
    $PR_CLEANUP_DELETE_BRANCH && echo -e "  Branches:    ${YELLOW}delete${NC}"
  else
    echo -e "  Action:      ${BOLD}list only${NC}"
  fi
  if $DRY_RUN; then
    echo -e "  Mode:        ${YELLOW}DRY RUN${NC}"
  fi
  echo ""

  local cutoff
  cutoff=$(cutoff_date "$PR_CLEANUP_DAYS" days)

  local repo_list
  if [ -n "$PR_CLEANUP_REPO" ]; then
    repo_list="$PR_CLEANUP_REPO"
  else
    if [ -z "$PR_CLEANUP_TARGET" ]; then
      PR_CLEANUP_TARGET=$(get_username)
      PR_CLEANUP_TARGET_TYPE="user"
    fi
    echo -e "  Target: ${BOLD}${PR_CLEANUP_TARGET}${NC}"
    echo ""
    echo -e "${DIM}Fetching repos...${NC}"
    repo_list=$(gh_repos "$PR_CLEANUP_TARGET" --json nameWithOwner --source --no-archived --limit "$GH_ALL" \
      | jq -r '.[].nameWithOwner') || die "Failed to list repos"
  fi
  echo ""

  skip_init
  local list_file nwo number updated draft own sha branch title draft_label
  list_file=$(tmp_new)
  while IFS= read -r nwo; do
    [ -z "$nwo" ] && continue
    cmd_pr_cleanup_collect "$nwo" "$cutoff" "$list_file"
  done <<< "$repo_list"

  # The whole list first: the prompt is about these pull requests and no other.
  local n_branches=0
  while IFS= read -r nwo; do
    [ -z "$nwo" ] && continue
    echo -e "  ${BOLD}${nwo}${NC}"
    while IFS=$'\t' read -r _ number updated draft own sha branch title; do
      draft_label=""
      [ "$draft" = "true" ] && draft_label=" ${DIM}[draft]${NC}"
      if $PR_CLEANUP_CLOSE && $DRY_RUN; then
        echo -e "    ${YELLOW}WOULD CLOSE${NC} #${number}${draft_label} ${DIM}(${updated})${NC} ${title}"
      else
        echo -e "    ${DIM}#${number}${NC}${draft_label} ${title} ${DIM}(last activity ${updated})${NC}"
      fi
      if $PR_CLEANUP_CLOSE && $PR_CLEANUP_DELETE_BRANCH && $own; then
        n_branches=$((n_branches + 1))
        if $DRY_RUN; then
          echo -e "      ${YELLOW}WOULD DELETE${NC} branch ${branch}"
        else
          echo -e "      ${DIM}and its branch ${branch}${NC}"
        fi
      fi
    done < <(awk -F'\t' -v r="$nwo" '$1 == r' "$list_file")
  done <<< "$repo_list"
  echo ""
  print_skips

  local total closed=0 fail=0 rc prompt
  total=$(count_lines "$list_file")
  if $DRY_RUN; then
    echo -e "${YELLOW}DRY RUN — no changes were applied.${NC}"
    exit 0
  fi
  if ! $PR_CLEANUP_CLOSE || [ "$total" -eq 0 ]; then
    echo -e "${GREEN}Done!${NC} ${total} stale"
    exit 0
  fi
  prompt="Close ${total} stale PR(s)"
  [ "$n_branches" -gt 0 ] && prompt="${prompt} and delete ${n_branches} branch(es)"
  if ! confirm "${prompt}?"; then
    echo "Cancelled."
    exit 0
  fi

  skip_init
  while IFS=$'\t' read -r nwo number updated draft own sha branch title; do
    if [ -n "$PR_CLEANUP_COMMENT" ]; then
      gh pr comment "$number" --repo "$nwo" --body "$PR_CLEANUP_COMMENT" &>/dev/null </dev/null \
        || warn "${nwo}#${number}: comment not posted"
    fi
    if ! gh pr close "$number" --repo "$nwo" &>/dev/null </dev/null; then
      fail=$((fail + 1))
      echo -e "  ${RED}FAILED${NC} ${nwo}#${number} ${title}"
      continue
    fi
    closed=$((closed + 1))
    echo -e "  ${GREEN}CLOSED${NC} ${nwo}#${number} ${DIM}(${updated})${NC} ${title}"
    $PR_CLEANUP_DELETE_BRANCH || continue
    if ! $own; then
      echo -e "    ${DIM}branch ${branch} is in a fork, left alone${NC}"
      continue
    fi
    rc=0
    cmd_branches_delete "$nwo" "$branch" "$sha" || rc=$?
    case "$rc" in
      0) echo -e "    ${GREEN}DELETED${NC} branch ${branch}" ;;
      2) echo -e "    ${YELLOW}KEPT${NC}    branch ${branch} ${DIM}(moved since it was listed)${NC}" ;;
      *) echo -e "    ${RED}FAILED${NC}  branch ${branch} not deleted" ;;
    esac
  done < "$list_file"

  echo ""
  print_skips
  echo -e "${GREEN}Done!${NC} Closed: ${BOLD}${closed}${NC}, Failed: ${BOLD}${fail}${NC}"
}

# =============================================================================
# COMMAND: activity-report
# =============================================================================

# ── Defaults ─────────────────────────────────────────────────────────────────
ACTIVITY_REPORT_TARGET=""
ACTIVITY_REPORT_TARGET_TYPE=""
ACTIVITY_REPORT_SINCE=""
ACTIVITY_REPORT_UNTIL=""
ACTIVITY_REPORT_FORMAT="text"

cmd_activity_report_usage() {
  cat <<EOF
${BOLD}github-helpers activity-report${NC} ${DIM}v${VERSION}${NC} — Generate activity summary for a period

${BOLD}USAGE${NC}
  github-helpers activity-report [options]

${BOLD}OPTIONS${NC}
  --user NAME             Target user (default: authenticated user)
  --org NAME              Target organization
  --since DATE            Start date YYYY-MM-DD (default: 30 days ago)
  --until DATE            End date YYYY-MM-DD (default: today)
  --format FORMAT         Output: text, json, csv (default: text)
  -h, --help              Show this help

${BOLD}EXAMPLES${NC}
  github-helpers activity-report
  github-helpers activity-report --org my-company --since 2025-01-01
  github-helpers activity-report --since 2025-06-01 --until 2025-06-30 --format json
  github-helpers activity-report --user octocat --format csv
EOF
  exit 0
}

cmd_activity_report_parse_args() {
  while [ $# -gt 0 ]; do
    case "$1" in
      --user)    need_arg "--user" "${2:-}"; ACTIVITY_REPORT_TARGET="$2"; ACTIVITY_REPORT_TARGET_TYPE="user"; shift 2 ;;
      --org)     need_arg "--org" "${2:-}"; ACTIVITY_REPORT_TARGET="$2"; ACTIVITY_REPORT_TARGET_TYPE="org"; shift 2 ;;
      --since)   need_arg "--since" "${2:-}"; ACTIVITY_REPORT_SINCE="$2"; shift 2 ;;
      --until)   need_arg "--until" "${2:-}"; ACTIVITY_REPORT_UNTIL="$2"; shift 2 ;;
      --format)  need_arg "--format" "${2:-}"; ACTIVITY_REPORT_FORMAT="$2"; shift 2 ;;
      -h|--help) cmd_activity_report_usage ;;
      *) die "activity-report: unknown option: $1" ;;
    esac
  done
}

# cmd_activity_report_count <search qualifiers> — "<count> <incomplete>". A
# failed search is an error: printing 0 for it would be a false report. One that
# GitHub cut short answers a count too low, with incomplete_results set.
cmd_activity_report_count() {
  gh_api_retry "search/issues?q=$1&per_page=1" \
    --jq '"\(.total_count) \(.incomplete_results == true)"' 2>/dev/null \
    || die "activity-report: GitHub search failed (rate limit, or no access)"
}

cmd_activity_report_main() {
  cmd_activity_report_parse_args "$@"
  preflight_check

  if [ -z "$ACTIVITY_REPORT_TARGET" ]; then
    ACTIVITY_REPORT_TARGET=$(get_username)
    ACTIVITY_REPORT_TARGET_TYPE="user"
  fi

  # Default dates
  if [ -z "$ACTIVITY_REPORT_SINCE" ]; then
    if [[ "$OSTYPE" == "darwin"* ]]; then
      ACTIVITY_REPORT_SINCE=$(date -v-30d +"%Y-%m-%d")
    else
      ACTIVITY_REPORT_SINCE=$(date -d "30 days ago" +"%Y-%m-%d")
    fi
  fi
  [ -z "$ACTIVITY_REPORT_UNTIL" ] && ACTIVITY_REPORT_UNTIL=$(date +"%Y-%m-%d")

  if [ "$ACTIVITY_REPORT_FORMAT" = "text" ]; then
    echo -e "${BOLD}${CYAN}Activity Report${NC} ${DIM}v${VERSION}${NC}"
    echo -e "${DIM}─────────────────────────────────────────────${NC}"
    echo -e "  Target: ${BOLD}${ACTIVITY_REPORT_TARGET}${NC}"
    echo -e "  Period: ${BOLD}${ACTIVITY_REPORT_SINCE}${NC} → ${BOLD}${ACTIVITY_REPORT_UNTIL}${NC}"
    echo ""
    echo -e "${DIM}Fetching activity data...${NC}"
  fi

  # Build search qualifier
  local search_target
  if [ "$ACTIVITY_REPORT_TARGET_TYPE" = "org" ]; then
    search_target="org:${ACTIVITY_REPORT_TARGET}"
  else
    search_target="author:${ACTIVITY_REPORT_TARGET}"
  fi

  # Count repos (total + active)
  local repos_json
  repos_json=$(gh_repos "$ACTIVITY_REPORT_TARGET" --json nameWithOwner,pushedAt --source --no-archived --limit "$GH_ALL") \
    || die "activity-report: failed to list repos"
  # Only the last push is known. One after the period hides whether there was
  # another inside it: such a repo is counted apart, not as active.
  local total_repos active_repos later_repos partial=false cut
  total_repos=$(echo "$repos_json" | jq 'length')
  active_repos=$(echo "$repos_json" | jq --arg since "${ACTIVITY_REPORT_SINCE}T00:00:00Z" --arg until "${ACTIVITY_REPORT_UNTIL}T23:59:59Z" \
    '[.[] | select((.pushedAt // "") >= $since and .pushedAt <= $until)] | length')
  later_repos=$(echo "$repos_json" | jq --arg until "${ACTIVITY_REPORT_UNTIL}T23:59:59Z" \
    '[.[] | select((.pushedAt // "") > $until)] | length')

  # PRs opened
  local prs_opened
  prs_opened=$(cmd_activity_report_count "${search_target}+is:pr+created:${ACTIVITY_REPORT_SINCE}..${ACTIVITY_REPORT_UNTIL}") || exit 1
  cut="${prs_opened#* }"; prs_opened="${prs_opened%% *}"
  if [ "$cut" = true ]; then partial=true; fi

  # PRs merged
  local prs_merged
  prs_merged=$(cmd_activity_report_count "${search_target}+is:pr+is:merged+merged:${ACTIVITY_REPORT_SINCE}..${ACTIVITY_REPORT_UNTIL}") || exit 1
  cut="${prs_merged#* }"; prs_merged="${prs_merged%% *}"
  if [ "$cut" = true ]; then partial=true; fi

  # Issues opened
  local issues_opened
  issues_opened=$(cmd_activity_report_count "${search_target}+is:issue+created:${ACTIVITY_REPORT_SINCE}..${ACTIVITY_REPORT_UNTIL}") || exit 1
  cut="${issues_opened#* }"; issues_opened="${issues_opened%% *}"
  if [ "$cut" = true ]; then partial=true; fi

  # Issues closed
  local issues_closed
  issues_closed=$(cmd_activity_report_count "${search_target}+is:issue+is:closed+closed:${ACTIVITY_REPORT_SINCE}..${ACTIVITY_REPORT_UNTIL}") || exit 1
  cut="${issues_closed#* }"; issues_closed="${issues_closed%% *}"
  if [ "$cut" = true ]; then partial=true; fi

  if $partial; then
    warn "activity-report: GitHub search timed out, the pull request and issue counts are too low — run it again"
  fi

  case "$ACTIVITY_REPORT_FORMAT" in
    json)
      jq -n \
        --arg target "$ACTIVITY_REPORT_TARGET" \
        --arg since "$ACTIVITY_REPORT_SINCE" \
        --arg until "$ACTIVITY_REPORT_UNTIL" \
        --argjson total_repos "$total_repos" \
        --argjson active_repos "$active_repos" \
        --argjson later_repos "$later_repos" \
        --argjson partial "$partial" \
        --argjson prs_opened "$prs_opened" \
        --argjson prs_merged "$prs_merged" \
        --argjson issues_opened "$issues_opened" \
        --argjson issues_closed "$issues_closed" \
        '{
          target: $target,
          period: { since: $since, until: $until },
          repos: { total: $total_repos, active: $active_repos, pushed_later: $later_repos },
          pull_requests: { opened: $prs_opened, merged: $prs_merged },
          issues: { opened: $issues_opened, closed: $issues_closed },
          incomplete_results: $partial
        }'
      ;;
    csv)
      echo "metric,value"
      echo "target,${ACTIVITY_REPORT_TARGET}"
      echo "period_since,${ACTIVITY_REPORT_SINCE}"
      echo "period_until,${ACTIVITY_REPORT_UNTIL}"
      echo "total_repos,${total_repos}"
      echo "active_repos,${active_repos}"
      echo "prs_opened,${prs_opened}"
      echo "prs_merged,${prs_merged}"
      echo "issues_opened,${issues_opened}"
      echo "issues_closed,${issues_closed}"
      echo "repos_pushed_later,${later_repos}"
      echo "incomplete_results,${partial}"
      ;;
    text)
      echo ""
      echo -e "  ${BOLD}Repositories${NC}"
      echo -e "    Total:          ${BOLD}${total_repos}${NC}"
      echo -e "    Active:         ${BOLD}${active_repos}${NC} ${DIM}(last push during period)${NC}"
      if [ "$later_repos" -gt 0 ]; then
        echo -e "    Pushed later:   ${BOLD}${later_repos}${NC} ${DIM}(GitHub no longer says whether they were active in the period)${NC}"
      fi
      echo ""
      echo -e "  ${BOLD}Pull Requests${NC}"
      echo -e "    Opened:         ${BOLD}${prs_opened}${NC}"
      echo -e "    Merged:         ${BOLD}${prs_merged}${NC}"
      echo ""
      echo -e "  ${BOLD}Issues${NC}"
      echo -e "    Opened:         ${BOLD}${issues_opened}${NC}"
      echo -e "    Closed:         ${BOLD}${issues_closed}${NC}"
      echo ""
      ;;
    *) die "activity-report: unknown format: ${ACTIVITY_REPORT_FORMAT} (use text, json, or csv)" ;;
  esac
}

# =============================================================================
# COMMAND: sync-forks
# =============================================================================

# ── Defaults ─────────────────────────────────────────────────────────────────
SYNC_FORKS_TARGET=""
SYNC_FORKS_TARGET_TYPE=""
SYNC_FORKS_REPO=""
SYNC_FORKS_BRANCH=""
SYNC_FORKS_LIMIT=1000

cmd_sync_forks_usage() {
  cat <<EOF
${BOLD}github-helpers sync-forks${NC} ${DIM}v${VERSION}${NC} — Update your forks from their upstream

${BOLD}USAGE${NC}
  github-helpers sync-forks [options]

${BOLD}OPTIONS${NC}
  --user NAME             Target user (default: authenticated user)
  --org NAME              Target organization
  --repo OWNER/NAME       Sync a single fork
  --branch NAME           Branch to sync (default: each fork's default branch)
  --limit N               Max forks to examine (default: ${SYNC_FORKS_LIMIT})
  --dry-run               Show what would be synced, change nothing
  -v, --verbose           Also list forks that are already up to date
  -h, --help              Show this help

${BOLD}RESULTS${NC}
  SYNCED      Fast-forwarded (or merged) from the upstream
  UP-TO-DATE  Already level with the upstream — no request sent
  CONFLICT    Upstream cannot be merged automatically; resolve it locally
  SKIPPED     Archived fork, or the upstream is gone or private

${BOLD}EXAMPLES${NC}
  github-helpers sync-forks --dry-run
  github-helpers sync-forks
  github-helpers sync-forks --repo me/my-fork --branch main
  github-helpers sync-forks --org my-company --limit 50

${BOLD}NOTE${NC}
  This only fast-forwards or merges FROM the upstream, so it never discards
  your work and needs no confirmation. Use --dry-run to preview.
EOF
  exit 0
}

cmd_sync_forks_parse_args() {
  while [ $# -gt 0 ]; do
    case "$1" in
      --user)       need_arg "--user" "${2:-}"; SYNC_FORKS_TARGET="$2"; SYNC_FORKS_TARGET_TYPE="user"; shift 2 ;;
      --org)        need_arg "--org" "${2:-}"; SYNC_FORKS_TARGET="$2"; SYNC_FORKS_TARGET_TYPE="org"; shift 2 ;;
      --repo)       need_arg "--repo" "${2:-}"; SYNC_FORKS_REPO="$2"; shift 2 ;;
      --branch)     need_arg "--branch" "${2:-}"; SYNC_FORKS_BRANCH="$2"; shift 2 ;;
      --limit)      need_arg "--limit" "${2:-}"; SYNC_FORKS_LIMIT="$2"; shift 2 ;;
      --dry-run)    DRY_RUN=true; shift ;;
      -y|--yes)     AUTO_YES=true; shift ;;
      -v|--verbose) VERBOSE=true; shift ;;
      -h|--help)    cmd_sync_forks_usage ;;
      *) die "sync-forks: unknown option: $1" ;;
    esac
  done

  [[ "$SYNC_FORKS_LIMIT" =~ ^[0-9]+$ ]] || die "sync-forks: --limit must be a whole number"
  if [ -n "$SYNC_FORKS_REPO" ] && [[ "$SYNC_FORKS_REPO" != */* ]]; then
    die "sync-forks: --repo must be OWNER/NAME"
  fi
}

# cmd_sync_forks_one <nwo> <branch> -> "<STATUS>\t<detail>"
cmd_sync_forks_one() {
  local nwo="$1" branch="$2" body rc=0 errfile err merge_type
  errfile=$(mktemp)
  body=$(gh_api_retry --method POST "repos/${nwo}/merge-upstream" -f branch="$branch" 2>"$errfile") || rc=$?
  err=$(cat "$errfile" 2>/dev/null || true)
  rm -f "$errfile"

  if [ "$rc" -eq 0 ]; then
    merge_type=$(printf '%s' "$body" | jq -r '.merge_type // "unknown"' 2>/dev/null || echo unknown)
    case "$merge_type" in
      none) printf 'UP-TO-DATE\talready level with upstream\n' ;;
      *)    printf 'SYNCED\t%s on %s\n' "$merge_type" "$branch" ;;
    esac
    return 0
  fi

  case "$err" in
    *"HTTP 409"*|*[Cc]onflict*) printf 'CONFLICT\tmerge conflict on %s — resolve locally\n' "$branch" ;;
    *"HTTP 422"*)               printf 'CONFLICT\tnot fast-forwardable on %s\n' "$branch" ;;
    *"HTTP 404"*)               printf 'SKIPPED\tbranch %s or upstream not found\n' "$branch" ;;
    *"HTTP 403"*)               printf 'SKIPPED\tno write access\n' ;;
    *)                          printf 'SKIPPED\tmerge-upstream failed\n' ;;
  esac
}

cmd_sync_forks_main() {
  cmd_sync_forks_parse_args "$@"
  preflight_check
  skip_init

  if [ -z "$SYNC_FORKS_TARGET" ]; then
    SYNC_FORKS_TARGET=$(get_username)
    SYNC_FORKS_TARGET_TYPE="user"
  fi

  header "Sync Forks"
  if [ -n "$SYNC_FORKS_REPO" ]; then
    echo -e "  Repo:   ${BOLD}${SYNC_FORKS_REPO}${NC}"
  else
    echo -e "  Target: ${BOLD}${SYNC_FORKS_TARGET}${NC}"
  fi
  [ -n "$SYNC_FORKS_BRANCH" ] && echo -e "  Branch: ${BOLD}${SYNC_FORKS_BRANCH}${NC}"
  $DRY_RUN && echo -e "  Mode:   ${YELLOW}DRY RUN${NC}"
  echo ""

  local meta_file
  meta_file=$(tmp_new)

  if [ -n "$SYNC_FORKS_REPO" ]; then
    # Single repo: same 15-column shape as cmd_forks_fetch_meta, columns 1-6 only.
    local one
    one=$(gh_api_try "$SYNC_FORKS_REPO" "repos/${SYNC_FORKS_REPO}") || {
      print_skips; die "sync-forks: cannot read ${SYNC_FORKS_REPO}"
    }
    printf '%s' "$one" | jq -r '[
      .full_name,
      (.parent.full_name // ""),
      (.parent.default_branch // ""),
      "",
      (.default_branch // ""),
      "",
      (.archived | tostring), "false", "false", "0", "0", "0", "", "", "0"
    ] | @tsv' > "$meta_file"
  else
    echo -e "${DIM}Fetching forks...${NC}"
    cmd_forks_fetch_meta "$SYNC_FORKS_TARGET" "$SYNC_FORKS_LIMIT" > "$meta_file"
  fi

  local total
  total=$(count_lines "$meta_file")
  if [ "$total" -eq 0 ]; then
    echo -e "${GREEN}No forks found.${NC}"
    print_skips
    exit 0
  fi
  echo -e "Found ${BOLD}${total}${NC} fork(s)"
  echo ""

  local synced=0 uptodate=0 conflict=0 skipped=0
  local nwo parent parent_ref parent_oid fork_ref fork_oid archived locked empty \
        stars forks watchers pushed created disk branch status detail
  while IFS=$'\x1f' read -r nwo parent parent_ref parent_oid fork_ref fork_oid \
                          archived locked empty stars forks watchers pushed created disk; do
    [ -z "$nwo" ] && continue

    if [ "$archived" = "true" ]; then
      skip_note "$nwo" "archived — read-only"; skipped=$((skipped + 1))
      echo -e "  ${DIM}SKIPPED   ${nwo} (archived)${NC}"
      continue
    fi
    if [ -z "$parent" ]; then
      skip_note "$nwo" "upstream unavailable (deleted or private)"; skipped=$((skipped + 1))
      echo -e "  ${DIM}SKIPPED   ${nwo} (no upstream)${NC}"
      continue
    fi

    branch="${SYNC_FORKS_BRANCH:-$fork_ref}"
    if [ -z "$branch" ]; then
      skip_note "$nwo" "no default branch (empty repo)"; skipped=$((skipped + 1))
      echo -e "  ${DIM}SKIPPED   ${nwo} (empty)${NC}"
      continue
    fi

    # Phase 1 already gave us both head oids: when they match on the default
    # branch there is nothing to do and no request is worth sending.
    if [ -z "$SYNC_FORKS_BRANCH" ] && [ -n "$parent_oid" ] && [ "$parent_oid" = "$fork_oid" ]; then
      uptodate=$((uptodate + 1))
      $VERBOSE && echo -e "  ${DIM}UP-TO-DATE ${nwo}${NC}"
      continue
    fi

    if $DRY_RUN; then
      echo -e "  ${YELLOW}WOULD SYNC${NC} ${nwo} ${DIM}(${branch} <- ${parent})${NC}"
      synced=$((synced + 1))
      continue
    fi

    IFS=$'\t' read -r status detail < <(cmd_sync_forks_one "$nwo" "$branch")
    case "$status" in
      SYNCED)     synced=$((synced + 1));    echo -e "  ${GREEN}SYNCED${NC}     ${nwo} ${DIM}(${detail})${NC}" ;;
      UP-TO-DATE) uptodate=$((uptodate + 1)); $VERBOSE && echo -e "  ${DIM}UP-TO-DATE ${nwo}${NC}" ;;
      CONFLICT)   conflict=$((conflict + 1)); echo -e "  ${RED}CONFLICT${NC}   ${nwo} ${DIM}(${detail})${NC}" ;;
      *)          skipped=$((skipped + 1));  skip_note "$nwo" "$detail"
                  echo -e "  ${DIM}SKIPPED   ${nwo} (${detail})${NC}" ;;
    esac
  done < <(tsv_fields < "$meta_file")

  echo ""
  if $DRY_RUN; then
    echo -e "${YELLOW}DRY RUN — nothing was synced.${NC}"
    echo -e "Would sync: ${BOLD}${synced}${NC}, Up to date: ${BOLD}${uptodate}${NC}, Skipped: ${BOLD}${skipped}${NC}"
  else
    echo -e "${GREEN}Done!${NC} Synced: ${BOLD}${synced}${NC}, Up to date: ${BOLD}${uptodate}${NC}, Conflicts: ${BOLD}${conflict}${NC}, Skipped: ${BOLD}${skipped}${NC}"
  fi
  print_skips
}
# =============================================================================
# COMMAND: cache-cleanup
# =============================================================================

# ── Defaults ─────────────────────────────────────────────────────────────────
CACHE_CLEANUP_TARGET=""
CACHE_CLEANUP_TARGET_TYPE=""
CACHE_CLEANUP_REPO=""
CACHE_CLEANUP_OLDER_THAN=""
CACHE_CLEANUP_KEY=""
CACHE_CLEANUP_REF=""
CACHE_CLEANUP_LARGER_THAN=""
CACHE_CLEANUP_KEEP=""
CACHE_CLEANUP_LIMIT=200

cmd_cache_cleanup_usage() {
  cat <<EOF
${BOLD}github-helpers cache-cleanup${NC} ${DIM}v${VERSION}${NC} — Purge GitHub Actions caches

${BOLD}USAGE${NC}
  github-helpers cache-cleanup [options]

${BOLD}OPTIONS${NC}
  --user NAME             Target user (default: authenticated user)
  --org NAME              Target organization
  --repo OWNER/NAME       Single repository
  --older-than N          Caches not accessed for N days
  --key PATTERN           Cache key matches this regex
  --ref REF               Only caches for this ref (e.g. refs/heads/main)
  --larger-than SIZE      Caches at least this big (100MB, 1.5GiB, 500K)
  --keep N                Keep the N most recently accessed caches per repo
  --limit N               Max repos to scan (default: ${CACHE_CLEANUP_LIMIT})
  --dry-run               Show what would be deleted, delete nothing
  -y, --yes               Skip confirmation prompt
  -v, --verbose           List every cache, not just the totals
  -h, --help              Show this help

${BOLD}EXAMPLES${NC}
  github-helpers cache-cleanup --dry-run
  github-helpers cache-cleanup --older-than 30 -y
  github-helpers cache-cleanup --repo me/proj --keep 5
  github-helpers cache-cleanup --org my-company --larger-than 500MB --dry-run

${BOLD}NOTE${NC}
  Each repository has a 10 GB Actions cache quota; GitHub evicts the least
  recently used entries once it is full. Repos with Actions disabled are
  skipped, not treated as failures.
EOF
  exit 0
}

cmd_cache_cleanup_parse_args() {
  while [ $# -gt 0 ]; do
    case "$1" in
      --user)         need_arg "--user" "${2:-}"; CACHE_CLEANUP_TARGET="$2"; CACHE_CLEANUP_TARGET_TYPE="user"; shift 2 ;;
      --org)          need_arg "--org" "${2:-}"; CACHE_CLEANUP_TARGET="$2"; CACHE_CLEANUP_TARGET_TYPE="org"; shift 2 ;;
      --repo)         need_arg "--repo" "${2:-}"; CACHE_CLEANUP_REPO="$2"; shift 2 ;;
      --older-than)   need_arg "--older-than" "${2:-}"; CACHE_CLEANUP_OLDER_THAN="$2"; shift 2 ;;
      --key)          need_arg "--key" "${2:-}"; CACHE_CLEANUP_KEY="$2"; shift 2 ;;
      --ref)          need_arg "--ref" "${2:-}"; CACHE_CLEANUP_REF="$2"; shift 2 ;;
      --larger-than)  need_arg "--larger-than" "${2:-}"; CACHE_CLEANUP_LARGER_THAN="$2"; shift 2 ;;
      --keep)         need_arg "--keep" "${2:-}"; CACHE_CLEANUP_KEEP="$2"; shift 2 ;;
      --limit)        need_arg "--limit" "${2:-}"; CACHE_CLEANUP_LIMIT="$2"; shift 2 ;;
      --dry-run)      DRY_RUN=true; shift ;;
      -y|--yes)       AUTO_YES=true; shift ;;
      -v|--verbose)   VERBOSE=true; shift ;;
      -h|--help)      cmd_cache_cleanup_usage ;;
      *) die "cache-cleanup: unknown option: $1" ;;
    esac
  done

  [ -n "$CACHE_CLEANUP_OLDER_THAN" ] && { [[ "$CACHE_CLEANUP_OLDER_THAN" =~ ^[0-9]+$ ]] || die "cache-cleanup: --older-than must be a whole number of days"; }
  [ -n "$CACHE_CLEANUP_KEEP" ] && { [[ "$CACHE_CLEANUP_KEEP" =~ ^[0-9]+$ ]] || die "cache-cleanup: --keep must be a whole number"; }
  [[ "$CACHE_CLEANUP_LIMIT" =~ ^[0-9]+$ ]] || die "cache-cleanup: --limit must be a whole number"
  [ -n "$CACHE_CLEANUP_REPO" ] && [[ "$CACHE_CLEANUP_REPO" != */* ]] && die "cache-cleanup: --repo must be OWNER/NAME"
  if [ -n "$CACHE_CLEANUP_KEY" ]; then
    jq -n --arg p "$CACHE_CLEANUP_KEY" '"" | test($p)' >/dev/null 2>&1 \
      || die "cache-cleanup: --key is not a valid regex: ${CACHE_CLEANUP_KEY}"
  fi
  return 0
}

cmd_cache_cleanup_main() {
  cmd_cache_cleanup_parse_args "$@"
  preflight_check
  skip_init

  if [ -z "$CACHE_CLEANUP_TARGET" ]; then
    CACHE_CLEANUP_TARGET=$(get_username)
    CACHE_CLEANUP_TARGET_TYPE="user"
  fi

  local min_bytes=0 cutoff=""
  [ -n "$CACHE_CLEANUP_LARGER_THAN" ] && min_bytes=$(parse_size "$CACHE_CLEANUP_LARGER_THAN")
  [ -n "$CACHE_CLEANUP_OLDER_THAN" ] && cutoff=$(cutoff_date "$CACHE_CLEANUP_OLDER_THAN" days)

  header "Actions Cache Cleanup"
  if [ -n "$CACHE_CLEANUP_REPO" ]; then
    echo -e "  Repo:        ${BOLD}${CACHE_CLEANUP_REPO}${NC}"
  else
    echo -e "  Target:      ${BOLD}${CACHE_CLEANUP_TARGET}${NC}"
  fi
  [ -n "$cutoff" ] && echo -e "  Not used in: ${BOLD}${CACHE_CLEANUP_OLDER_THAN}${NC} days (before ${cutoff%%T*})"
  [ -n "$CACHE_CLEANUP_KEY" ] && echo -e "  Key regex:   ${BOLD}${CACHE_CLEANUP_KEY}${NC}"
  [ -n "$CACHE_CLEANUP_REF" ] && echo -e "  Ref:         ${BOLD}${CACHE_CLEANUP_REF}${NC}"
  [ "$min_bytes" -gt 0 ] && echo -e "  Larger than: ${BOLD}$(human_bytes "$min_bytes")${NC}"
  [ -n "$CACHE_CLEANUP_KEEP" ] && echo -e "  Keep:        ${BOLD}${CACHE_CLEANUP_KEEP}${NC} most recent per repo"
  $DRY_RUN && echo -e "  Mode:        ${YELLOW}DRY RUN${NC}"
  echo ""

  local repo_file cand_file
  repo_file=$(resolve_repo_list "$CACHE_CLEANUP_TARGET" "$CACHE_CLEANUP_REPO" "$CACHE_CLEANUP_LIMIT" "cache-cleanup")
  cand_file=$(tmp_new)

  echo -e "${DIM}Scanning $(count_lines "$repo_file") repo(s)...${NC}"
  local nwo caches
  while IFS= read -r nwo; do
    [ -z "$nwo" ] && continue
    caches=$(gh_paginate "$nwo" "repos/${nwo}/actions/caches?per_page=100" '.actions_caches[]') || continue
    printf '%s' "$caches" | jq -r \
      --arg repo "$nwo" --arg cutoff "$cutoff" --arg key "$CACHE_CLEANUP_KEY" \
      --arg ref "$CACHE_CLEANUP_REF" --argjson min "$min_bytes" \
      --argjson keep "${CACHE_CLEANUP_KEEP:-0}" '
      sort_by(.last_accessed_at) | reverse
      | (if $keep > 0 then .[$keep:] else . end)
      | map(select($cutoff == "" or .last_accessed_at < $cutoff))
      | map(select($key == "" or (.key | test($key))))
      | map(select($ref == "" or .ref == $ref))
      | map(select(.size_in_bytes >= $min))
      | .[] | [$repo, (.id | tostring), .key, (.size_in_bytes | tostring), .ref, .last_accessed_at] | @tsv
      ' >> "$cand_file"
  done < "$repo_file"

  local n_cand total_bytes
  n_cand=$(count_lines "$cand_file")
  if [ "$n_cand" -eq 0 ]; then
    echo -e "${GREEN}No caches match — nothing to reclaim.${NC}"
    print_skips
    exit 0
  fi
  total_bytes=$(awk -F'\t' '{s += $4} END {printf "%d", s + 0}' "$cand_file")

  echo ""
  echo -e "${YELLOW}${n_cand} cache(s), $(human_bytes "$total_bytes") reclaimable${NC}"
  awk -F'\t' '{s[$1] += $4; n[$1]++} END {for (r in s) printf "%s\t%d\t%d\n", r, n[r], s[r]}' "$cand_file" \
    | sort -k3 -rn | while IFS=$'\t' read -r r n b; do
        echo -e "  ${DIM}•${NC} ${r} ${DIM}(${n} caches, $(human_bytes "$b"))${NC}"
      done
  if $VERBOSE; then
    echo ""
    while IFS=$'\t' read -r r id key sz ref last; do
      echo -e "    ${DIM}${r}  ${key}  $(human_bytes "$sz")  ${ref}  ${last%%T*}${NC}"
    done < "$cand_file"
  fi
  echo ""

  if $DRY_RUN; then
    echo -e "${YELLOW}DRY RUN — no caches were deleted.${NC}"
    print_skips
    exit 0
  fi

  if ! confirm "Delete ${n_cand} cache(s) and reclaim $(human_bytes "$total_bytes")?"; then
    echo "Cancelled."
    exit 0
  fi

  local deleted=0 fail=0 freed=0 r id key sz ref last
  while IFS=$'\t' read -r r id key sz ref last; do
    if gh api --method DELETE "repos/${r}/actions/caches/${id}" &>/dev/null; then
      deleted=$((deleted + 1)); freed=$((freed + sz))
      $VERBOSE && echo -e "  ${GREEN}DELETED${NC}  ${r} ${DIM}${key}${NC}"
    else
      fail=$((fail + 1))
      echo -e "  ${RED}FAILED${NC}   ${r} ${DIM}${key}${NC}"
    fi
  done < "$cand_file"

  echo ""
  echo -e "${GREEN}Done!${NC} Deleted: ${BOLD}${deleted}${NC}, Failed: ${BOLD}${fail}${NC}, Reclaimed: ${BOLD}$(human_bytes "$freed")${NC}"
  print_skips
}

# =============================================================================
# COMMAND: artifact-cleanup
# =============================================================================

# ── Defaults ─────────────────────────────────────────────────────────────────
ARTIFACT_CLEANUP_TARGET=""
ARTIFACT_CLEANUP_TARGET_TYPE=""
ARTIFACT_CLEANUP_REPO=""
ARTIFACT_CLEANUP_OLDER_THAN=""
ARTIFACT_CLEANUP_NAME=""
ARTIFACT_CLEANUP_BRANCH=""
ARTIFACT_CLEANUP_LARGER_THAN=""
ARTIFACT_CLEANUP_EXPIRED=false
ARTIFACT_CLEANUP_LIMIT=200

cmd_artifact_cleanup_usage() {
  cat <<EOF
${BOLD}github-helpers artifact-cleanup${NC} ${DIM}v${VERSION}${NC} — Delete GitHub Actions artifacts

${BOLD}USAGE${NC}
  github-helpers artifact-cleanup [options]

${BOLD}OPTIONS${NC}
  --user NAME             Target user (default: authenticated user)
  --org NAME              Target organization
  --repo OWNER/NAME       Single repository
  --older-than N          Artifacts created more than N days ago
  --name PATTERN          Artifact name matches this regex
  --branch NAME           Only artifacts from runs on this branch
  --larger-than SIZE      Artifacts at least this big (100MB, 1.5GiB)
  --expired               Only ALREADY-EXPIRED artifacts (see NOTE)
  --limit N               Max repos to scan (default: ${ARTIFACT_CLEANUP_LIMIT})
  --dry-run               Show what would be deleted, delete nothing
  -y, --yes               Skip confirmation prompt
  -v, --verbose           List every artifact, not just the totals
  -h, --help              Show this help

${BOLD}EXAMPLES${NC}
  github-helpers artifact-cleanup --dry-run
  github-helpers artifact-cleanup --older-than 14 -y
  github-helpers artifact-cleanup --repo me/proj --larger-than 200MB

${BOLD}NOTE${NC}
  Expired artifacts no longer count against billed storage, so deleting them
  reclaims nothing. They are excluded by default; --expired selects only them,
  for tidiness rather than savings.

  To also drop the runs themselves (and their logs), see ${BOLD}run-cleanup${NC}.
EOF
  exit 0
}

cmd_artifact_cleanup_parse_args() {
  while [ $# -gt 0 ]; do
    case "$1" in
      --user)        need_arg "--user" "${2:-}"; ARTIFACT_CLEANUP_TARGET="$2"; ARTIFACT_CLEANUP_TARGET_TYPE="user"; shift 2 ;;
      --org)         need_arg "--org" "${2:-}"; ARTIFACT_CLEANUP_TARGET="$2"; ARTIFACT_CLEANUP_TARGET_TYPE="org"; shift 2 ;;
      --repo)        need_arg "--repo" "${2:-}"; ARTIFACT_CLEANUP_REPO="$2"; shift 2 ;;
      --older-than)  need_arg "--older-than" "${2:-}"; ARTIFACT_CLEANUP_OLDER_THAN="$2"; shift 2 ;;
      --name)        need_arg "--name" "${2:-}"; ARTIFACT_CLEANUP_NAME="$2"; shift 2 ;;
      --branch)      need_arg "--branch" "${2:-}"; ARTIFACT_CLEANUP_BRANCH="$2"; shift 2 ;;
      --larger-than) need_arg "--larger-than" "${2:-}"; ARTIFACT_CLEANUP_LARGER_THAN="$2"; shift 2 ;;
      --expired)     ARTIFACT_CLEANUP_EXPIRED=true; shift ;;
      --limit)       need_arg "--limit" "${2:-}"; ARTIFACT_CLEANUP_LIMIT="$2"; shift 2 ;;
      --dry-run)     DRY_RUN=true; shift ;;
      -y|--yes)      AUTO_YES=true; shift ;;
      -v|--verbose)  VERBOSE=true; shift ;;
      -h|--help)     cmd_artifact_cleanup_usage ;;
      *) die "artifact-cleanup: unknown option: $1" ;;
    esac
  done

  [ -n "$ARTIFACT_CLEANUP_OLDER_THAN" ] && { [[ "$ARTIFACT_CLEANUP_OLDER_THAN" =~ ^[0-9]+$ ]] || die "artifact-cleanup: --older-than must be a whole number of days"; }
  [[ "$ARTIFACT_CLEANUP_LIMIT" =~ ^[0-9]+$ ]] || die "artifact-cleanup: --limit must be a whole number"
  [ -n "$ARTIFACT_CLEANUP_REPO" ] && [[ "$ARTIFACT_CLEANUP_REPO" != */* ]] && die "artifact-cleanup: --repo must be OWNER/NAME"
  if [ -n "$ARTIFACT_CLEANUP_NAME" ]; then
    jq -n --arg p "$ARTIFACT_CLEANUP_NAME" '"" | test($p)' >/dev/null 2>&1 \
      || die "artifact-cleanup: --name is not a valid regex: ${ARTIFACT_CLEANUP_NAME}"
  fi
  return 0
}

cmd_artifact_cleanup_main() {
  cmd_artifact_cleanup_parse_args "$@"
  preflight_check
  skip_init

  if [ -z "$ARTIFACT_CLEANUP_TARGET" ]; then
    ARTIFACT_CLEANUP_TARGET=$(get_username)
    ARTIFACT_CLEANUP_TARGET_TYPE="user"
  fi

  local min_bytes=0 cutoff=""
  [ -n "$ARTIFACT_CLEANUP_LARGER_THAN" ] && min_bytes=$(parse_size "$ARTIFACT_CLEANUP_LARGER_THAN")
  [ -n "$ARTIFACT_CLEANUP_OLDER_THAN" ] && cutoff=$(cutoff_date "$ARTIFACT_CLEANUP_OLDER_THAN" days)

  header "Actions Artifact Cleanup"
  if [ -n "$ARTIFACT_CLEANUP_REPO" ]; then
    echo -e "  Repo:        ${BOLD}${ARTIFACT_CLEANUP_REPO}${NC}"
  else
    echo -e "  Target:      ${BOLD}${ARTIFACT_CLEANUP_TARGET}${NC}"
  fi
  [ -n "$cutoff" ] && echo -e "  Older than:  ${BOLD}${ARTIFACT_CLEANUP_OLDER_THAN}${NC} days (before ${cutoff%%T*})"
  [ -n "$ARTIFACT_CLEANUP_NAME" ] && echo -e "  Name regex:  ${BOLD}${ARTIFACT_CLEANUP_NAME}${NC}"
  [ -n "$ARTIFACT_CLEANUP_BRANCH" ] && echo -e "  Branch:      ${BOLD}${ARTIFACT_CLEANUP_BRANCH}${NC}"
  [ "$min_bytes" -gt 0 ] && echo -e "  Larger than: ${BOLD}$(human_bytes "$min_bytes")${NC}"
  $ARTIFACT_CLEANUP_EXPIRED && echo -e "  Selecting:   ${BOLD}expired only${NC} ${DIM}(reclaims no billed storage)${NC}"
  $DRY_RUN && echo -e "  Mode:        ${YELLOW}DRY RUN${NC}"
  echo ""

  local repo_file cand_file
  repo_file=$(resolve_repo_list "$ARTIFACT_CLEANUP_TARGET" "$ARTIFACT_CLEANUP_REPO" "$ARTIFACT_CLEANUP_LIMIT" "artifact-cleanup")
  cand_file=$(tmp_new)

  echo -e "${DIM}Scanning $(count_lines "$repo_file") repo(s)...${NC}"
  local nwo arts
  while IFS= read -r nwo; do
    [ -z "$nwo" ] && continue
    arts=$(gh_paginate "$nwo" "repos/${nwo}/actions/artifacts?per_page=100" '.artifacts[]') || continue
    printf '%s' "$arts" | jq -r \
      --arg repo "$nwo" --arg cutoff "$cutoff" --arg name "$ARTIFACT_CLEANUP_NAME" \
      --arg branch "$ARTIFACT_CLEANUP_BRANCH" --argjson min "$min_bytes" \
      --argjson wantExpired "$ARTIFACT_CLEANUP_EXPIRED" '
      map(select(if $wantExpired then .expired == true else .expired != true end))
      | map(select($cutoff == "" or .created_at < $cutoff))
      | map(select($name == "" or (.name | test($name))))
      | map(select($branch == "" or (.workflow_run.head_branch // "") == $branch))
      | map(select(.size_in_bytes >= $min))
      | .[] | [$repo, (.id | tostring), .name, (.size_in_bytes | tostring),
               (.workflow_run.head_branch // ""), .created_at] | @tsv
      ' >> "$cand_file"
  done < "$repo_file"

  local n_cand total_bytes
  n_cand=$(count_lines "$cand_file")
  if [ "$n_cand" -eq 0 ]; then
    echo -e "${GREEN}No artifacts match — nothing to delete.${NC}"
    print_skips
    exit 0
  fi
  total_bytes=$(awk -F'\t' '{s += $4} END {printf "%d", s + 0}' "$cand_file")

  echo ""
  echo -e "${YELLOW}${n_cand} artifact(s), $(human_bytes "$total_bytes")${NC}"
  awk -F'\t' '{s[$1] += $4; n[$1]++} END {for (r in s) printf "%s\t%d\t%d\n", r, n[r], s[r]}' "$cand_file" \
    | sort -k3 -rn | while IFS=$'\t' read -r r n b; do
        echo -e "  ${DIM}•${NC} ${r} ${DIM}(${n} artifacts, $(human_bytes "$b"))${NC}"
      done
  if $VERBOSE; then
    echo ""
    while IFS=$'\x1f' read -r r id name sz branch created; do
      echo -e "    ${DIM}${r}  ${name}  $(human_bytes "$sz")  ${branch}  ${created%%T*}${NC}"
    done < <(tsv_fields < "$cand_file")
  fi
  echo ""

  if $DRY_RUN; then
    echo -e "${YELLOW}DRY RUN — no artifacts were deleted.${NC}"
    print_skips
    exit 0
  fi

  if ! confirm "Delete ${n_cand} artifact(s) ($(human_bytes "$total_bytes"))?"; then
    echo "Cancelled."
    exit 0
  fi

  local deleted=0 fail=0 freed=0 r id name sz branch created
  while IFS=$'\x1f' read -r r id name sz branch created; do
    if gh api --method DELETE "repos/${r}/actions/artifacts/${id}" &>/dev/null; then
      deleted=$((deleted + 1)); freed=$((freed + sz))
      $VERBOSE && echo -e "  ${GREEN}DELETED${NC}  ${r} ${DIM}${name}${NC}"
    else
      fail=$((fail + 1))
      echo -e "  ${RED}FAILED${NC}   ${r} ${DIM}${name}${NC}"
    fi
  done < <(tsv_fields < "$cand_file")

  echo ""
  echo -e "${GREEN}Done!${NC} Deleted: ${BOLD}${deleted}${NC}, Failed: ${BOLD}${fail}${NC}, Reclaimed: ${BOLD}$(human_bytes "$freed")${NC}"
  print_skips
}

# =============================================================================
# COMMAND: run-cleanup
# =============================================================================

# ── Defaults ─────────────────────────────────────────────────────────────────
RUN_CLEANUP_TARGET=""
RUN_CLEANUP_TARGET_TYPE=""
RUN_CLEANUP_REPO=""
RUN_CLEANUP_OLDER_THAN=""
RUN_CLEANUP_KEEP=""
RUN_CLEANUP_CONCLUSION=""
RUN_CLEANUP_BRANCH=""
RUN_CLEANUP_WORKFLOW=""
RUN_CLEANUP_LIMIT=200

cmd_run_cleanup_usage() {
  cat <<EOF
${BOLD}github-helpers run-cleanup${NC} ${DIM}v${VERSION}${NC} — Delete old GitHub Actions workflow runs

${BOLD}USAGE${NC}
  github-helpers run-cleanup [options]

${BOLD}OPTIONS${NC}
  --user NAME             Target user (default: authenticated user)
  --org NAME              Target organization
  --repo OWNER/NAME       Single repository
  --older-than N          Runs created more than N days ago
  --keep N                Keep the N most recent runs OF EACH WORKFLOW
  --conclusion C          success, failure, cancelled, skipped, timed_out...
  --branch NAME           Only runs on this branch
  --workflow NAME         Only this workflow (file name or display name)
  --limit N               Max repos to scan (default: ${RUN_CLEANUP_LIMIT})
  --dry-run               Show what would be deleted, delete nothing
  -y, --yes               Skip confirmation prompt
  -v, --verbose           List every run, not just the totals
  -h, --help              Show this help

${BOLD}EXAMPLES${NC}
  github-helpers run-cleanup --older-than 90 --dry-run
  github-helpers run-cleanup --keep 10 -y
  github-helpers run-cleanup --conclusion failure --older-than 30
  github-helpers run-cleanup --repo me/proj --workflow ci.yml --keep 5

${BOLD}NOTE${NC}
  --keep is per workflow, not per repo: a noisy workflow would otherwise wipe
  out the entire history of a rarely-run one.

  Deleting a run also deletes ${BOLD}its logs and its artifacts${NC}. To reclaim storage
  while keeping the run history, use ${BOLD}artifact-cleanup${NC} instead.

  Runs that are queued, in progress or waiting are never deleted.
EOF
  exit 0
}

cmd_run_cleanup_parse_args() {
  while [ $# -gt 0 ]; do
    case "$1" in
      --user)        need_arg "--user" "${2:-}"; RUN_CLEANUP_TARGET="$2"; RUN_CLEANUP_TARGET_TYPE="user"; shift 2 ;;
      --org)         need_arg "--org" "${2:-}"; RUN_CLEANUP_TARGET="$2"; RUN_CLEANUP_TARGET_TYPE="org"; shift 2 ;;
      --repo)        need_arg "--repo" "${2:-}"; RUN_CLEANUP_REPO="$2"; shift 2 ;;
      --older-than)  need_arg "--older-than" "${2:-}"; RUN_CLEANUP_OLDER_THAN="$2"; shift 2 ;;
      --keep)        need_arg "--keep" "${2:-}"; RUN_CLEANUP_KEEP="$2"; shift 2 ;;
      --conclusion)  need_arg "--conclusion" "${2:-}"; RUN_CLEANUP_CONCLUSION="$2"; shift 2 ;;
      --branch)      need_arg "--branch" "${2:-}"; RUN_CLEANUP_BRANCH="$2"; shift 2 ;;
      --workflow)    need_arg "--workflow" "${2:-}"; RUN_CLEANUP_WORKFLOW="$2"; shift 2 ;;
      --limit)       need_arg "--limit" "${2:-}"; RUN_CLEANUP_LIMIT="$2"; shift 2 ;;
      --dry-run)     DRY_RUN=true; shift ;;
      -y|--yes)      AUTO_YES=true; shift ;;
      -v|--verbose)  VERBOSE=true; shift ;;
      -h|--help)     cmd_run_cleanup_usage ;;
      *) die "run-cleanup: unknown option: $1" ;;
    esac
  done

  [ -n "$RUN_CLEANUP_OLDER_THAN" ] && { [[ "$RUN_CLEANUP_OLDER_THAN" =~ ^[0-9]+$ ]] || die "run-cleanup: --older-than must be a whole number of days"; }
  [ -n "$RUN_CLEANUP_KEEP" ] && { [[ "$RUN_CLEANUP_KEEP" =~ ^[0-9]+$ ]] || die "run-cleanup: --keep must be a whole number"; }
  [[ "$RUN_CLEANUP_LIMIT" =~ ^[0-9]+$ ]] || die "run-cleanup: --limit must be a whole number"
  [ -n "$RUN_CLEANUP_REPO" ] && [[ "$RUN_CLEANUP_REPO" != */* ]] && die "run-cleanup: --repo must be OWNER/NAME"
  if [ -z "$RUN_CLEANUP_OLDER_THAN" ] && [ -z "$RUN_CLEANUP_KEEP" ] && [ -z "$RUN_CLEANUP_CONCLUSION" ]; then
    die "run-cleanup: refusing to delete every run — use --older-than, --keep or --conclusion"
  fi
  return 0
}

cmd_run_cleanup_main() {
  cmd_run_cleanup_parse_args "$@"
  preflight_check
  skip_init

  if [ -z "$RUN_CLEANUP_TARGET" ]; then
    RUN_CLEANUP_TARGET=$(get_username)
    RUN_CLEANUP_TARGET_TYPE="user"
  fi

  local cutoff=""
  [ -n "$RUN_CLEANUP_OLDER_THAN" ] && cutoff=$(cutoff_date "$RUN_CLEANUP_OLDER_THAN" days)

  header "Workflow Run Cleanup"
  if [ -n "$RUN_CLEANUP_REPO" ]; then
    echo -e "  Repo:       ${BOLD}${RUN_CLEANUP_REPO}${NC}"
  else
    echo -e "  Target:     ${BOLD}${RUN_CLEANUP_TARGET}${NC}"
  fi
  [ -n "$cutoff" ] && echo -e "  Older than: ${BOLD}${RUN_CLEANUP_OLDER_THAN}${NC} days (before ${cutoff%%T*})"
  [ -n "$RUN_CLEANUP_KEEP" ] && echo -e "  Keep:       ${BOLD}${RUN_CLEANUP_KEEP}${NC} most recent per workflow"
  [ -n "$RUN_CLEANUP_CONCLUSION" ] && echo -e "  Conclusion: ${BOLD}${RUN_CLEANUP_CONCLUSION}${NC}"
  [ -n "$RUN_CLEANUP_BRANCH" ] && echo -e "  Branch:     ${BOLD}${RUN_CLEANUP_BRANCH}${NC}"
  [ -n "$RUN_CLEANUP_WORKFLOW" ] && echo -e "  Workflow:   ${BOLD}${RUN_CLEANUP_WORKFLOW}${NC}"
  $DRY_RUN && echo -e "  Mode:       ${YELLOW}DRY RUN${NC}"
  echo ""

  # `created=<DATE` is the only server-side filter the runs API offers. Without
  # --older-than every page of every repo's full history has to come down.
  if [ -z "$cutoff" ]; then
    warn "no --older-than: the full run history of each repo must be paged in, which is slow"
  fi

  local repo_file cand_file
  repo_file=$(resolve_repo_list "$RUN_CLEANUP_TARGET" "$RUN_CLEANUP_REPO" "$RUN_CLEANUP_LIMIT" "run-cleanup")
  cand_file=$(tmp_new)

  echo -e "${DIM}Scanning $(count_lines "$repo_file") repo(s)...${NC}"
  local nwo runs query
  while IFS= read -r nwo; do
    [ -z "$nwo" ] && continue
    # created=<DATE is a server-side filter — far cheaper than paging it all in.
    query="per_page=100&exclude_pull_requests=true"
    [ -n "$cutoff" ] && query="${query}&created=%3C${cutoff%%T*}"
    [ -n "$RUN_CLEANUP_BRANCH" ] && query="${query}&branch=$(jq -rn --arg b "$RUN_CLEANUP_BRANCH" '$b | @uri')"
    runs=$(gh_paginate "$nwo" "repos/${nwo}/actions/runs?${query}" '.workflow_runs[]') || continue
    printf '%s' "$runs" | jq -r \
      --arg repo "$nwo" --arg cutoff "$cutoff" --arg concl "$RUN_CLEANUP_CONCLUSION" \
      --arg wf "$RUN_CLEANUP_WORKFLOW" --argjson keep "${RUN_CLEANUP_KEEP:-0}" '
      # Never touch a run that has not finished. Bind the status first: after a
      # pipe the context is the literal array, so `index(.status)` would look
      # up ".status" on the array itself.
      map(select((.status // "") as $st
                 | ["queued","in_progress","requested","waiting","pending"]
                 | index($st) == null))
      | map(select($wf == "" or (.name // "") == $wf or ((.path // "") | endswith("/" + $wf))))
      | group_by(.workflow_id)
      | map(sort_by(.created_at) | reverse | (if $keep > 0 then .[$keep:] else . end))
      | flatten
      | map(select($cutoff == "" or .created_at < $cutoff))
      | map(select($concl == "" or (.conclusion // "") == $concl))
      | .[] | [$repo, (.id | tostring), (.name // "?"), (.conclusion // "none"),
               (.head_branch // ""), .created_at] | @tsv
      ' >> "$cand_file"
  done < "$repo_file"

  local n_cand
  n_cand=$(count_lines "$cand_file")
  if [ "$n_cand" -eq 0 ]; then
    echo -e "${GREEN}No runs match — nothing to delete.${NC}"
    print_skips
    exit 0
  fi

  echo ""
  echo -e "${YELLOW}${n_cand} workflow run(s) to delete${NC}"
  awk -F'\t' '{n[$1]++} END {for (r in n) printf "%s\t%d\n", r, n[r]}' "$cand_file" \
    | sort -k2 -rn | while IFS=$'\t' read -r r n; do
        echo -e "  ${DIM}•${NC} ${r} ${DIM}(${n} runs)${NC}"
      done
  if $VERBOSE; then
    echo ""
    while IFS=$'\x1f' read -r r id name concl branch created; do
      echo -e "    ${DIM}${r}  ${name}  ${concl}  ${branch}  ${created%%T*}${NC}"
    done < <(tsv_fields < "$cand_file")
  fi
  echo ""

  if $DRY_RUN; then
    echo -e "${YELLOW}DRY RUN — no runs were deleted.${NC}"
    print_skips
    exit 0
  fi

  if ! confirm "Delete ${n_cand} workflow run(s), including their logs and artifacts?"; then
    echo "Cancelled."
    exit 0
  fi

  local deleted=0 fail=0 r id name concl branch created
  while IFS=$'\x1f' read -r r id name concl branch created; do
    if gh api --method DELETE "repos/${r}/actions/runs/${id}" &>/dev/null; then
      deleted=$((deleted + 1))
      $VERBOSE && echo -e "  ${GREEN}DELETED${NC}  ${r} ${DIM}#${id} ${name}${NC}"
    else
      fail=$((fail + 1))
      echo -e "  ${RED}FAILED${NC}   ${r} ${DIM}#${id} ${name}${NC}"
    fi
  done < <(tsv_fields < "$cand_file")

  echo ""
  echo -e "${GREEN}Done!${NC} Deleted: ${BOLD}${deleted}${NC}, Failed: ${BOLD}${fail}${NC}"
  print_skips
}
# =============================================================================
# COMMAND: gist
# =============================================================================

# ── Defaults ─────────────────────────────────────────────────────────────────
GIST_VIS=""
GIST_OLDER_THAN=""
GIST_UNTOUCHED=""
GIST_EMPTY=false
GIST_NO_DESC=false
GIST_MATCH=""
GIST_STARRED=false
GIST_LIMIT=1000
GIST_DELETE=false
GIST_FORMAT="text"
GIST_OUT="gist-delete.txt"
GIST_SAVE_LIST=false
GIST_FROM=""

cmd_gist_usage() {
  cat <<EOF
${BOLD}github-helpers gist${NC} ${DIM}v${VERSION}${NC} — List, export and bulk-delete your gists

${BOLD}USAGE${NC}
  github-helpers gist [filters]
  github-helpers gist [filters] --delete --dry-run
  github-helpers gist --from ${GIST_OUT}

${BOLD}FILTERS${NC} (combined with AND — see NOTE)
  --public / --secret     Only public, or only secret, gists
  --older-than N          Created more than N days ago
  --untouched N           Not updated in N days
  --empty                 All files are empty or whitespace-only
  --no-description        No description
  --match PATTERN         Regex on the description or any filename
  --starred               Operate on gists you starred ${DIM}(read-only)${NC}
  --limit N               Max gists to fetch (default: ${GIST_LIMIT})

${BOLD}ACTION${NC}
  --delete                Delete the matched gists ${DIM}(needs at least one filter)${NC}

${BOLD}I/O${NC}
  --dry-run               Preview only — writes an annotated list, deletes nothing
  --out FILE              List file (default: ${GIST_OUT}), or report file with --format
  --save-list             Save the list even outside --dry-run
  --from FILE             Delete the ids listed in FILE (comments after # are ignored)
  --format FORMAT         text, json, csv or md (default: text)

${BOLD}FLAGS${NC}
  -y, --yes               Skip confirmation prompt
  -v, --verbose           Show every gist
  -h, --help              Show this help

${BOLD}WORKFLOW${NC}
  1. Preview:  github-helpers gist --empty --delete --dry-run
  2. Edit:     vim ${GIST_OUT}
  3. Execute:  github-helpers gist --from ${GIST_OUT}

${BOLD}EXAMPLES${NC}
  github-helpers gist --secret
  github-helpers gist --format csv --out gists.csv
  github-helpers gist --empty --no-description --delete --dry-run
  github-helpers gist --older-than 1825 --untouched 1825 --delete

${BOLD}NOTE${NC}
  Filters are ANDed, unlike unstar's default OR. You are building a deletion
  set here, and an OR would be a trap.

  Gists are deleted permanently — there is no trash. --empty checks file sizes
  from the listing for free, and only fetches the content of gists whose
  largest file is under 64 bytes.
EOF
  exit 0
}

cmd_gist_parse_args() {
  while [ $# -gt 0 ]; do
    case "$1" in
      --older-than)     need_arg "--older-than" "${2:-}"; GIST_OLDER_THAN="$2"; shift 2 ;;
      --untouched)      need_arg "--untouched" "${2:-}"; GIST_UNTOUCHED="$2"; shift 2 ;;
      --match)          need_arg "--match" "${2:-}"; GIST_MATCH="$2"; shift 2 ;;
      --limit)          need_arg "--limit" "${2:-}"; GIST_LIMIT="$2"; shift 2 ;;
      --out)            need_arg "--out" "${2:-}"; GIST_OUT="$2"; GIST_SAVE_LIST=true; shift 2 ;;
      --from)           need_arg "--from" "${2:-}"; GIST_FROM="$2"; shift 2 ;;
      --format)         need_arg "--format" "${2:-}"; GIST_FORMAT="$2"; shift 2 ;;
      --public)         GIST_VIS="true"; shift ;;
      --secret)         GIST_VIS="false"; shift ;;
      --empty)          GIST_EMPTY=true; shift ;;
      --no-description) GIST_NO_DESC=true; shift ;;
      --starred)        GIST_STARRED=true; shift ;;
      --delete)         GIST_DELETE=true; shift ;;
      --save-list)      GIST_SAVE_LIST=true; shift ;;
      --dry-run)        DRY_RUN=true; shift ;;
      -y|--yes)         AUTO_YES=true; shift ;;
      -v|--verbose)     VERBOSE=true; shift ;;
      -h|--help)        cmd_gist_usage ;;
      *) die "gist: unknown option: $1" ;;
    esac
  done

  case "$GIST_FORMAT" in
    text|json|csv|md) ;;
    *) die "gist: invalid --format '${GIST_FORMAT}' (use text, json, csv or md)" ;;
  esac
  [ -n "$GIST_OLDER_THAN" ] && { [[ "$GIST_OLDER_THAN" =~ ^[0-9]+$ ]] || die "gist: --older-than must be a whole number of days"; }
  [ -n "$GIST_UNTOUCHED" ] && { [[ "$GIST_UNTOUCHED" =~ ^[0-9]+$ ]] || die "gist: --untouched must be a whole number of days"; }
  [[ "$GIST_LIMIT" =~ ^[0-9]+$ ]] || die "gist: --limit must be a whole number"

  if [ -n "$GIST_FROM" ]; then
    [ -f "$GIST_FROM" ] || die "gist: file not found: ${GIST_FROM}"
    if [ -n "${GIST_VIS}${GIST_OLDER_THAN}${GIST_UNTOUCHED}${GIST_MATCH}" ] || $GIST_EMPTY || $GIST_NO_DESC || $GIST_STARRED; then
      die "gist: --from deletes exactly the gists listed, filters do not apply to it"
    fi
    GIST_DELETE=true
    return 0
  fi

  # Validate the regex before spending a single request on it.
  if [ -n "$GIST_MATCH" ]; then
    jq -n --arg p "$GIST_MATCH" '"" | test($p; "i")' >/dev/null 2>&1 \
      || die "gist: --match is not a valid regex: ${GIST_MATCH}"
  fi

  $GIST_DELETE && $GIST_STARRED && die "gist: --starred gists belong to other people and cannot be deleted"
  if [ "$GIST_FORMAT" != "text" ] && { $GIST_DELETE || $DRY_RUN; }; then
    die "gist: --format is for reporting — drop --delete/--dry-run"
  fi

  local nfilters=0
  [ -n "$GIST_VIS" ] && nfilters=$((nfilters + 1))
  [ -n "$GIST_OLDER_THAN" ] && nfilters=$((nfilters + 1))
  [ -n "$GIST_UNTOUCHED" ] && nfilters=$((nfilters + 1))
  [ -n "$GIST_MATCH" ] && nfilters=$((nfilters + 1))
  $GIST_EMPTY && nfilters=$((nfilters + 1))
  $GIST_NO_DESC && nfilters=$((nfilters + 1))
  if $GIST_DELETE && [ "$nfilters" -eq 0 ]; then
    die "gist: --delete requires at least one filter (refusing to delete every gist)"
  fi
  return 0
}

cmd_gist_delete_from() {
  local entries total deleted=0 fail=0 id
  entries=$(tmp_new)
  list_entries "$1" > "$entries"
  total=$(count_lines "$entries")
  if [ "$total" -eq 0 ]; then
    echo -e "${GREEN}No gists to delete.${NC}"
    exit 0
  fi
  echo -e "${YELLOW}${total} gist(s) to delete${NC}"
  # The annotated lines, comments included: a bare id tells nothing.
  tr -d '\r' < "$1" | awk '/^[[:space:]]*[^#[:space:]]/ {print "  " $0}'
  echo ""
  dry_run_stop "no gists were deleted"
  if ! confirm "Delete ${total} gist(s)? This is permanent."; then
    echo "Cancelled."
    exit 0
  fi
  while IFS= read -r id; do
    [ -z "$id" ] && continue
    if gh api --method DELETE "gists/${id}" &>/dev/null; then
      deleted=$((deleted + 1))
      $VERBOSE && echo -e "  ${GREEN}DELETED${NC}  ${id}"
    else
      fail=$((fail + 1))
      echo -e "  ${RED}FAILED${NC}   ${id}"
    fi
  done < "$entries"
  echo ""
  echo -e "${GREEN}Done!${NC} Deleted: ${BOLD}${deleted}${NC}, Failed: ${BOLD}${fail}${NC}"
}

cmd_gist_main() {
  cmd_gist_parse_args "$@"
  preflight_check
  skip_init

  local out=1
  [ "$GIST_FORMAT" != "text" ] && out=2

  { header "Gists"; } >&$out

  if [ -n "$GIST_FROM" ]; then
    echo -e "  From: ${BOLD}${GIST_FROM}${NC}"
    echo ""
    cmd_gist_delete_from "$GIST_FROM"
    exit 0
  fi

  local older_cut="" untouched_cut=""
  [ -n "$GIST_OLDER_THAN" ] && older_cut=$(cutoff_date "$GIST_OLDER_THAN" days)
  [ -n "$GIST_UNTOUCHED" ] && untouched_cut=$(cutoff_date "$GIST_UNTOUCHED" days)

  {
    $GIST_STARRED && echo -e "  Source:   ${BOLD}starred gists${NC}"
    [ "$GIST_VIS" = "true" ]  && echo -e "  Filter:   ${BOLD}public only${NC}"
    [ "$GIST_VIS" = "false" ] && echo -e "  Filter:   ${BOLD}secret only${NC}"
    [ -n "$older_cut" ] && echo -e "  Created:  ${BOLD}before ${older_cut%%T*}${NC}"
    [ -n "$untouched_cut" ] && echo -e "  Updated:  ${BOLD}before ${untouched_cut%%T*}${NC}"
    [ -n "$GIST_MATCH" ] && echo -e "  Match:    ${BOLD}${GIST_MATCH}${NC}"
    $GIST_EMPTY && echo -e "  Filter:   ${BOLD}empty content${NC}"
    $GIST_NO_DESC && echo -e "  Filter:   ${BOLD}no description${NC}"
    $DRY_RUN && echo -e "  Mode:     ${YELLOW}DRY RUN${NC}"
    echo ""
    echo -e "${DIM}Fetching gists...${NC}"
  } >&$out

  local path="gists?per_page=100"
  $GIST_STARRED && path="gists/starred?per_page=100"
  local all
  all=$(gh_paginate "gists" "$path") || die "gist: failed to list gists"
  if [ "$(printf '%s' "$all" | jq 'length')" -gt "$GIST_LIMIT" ]; then
    warn "gist: limited to ${GIST_LIMIT} gists — raise it with --limit"
    all=$(printf '%s' "$all" | jq --argjson lim "$GIST_LIMIT" '.[0:$lim]')
  fi

  # emptiness: "yes" when every file is zero bytes, "probe" when the largest
  # file is tiny enough that whitespace-only is plausible, "no" otherwise.
  local rows
  rows=$(printf '%s' "$all" | jq -c \
    --arg vis "$GIST_VIS" --arg older "$older_cut" --arg untouched "$untouched_cut" \
    --arg pat "$GIST_MATCH" --argjson nodesc "$GIST_NO_DESC" '
    map(select($vis == "" or ((.public | tostring) == $vis)))
    | map(select($older == "" or .created_at < $older))
    | map(select($untouched == "" or .updated_at < $untouched))
    | map(select($nodesc == false or (((.description // "") | gsub("\\s"; "") | length) == 0)))
    | map(select($pat == "" or ((.description // "") | test($pat; "i"))
                            or ([.files | keys[]] | any(test($pat; "i")))))
    | map({ id, description: (.description // ""), public, files: (.files | length),
            bytes: ([.files[].size] | add // 0),
            maxsize: ([.files[].size] | max // 0),
            comments, created_at, updated_at, url: .html_url })
    | map(. + {empty: (if .bytes == 0 then "yes" elif .maxsize <= 64 then "probe" else "no" end)})')

  if $GIST_EMPTY; then
    local probes
    probes=$(printf '%s' "$rows" | jq -r '.[] | select(.empty == "probe") | .id')
    if [ -n "$probes" ]; then
      echo -e "  ${DIM}Checking $(printf '%s\n' "$probes" | wc -l | tr -d ' ') small gist(s) for whitespace-only content...${NC}" >&$out
      local confirmed_file id body
      confirmed_file=$(tmp_new)
      while IFS= read -r id; do
        [ -z "$id" ] && continue
        body=$(gh_api_try "gist ${id}" "gists/${id}") || continue
        if printf '%s' "$body" | jq -e '[.files[].content // ""] | join("") | gsub("\\s"; "") | length == 0' >/dev/null 2>&1; then
          printf '%s\n' "$id" >> "$confirmed_file"
        fi
      done <<< "$probes"
      rows=$(printf '%s' "$rows" | jq -c --slurpfile ok <(jq -R . "$confirmed_file" 2>/dev/null || echo '[]') '
        ($ok | map(select(type == "string"))) as $ids
        | map(select(.empty == "yes" or (.empty == "probe" and (.id as $i | $ids | index($i)))))')
    else
      rows=$(printf '%s' "$rows" | jq -c 'map(select(.empty == "yes"))')
    fi
  fi

  local total
  total=$(printf '%s' "$rows" | jq 'length')
  if [ "$total" -eq 0 ]; then
    if $GIST_DELETE && { $DRY_RUN || $GIST_SAVE_LIST; }; then list_none "$GIST_OUT"; fi
    echo -e "${GREEN}No gists match.${NC}" >&$out
    print_skips
    exit 0
  fi

  # ── Report mode ────────────────────────────────────────────────────────────
  if [ "$GIST_FORMAT" != "text" ]; then
    local payload outfile=""
    # NOT ${GIST_SAVE_LIST:+...}: the variable holds the string "false", which
    # is non-empty, so :+ would always fire and swallow stdout.
    $GIST_SAVE_LIST && outfile="$GIST_OUT"
    payload=$(printf '%s' "$rows" | jq 'map({id, description, public, files, bytes, comments,
                                             created: (.created_at[0:10]), updated: (.updated_at[0:10]), url})')
    write_output "$outfile" "$(render_rows "$GIST_FORMAT" "$payload")"
    print_skips
    exit 0
  fi

  echo ""
  echo -e "${YELLOW}${total} gist(s)${NC}"
  local n_pub n_sec
  n_pub=$(printf '%s' "$rows" | jq '[.[] | select(.public)] | length')
  n_sec=$((total - n_pub))
  echo -e "  ${DIM}public: ${n_pub}   secret: ${n_sec}${NC}"
  echo ""
  if $VERBOSE || ! $GIST_DELETE; then
    printf "  ${BOLD}%-34s %-8s %-6s %-11s %s${NC}\n" "ID" "VIS" "FILES" "CREATED" "DESCRIPTION"
    printf '%s' "$rows" | jq -r '.[] | [.id, (if .public then "public" else "secret" end),
      (.files | tostring), (.created_at[0:10]), (.description // "")] | @tsv' \
      | while IFS=$'\t' read -r id vis files created desc; do
          printf "  %-34s %-8s %-6s %-11s %s\n" "$id" "$vis" "$files" "$created" "${desc:0:50}"
        done
    echo ""
  fi

  if ! $GIST_DELETE; then
    print_skips
    exit 0
  fi

  # ── Deletion path: annotate the list, ids alone tell a human nothing ───────
  local list_file
  if $DRY_RUN || $GIST_SAVE_LIST; then
    list_file="$GIST_OUT"
  else
    list_file=$(tmp_new)
  fi
  printf '%s' "$rows" | jq -r '.[] |
    "\(.id)  # \(if .public then "public" else "secret" end) · created \(.created_at[0:10]) · \(.files) file(s) · \(if (.description // "") == "" then "(no description)" else "\"\(.description)\"" end)"' \
    > "$list_file"

  if $DRY_RUN; then
    echo -e "${YELLOW}DRY RUN — no gists were deleted.${NC}"
    echo -e "List saved to: ${BOLD}${list_file}${NC}"
    echo -e "Review it, then run:"
    echo -e "  ${BOLD}github-helpers gist --from ${list_file}${NC}"
    print_skips
    exit 0
  fi

  cmd_gist_delete_from "$list_file"
  print_skips
}
# =============================================================================
# COMMAND: traffic
# =============================================================================

# ── Defaults ─────────────────────────────────────────────────────────────────
TRAFFIC_TARGET=""
TRAFFIC_TARGET_TYPE=""
TRAFFIC_REPO=""
TRAFFIC_PER="day"
TRAFFIC_SORT="views"
TRAFFIC_TOP=0
TRAFFIC_PATHS=false
TRAFFIC_REFERRERS=false
TRAFFIC_FORMAT="text"
TRAFFIC_OUT=""
TRAFFIC_APPEND=false
TRAFFIC_LIMIT=200

cmd_traffic_usage() {
  cat <<EOF
${BOLD}github-helpers traffic${NC} ${DIM}v${VERSION}${NC} — Snapshot repository views and clones

${BOLD}USAGE${NC}
  github-helpers traffic [options]
  github-helpers traffic --format csv --out traffic.csv --append

${BOLD}OPTIONS${NC}
  --user NAME             Target user (default: authenticated user)
  --org NAME              Target organization
  --repo OWNER/NAME       Single repository
  --per day|week          Granularity (default: ${TRAFFIC_PER})
  --sort views|clones     Sort the summary by this metric (default: ${TRAFFIC_SORT})
  --top N                 Only the top N repos in the summary
  --paths                 Also show the most visited paths
  --referrers             Also show the top referring sites
  --format FORMAT         text, json, csv or md (default: text)
  --out FILE              Write the report to FILE instead of stdout
  --append                Append only new (date, repo) rows to --out
  --limit N               Max repos to scan (default: ${TRAFFIC_LIMIT})
  -v, --verbose           Show repos with no traffic too
  -h, --help              Show this help

${BOLD}EXAMPLES${NC}
  github-helpers traffic
  github-helpers traffic --sort clones --top 10
  github-helpers traffic --repo me/proj --paths --referrers
  github-helpers traffic --format csv --out traffic.csv --append   ${DIM}# cron this${NC}

${BOLD}NOTE${NC}
  GitHub only keeps 14 days of traffic data, so the point of this command is
  to build your own history: --append writes only (date, repo) pairs the file
  does not already have, which makes repeated runs idempotent. The current day
  (UTC), or week with --per week, is left for a later run: it is not over.

  These endpoints require push access, so repos you do not own are skipped.
EOF
  exit 0
}

cmd_traffic_parse_args() {
  while [ $# -gt 0 ]; do
    case "$1" in
      --user)       need_arg "--user" "${2:-}"; TRAFFIC_TARGET="$2"; TRAFFIC_TARGET_TYPE="user"; shift 2 ;;
      --org)        need_arg "--org" "${2:-}"; TRAFFIC_TARGET="$2"; TRAFFIC_TARGET_TYPE="org"; shift 2 ;;
      --repo)       need_arg "--repo" "${2:-}"; TRAFFIC_REPO="$2"; shift 2 ;;
      --per)        need_arg "--per" "${2:-}"; TRAFFIC_PER="$2"; shift 2 ;;
      --sort)       need_arg "--sort" "${2:-}"; TRAFFIC_SORT="$2"; shift 2 ;;
      --top)        need_arg "--top" "${2:-}"; TRAFFIC_TOP="$2"; shift 2 ;;
      --format)     need_arg "--format" "${2:-}"; TRAFFIC_FORMAT="$2"; shift 2 ;;
      --out)        need_arg "--out" "${2:-}"; TRAFFIC_OUT="$2"; shift 2 ;;
      --limit)      need_arg "--limit" "${2:-}"; TRAFFIC_LIMIT="$2"; shift 2 ;;
      --paths)      TRAFFIC_PATHS=true; shift ;;
      --referrers)  TRAFFIC_REFERRERS=true; shift ;;
      --append)     TRAFFIC_APPEND=true; shift ;;
      -v|--verbose) VERBOSE=true; shift ;;
      -h|--help)    cmd_traffic_usage ;;
      *) die "traffic: unknown option: $1" ;;
    esac
  done

  case "$TRAFFIC_PER" in day|week) ;; *) die "traffic: --per must be day or week" ;; esac
  case "$TRAFFIC_SORT" in views|clones) ;; *) die "traffic: --sort must be views or clones" ;; esac
  case "$TRAFFIC_FORMAT" in text|json|csv|md) ;; *) die "traffic: invalid --format '${TRAFFIC_FORMAT}' (use text, json, csv or md)" ;; esac
  [[ "$TRAFFIC_TOP" =~ ^[0-9]+$ ]] || die "traffic: --top must be a whole number"
  [[ "$TRAFFIC_LIMIT" =~ ^[0-9]+$ ]] || die "traffic: --limit must be a whole number"
  [ -n "$TRAFFIC_REPO" ] && [[ "$TRAFFIC_REPO" != */* ]] && die "traffic: --repo must be OWNER/NAME"
  $TRAFFIC_APPEND && [ -z "$TRAFFIC_OUT" ] && die "traffic: --append needs --out FILE"
  $TRAFFIC_APPEND && [ "$TRAFFIC_FORMAT" != "csv" ] && die "traffic: --append only makes sense with --format csv"
  return 0
}

cmd_traffic_main() {
  cmd_traffic_parse_args "$@"
  preflight_check
  skip_init

  if [ -z "$TRAFFIC_TARGET" ]; then
    TRAFFIC_TARGET=$(get_username)
    TRAFFIC_TARGET_TYPE="user"
  fi

  {
    header "Traffic"
    if [ -n "$TRAFFIC_REPO" ]; then
      echo -e "  Repo:   ${BOLD}${TRAFFIC_REPO}${NC}"
    else
      echo -e "  Target: ${BOLD}${TRAFFIC_TARGET}${NC}"
    fi
    echo -e "  Per:    ${BOLD}${TRAFFIC_PER}${NC}"
    echo ""
  } >&2

  local repo_file daily_file totals_file
  repo_file=$(resolve_repo_list "$TRAFFIC_TARGET" "$TRAFFIC_REPO" "$TRAFFIC_LIMIT" "traffic")
  daily_file=$(tmp_new); totals_file=$(tmp_new)

  echo -e "${DIM}Reading traffic for $(count_lines "$repo_file") repo(s)...${NC}" >&2
  local nwo views clones
  while IFS= read -r nwo; do
    [ -z "$nwo" ] && continue
    views=$(gh_api_try "$nwo" "repos/${nwo}/traffic/views?per=${TRAFFIC_PER}") || { scope_hint "repo"; continue; }
    clones=$(gh_api_try "$nwo" "repos/${nwo}/traffic/clones?per=${TRAFFIC_PER}") || continue

    # One row per bucket, views and clones joined on the timestamp.
    jq -rn --argjson v "$views" --argjson c "$clones" --arg repo "$nwo" '
      ( [ ($v.views // [])[]  | {k: .timestamp, vc: .count, vu: .uniques} ]
      + [ ($c.clones // [])[] | {k: .timestamp, cc: .count, cu: .uniques} ] )
      | group_by(.k)
      | map({date: (.[0].k[0:10]),
             views:  (map(.vc // 0) | add), unique_views:  (map(.vu // 0) | add),
             clones: (map(.cc // 0) | add), unique_clones: (map(.cu // 0) | add)})
      | .[] | [$repo, .date, (.views|tostring), (.unique_views|tostring),
               (.clones|tostring), (.unique_clones|tostring)] | @tsv' >> "$daily_file"

    printf '%s\t%s\t%s\t%s\t%s\n' "$nwo" \
      "$(printf '%s' "$views"  | jq -r '.count // 0')" \
      "$(printf '%s' "$views"  | jq -r '.uniques // 0')" \
      "$(printf '%s' "$clones" | jq -r '.count // 0')" \
      "$(printf '%s' "$clones" | jq -r '.uniques // 0')" >> "$totals_file"
  done < "$repo_file"

  if [ "$(count_lines "$totals_file")" -eq 0 ]; then
    echo -e "${YELLOW}No traffic data available.${NC}" >&2
    print_skips
    exit 0
  fi

  # ── Machine-readable: the daily rows are what you historize ────────────────
  if [ "$TRAFFIC_FORMAT" != "text" ]; then
    local rows
    rows=$(awk -F'\t' 'BEGIN {print "["} {printf "%s{\"date\":\"%s\",\"repo\":\"%s\",\"views\":%s,\"unique_views\":%s,\"clones\":%s,\"unique_clones\":%s}", (NR>1?",":""), $2, $1, $3, $4, $5, $6} END {print "]"}' "$daily_file" | jq -c 'sort_by(.date, .repo)')

    # A row is written once: the current day, or week, would keep the counts it
    # had at the time of this run.
    if $TRAFFIC_APPEND; then
      local unfinished=0
      if [ "$TRAFFIC_PER" = "week" ]; then unfinished=6; fi
      unfinished=$(cutoff_date "$unfinished" days)
      rows=$(printf '%s' "$rows" | jq -c --arg d "${unfinished%%T*}" 'map(select(.date < $d))')
    fi

    if $TRAFFIC_APPEND && [ -f "$TRAFFIC_OUT" ]; then
      local keys new_rows
      keys=$(tmp_new)
      # Existing keys are the first two CSV columns: date then repo.
      awk -F'","' 'NR > 1 {gsub(/^"/, "", $1); print $1 "\t" $2}' "$TRAFFIC_OUT" | sort -u > "$keys"
      new_rows=$(printf '%s' "$rows" | jq -c --rawfile k "$keys" '
        ($k | split("\n") | map(select(length > 0))) as $seen
        | map(select((.date + "\t" + .repo) as $key | ($seen | index($key)) == null))')
      local n_new
      n_new=$(printf '%s' "$new_rows" | jq 'length')
      if [ "$n_new" -eq 0 ]; then
        echo -e "${GREEN}Nothing new — ${TRAFFIC_OUT} is already up to date.${NC}" >&2
      else
        render_rows csv "$new_rows" | tail -n +2 >> "$TRAFFIC_OUT"
        echo -e "${GREEN}Done!${NC} Appended ${BOLD}${n_new}${NC} new row(s) to ${BOLD}${TRAFFIC_OUT}${NC}" >&2
      fi
      print_skips
      exit 0
    fi

    write_output "$TRAFFIC_OUT" "$(render_rows "$TRAFFIC_FORMAT" "$rows")"
    print_skips
    exit 0
  fi

  # ── Text summary ───────────────────────────────────────────────────────────
  local sort_col=2
  [ "$TRAFFIC_SORT" = "clones" ] && sort_col=4
  echo ""
  printf "  ${BOLD}%-45s %8s %8s %8s %8s${NC}\n" "REPOSITORY" "VIEWS" "UNIQUE" "CLONES" "UNIQUE"
  local shown=0 nwo v uv c uc tv=0 tuv=0 tc=0 tuc=0
  while IFS=$'\t' read -r nwo v uv c uc; do
    tv=$((tv + v)); tuv=$((tuv + uv)); tc=$((tc + c)); tuc=$((tuc + uc))
    if [ "$v" -eq 0 ] && [ "$c" -eq 0 ] && ! $VERBOSE; then continue; fi
    if [ "$TRAFFIC_TOP" -gt 0 ] && [ "$shown" -ge "$TRAFFIC_TOP" ]; then continue; fi
    shown=$((shown + 1))
    printf "  %-45s %8s %8s %8s %8s\n" "$nwo" "$v" "$uv" "$c" "$uc"
  done < <(sort -t$'\t' -k${sort_col} -rn "$totals_file")
  printf "  ${DIM}%-45s %8s %8s %8s %8s${NC}\n" "TOTAL" "$tv" "$tuv" "$tc" "$tuc"

  if $TRAFFIC_PATHS || $TRAFFIC_REFERRERS; then
    while IFS= read -r nwo; do
      [ -z "$nwo" ] && continue
      if $TRAFFIC_PATHS; then
        local paths
        paths=$(gh_api_try "$nwo" "repos/${nwo}/traffic/popular/paths") || continue
        if [ "$(printf '%s' "$paths" | jq 'length')" -gt 0 ]; then
          echo ""
          echo -e "  ${BOLD}Top paths — ${nwo}${NC}"
          printf '%s' "$paths" | jq -r '.[0:10][] | "    \(.count)\t\(.uniques)\t\(.path)"' \
            | while IFS=$'\t' read -r cnt uq p; do printf "    %6s %6s  %s\n" "$cnt" "$uq" "$p"; done
        fi
      fi
      if $TRAFFIC_REFERRERS; then
        local refs
        refs=$(gh_api_try "$nwo" "repos/${nwo}/traffic/popular/referrers") || continue
        if [ "$(printf '%s' "$refs" | jq 'length')" -gt 0 ]; then
          echo ""
          echo -e "  ${BOLD}Top referrers — ${nwo}${NC}"
          printf '%s' "$refs" | jq -r '.[0:10][] | "    \(.count)\t\(.uniques)\t\(.referrer)"' \
            | while IFS=$'\t' read -r cnt uq r; do printf "    %6s %6s  %s\n" "$cnt" "$uq" "$r"; done
        fi
      fi
    done < "$repo_file"
  fi

  echo ""
  print_skips
}
# =============================================================================
# COMMAND: notifications
# =============================================================================

# ── Defaults ─────────────────────────────────────────────────────────────────
NOTIF_REPO=""
NOTIF_REASON=""
NOTIF_TYPE=""
NOTIF_DAYS=""
NOTIF_LIMIT=0
NOTIF_FORMAT="text"
NOTIF_ALL=false
NOTIF_MARK_READ=false
NOTIF_UNSUB=false

NOTIF_REASONS="assign author comment ci_activity invitation manual mention review_requested security_alert state_change subscribed team_mention"

cmd_notifications_usage() {
  cat <<EOF
${BOLD}github-helpers notifications${NC} ${DIM}v${VERSION}${NC} — Triage your notification inbox
                                        ${DIM}(alias: github-helpers notifs)${NC}

${BOLD}USAGE${NC}
  github-helpers notifications [filters]
  github-helpers notifications [filters] --mark-read
  github-helpers notifications --repo OWNER/NAME --all --unsubscribe

${BOLD}FILTERS${NC}
  --repo OWNER/NAME       Only this repository
  --reason REASON         ${DIM}assign, author, comment, ci_activity, invitation, manual,${NC}
                          ${DIM}mention, review_requested, security_alert, state_change,${NC}
                          ${DIM}subscribed, team_mention${NC}
  --type TYPE             Issue, PullRequest, Release, Discussion, CheckSuite...
  --older-than N          Not updated in the last N days
  --unread                Only unread ${DIM}(default)${NC}
  --all                   Include already-read notifications
  --limit N               Cap the number shown

${BOLD}ACTIONS${NC}
  --mark-read             Mark the matched notifications as read
  --unsubscribe           Mute the matched threads permanently

${BOLD}I/O${NC}
  --format FORMAT         text, json, csv or md (default: text)
  --dry-run               Preview only
  -y, --yes               Skip confirmation prompt
  -v, --verbose           Show more detail
  -h, --help              Show this help

${BOLD}EXAMPLES${NC}
  # clear a week of CI noise
  github-helpers notifications --reason ci_activity --older-than 7 --mark-read --dry-run
  github-helpers notifications --reason ci_activity --older-than 7 --mark-read -y

  # permanently mute every thread in one repo (--all covers read threads too)
  github-helpers notifications --repo owner/repo --all --unsubscribe --mark-read

${BOLD}NOTE${NC}
  gh does not request the 'notifications' scope by default:
    gh auth refresh -h github.com -s notifications

  --unsubscribe sets the thread to "ignored" rather than just dropping the
  subscription, because a plain unsubscribe silently resubscribes you on the
  next comment.
EOF
  exit 0
}

cmd_notifications_parse_args() {
  while [ $# -gt 0 ]; do
    case "$1" in
      --repo)        need_arg "--repo" "${2:-}"; NOTIF_REPO="$2"; shift 2 ;;
      --reason)      need_arg "--reason" "${2:-}"; NOTIF_REASON="$2"; shift 2 ;;
      --type)        need_arg "--type" "${2:-}"; NOTIF_TYPE="$2"; shift 2 ;;
      --older-than)  need_arg "--older-than" "${2:-}"; NOTIF_DAYS="$2"; shift 2 ;;
      --limit)       need_arg "--limit" "${2:-}"; NOTIF_LIMIT="$2"; shift 2 ;;
      --format)      need_arg "--format" "${2:-}"; NOTIF_FORMAT="$2"; shift 2 ;;
      --unread)      NOTIF_ALL=false; shift ;;
      --all)         NOTIF_ALL=true; shift ;;
      --list)        shift ;;
      --mark-read)   NOTIF_MARK_READ=true; shift ;;
      --unsubscribe) NOTIF_UNSUB=true; shift ;;
      --dry-run)     DRY_RUN=true; shift ;;
      -y|--yes)      AUTO_YES=true; shift ;;
      -v|--verbose)  VERBOSE=true; shift ;;
      -h|--help)     cmd_notifications_usage ;;
      *) die "notifications: unknown option: $1" ;;
    esac
  done

  case "$NOTIF_FORMAT" in text|json|csv|md) ;; *) die "notifications: invalid --format '${NOTIF_FORMAT}' (use text, json, csv or md)" ;; esac
  [ -n "$NOTIF_DAYS" ] && { [[ "$NOTIF_DAYS" =~ ^[0-9]+$ ]] || die "notifications: --older-than must be a whole number of days"; }
  [[ "$NOTIF_LIMIT" =~ ^[0-9]+$ ]] || die "notifications: --limit must be a whole number"
  [ -n "$NOTIF_REPO" ] && [[ "$NOTIF_REPO" != */* ]] && die "notifications: --repo must be OWNER/NAME"
  if [ -n "$NOTIF_REASON" ]; then
    case " $NOTIF_REASONS " in
      *" $NOTIF_REASON "*) ;;
      *) die "notifications: unknown --reason '${NOTIF_REASON}' (valid: ${NOTIF_REASONS// /, })" ;;
    esac
  fi
  if [ "$NOTIF_FORMAT" != "text" ] && { $NOTIF_MARK_READ || $NOTIF_UNSUB; }; then
    die "notifications: --format is for reporting — drop --mark-read/--unsubscribe"
  fi
  return 0
}

cmd_notifications_main() {
  cmd_notifications_parse_args "$@"
  preflight_check
  skip_init

  local out=1
  [ "$NOTIF_FORMAT" != "text" ] && out=2

  local cutoff=""
  [ -n "$NOTIF_DAYS" ] && cutoff=$(cutoff_date "$NOTIF_DAYS" days)

  {
    header "Notifications"
    [ -n "$NOTIF_REPO" ] && echo -e "  Repo:      ${BOLD}${NOTIF_REPO}${NC}"
    [ -n "$NOTIF_REASON" ] && echo -e "  Reason:    ${BOLD}${NOTIF_REASON}${NC}"
    [ -n "$NOTIF_TYPE" ] && echo -e "  Type:      ${BOLD}${NOTIF_TYPE}${NC}"
    [ -n "$cutoff" ] && echo -e "  Older than:${BOLD} ${NOTIF_DAYS}${NC} days (before ${cutoff%%T*})"
    $NOTIF_ALL && echo -e "  Include:   ${BOLD}read and unread${NC}" || echo -e "  Include:   ${BOLD}unread only${NC}"
    $DRY_RUN && echo -e "  Mode:      ${YELLOW}DRY RUN${NC}"
    echo ""
  } >&$out

  # `before=` is a real server-side filter on updated_at, so "older than N
  # days" is a short request instead of a full-inbox download.
  local path="notifications?all=${NOTIF_ALL}&per_page=100"
  [ -n "$NOTIF_REPO" ] && path="repos/${NOTIF_REPO}/notifications?all=${NOTIF_ALL}&per_page=100"
  [ -n "$cutoff" ] && path="${path}&before=${cutoff}"

  # Taken before the listing: what arrives after it is not in the list.
  local listed_at raw
  listed_at=$(cutoff_date 0 days)
  raw=$(gh_paginate "notifications" "$path") || {
    scope_hint "notifications"
    print_skips
    exit 0
  }

  local rows
  rows=$(printf '%s' "$raw" | jq -c \
    --arg reason "$NOTIF_REASON" --arg type "$NOTIF_TYPE" --arg cutoff "$cutoff" '
    [ .[]
      | select($reason == "" or .reason == $reason)
      | select($type   == "" or (.subject.type // "") == $type)
      | select($cutoff == "" or .updated_at < $cutoff)
      | { id: .id,
          repo: (.repository.full_name // "?"),
          reason: .reason,
          type: (.subject.type // "?"),
          title: ((.subject.title // "") | gsub("[\t\n\r]"; " ") | .[0:70]),
          unread: .unread,
          updated: .updated_at,
          age: (((now - (.updated_at | fromdateiso8601)) / 86400) | floor) } ]
    | sort_by(.repo, -.age)')

  local total capped=false
  total=$(printf '%s' "$rows" | jq 'length')
  if [ "$NOTIF_LIMIT" -gt 0 ] && [ "$total" -gt "$NOTIF_LIMIT" ]; then
    capped=true
    warn "notifications: limited to ${NOTIF_LIMIT} of ${total} — raise it with --limit"
    rows=$(printf '%s' "$rows" | jq -c --argjson limit "$NOTIF_LIMIT" '.[0:$limit]')
    total="$NOTIF_LIMIT"
  fi
  if [ "$total" -eq 0 ]; then
    echo -e "${GREEN}Inbox clear — nothing matches.${NC}" >&$out
    print_skips
    exit 0
  fi

  if [ "$NOTIF_FORMAT" != "text" ]; then
    render_rows "$NOTIF_FORMAT" "$(printf '%s' "$rows" | jq 'map({repo, reason, type, title, age, unread, updated})')"
    print_skips
    exit 0
  fi

  echo -e "${YELLOW}${total} notification(s)${NC}"
  echo ""
  local last_repo="" repo reason type title age unread rcol reason_pad age_pad type_pad
  while IFS=$'\t' read -r repo reason type title age unread; do
    if [ "$repo" != "$last_repo" ]; then
      [ -n "$last_repo" ] && echo ""
      local n_in_repo
      n_in_repo=$(printf '%s' "$rows" | jq --arg r "$repo" '[.[] | select(.repo == $r)] | length')
      echo -e "  ${BOLD}${repo}${NC} ${DIM}(${n_in_repo})${NC}"
      last_repo="$repo"
    fi
    case "$reason" in
      security_alert)                    rcol="$RED" ;;
      mention|review_requested|assign)   rcol="$YELLOW" ;;
      *)                                 rcol="$DIM" ;;
    esac
    # Pad first, colour after: a colour code inside %-Ns breaks the column.
    printf -v reason_pad '%-16s' "$reason"
    printf -v age_pad    '%4s'   "${age}d"
    printf -v type_pad   '%-13s' "$type"
    echo -e "    ${rcol}${reason_pad}${NC} ${DIM}${age_pad}${NC}  ${type_pad} ${title}"
  done < <(printf '%s' "$rows" | jq -r '.[] | [.repo, .reason, .type, .title, (.age|tostring), (.unread|tostring)] | @tsv')
  echo ""

  if ! $NOTIF_MARK_READ && ! $NOTIF_UNSUB; then
    print_skips
    exit 0
  fi

  if $DRY_RUN; then
    echo -e "${YELLOW}DRY RUN — nothing was changed.${NC}"
    print_skips
    exit 0
  fi

  local -a actions=()
  $NOTIF_UNSUB && actions+=("unsubscribe")
  $NOTIF_MARK_READ && actions+=("mark read")
  local action_str
  action_str=$(printf '%s and ' "${actions[@]}"); action_str="${action_str% and }"
  action_str="$(printf '%s' "${action_str:0:1}" | tr '[:lower:]' '[:upper:]')${action_str:1}"
  if ! confirm "${action_str} ${total} notification(s)?"; then
    echo "Cancelled."
    exit 0
  fi

  # PUT /notifications marks EVERYTHING read up to last_read_at, so it is only
  # equivalent to the selection when no reason/type predicate or --limit
  # narrowed it.
  if $NOTIF_MARK_READ && ! $NOTIF_UNSUB && ! $capped && [ -z "$NOTIF_REASON" ] && [ -z "$NOTIF_TYPE" ]; then
    local bulk_path="notifications" stamp
    [ -n "$NOTIF_REPO" ] && bulk_path="repos/${NOTIF_REPO}/notifications"
    stamp="${cutoff:-$listed_at}"
    if jq -n --arg t "$stamp" '{last_read_at: $t, read: true}' \
         | gh api --method PUT "$bulk_path" --input - &>/dev/null; then
      echo -e "${GREEN}Done!${NC} Marked everything up to ${BOLD}${stamp%%T*}${NC} as read ${DIM}(1 request)${NC}"
    else
      die "notifications: bulk mark-read failed"
    fi
    print_skips
    exit 0
  fi

  local marked=0 muted=0 fail=0 id
  while IFS= read -r id; do
    [ -z "$id" ] && continue
    if $NOTIF_UNSUB; then
      if jq -n '{ignored: true}' | gh api --method PUT "notifications/threads/${id}/subscription" --input - &>/dev/null; then
        muted=$((muted + 1))
      else
        fail=$((fail + 1))
      fi
    fi
    if $NOTIF_MARK_READ; then
      if gh api --method PATCH "notifications/threads/${id}" &>/dev/null; then
        marked=$((marked + 1))
      else
        fail=$((fail + 1))
      fi
    fi
  done < <(printf '%s' "$rows" | jq -r '.[].id')

  echo ""
  echo -e "${GREEN}Done!${NC} Marked read: ${BOLD}${marked}${NC}, Muted: ${BOLD}${muted}${NC}, Failed: ${BOLD}${fail}${NC}"
  print_skips
}

# =============================================================================
# COMMAND: invite-cleanup
# =============================================================================

# ── Defaults ─────────────────────────────────────────────────────────────────
INVITE_ORG=""
INVITE_REPO=""
INVITE_DAYS=""
INVITE_DIRECTION="incoming"
INVITE_ACCEPT=false
INVITE_DECLINE=false

cmd_invite_cleanup_usage() {
  cat <<EOF
${BOLD}github-helpers invite-cleanup${NC} ${DIM}v${VERSION}${NC} — Pending repository and org invitations

${BOLD}USAGE${NC}
  github-helpers invite-cleanup
  github-helpers invite-cleanup --accept --repo OWNER/NAME
  github-helpers invite-cleanup --outgoing --org my-company --decline --older-than 30

${BOLD}OPTIONS${NC}
  --incoming              Invitations sent TO you ${DIM}(default)${NC}
  --outgoing              Invitations YOU sent ${DIM}(requires --repo or --org)${NC}
  --repo OWNER/NAME       Restrict to one repository
  --org NAME              Restrict to one organization
  --older-than N          Only invitations older than N days
  --accept                Accept the listed invitations
  --decline               Decline them ${DIM}(revoke, in --outgoing mode)${NC}
  --dry-run               Preview only
  -y, --yes               Skip confirmation prompt
  -v, --verbose           Show more detail
  -h, --help              Show this help

${BOLD}EXAMPLES${NC}
  github-helpers invite-cleanup
  github-helpers invite-cleanup --accept --repo friend/project
  github-helpers invite-cleanup --decline
  github-helpers invite-cleanup --outgoing --org my-company --older-than 60

${BOLD}NOTE${NC}
  Listing is the default; --accept and --decline are never implicit.

  --outgoing requires --repo or --org. GraphQL exposes no outgoing-invitation
  connection, so a whole-account scan would cost one REST call per repository;
  --org answers in a single call via /orgs/{org}/invitations.

  There is no REST endpoint to DECLINE an organization invitation. Those are
  reported with a link and counted under "Manual", not as failures.
EOF
  exit 0
}

cmd_invite_cleanup_parse_args() {
  while [ $# -gt 0 ]; do
    case "$1" in
      --org)         need_arg "--org" "${2:-}"; INVITE_ORG="$2"; shift 2 ;;
      --repo)        need_arg "--repo" "${2:-}"; INVITE_REPO="$2"; shift 2 ;;
      --older-than)  need_arg "--older-than" "${2:-}"; INVITE_DAYS="$2"; shift 2 ;;
      --incoming)    INVITE_DIRECTION="incoming"; shift ;;
      --outgoing)    INVITE_DIRECTION="outgoing"; shift ;;
      --accept)      INVITE_ACCEPT=true; shift ;;
      --decline)     INVITE_DECLINE=true; shift ;;
      --dry-run)     DRY_RUN=true; shift ;;
      -y|--yes)      AUTO_YES=true; shift ;;
      -v|--verbose)  VERBOSE=true; shift ;;
      -h|--help)     cmd_invite_cleanup_usage ;;
      *) die "invite-cleanup: unknown option: $1" ;;
    esac
  done

  $INVITE_ACCEPT && $INVITE_DECLINE && die "invite-cleanup: --accept and --decline are mutually exclusive"
  [ -n "$INVITE_DAYS" ] && { [[ "$INVITE_DAYS" =~ ^[0-9]+$ ]] || die "invite-cleanup: --older-than must be a whole number of days"; }
  [ -n "$INVITE_REPO" ] && [[ "$INVITE_REPO" != */* ]] && die "invite-cleanup: --repo must be OWNER/NAME"
  if [ "$INVITE_DIRECTION" = "outgoing" ]; then
    [ -z "$INVITE_ORG" ] && [ -z "$INVITE_REPO" ] \
      && die "invite-cleanup: --outgoing requires --repo or --org (a full-account scan costs one request per repo)"
    $INVITE_ACCEPT && die "invite-cleanup: --accept makes no sense for invitations you sent"
  fi
  return 0
}

cmd_invite_cleanup_main() {
  cmd_invite_cleanup_parse_args "$@"
  preflight_check
  skip_init

  local cutoff=""
  [ -n "$INVITE_DAYS" ] && cutoff=$(cutoff_date "$INVITE_DAYS" days)

  header "Invitations"
  echo -e "  Direction: ${BOLD}${INVITE_DIRECTION}${NC}"
  [ -n "$INVITE_ORG" ] && echo -e "  Org:       ${BOLD}${INVITE_ORG}${NC}"
  [ -n "$INVITE_REPO" ] && echo -e "  Repo:      ${BOLD}${INVITE_REPO}${NC}"
  [ -n "$cutoff" ] && echo -e "  Older than:${BOLD} ${INVITE_DAYS}${NC} days"
  $DRY_RUN && echo -e "  Mode:      ${YELLOW}DRY RUN${NC}"
  echo ""

  local items
  items=$(tmp_new)

  if [ "$INVITE_DIRECTION" = "incoming" ]; then
    local repo_inv org_inv
    repo_inv=$(gh_paginate "repository invitations" "user/repository_invitations?per_page=100") || repo_inv='[]'
    printf '%s' "$repo_inv" | jq -r --arg cutoff "$cutoff" --arg repo "$INVITE_REPO" --arg org "$INVITE_ORG" '
      .[] | select($cutoff == "" or .created_at < $cutoff)
          | select(if $repo != "" then .repository.full_name == $repo
                   else $org == "" or (.repository.full_name | ascii_downcase | startswith(($org | ascii_downcase) + "/")) end)
          | ["repo", (.id|tostring), .repository.full_name, (.inviter.login // "?"),
             (.permissions // "?"), .created_at, (if .expired then "expired" else "" end)] | @tsv' >> "$items"

    # GitHub gives no date for these: --older-than cannot tell, and leaves them.
    org_inv='[]'
    if [ -n "$cutoff" ]; then
      warn "invite-cleanup: organization invitations have no date, --older-than leaves them out"
    elif [ -z "$INVITE_REPO" ] || [ -n "$INVITE_ORG" ]; then
      org_inv=$(gh_paginate "org memberships" "user/memberships/orgs?state=pending&per_page=100") || org_inv='[]'
    fi
    printf '%s' "$org_inv" | jq -r --arg org "$INVITE_ORG" '
      .[] | select(.state == "pending")
          | select($org == "" or (.organization.login | ascii_downcase) == ($org | ascii_downcase))
          | ["org", .organization.login, .organization.login, "-", (.role // "member"), "", ""] | @tsv' >> "$items"
  else
    if [ -n "$INVITE_ORG" ]; then
      local oi
      oi=$(gh_paginate "orgs/${INVITE_ORG}/invitations" "orgs/${INVITE_ORG}/invitations?per_page=100") || oi='[]'
      printf '%s' "$oi" | jq -r --arg org "$INVITE_ORG" --arg cutoff "$cutoff" '
        .[] | select($cutoff == "" or .created_at < $cutoff)
            | ["orgout", (.id|tostring), $org, (.login // .email // "?"),
               (.role // "?"), (.created_at // ""), ""] | @tsv' >> "$items"
    fi
    if [ -n "$INVITE_REPO" ]; then
      local ri
      ri=$(gh_paginate "$INVITE_REPO" "repos/${INVITE_REPO}/invitations?per_page=100") || ri='[]'
      printf '%s' "$ri" | jq -r --arg repo "$INVITE_REPO" --arg cutoff "$cutoff" '
        .[] | select($cutoff == "" or .created_at < $cutoff)
            | ["repoout", (.id|tostring), $repo, (.invitee.login // "?"),
               (.permissions // "?"), .created_at, ""] | @tsv' >> "$items"
    fi
  fi

  local total
  total=$(count_lines "$items")
  if [ "$total" -eq 0 ]; then
    echo -e "${GREEN}No pending invitations.${NC}"
    print_skips
    exit 0
  fi

  echo -e "${YELLOW}${total} pending invitation(s)${NC}"
  echo ""
  local kind id subject who perm created flag
  while IFS=$'\t' read -r kind id subject who perm created flag; do
    local label="${created%%T*}"
    [ -n "$flag" ] && label="${label} ${YELLOW}${flag}${NC}"
    case "$kind" in
      repo)     echo -e "  ${DIM}repo${NC}  ${BOLD}${subject}${NC}  from ${who}  ${perm}  ${DIM}${label}${NC}" ;;
      org)      echo -e "  ${DIM}org${NC}   ${BOLD}${subject}${NC}  role ${perm}" ;;
      orgout)   echo -e "  ${DIM}org${NC}   ${BOLD}${subject}${NC}  -> ${who}  ${perm}  ${DIM}${label}${NC}" ;;
      repoout)  echo -e "  ${DIM}repo${NC}  ${BOLD}${subject}${NC}  -> ${who}  ${perm}  ${DIM}${label}${NC}" ;;
    esac
  done < "$items"
  echo ""

  if ! $INVITE_ACCEPT && ! $INVITE_DECLINE; then
    print_skips
    exit 0
  fi
  if $DRY_RUN; then
    echo -e "${YELLOW}DRY RUN — nothing was changed.${NC}"
    print_skips
    exit 0
  fi

  local verb="Accept"
  $INVITE_DECLINE && { verb="Decline"; [ "$INVITE_DIRECTION" = "outgoing" ] && verb="Revoke"; }
  if ! confirm "${verb} ${total} invitation(s)?"; then
    echo "Cancelled."
    exit 0
  fi

  local ok=0 fail=0 manual=0
  while IFS=$'\t' read -r kind id subject who perm created flag; do
    case "${kind}:$($INVITE_ACCEPT && echo accept || echo decline)" in
      repo:accept)
        gh api --method PATCH "user/repository_invitations/${id}" &>/dev/null && ok=$((ok+1)) || fail=$((fail+1)) ;;
      repo:decline)
        gh api --method DELETE "user/repository_invitations/${id}" &>/dev/null && ok=$((ok+1)) || fail=$((fail+1)) ;;
      org:accept)
        jq -n '{state:"active"}' | gh api --method PATCH "user/memberships/orgs/${subject}" --input - &>/dev/null \
          && ok=$((ok+1)) || fail=$((fail+1)) ;;
      org:decline)
        manual=$((manual+1))
        echo -e "  ${DIM}${subject}: declining an org invitation is not exposed by the REST API${NC}"
        echo -e "  ${DIM}  -> https://github.com/orgs/${subject}/invitation${NC}" ;;
      orgout:decline)
        gh api --method DELETE "orgs/${subject}/invitations/${id}" &>/dev/null && ok=$((ok+1)) || fail=$((fail+1)) ;;
      repoout:decline)
        gh api --method DELETE "repos/${subject}/invitations/${id}" &>/dev/null && ok=$((ok+1)) || fail=$((fail+1)) ;;
      *) manual=$((manual+1)) ;;
    esac
  done < "$items"

  echo ""
  echo -e "${GREEN}Done!${NC} ${verb}d: ${BOLD}${ok}${NC}, Manual: ${BOLD}${manual}${NC}, Failed: ${BOLD}${fail}${NC}"
  print_skips
}
# =============================================================================
# COMMAND: org-audit
# =============================================================================

# ── Defaults ─────────────────────────────────────────────────────────────────
ORG_AUDIT_ORG=""
ORG_AUDIT_FORMAT="text"
ORG_AUDIT_ONLY_2FA=false
ORG_AUDIT_ONLY_ADMINS=false
ORG_AUDIT_FAIL_ON_ISSUES=false
ORG_AUDIT_CHECKS=""

cmd_org_audit_usage() {
  cat <<EOF
${BOLD}github-helpers org-audit${NC} ${DIM}v${VERSION}${NC} — Organization security and membership posture

${BOLD}USAGE${NC}
  github-helpers org-audit --org NAME [options]

${BOLD}OPTIONS${NC}
  --org NAME              Organization to audit ${DIM}(required)${NC}
  --2fa                   Only the two-factor checks
  --admins                Only the owner-count check
  --format FORMAT         text, json or csv (default: text)
  --fail-on-issues        Exit non-zero when the audit finds problems
  -v, --verbose           Show more detail
  -h, --help              Show this help

${BOLD}CHECKS${NC}
  2fa_required            Two-factor enforced organization-wide
  2fa_members             Members with two-factor disabled
  owner_count             Too many, or too few, owners
  outside_collaborators   Number of outside collaborators
  pending_invitations     Stale invitations still outstanding
  default_repo_permission Base permission granted on every new repo
  member_repo_creation    Whether members can create public repos
  teams                   Access managed through teams rather than per person

${BOLD}EXIT CODES${NC} (only with --fail-on-issues)
  0  no problems            2  at least one FAIL
  1  fatal error            3  no FAIL or SKIP, at least one WARN
                            4  no FAIL, but a check could not run (SKIP)
  ${DIM}An incomplete audit outranks a known warning: you cannot know what the${NC}
  ${DIM}check that did not run would have found.${NC}

${BOLD}EXAMPLES${NC}
  github-helpers org-audit --org my-company
  github-helpers org-audit --org my-company --format json | jq .summary
  github-helpers org-audit --org my-company --fail-on-issues   ${DIM}# in CI${NC}

${BOLD}NOTE${NC}
  This is org-level only and never iterates repositories. For per-repository
  outside-collaborator access, use ${BOLD}collaborator-audit${NC}.

  Several endpoints are owner-only; as a plain member most checks report SKIP:
    gh auth refresh -h github.com -s read:org,admin:org
EOF
  exit 0
}

cmd_org_audit_parse_args() {
  while [ $# -gt 0 ]; do
    case "$1" in
      --org)            need_arg "--org" "${2:-}"; ORG_AUDIT_ORG="$2"; shift 2 ;;
      --format)         need_arg "--format" "${2:-}"; ORG_AUDIT_FORMAT="$2"; shift 2 ;;
      --2fa)            ORG_AUDIT_ONLY_2FA=true; shift ;;
      --admins)         ORG_AUDIT_ONLY_ADMINS=true; shift ;;
      --fail-on-issues) ORG_AUDIT_FAIL_ON_ISSUES=true; shift ;;
      -v|--verbose)     VERBOSE=true; shift ;;
      -h|--help)        cmd_org_audit_usage ;;
      *) die "org-audit: unknown option: $1" ;;
    esac
  done
  [ -z "$ORG_AUDIT_ORG" ] && die "org-audit: --org is required"
  case "$ORG_AUDIT_FORMAT" in text|json|csv) ;; *) die "org-audit: invalid --format '${ORG_AUDIT_FORMAT}' (use text, json or csv)" ;; esac
  return 0
}

# audit_check <id> <PASS|WARN|FAIL|SKIP> <message> [json-value]
# One JSON line per check. Text, JSON, CSV and the exit code are all pure
# functions of this ledger, so they cannot drift, and it survives subshells.
audit_check() {
  jq -nc --arg id "$1" --arg status "$2" --arg message "$3" \
         --argjson value "${4:-null}" \
         '{id:$id, status:$status, message:$message, value:$value}' >> "$ORG_AUDIT_CHECKS"
}

cmd_org_audit_wants() {
  # With no --2fa/--admins selector every check runs.
  if ! $ORG_AUDIT_ONLY_2FA && ! $ORG_AUDIT_ONLY_ADMINS; then return 0; fi
  case "$1" in
    2fa_required|2fa_members) $ORG_AUDIT_ONLY_2FA ;;
    owner_count)              $ORG_AUDIT_ONLY_ADMINS ;;
    *) return 1 ;;
  esac
}

cmd_org_audit_main() {
  cmd_org_audit_parse_args "$@"
  preflight_check
  skip_init
  ORG_AUDIT_CHECKS=$(tmp_new)

  local out=1
  [ "$ORG_AUDIT_FORMAT" != "text" ] && out=2

  {
    header "Org Audit"
    echo -e "  Org: ${BOLD}${ORG_AUDIT_ORG}${NC}"
    echo ""
  } >&$out

  # One request feeds four checks plus the plan line.
  local org_json
  org_json=$(gh_api_try "$ORG_AUDIT_ORG" "orgs/${ORG_AUDIT_ORG}") || {
    scope_hint "read:org,admin:org"
    die "org-audit: cannot read organization '${ORG_AUDIT_ORG}'"
  }

  local members_total=0 mem
  mem=$(gh_paginate "${ORG_AUDIT_ORG} members" "orgs/${ORG_AUDIT_ORG}/members?per_page=100") \
    && members_total=$(printf '%s' "$mem" | jq 'length') || members_total=0

  # ── 1. 2FA enforced org-wide ───────────────────────────────────────────────
  local twofa
  twofa=$(printf '%s' "$org_json" | jq -r '.two_factor_requirement_enabled // "null"')
  if cmd_org_audit_wants 2fa_required; then
    case "$twofa" in
      true)  audit_check 2fa_required PASS "enforced organization-wide" true ;;
      false) audit_check 2fa_required FAIL "not enforced organization-wide" false ;;
      *)     audit_check 2fa_required SKIP "only visible to organization owners" ;;
    esac
  fi

  # ── 2. Members without 2FA (pointless when 2FA is already enforced) ────────
  if cmd_org_audit_wants 2fa_members && [ "$twofa" != "true" ]; then
    local nofa
    if nofa=$(gh_paginate "${ORG_AUDIT_ORG} 2fa_disabled" "orgs/${ORG_AUDIT_ORG}/members?filter=2fa_disabled&per_page=100"); then
      local n
      n=$(printf '%s' "$nofa" | jq 'length')
      if [ "$n" -eq 0 ]; then
        audit_check 2fa_members PASS "every member has two-factor enabled" 0
      else
        audit_check 2fa_members FAIL "${n} member(s) without two-factor: $(printf '%s' "$nofa" | jq -r '.[0:20] | map(.login) | join(", ")')" "$n"
      fi
    else
      audit_check 2fa_members SKIP "owner-only endpoint"
    fi
  elif cmd_org_audit_wants 2fa_members; then
    audit_check 2fa_members PASS "not applicable — two-factor is enforced for everyone" 0
  fi

  # ── 3. Owner count ─────────────────────────────────────────────────────────
  if cmd_org_audit_wants owner_count; then
    local admins
    if admins=$(gh_paginate "${ORG_AUDIT_ORG} admins" "orgs/${ORG_AUDIT_ORG}/members?role=admin&per_page=100"); then
      local n cap
      n=$(printf '%s' "$admins" | jq 'length')
      cap=$(( members_total / 10 )); [ "$cap" -lt 3 ] && cap=3
      if [ "$n" -eq 0 ]; then
        audit_check owner_count FAIL "no owner visible" 0
      elif [ "$n" -eq 1 ]; then
        audit_check owner_count WARN "a single owner — bus factor of one" 1
      elif [ "$n" -gt "$cap" ]; then
        audit_check owner_count WARN "${n} owners for ${members_total} members" "$n"
      else
        audit_check owner_count PASS "${n} owner(s) for ${members_total} members" "$n"
      fi
    else
      audit_check owner_count SKIP "cannot list organization admins"
    fi
  fi

  # ── 4. Outside collaborators ───────────────────────────────────────────────
  if cmd_org_audit_wants outside_collaborators; then
    local oc
    if oc=$(gh_paginate "${ORG_AUDIT_ORG} outside collaborators" "orgs/${ORG_AUDIT_ORG}/outside_collaborators?per_page=100"); then
      local n
      n=$(printf '%s' "$oc" | jq 'length')
      if [ "$n" -eq 0 ]; then
        audit_check outside_collaborators PASS "none" 0
      elif [ "$members_total" -gt 0 ] && [ "$n" -gt "$members_total" ]; then
        audit_check outside_collaborators FAIL "${n} outside collaborators for ${members_total} members" "$n"
      else
        audit_check outside_collaborators WARN "${n} outside collaborator(s) — audit their per-repo access" "$n"
      fi
    else
      audit_check outside_collaborators SKIP "cannot list outside collaborators"
    fi
  fi

  # ── 5. Pending invitations ─────────────────────────────────────────────────
  if cmd_org_audit_wants pending_invitations; then
    local inv
    if inv=$(gh_paginate "${ORG_AUDIT_ORG} invitations" "orgs/${ORG_AUDIT_ORG}/invitations?per_page=100"); then
      local n stale cut
      n=$(printf '%s' "$inv" | jq 'length')
      cut=$(cutoff_date 30 days)
      stale=$(printf '%s' "$inv" | jq --arg c "$cut" '[.[] | select((.created_at // "") < $c)] | length')
      if [ "$n" -eq 0 ]; then
        audit_check pending_invitations PASS "none outstanding" 0
      elif [ "$stale" -gt 0 ]; then
        audit_check pending_invitations WARN "${stale} of ${n} invitation(s) older than 30 days" "$stale"
      else
        audit_check pending_invitations PASS "${n} recent invitation(s)" "$n"
      fi
    else
      audit_check pending_invitations SKIP "cannot list organization invitations"
    fi
  fi

  # ── 6. Default repository permission ───────────────────────────────────────
  if cmd_org_audit_wants default_repo_permission; then
    local perm
    perm=$(printf '%s' "$org_json" | jq -r '.default_repository_permission // "null"')
    case "$perm" in
      none|read) audit_check default_repo_permission PASS "every member gets '${perm}' on new repos" "\"$perm\"" ;;
      write)     audit_check default_repo_permission WARN "every member gets 'write' on new repos" "\"$perm\"" ;;
      admin)     audit_check default_repo_permission FAIL "every member gets 'admin' on new repos" "\"$perm\"" ;;
      *)         audit_check default_repo_permission SKIP "only visible to organization owners" ;;
    esac
  fi

  # ── 7. Member repository creation ──────────────────────────────────────────
  if cmd_org_audit_wants member_repo_creation; then
    local can_pub can_any
    can_pub=$(printf '%s' "$org_json" | jq -r '.members_can_create_public_repositories // "null"')
    can_any=$(printf '%s' "$org_json" | jq -r '.members_can_create_repositories // "null"')
    if [ "$can_pub" = "null" ] && [ "$can_any" = "null" ]; then
      audit_check member_repo_creation SKIP "only visible to organization owners"
    elif [ "$can_pub" = "true" ]; then
      audit_check member_repo_creation WARN "any member can create PUBLIC repositories" true
    else
      audit_check member_repo_creation PASS "members cannot create public repositories" false
    fi
  fi

  # ── 8. Teams ───────────────────────────────────────────────────────────────
  if cmd_org_audit_wants teams; then
    local teams
    if teams=$(gh_paginate "${ORG_AUDIT_ORG} teams" "orgs/${ORG_AUDIT_ORG}/teams?per_page=100"); then
      local n
      n=$(printf '%s' "$teams" | jq 'length')
      if [ "$n" -eq 0 ] && [ "$members_total" -gt 5 ]; then
        audit_check teams WARN "no teams for ${members_total} members — access is managed person by person" 0
      else
        audit_check teams PASS "${n} team(s)" "$n"
      fi
    else
      audit_check teams SKIP "cannot list teams"
    fi
  fi

  # ── Render ─────────────────────────────────────────────────────────────────
  local n_fail n_warn n_skip n_pass
  n_fail=$(grep -c '"status":"FAIL"' "$ORG_AUDIT_CHECKS" || true)
  n_warn=$(grep -c '"status":"WARN"' "$ORG_AUDIT_CHECKS" || true)
  n_skip=$(grep -c '"status":"SKIP"' "$ORG_AUDIT_CHECKS" || true)
  n_pass=$(grep -c '"status":"PASS"' "$ORG_AUDIT_CHECKS" || true)

  case "$ORG_AUDIT_FORMAT" in
    json)
      jq -s --arg org "$ORG_AUDIT_ORG" \
        '{org:$org, checks:., summary:(group_by(.status) | map({key:.[0].status, value:length}) | from_entries)}' \
        "$ORG_AUDIT_CHECKS"
      ;;
    csv)
      jq -s -r '["check","status","message","value"], (.[] | [.id, .status, .message, (.value|tostring)]) | @csv' \
        "$ORG_AUDIT_CHECKS"
      ;;
    text)
      local id status message col pad
      while IFS=$'\t' read -r id status message; do
        case "$status" in
          PASS) col="$GREEN" ;; WARN) col="$YELLOW" ;; FAIL) col="$RED" ;; *) col="$DIM" ;;
        esac
        printf -v pad '%-4s' "$status"
        printf -v id_pad '%-24s' "$id"
        echo -e "  ${col}${pad}${NC}  ${id_pad} ${message}"
        [ "$id" = "outside_collaborators" ] && [ "$status" != "PASS" ] \
          && echo -e "        ${DIM}-> github-helpers collaborator-audit --org ${ORG_AUDIT_ORG}${NC}"
      done < <(jq -r '[.id, .status, .message] | @tsv' "$ORG_AUDIT_CHECKS")

      local seats filled
      seats=$(printf '%s' "$org_json" | jq -r '.plan.seats // empty')
      filled=$(printf '%s' "$org_json" | jq -r '.plan.filled_seats // empty')
      # Free plans report seats: 0, which would render as "150/0".
      if [ -n "$filled" ]; then
        echo ""
        if [ -n "$seats" ] && [ "$seats" -gt 0 ] 2>/dev/null; then
          echo -e "  ${DIM}INFO  plan: $(printf '%s' "$org_json" | jq -r '.plan.name // "?"') — ${filled}/${seats} seats filled${NC}"
        else
          echo -e "  ${DIM}INFO  plan: $(printf '%s' "$org_json" | jq -r '.plan.name // "?"') — ${filled} member(s)${NC}"
        fi
      fi
      echo ""
      echo -e "  ${GREEN}PASS ${n_pass}${NC}   ${YELLOW}WARN ${n_warn}${NC}   ${RED}FAIL ${n_fail}${NC}   ${DIM}SKIP ${n_skip}${NC}"
      ;;
  esac

  print_skips

  # Precedence FAIL > SKIP > WARN. An incomplete audit outranks a known
  # warning: you do not know what the check that did not run would have found.
  local code=0
  if $ORG_AUDIT_FAIL_ON_ISSUES; then
    if   [ "$n_fail" -gt 0 ]; then code=2
    elif [ "$n_skip" -gt 0 ]; then code=4
    elif [ "$n_warn" -gt 0 ]; then code=3
    fi
  fi
  exit "$code"
}
# =============================================================================
# COMMAND: follow-audit
# =============================================================================

# ── Defaults ─────────────────────────────────────────────────────────────────
FA_NOT_FOLLOWING_BACK=false
FA_NOT_FOLLOWED_BY_ME=false
FA_MUTUALS=false
FA_UNFOLLOW=false
FA_EXCLUDE=""
FA_INACTIVE=""
FA_FORMAT="text"
FA_OUT="unfollow.txt"
FA_SAVE_LIST=false
FA_FROM=""
FA_LIMIT=0

cmd_follow_audit_usage() {
  cat <<EOF
${BOLD}github-helpers follow-audit${NC} ${DIM}v${VERSION}${NC} — Who follows you back, and who does not
                                        ${DIM}(alias: github-helpers follow)${NC}

${BOLD}USAGE${NC}
  github-helpers follow-audit
  github-helpers follow-audit --not-following-back --inactive 365
  github-helpers follow-audit --not-following-back --unfollow --dry-run

${BOLD}SELECTORS${NC}
  --not-following-back    You follow them, they do not follow you ${DIM}(default view)${NC}
  --not-followed-by-me    They follow you, you do not follow back
  --mutuals               Mutual follows

${BOLD}FILTERS${NC}
  --exclude FILE          Logins never to unfollow, one per line ${DIM}(# comments ok)${NC}
  --inactive N            No push to a public repo of theirs in N days
  --limit N               Cap the number listed

${BOLD}ACTION${NC}
  --unfollow              Unfollow ${DIM}(only applies to --not-following-back)${NC}

${BOLD}I/O${NC}
  --dry-run               Preview only — writes an annotated list
  --out FILE              List file (default: ${FA_OUT}), or report file with --format
  --save-list             Save the list even outside --dry-run
  --from FILE             Unfollow the logins listed in FILE, less --exclude
  --format FORMAT         text, json, csv or md (default: text)

${BOLD}FLAGS${NC}
  -y, --yes               Skip confirmation prompt
  -v, --verbose           Show more detail
  -h, --help              Show this help

${BOLD}EXAMPLES${NC}
  github-helpers follow-audit
  github-helpers follow-audit --not-followed-by-me
  github-helpers follow-audit --format csv --out follows.csv
  github-helpers follow-audit --not-following-back --exclude keep.txt --unfollow --dry-run

${BOLD}NOTE${NC}
  The default is read-only. Unfollowing needs --unfollow, and goes through the
  dry-run -> edit the file -> --from loop so a human reads every login first.

  --inactive measures the last push to a PUBLIC repository they own. Someone
  working only in private repos will look inactive; it is a hint, not proof.

  Unfollowing requires the 'user:follow' scope:
    gh auth refresh -h github.com -s user:follow
EOF
  exit 0
}

cmd_follow_audit_parse_args() {
  while [ $# -gt 0 ]; do
    case "$1" in
      --exclude)             need_arg "--exclude" "${2:-}"; FA_EXCLUDE="$2"; shift 2 ;;
      --inactive)            need_arg "--inactive" "${2:-}"; FA_INACTIVE="$2"; shift 2 ;;
      --limit)               need_arg "--limit" "${2:-}"; FA_LIMIT="$2"; shift 2 ;;
      --format)              need_arg "--format" "${2:-}"; FA_FORMAT="$2"; shift 2 ;;
      --out)                 need_arg "--out" "${2:-}"; FA_OUT="$2"; FA_SAVE_LIST=true; shift 2 ;;
      --from)                need_arg "--from" "${2:-}"; FA_FROM="$2"; shift 2 ;;
      --not-following-back)  FA_NOT_FOLLOWING_BACK=true; shift ;;
      --not-followed-by-me)  FA_NOT_FOLLOWED_BY_ME=true; shift ;;
      --mutuals)             FA_MUTUALS=true; shift ;;
      --unfollow)            FA_UNFOLLOW=true; shift ;;
      --save-list)           FA_SAVE_LIST=true; shift ;;
      --dry-run)             DRY_RUN=true; shift ;;
      -y|--yes)              AUTO_YES=true; shift ;;
      -v|--verbose)          VERBOSE=true; shift ;;
      -h|--help)             cmd_follow_audit_usage ;;
      *) die "follow-audit: unknown option: $1" ;;
    esac
  done

  case "$FA_FORMAT" in text|json|csv|md) ;; *) die "follow-audit: invalid --format '${FA_FORMAT}' (use text, json, csv or md)" ;; esac
  [ -n "$FA_INACTIVE" ] && { [[ "$FA_INACTIVE" =~ ^[0-9]+$ ]] || die "follow-audit: --inactive must be a whole number of days"; }
  [[ "$FA_LIMIT" =~ ^[0-9]+$ ]] || die "follow-audit: --limit must be a whole number"

  # A silently-missing whitelist is the disaster case for this command.
  [ -n "$FA_EXCLUDE" ] && [ ! -f "$FA_EXCLUDE" ] && die "follow-audit: file not found: ${FA_EXCLUDE}"
  [ -n "$FA_FROM" ] && [ ! -f "$FA_FROM" ] && die "follow-audit: file not found: ${FA_FROM}"
  if [ -n "$FA_FROM" ] && { [ -n "$FA_INACTIVE" ] || [ "$FA_LIMIT" -gt 0 ] || $FA_NOT_FOLLOWED_BY_ME || $FA_MUTUALS; }; then
    die "follow-audit: --from unfollows the logins listed: only --exclude applies to it"
  fi

  if $FA_UNFOLLOW && { $FA_NOT_FOLLOWED_BY_ME || $FA_MUTUALS; }; then
    die "follow-audit: --unfollow only applies to --not-following-back"
  fi
  if [ "$FA_FORMAT" != "text" ] && { $FA_UNFOLLOW || $DRY_RUN; }; then
    die "follow-audit: --format is for reporting — drop --unfollow/--dry-run"
  fi
  # Default view.
  if ! $FA_NOT_FOLLOWING_BACK && ! $FA_NOT_FOLLOWED_BY_ME && ! $FA_MUTUALS; then
    FA_NOT_FOLLOWING_BACK=true
  fi
  return 0
}

# cmd_follow_audit_fetch <following|followers> -> TSV: login  reciprocal  followers  last_push
# GraphQL answers "do they follow me back" inside the same page, so
# --not-following-back never has to fetch the followers list at all.
cmd_follow_audit_fetch() {
  local which="$1" has_next="true" fetched=0 rc result recip
  local -a cursor_arg=("-F" "cursor=null")
  [ "$which" = "following" ] && recip="isFollowingViewer" || recip="viewerIsFollowing"

  while [ "$has_next" = "true" ]; do
    rc=0
    result=$(gh_api_retry graphql -f query="
      query(\$cursor: String) {
        viewer {
          ${which}(first: 100, after: \$cursor) {
            totalCount
            pageInfo { hasNextPage endCursor }
            nodes {
              login
              ${recip}
              followers { totalCount }
              repositories(first: 1, ownerAffiliations: [OWNER], privacy: PUBLIC,
                           orderBy: {field: PUSHED_AT, direction: DESC}) { nodes { pushedAt } }
            }
          }
        }
      }" "${cursor_arg[@]}") || rc=$?

    local gql_error
    gql_error=$(printf '%s' "$result" | jq -r '.errors[0].message // empty' 2>/dev/null || true)
    [ -n "$gql_error" ] && warn "GitHub API: ${gql_error}"
    if [ "$rc" -ne 0 ] && [ -z "$gql_error" ]; then
      die "follow-audit: GraphQL request failed"
    fi

    printf '%s' "$result" | jq -r --arg w "$which" --arg r "$recip" '
      .data.viewer[$w].nodes[]? |
      [ .login, (.[$r] | tostring), (.followers.totalCount | tostring),
        (.repositories.nodes[0].pushedAt // "") ] | @tsv'

    local count total
    count=$(printf '%s' "$result" | jq --arg w "$which" '.data.viewer[$w].nodes | length' 2>/dev/null || echo 0)
    total=$(printf '%s' "$result" | jq --arg w "$which" '.data.viewer[$w].totalCount' 2>/dev/null || echo 0)
    fetched=$((fetched + count))
    $VERBOSE && [ "$count" -gt 0 ] && echo -e "  ${DIM}Fetched ${fetched}/${total} ${which}...${NC}" >&2

    has_next=$(printf '%s' "$result" | jq -r --arg w "$which" '.data.viewer[$w].pageInfo.hasNextPage' 2>/dev/null || echo false)
    local end_cursor
    end_cursor=$(printf '%s' "$result" | jq -r --arg w "$which" '.data.viewer[$w].pageInfo.endCursor // empty' 2>/dev/null || true)
    [ -z "$end_cursor" ] && break
    cursor_arg=("-f" "cursor=${end_cursor}")
  done
}

# cmd_follow_audit_logins <file> — one login per line, without a leading @.
cmd_follow_audit_logins() {
  list_entries "$1" | sed 's/^@//'
}

# cmd_follow_audit_unfollow <list-file> <excluded-logins-file>
cmd_follow_audit_unfollow() {
  local entries total ok=0 fail=0 login
  entries=$(tmp_new)
  cmd_follow_audit_logins "$1" \
    | awk 'FILENAME == ARGV[1] {x[$1]; next} !(tolower($1) in x)' "$2" - > "$entries"
  total=$(count_lines "$entries")
  if [ "$total" -eq 0 ]; then
    echo -e "${GREEN}Nobody to unfollow.${NC}"
    exit 0
  fi
  echo -e "${YELLOW}${total} account(s) to unfollow${NC}"
  sed 's/^/  /' "$entries"
  dry_run_stop "nobody was unfollowed"
  if ! confirm "Unfollow ${total} account(s)?"; then
    echo "Cancelled."
    exit 0
  fi
  while IFS= read -r login; do
    [ -z "$login" ] && continue
    if gh api --method DELETE "user/following/${login}" &>/dev/null; then
      ok=$((ok + 1))
      $VERBOSE && echo -e "  ${GREEN}UNFOLLOWED${NC} ${login}"
    else
      fail=$((fail + 1))
      echo -e "  ${RED}FAILED${NC}     ${login}"
    fi
  done < "$entries"
  echo ""
  echo -e "${GREEN}Done!${NC} Unfollowed: ${BOLD}${ok}${NC}, Failed: ${BOLD}${fail}${NC}"
}

cmd_follow_audit_main() {
  cmd_follow_audit_parse_args "$@"
  preflight_check
  skip_init

  local out=1
  [ "$FA_FORMAT" != "text" ] && out=2
  { header "Follow Audit"; } >&$out

  local excl_file
  excl_file=$(tmp_new)
  if [ -n "$FA_EXCLUDE" ]; then
    cmd_follow_audit_logins "$FA_EXCLUDE" | awk '{print tolower($1)}' | sort -u > "$excl_file"
    echo -e "  Excluded: ${BOLD}$(count_lines "$excl_file")${NC} ${DIM}(from ${FA_EXCLUDE})${NC}" >&$out
  fi

  if [ -n "$FA_FROM" ]; then
    echo -e "  From: ${BOLD}${FA_FROM}${NC}"
    echo ""
    cmd_follow_audit_unfollow "$FA_FROM" "$excl_file"
    exit 0
  fi

  local cutoff=""
  [ -n "$FA_INACTIVE" ] && cutoff=$(cutoff_date "$FA_INACTIVE" days)

  echo -e "${DIM}Fetching follow graph...${NC}" >&$out
  local following_file followers_file
  following_file=$(tmp_new)
  cmd_follow_audit_fetch following > "$following_file"

  local n_following n_mutual n_notback
  n_following=$(count_lines "$following_file")
  n_mutual=$(awk -F'\t' '$2=="true"' "$following_file" | wc -l | tr -d ' ')
  n_notback=$((n_following - n_mutual))

  local rows_file
  rows_file=$(tmp_new)
  if $FA_NOT_FOLLOWING_BACK; then
    awk -F'\t' -v OFS='\t' '$2=="false" {print $1, "not-following-back", $3, $4}' "$following_file" >> "$rows_file"
  fi
  if $FA_MUTUALS; then
    awk -F'\t' -v OFS='\t' '$2=="true" {print $1, "mutual", $3, $4}' "$following_file" >> "$rows_file"
  fi
  if $FA_NOT_FOLLOWED_BY_ME; then
    followers_file=$(tmp_new)
    cmd_follow_audit_fetch followers > "$followers_file"
    awk -F'\t' -v OFS='\t' '$2=="false" {print $1, "not-followed-by-me", $3, $4}' "$followers_file" >> "$rows_file"
  fi

  # Excluded logins are dropped from the actionable set entirely.
  if [ -s "$excl_file" ]; then
    local kept
    kept=$(tmp_new)
    awk -F'\t' 'NR==FNR {x[$1]; next} !(tolower($1) in x)' "$excl_file" "$rows_file" > "$kept"
    mv "$kept" "$rows_file"
  fi
  if [ -n "$cutoff" ]; then
    local kept
    kept=$(tmp_new)
    awk -F'\t' -v c="$cutoff" '$4 == "" || $4 < c' "$rows_file" > "$kept"
    mv "$kept" "$rows_file"
  fi
  if [ "$FA_LIMIT" -gt 0 ]; then
    local kept
    kept=$(tmp_new)
    head -n "$FA_LIMIT" "$rows_file" > "$kept"
    mv "$kept" "$rows_file"
  fi

  {
    echo ""
    echo -e "  Following: ${BOLD}${n_following}${NC}   Mutuals: ${BOLD}${n_mutual}${NC}   Not following back: ${BOLD}${n_notback}${NC}"
    echo ""
  } >&$out

  local total
  total=$(count_lines "$rows_file")
  if [ "$total" -eq 0 ]; then
    if $FA_UNFOLLOW && { $DRY_RUN || $FA_SAVE_LIST; }; then list_none "$FA_OUT"; fi
    echo -e "${GREEN}Nothing matches.${NC}" >&$out
    print_skips
    exit 0
  fi

  if [ "$FA_FORMAT" != "text" ]; then
    local payload outfile=""
    $FA_SAVE_LIST && outfile="$FA_OUT"
    payload=$(jq -R -s 'split("\n") | map(select(length > 0) | split("\t")
      | {login: .[0], relationship: .[1], followers: (.[2] | tonumber),
         last_public_push: (.[3] // ""),
         url: ("https://github.com/" + .[0])})' < "$rows_file")
    write_output "$outfile" "$(render_rows "$FA_FORMAT" "$payload")"
    print_skips
    exit 0
  fi

  printf "  ${BOLD}%-24s %-20s %10s  %s${NC}\n" "LOGIN" "RELATIONSHIP" "FOLLOWERS" "LAST PUBLIC PUSH"
  local login rel fol push
  while IFS=$'\t' read -r login rel fol push; do
    printf "  %-24s %-20s %10s  %s\n" "$login" "$rel" "$fol" "${push%%T*}"
  done < "$rows_file"
  echo ""
  echo -e "  ${BOLD}${total}${NC} account(s)"

  if ! $FA_UNFOLLOW; then
    print_skips
    exit 0
  fi

  local list_file
  if $DRY_RUN || $FA_SAVE_LIST; then
    list_file="$FA_OUT"
  else
    list_file=$(tmp_new)
  fi
  awk -F'\t' '{printf "%s  # %s followers · last public push %s\n", $1, $3, ($4 == "" ? "never" : substr($4, 1, 10))}' \
    "$rows_file" > "$list_file"

  echo ""
  if $DRY_RUN; then
    echo -e "${YELLOW}DRY RUN — nobody was unfollowed.${NC}"
    echo -e "List saved to: ${BOLD}${list_file}${NC}"
    echo -e "Review it, then run:"
    local again="github-helpers follow-audit"
    [ -n "$FA_EXCLUDE" ] && again="${again} --exclude $(printf '%q' "$FA_EXCLUDE")"
    printf '  %s%s --from %s%s\n' "$BOLD" "$again" "$list_file" "$NC"
    print_skips
    exit 0
  fi

  cmd_follow_audit_unfollow "$list_file" "$excl_file"
  print_skips
}
# =============================================================================
# COMMAND: bulk-merge
# =============================================================================

# ── Defaults ─────────────────────────────────────────────────────────────────
BULK_MERGE_TARGET=""
BULK_MERGE_TARGET_TYPE=""
BULK_MERGE_REPO=""
BULK_MERGE_AUTHOR="app/dependabot"
BULK_MERGE_LABEL=""
BULK_MERGE_TITLE_MATCH=""
BULK_MERGE_STRATEGY="squash"
BULK_MERGE_MAX=10
BULK_MERGE_LIMIT=200
BULK_MERGE_DELETE_BRANCH=false
BULK_MERGE_NO_CHECKS=false
BULK_MERGE_ALLOW_UNSTABLE=false
BULK_MERGE_PATCH_ONLY=false
BULK_MERGE_MINOR_ONLY=false

cmd_bulk_merge_usage() {
  cat <<EOF
${BOLD}github-helpers bulk-merge${NC} ${DIM}v${VERSION}${NC} — Merge green dependency-update PRs in batch

${BOLD}USAGE${NC}
  github-helpers bulk-merge --dry-run
  github-helpers bulk-merge --patch-only -y

${BOLD}TARGET${NC}
  --user NAME             Target user (default: authenticated user)
  --org NAME              Target organization
  --repo OWNER/NAME       Single repository
  --limit N               Max repos to scan (default: ${BULK_MERGE_LIMIT})

${BOLD}SELECTION${NC}
  --author LOGIN          PR author (default: ${BULK_MERGE_AUTHOR}; try app/renovate)
  --label NAME            Only PRs carrying this label
  --title-match REGEX     Only PRs whose title matches
  --patch-only            Only patch bumps (1.2.3 -> 1.2.4)
  --minor-only            Only patch and minor bumps, never major
  --max N                 Max PRs merged per repo (default: ${BULK_MERGE_MAX})

${BOLD}SAFETY${NC}
  --no-checks             Merge even when checks have not passed ${DIM}(dangerous)${NC}
  --allow-unstable        Allow UNSTABLE ${DIM}(non-required checks failing)${NC}
  --strategy S            squash, merge or rebase (default: ${BULK_MERGE_STRATEGY})
  --delete-branch         Delete the head branch after merging

${BOLD}FLAGS${NC}
  --dry-run               Preview only, merge nothing
  -y, --yes               Skip confirmation prompt
  -v, --verbose           Show PRs that were skipped and why
  -h, --help              Show this help

${BOLD}EXAMPLES${NC}
  github-helpers bulk-merge --dry-run
  github-helpers bulk-merge --patch-only --delete-branch -y
  github-helpers bulk-merge --author app/renovate --minor-only --dry-run
  github-helpers bulk-merge --repo me/proj --max 50

${BOLD}NOTE${NC}
  This writes to default branches. Checks must pass unless you pass
  --no-checks, drafts are always skipped, and only mergeStateStatus CLEAN is
  merged — DIRTY, BLOCKED, BEHIND and UNKNOWN never are. Every PR that will be
  merged is listed before the single confirmation.
EOF
  exit 0
}

cmd_bulk_merge_parse_args() {
  while [ $# -gt 0 ]; do
    case "$1" in
      --user)           need_arg "--user" "${2:-}"; BULK_MERGE_TARGET="$2"; BULK_MERGE_TARGET_TYPE="user"; shift 2 ;;
      --org)            need_arg "--org" "${2:-}"; BULK_MERGE_TARGET="$2"; BULK_MERGE_TARGET_TYPE="org"; shift 2 ;;
      --repo)           need_arg "--repo" "${2:-}"; BULK_MERGE_REPO="$2"; shift 2 ;;
      --author)         need_arg "--author" "${2:-}"; BULK_MERGE_AUTHOR="$2"; shift 2 ;;
      --label)          need_arg "--label" "${2:-}"; BULK_MERGE_LABEL="$2"; shift 2 ;;
      --title-match)    need_arg "--title-match" "${2:-}"; BULK_MERGE_TITLE_MATCH="$2"; shift 2 ;;
      --strategy)       need_arg "--strategy" "${2:-}"; BULK_MERGE_STRATEGY="$2"; shift 2 ;;
      --max)            need_arg "--max" "${2:-}"; BULK_MERGE_MAX="$2"; shift 2 ;;
      --limit)          need_arg "--limit" "${2:-}"; BULK_MERGE_LIMIT="$2"; shift 2 ;;
      --delete-branch)  BULK_MERGE_DELETE_BRANCH=true; shift ;;
      --no-checks)      BULK_MERGE_NO_CHECKS=true; shift ;;
      --allow-unstable) BULK_MERGE_ALLOW_UNSTABLE=true; shift ;;
      --patch-only)     BULK_MERGE_PATCH_ONLY=true; shift ;;
      --minor-only)     BULK_MERGE_MINOR_ONLY=true; shift ;;
      --dry-run)        DRY_RUN=true; shift ;;
      -y|--yes)         AUTO_YES=true; shift ;;
      -v|--verbose)     VERBOSE=true; shift ;;
      -h|--help)        cmd_bulk_merge_usage ;;
      *) die "bulk-merge: unknown option: $1" ;;
    esac
  done

  case "$BULK_MERGE_STRATEGY" in squash|merge|rebase) ;; *) die "bulk-merge: --strategy must be squash, merge or rebase" ;; esac
  [[ "$BULK_MERGE_MAX" =~ ^[0-9]+$ ]] || die "bulk-merge: --max must be a whole number"
  [[ "$BULK_MERGE_LIMIT" =~ ^[0-9]+$ ]] || die "bulk-merge: --limit must be a whole number"
  [ -n "$BULK_MERGE_REPO" ] && [[ "$BULK_MERGE_REPO" != */* ]] && die "bulk-merge: --repo must be OWNER/NAME"
  $BULK_MERGE_PATCH_ONLY && $BULK_MERGE_MINOR_ONLY && die "bulk-merge: --patch-only and --minor-only are mutually exclusive"
  if [ -n "$BULK_MERGE_TITLE_MATCH" ]; then
    jq -n --arg p "$BULK_MERGE_TITLE_MATCH" '"" | test($p)' >/dev/null 2>&1 \
      || die "bulk-merge: --title-match is not a valid regex: ${BULK_MERGE_TITLE_MATCH}"
  fi
  return 0
}

# cmd_bulk_merge_bump_kind "<pr title>" -> major | minor | patch | unknown
# Pure: parses the semver bump out of a Dependabot or Renovate title. Accepts
# one to three version components, because GitHub Action tags are often bare
# majors ("from 4 to 7") and those are still major bumps.
#   "Bump foo from 1.2.3 to 1.2.4"              -> patch
#   "Bump actions/checkout from 4 to 7"         -> major
#   "Bump jest and @types/jest"                 -> unknown
# unknown is the safe answer: --patch-only and --minor-only both exclude it.
cmd_bulk_merge_bump_kind() {
  local title="$1"
  if [[ "$title" =~ [Ff]rom[[:space:]]+v?([0-9]+)(\.([0-9]+))?(\.([0-9]+))?[^[:space:]]*[[:space:]]+to[[:space:]]+v?([0-9]+)(\.([0-9]+))?(\.([0-9]+))? ]]; then
    if   [ "${BASH_REMATCH[1]}"    != "${BASH_REMATCH[6]}" ];    then printf 'major'
    elif [ "${BASH_REMATCH[3]:-0}" != "${BASH_REMATCH[8]:-0}" ]; then printf 'minor'
    else printf 'patch'
    fi
    return 0
  fi
  printf 'unknown'
}

cmd_bulk_merge_main() {
  cmd_bulk_merge_parse_args "$@"
  preflight_check
  skip_init

  if [ -z "$BULK_MERGE_TARGET" ]; then
    BULK_MERGE_TARGET=$(get_username)
    BULK_MERGE_TARGET_TYPE="user"
  fi

  header "Bulk Merge"
  if [ -n "$BULK_MERGE_REPO" ]; then
    echo -e "  Repo:     ${BOLD}${BULK_MERGE_REPO}${NC}"
  else
    echo -e "  Target:   ${BOLD}${BULK_MERGE_TARGET}${NC}"
  fi
  echo -e "  Author:   ${BOLD}${BULK_MERGE_AUTHOR}${NC}"
  echo -e "  Strategy: ${BOLD}${BULK_MERGE_STRATEGY}${NC}"
  $BULK_MERGE_PATCH_ONLY && echo -e "  Bumps:    ${BOLD}patch only${NC}"
  $BULK_MERGE_MINOR_ONLY && echo -e "  Bumps:    ${BOLD}patch and minor only${NC}"
  $BULK_MERGE_NO_CHECKS && echo -e "  Checks:   ${RED}NOT required${NC}"
  $DRY_RUN && echo -e "  Mode:     ${YELLOW}DRY RUN${NC}"
  echo ""

  local repo_file cand_file
  repo_file=$(resolve_repo_list "$BULK_MERGE_TARGET" "$BULK_MERGE_REPO" "$BULK_MERGE_LIMIT" "bulk-merge")
  cand_file=$(tmp_new)

  echo -e "${DIM}Scanning $(count_lines "$repo_file") repo(s)...${NC}"
  local nwo prs
  while IFS= read -r nwo; do
    [ -z "$nwo" ] && continue
    prs=$(gh pr list --repo "$nwo" --author "$BULK_MERGE_AUTHOR" --state open --limit 100 \
            --json number,title,mergeable,mergeStateStatus,isDraft,labels,createdAt,headRefName,headRefOid 2>/dev/null </dev/null) \
      || { skip_note "$nwo" "cannot list pull requests"; continue; }
    [ -z "$prs" ] && continue
    if [ "$(printf '%s' "$prs" | jq 'length')" -ge 100 ]; then
      warn "bulk-merge: ${nwo} has 100 matching PRs or more, only the first 100 are looked at — run it again for the rest"
    fi

    printf '%s' "$prs" | jq -r \
      --arg repo "$nwo" --arg label "$BULK_MERGE_LABEL" --arg tm "$BULK_MERGE_TITLE_MATCH" \
      --argjson allowUnstable "$BULK_MERGE_ALLOW_UNSTABLE" --argjson noChecks "$BULK_MERGE_NO_CHECKS" '
      map(select(.isDraft | not))
      | map(select($label == "" or ([.labels[].name] | index($label))))
      | map(select($tm == "" or (.title | test($tm))))
      | map(. + {verdict:
          (if .mergeable != "MERGEABLE" then "blocked: mergeable=" + (.mergeable // "?")
           elif .mergeStateStatus == "CLEAN" then "ok"
           elif .mergeStateStatus == "UNSTABLE" then
             (if $allowUnstable or $noChecks then "ok" else "blocked: UNSTABLE (non-required checks failing)" end)
           elif $noChecks and ((.mergeStateStatus // "UNKNOWN") as $s
                               | ["DIRTY","BLOCKED","BEHIND","UNKNOWN"] | index($s) == null) then "ok"
           else "blocked: " + (.mergeStateStatus // "?") end)})
      | .[] | [$repo, (.number|tostring), .title, .verdict, (.headRefOid // "")] | @tsv' >> "$cand_file"
  done < "$repo_file"

  # Semver gate and per-repo cap, applied in bash so the parser stays testable.
  local filtered
  filtered=$(tmp_new)
  local repo num title verdict sha kind in_repo
  while IFS=$'\t' read -r repo num title verdict sha; do
    kind=$(cmd_bulk_merge_bump_kind "$title")
    if $BULK_MERGE_PATCH_ONLY && [ "$kind" != "patch" ]; then
      $VERBOSE && echo -e "  ${DIM}skip ${repo}#${num}: ${kind} bump${NC}"
      continue
    fi
    if $BULK_MERGE_MINOR_ONLY && [ "$kind" != "patch" ] && [ "$kind" != "minor" ]; then
      $VERBOSE && echo -e "  ${DIM}skip ${repo}#${num}: ${kind} bump${NC}"
      continue
    fi
    if [ "$verdict" != "ok" ]; then
      $VERBOSE && echo -e "  ${DIM}skip ${repo}#${num}: ${verdict}${NC}"
      continue
    fi
    in_repo=$(awk -F'\t' -v r="$repo" '$1 == r {n++} END {print n + 0}' "$filtered")
    if [ "$in_repo" -ge "$BULK_MERGE_MAX" ]; then
      $VERBOSE && echo -e "  ${DIM}skip ${repo}#${num}: over --max ${BULK_MERGE_MAX}${NC}"
      continue
    fi
    printf '%s\t%s\t%s\t%s\t%s\n' "$repo" "$num" "$title" "$kind" "$sha" >> "$filtered"
  done < "$cand_file"

  local total
  total=$(count_lines "$filtered")
  if [ "$total" -eq 0 ]; then
    echo -e "${GREEN}No mergeable pull requests match.${NC}"
    print_skips
    exit 0
  fi

  echo ""
  echo -e "${YELLOW}${total} pull request(s) ready to merge${NC}"
  echo ""
  printf "  ${BOLD}%-34s %6s %-7s %s${NC}\n" "REPOSITORY" "PR" "BUMP" "TITLE"
  while IFS=$'\t' read -r repo num title kind sha; do
    printf "  %-34s %6s %-7s %s\n" "$repo" "#${num}" "$kind" "${title:0:60}"
  done < "$filtered"
  echo ""

  if $DRY_RUN; then
    echo -e "${YELLOW}DRY RUN — nothing was merged.${NC}"
    print_skips
    exit 0
  fi

  if ! confirm "Merge ${total} pull request(s) into their default branches?"; then
    echo "Cancelled."
    exit 0
  fi

  local merged=0 fail=0
  local -a merge_flags=("--${BULK_MERGE_STRATEGY}")
  $BULK_MERGE_DELETE_BRANCH && merge_flags+=("--delete-branch")
  while IFS=$'\t' read -r repo num title kind sha; do
    # Refused by GitHub if commits were pushed since the listing.
    if gh pr merge "$num" --repo "$repo" "${merge_flags[@]}" ${sha:+--match-head-commit "$sha"} &>/dev/null </dev/null; then
      merged=$((merged + 1))
      echo -e "  ${GREEN}MERGED${NC}  ${repo}#${num} ${DIM}${title:0:50}${NC}"
    else
      fail=$((fail + 1))
      echo -e "  ${RED}FAILED${NC}  ${repo}#${num} ${DIM}${title:0:50}${NC}"
    fi
  done < "$filtered"

  echo ""
  echo -e "${GREEN}Done!${NC} Merged: ${BOLD}${merged}${NC}, Failed: ${BOLD}${fail}${NC}"
  print_skips
}
# =============================================================================
# COMMAND: backup
# =============================================================================

# ── Defaults ─────────────────────────────────────────────────────────────────
BACKUP_OUT=""
BACKUP_TARGET=""
BACKUP_TARGET_TYPE=""
BACKUP_REPO=""
BACKUP_GIT=true
BACKUP_METADATA=true
BACKUP_MODE="bundle"
BACKUP_GISTS=false
BACKUP_ASSETS=false
BACKUP_INCLUDE_FORKS=false
BACKUP_LIMIT=1000
BACKUP_RESUME=false
BACKUP_VERIFY_DIR=""
BACKUP_JOURNAL=""

cmd_backup_usage() {
  cat <<EOF
${BOLD}github-helpers backup${NC} ${DIM}v${VERSION}${NC} — Export repositories and their metadata locally

${BOLD}USAGE${NC}
  github-helpers backup [options]
  github-helpers backup --verify DIR

${BOLD}OPTIONS${NC}
  --out DIR               Destination (default: github-backup-YYYY-MM-DD)
  --user NAME             Target user (default: authenticated user)
  --org NAME              Target organization
  --repo OWNER/NAME       Single repository
  --no-git                Skip git data
  --no-metadata           Skip issues, PRs, releases, labels, milestones
  --mirror                Keep a bare mirror instead of a bundle
  --gists                 Also back up your gists
  --assets                Also download release binaries ${DIM}(can be large)${NC}
  --include-forks         Include forks (excluded by default)
  --limit N               Max repos (default: ${BACKUP_LIMIT})
  --resume                Skip repos already recorded as done
  --verify DIR            Check that an existing backup is intact and complete
  -v, --verbose           Show every artifact
  -h, --help              Show this help

${BOLD}LAYOUT${NC}
  DIR/manifest.json                    counts, timestamps, checksums
  DIR/.repos.jsonl                     append-only journal, drives --resume
  DIR/<owner>/<repo>/repo.bundle       git history (or repo.git/ with --mirror)
  DIR/<owner>/<repo>/wiki.bundle       wiki, when one exists
  DIR/<owner>/<repo>/issues.json       issues only, pull requests stripped out
  DIR/<owner>/<repo>/pulls.json
  DIR/<owner>/<repo>/issue_comments.json
  DIR/<owner>/<repo>/review_comments.json
  DIR/<owner>/<repo>/{releases,labels,milestones,metadata}.json
  DIR/gists/<id>/                      with --gists

${BOLD}EXAMPLES${NC}
  github-helpers backup --repo me/proj --out /tmp/bk
  github-helpers backup --gists
  github-helpers backup --org my-company --mirror --out /backups/org
  github-helpers backup --resume --out github-backup-2026-07-27
  github-helpers backup --verify /tmp/bk

${BOLD}NOTE${NC}
  Every file is written as .part and renamed on success, so the presence of a
  final file proves the write completed — that is what makes --resume safe.

  --resume goes back to every repository that was not saved completely, or was
  saved with fewer options (no --assets, for instance), and fetches only what is
  missing. It will not notice a file you deleted or corrupted afterwards: use
  --verify for integrity, --resume for interruptions.

  issues.json holds the opening message but NOT the thread; the conversation
  lives in issue_comments.json and review_comments.json, which are the biggest
  omission in a naive backup.

  ${BOLD}Not included:${NC} Git LFS objects, release binaries (unless --assets),
  Actions logs, Projects, Discussions and Packages.

  Exits 2 if any repository produced no artifacts at all. --verify exits 2 on a
  missing or altered file, and on a backup something requested is missing from.
EOF
  exit 0
}

cmd_backup_parse_args() {
  while [ $# -gt 0 ]; do
    case "$1" in
      --out)            need_arg "--out" "${2:-}"; BACKUP_OUT="$2"; shift 2 ;;
      --user)           need_arg "--user" "${2:-}"; BACKUP_TARGET="$2"; BACKUP_TARGET_TYPE="user"; shift 2 ;;
      --org)            need_arg "--org" "${2:-}"; BACKUP_TARGET="$2"; BACKUP_TARGET_TYPE="org"; shift 2 ;;
      --repo)           need_arg "--repo" "${2:-}"; BACKUP_REPO="$2"; shift 2 ;;
      --limit)          need_arg "--limit" "${2:-}"; BACKUP_LIMIT="$2"; shift 2 ;;
      --verify)         need_arg "--verify" "${2:-}"; BACKUP_VERIFY_DIR="$2"; shift 2 ;;
      --no-git)         BACKUP_GIT=false; shift ;;
      --no-metadata)    BACKUP_METADATA=false; shift ;;
      --mirror)         BACKUP_MODE="mirror"; shift ;;
      --bundle)         BACKUP_MODE="bundle"; shift ;;
      --gists)          BACKUP_GISTS=true; shift ;;
      --assets)         BACKUP_ASSETS=true; shift ;;
      --include-forks)  BACKUP_INCLUDE_FORKS=true; shift ;;
      --resume)         BACKUP_RESUME=true; shift ;;
      -v|--verbose)     VERBOSE=true; shift ;;
      -h|--help)        cmd_backup_usage ;;
      *) die "backup: unknown option: $1" ;;
    esac
  done

  [ -n "$BACKUP_VERIFY_DIR" ] && return 0
  [[ "$BACKUP_LIMIT" =~ ^[0-9]+$ ]] || die "backup: --limit must be a whole number"
  [ -n "$BACKUP_REPO" ] && [[ "$BACKUP_REPO" != */* ]] && die "backup: --repo must be OWNER/NAME"
  $BACKUP_GIT || $BACKUP_METADATA || die "backup: nothing to back up (--no-git and --no-metadata)"
  $BACKUP_ASSETS && ! $BACKUP_METADATA && die "backup: --assets needs the release metadata (drop --no-metadata)"
  [ -z "$BACKUP_OUT" ] && BACKUP_OUT="github-backup-$(date -u +%Y-%m-%d)"
  return 0
}

# backup_record <file> — the JSON record --verify checks a file against.
backup_record() {
  jq -nc --arg path "$1" --argjson bytes "$(wc -c < "$1" | tr -d ' ')" \
         --arg sha "$(sha256_of "$1")" '{path:$path, bytes:$bytes, sha256:$sha}'
}

# backup_save <dest> <content> — atomic write; echoes a JSON file record.
backup_save() {
  local dest="$1" content="$2"
  printf '%s' "$content" > "${dest}.part" || return 1
  mv "${dest}.part" "$dest" || return 1
  backup_record "$dest"
}

# backup_bundle <clone-url> <dest> — a bundle of every ref. 0 written, 1 failed
# (nothing written), 2 nothing to save: no repository there, or an empty one.
backup_bundle() {
  local rc=0 err
  part_new "$2" || return 1
  if ! err=$(cmd_download_git clone --mirror --quiet "$1" "${PART_DIR}/mirror" 2>&1 >/dev/null); then
    part_drop
    case "$err" in *"not found"*|*"error: 404"*) return 2 ;; esac
    return 1
  fi
  git_bundle_from_mirror "${PART_DIR}/mirror" "${PART_DIR}/bundle" || rc=$?
  if [ "$rc" -eq 0 ]; then
    part_install bundle "$2" || rc=1
  fi
  part_drop
  return "$rc"
}

# backup_requested — what this run was asked to save, as recorded per repository.
backup_requested() {
  jq -nc --arg mode "$BACKUP_MODE" --argjson git "$BACKUP_GIT" --argjson metadata "$BACKUP_METADATA" \
    --argjson assets "$BACKUP_ASSETS" '{git: (if $git then $mode else false end), metadata: $metadata, assets: $assets}'
}

# backup_is_done <nwo> <journal> — 0 when the repository's last run saved
# everything this one asks for. Lines written before the options were recorded
# say nothing about release assets, whose failures were not counted either.
backup_is_done() {
  jq -Rne --arg nwo "$1" --argjson want "$(backup_requested)" '
    [inputs | fromjson? | objects | select(.nwo == $nwo)] | last
    | . != null and .status == "ok"
      and ((.requested // {git: $want.git, metadata: true, assets: false}) as $had
           | ($want.git == false or $had.git == $want.git)
             and ($want.metadata == false or $had.metadata)
             and ($want.assets == false or $had.assets))' "$2" >/dev/null 2>&1
}

# backup_was_lost <nwo> <journal> <artifact> — 0 when the repository's last run
# could not save it: a copy still there is the one of an earlier run.
backup_was_lost() {
  jq -Rne --arg nwo "$1" --arg name "$3" '
    [inputs | fromjson? | objects | select(.nwo == $nwo)] | last | .artifacts[$name].status == "skipped"' "$2" >/dev/null 2>&1
}

# backup_asset_ok <file> <expected bytes, or nothing> — the asset is there, whole.
backup_asset_ok() {
  [ -f "$1" ] && { [ -z "$2" ] || [ "$(wc -c < "$1" | tr -d ' ')" = "$2" ]; }
}

# cmd_backup_one <nwo> <root> — writes one repo, echoes its journal line.
cmd_backup_one() {
  local nwo="$1" root="$2" dir="${2}/${1}" ok=0 failed=0
  local files="" artifacts="" json rec
  mkdir -p "$dir"

  # What --resume keeps: a complete file, unless the last run failed to refresh it.
  is_saved() { # <artifact> <path>
    $BACKUP_RESUME && [ -e "$2" ] && ! backup_was_lost "$nwo" "${root}/.repos.jsonl" "$1"
  }
  git_lost() { # <git|wiki> <label> <reason>
    failed=$((failed + 1))
    artifacts="${artifacts}$(jq -nc --arg n "$1" '{key:$n, value:{status:"skipped"}}')"$'\n'
    skip_note "$2" "$3"
  }

  fetch_artifact() { # <name> <api path> [jq filter]
    local name="$1" path="$2" filter="${3:-.}" body dest="${dir}/$1.json"
    # The release list is read again before its assets: one replaced since has
    # another id and size.
    if is_saved "$name" "$dest" && ! { $BACKUP_ASSETS && [ "$name" = releases ]; }; then
      artifacts="${artifacts}$(jq -nc --arg n "$name" '{key:$n, value:{status:"skipped-resume"}}')"$'\n'
      files="${files}$(backup_record "$dest")"$'\n'
      ok=$((ok + 1))
      return 0
    fi
    if ! body=$(gh_paginate "${nwo}:${name}" "$path"); then
      # 410: the feature is off, there is nothing to save.
      if tail -n 1 "$SKIP_LOG" | grep -qF '(410)'; then
        artifacts="${artifacts}$(jq -nc --arg n "$name" '{key:$n, value:{status:"disabled"}}')"$'\n'
        return 0
      fi
      artifacts="${artifacts}$(jq -nc --arg n "$name" '{key:$n, value:{status:"skipped"}}')"$'\n'
      failed=$((failed + 1))
      return 1
    fi
    body=$(printf '%s' "$body" | jq "$filter")
    rec=$(backup_save "$dest" "$body") || { failed=$((failed + 1)); return 1; }
    files="${files}${rec}"$'\n'
    artifacts="${artifacts}$(jq -nc --arg n "$name" --argjson c "$(printf '%s' "$body" | jq 'length')" \
      '{key:$n, value:{status:"ok", count:$c}}')"$'\n'
    ok=$((ok + 1))
    $VERBOSE && echo -e "      ${DIM}${name}: $(printf '%s' "$body" | jq 'length')${NC}" >&2
    return 0
  }

  # ── Metadata ───────────────────────────────────────────────────────────────
  if $BACKUP_METADATA; then
    # The assets of the previous list, by id: one uploaded again has a new one.
    local meta known_assets=""
    if $BACKUP_ASSETS && [ -f "${dir}/releases.json" ]; then
      known_assets=$(jq -r '.[].assets[]?.id' "${dir}/releases.json")
    fi
    if meta=$(gh_api_try "${nwo}:metadata" "repos/${nwo}"); then
      rec=$(backup_save "${dir}/metadata.json" "$(printf '%s' "$meta" | jq '.')") && {
        files="${files}${rec}"$'\n'; ok=$((ok + 1)); }
    else
      failed=$((failed + 1))
    fi
    # direction=asc keeps pagination stable: with the default desc order an
    # item created mid-run shifts every later page.
    # GET /issues returns pull requests too; they carry a pull_request key.
    fetch_artifact issues          "repos/${nwo}/issues?state=all&direction=asc&per_page=100" \
                                   'map(select(has("pull_request") | not))' || true
    fetch_artifact pulls           "repos/${nwo}/pulls?state=all&direction=asc&per_page=100" || true
    fetch_artifact issue_comments  "repos/${nwo}/issues/comments?per_page=100" || true
    fetch_artifact review_comments "repos/${nwo}/pulls/comments?per_page=100" || true
    fetch_artifact releases        "repos/${nwo}/releases?per_page=100" || true
    fetch_artifact labels          "repos/${nwo}/labels?per_page=100" || true
    fetch_artifact milestones      "repos/${nwo}/milestones?state=all&per_page=100" || true

    if $BACKUP_ASSETS; then
      local tag aname aurl asize dest a_ok=0 a_failed=0
      if [ ! -f "${dir}/releases.json" ]; then
        a_failed=1
      else
        while IFS=$'\t' read -r tag aname aurl asize; do
          [ -z "$aurl" ] && continue
          dest="${dir}/releases/${tag}/${aname}"
          mkdir -p "$(dirname "$dest")"
          # The size tells a finished download, the id an asset replaced since.
          if ! backup_asset_ok "$dest" "$asize" || ! printf '%s\n' "$known_assets" | grep -qxF "${aurl##*/}"; then
            if gh api -H "Accept: application/octet-stream" "$aurl" > "${dest}.part" 2>/dev/null </dev/null \
               && backup_asset_ok "${dest}.part" "$asize"; then
              mv "${dest}.part" "$dest"
              $VERBOSE && echo -e "      ${DIM}asset ${tag}/${aname}${NC}" >&2
            else
              rm -f "${dest}.part"
              a_failed=$((a_failed + 1))
              skip_note "${nwo} asset ${tag}/${aname}" "download failed"
              continue
            fi
          fi
          files="${files}$(backup_record "$dest")"$'\n'
          a_ok=$((a_ok + 1))
        done < <(jq -r --arg nwo "$nwo" '.[] | .tag_name as $t | .assets[]?
          | [$t, .name, "repos/\($nwo)/releases/assets/\(.id)", (.size // "" | tostring)] | @tsv' "${dir}/releases.json")
      fi
      [ "$a_failed" -eq 0 ] || failed=$((failed + 1))
      artifacts="${artifacts}$(jq -nc --argjson ok "$a_ok" --argjson failed "$a_failed" \
        '{key:"assets", value:{status:(if $failed == 0 then "ok" else "partial" end), count:$ok, failed:$failed}}')"$'\n'
    fi
  fi

  # ── Git ────────────────────────────────────────────────────────────────────
  if $BACKUP_GIT; then
    local target="${dir}/repo.bundle" brc=0
    [ "$BACKUP_MODE" = "mirror" ] && target="${dir}/repo.git"
    if is_saved git "$target"; then
      ok=$((ok + 1))
    elif [ "$BACKUP_MODE" = "mirror" ]; then
      if part_new "$target" && git_mirror_clone "$nwo" "${PART_DIR}/repo.git" 2>/dev/null \
         && part_install repo.git "$target"; then
        ok=$((ok + 1))
      else
        git_lost git "$nwo" "git mirror failed"
      fi
      part_drop
    elif part_new "$target" && git_mirror_clone "$nwo" "${PART_DIR}/mirror" 2>/dev/null; then
      git_bundle_from_mirror "${PART_DIR}/mirror" "${PART_DIR}/bundle" || brc=$?
      if [ "$brc" -eq 0 ] && part_install bundle "$target"; then
        ok=$((ok + 1))
      elif [ "$brc" -eq 2 ]; then
        $VERBOSE && echo -e "      ${DIM}git: empty repository, no bundle${NC}" >&2
      else
        git_lost git "$nwo" "git bundle failed"
      fi
      part_drop
    else
      part_drop
      git_lost git "$nwo" "git clone failed"
    fi
    [ -f "$target" ] && files="${files}$(backup_record "$target")"$'\n'

    # Wiki: has_wiki only means the feature is on, not that content exists, and
    # GitHub answers "not found" when there is none.
    # gh repo clone cannot take the .wiki suffix, so this one uses git directly.
    brc=0
    if ! is_saved wiki "${dir}/wiki.bundle"; then
      backup_bundle "https://github.com/${nwo}.wiki.git" "${dir}/wiki.bundle" || brc=$?
      case "$brc" in
        0) ok=$((ok + 1)) ;;
        1) git_lost wiki "${nwo} (wiki)" "git clone failed" ;;
      esac
    fi
    [ -f "${dir}/wiki.bundle" ] && files="${files}$(backup_record "${dir}/wiki.bundle")"$'\n'
  fi

  local status="ok"
  [ "$failed" -gt 0 ] && status="partial"
  [ "$ok" -eq 0 ] && status="failed"

  jq -nc --arg nwo "$nwo" --arg status "$status" --arg at "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
    --argjson files "$(printf '%s' "$files" | jq -sc '.')" \
    --argjson artifacts "$(printf '%s' "$artifacts" | jq -sc 'from_entries')" \
    --argjson requested "$(backup_requested)" \
    '{nwo:$nwo, status:$status, backed_up_at:$at, requested:$requested, files:$files, artifacts:$artifacts}'
}

cmd_backup_verify() {
  # Two statements on purpose: bash declares every name in a `local` list
  # before evaluating any assignment, so `local a="$1" b="${a}"` reads an
  # unset `a` and trips `set -u`.
  local dir="$1"
  local manifest="${dir}/manifest.json"
  [ -f "$manifest" ] || die "backup: no manifest.json in ${dir}"

  header "Backup Verify"
  echo -e "  Dir: ${BOLD}${dir}${NC}"
  echo ""

  # The manifest records paths as they were written: the backup may have moved
  # since, or be read from another working directory.
  local okc=0 missing=0 mismatch=0 path bytes sha actual
  while IFS=$'\t' read -r path bytes sha; do
    [ -z "$path" ] && continue
    if [ ! -f "$path" ]; then
      missing=$((missing + 1)); echo -e "  ${RED}MISSING${NC}   ${path}"; continue
    fi
    actual=$(sha256_of "$path")
    if [ "$actual" != "$sha" ]; then
      mismatch=$((mismatch + 1)); echo -e "  ${RED}MISMATCH${NC}  ${path}"; continue
    fi
    okc=$((okc + 1))
    $VERBOSE && echo -e "  ${GREEN}OK${NC}        ${path}"
  done < <(jq -r --arg dir "$dir" '.repos[]? | .nwo as $nwo | .files[]?
    | [$dir + "/" + $nwo + "/" + (.path | split("/" + $nwo + "/") | last), (.bytes|tostring), .sha256] | @tsv' "$manifest")

  # A mirror is a directory, without a checksum; gists are listed in their index.
  while IFS= read -r path; do
    if [ ! -e "${dir}/${path}" ]; then
      missing=$((missing + 1)); echo -e "  ${RED}MISSING${NC}   ${dir}/${path}"
    fi
  done < <(
    jq -r '.repos[]? | select(.requested.git? == "mirror" and .status == "ok") | .nwo + "/repo.git"' "$manifest"
    if jq -e '.options.gists == true and (.totals.gists_failed // 0) == 0' "$manifest" >/dev/null; then
      echo "gists/index.json"
      if [ -f "${dir}/gists/index.json" ]; then
        jq -r '.[] | "gists/\(.id)/gist.bundle"' "${dir}/gists/index.json"
      fi
    fi)

  # Every recorded file may be right and the backup still lack something: what
  # could not be saved is in the statuses. Manifests of older versions did not
  # track release assets at all.
  local failed_repos incomplete=0 nwo what
  failed_repos=$(jq -r '[.repos[]? | select(.status == "failed")] | length' "$manifest")
  while IFS=$'\t' read -r nwo what; do
    [ -z "$nwo" ] && continue
    incomplete=$((incomplete + 1)); echo -e "  ${RED}INCOMPLETE${NC} ${nwo} ${DIM}(${what})${NC}"
  done < <(jq -r '.options.assets as $assets
    | (.repos[]? | select(.status != "failed")
       | [.artifacts // {} | to_entries[] | select(.value.status == "skipped" or .value.status == "partial") | .key] as $lost
       | if .status != "ok" then [.nwo, (if ($lost | length) > 0 then $lost | join(", ") else "git" end)]
         elif $assets == true and .artifacts.assets == null then [.nwo, "release assets not tracked, run --resume --assets"]
         else empty end),
      (if (.totals.gists_failed // 0) > 0 then ["gists", "\(.totals.gists_failed) not saved"] else empty end)
    | @tsv' "$manifest")

  echo ""
  echo -e "${GREEN}Verified:${NC} ${BOLD}${okc}${NC} file(s), Missing: ${BOLD}${missing}${NC}, Mismatched: ${BOLD}${mismatch}${NC}, Failed repos: ${BOLD}${failed_repos}${NC}, Incomplete: ${BOLD}${incomplete}${NC}"
  if [ "$missing" -gt 0 ] || [ "$mismatch" -gt 0 ] || [ "$failed_repos" -gt 0 ] || [ "$incomplete" -gt 0 ]; then
    exit 2
  fi
  exit 0
}

cmd_backup_main() {
  cmd_backup_parse_args "$@"
  preflight_check
  skip_init

  [ -n "$BACKUP_VERIFY_DIR" ] && cmd_backup_verify "$BACKUP_VERIFY_DIR"

  command -v git &>/dev/null || $BACKUP_GIT && { command -v git &>/dev/null || die "backup: git is required (or pass --no-git)"; }

  if [ -z "$BACKUP_TARGET" ]; then
    BACKUP_TARGET=$(get_username)
    BACKUP_TARGET_TYPE="user"
  fi

  header "Backup"
  if [ -n "$BACKUP_REPO" ]; then
    echo -e "  Repo:   ${BOLD}${BACKUP_REPO}${NC}"
  else
    echo -e "  Target: ${BOLD}${BACKUP_TARGET}${NC}"
  fi
  echo -e "  Out:    ${BOLD}${BACKUP_OUT}${NC}"
  echo -e "  Git:    ${BOLD}$($BACKUP_GIT && echo "$BACKUP_MODE" || echo "skipped")${NC}"
  echo -e "  Meta:   ${BOLD}$($BACKUP_METADATA && echo included || echo skipped)${NC}"
  $BACKUP_RESUME && echo -e "  Mode:   ${CYAN}RESUME${NC}"
  echo ""

  mkdir -p "$BACKUP_OUT" || die "backup: cannot create ${BACKUP_OUT}"
  BACKUP_JOURNAL="${BACKUP_OUT}/.repos.jsonl"
  touch "$BACKUP_JOURNAL"

  local remaining
  remaining=$(gh api rate_limit --jq '.resources.core.remaining' 2>/dev/null || echo "?")
  echo -e "  ${DIM}Rate limit: ${remaining} requests remaining${NC}"

  local repo_file
  if [ -n "$BACKUP_REPO" ]; then
    repo_file=$(tmp_new); printf '%s\n' "$BACKUP_REPO" > "$repo_file"
  else
    repo_file=$(tmp_new)
    local -a flags=("--limit" "$BACKUP_LIMIT")
    $BACKUP_INCLUDE_FORKS || flags+=("--source")
    gh_repos "$BACKUP_TARGET" "${flags[@]}" | jq -r '.[].nameWithOwner' > "$repo_file" \
      || die "backup: failed to list repos for ${BACKUP_TARGET}"
  fi

  local total done_n=0 nwo line status
  total=$(count_lines "$repo_file")
  echo -e "Backing up ${BOLD}${total}${NC} repo(s)..."
  echo ""

  local n_ok=0 n_partial=0 n_failed=0
  while IFS= read -r nwo; do
    [ -z "$nwo" ] && continue
    done_n=$((done_n + 1))
    # The journal is consulted before any request, so a run that died at repo
    # 180 of 200 resumes without re-fetching the first 179.
    if $BACKUP_RESUME && backup_is_done "$nwo" "$BACKUP_JOURNAL"; then
      echo -e "  ${DIM}[${done_n}/${total}] SKIP     ${nwo} (already done)${NC}"
      continue
    fi
    line=$(cmd_backup_one "$nwo" "$BACKUP_OUT") || line=""
    if [ -z "$line" ]; then
      line=$(jq -nc --arg nwo "$nwo" --arg at "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
              '{nwo:$nwo, status:"failed", backed_up_at:$at, files:[], artifacts:{}}')
    fi
    printf '%s\n' "$line" >> "$BACKUP_JOURNAL"
    status=$(printf '%s' "$line" | jq -r '.status')
    case "$status" in
      ok)      n_ok=$((n_ok + 1));      echo -e "  ${GREEN}[${done_n}/${total}] OK${NC}       ${nwo}" ;;
      partial) n_partial=$((n_partial + 1)); echo -e "  ${YELLOW}[${done_n}/${total}] PARTIAL${NC}  ${nwo}" ;;
      *)       n_failed=$((n_failed + 1)); echo -e "  ${RED}[${done_n}/${total}] FAILED${NC}   ${nwo}" ;;
    esac
  done < "$repo_file"

  # ── Gists ──────────────────────────────────────────────────────────────────
  local n_gists=0 n_gists_failed=0
  if $BACKUP_GISTS; then
    echo ""
    echo -e "${DIM}Backing up gists...${NC}"
    local gists gid gdir grc
    if gists=$(gh_paginate "gists" "gists?per_page=100"); then
      mkdir -p "${BACKUP_OUT}/gists"
      printf '%s' "$gists" | jq '.' > "${BACKUP_OUT}/gists/index.json.part" \
        && mv "${BACKUP_OUT}/gists/index.json.part" "${BACKUP_OUT}/gists/index.json"
      while IFS= read -r gid; do
        [ -z "$gid" ] && continue
        grc=0
        gdir="${BACKUP_OUT}/gists/${gid}"
        # .stale: the last run failed to replace the copy that is there.
        if ! $BACKUP_RESUME || [ ! -f "${gdir}/gist.bundle" ] || [ -f "${gdir}/.stale" ]; then
          backup_bundle "https://gist.github.com/${gid}.git" "${gdir}/gist.bundle" || grc=$?
        fi
        if [ "$grc" -eq 0 ]; then
          rm -f "${gdir}/.stale"
          n_gists=$((n_gists + 1))
        else
          if [ -f "${gdir}/gist.bundle" ]; then touch "${gdir}/.stale"; fi
          n_gists_failed=$((n_gists_failed + 1))
          skip_note "gist ${gid}" "clone failed"
        fi
      done < <(printf '%s' "$gists" | jq -r '.[].id')
      echo -e "  ${GREEN}${n_gists}${NC} gist(s)"
    else
      n_gists_failed=1
    fi
  fi

  # ── Manifest, assembled from the journal ───────────────────────────────────
  # One entry per repository, the last: an earlier one describes a state a later
  # run has replaced. Files only that earlier run saved are still there, and kept.
  jq -Rn --arg version "$VERSION" --arg at "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
        --arg target "$BACKUP_TARGET" --arg ttype "${BACKUP_TARGET_TYPE:-user}" \
        --argjson gists "$n_gists" --argjson gists_failed "$n_gists_failed" \
        --argjson opts "$(jq -nc --argjson git "$BACKUP_GIT" --arg mode "$BACKUP_MODE" \
            --argjson metadata "$BACKUP_METADATA" --argjson gists "$BACKUP_GISTS" \
            --argjson assets "$BACKUP_ASSETS" --argjson forks "$BACKUP_INCLUDE_FORKS" \
            '{git:$git, mode:$mode, metadata:$metadata, gists:$gists, assets:$assets, include_forks:$forks}')" '
    reduce (inputs | fromjson? | objects) as $e ({};
      (.[$e.nwo].files // []) as $before
      | .[$e.nwo] = ($e + {files: ($before + ($e.files // []) | group_by(.path) | map(last))}))
    | [.[]]
    | { tool: "github-helpers", version: $version, schema: 1,
      completed_at: $at,
      target: {type: $ttype, name: $target},
      options: $opts,
      totals: {
        repos: length,
        ok:      ([.[] | select(.status == "ok")]      | length),
        partial: ([.[] | select(.status == "partial")] | length),
        failed:  ([.[] | select(.status == "failed")]  | length),
        gists: $gists,
        gists_failed: $gists_failed,
        bytes: ([.[].files[]?.bytes] | add // 0)
      },
      repos: . }' "$BACKUP_JOURNAL" > "${BACKUP_OUT}/manifest.json.part" \
    && mv "${BACKUP_OUT}/manifest.json.part" "${BACKUP_OUT}/manifest.json"

  local bytes
  bytes=$(jq -r '.totals.bytes' "${BACKUP_OUT}/manifest.json")
  echo ""
  echo -e "${GREEN}Done!${NC} OK: ${BOLD}${n_ok}${NC}, Partial: ${BOLD}${n_partial}${NC}, Failed: ${BOLD}${n_failed}${NC}, Size: ${BOLD}$(human_bytes "$bytes")${NC}"
  echo -e "Manifest: ${BOLD}${BACKUP_OUT}/manifest.json${NC}"
  echo -e "Verify with: ${BOLD}github-helpers backup --verify ${BACKUP_OUT}${NC}"
  print_skips

  [ "$n_failed" -gt 0 ] && exit 2
  exit 0
}
# =============================================================================
# COMMAND: download
# =============================================================================
# A local copy of every repository you can reach, for the day GitHub is gone.
# Not backup (a dated snapshot of one owner, with metadata) and not clone-org
# (working copies of one owner): one sweep across every owner, bare mirrors a
# rerun refreshes in place, and nothing local is ever deleted.

# ── Defaults ─────────────────────────────────────────────────────────────────
DOWNLOAD_DIR="github-repos"
DOWNLOAD_OWNERS=""        # space-separated --org/--user names; empty = everything accessible
DOWNLOAD_REPO=""
DOWNLOAD_MINE=false
DOWNLOAD_ARCHIVED=""
DOWNLOAD_FORK=""
DOWNLOAD_VISIBILITY=""
DOWNLOAD_CHECKOUT=false
DOWNLOAD_WIKIS=false
DOWNLOAD_LIMIT=0
DOWNLOAD_RESULT=""
DOWNLOAD_GH_FIELDS="nameWithOwner,visibility,isArchived,isFork,diskUsage,pushedAt,hasWikiEnabled"

cmd_download_usage() {
  cat <<EOF
${BOLD}github-helpers download${NC} ${DIM}v${VERSION}${NC} — Download every repo you can access, and keep it in sync

${BOLD}USAGE${NC}
  github-helpers download [options]

${BOLD}TARGET${NC} (default: every repo you can access, public and private — yours,
        your organizations', and the ones you collaborate on)
  --mine                  Only repos you own
  --org NAME              Only this organization's repos (repeatable)
  --user NAME             Only this user's repos (repeatable; private ones
                          only for your own account)
  --repo OWNER/NAME       A single repo

${BOLD}OPTIONS${NC}
  --dir PATH              Destination (default: ./github-repos)
  --checkout              Normal clones with a working tree, not bare mirrors
  --wikis                 Also download wikis that have content
  --archived              Only archived repos
  --not-archived          Only non-archived repos
  --fork                  Only forks
  --source                Only non-fork (source) repos
  --visibility TYPE       public, private or internal
  --limit N               Maximum number of repos (default: all)
  --dry-run               Show what would be cloned or refreshed
  -y, --yes               Skip confirmation prompt
  -v, --verbose           Show detailed output
  -h, --help              Show this help

${BOLD}LAYOUT${NC}
  DIR/<owner>/<repo>.git          bare mirror: every branch, tag and PR ref
  DIR/<owner>/<repo>/             with --checkout: a normal clone
  DIR/<owner>/<repo>.wiki.git     with --wikis
  DIR/index.json                  every repo, its visibility, last sync and status

${BOLD}RERUNS${NC}
  Existing repos are fetched, not re-cloned, so a nightly cron stays cheap.
  Branches deleted on GitHub are kept locally, and repos that vanished from
  GitHub are reported, never removed: the local copy may be the last one.

${BOLD}RESTORE${NC}
  git clone DIR/<owner>/<repo>.git my-repo

${BOLD}EXAMPLES${NC}
  # What would be downloaded
  github-helpers download --dry-run

  # Everything you can access, into a fixed folder (rerun to refresh)
  github-helpers download --dir ~/github-archive -y

  # One organization, skip archived repos
  github-helpers download --org my-company --not-archived

  # Someone else's public source repos, as working copies
  github-helpers download --user octocat --source --checkout
EOF
  exit 0
}

cmd_download_parse_args() {
  while [ $# -gt 0 ]; do
    case "$1" in
      --dir)          need_arg "--dir" "${2:-}"; DOWNLOAD_DIR="$2"; shift 2 ;;
      --org)          need_arg "--org" "${2:-}"; DOWNLOAD_OWNERS="${DOWNLOAD_OWNERS} $2"; shift 2 ;;
      --user)         need_arg "--user" "${2:-}"; DOWNLOAD_OWNERS="${DOWNLOAD_OWNERS} $2"; shift 2 ;;
      --repo)         need_arg "--repo" "${2:-}"; DOWNLOAD_REPO="$2"; shift 2 ;;
      --mine)         DOWNLOAD_MINE=true; shift ;;
      --checkout)     DOWNLOAD_CHECKOUT=true; shift ;;
      --wikis)        DOWNLOAD_WIKIS=true; shift ;;
      --archived)     DOWNLOAD_ARCHIVED="true"; shift ;;
      --not-archived) DOWNLOAD_ARCHIVED="false"; shift ;;
      --fork)         DOWNLOAD_FORK="true"; shift ;;
      --source)       DOWNLOAD_FORK="false"; shift ;;
      --visibility)   need_arg "--visibility" "${2:-}"; DOWNLOAD_VISIBILITY="$2"; shift 2 ;;
      --limit)        need_arg "--limit" "${2:-}"; DOWNLOAD_LIMIT="$2"; shift 2 ;;
      --dry-run)      DRY_RUN=true; shift ;;
      -y|--yes)       AUTO_YES=true; shift ;;
      -v|--verbose)   VERBOSE=true; shift ;;
      -h|--help)      cmd_download_usage ;;
      *) die "download: unknown option: $1" ;;
    esac
  done
  DOWNLOAD_OWNERS="${DOWNLOAD_OWNERS# }"

  local owner
  for owner in $DOWNLOAD_OWNERS; do
    [[ "$owner" =~ ^[A-Za-z0-9][A-Za-z0-9-]*$ ]] || die "download: invalid owner name: ${owner}"
  done
  if [ -n "$DOWNLOAD_REPO" ] && ! [[ "$DOWNLOAD_REPO" =~ ^[A-Za-z0-9][A-Za-z0-9-]*/[A-Za-z0-9._-]+$ ]]; then
    die "download: --repo must be OWNER/NAME"
  fi
  if [ -n "$DOWNLOAD_REPO" ] && { [ -n "$DOWNLOAD_OWNERS" ] || $DOWNLOAD_MINE; }; then
    die "download: --repo cannot be combined with --org, --user or --mine"
  fi
  if $DOWNLOAD_MINE && [ -n "$DOWNLOAD_OWNERS" ]; then
    die "download: --mine cannot be combined with --org or --user"
  fi
  case "$DOWNLOAD_VISIBILITY" in
    ""|public|private|internal) ;;
    *) die "download: --visibility must be public, private or internal" ;;
  esac
  if [ "$DOWNLOAD_LIMIT" != "0" ] && ! [[ "$DOWNLOAD_LIMIT" =~ ^[1-9][0-9]*$ ]]; then
    die "download: --limit must be a positive number"
  fi
  return 0
}

# ── Pure helpers (unit-tested) ───────────────────────────────────────────────
# Both listing sources are normalised to one row shape:
#   {nwo, visibility, archived, fork, size_kb, pushed_at, has_wiki}

# REST /user/repos array on stdin -> normalised rows
cmd_download_from_rest() {
  jq -c '[.[] | {nwo: .full_name,
                 visibility: (.visibility // (if .private then "private" else "public" end)),
                 archived: (.archived // false), fork: (.fork // false),
                 size_kb: (.size // 0), pushed_at: (.pushed_at // ""),
                 has_wiki: (.has_wiki // false)}]'
}

# `gh repo list|view --json $DOWNLOAD_GH_FIELDS` array on stdin -> normalised rows
cmd_download_from_gh() {
  jq -c '[.[] | {nwo: .nameWithOwner,
                 visibility: ((.visibility // "public") | ascii_downcase),
                 archived: (.isArchived // false), fork: (.isFork // false),
                 size_kb: (.diskUsage // 0), pushed_at: (.pushedAt // ""),
                 has_wiki: (.hasWikiEnabled // false)}]'
}

# cmd_download_select <archived> <fork> <visibility>
# stdin: one or more normalised arrays -> one array, filtered, deduplicated
# case-insensitively (an org repo you also collaborate on is listed twice) and
# sorted. A name that is not a plain OWNER/NAME never reaches a filesystem path.
cmd_download_select() {
  jq -sc --arg a "$1" --arg f "$2" --arg v "$3" '
    (add // [])
    | map(select(.nwo | test("^[A-Za-z0-9][A-Za-z0-9-]*/[A-Za-z0-9._-]+$")))
    | map(select(.nwo | test("/[.]{1,2}$") | not))
    | map(select($a == "" or (.archived | tostring) == $a))
    | map(select($f == "" or (.fork | tostring) == $f))
    | map(select($v == "" or .visibility == $v))
    | unique_by(.nwo | ascii_downcase)'
}

# cmd_download_path <dir> <nwo> <checkout> — where a repo lives locally
cmd_download_path() {
  if [ "$3" = true ]; then
    printf '%s/%s' "$1" "$2"
  else
    printf '%s/%s.git' "$1" "$2"
  fi
}

# cmd_download_git_reason <git stderr> — one-line reason for skip_note
cmd_download_git_reason() {
  case "$1" in
    *SAML*|*saml*)                       echo "SAML SSO not authorized for this org" ;;
    *"No space left"*)                   echo "disk full" ;;
    *"not found"*|*"error: 404"*)        echo "not found or no access" ;;
    *"error: 403"*)                      echo "forbidden (403)" ;;
    *"Authentication failed"*|*"could not read Username"*|*"terminal prompts disabled"*|*"error: 401"*)
                                         echo "authentication failed" ;;
    *"Could not resolve host"*|*"timed out"*|*"Connection reset"*)
                                         echo "network error" ;;
    *)                                   echo "git failed" ;;
  esac
}

# cmd_download_orphans <dir> <checkout> <nwo-list-file> <all-owners>
# Local repos GitHub no longer lists: deleted, renamed or access lost. Looks
# under every owner directory when <all-owners> is true, otherwise only under
# the owners present in the list. Reported, never removed.
cmd_download_orphans() {
  local dir="$1" checkout="$2" list="$3" all="$4" owner d nwo
  local owners
  owners=$(tmp_new)
  if [ "$all" = true ]; then
    for d in "$dir"/*/; do
      [ -d "$d" ] && basename "$d"
    done > "$owners"
  else
    cut -d/ -f1 "$list" | sort -fu > "$owners"
  fi
  while IFS= read -r owner; do
    [ -n "$owner" ] && [ -d "${dir}/${owner}" ] || continue
    for d in "${dir}/${owner}"/*; do
      [ -d "$d" ] || continue
      case "$d" in *.wiki.git) continue ;; esac
      if [ "$checkout" = true ]; then
        [ -e "${d}/.git" ] || continue
        nwo="${owner}/${d##*/}"
      else
        case "$d" in *.git) ;; *) continue ;; esac
        nwo="${owner}/$(basename "$d" .git)"
      fi
      grep -qixF -- "$nwo" "$list" || printf '%s\n' "$nwo"
    done
  done < "$owners"
}

# ── Git ──────────────────────────────────────────────────────────────────────
# cmd_download_git <git args...> — git with gh as the credential helper.
# Not git_mirror_clone: `gh repo clone` installs the helper for the clone only,
# so the next run's fetch would fail on a private repo unless the user ran
# `gh auth setup-git`, and its origin may be SSH. Here every clone and fetch
# goes over HTTPS with the gh token. GIT_TERMINAL_PROMPT=0: a missing wiki or a
# revoked token must fail, not hang a cron run on a password prompt. LC_ALL=C:
# cmd_download_git_reason reads git's messages, which git translates.
cmd_download_git() {
  LC_ALL=C GIT_TERMINAL_PROMPT=0 git \
    -c credential.https://github.com.helper= \
    -c 'credential.https://github.com.helper=!gh auth git-credential' "$@"
}

# Fingerprint of every ref, to tell "updated" from "already current"
cmd_download_refs() {
  git -C "$1" for-each-ref --format='%(objectname) %(refname)' 2>/dev/null | cksum
}

# cmd_download_one <nwo> <path> — clone or refresh one repo. Sets
# DOWNLOAD_RESULT to cloned, updated, current or failed; a global because
# $(…) would run it in a subshell and lose skip_note's counter.
cmd_download_one() {
  local nwo="$1" path="$2" errfile before
  errfile=$(tmp_new)
  DOWNLOAD_RESULT="failed"

  if [ -d "$path" ]; then
    before=$(cmd_download_refs "$path")
    # No --prune: a branch deleted on GitHub stays here. That is the point.
    if ! cmd_download_git -C "$path" fetch --quiet --tags origin 2>"$errfile"; then
      skip_note "$nwo" "fetch: $(cmd_download_git_reason "$(cat "$errfile")")"
      return 0
    fi
    if $DOWNLOAD_CHECKOUT; then
      # Fast-forward only: a local commit or a dirty tree is someone's work.
      if ! git -C "$path" merge --ff-only --quiet '@{u}' >/dev/null 2>&1; then
        $VERBOSE && echo -e "      ${DIM}fetched, working tree left as is (not a fast-forward)${NC}" >&2
      fi
    fi
    DOWNLOAD_RESULT="current"
    [ "$(cmd_download_refs "$path")" != "$before" ] && DOWNLOAD_RESULT="updated"
    return 0
  fi

  if [ -e "$path" ] || [ -L "$path" ]; then
    skip_note "$nwo" "${path} is not a directory, left as it is"
    return 0
  fi

  # Moved into place on success only: a final directory is a complete one.
  if ! part_new "$path"; then
    skip_note "$nwo" "cannot write in $(dirname "$path")"
    return 0
  fi
  local -a mode=(--mirror)
  $DOWNLOAD_CHECKOUT && mode=()
  if cmd_download_git clone --quiet "${mode[@]+"${mode[@]}"}" "https://github.com/${nwo}.git" "${PART_DIR}/clone" 2>"$errfile" \
     && part_install clone "$path"; then
    DOWNLOAD_RESULT="cloned"
  else
    part_drop
    skip_note "$nwo" "clone: $(cmd_download_git_reason "$(cat "$errfile")")"
  fi
  return 0
}

# cmd_download_wiki <nwo> <dir> — returns 0 when a wiki was cloned or refreshed.
# has_wiki only means the feature is on; most such wikis have no content and
# GitHub answers "not found", which is not worth a skip.
cmd_download_wiki() {
  local nwo="$1" path="${2}/${1}.wiki.git"
  if [ -d "$path" ]; then
    cmd_download_git -C "$path" fetch --quiet origin 2>/dev/null && return 0
    skip_note "${nwo} (wiki)" "wiki fetch failed"
    return 1
  fi
  part_new "$path" || return 1
  if cmd_download_git clone --quiet --mirror "https://github.com/${nwo}.wiki.git" "${PART_DIR}/clone" 2>/dev/null \
     && part_install clone "$path"; then
    return 0
  fi
  part_drop
  return 1
}

# cmd_download_write_index <dir> <rows-file> <results-jsonl>
# Merges into the previous index, so a run scoped to one org keeps the others.
cmd_download_write_index() {
  local dir="$1" rows="$2" results="$3"
  local idx="${dir}/index.json"
  local old
  old=$(tmp_new)
  if [ -f "$idx" ]; then
    jq -c '.repos // []' "$idx" > "$old" 2>/dev/null || : > "$old"
  fi
  jq -n --arg version "$VERSION" --arg at "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
        --slurpfile old "$old" --slurpfile rows "$rows" --slurpfile res "$results" '
    ($res | map({key: .nwo, value: .}) | from_entries) as $r
    | (($old[0] // []) | map({key: .nwo, value: .}) | from_entries) as $o
    | $o + ($rows[0] | map(select($r[.nwo]) | {key: .nwo, value: (($o[.nwo] // {}) + . + $r[.nwo])}) | from_entries)
    | {tool: "github-helpers", version: $version, updated_at: $at,
       repos: ([.[]] | sort_by(.nwo | ascii_downcase))}' > "${idx}.part" \
    && mv "${idx}.part" "$idx"
}

cmd_download_main() {
  cmd_download_parse_args "$@"
  preflight_check
  command -v git &>/dev/null || die "download: git is required"
  skip_init

  local scope
  if [ -n "$DOWNLOAD_REPO" ]; then
    scope="$DOWNLOAD_REPO"
  elif [ -n "$DOWNLOAD_OWNERS" ]; then
    scope="$DOWNLOAD_OWNERS"
  elif $DOWNLOAD_MINE; then
    scope="repos you own"
  else
    scope="everything you can access (owner, collaborator, organization member)"
  fi

  header "Download"
  echo -e "  Scope: ${BOLD}${scope}${NC}"
  echo -e "  Dir:   ${BOLD}${DOWNLOAD_DIR}${NC}"
  echo -e "  Mode:  ${BOLD}$($DOWNLOAD_CHECKOUT && echo "working copies" || echo "bare mirrors")${NC}$($DOWNLOAD_WIKIS && echo " + wikis")"
  local -a filters=()
  [ "$DOWNLOAD_ARCHIVED" = "true" ]  && filters+=("archived")
  [ "$DOWNLOAD_ARCHIVED" = "false" ] && filters+=("not-archived")
  [ "$DOWNLOAD_FORK" = "true" ]      && filters+=("forks only")
  [ "$DOWNLOAD_FORK" = "false" ]     && filters+=("source only")
  [ -n "$DOWNLOAD_VISIBILITY" ]      && filters+=("$DOWNLOAD_VISIBILITY")
  if [ ${#filters[@]} -gt 0 ]; then
    echo -e "  Filters: ${DIM}$(IFS=','; echo "${filters[*]}" | sed 's/,/, /g')${NC}"
  fi
  $DRY_RUN && echo -e "  ${YELLOW}DRY RUN${NC} (nothing is downloaded)"
  echo ""

  # ── List ───────────────────────────────────────────────────────────────────
  echo -e "${DIM}Listing repositories...${NC}"
  local raw rows json owner
  raw=$(tmp_new)
  rows=$(tmp_new)
  if [ -n "$DOWNLOAD_REPO" ]; then
    json=$(gh repo view "$DOWNLOAD_REPO" --json "$DOWNLOAD_GH_FIELDS" 2>/dev/null) \
      || die "download: cannot read ${DOWNLOAD_REPO} (not found or no access)"
    printf '%s' "$json" | jq -c '[.]' | cmd_download_from_gh > "$raw"
  elif [ -n "$DOWNLOAD_OWNERS" ]; then
    for owner in $DOWNLOAD_OWNERS; do
      if json=$(gh repo list "$owner" --limit "$GH_ALL" --json "$DOWNLOAD_GH_FIELDS" 2>/dev/null); then
        printf '%s' "$json" | cmd_download_from_gh >> "$raw"
      else
        skip_note "$owner" "cannot list repos (unknown owner or no access)"
      fi
    done
  else
    local aff="owner,collaborator,organization_member"
    $DOWNLOAD_MINE && aff="owner"
    json=$(gh_paginate "user/repos" "user/repos?affiliation=${aff}&per_page=100") \
      || die "download: failed to list your repositories"
    printf '%s' "$json" | cmd_download_from_rest > "$raw"
  fi
  cmd_download_select "$DOWNLOAD_ARCHIVED" "$DOWNLOAD_FORK" "$DOWNLOAD_VISIBILITY" < "$raw" > "$rows"

  local total
  total=$(jq 'length' "$rows")
  if [ "$DOWNLOAD_LIMIT" -gt 0 ] && [ "$total" -gt "$DOWNLOAD_LIMIT" ]; then
    warn "download: limited to ${DOWNLOAD_LIMIT} of ${total} repos — raise or drop --limit"
    jq -c ".[:${DOWNLOAD_LIMIT}]" "$rows" > "${rows}.cut" && mv "${rows}.cut" "$rows"
    total="$DOWNLOAD_LIMIT"
  fi
  if [ "$total" -eq 0 ]; then
    echo "No repository matches."
    print_skips
    exit 0
  fi

  # ── Plan ───────────────────────────────────────────────────────────────────
  local plan nwo vis archived has_wiki size_kb path
  local n_new=0 n_existing=0 new_kb=0 n_private=0
  plan=$(tmp_new)
  jq -r '.[] | [.nwo, .visibility, (.archived | tostring), (.has_wiki | tostring), (.size_kb | tostring)] | @tsv' \
    "$rows" > "$plan"
  while IFS=$'\t' read -r nwo vis archived has_wiki size_kb; do
    path=$(cmd_download_path "$DOWNLOAD_DIR" "$nwo" "$DOWNLOAD_CHECKOUT")
    [ "$vis" = "public" ] || n_private=$((n_private + 1))
    if [ -d "$path" ]; then
      n_existing=$((n_existing + 1))
      $DRY_RUN && echo -e "  ${CYAN}REFRESH${NC}  ${nwo} ${DIM}(${vis})${NC}"
    else
      n_new=$((n_new + 1))
      new_kb=$((new_kb + size_kb))
      $DRY_RUN && echo -e "  ${GREEN}CLONE${NC}    ${nwo} ${DIM}(${vis}, ~$(human_bytes $((size_kb * 1024))))${NC}"
    fi
  done < "$plan"

  local estimate=""
  [ "$n_new" -gt 0 ] && estimate=" (~$(human_bytes $((new_kb * 1024))), GitHub's estimate)"
  echo -e "Found ${BOLD}${total}${NC} repo(s), ${n_private} private or internal: ${BOLD}${n_new}${NC} to clone${estimate}, ${BOLD}${n_existing}${NC} to refresh"

  if $DRY_RUN; then
    echo ""
    echo -e "${YELLOW}DRY RUN — nothing was downloaded.${NC}"
    print_skips
    exit 0
  fi
  if ! confirm "Clone ${n_new} and refresh ${n_existing} repo(s) into ${DOWNLOAD_DIR}?"; then
    echo "Aborted."
    exit 0
  fi

  mkdir -p "$DOWNLOAD_DIR" || die "download: cannot create ${DOWNLOAD_DIR}"

  # ── Download ───────────────────────────────────────────────────────────────
  local results i=0 n_cloned=0 n_updated=0 n_current=0 n_failed=0 n_wikis=0 now
  results=$(tmp_new)
  while IFS=$'\t' read -r nwo vis archived has_wiki size_kb; do
    i=$((i + 1))
    path=$(cmd_download_path "$DOWNLOAD_DIR" "$nwo" "$DOWNLOAD_CHECKOUT")
    cmd_download_one "$nwo" "$path"
    now=$(date -u +%Y-%m-%dT%H:%M:%SZ)
    case "$DOWNLOAD_RESULT" in
      cloned)  n_cloned=$((n_cloned + 1));   echo -e "  ${GREEN}[${i}/${total}] CLONED${NC}   ${nwo}" ;;
      updated) n_updated=$((n_updated + 1)); echo -e "  ${CYAN}[${i}/${total}] UPDATED${NC}  ${nwo}" ;;
      current) n_current=$((n_current + 1)); $VERBOSE && echo -e "  ${DIM}[${i}/${total}] CURRENT  ${nwo}${NC}" ;;
      *)       n_failed=$((n_failed + 1));   echo -e "  ${RED}[${i}/${total}] FAILED${NC}   ${nwo}" ;;
    esac
    if [ "$DOWNLOAD_RESULT" = "failed" ]; then
      jq -nc --arg nwo "$nwo" --arg at "$now" '{nwo: $nwo, status: "failed", checked_at: $at}' >> "$results"
    else
      jq -nc --arg nwo "$nwo" --arg at "$now" --arg st "$DOWNLOAD_RESULT" --arg path "${path#"$DOWNLOAD_DIR"/}" \
        '{nwo: $nwo, status: $st, path: $path, checked_at: $at, synced_at: $at}' >> "$results"
    fi
    if $DOWNLOAD_WIKIS && [ "$has_wiki" = "true" ] && [ "$DOWNLOAD_RESULT" != "failed" ]; then
      cmd_download_wiki "$nwo" "$DOWNLOAD_DIR" && n_wikis=$((n_wikis + 1))
    fi
  done < "$plan"

  cmd_download_write_index "$DOWNLOAD_DIR" "$rows" "$results" \
    || warn "download: could not write ${DOWNLOAD_DIR}/index.json"

  # ── Gone from GitHub ───────────────────────────────────────────────────────
  # Only meaningful when this run saw an owner's full list.
  local orphans n_orphans=0
  if [ -z "$DOWNLOAD_REPO" ] && [ ${#filters[@]} -eq 0 ] && [ "$DOWNLOAD_LIMIT" -eq 0 ]; then
    local names all_owners=false
    names=$(tmp_new)
    jq -r '.[].nwo' "$rows" > "$names"
    [ -z "$DOWNLOAD_OWNERS" ] && ! $DOWNLOAD_MINE && all_owners=true
    orphans=$(tmp_new)
    cmd_download_orphans "$DOWNLOAD_DIR" "$DOWNLOAD_CHECKOUT" "$names" "$all_owners" > "$orphans"
    n_orphans=$(count_lines "$orphans")
  fi

  echo ""
  echo -e "${GREEN}Done!${NC} Cloned: ${BOLD}${n_cloned}${NC}, Updated: ${BOLD}${n_updated}${NC}, Already current: ${BOLD}${n_current}${NC}, Failed: ${BOLD}${n_failed}${NC}"
  $DOWNLOAD_WIKIS && echo -e "Wikis: ${BOLD}${n_wikis}${NC}"
  echo -e "Index: ${BOLD}${DOWNLOAD_DIR}/index.json${NC}"
  if [ "$n_orphans" -gt 0 ]; then
    echo -e "${YELLOW}${n_orphans} local repo(s) no longer listed on GitHub${NC} ${DIM}(deleted, renamed or access lost — kept)${NC}:"
    sed 's/^/    /' "$orphans"
  fi
  print_skips

  [ "$n_failed" -gt 0 ] && exit 2
  exit 0
}

# =============================================================================
# COMMAND: inbox
# =============================================================================

# ── Defaults ─────────────────────────────────────────────────────────────────
INBOX_TARGET=""
INBOX_REPO=""
INBOX_TYPE="all"
INBOX_SINCE=""
INBOX_SINCE_TS=""
INBOX_NO_SAVE=false
INBOX_ARCHIVED=false
INBOX_INCLUDE_FORKS=false
INBOX_INCLUDE_BOTS=false
INBOX_INCLUDE_MINE=false
INBOX_ALL=false
INBOX_LABEL=""
INBOX_MAX=15
INBOX_LIMIT=1000
INBOX_FORMAT="text"
INBOX_OUTPUT=""
INBOX_OPEN=0
INBOX_ME=""
INBOX_ORGS=()
INBOX_EXCLUDE=()
INBOX_ONLY=()
INBOX_OWNERS=()
INBOX_BOT_PRS=0     # bot items excluded server-side, counted by cmd_inbox_fetch
INBOX_BOT_ISSUES=0

INBOX_SECTIONS="awaiting review new untriaged updated"
INBOX_KNOWN_BOTS='["dependabot","dependabot-preview","renovate","renovate-bot","github-actions","pre-commit-ci","codecov","allcontributors","imgbot","snyk-bot","greenkeeper","mergify","semantic-release-bot","stale"]'

# Issues and PRs share every field but the PR block. comments(last:5) lets the
# classifier skip trailing bot comments (codecov, CI bots) to find the last
# human one; reviews(author:$me) answers "did I already look at this PR".
INBOX_GQL='query($q: String!, $me: String!, $first: Int!, $cursor: String) {
  search(query: $q, type: ISSUE, first: $first, after: $cursor) {
    issueCount
    pageInfo { hasNextPage endCursor }
    nodes {
      __typename
      ... on Issue {
        number title url createdAt updatedAt authorAssociation
        repository { nameWithOwner isFork isArchived }
        author { login __typename }
        labels(first: 10) { nodes { name } }
        assignees(first: 1) { totalCount }
        comments(last: 5) { totalCount nodes { author { login __typename } authorAssociation createdAt } }
      }
      ... on PullRequest {
        number title url createdAt updatedAt authorAssociation
        repository { nameWithOwner isFork isArchived }
        author { login __typename }
        labels(first: 10) { nodes { name } }
        assignees(first: 1) { totalCount }
        comments(last: 5) { totalCount nodes { author { login __typename } authorAssociation createdAt } }
        isDraft mergeable reviewDecision
        reviews(author: $me, last: 1) { totalCount nodes { submittedAt } }
        commits(last: 1) { nodes { commit { statusCheckRollup { state } } } }
      }
    }
  }
}'

INBOX_COUNT_GQL='query($q: String!) { search(query: $q, type: ISSUE, first: 1) { issueCount } }'

cmd_inbox_usage() {
  cat <<EOF
${BOLD}github-helpers inbox${NC} ${DIM}v${VERSION}${NC} — What is waiting on you, across every repo
                                        ${DIM}(alias: github-helpers recap)${NC}

${BOLD}USAGE${NC}
  github-helpers inbox [options]

${BOLD}SCOPE${NC}
  --user NAME             Scan this user's repos instead of yours
  --org NAME              Also scan an organization ${DIM}(repeatable)${NC}
  --repo OWNER/NAME       Only this repository
  --type TYPE             issue, pr or all (default: all)
  --label NAME            Only items carrying this label
  --archived              Include archived repositories
  --include-forks         Include forks ${DIM}(excluded by default)${NC}
  --include-bots          Show bot items instead of a one-line summary
  --include-mine          Show items you opened yourself
  --all                   Also list open items that match no section, as "other"
  --exclude-author LOGIN  Treat this login as a bot ${DIM}(repeatable)${NC}

${BOLD}WINDOW${NC}
  ${DIM}By default "new" means since your last run of the same scope (7 days on the${NC}
  ${DIM}first run). The timestamp is saved only after a complete scan.${NC}
  --since N|YYYY-MM-DD    Fixed window: N days, or since a date ${DIM}(not saved)${NC}
  --no-save               Do not update the last-run timestamp

${BOLD}SECTIONS${NC} ${DIM}(each item is listed once, in the first section it matches)${NC}
  awaiting                Last human word is from someone outside the maintainers
  review                  Open PR, not draft, no conflict, CI green or absent, not reviewed by you
  new                     Opened inside the window
  untriaged               Issue with no label and no assignee
  updated                 Older item with activity inside the window
  --only SECTION          Keep only this section ${DIM}(repeatable; disables state saving)${NC}
  --max-per-section N     Lines per section in text mode (default: ${INBOX_MAX}, 0 = all)

${BOLD}OUTPUT${NC}
  --format FORMAT         text, json, csv or md (default: text; md is a paste-ready digest)
  --output FILE           Write the report to FILE
  --open N                Open the N most urgent items in the browser
  --limit N               Max results per search (default: ${INBOX_LIMIT}, GitHub's own cap)
  -y, --yes               Skip confirmation prompt
  -v, --verbose           Show more detail
  -h, --help              Show this help

${BOLD}EXAMPLES${NC}
  github-helpers inbox
  github-helpers recap --since 30 --org my-company
  github-helpers inbox --only awaiting --only review --open 5
  github-helpers inbox --format md --output digest.md --no-save
  github-helpers inbox --format json | jq '.[] | select(.section == "review") | .url'

${BOLD}NOTE${NC}
  One paginated GraphQL search per owner and type, not one request per repo.
  GitHub search stops at 1000 results; the command says so when it hits it.
  State lives in \${XDG_STATE_HOME:-~/.local/state}/github-helpers/inbox.json.
EOF
  exit 0
}

cmd_inbox_parse_args() {
  while [ $# -gt 0 ]; do
    case "$1" in
      --user)            need_arg "--user" "${2:-}"; INBOX_TARGET="$2"; shift 2 ;;
      --org)             need_arg "--org" "${2:-}"; INBOX_ORGS+=("$2"); shift 2 ;;
      --repo)            need_arg "--repo" "${2:-}"; INBOX_REPO="$2"; shift 2 ;;
      --type)            need_arg "--type" "${2:-}"; INBOX_TYPE="$2"; shift 2 ;;
      --since)           need_arg "--since" "${2:-}"; INBOX_SINCE="$2"; shift 2 ;;
      --label)           need_arg "--label" "${2:-}"; INBOX_LABEL="$2"; shift 2 ;;
      --exclude-author)  need_arg "--exclude-author" "${2:-}"; INBOX_EXCLUDE+=("$2"); shift 2 ;;
      --only)            need_arg "--only" "${2:-}"; INBOX_ONLY+=("$2"); shift 2 ;;
      --max-per-section) need_arg "--max-per-section" "${2:-}"; INBOX_MAX="$2"; shift 2 ;;
      --limit)           need_arg "--limit" "${2:-}"; INBOX_LIMIT="$2"; shift 2 ;;
      --format)          need_arg "--format" "${2:-}"; INBOX_FORMAT="$2"; shift 2 ;;
      --output)          need_arg "--output" "${2:-}"; INBOX_OUTPUT="$2"; shift 2 ;;
      --open)            need_arg "--open" "${2:-}"; INBOX_OPEN="$2"; shift 2 ;;
      --no-save)         INBOX_NO_SAVE=true; shift ;;
      --archived)        INBOX_ARCHIVED=true; shift ;;
      --include-forks)   INBOX_INCLUDE_FORKS=true; shift ;;
      --include-bots)    INBOX_INCLUDE_BOTS=true; shift ;;
      --include-mine)    INBOX_INCLUDE_MINE=true; shift ;;
      --all)             INBOX_ALL=true; shift ;;
      -y|--yes)          AUTO_YES=true; shift ;;
      -v|--verbose)      VERBOSE=true; shift ;;
      -h|--help)         cmd_inbox_usage ;;
      *) die "inbox: unknown option: $1" ;;
    esac
  done

  case "$INBOX_TYPE" in issue|pr|all) ;; *) die "inbox: invalid --type '${INBOX_TYPE}' (use issue, pr or all)" ;; esac
  case "$INBOX_FORMAT" in text|json|csv|md) ;; *) die "inbox: invalid --format '${INBOX_FORMAT}' (use text, json, csv or md)" ;; esac
  [[ "$INBOX_MAX" =~ ^[0-9]+$ ]] || die "inbox: --max-per-section must be a whole number"
  [[ "$INBOX_LIMIT" =~ ^[0-9]+$ ]] && [ "$INBOX_LIMIT" -gt 0 ] || die "inbox: --limit must be a positive whole number"
  [[ "$INBOX_OPEN" =~ ^[0-9]+$ ]] || die "inbox: --open must be a whole number"
  [ -n "$INBOX_REPO" ] && { [[ "$INBOX_REPO" =~ ^[^/[:space:]]+/[^/[:space:]]+$ ]] || die "inbox: --repo must be OWNER/NAME"; }
  local s
  for s in "${INBOX_ONLY[@]+"${INBOX_ONLY[@]}"}"; do
    case " $INBOX_SECTIONS " in
      *" $s "*) ;;
      *) die "inbox: unknown --only '${s}' (valid: ${INBOX_SECTIONS// /, })" ;;
    esac
  done

  if [ -n "$INBOX_SINCE" ]; then
    if [[ "$INBOX_SINCE" =~ ^[0-9]+$ ]]; then
      INBOX_SINCE_TS=$(cutoff_date "$INBOX_SINCE" days)
    elif [[ "$INBOX_SINCE" =~ ^[0-9]{4}-(0[1-9]|1[0-2])-(0[1-9]|[12][0-9]|3[01])$ ]]; then
      INBOX_SINCE_TS="${INBOX_SINCE}T00:00:00Z"
    else
      die "inbox: --since must be a number of days or YYYY-MM-DD"
    fi
  fi
  return 0
}

# ── Last-run state ───────────────────────────────────────────────────────────
cmd_inbox_state_file() {
  printf '%s' "${XDG_STATE_HOME:-$HOME/.local/state}/github-helpers/inbox.json"
}

# cmd_inbox_state_key — one timestamp per scope, so `inbox` and
# `inbox --org x` do not advance each other's window. Owners are sorted so the
# order of --org flags does not matter.
cmd_inbox_state_key() {
  local owners
  if [ -n "$INBOX_REPO" ]; then
    owners="repo:${INBOX_REPO}"
  else
    owners=$(printf '%s\n' "${INBOX_OWNERS[@]+"${INBOX_OWNERS[@]}"}" | LC_ALL=C sort -u | paste -sd, -)
  fi
  printf '%s|%s' "$owners" "$INBOX_TYPE"
  [ -n "$INBOX_LABEL" ] && printf '|label:%s' "$INBOX_LABEL"
  return 0
}

# cmd_inbox_state_read <key> — the saved timestamp, or nothing. A missing or
# corrupt file reads as "never ran".
cmd_inbox_state_read() {
  local f
  f=$(cmd_inbox_state_file)
  [ -f "$f" ] || return 0
  jq -r --arg k "$1" '.[$k] // empty' "$f" 2>/dev/null || true
}

# cmd_inbox_state_write <key> <iso-ts> — atomic: .part then mv.
cmd_inbox_state_write() {
  local f cur
  f=$(cmd_inbox_state_file)
  mkdir -p "$(dirname "$f")" || return 1
  cur=$(jq -c '.' "$f" 2>/dev/null) || cur=""
  printf '%s' "$cur" | jq -e 'type == "object"' >/dev/null 2>&1 || cur='{}'
  printf '%s' "$cur" | jq --arg k "$1" --arg v "$2" '.[$k] = $v' > "${f}.part" || return 1
  mv "${f}.part" "$f"
}

# ── Fetch ────────────────────────────────────────────────────────────────────
# cmd_inbox_fetch <owner qualifier> <is:issue|is:pr> <out-file>
# Appends one JSON array of raw nodes per page to <out-file>. Returns 1 after
# a skip_note when the search fails, so the caller moves on to the next owner.
cmd_inbox_fetch() {
  local qual="$1" kindq="$2" out="$3"
  local q cursor="" resp rc fetched=0 total=-1 n page more reason with_bots=""
  q="${qual} ${kindq} is:open sort:updated-desc"
  $INBOX_ARCHIVED || q="${q} archived:false"
  [ -n "$INBOX_LABEL" ] && q="${q} label:\"${INBOX_LABEL}\""
  # Bots are hidden anyway, and in a busy org they are most of the open PRs
  # (1116 -> 171 on a real one): exclude them server-side, and get their
  # number from one cheap count of the unfiltered query.
  if ! $INBOX_INCLUDE_BOTS; then
    with_bots=$(gh_api_retry graphql -f query="$INBOX_COUNT_GQL" -f q="$q" \
                  --jq '.data.search.issueCount' 2>/dev/null) || with_bots=""
    q="${q} $(cmd_inbox_bot_exclusions)"
  fi
  $VERBOSE && echo -e "  ${DIM}search: ${q}${NC}" >&2

  while :; do
    page=$(( INBOX_LIMIT - fetched ))
    [ "$page" -gt 50 ] && page=50
    local -a args=(graphql -f query="$INBOX_GQL" -f q="$q" -f me="$INBOX_ME" -F first="$page")
    [ -n "$cursor" ] && args+=(-f cursor="$cursor")
    rc=0
    resp=$(gh_api_retry "${args[@]}" 2>/dev/null) || rc=$?
    if [ "$rc" -ne 0 ] || ! printf '%s' "$resp" | jq -e '.data.search' >/dev/null 2>&1; then
      reason=$(printf '%s' "$resp" | jq -r '(.errors[0].message // .message // "search failed")' 2>/dev/null) || reason="search failed"
      skip_note "${qual} ${kindq}" "${reason:-search failed}"
      case "$reason" in *SAML*|*scope*|*"not accessible"*) scope_hint "read:org" ;; esac
      return 1
    fi
    printf '%s' "$resp" | jq -c '.data.search.nodes // []' >> "$out"
    n=$(printf '%s' "$resp" | jq '.data.search.nodes | length')
    [ "$total" -lt 0 ] && total=$(printf '%s' "$resp" | jq '.data.search.issueCount')
    fetched=$(( fetched + n ))
    more=$(printf '%s' "$resp" | jq -r '.data.search.pageInfo.hasNextPage')
    cursor=$(printf '%s' "$resp" | jq -r '.data.search.pageInfo.endCursor // empty')
    [ "$more" = "true" ] && [ -n "$cursor" ] && [ "$n" -gt 0 ] && [ "$fetched" -lt "$INBOX_LIMIT" ] || break
  done

  # No silent truncation: say when either --limit or GitHub's cap cut the list.
  if [ "$total" -gt "$fetched" ]; then
    if [ "$fetched" -ge 1000 ]; then
      warn "inbox: ${qual} ${kindq} has ${total} open items; GitHub search stops at 1000 (least recently updated ones not shown)"
    else
      warn "inbox: ${qual} ${kindq} limited to ${fetched} of ${total} items — raise it with --limit"
    fi
  fi
  if [[ "$with_bots" =~ ^[0-9]+$ ]] && [ "$with_bots" -gt "$total" ]; then
    if [ "$kindq" = "is:pr" ]; then
      INBOX_BOT_PRS=$(( INBOX_BOT_PRS + with_bots - total ))
    else
      INBOX_BOT_ISSUES=$(( INBOX_BOT_ISSUES + with_bots - total ))
    fi
  fi
  return 0
}

# cmd_inbox_bot_exclusions — search negations for the known bots and every
# --exclude-author. "foo[bot]" is an app and is spelt app/foo in search.
cmd_inbox_bot_exclusions() {
  local out="" b
  while IFS= read -r b; do
    [ -n "$b" ] && out="${out} -author:app/${b}"
  done < <(printf '%s' "$INBOX_KNOWN_BOTS" | jq -r '.[]')
  for b in "${INBOX_EXCLUDE[@]+"${INBOX_EXCLUDE[@]}"}"; do
    case "$b" in
      *"[bot]") out="${out} -author:app/${b%\[bot\]}" ;;
      *)        out="${out} -author:${b}" ;;
    esac
  done
  printf '%s' "${out# }"
}

# cmd_inbox_check_owner <qualifier> — GitHub search returns 0 results, not an
# error, for an owner that does not exist or that you cannot see. Check first
# so a typo in --org reads as a skip instead of an empty inbox.
cmd_inbox_check_owner() {
  case "$1" in
    user:*|org:*) gh_api_try "$1" "users/${1#*:}" >/dev/null ;;
    repo:*)       gh_api_try "$1" "repos/${1#repo:}" >/dev/null ;;
  esac
}

# ── Classification (pure) ────────────────────────────────────────────────────
# cmd_inbox_classify <me> <since-iso>
# stdin: JSON array of raw search nodes. stdout: JSON array of flat items
# {repo, number, kind, section, title, author, age_days, created, updated, url, tags}.
# `section` is the first of $INBOX_SECTIONS the item matches, or null.
cmd_inbox_classify() {
  local exclude
  exclude=$(printf '%s\n' "${INBOX_EXCLUDE[@]+"${INBOX_EXCLUDE[@]}"}" | jq -R 'select(length > 0)' | jq -sc '.')
  jq -c --arg me "$1" --arg since "$2" --argjson known "$INBOX_KNOWN_BOTS" \
        --argjson exclude "$exclude" --arg order "$INBOX_SECTIONS" '
    def maint: . == "OWNER" or . == "MEMBER" or . == "COLLABORATOR";
    def botlist: ($known + $exclude) | map(ascii_downcase);
    def is_bot:
      (. // {}) as $a | ($a.login // "" | ascii_downcase) as $l
      | ($a.__typename == "Bot") or ($l | endswith("[bot]"))
        or ((botlist | map(select(. == $l)) | length) > 0);
    ($order | split(" ")) as $sections
    | [ .[] | select(. != null and .repository != null and .number != null)
        | . as $n
        | ($n.__typename == "PullRequest") as $pr
        | ($n.author.login // "ghost") as $login
        | ($n.author | is_bot) as $bot
        | ($login == $me) as $mine
        | ([ ($n.comments.nodes // [])[] | select(.author | is_bot | not) ] | last) as $lc
        | ((($n.reviews.nodes // []) | last | .submittedAt) // "") as $myrev
        | (if $lc == null then
             (($n.authorAssociation | maint | not) and $login != $me and $myrev == "")
           else
             (($lc.author.login // "") != $me) and ($lc.authorAssociation | maint | not)
             and ($lc.createdAt > $myrev)
           end) as $awaiting
        | ((($n.commits.nodes // [])[0].commit.statusCheckRollup.state) // null) as $ci
        | ($pr and ($n.isDraft | not) and $n.mergeable != "CONFLICTING"
             and ($ci == null or $ci == "SUCCESS") and (($n.reviews.totalCount // 0) == 0)) as $review
        | (($pr | not) and ((($n.labels.nodes // []) | length) == 0)
             and (($n.assignees.totalCount // 0) == 0)) as $untriaged
        | ($n.createdAt >= $since) as $new
        | (($new | not) and $n.updatedAt >= $since) as $updated
        | [ (if $bot then "bot" else empty end),
            (if $mine then "mine" else empty end),
            (if $awaiting then "awaiting" else empty end),
            (if $review then "review" else empty end),
            (if $new then "new" else empty end),
            (if $untriaged then "untriaged" else empty end),
            (if $updated then "updated" else empty end),
            (if $pr and $n.isDraft then "draft" else empty end),
            (if $n.mergeable == "CONFLICTING" then "conflict" else empty end),
            (if $ci == "FAILURE" or $ci == "ERROR" then "ci-failing"
             elif $ci == "PENDING" or $ci == "EXPECTED" then "ci-pending" else empty end),
            (if $n.reviewDecision == "APPROVED" then "approved"
             elif $n.reviewDecision == "CHANGES_REQUESTED" then "changes-requested" else empty end),
            (if $n.authorAssociation == "FIRST_TIME_CONTRIBUTOR" or $n.authorAssociation == "FIRST_TIMER"
             then "first-timer" else empty end)
          ] as $tags
        | { repo: $n.repository.nameWithOwner,
            number: $n.number,
            kind: (if $pr then "pr" else "issue" end),
            section: ([ $sections[] as $s | select($tags | any(. == $s)) | $s ] | first),
            title: (($n.title // "") | gsub("[\t\r\n]+"; " ")),
            author: $login,
            age_days: (((now - ($n.createdAt | fromdateiso8601)) / 86400) | floor),
            created: $n.createdAt,
            updated: $n.updatedAt,
            url: $n.url,
            tags: $tags } ]'
}

# cmd_inbox_select — stdin: classified items. stdout: what the recap shows,
# deduplicated and in priority order (section, then oldest waiting first; new,
# updated and other items newest first). With --all, an item that matches no
# section is kept as "other", listed last.
cmd_inbox_select() {
  local only
  only=$(printf '%s\n' "${INBOX_ONLY[@]+"${INBOX_ONLY[@]}"}" | jq -R 'select(length > 0)' | jq -sc '.')
  jq -c --argjson bots "$INBOX_INCLUDE_BOTS" --argjson mine "$INBOX_INCLUDE_MINE" \
        --argjson all "$INBOX_ALL" --argjson only "$only" --arg order "$INBOX_SECTIONS other" '
    ($order | split(" ")) as $sections
    | unique_by(.url)
    | map(if $all and .section == null then .section = "other" else . end
          | select(.section != null)
          | select($bots or (.tags | any(. == "bot") | not))
          | select($mine or (.tags | any(. == "mine") | not))
          | .section as $s
          | select(($only | length) == 0 or ($only | any(. == $s))))
    | sort_by(.section as $s | ($sections | index($s)),
              (if .section == "new" or .section == "updated" or .section == "other"
               then -(.updated | fromdateiso8601) else (.created | fromdateiso8601) end))'
}

# ── Rendering ────────────────────────────────────────────────────────────────
# cmd_inbox_render_text <items> <all-classified> — the recap on stdout.
cmd_inbox_render_text() {
  local items="$1" all="$2" total
  total=$(printf '%s' "$items" | jq 'length')
  if [ "$total" -eq 0 ]; then
    echo -e "${GREEN}Nothing waiting on you.${NC}"
  fi

  local sec label color count shown ref ref_pad title title_pad author_pad age_pad tags width
  width=$(printf '%s' "$items" | jq '[.[] | "\(.repo)#\(.number)" | length] | (max // 10) | if . > 40 then 40 else . end')
  for sec in $INBOX_SECTIONS other; do
    count=$(printf '%s' "$items" | jq --arg s "$sec" '[.[] | select(.section == $s)] | length')
    [ "$count" -eq 0 ] && continue
    case "$sec" in
      awaiting)  label="⏳ Awaiting your reply";  color="$YELLOW" ;;
      review)    label="👀 PRs ready for review"; color="$CYAN" ;;
      new)       label="🆕 New";                  color="$GREEN" ;;
      untriaged) label="🏷  Untriaged";            color="$BOLD" ;;
      updated)   label="✎  Updated";              color="$DIM" ;;
      other)     label="📋 Everything else open"; color="$DIM" ;;
    esac
    echo -e "${BOLD}${color}${label}${NC} ${DIM}(${count})${NC}"
    shown=0
    while IFS=$'\t' read -r ref title author age tags; do
      # Pad first, colour after: a colour code inside %-Ns breaks the column.
      [ "${#title}" -gt 60 ] && title="${title:0:59}…"
      printf -v ref_pad    "%-${width}s" "$ref"
      printf -v title_pad  '%-60s' "$title"
      printf -v author_pad '%-18s' "@${author}"
      printf -v age_pad    '%5s'   "${age}d"
      echo -e "  ${BOLD}${ref_pad}${NC}  ${title_pad}  ${DIM}${author_pad}${NC} ${age_pad}${tags:+  ${DIM}[${tags}]${NC}}"
      shown=$((shown + 1))
    done < <(printf '%s' "$items" | jq -r --arg s "$sec" --argjson max "$INBOX_MAX" '
      [.[] | select(.section == $s)] | (if $max > 0 then .[0:$max] else . end)[]
      | [ "\(.repo)#\(.number)", .title, .author, (.age_days | tostring),
          ([.tags[] | select(. != $s)] | join(", ")) ] | @tsv')
    [ "$count" -gt "$shown" ] && echo -e "  ${DIM}… and $((count - shown)) more (--max-per-section 0 to list them all)${NC}"
    echo ""
  done

  hr
  local totals
  local order="$INBOX_SECTIONS"
  $INBOX_ALL && order="${order} other"
  totals=$(printf '%s' "$items" | jq -r --arg order "$order" '
    . as $i | [ ($order | split(" "))[] as $s | "\($s) \([ $i[] | select(.section == $s) ] | length)" ] | join(" · ")')
  echo -e "  ${BOLD}${total}${NC} item(s): ${totals}"

  if ! $INBOX_INCLUDE_BOTS; then
    local bot_prs bot_issues
    # Excluded server-side, plus any bot the search let through.
    bot_prs=$(printf '%s' "$all" | jq --argjson s "$INBOX_BOT_PRS" \
      '$s + ([unique_by(.url)[] | select((.tags | any(. == "bot")) and .kind == "pr")] | length)')
    bot_issues=$(printf '%s' "$all" | jq --argjson s "$INBOX_BOT_ISSUES" \
      '$s + ([unique_by(.url)[] | select((.tags | any(. == "bot")) and .kind == "issue")] | length)')
    if [ "$bot_prs" -gt 0 ] || [ "$bot_issues" -gt 0 ]; then
      echo -e "  ${DIM}Hidden: ${bot_prs} bot PR(s), ${bot_issues} bot issue(s) → merge the green ones with ${NC}${BOLD}github-helpers bulk-merge${NC}${DIM} (or --include-bots)${NC}"
    fi
  fi

  if [ "$total" -gt 0 ]; then
    local busiest
    busiest=$(printf '%s' "$items" | jq -r '
      group_by(.repo) | map({r: .[0].repo, n: length}) | sort_by(-.n, .r) | .[0:5]
      | map("\(.r) (\(.n))") | join(", ")')
    echo -e "  ${DIM}Busiest: ${busiest}${NC}"
  fi
}

# cmd_inbox_open <items> <n> — open the N most urgent items in the browser.
cmd_inbox_open() {
  local items="$1" n="$2" real repo num kind opened=0
  real=$(printf '%s' "$items" | jq --argjson n "$n" '.[0:$n] | length')
  [ "$real" -eq 0 ] && return 0
  if [ "$real" -gt 5 ] && ! confirm "Open ${real} items in your browser?"; then
    echo "Cancelled." >&2
    return 0
  fi
  while IFS=$'\t' read -r repo num kind; do
    if gh "$kind" view "$num" --repo "$repo" --web >/dev/null 2>&1; then
      opened=$((opened + 1))
    else
      warn "inbox: could not open ${repo}#${num}"
    fi
  done < <(printf '%s' "$items" | jq -r --argjson n "$n" '.[0:$n][] | [.repo, (.number | tostring), .kind] | @tsv')
  echo -e "${GREEN}Opened${NC} ${BOLD}${opened}${NC} item(s) in the browser" >&2
}

cmd_inbox_main() {
  cmd_inbox_parse_args "$@"
  preflight_check
  skip_init

  local run_start
  run_start=$(date -u +%Y-%m-%dT%H:%M:%SZ)
  INBOX_ME=$(get_username)

  INBOX_OWNERS=("user:${INBOX_TARGET:-$INBOX_ME}")
  local o
  for o in "${INBOX_ORGS[@]+"${INBOX_ORGS[@]}"}"; do INBOX_OWNERS+=("org:${o}"); done

  local key since_src
  key=$(cmd_inbox_state_key)
  if [ -n "$INBOX_SINCE_TS" ]; then
    since_src="--since ${INBOX_SINCE}"
  else
    INBOX_SINCE_TS=$(cmd_inbox_state_read "$key")
    if [ -n "$INBOX_SINCE_TS" ]; then
      since_src="last run"
    else
      INBOX_SINCE_TS=$(cutoff_date 7 days)
      since_src="first run, 7 days"
    fi
  fi

  {
    header "Inbox"
    if [ -n "$INBOX_REPO" ]; then
      echo -e "  Repo:   ${BOLD}${INBOX_REPO}${NC}"
    else
      echo -e "  Owners: ${BOLD}$(printf '%s ' "${INBOX_OWNERS[@]}" | sed 's/[a-z]*://g; s/ $//')${NC}"
    fi
    echo -e "  Type:   ${BOLD}${INBOX_TYPE}${NC}"
    echo -e "  Since:  ${BOLD}${INBOX_SINCE_TS/T/ }${NC} ${DIM}(${since_src})${NC}"
    [ -n "$INBOX_LABEL" ] && echo -e "  Label:  ${BOLD}${INBOX_LABEL}${NC}"
    echo ""
  } >&2

  local -a quals=() kinds=()
  if [ -n "$INBOX_REPO" ]; then
    quals=("repo:${INBOX_REPO}")
  else
    quals=("${INBOX_OWNERS[@]}")
  fi
  case "$INBOX_TYPE" in
    issue) kinds=("is:issue") ;;
    pr)    kinds=("is:pr") ;;
    all)   kinds=("is:issue" "is:pr") ;;
  esac

  # One search per owner and kind: splitting issues from PRs doubles the room
  # under GitHub's 1000-result cap.
  local raw_file qual kind
  raw_file=$(tmp_new)
  for qual in "${quals[@]}"; do
    if [ "$qual" != "user:${INBOX_ME}" ] && ! cmd_inbox_check_owner "$qual"; then
      warn "inbox: cannot see ${qual#*:} — skipped"
      continue
    fi
    for kind in "${kinds[@]}"; do
      echo -e "  ${DIM}Searching ${qual} ${kind}...${NC}" >&2
      cmd_inbox_fetch "$qual" "$kind" "$raw_file" || true
    done
  done
  echo "" >&2

  local all items
  all=$(jq -s --argjson forks "$INBOX_INCLUDE_FORKS" --argjson archived "$INBOX_ARCHIVED" '
      add // [] | map(select(. != null and .repository != null)
        | select($forks or (.repository.isFork | not))
        | select($archived or (.repository.isArchived | not)))' "$raw_file" \
    | cmd_inbox_classify "$INBOX_ME" "$INBOX_SINCE_TS")
  items=$(printf '%s' "$all" | cmd_inbox_select)

  if [ "$INBOX_FORMAT" = "text" ]; then
    local report
    report=$(cmd_inbox_render_text "$items" "$all")
    if [ -n "$INBOX_OUTPUT" ]; then
      # Plain text in a file: strip the colour codes.
      write_output "$INBOX_OUTPUT" "$(printf '%s\n' "$report" | sed $'s/\033\\[[0-9;]*m//g')"
    else
      printf '%s\n' "$report"
    fi
  else
    local rows
    rows=$(printf '%s' "$items" | jq -c 'map({section, repo, number, kind, title, author, age_days,
                                              updated, url, tags: (.tags | join(", "))})')
    if [ "$(printf '%s' "$rows" | jq 'length')" -eq 0 ] && [ "$INBOX_FORMAT" != "json" ]; then
      echo -e "${GREEN}Nothing waiting on you.${NC}" >&2
    else
      write_output "$INBOX_OUTPUT" "$(render_rows "$INBOX_FORMAT" "$rows")"
    fi
  fi

  [ "$INBOX_OPEN" -gt 0 ] && cmd_inbox_open "$items" "$INBOX_OPEN"

  print_skips
  # Save the START of the run: anything opened while we were scanning is
  # still "new" next time. A partial scan never advances the window.
  if [ -n "$INBOX_SINCE" ] || $INBOX_NO_SAVE; then
    :
  elif [ "${#INBOX_ONLY[@]}" -gt 0 ]; then
    $VERBOSE && echo -e "  ${DIM}--only in use: last-run timestamp not updated${NC}" >&2
  elif [ "$SKIP_COUNT" -gt 0 ]; then
    warn "inbox: incomplete scan — last-run timestamp not updated"
  elif cmd_inbox_state_write "$key" "$run_start"; then
    $VERBOSE && echo -e "  ${DIM}next run: changes since ${run_start}${NC}" >&2
  else
    warn "inbox: could not save state to $(cmd_inbox_state_file)"
  fi
  return 0
}

# =============================================================================
# COMMAND: status — who you are logged in as, and what is left of each quota
# =============================================================================

STATUS_FORMAT="text"
STATUS_ALL=false
# Shown even when untouched; other buckets only once something used them.
STATUS_MAIN_BUCKETS="core graphql search code_search"

cmd_status_usage() {
  cat <<EOF
${BOLD}github-helpers status${NC} ${DIM}v${VERSION}${NC} — Login, token and API rate limits

${BOLD}USAGE${NC}
  github-helpers status [options]

${BOLD}OPTIONS${NC}
  --all                   Show every rate-limit bucket, not only the used ones
  --format FORMAT         text, json, csv or md (default: text; csv/md list the buckets)
  -h, --help              Show this help

${BOLD}EXAMPLES${NC}
  github-helpers status
  github-helpers status --format json | jq '.rate_limits[] | select(.remaining == 0)'

${BOLD}NOTE${NC}
  Reading the rate limits is free: GET /rate_limit does not count against any
  quota, so this works even when every other command is blocked. Listing the
  token scopes costs one core request and is skipped when the core quota is 0.

  The REST quota (core, 5000/h) is shared by everything that uses your account:
  gh, scripts, agents, editors. github-helpers sweeps spend about one request
  per repo and per page, so a large sweep can use it up.
EOF
  exit 0
}

cmd_status_parse_args() {
  while [ $# -gt 0 ]; do
    case "$1" in
      --all)        STATUS_ALL=true; shift ;;
      --format)     need_arg "--format" "${2:-}"; STATUS_FORMAT="$2"; shift 2 ;;
      -h|--help)    cmd_status_usage ;;
      *) die "status: unknown option: $1" ;;
    esac
  done
  case "$STATUS_FORMAT" in text|json|csv|md) ;; *) die "status: invalid --format '${STATUS_FORMAT}' (use text, json, csv or md)" ;; esac
  return 0
}

# cmd_status_token_state <gh-state> <gh-error> -> valid|rate-limited|rejected|logged-out
# gh reports an exhausted quota as an "error" state: the token itself is fine.
cmd_status_token_state() {
  case "$1" in
    success) echo "valid" ;;
    logged-out|"") echo "logged-out" ;;
    *)
      if [[ "$2" =~ [Rr]ate\ limit ]]; then echo "rate-limited"; else echo "rejected"; fi ;;
  esac
}

# cmd_status_rows <rate_limit-json> <now-epoch> <all:true|false> -> JSON array,
# main buckets first in STATUS_MAIN_BUCKETS order, then the rest by name.
cmd_status_rows() {
  jq -c --argjson now "$2" --argjson all "$3" --arg main "$STATUS_MAIN_BUCKETS" '
    ($main | split(" ")) as $m
    | .resources | to_entries
    | map(.key as $k | select($all or ($m | index($k)) != null or .value.used > 0))
    | sort_by((.key as $k | $m | index($k)) // 99, .key)
    | map({bucket: .key, used: .value.used, remaining: .value.remaining,
           limit: .value.limit, reset_at: (.value.reset | todate),
           reset_in_min: ([((.value.reset - $now) / 60 | ceil), 0] | max)})' <<<"$1"
}

# cmd_status_account -> {login, token_source, gh_state, error} for github.com
cmd_status_account() {
  local auth
  auth=$(gh auth status --hostname github.com --json hosts 2>/dev/null) || auth='{"hosts":{}}'
  jq -c '[.hosts[]?[]? | select(.active)][0] // {}
    | {login: (.login // null), token_source: (.tokenSource // null),
       gh_state: (.state // "logged-out"), error: (.error // null)}' <<<"$auth"
}

cmd_status_main() {
  cmd_status_parse_args "$@"
  preflight_tools

  local account state limits rows now core_left scopes=""
  account=$(cmd_status_account)
  state=$(cmd_status_token_state "$(jq -r '.gh_state' <<<"$account")" "$(jq -r '.error // ""' <<<"$account")")
  if [ "$state" = "logged-out" ]; then
    die "not logged in. Run 'gh auth login' first."
  fi

  limits=$(gh api rate_limit 2>/dev/null) \
    || die "could not read rate limits: token rejected or GitHub unreachable. Run 'gh auth status' for details."
  now=$(date +%s)
  rows=$(cmd_status_rows "$limits" "$now" "$STATUS_ALL")
  core_left=$(jq -r '.resources.core.remaining' <<<"$limits")
  # gh flags a token as invalid on any failed check; /rate_limit answering
  # proves it works, so only the quota can be the problem.
  if [ "$state" = "rejected" ]; then
    state="valid"
  fi
  if [ "$core_left" = "0" ]; then
    state="rate-limited"
  else
    scopes=$(token_scopes) || scopes=""
  fi

  case "$STATUS_FORMAT" in
    json)
      jq -n --argjson a "$account" --arg state "$state" --arg scopes "$scopes" --argjson rows "$rows" '
        {account: ($a | del(.gh_state, .error) + {token: $state,
           scopes: (if $scopes == "" then null else ($scopes | split(", ")) end)}),
         rate_limits: $rows}'
      return 0 ;;
    csv|md)
      render_rows "$STATUS_FORMAT" "$rows"
      return 0 ;;
  esac

  header "Status" >&2
  local login source state_txt scopes_txt
  login=$(jq -r '.login // "?"' <<<"$account")
  source=$(jq -r '.token_source // "?"' <<<"$account")
  case "$state" in
    valid)        state_txt="${GREEN}valid${NC}" ;;
    rate-limited) state_txt="${YELLOW}valid, but the core quota is exhausted${NC}" ;;
  esac
  if [ -n "$scopes" ]; then
    scopes_txt="$scopes"
  elif [ "$core_left" = "0" ]; then
    scopes_txt="${DIM}not checked (core quota exhausted)${NC}"
  else
    scopes_txt="${DIM}not reported (fine-grained token or GitHub App)${NC}"
  fi
  echo -e "  Account: ${BOLD}${login}${NC} ${DIM}(token from ${source})${NC}"
  echo -e "  Token:   ${state_txt}"
  echo -e "  Scopes:  ${scopes_txt}"
  echo ""

  local line bucket used remaining limit reset_at reset_in colour cell
  printf -v line '  %-22s %7s %9s %7s  %s' "BUCKET" "USED" "REMAINING" "LIMIT" "RESETS"
  echo -e "${BOLD}${line}${NC}"
  while IFS=$'\t' read -r bucket used remaining limit reset_at reset_in; do
    if [ "$remaining" -eq 0 ]; then colour="$RED"
    elif [ $((remaining * 10)) -lt "$limit" ]; then colour="$YELLOW"
    else colour="$GREEN"; fi
    printf -v cell '%9s' "$remaining"
    printf -v line '  %-22s %7s %s %7s' "$bucket" "$used" "${colour}${cell}${NC}" "$limit"
    if [ "$used" -eq 0 ]; then
      echo -e "${line}  ${DIM}-${NC}"
    else
      echo -e "${line}  $(jq -rn --arg t "$reset_at" '$t | fromdate | strflocaltime("%H:%M")') ${DIM}(in ${reset_in} min)${NC}"
    fi
  done < <(jq -r '.[] | [.bucket, .used, .remaining, .limit, .reset_at, .reset_in_min] | @tsv' <<<"$rows")
  return 0
}

# =============================================================================
# MAIN ENTRY POINT
# =============================================================================

main() {
  # Pre-process global flags
  local -a args=()
  for arg in "$@"; do
    case "$arg" in
      --no-color) disable_colors ;;
      *) args+=("$arg") ;;
    esac
  done
  set -- "${args[@]+"${args[@]}"}"

  if [ $# -eq 0 ]; then
    usage
    exit 0
  fi

  local command="$1"
  shift

  case "$command" in
    unstar)                cmd_unstar_main "$@" ;;
    clone-org)             cmd_clone_org_main "$@" ;;
    cleanup-forks|forks)   cmd_cleanup_forks_main "$@" ;;
    sync-forks)            cmd_sync_forks_main "$@" ;;
    cache-cleanup)         cmd_cache_cleanup_main "$@" ;;
    artifact-cleanup)      cmd_artifact_cleanup_main "$@" ;;
    run-cleanup)           cmd_run_cleanup_main "$@" ;;
    gist|gists)            cmd_gist_main "$@" ;;
    traffic)               cmd_traffic_main "$@" ;;
    notifications|notifs)  cmd_notifications_main "$@" ;;
    invite-cleanup)        cmd_invite_cleanup_main "$@" ;;
    org-audit)             cmd_org_audit_main "$@" ;;
    follow-audit|follow)   cmd_follow_audit_main "$@" ;;
    bulk-merge)            cmd_bulk_merge_main "$@" ;;
    backup)                cmd_backup_main "$@" ;;
    download|dl)           cmd_download_main "$@" ;;
    cleanup-branches)      cmd_cleanup_branches_main "$@" ;;
    archive-repos)         cmd_archive_repos_main "$@" ;;
    repo-audit|audit)      cmd_repo_audit_main "$@" ;;
    stats)                 cmd_stats_main "$@" ;;
    bulk-topic)            cmd_bulk_topic_main "$@" ;;
    workflow-status|ci)    cmd_workflow_status_main "$@" ;;
    sync-labels)           cmd_sync_labels_main "$@" ;;
    export-stars)          cmd_export_stars_main "$@" ;;
    rename-default-branch) cmd_rename_default_branch_main "$@" ;;
    secret-audit)          cmd_secret_audit_main "$@" ;;
    license-check)         cmd_license_check_main "$@" ;;
    dependabot-enable)     cmd_dependabot_enable_main "$@" ;;
    mirror)                cmd_mirror_main "$@" ;;
    release-cleanup)       cmd_release_cleanup_main "$@" ;;
    vulnerability-check)   cmd_vulnerability_check_main "$@" ;;
    branch-protection)     cmd_branch_protection_main "$@" ;;
    stale-issues)          cmd_stale_issues_main "$@" ;;
    bulk-settings)         cmd_bulk_settings_main "$@" ;;
    webhook-audit)         cmd_webhook_audit_main "$@" ;;
    cleanup-packages)      cmd_cleanup_packages_main "$@" ;;
    packages|pkgs)         cmd_packages_main "$@" ;;
    collaborator-audit)    cmd_collaborator_audit_main "$@" ;;
    repo-template)         cmd_repo_template_main "$@" ;;
    pr-cleanup)            cmd_pr_cleanup_main "$@" ;;
    activity-report)       cmd_activity_report_main "$@" ;;
    inbox|recap)           cmd_inbox_main "$@" ;;
    branches|branch-status) cmd_branches_main "$@" ;;
    status)                cmd_status_main "$@" ;;
    version|-V|--version)  echo "github-helpers v${VERSION}" ;;
    help|-h|--help)        usage ;;
    *)
      echo -e "${RED}Unknown command: ${command}${NC}" >&2
      echo "" >&2
      usage >&2
      exit 1
      ;;
  esac
}

main "$@"
