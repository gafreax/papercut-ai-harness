#!/bin/zsh
# Linear adapter — see trackers/README.md for the contract.
#
# Talks to Linear through the `linear` CLI (schpet/linear-cli, 4.x), which
# reads its API key from the login keyring: that is why this runs in the
# runner and never inside the agent sandbox. Every call passes --no-input, so
# a missing value fails instead of waiting for a prompt nobody will answer.
#
# Invoked as: linear.sh dump <run_dir> | linear.sh replay <run_dir> | linear.sh auth-check
# (auth-check: is the CLI logged in? Run the way every other call runs, so a
# preflight check cannot be steered by a .env either.)
# Configuration arrives through the environment, exported by bin/papercuts-daily.sh:
#   PC_TRACKER_TEAM (required), PC_TRACKER_LABEL, PC_TRACKER_PARENT,
#   PC_TRACKER_EMAIL (the owner: Linear identifies people by email),
#   PC_EXCLUDE_LABELS_JSON (JSON array; PC_EXCLUDE_LABELS, space separated, is
#   the fallback), PC_STATUS_IN_PROGRESS, PC_STATUS_IN_REVIEW, PC_REPO,
#   PC_LINEAR_VERSION (optional: the only CLI version accepted)
#
# Exit status of `dump`: 0, or 4 when Linear rejected the login, 5 when it
# could not be reached or rate limited the request, 1 for anything else — so
# the runner's hint can name the right cause.

set -uo pipefail
setopt EXTENDED_GLOB
zmodload -F zsh/stat b:zstat

verb="${1:-}"
run_dir="${2:-}"

usage() { print -r -- "usage: linear.sh <dump|replay> <run_dir> | linear.sh auth-check" >&2; exit 2; }
case "$verb" in
  auth-check) run_dir="" ;;
  dump|replay)
    [[ -n "$run_dir" ]] || usage
    [[ -d "$run_dir" ]] || mkdir -p "$run_dir" || exit 1
    run_dir="${run_dir:P}" ;;
  *) [[ -n "$verb" && -n "$run_dir" ]] || usage
     print -r -- "linear.sh: unknown verb '$verb'" >&2; exit 2 ;;
esac

# The log, the ledgers and parked.tsv are written by the replay into a
# directory the agents could write to: refuse to start, before anything is
# logged, if one of them is a symlink, not a regular file, or hard-linked.
if [[ "$verb" == replay ]]; then
  for f in jira-actions.log jira-actions.applied jira-actions.unknown parked.tsv; do
    p="$run_dir/$f"
    [[ -e "$p" || -L "$p" ]] || continue
    [[ -L "$p" || ! -f "$p" || "$(zstat +nlink -- "$p" 2>/dev/null)" != 1 ]] && { print -r -- "linear.sh: $p is a symlink, not a regular file, or hard-linked; refusing to write to it" >&2; exit 1; }  # guard:own-files
  done
fi

jlog() { print -r -- "[$(date +%H:%M:%S)] $*" | tee -a "$run_dir/jira-actions.log"; }
dry() { [[ "${PAPERCUTS_DRY_JIRA:-0}" == "1" ]]; }

# ---------------------------------------------------------------------------
# Running the CLIs
#
# The CLI loads `.env` and `.linear.toml` from the directory it runs in: a
# `.env` with LINEAR_GRAPHQL_ENDPOINT sends the API key to whatever host it
# names. The checkout is writable by the agents, so the CLI never runs there.
# It runs from a fixed, empty directory outside the sandbox's write paths,
# with an environment rebuilt from scratch (no LINEAR_*, GH_*, GIT_CONFIG_*
# inherited) and `.env` loading off. `gh` gets the same treatment, keeping
# only its own token.
# ---------------------------------------------------------------------------
STATE_DIR="$HOME/.local/state/papercuts"
LIN_CWD="$STATE_DIR/linear-cwd"
mkdir -p "$LIN_CWD" && chmod 700 "$STATE_DIR" "$LIN_CWD" 2>/dev/null
if [[ -L "$LIN_CWD" || ! -d "$LIN_CWD" || -n "$(ls -A "$LIN_CWD" 2>/dev/null)" ]]; then
  print -r -- "linear.sh: $LIN_CWD must be an empty directory (it is where the CLI runs, so nothing may configure it)" >&2; exit 1
fi
# Nothing above it may configure the CLI either: no .env or .linear.toml in
# any parent, no linear.toml where the CLI might look for a global one, and
# no git repository around it (the CLI reads repository settings).
d="$LIN_CWD"
while :; do
  for f in .env .linear.toml .git .jj; do
    [[ -e "$d/$f" || -L "$d/$f" ]] && { print -r -- "linear.sh: $d/$f could configure the CLI; remove it" >&2; exit 1; }  # guard:cwd-parents
  done
  [[ "$d" == / ]] && break
  d="${d:h}"
done
for f in "$LIN_CWD/linear.toml" "$LIN_CWD/.config/linear.toml" "$HOME/linear.toml" "$HOME/.config/linear.toml"; do
  [[ -e "$f" || -L "$f" ]] && { print -r -- "linear.sh: $f could configure the CLI; remove it" >&2; exit 1; }
done
LIN_TMP=$(mktemp -d "$STATE_DIR/run.XXXXXX") || exit 1
trap 'rm -rf "$LIN_TMP"' EXIT
LAST_ERR="$LIN_TMP/last-error"
: >"$LAST_ERR"

base_env=(HOME="$HOME" PATH="$PATH" USER="${USER:-}" LOGNAME="${LOGNAME:-}" TMPDIR="${TMPDIR:-/tmp}" LANG="${LANG:-en_US.UTF-8}")
LIN_ENV=($base_env LINEAR_IGNORE_ENV_FILE=1)
GH_ENV=($base_env)
for v in GH_TOKEN GITHUB_TOKEN GH_HOST GH_CONFIG_DIR; do
  [[ -n "${(P)v:-}" ]] && GH_ENV+=("$v=${(P)v}")
done

# Exit codes documented by `linear --help`.
cli_category() {
  case "$1:$2" in
    linear:2) print usage ;; linear:3) print not-found ;; linear:4) print auth ;;
    linear:5) print unavailable-or-rate-limited ;; linear:6) print hook-refused ;;
    gh:4) print auth ;; *) print other ;;
  esac
}
# <system> <verb> <key> <exit> <stderr file>: one structured line, to stderr,
# to the replay log, and to LAST_ERR so the caller's FAIL/REJECT can quote it.
cli_error() {
  local line="ERROR system=$1 verb='$2' key=${3:--} exit=$4 category=$(cli_category "$1" "$4") stderr='$(tr '\n\t' '  ' <"$5" | cut -c1-400)'"
  print -r -- "$line" >"$LAST_ERR"
  print -r -- "[$(date +%H:%M:%S)] $line" >&2
  [[ "$verb" == replay ]] && print -r -- "[$(date +%H:%M:%S)] $line" >>"$run_dir/jira-actions.log"
  return 0
}
clear_err() { : >"$LAST_ERR"; }
cause() { if [[ -s "$LAST_ERR" ]]; then sed 's/^ERROR //' "$LAST_ERR"; else print -r -- "${1:-no CLI error; unexpected response}"; fi; }
cli_verb() { local v="" a; for a in "$@"; do [[ "$a" =~ ^[a-z][a-z-]*$ ]] || break; v+="${v:+ }$a"; done; print -r -- "$v"; }
cli_key() { local a; for a in "$@"; do a="${a#id=}"; [[ "$a" =~ ^[A-Za-z][A-Za-z0-9]*-[0-9]+$ ]] && { print -r -- "$a"; return; }; done; }

lin() {
  local err="$LIN_TMP/stderr.$$.$RANDOM" rc
  ( cd "$LIN_CWD" && env -i "${LIN_ENV[@]}" linear --no-input "$@" ) 2>"$err"  # guard:scrub
  rc=$?
  (( rc == 0 )) || cli_error linear "$(cli_verb "$@")" "$(cli_key "$@")" $rc "$err"
  rm -f "$err"; return $rc
}
ghcli() {
  local err="$LIN_TMP/stderr.$$.$RANDOM" rc
  ( cd "$LIN_CWD" && env -i "${GH_ENV[@]}" gh "$@" ) 2>"$err"
  rc=$?
  (( rc == 0 )) || cli_error gh "$(cli_verb "$@")" "" $rc "$err"
  rm -f "$err"; return $rc
}
# Abort the dump, with the exit status the runner turns into a hint.
die() {
  local rc; rc=$(sed -n 's/.* exit=\([0-9]*\) .*/\1/p' "$LAST_ERR")
  print -r -- "linear.sh: $1${2:+ ($(cause))}" >&2
  case "$rc" in 4|5) exit "$rc" ;; *) exit 1 ;; esac
}

# The CLI's output is the authorisation list's only source, so its version is
# pinned: tracker.linear_version (PC_LINEAR_VERSION) is the only one accepted.
# Pair it with `brew pin linear`, so an upgrade is a decision, not a surprise.
cli_version=$( ( cd "$LIN_CWD" && env -i "${LIN_ENV[@]}" linear --version ) 2>/dev/null | awk '{print $NF}')
if [[ -n "${PC_LINEAR_VERSION:-}" ]]; then
  [[ "$cli_version" == "$PC_LINEAR_VERSION" ]] || { print -r -- "linear.sh: the linear CLI is version '${cli_version:-unknown}', but tracker.linear_version says $PC_LINEAR_VERSION; refusing to run (install that version, or update the config after checking the new one)" >&2; exit 1; }  # guard:version
else
  print -r -- "linear.sh: warning: tracker.linear_version is not set; running with linear ${cli_version:-unknown} unchecked" >&2
fi

if [[ "$verb" == auth-check ]]; then
  lin auth whoami >/dev/null
  exit $?
fi

[[ -n "${PC_TRACKER_TEAM:-}" ]] || { print -r -- "linear.sh: tracker.scope.team is not set (the team key, e.g. ABC)" >&2; exit 1; }
[[ -n "${PC_TRACKER_LABEL:-}${PC_TRACKER_PARENT:-}" ]] \
  || { print -r -- "linear.sh: set tracker.scope.label or tracker.scope.parent, or the whole team is in scope" >&2; exit 1; }

# One issue as `issue view` returns it, without comments.
item_json() { lin issue view "$1" --json --no-comments --no-download --no-pager; }

# Every comment, resolved threads included, as [{id, author, created, body}]
# oldest first. `issue view` drops resolved threads by default — exactly where
# an answered question ends up — so read `comment list` and sort it here.
item_comments() {
  local raw; raw=$(lin issue comment list "$1" --json --no-pager) || return 1
  jq -ce '
    if type != "array" then error("not an array") else . end
    | sort_by(.createdAt)
    | map({id, user_id: (.user.id // null), author: (.user.displayName // .user.name // .externalUser.name // .botActor.name // "unknown"),
           created: .createdAt, body: (.body // "")})' <<<"$raw" 2>/dev/null
}

# An issue's last activity: Linear does not bump updatedAt for a new
# comment, so a human reply would leave a parked item parked. The later of
# updatedAt and the newest comment. dump and replay compute it the same way,
# from the same two commands, because park_filter compares them as strings.
activity_of() { jq -nr --arg u "$1" --argjson c "$2" '[$u] + [$c[].created] | max'; }
item_activity() { local u c; u=$(item_json "$1" | jq -er '.updatedAt') || return 1; c=$(item_comments "$1") || return 1; activity_of "$u" "$c"; }

# ---------------------------------------------------------------------------
# People are compared by user id, never by name. The CLI's `name` is the full
# name, and `issue view` carries no ids at all. The team's member list has
# email, id and profile URL, so the owner is resolved there once, from
# tracker.owner.tracker_email; an issue's assignee and creator ids come from
# a read-only GraphQL query. An unreadable member list is an error, never an
# empty team.
# ---------------------------------------------------------------------------
MEMBERS_ERR=""
if ! MEMBERS=$(lin team members "$PC_TRACKER_TEAM" --json) || ! jq -e 'type == "array"' <<<"$MEMBERS" >/dev/null 2>&1; then
  MEMBERS_ERR="the member list of team $PC_TRACKER_TEAM is unreadable: $(cause)"
  MEMBERS='[]'
fi
member_field() { jq -r --arg by "$1" --arg v "$2" --arg f "$3" 'map(select(.[$by] == $v)) | .[0][$f] // empty' <<<"$MEMBERS"; }
OWNER_ID=$(member_field email "${PC_TRACKER_EMAIL:-}" id)
# The user this CLI is logged in as: the author of the comments it posts.
ME_ID=$(jq -r 'map(select(.isMe == true)) | .[0].id // empty' <<<"$MEMBERS")
item_people() { lin api 'query($id: String!) { issue(id: $id) { assignee { id } creator { id } } }' --variable "id=$1" | jq -ce '.data.issue // error("no issue")' 2>/dev/null; }
item_assignee_id() { local p; p=$(item_people "$1") || return 1; jq -r '.assignee.id // ""' <<<"$p"; }
item_creator_id() { local p; p=$(item_people "$1") || return 1; jq -r '.creator.id // ""' <<<"$p"; }

landed() { [[ -n "$2" && "$1" == "$2" ]]; }
# Assign to the owner and confirm by reading back: 0 landed, 1 did not, 2 the
# write reported success but the read-back failed (unknown). A failed write
# whose read-back also fails is 1: retryable. WRITE_CAUSE keeps the write's
# own error. Used by the dump and by the `assign` verb.
assign_owner() { local now w; clear_err; lin issue update "$1" --assignee "$PC_TRACKER_EMAIL" >/dev/null; w=$?; WRITE_CAUSE=$(cause 'the CLI reported no error'); now=$(item_assignee_id "$1") || return $(( w == 0 ? 2 : 1 )); landed "$OWNER_ID" "$now"; }

# Excluded labels: a JSON array, because a Linear label can contain spaces.
EXCLUDE_JSON="${PC_EXCLUDE_LABELS_JSON:-}"
if ! jq -e 'type == "array" and all(.[]; type == "string")' <<<"$EXCLUDE_JSON" >/dev/null 2>&1; then
  EXCLUDE_JSON=$(print -rl -- ${=PC_EXCLUDE_LABELS:-} | jq -R 'select(. != "")' | jq -sc .)
fi
hitl_label=$(jq -r '.[0] // empty' <<<"$EXCLUDE_JSON")

# What makes a candidate eligible apart from its assignee, shared by the
# dump's assign and its eligibility so the two cannot drift: an open state
# (an allow-list of state types: the workflow also has `duplicate`) and none
# of the excluded labels. Linear compares label names without case, so do we.
# Needs `--argjson ex "$EXCLUDE_JSON"`.
OPEN_NOT_EXCLUDED='def open_not_excluded:
  ($ex | map(ascii_downcase)) as $exclude
  | select(.state_type as $s | ["triage", "backlog", "unstarted", "started"] | index($s))
  | select([.labels[] | ascii_downcase | . as $l | $exclude | index($l)] | all(. == null));'

# Linear priority: 0 none, 1 urgent … 4 low. Names for the agents, ranks for
# the order of eligible.txt; none sorts after low.
PRIORITY_NAME='{"0":"None","1":"Urgent","2":"High","3":"Medium","4":"Low"}'

# --------------------------------------------------------------------------
# dump
# --------------------------------------------------------------------------
if [[ "$verb" == "dump" ]]; then
  mkdir -p "$run_dir/issues"

  [[ -z "$MEMBERS_ERR" ]] || die "$MEMBERS_ERR"
  # Without the owner's id, nobody's items can be told from the owner's.
  [[ -n "$OWNER_ID" ]] || die "${PC_TRACKER_EMAIL:-tracker.owner.tracker_email (unset)} is not a member of team $PC_TRACKER_TEAM"

  # The CLI returns 50 issues unless told otherwise: without `--limit all`, a
  # busy label silently loses whatever sorts past the first page.
  query=(issue query --team "$PC_TRACKER_TEAM" --json --limit all --no-pager)
  [[ -n "${PC_TRACKER_LABEL:-}" ]] && query+=(--label "$PC_TRACKER_LABEL")
  raw=$(lin $query) || die "issue query failed" cause
  jq -e 'type == "array"' <<<"$raw" >/dev/null 2>&1 || die "issue query did not return a JSON array"

  # The CLI's JSON is the only thing between us and a wrong authorisation
  # list: an item without its state type, team or a usable assignee would be
  # silently misjudged, so a changed shape stops the run instead.
  bad=$(jq '[.[] | select((.identifier | type) != "string" or (.state.type | type) != "string" or (.team.key | type) != "string"
                          or (.assignee != null and (.assignee.id | type) != "string"))] | length' <<<"$raw")
  (( bad == 0 )) || die "$bad item(s) from issue query lack identifier, state.type, team.key or assignee.id: the CLI's output changed"  # guard:shape

  # scope.parent: only that issue's sub-issues. `issue query` cannot filter on
  # a parent, but the parent's view lists its children.
  if [[ -n "${PC_TRACKER_PARENT:-}" ]]; then
    pjson=$(item_json "$PC_TRACKER_PARENT") || die "cannot read $PC_TRACKER_PARENT" cause
    children=$(jq -ce '[.children[]?.identifier]' <<<"$pjson") || die "cannot read the sub-issues of $PC_TRACKER_PARENT"
    raw=$(jq -c --argjson ch "$children" 'map(select(.identifier as $k | $ch | index($k)))' <<<"$raw")
  fi

  # Team and label are the CLI's filters, checked again here because this
  # list is what the agents are allowed to touch. Linear matches both
  # without case.
  jq --arg t "$PC_TRACKER_TEAM" --arg l "${PC_TRACKER_LABEL:-}" '
    ($t | ascii_downcase) as $t | ($l | ascii_downcase) as $l
    | map(select((.team.key | ascii_downcase) == $t)
          | select($l == "" or any(.labels[]?; (.name | ascii_downcase) == $l))
          | {key: .identifier, summary: .title, status: .state.name, state_type: .state.type,
             assignee: (.assignee.displayName // .assignee.name // null), assignee_id: (.assignee.id // null),
             labels: [.labels[]?.name], url, priority})' \
    <<<"$raw" >"$run_dir/candidates.json" || die "cannot write candidates.json"
  if [[ "$(jq length <<<"$raw")" != 0 && "$(jq length "$run_dir/candidates.json")" == 0 ]]; then
    die "issue query returned items, but none is in team $PC_TRACKER_TEAM${PC_TRACKER_LABEL:+ with label $PC_TRACKER_LABEL}: the CLI's output changed"
  fi

  # Unassigned items in scope are the owner's to take, as in the Jira adapter:
  # assign them now, so the board says who owns them before any run picks one
  # up. Only items that are otherwise eligible (open, no excluded label), and
  # only once a fresh read confirms nobody took it meanwhile. A failed assign
  # leaves the item unassigned, and still eligible, as in jira.sh.
  owner_name=$(member_field id "$OWNER_ID" displayName)
  set_candidate() { # <key> <assignee id> <display name>
    jq --arg k "$1" --arg id "$2" --arg name "$3" \
      'map(if .key == $k then .assignee = $name | .assignee_id = $id else . end)' \
      "$run_dir/candidates.json" >"$run_dir/candidates.json.tmp" && mv "$run_dir/candidates.json.tmp" "$run_dir/candidates.json"
  }
  for key in $(jq -r --argjson ex "$EXCLUDE_JSON" "$OPEN_NOT_EXCLUDED"'
      .[] | select(.assignee_id == null) | open_not_excluded | .key' "$run_dir/candidates.json"); do
    clear_err
    if ! now=$(item_assignee_id "$key"); then
      print -r -- "linear.sh: could not confirm $key is unassigned, so not assigning it ($(cause))" >&2; continue
    fi
    [[ -n "$now" ]] && { print -r -- "linear.sh: $key was assigned meanwhile; leaving it alone" >&2; set_candidate "$key" "$now" "$(member_field id "$now" displayName)"; continue; }  # guard:reconfirm
    # A rehearsal writes nothing to the tracker, this included; the item
    # still counts as assigned so it sees the same candidates a real run would.
    if dry; then
      print -r -- "dry: would assign $key to $PC_TRACKER_EMAIL (unassigned)"
      set_candidate "$key" "$OWNER_ID" "$owner_name"
    elif assign_owner "$key"; then
      print -r -- "assigned $key to $PC_TRACKER_EMAIL (was unassigned)"
      set_candidate "$key" "$OWNER_ID" "$owner_name"
    else
      print -r -- "linear.sh: could not assign $key to $PC_TRACKER_EMAIL ($(cause 'the assignee did not change'))" >&2
    fi
  done

  # Eligible = open, none of the excluded labels, unassigned or the owner's.
  # Ordered by priority, highest first; `sort_by` is stable, so items of equal
  # priority keep the tracker's order. This file is the authorisation list
  # `replay` validates against.
  jq -r --arg owner "$OWNER_ID" --argjson ex "$EXCLUDE_JSON" "$OPEN_NOT_EXCLUDED"'
    map(open_not_excluded | select(.assignee_id == null or .assignee_id == $owner))
    | sort_by(if (.priority // 0) >= 1 and (.priority // 0) <= 4 then .priority else 9 end)
    | .[].key' "$run_dir/candidates.json" >"$run_dir/eligible.txt" || die "cannot write eligible.txt"

  : >"$run_dir/updated.tsv"
  while read -r key; do
    [[ -z "$key" ]] && continue
    # The contract promises the description *and* the comments. A missing
    # one is not "nothing to say": abort rather than let an agent re-ask an
    # item whose answer it never saw.
    clear_err
    item=$(item_json "$key") && jq -e 'type == "object"' <<<"$item" >/dev/null 2>&1 || die "could not read $key" cause
    comments=$(item_comments "$key") || die "could not read the comments of $key" cause
    jq --argjson c "$comments" --argjson pn "$PRIORITY_NAME" '{
        key: .identifier, summary: .title, description: (.description // ""),
        status: .state.name, assignee: (.assignee.displayName // .assignee.name // null), labels: [.labels[]?.name],
        priority: ($pn[(.priority // 0) | tostring] // "None"), url,
        parent: (.parent.identifier // null), children: [.children[]?.identifier],
        updated: .updatedAt, comments: ($c | map(del(.id, .user_id)))}' <<<"$item" >"$run_dir/issues/$key.json" \
      || die "could not write the dump of $key"
    upd=$(jq -r '.updatedAt // empty' <<<"$item")
    if [[ -n "$upd" ]]; then
      print -r -- "$key"$'\t'"$(activity_of "$upd" "$comments")" >>"$run_dir/updated.tsv"
    else
      print -r -- "linear.sh: could not read the last update of $key" >&2
    fi
  done <"$run_dir/eligible.txt"

  print -r -- "$(wc -l <"$run_dir/eligible.txt" | tr -d ' ') eligible"
  exit 0
fi

# --------------------------------------------------------------------------
# replay
# --------------------------------------------------------------------------

[[ -f "$run_dir/eligible.txt" ]] || { print -r -- "linear.sh: no eligible.txt in $run_dir" >&2; exit 1; }


# Guards, one line each. Checked before any CLI call: the CLI also takes URLs,
# `@git` and `@jj` as issue references, so a key must never reach it
# unvalidated. Key-shaped first: grep reads a pattern with a newline in it as
# several patterns, and "<any URL>\nABC-1" would match on its second line.
is_eligible() { [[ "$1" =~ ^[A-Za-z][A-Za-z0-9]*-[0-9]+$ ]] && grep -qxF -- "$1" "$run_dir/eligible.txt"; }

# ---------------------------------------------------------------------------
# Files the agents name (body_file) and files this replay writes live in the
# run dir, which the agents can write to. A path is resolved ONCE, every check
# runs on the resolved path, and only that path is read afterwards: checking
# the raw path and reading a re-resolved one can be steered by a symlinked
# directory (`comments/d/../pipe`) to a FIFO, and the replay hangs holding the
# run lock. Resolved with `:P` (realpath), not `:A`: `:A` drops `d/..`
# lexically before following symlinks, so it names a different file than the
# kernel would open. Each check is one line, so a test can remove it and see
# the suite notice.
# ---------------------------------------------------------------------------
MAX_BODY_BYTES=65536
# <raw path>: on success BODY is the resolved path; on failure BODY_WHY says why.
body_check() {
  local raw="$1" p="${1:P}" n
  BODY="" BODY_WHY=""
  [[ -n "$raw" ]] || { BODY_WHY="no body_file"; return 1; }
  [[ "$p" == "$run_dir"/* ]] || { BODY_WHY="outside the run dir"; return 1; }  # guard:prefix
  [[ -f "$p" ]] || { BODY_WHY="missing or not a regular file"; return 1; }  # guard:regular
  n=$(zstat +nlink -- "$p" 2>/dev/null); (( ${n:-0} == 1 )) || { BODY_WHY="has ${n:-?} hard links"; return 1; }  # guard:nlink
  n=$(zstat +size -- "$p" 2>/dev/null); (( ${n:-0} <= MAX_BODY_BYTES )) || { BODY_WHY="larger than $MAX_BODY_BYTES bytes"; return 1; }  # guard:size
  BODY="$p"
}
body_reject() { print -r -- "body_file '$1' (resolved '${1:P}') rejected: $BODY_WHY"; }

# <subdir>: a directory of the run dir this replay writes into. Refused when
# it is a symlink or not a directory, so a write cannot be sent elsewhere.
own_dir() {
  local d="$run_dir/$1"
  [[ ! -L "$d" ]] || return 1  # guard:own-dir-symlink
  [[ -d "$d" ]] || mkdir "$d" 2>/dev/null || return 1
  [[ -d "$d" ]]
}
# <subdir> <name>: stdin into <subdir>/<name> through a fresh temp file and a
# rename, which replaces whatever entry is there instead of writing through
# it. Prints the path written.
own_write() {
  local d="$run_dir/$1" target="$run_dir/$1/$2" tmp
  own_dir "$1" || return 1
  [[ ! -d "$target" ]] || return 1
  tmp=$(mktemp "$d/.tmp.XXXXXX") || return 1
  cat >"$tmp" && mv -f "$tmp" "$target" || { rm -f "$tmp"; return 1; }
  print -r -- "$target"
}

# ---------------------------------------------------------------------------
# Agent-written text is Linear Markdown, where a member's profile URL is a
# mention that notifies them, and so is a `<user id=…>` tag. The only
# mentions a run may make are the ones `ask` adds itself (owner, reporter),
# so both are stripped from whatever an agent wrote, and the rest is posted.
# A link counts when, once decoded (percent-escapes, numeric and common
# named HTML entities, backslashes, case), its host is linear.app and one of
# its path segments is exactly `profiles`: an issue whose slug merely says
# "profiles" stays. Stripping repeats until nothing matches, so removing one
# piece cannot join two others into a new link.
# ---------------------------------------------------------------------------
decode_text() {
  local s="$1" prev
  # Only ASCII code points are decoded: the pattern is ASCII, and anything
  # else can produce bytes a matcher refuses.
  repeat 5; do
    prev="$s"
    s=${s//(#b)%([0-7][0-9A-Fa-f])/${(#):-0x$match[1]}}
    s=${s//(#b)\&\#[xX]0#([0-7][0-9A-Fa-f]|[0-9A-Fa-f])\;/${(#):-0x$match[1]}}
    s=${s//(#b)\&\#0#([0-9]|[1-9][0-9]|1[01][0-9]|12[0-7])\;/${(#)match[1]}}
    s=${s//(#i)\&period\;/.}; s=${s//(#i)\&sol\;//}; s=${s//(#i)\&colon\;/:}; s=${s//(#i)\&tab\;/ }; s=${s//(#i)\&newline\;/ }; s=${s//(#i)\&amp\;/&}; s=${s//(#i)\&num\;/#}; s=${s//(#i)\&percnt\;/%}; s=${s//(#i)\&lt\;/<}; s=${s//(#i)\&gt\;/>}  # guard:named-entities
    [[ "$s" == "$prev" ]] && break
  done
  print -r -- "${(L)s//\\/}"
}
is_profile_url() { # <one whitespace-free token>
  local s rest seg
  local -a segs
  s=$(decode_text "$1"); s="${s//[[:space:]]/}"
  while [[ "$s" == *linear.app* ]]; do
    rest="${s#*linear.app}"; s="$rest"
    rest="${rest##:[0-9]#}"
    [[ "$rest" == /* ]] || continue
    rest="${rest%%[\)\]\>\<\"\'\?\#]*}"
    segs=(${(s:/:)rest})
    for seg in $segs; do [[ "$seg" == profiles ]] && return 0; done  # guard:segment
  done
  return 1
}
# The tag form only: `<user id=…>`, any case and spacing. `<User[]>` or a
# `<UserMenu>` component is code, not a mention.
USER_TAG='(#i)\<[[:space:]]#user[[:space:]]##id[[:space:]]#=[^>'$'\n'']#(\>|)'
# <text>: REPLY is the text without profile links and user tags; STRIPPED
# lists what went. Sets variables instead of printing, so the caller can log
# STRIPPED: a $(…) would lose it.
strip_mentions() {
  local text="$1" prev out rest tok norm
  STRIPPED=()
  repeat 10; do
    prev="$text"
    norm=$(decode_text "$text")
    [[ "${norm//[[:space:]]/}" == *linear.app* || "$norm" == *\<[[:space:]]#user[[:space:]]##id* ]] || break
    while [[ "$text" == (#b)(*)(${~USER_TAG})(*) ]]; do  # guard:user-tag
      STRIPPED+=("$match[2]"); text="$match[1]$match[4]"
    done
    out=""; rest="$text"
    while [[ -n "$rest" ]]; do
      if [[ "$rest" == (#b)([[:space:]]##)(*) ]]; then
        out+="$match[1]"; rest="$match[2]"
      else
        [[ "$rest" == (#b)([^[:space:]]##)(*) ]]
        tok="$match[1]"; rest="$match[2]"
        if is_profile_url "$tok"; then STRIPPED+=("$tok"); else out+="$tok"; fi
      fi
    done
    text="$out"
    [[ "$text" == "$prev" ]] && break
  done
  REPLY="$text"
}

status_allowed() { [[ -n "$1" && ( "$1" == "${PC_STATUS_IN_PROGRESS:-}" || "$1" == "${PC_STATUS_IN_REVIEW:-}" ) ]]; }
# Anchored at both ends, digits only: `pull/42/../../x` would pass a glob, and
# the code host normalises it back to PR 42.
pr_url_ok() { [[ "$1" =~ ^https://github\.com/"$PC_REPO"/pull/[0-9]+$ ]]; }

# ---------------------------------------------------------------------------
# The exit code is not evidence: confirm every write by reading the item back.
# A read-back that itself fails proves nothing either way: the action is
# UNKNOWN, recorded in jira-actions.unknown and held from automatic retry
# until a human has checked the item and removed the line.
# ---------------------------------------------------------------------------
item_status()   { item_json "$1" | jq -er '.state.name'; }
item_labels()   { item_json "$1" | jq -er '[.labels[]?.name] | join("\n")'; }
# Fails, rather than printing nothing, when the item cannot be read: an empty
# "before" would make an existing sub-issue look new.
item_children() { item_json "$1" | jq -er 'if type == "object" then [.children[]?.identifier] | join("\n") else error("unreadable") end'; }
item_related()  { lin api 'query($id: String!) { issue(id: $id) { relations { nodes { type relatedIssue { identifier } } } inverseRelations { nodes { type issue { identifier } } } } }' --variable "id=$1" \
                    | jq -er --arg r "$2" '.data.issue | ([.relations.nodes[] | select(.type == "related" and .relatedIssue.identifier == $r)] + [.inverseRelations.nodes[] | select(.type == "related" and .issue.identifier == $r)]) | length > 0'; }

# Comments are confirmed by content, not by count: a new comment whose text is
# the posted text, URLs left out (Linear turns a profile URL into a mention
# and bare issue URLs into links). Linear may re-serialise the Markdown, so a
# single new comment written by this CLI's own user counts too. 0 posted,
# 1 nothing new, 2 something new that is not ours (or the read-back failed),
# 3 the comments could not be read before posting.
NORMALISE='gsub("https?://[^[:space:]]+"; "") | gsub("[[:space:]]+"; " ") | sub("^ "; "") | sub(" $"; "")'
post_comment() { # <key> <file>
  local before after
  clear_err
  local w
  before=$(item_comments "$1") || return 3
  clear_err
  lin issue comment add "$1" --body-file "$2" --yes >/dev/null
  w=$?; WRITE_CAUSE=$(cause 'the CLI reported no error')
  # A comment is not safe to repeat: even after a failed write, a read-back
  # that fails leaves it UNKNOWN (an exit 5 "may still have taken effect").
  after=$(item_comments "$1") || return 2  # guard:comment-unknown
  jq -n --argjson b "$before" --argjson a "$after" --rawfile body "$2" --arg me "$ME_ID" '
    ($b | map(.id)) as $old | [$a[] | select(.id as $i | $old | index($i) | not)] as $new
    | if ($new | length) == 0 then 1
      elif any($new[]; (.body | '"$NORMALISE"') == ($body | '"$NORMALISE"')) then 0
      elif $me != "" and ($new | length) == 1 and $new[0].user_id == $me then 0
      else 2 end' | read -r verdict
  return ${verdict:-2}
}

# ---------------------------------------------------------------------------
# A replay must be repeatable: `--replay-only` re-runs a directory whose queue
# still holds the lines that already landed. The ledger holds one hash per
# action CONFIRMED on the tracker (never a rejected or failed one, which must
# stay retryable). The hash covers the queued line *and* its body file: an
# agent that rewrites the body and queues the same line is asking for a new
# comment.
# ---------------------------------------------------------------------------
applied_ledger="$run_dir/jira-actions.applied"
unknown_ledger="$run_dir/jira-actions.unknown"
# The body is read only once it has passed body_check; a rejected one is not
# read at all (it could be a FIFO), and its action is rejected below anyway.
action_id() {
  local body_file; body_file=$(jq -r '.body_file // empty' <<<"$1" 2>/dev/null)
  { print -r -- "$1"; [[ -n "$body_file" ]] && body_check "$body_file" && cat -- "$BODY"; } | shasum -a 256 | cut -d' ' -f1
}
already_applied() { [[ -f "$applied_ledger" ]] && grep -qxF -- "$1" "$applied_ledger"; }
mark_applied() { dry || print -r -- "$1" >>"$applied_ledger"; }
held() { [[ -f "$unknown_ledger" ]] && grep -qxF -- "$1" "$unknown_ledger"; }
unknown() { # <id> <what>
  jlog "UNKNOWN $2 — the read-back failed ($(cause)); verify on the tracker by hand, then delete line $1 from jira-actions.unknown to let a replay retry it"
  dry || print -r -- "$1" >>"$unknown_ledger"
}

# Keys this replay really commented on, and keys an agent queued work for:
# see the end of the loop.
typeset -A commented worked
# Park bookkeeping for an action that is not executed now (already applied,
# or held). Only an eligible key may enter it: parked.tsv is read by the
# runner, and a ledger line is no authorisation.
book() {
  is_eligible "$2" || return 0  # guard:skip-eligible
  case "$1" in
    comment|ask) commented[$2]=1 ;;
    assign|transition) worked[$2]=1 ;;
  esac
}
: >"$run_dir/parked.tsv"

setopt NULL_GLOB
for f in "$run_dir"/jira-actions/*.jsonl; do
  while read -r line; do
    [[ -z "$line" ]] && continue
    if ! action=$(jq -r '.action // empty' <<<"$line" 2>/dev/null); then
      jlog "REJECT (unparseable): $line"
      continue
    fi
    key=$(jq -r '.key // empty' <<<"$line")

    id=$(action_id "$line")
    if already_applied "$id"; then
      jlog "SKIP $action $key (already applied by an earlier replay of this run)"
      book "$action" "$key"
      continue
    fi
    if held "$id"; then
      jlog "HOLD $action $key: an earlier replay could not confirm it (see the UNKNOWN line); verify by hand and delete line $id from jira-actions.unknown to retry"
      # A held assign or transition still means work on the item, so a
      # comment that did land must not get it parked. A held comment or ask
      # is not known to have landed, so it does not park the item either.
      [[ "$action" == assign || "$action" == transition ]] && book "$action" "$key"  # guard:hold-book
      continue
    fi

    case "$action" in
      comment)
        body_file=$(jq -r '.body_file // empty' <<<"$line")
        is_eligible "$key" || { jlog "REJECT comment: '$key' not eligible"; continue; }
        body_check "$body_file" || { jlog "REJECT comment on $key: $(body_reject "$body_file")"; continue; }
        # Post a private copy: what is checked is exactly what is sent.
        strip_mentions "$(<"$BODY")"; clean="$REPLY"
        (( ${#STRIPPED} )) && jlog "STRIP from the comment on $key (only ask may mention people): ${(j:, :)STRIPPED}"
        post_file=$(print -r -- "$clean" | own_write posted "$id.md") \
          || { jlog "FAIL comment $key: cannot write the copy to post (posted/ is not a plain directory)"; continue; }
        if dry; then jlog "DRY: comment $key from $post_file"; continue; fi
        post_comment "$key" "$post_file"
        case $? in
          0) jlog "OK comment $key"; mark_applied "$id"; commented[$key]=1 ;;
          1) jlog "FAIL comment $key (no new comment: $WRITE_CAUSE)" ;;
          3) jlog "FAIL comment $key (cannot read the comments before posting, so nothing was posted: $(cause))" ;;
          *) unknown "$id" "comment $key" ;;
        esac
        ;;

      ask)
        # Questions only a human can answer before an agent can take the item:
        # one comment that mentions the owner (and the reporter, when that is
        # someone else on the team), then the hitl label, so the next runs
        # leave the item alone until a human answers and removes it.
        is_eligible "$key" || { jlog "REJECT ask: '$key' not eligible"; continue; }
        if ! jq -e '(.questions | type == "array" and length >= 1 and length <= 5)
                    and all(.questions[]; type == "string" and length > 0 and length <= 800)' \
               <<<"$line" >/dev/null 2>&1; then
          jlog "REJECT ask on $key: questions must be 1 to 5 non-empty strings"; continue
        fi
        if [[ -z "$hitl_label" ]]; then
          jlog "REJECT ask on $key: no exclude label configured, so nothing would stop the next run from asking again"; continue
        fi
        questions=$(jq -r '.questions | to_entries[] | "\(.key + 1). \(.value | gsub("\n"; " "))"' <<<"$line")
        strip_mentions "$questions"; questions="$REPLY"
        (( ${#STRIPPED} )) && jlog "STRIP from the questions on $key (the adapter adds the mentions itself): ${(j:, :)STRIPPED}"
        [[ -z "$MEMBERS_ERR" ]] || { jlog "FAIL ask $key: $MEMBERS_ERR"; continue; }
        # A member's profile URL is how Linear writes a mention: pasted bare
        # it notifies them; `@name` and `[name](url)` stay plain text.
        owner_url=$(member_field id "$OWNER_ID" url)
        if [[ -z "$owner_url" ]]; then
          jlog "REJECT ask on $key: ${PC_TRACKER_EMAIL:-tracker.owner.tracker_email} is not a member of team $PC_TRACKER_TEAM, so the owner cannot be mentioned"; continue
        fi
        mentions=("$owner_url")
        clear_err
        if ! reporter=$(item_creator_id "$key"); then
          jlog "FAIL ask $key: cannot read who reported it ($(cause))"; continue
        fi
        if [[ -n "$reporter" && "$reporter" != "$OWNER_ID" ]]; then
          reporter_url=$(member_field id "$reporter" url)
          [[ -n "$reporter_url" ]] && mentions+=("$reporter_url")
        fi
        if ! body_file=$({
              print -r -- "${(j: :)mentions} questions before an agent can pick this up. Labelled $hitl_label, so the daily paper-cut run skips it until they are answered:"
              print
              print -r -- "$questions"
              print
              print -r -- "Once answered, remove the $hitl_label label: the next run will pick it up or split it into smaller issues."
            } | own_write asks "$key.md"); then
          jlog "FAIL ask $key: cannot write the question comment (asks/ is not a plain directory)"; continue
        fi

        if dry; then
          jlog "DRY: ask $key — comment mentioning ${#mentions} member(s), then label $hitl_label"
          continue
        fi
        post_comment "$key" "$body_file"
        case $? in
          0) ;;
          1) jlog "FAIL ask $key (no new comment: $WRITE_CAUSE)"; continue ;;
          3) jlog "FAIL ask $key (cannot read the comments before posting, so nothing was posted: $(cause))"; continue ;;
          *) unknown "$id" "ask $key"; continue ;;
        esac
        jlog "OK ask $key (comment mentions ${#mentions} member(s))"
        commented[$key]=1
        # Recorded before the label: a failed label must not make a retry post
        # the questions a second time.
        mark_applied "$id"

        # --add-label, never --label: that one replaces the whole label set.
        clear_err
        lin issue update "$key" --add-label "$hitl_label" >/dev/null
        if ! labels_now=$(item_labels "$key"); then
          jlog "UNKNOWN label $key +$hitl_label — the read-back failed ($(cause)); check the label by hand"
        elif print -r -- "$labels_now" | grep -qixF -- "$hitl_label"; then
          jlog "OK label $key +$hitl_label"
        else
          jlog "FAIL label $key +$hitl_label (the questions are posted, but the next run will judge it again: $(cause 'the CLI reported no error'))"
        fi
        ;;

      assign)
        # Only ever to the owner: an `assignee` field in the queue is ignored.
        is_eligible "$key" || { jlog "REJECT assign: '$key' not eligible"; continue; }
        [[ -z "$MEMBERS_ERR" ]] || { jlog "FAIL assign $key: $MEMBERS_ERR"; continue; }
        [[ -n "$OWNER_ID" ]] || { jlog "REJECT assign $key: ${PC_TRACKER_EMAIL:-tracker.owner.tracker_email} is not a member of team $PC_TRACKER_TEAM"; continue; }
        worked[$key]=1
        if dry; then jlog "DRY: assign $key to $PC_TRACKER_EMAIL"; continue; fi
        # Read first: if the tracker cannot be read now, nothing is written,
        # and a read-back failure later can be told apart from a write failure.
        clear_err
        if ! item_assignee_id "$key" >/dev/null; then
          jlog "FAIL assign $key (cannot read it before writing, so nothing was written: $(cause))"; continue
        fi
        assign_owner "$key"
        case $? in
          0) jlog "OK assign $key -> owner"; mark_applied "$id" ;;
          2) unknown "$id" "assign $key" ;;
          *) jlog "FAIL assign $key (the assignee is not the owner: $WRITE_CAUSE)" ;;
        esac
        ;;

      transition)
        want=$(jq -r '.status // empty' <<<"$line")
        pr=$(jq -r '.pr // empty' <<<"$line")
        is_eligible "$key" || { jlog "REJECT transition: '$key' not eligible"; continue; }
        # Marked before the status is validated: a rejected transition still
        # means an agent believed there was work on this item.
        worked[$key]=1

        # Two allowed destinations, and nothing else: a run can never mark an
        # item Done, reopen one, or invent a status.
        if ! status_allowed "$want"; then
          jlog "REJECT transition $key: status '$want' not allowed (only '${PC_STATUS_IN_PROGRESS:-none}' and '${PC_STATUS_IN_REVIEW:-none}')"; continue
        fi
        if [[ "$want" == "${PC_STATUS_IN_REVIEW:-}" ]]; then
          # A review transition is a claim that a pull request exists: check it.
          if [[ -z "$pr" ]]; then
            jlog "REJECT transition $key -> $want: no pr field, and this status is only reachable with a pull request"; continue
          fi
          if ! pr_url_ok "$pr"; then
            jlog "REJECT transition $key -> $want: pr '$pr' is not a pull request URL under $PC_REPO"; continue
          fi
          if dry; then
            jlog "DRY: would verify $pr before transitioning $key -> $want"
          else
            clear_err
            pr_state=$(ghcli pr view "$pr" --json state --jq '.state')
            if [[ -z "$pr_state" ]]; then
              jlog "REJECT transition $key -> $want: $pr does not exist or is unreadable ($(cause))"; continue
            fi
            if [[ "$pr_state" != "OPEN" && "$pr_state" != "MERGED" ]]; then
              jlog "REJECT transition $key -> $want: $pr is $pr_state"; continue
            fi
            jlog "verified $pr is $pr_state"
          fi
        fi

        if dry; then jlog "DRY: transition $key -> $want"; continue; fi
        clear_err
        if ! was=$(item_status "$key"); then
          jlog "FAIL transition $key -> $want (cannot read it before writing, so nothing was written: $(cause))"; continue
        fi
        clear_err
        lin issue update "$key" --state "$want" >/dev/null
        wrc=$?
        update_cause=$(cause 'the CLI reported no error')
        if ! now=$(item_status "$key"); then
          if (( wrc == 0 )); then unknown "$id" "transition $key -> $want"
          else jlog "FAIL transition $key -> $want (the write failed: $update_cause; the read-back failed too)"; fi
        elif landed "$want" "$now"; then
          jlog "OK transition $key -> $want"
          mark_applied "$id"
        else
          jlog "FAIL transition $key -> $want (item is still in '$now', was '${was:-unknown}': $update_cause)"
        fi
        ;;

      create-slice)
        # A slice goes where a later run will find it. Under scope.parent: a
        # sub-issue of that parent, related to the item it was cut from. With
        # a label scope only: a sub-issue of the item it was cut from. Either
        # way in the same team with the scope label; mode `hitl` (the default,
        # as in the Jira adapter) also gets the first exclude label, so a
        # human looks at it before any agent does.
        title=$(jq -r '.title // empty' <<<"$line")
        body_file=$(jq -r '.body_file // empty' <<<"$line")
        mode=$(jq -r '.mode // "hitl"' <<<"$line")
        relates=$(jq -r '.relates_to // empty' <<<"$line")
        [[ -n "$title" ]] || { jlog "REJECT create-slice: no title"; continue; }
        body_check "$body_file" || { jlog "REJECT create-slice '$title': $(body_reject "$body_file")"; continue; }
        is_eligible "$relates" || { jlog "REJECT create-slice: relates_to '$relates' not eligible"; continue; }
        strip_mentions "$title"; title="$REPLY"
        (( ${#STRIPPED} )) && jlog "STRIP from a slice title: ${(j:, :)STRIPPED}"
        [[ -n "${title//[[:space:]]/}" ]] || { jlog "REJECT create-slice: nothing left of the title once its mentions are stripped"; continue; }
        strip_mentions "$(<"$BODY")"; clean="$REPLY"
        (( ${#STRIPPED} )) && jlog "STRIP from the body of slice '$title': ${(j:, :)STRIPPED}"
        post_file=$(print -r -- "$clean" | own_write posted "$id.md") \
          || { jlog "FAIL create-slice ($title): cannot write the copy to post (posted/ is not a plain directory)"; continue; }
        labels=()
        [[ -n "${PC_TRACKER_LABEL:-}" ]] && labels+=(--label "$PC_TRACKER_LABEL")
        [[ "$mode" != "afk" && -n "$hitl_label" ]] && labels+=(--label "$hitl_label")
        parent="${PC_TRACKER_PARENT:-$relates}"
        if dry; then
          jlog "DRY: create sub-issue of $parent '$title' from $post_file ($mode)${PC_TRACKER_PARENT:+, related to $relates}"
          continue
        fi
        # The CLI prints no key: the new sub-issue is found, and its creation
        # confirmed, by the parent's children before and after.
        clear_err
        if ! before=$(item_children "$parent"); then
          jlog "FAIL create-slice ($title): cannot read the sub-issues of $parent, so nothing was created ($(cause))"; continue
        fi
        clear_err
        lin issue create --team "$PC_TRACKER_TEAM" --parent "$parent" --title "$title" \
          --description-file "$post_file" $labels --no-use-default-template --yes >/dev/null
        wrc=$?
        create_cause=$(cause 'the CLI reported no error')
        if ! after=$(item_children "$parent"); then
          # Not safe to repeat either: unknown, whatever the create reported.
          unknown "$id" "create-slice ($title) under $parent; the create reported: $create_cause"
          continue
        fi
        new=$(print -r -- "$after" | grep -vxF -f <(print -r -- "$before") | grep . | head -1)
        if [[ -z "$new" ]]; then
          jlog "FAIL create-slice ($title): no new sub-issue under $parent ($create_cause)"; continue
        fi
        jlog "OK create-slice $new ($title) under $parent"
        mark_applied "$id"
        if [[ "$parent" != "$relates" ]]; then
          clear_err
          lin issue relation add "$new" related "$relates" >/dev/null
          if ! rel=$(item_related "$new" "$relates"); then
            jlog "UNKNOWN link $new related $relates — the read-back failed ($(cause)); check it by hand"
          elif [[ "$rel" == true ]]; then
            jlog "OK link $new related $relates"
          else
            jlog "FAIL link $new related $relates ($(cause 'the CLI reported no error'))"
          fi
        fi
        ;;

      *)
        jlog "REJECT: unknown action '$action'"
        ;;
    esac
  done <"$f"
done

# A key that got a comment and no assign or transition is one the run looked
# at and dropped (or split). Record its last activity as it stands now, after
# every write of this replay, so that tomorrow "unchanged" means "nobody but
# this job has touched it". Dry runs never get here with a key.
for key in ${(k)commented}; do
  (( ${+worked[$key]} )) && continue
  clear_err
  if upd=$(item_activity "$key") && [[ -n "$upd" ]]; then
    print -r -- "$key"$'\t'"$upd" >>"$run_dir/parked.tsv"
    jlog "PARK $key (last activity $upd) — held out of the next runs until it changes"
  else
    jlog "WARN could not read the last activity of $key ($(cause)) — it will be judged again next run"
  fi
done
