#!/bin/zsh
# Linear adapter — see trackers/README.md for the contract.
#
# Talks to Linear through the `linear` CLI (schpet/linear-cli, 4.x), which
# reads its API key from the login keyring: that is why this runs in the
# runner and never inside the agent sandbox. Every call passes --no-input, so
# a missing value fails instead of waiting for a prompt nobody will answer.
#
# Invoked as: linear.sh dump <run_dir> | linear.sh replay <run_dir>
# Configuration arrives through the environment, exported by bin/papercuts-daily.sh:
#   PC_TRACKER_TEAM (required), PC_TRACKER_LABEL, PC_TRACKER_PARENT,
#   PC_TRACKER_EMAIL (the owner: Linear identifies people by email),
#   PC_EXCLUDE_LABELS (space separated), PC_STATUS_IN_PROGRESS,
#   PC_STATUS_IN_REVIEW, PC_REPO, PC_CHECKOUT

set -uo pipefail
zmodload -F zsh/stat b:zstat

verb="${1:-}"
run_dir="${2:-}"

[[ -n "$verb" && -n "$run_dir" ]] || { print -r -- "usage: linear.sh <dump|replay> <run_dir>" >&2; exit 2; }
run_dir="${run_dir:P}"

# The CLI reads an optional per-repository config walking up from the cwd, as
# thomctl does; run where the Jira adapter runs, so tracker.cwd means the same.
tracker_cwd="${PC_TRACKER_CWD:-${PC_CHECKOUT:-$PWD}}"
cd "$tracker_cwd" || { print -r -- "linear.sh: cannot cd into $tracker_cwd" >&2; exit 1; }

[[ -n "${PC_TRACKER_TEAM:-}" ]] || { print -r -- "linear.sh: tracker.scope.team is not set (the team key, e.g. ABC)" >&2; exit 1; }
[[ -n "${PC_TRACKER_LABEL:-}${PC_TRACKER_PARENT:-}" ]] \
  || { print -r -- "linear.sh: set tracker.scope.label or tracker.scope.parent, or the whole team is in scope" >&2; exit 1; }

lin() { linear --no-input "$@"; }
jlog() { print -r -- "[$(date +%H:%M:%S)] $*" | tee -a "$run_dir/jira-actions.log"; }

# One issue as `issue view` returns it, without comments. Both verbs read
# `updatedAt` from here: park_filter compares the dump's value with the
# replay's as strings, so they must come from the same command, verbatim.
item_json()    { lin issue view "$1" --json --no-comments --no-download --no-pager 2>/dev/null; }
item_updated() { item_json "$1" | jq -r '.updatedAt // empty'; }

# Every comment, resolved threads included, as [{author, created, body}] oldest
# first. `issue view` drops resolved threads by default — exactly where an
# answered question ends up — so read `comment list` and sort it here.
item_comments() {
  lin issue comment list "$1" --json --no-pager 2>/dev/null | jq -c '
    if type != "array" then error("not an array") else . end
    | sort_by(.createdAt)
    | map({author: (.user.displayName // .user.name // .externalUser.name // .botActor.name // "unknown"),
           created: .createdAt, body: (.body // "")})'
}

dry() { [[ "${PAPERCUTS_DRY_JIRA:-0}" == "1" ]]; }

# ---------------------------------------------------------------------------
# People are compared by user id, never by name. The CLI's `name` is the full
# name (it equals the email only for some accounts), and `issue view` carries
# no ids at all. The team's member list has email, id and profile URL, so the
# owner is resolved there once, from tracker.owner.tracker_email; an issue's
# assignee and creator ids come from a read-only GraphQL query.
# ---------------------------------------------------------------------------
MEMBERS=$(lin team members "$PC_TRACKER_TEAM" --json 2>/dev/null)
jq -e 'type == "array"' <<<"$MEMBERS" >/dev/null 2>&1 || MEMBERS='[]'
member_field() { jq -r --arg by "$1" --arg v "$2" --arg f "$3" 'map(select(.[$by] == $v)) | .[0][$f] // empty' <<<"$MEMBERS"; }
OWNER_ID=$(member_field email "${PC_TRACKER_EMAIL:-}" id)
item_people() { lin api 'query($id: String!) { issue(id: $id) { assignee { id } creator { id } } }' --variable "id=$1" 2>/dev/null; }
item_assignee_id() { item_people "$1" | jq -r '.data.issue.assignee.id // empty'; }
item_creator_id() { item_people "$1" | jq -r '.data.issue.creator.id // empty'; }

landed() { [[ -n "$2" && "$1" == "$2" ]]; }
# Assign to the owner and say whether it landed, read back: the exit code is
# not evidence (see replay). Used by the dump and by the `assign` verb.
assign_owner() { lin issue update "$1" --assignee "$PC_TRACKER_EMAIL" >/dev/null 2>&1; landed "$OWNER_ID" "$(item_assignee_id "$1")"; }

# What makes a candidate eligible apart from its assignee, shared by the
# dump's assign and its eligibility so the two cannot drift: an open state
# (an allow-list of state types: the workflow also has `duplicate`, which a
# "not completed or canceled" rule would let through) and none of the
# excluded labels. Needs `--arg ex "$PC_EXCLUDE_LABELS"`.
OPEN_NOT_EXCLUDED='def open_not_excluded:
  ($ex | split(" ") | map(select(. != ""))) as $exclude
  | select(.state_type as $s | ["triage", "backlog", "unstarted", "started"] | index($s))
  | select([.labels[] | . as $l | $exclude | index($l)] | all(. == null));'

# Linear priority: 0 none, 1 urgent … 4 low. Names for the agents, ranks for
# the order of eligible.txt; none sorts after low.
PRIORITY_NAME='{"0":"None","1":"Urgent","2":"High","3":"Medium","4":"Low"}'

# --------------------------------------------------------------------------
# dump
# --------------------------------------------------------------------------
if [[ "$verb" == "dump" ]]; then
  mkdir -p "$run_dir/issues"

  # Without the owner's id, nobody's items can be told from the owner's.
  [[ -n "$OWNER_ID" ]] || { print -r -- "linear.sh: ${PC_TRACKER_EMAIL:-tracker.owner.tracker_email (unset)} is not a member of team $PC_TRACKER_TEAM (or the member list is unreadable)" >&2; exit 1; }

  # The CLI returns 50 issues unless told otherwise: without `--limit all`, a
  # busy label silently loses whatever sorts past the first page.
  query=(issue query --team "$PC_TRACKER_TEAM" --json --limit all --no-pager)
  [[ -n "${PC_TRACKER_LABEL:-}" ]] && query+=(--label "$PC_TRACKER_LABEL")
  raw=$(lin $query) || { print -r -- "linear.sh: issue query failed" >&2; exit 1; }
  jq -e 'type == "array"' <<<"$raw" >/dev/null 2>&1 \
    || { print -r -- "linear.sh: issue query did not return a JSON array" >&2; exit 1; }

  # scope.parent: only that issue's sub-issues. `issue query` cannot filter on
  # a parent, but the parent's view lists its children.
  if [[ -n "${PC_TRACKER_PARENT:-}" ]]; then
    children=$(item_json "$PC_TRACKER_PARENT" | jq -c '[.children[]?.identifier]') \
      || { print -r -- "linear.sh: cannot read the sub-issues of $PC_TRACKER_PARENT" >&2; exit 1; }
    [[ -n "$children" ]] || { print -r -- "linear.sh: cannot read $PC_TRACKER_PARENT" >&2; exit 1; }
    raw=$(jq -c --argjson ch "$children" 'map(select(.identifier as $k | $ch | index($k)))' <<<"$raw")
  fi

  # The team filter is the CLI's, the label filter too; checked again here
  # because this list is what the agents are allowed to touch.
  jq --arg t "$PC_TRACKER_TEAM" --arg l "${PC_TRACKER_LABEL:-}" '
    map(select(.team.key == $t) | select($l == "" or any(.labels[]?; .name == $l))
        | {key: .identifier, summary: .title, status: .state.name, state_type: .state.type,
           assignee: (.assignee.displayName // .assignee.name // null), assignee_id: (.assignee.id // null),
           labels: [.labels[]?.name], url, priority})' \
    <<<"$raw" >"$run_dir/candidates.json" || exit 1

  # Unassigned items in scope are the owner's to take, as in the Jira adapter:
  # assign them now, so the board says who owns them before any run picks one
  # up. Only items that are otherwise eligible (open, no excluded label);
  # items assigned to someone else are never touched. A failed assign leaves
  # the item unassigned, and still eligible, as in jira.sh.
  owner_name=$(member_field id "$OWNER_ID" displayName)
  set_candidate_owner() {
    jq --arg k "$1" --arg id "$OWNER_ID" --arg name "$owner_name" \
      'map(if .key == $k then .assignee = $name | .assignee_id = $id else . end)' \
      "$run_dir/candidates.json" >"$run_dir/candidates.json.tmp" && mv "$run_dir/candidates.json.tmp" "$run_dir/candidates.json"
  }
  for key in $(jq -r --arg ex "${PC_EXCLUDE_LABELS:-}" "$OPEN_NOT_EXCLUDED"'
      .[] | select(.assignee_id == null) | open_not_excluded | .key' "$run_dir/candidates.json"); do
    # A rehearsal writes nothing to the tracker, this included; the item
    # still counts as assigned so it sees the same candidates a real run would.
    if dry; then
      print -r -- "dry: would assign $key to $PC_TRACKER_EMAIL (unassigned)"
      set_candidate_owner "$key"
    elif assign_owner "$key"; then
      print -r -- "assigned $key to $PC_TRACKER_EMAIL (was unassigned)"
      set_candidate_owner "$key"
    else
      print -r -- "linear.sh: could not assign $key to $PC_TRACKER_EMAIL" >&2
    fi
  done

  # Eligible = open, none of the excluded labels, unassigned or the owner's.
  # Ordered by priority, highest first; `sort_by` is stable, so items of equal
  # priority keep the tracker's order. This file is the authorisation list
  # `replay` validates against.
  jq -r --arg owner "$OWNER_ID" --arg ex "${PC_EXCLUDE_LABELS:-}" "$OPEN_NOT_EXCLUDED"'
    map(open_not_excluded | select(.assignee_id == null or .assignee_id == $owner))
    | sort_by(if (.priority // 0) >= 1 and (.priority // 0) <= 4 then .priority else 9 end)
    | .[].key' "$run_dir/candidates.json" >"$run_dir/eligible.txt" || exit 1

  : >"$run_dir/updated.tsv"
  while read -r key; do
    [[ -z "$key" ]] && continue
    # The contract promises the description *and* the comments. A missing
    # one is not "nothing to say": abort rather than let an agent re-ask an
    # item whose answer it never saw.
    item=$(item_json "$key")
    if [[ -z "$item" ]] || ! jq -e 'type == "object"' <<<"$item" >/dev/null 2>&1; then
      print -r -- "linear.sh: could not read $key" >&2; exit 1
    fi
    if ! comments=$(item_comments "$key") || [[ -z "$comments" ]]; then
      print -r -- "linear.sh: could not read the comments of $key" >&2; exit 1
    fi
    jq --argjson c "$comments" --argjson pn "$PRIORITY_NAME" '{
        key: .identifier, summary: .title, description: (.description // ""),
        status: .state.name, assignee: (.assignee.displayName // .assignee.name // null), labels: [.labels[]?.name],
        priority: ($pn[(.priority // 0) | tostring] // "None"), url,
        parent: (.parent.identifier // null), children: [.children[]?.identifier],
        updated: .updatedAt, comments: $c}' <<<"$item" >"$run_dir/issues/$key.json" \
      || { print -r -- "linear.sh: could not write the dump of $key" >&2; exit 1; }
    upd=$(jq -r '.updatedAt // empty' <<<"$item")
    if [[ -n "$upd" ]]; then
      print -r -- "$key"$'\t'"$upd" >>"$run_dir/updated.tsv"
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
if [[ "$verb" != "replay" ]]; then
  print -r -- "linear.sh: unknown verb '$verb'" >&2
  exit 2
fi

[[ -f "$run_dir/eligible.txt" ]] || { print -r -- "linear.sh: no eligible.txt in $run_dir" >&2; exit 1; }

# The log, the ledger and parked.tsv are written by this replay into a
# directory the agents could write to: refuse to start if one of them is a
# symlink, not a regular file, or hard-linked elsewhere.
for f in jira-actions.log jira-actions.applied parked.tsv; do
  p="$run_dir/$f"
  [[ -e "$p" || -L "$p" ]] || continue
  [[ -L "$p" || ! -f "$p" || "$(zstat +nlink -- "$p" 2>/dev/null)" != 1 ]] && { print -r -- "linear.sh: $p is a symlink, not a regular file, or hard-linked; refusing to write to it" >&2; exit 1; }  # guard:own-files
done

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
# kernel would open. Each check is one line, so a test can remove it and see the suite
# notice.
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
status_allowed() { [[ -n "$1" && ( "$1" == "${PC_STATUS_IN_PROGRESS:-}" || "$1" == "${PC_STATUS_IN_REVIEW:-}" ) ]]; }
# Anchored at both ends, digits only: `pull/42/../../x` would pass a glob, and
# the code host normalises it back to PR 42.
pr_url_ok() { [[ "$1" =~ ^https://github\.com/"$PC_REPO"/pull/[0-9]+$ ]]; }

# ---------------------------------------------------------------------------
# The exit code is not evidence: confirm every write by reading the item back.
# (The README tells how two other tracker CLIs print a failure and exit 0.)
# ---------------------------------------------------------------------------
item_status()   { item_json "$1" | jq -r '.state.name // empty'; }
item_labels()   { item_json "$1" | jq -r '.labels[]?.name'; }
# Fails, rather than printing nothing, when the item cannot be read: an empty
# "before" would make an existing sub-issue look new.
item_children() { item_json "$1" | jq -er 'if type == "object" then [.children[]?.identifier] | join("\n") else error("unreadable") end'; }
comment_count() { lin issue comment list "$1" --json --no-pager 2>/dev/null | jq -r 'if type == "array" then length else empty end' 2>/dev/null; }
comment_landed() { [[ -n "$1" && -n "$2" ]] && (( $2 > $1 )); }


# Agent-written text is Linear Markdown, where a member's profile URL is a
# mention that notifies them. The only mentions a run may make are the ones
# `ask` adds itself (owner, reporter): drop every profile URL, of any
# workspace, with whatever path or query follows, from what the agents wrote.
strip_profiles() { sed -E 's#(https?://)?(www\.)?linear\.app/[^/[:space:]]+/profiles/[^[:space:]]*##g'; }
# <checked body path> <what>: prints the path of the copy to post, logging a
# strip. Fails if the copy cannot be written safely.
postable_body() {
  local out
  out=$(strip_profiles <"$1" | own_write posted "$(shasum -a 256 <"$1" | cut -c1-16).md") || return 1
  cmp -s "$1" "$out" || jlog "STRIP profile URL(s) from $2: an agent may not mention people" >&2
  print -r -- "$out"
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
# The body is read only once it has passed body_check; a rejected one is not
# read at all (it could be a FIFO), and its action is rejected below anyway.
action_id() {
  local body_file; body_file=$(jq -r '.body_file // empty' <<<"$1" 2>/dev/null)
  { print -r -- "$1"; [[ -n "$body_file" ]] && body_check "$body_file" && cat -- "$BODY"; } | shasum -a 256 | cut -d' ' -f1
}
already_applied() { [[ -f "$applied_ledger" ]] && grep -qxF -- "$1" "$applied_ledger"; }
mark_applied() { dry || print -r -- "$1" >>"$applied_ledger"; }

exclude=(${=PC_EXCLUDE_LABELS:-})
hitl_label="${exclude[1]:-}"

# Keys this replay really commented on, and keys an agent queued work for:
# see the end of the loop.
typeset -A commented worked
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
      case "$action" in
        comment|ask) commented[$key]=1 ;;
        assign|transition) worked[$key]=1 ;;
      esac
      continue
    fi

    case "$action" in
      comment)
        body_file=$(jq -r '.body_file // empty' <<<"$line")
        is_eligible "$key" || { jlog "REJECT comment: '$key' not eligible"; continue; }
        body_check "$body_file" || { jlog "REJECT comment on $key: $(body_reject "$body_file")"; continue; }
        post_file=$(postable_body "$BODY" "comment on $key") \
          || { jlog "FAIL comment $key: cannot write the copy to post (posted/ is not a plain directory)"; continue; }
        if dry; then jlog "DRY: comment $key from $post_file"; continue; fi
        before=$(comment_count "$key")
        lin issue comment add "$key" --body-file "$post_file" --yes >/dev/null 2>&1
        after=$(comment_count "$key")
        if comment_landed "$before" "$after"; then
          jlog "OK comment $key (comments $before -> $after)"
          mark_applied "$id"
          commented[$key]=1
        else
          jlog "FAIL comment $key (comment count stayed at ${before:-unknown} — nothing was posted)"
        fi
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
        # A member's profile URL is how Linear writes a mention: pasted bare
        # it notifies them; `@name` and `[name](url)` stay plain text.
        owner_url=$(member_field id "$OWNER_ID" url)
        if [[ -z "$owner_url" ]]; then
          jlog "REJECT ask on $key: ${PC_TRACKER_EMAIL:-tracker.owner.tracker_email} is not a member of team $PC_TRACKER_TEAM, so the owner cannot be mentioned"; continue
        fi
        mentions=("$owner_url")
        reporter=$(item_creator_id "$key")
        if [[ -n "$reporter" && "$reporter" != "$OWNER_ID" ]]; then
          reporter_url=$(member_field id "$reporter" url)
          [[ -n "$reporter_url" ]] && mentions+=("$reporter_url")
        fi
        questions=$(jq -r '.questions | to_entries[] | "\(.key + 1). \(.value | gsub("\n"; " "))"' <<<"$line")
        clean_questions=$(print -r -- "$questions" | strip_profiles)
        [[ "$clean_questions" == "$questions" ]] \
          || jlog "STRIP profile URL(s) from the questions on $key: an agent may not mention people" >&2
        if ! body_file=$({
              print -r -- "${(j: :)mentions} questions before an agent can pick this up. Labelled $hitl_label, so the daily paper-cut run skips it until they are answered:"
              print
              print -r -- "$clean_questions"
              print
              print -r -- "Once answered, remove the $hitl_label label: the next run will pick it up or split it into smaller issues."
            } | own_write asks "$key.md"); then
          jlog "FAIL ask $key: cannot write the question comment (asks/ is not a plain directory)"; continue
        fi

        if dry; then
          jlog "DRY: ask $key — comment mentioning ${#mentions} member(s), then label $hitl_label"
          continue
        fi
        before=$(comment_count "$key")
        lin issue comment add "$key" --body-file "$body_file" --yes >/dev/null 2>&1
        after=$(comment_count "$key")
        if ! comment_landed "$before" "$after"; then
          jlog "FAIL ask $key (comment count stayed at ${before:-unknown} — nothing was posted)"; continue
        fi
        jlog "OK ask $key (comment mentions ${#mentions} member(s))"
        commented[$key]=1
        # Recorded before the label: a failed label must not make a retry post
        # the questions a second time.
        mark_applied "$id"

        # --add-label, never --label: that one replaces the whole label set.
        lin issue update "$key" --add-label "$hitl_label" >/dev/null 2>&1
        if item_labels "$key" | grep -qxF -- "$hitl_label"; then
          jlog "OK label $key +$hitl_label"
        else
          jlog "FAIL label $key +$hitl_label (the questions are posted, but the next run will judge it again)"
        fi
        ;;

      assign)
        # Only ever to the owner: an `assignee` field in the queue is ignored.
        is_eligible "$key" || { jlog "REJECT assign: '$key' not eligible"; continue; }
        [[ -n "$OWNER_ID" ]] || { jlog "REJECT assign $key: ${PC_TRACKER_EMAIL:-tracker.owner.tracker_email} is not a member of team $PC_TRACKER_TEAM"; continue; }
        worked[$key]=1
        if dry; then jlog "DRY: assign $key to $PC_TRACKER_EMAIL"; continue; fi
        if assign_owner "$key"; then
          now=$(item_assignee_id "$key")
          jlog "OK assign $key -> $now"
          mark_applied "$id"
        else
          jlog "FAIL assign $key (assignee id is '$(item_assignee_id "$key")', not the owner's $OWNER_ID)"
        fi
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
            pr_state=$(gh pr view "$pr" --json state --jq '.state' 2>/dev/null)
            if [[ -z "$pr_state" ]]; then
              jlog "REJECT transition $key -> $want: $pr does not exist or is unreadable"; continue
            fi
            if [[ "$pr_state" != "OPEN" && "$pr_state" != "MERGED" ]]; then
              jlog "REJECT transition $key -> $want: $pr is $pr_state"; continue
            fi
            jlog "verified $pr is $pr_state"
          fi
        fi

        if dry; then jlog "DRY: transition $key -> $want"; continue; fi
        was=$(item_status "$key")
        lin issue update "$key" --state "$want" >/dev/null 2>&1
        now=$(item_status "$key")
        if landed "$want" "$now"; then
          jlog "OK transition $key -> $want"
          mark_applied "$id"
        else
          jlog "FAIL transition $key -> $want (item is still in '${now:-unknown}', was '${was:-unknown}')"
        fi
        ;;

      create-slice)
        # A slice is a sub-issue of the item it was cut from, in the same team,
        # with the scope label so a later run can pick it up. mode `hitl` (the
        # default, as in the Jira adapter) also gets the first exclude label:
        # a human looks at it before any agent does.
        title=$(jq -r '.title // empty' <<<"$line")
        body_file=$(jq -r '.body_file // empty' <<<"$line")
        mode=$(jq -r '.mode // "hitl"' <<<"$line")
        relates=$(jq -r '.relates_to // empty' <<<"$line")
        [[ -n "$title" ]] || { jlog "REJECT create-slice: no title"; continue; }
        body_check "$body_file" || { jlog "REJECT create-slice '$title': $(body_reject "$body_file")"; continue; }
        # The parent is what links the slice back, and the only place its
        # creation can be confirmed: the CLI prints no key to parse.
        is_eligible "$relates" || { jlog "REJECT create-slice: relates_to '$relates' not eligible"; continue; }
        labels=()
        [[ -n "${PC_TRACKER_LABEL:-}" ]] && labels+=(--label "$PC_TRACKER_LABEL")
        [[ "$mode" != "afk" && -n "$hitl_label" ]] && labels+=(--label "$hitl_label")
        clean_title=$(print -r -- "$title" | strip_profiles)
        [[ "$clean_title" == "$title" ]] || jlog "STRIP profile URL(s) from the title of slice '$clean_title': an agent may not mention people" >&2
        title="$clean_title"
        post_file=$(postable_body "$BODY" "slice '$title'") \
          || { jlog "FAIL create-slice ($title): cannot write the copy to post (posted/ is not a plain directory)"; continue; }
        if dry; then
          jlog "DRY: create sub-issue of $relates '$title' from $post_file ($mode)"
          continue
        fi
        if ! before=$(item_children "$relates"); then
          jlog "FAIL create-slice ($title): cannot read the sub-issues of $relates, so a new one could not be confirmed"; continue
        fi
        lin issue create --team "$PC_TRACKER_TEAM" --parent "$relates" --title "$title" \
          --description-file "$post_file" $labels --no-use-default-template --yes >/dev/null 2>&1
        if ! after=$(item_children "$relates"); then
          jlog "FAIL create-slice ($title): cannot read the sub-issues of $relates after creating; check it by hand"; continue
        fi
        new=$(print -r -- "$after" | grep -vxF -f <(print -r -- "$before") | grep . | head -1)
        if [[ -n "$new" ]]; then
          jlog "OK create-slice $new ($title) under $relates"
          mark_applied "$id"
        else
          jlog "FAIL create-slice ($title): no new sub-issue under $relates"
        fi
        ;;

      *)
        jlog "REJECT: unknown action '$action'"
        ;;
    esac
  done <"$f"
done

# A key that got a comment and no assign or transition is one the run looked
# at and dropped (or split). Record its last update as it stands now, after
# every write of this replay, so that tomorrow "unchanged" means "nobody but
# this job has touched it". Dry runs never get here with a key.
for key in ${(k)commented}; do
  (( ${+worked[$key]} )) && continue
  upd=$(item_updated "$key")
  if [[ -n "$upd" ]]; then
    print -r -- "$key"$'\t'"$upd" >>"$run_dir/parked.tsv"
    jlog "PARK $key (updated $upd) — held out of the next runs until it changes"
  else
    jlog "WARN could not read the last update of $key — it will be judged again next run"
  fi
done
