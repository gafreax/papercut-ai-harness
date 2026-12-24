#!/bin/zsh
# Jira adapter — see trackers/README.md for the contract.
#
# Reads Jira through `thomctl` (the repo's own wrapper: PRD / sub-issue verbs,
# markdown bodies) and falls back to `acli` for assign/transition, which
# thomctl does not expose. Both authenticate from the login keyring, which is
# why this runs in the runner and never inside the agent sandbox.
#
# Invoked as: jira.sh dump <run_dir> | jira.sh replay <run_dir>
# Configuration arrives through the environment, exported by bin/papercuts-daily.sh:
#   PC_TRACKER_PARENT, PC_TRACKER_LABEL, PC_TRACKER_USER, PC_TRACKER_EMAIL,
#   PC_TRACKER_ACCOUNT_ID, PC_EXCLUDE_LABELS (space separated), PC_STATUS_IN_PROGRESS,
#   PC_STATUS_IN_REVIEW, PC_REPO, PC_CHECKOUT

set -uo pipefail

verb="${1:-}"
run_dir="${2:-}"

[[ -n "$verb" && -n "$run_dir" ]] || { print -r -- "usage: jira.sh <dump|replay> <run_dir>" >&2; exit 2; }

# thomctl resolves its config by walking up from the cwd, so every call has to
# happen inside a checkout that has one — not in the harness directory. That is
# the project's own checkout, unless tracker.cwd names another: in a multi-repo
# run the scope is shared, and not every repository is set up for thomctl.
tracker_cwd="${PC_TRACKER_CWD:-$PC_CHECKOUT}"
cd "$tracker_cwd" || { print -r -- "jira.sh: cannot cd into $tracker_cwd" >&2; exit 1; }

jlog() { print -r -- "[$(date +%H:%M:%S)] $*" | tee -a "$run_dir/jira-actions.log"; }

# The item's last-modified timestamp, verbatim. Both verbs need it: dump to
# report the current value, replay to record the value right after this run's
# own writes. Compared as a string, so it must never be reformatted.
item_updated() { acli jira workitem view "$1" --fields updated --json 2>/dev/null | jq -r '.fields.updated // empty'; }

# The item's comments as [{author, created, body}], oldest first, with the
# body flattened from Atlassian Document Format to plain text. thomctl's view
# has no comments and `acli … comment list` drops list items from the body,
# which is exactly where the questions of an `ask` live — so read the raw ADF
# and keep lists as "- " / "1. " lines. Without this an agent never sees the
# answers a human wrote, and re-asks or re-parks the item.
ADF_TO_TEXT='
  def adf:
    if type == "array" then map(adf) | join("")
    elif type != "object" then ""
    elif .type == "text" then .text
    elif .type == "mention" then (.attrs.text // "@someone")
    elif .type == "hardBreak" then "\n"
    elif .type == "inlineCard" then (.attrs.url // "")
    elif .type == "codeBlock" then "```\n" + ((.content // []) | adf) + "\n```\n"
    elif .type == "bulletList" then ((.content // []) | map("- " + ((.content // []) | adf | rtrimstr("\n"))) | join("\n")) + "\n"
    elif .type == "orderedList" then ((.content // []) | to_entries | map("\(.key + 1). " + ((.value.content // []) | adf | rtrimstr("\n"))) | join("\n")) + "\n"
    elif .type == "paragraph" or .type == "heading" then ((.content // []) | adf) + "\n"
    else (.content // []) | adf
    end;'
item_comments() {
  acli jira workitem view "$1" --fields comment --json 2>/dev/null | jq -c "$ADF_TO_TEXT"'
    [.fields.comment.comments[]? | {
      author: (.author.displayName // .author.emailAddress // "unknown"),
      created,
      body: (.body | if type == "string" then . else adf | rtrimstr("\n") end)
    }]'
}

# --------------------------------------------------------------------------
# dump
# --------------------------------------------------------------------------
if [[ "$verb" == "dump" ]]; then
  mkdir -p "$run_dir/issues"

  if [[ -n "${PC_TRACKER_PARENT:-}" ]]; then
    thomctl issue list --parent "$PC_TRACKER_PARENT" --json >"$run_dir/candidates.json" || exit 1
  else
    thomctl issue list --json >"$run_dir/candidates.json" || exit 1
  fi

  # Unassigned items in scope are the owner's to take: assign them now, so the
  # board says who owns them before any run picks one up, and so they count as
  # eligible below. Items assigned to someone else are never touched.
  for key in $(jq -r '.[] | select(.assignee == null) | .key' "$run_dir/candidates.json"); do
    # A rehearsal writes nothing to the tracker, this included; the item still
    # counts as assigned so the rehearsal sees the same candidates a real run would.
    if [[ "${PAPERCUTS_DRY_JIRA:-0}" == "1" ]]; then
      print -r -- "dry: would assign $key to $PC_TRACKER_EMAIL (unassigned)"
      jq --arg k "$key" --arg me "$PC_TRACKER_USER" \
        'map(if .key == $k then .assignee = $me else . end)' \
        "$run_dir/candidates.json" >"$run_dir/candidates.json.tmp" \
        && mv "$run_dir/candidates.json.tmp" "$run_dir/candidates.json"
    elif acli jira workitem assign --key "$key" --assignee "$PC_TRACKER_EMAIL" --yes >/dev/null 2>&1; then
      print -r -- "assigned $key to $PC_TRACKER_EMAIL (was unassigned)"
      jq --arg k "$key" --arg me "$PC_TRACKER_USER" \
        'map(if .key == $k then .assignee = $me else . end)' \
        "$run_dir/candidates.json" >"$run_dir/candidates.json.tmp" \
        && mv "$run_dir/candidates.json.tmp" "$run_dir/candidates.json"
    else
      print -r -- "jira.sh: could not assign $key to $PC_TRACKER_EMAIL" >&2
    fi
  done

  # Labels the owner has declared off-limits (typically `hitl`: a human has to
  # look first). thomctl filters by label, so ask it once per label and
  # subtract the union.
  : >"$run_dir/excluded.txt"
  for label in ${=PC_EXCLUDE_LABELS:-}; do
    if [[ -n "${PC_TRACKER_PARENT:-}" ]]; then
      thomctl issue list --parent "$PC_TRACKER_PARENT" --label "$label" --json 2>/dev/null
    else
      thomctl issue list --label "$label" --json 2>/dev/null
    fi | jq -r '.[].key' >>"$run_dir/excluded.txt"
  done

  # Eligible = unassigned or the owner's, minus the excluded labels. This file
  # is the authorisation list `replay` validates against.
  jq -r --arg me "$PC_TRACKER_USER" \
    '.[] | select(.assignee == null or .assignee == $me) | .key' \
    "$run_dir/candidates.json" \
    | { grep -vxF -f "$run_dir/excluded.txt" || true; } >"$run_dir/eligible.txt"

  # updated.tsv is what lets the runner hold back items a previous run already
  # dropped (park_filter in bin/papercuts-lib.sh). thomctl does not expose the
  # field, so it comes from acli. A key with no line here stays eligible.
  : >"$run_dir/updated.tsv"
  : >"$run_dir/priority.tsv"
  while read -r key; do
    [[ -z "$key" ]] && continue
    thomctl issue view "$key" --json >"$run_dir/issues/$key.json" 2>/dev/null \
      || print -r -- "jira.sh: could not dump $key" >&2
    # The contract promises description *and* comments. A missing comment
    # dump is not "no comments": abort, or the agent re-asks answered items.
    comments=$(item_comments "$key")
    if [[ -z "$comments" ]] || ! jq -e 'type == "array"' <<<"$comments" >/dev/null 2>&1; then
      print -r -- "jira.sh: could not read the comments of $key" >&2
      exit 1
    fi
    jq --argjson c "$comments" '. + {comments: $c}' "$run_dir/issues/$key.json" >"$run_dir/issues/$key.json.tmp" \
      && mv "$run_dir/issues/$key.json.tmp" "$run_dir/issues/$key.json" \
      || { print -r -- "jira.sh: could not add the comments to $key" >&2; exit 1; }
    # thomctl has no priority field either. The run takes the most urgent items
    # first, so it goes into the dump and orders eligible.txt below.
    pri=$(acli jira workitem view "$key" --fields priority --json 2>/dev/null | jq -r '.fields.priority.name // empty')
    jq --arg p "${pri:-unknown}" '. + {priority: $p}' "$run_dir/issues/$key.json" >"$run_dir/issues/$key.json.tmp" \
      && mv "$run_dir/issues/$key.json.tmp" "$run_dir/issues/$key.json"
    print -r -- "$key"$'\t'"${pri:-unknown}" >>"$run_dir/priority.tsv"
    upd=$(item_updated "$key")
    if [[ -n "$upd" ]]; then
      print -r -- "$key"$'\t'"$upd" >>"$run_dir/updated.tsv"
    else
      print -r -- "jira.sh: could not read the last update of $key" >&2
    fi
  done <"$run_dir/eligible.txt"

  # Highest priority first; an unknown priority sorts after Lowest. The sort is
  # stable, so items of equal priority keep the tracker's order.
  awk -F'\t' 'BEGIN { r["Highest"]=1; r["High"]=2; r["Medium"]=3; r["Low"]=4; r["Lowest"]=5 }
    { print ($2 in r ? r[$2] : 9) "\t" $1 }' "$run_dir/priority.tsv" \
    | sort -s -n -k1,1 | cut -f2 >"$run_dir/eligible.txt"

  print -r -- "$(wc -l <"$run_dir/eligible.txt" | tr -d ' ') eligible"
  exit 0
fi

# --------------------------------------------------------------------------
# replay
# --------------------------------------------------------------------------
if [[ "$verb" != "replay" ]]; then
  print -r -- "jira.sh: unknown verb '$verb'" >&2
  exit 2
fi

[[ -f "$run_dir/eligible.txt" ]] || { print -r -- "jira.sh: no eligible.txt in $run_dir" >&2; exit 1; }

is_eligible() { grep -qxF -- "$1" "$run_dir/eligible.txt"; }
# body_file comes from the agent-written queue, so it is untrusted.
# check_body_file <raw> sets body_path (the canonical path, the only one to read
# or hand to a tool) or body_reject (the reason), and fails on reject. Every
# test runs on that one canonical value: `:A` folds `..` before resolving
# symlinks, so testing the raw path and reading the canonical one could look
# at two different files (a regular one, then a FIFO that hangs the replay).
# Both sides are canonical because the run dir may sit under a symlink (macOS
# /var -> /private/var). A relative path would resolve against the tracker
# cwd; a hard link passes the prefix test while pointing at a file elsewhere.
zmodload -F zsh/stat b:zstat
body_max=65536
check_body_file() {
  body_path= body_reject=
  local raw="$1"
  local p=${raw:A} root=${run_dir:A}
  local -A st
  [[ -n "$raw" ]]                  || { body_reject=missing; return 1; }
  [[ "$raw" == /* ]]               || { body_reject=relative; return 1; }
  [[ "$p" == "$root"/* ]]          || { body_reject=outside; return 1; }
  [[ -e "$p" ]]                    || { body_reject=missing; return 1; }
  [[ -f "$p" ]]                    || { body_reject="not regular"; return 1; }
  zstat -H st -- "$p" 2>/dev/null  || { body_reject="not regular"; return 1; }
  (( st[size] <= body_max ))       || { body_reject="too big"; return 1; }
  (( st[nlink] == 1 ))             || { body_reject="hard link"; return 1; }
  body_path=$p
}
body_rejected() { print -r -- "body_file $body_reject ('$1' -> '${1:A}')"; }
# `ask` writes its own body file <file> under asks/: refuse when an agent has
# planted a symlink there (the directory or the file), or a directory in place
# of the file. The write itself goes to a temp file renamed over <file>, so a
# planted hard link is replaced, not written through.
asks_ok() {
  local a="$run_dir/asks"
  [[ ! -L "$a" ]] && mkdir -p -- "$a" \
    && [[ "${a:A}" == "${run_dir:A}/asks" && ! -L "$1" && ! -d "$1" ]]
}

# ---------------------------------------------------------------------------
# Neither CLI's exit code is evidence.
#
# `thomctl issue comment`, `acli … assign` and `acli … transition` all print
# "✗ Failure: <KEY> can't be transitioned: …" on stdout and **exit 0**. Trusting
# the status code logs "OK transition" for a transition that never happened —
# the same shape of defect as a git hook that is not installed: it looks exactly
# like success. So every write is confirmed by reading the item back afterwards.
# ---------------------------------------------------------------------------
item_status()   { acli jira workitem view "$1" --fields status   --json 2>/dev/null | jq -r '.fields.status.name // empty'; }
item_assignee() { acli jira workitem view "$1" --fields assignee --json 2>/dev/null | jq -r '.fields.assignee.emailAddress // .fields.assignee.displayName // empty'; }
comment_count() { acli jira workitem view "$1" --fields comment  --json 2>/dev/null | jq -r '.fields.comment.comments | length' 2>/dev/null; }
item_labels()   { acli jira workitem view "$1" --fields labels   --json 2>/dev/null | jq -r '.fields.labels[]?'; }
# The newest comment as "<id> <space-separated mentioned account ids>". acli's
# `comment list` flattens bodies to text and drops mentions, so read the raw
# ADF through `view`.
last_comment_mentions() {
  acli jira workitem view "$1" --fields comment --json 2>/dev/null \
    | jq -r '.fields.comment.comments[-1] // empty | "\(.id) \([.body | .. | objects | select(.type == "mention") | .attrs.id] | join(" "))"'
}

dry() { [[ "${PAPERCUTS_DRY_JIRA:-0}" == "1" ]]; }

# ---------------------------------------------------------------------------
# A replay must be repeatable. `--replay-only` exists to re-run the actions that
# did not land, and a run that shares its directory with an earlier one finds
# that run's queue still there. Either way the same line is read twice, and
# without a record of what already succeeded it is executed twice: on
# 2026-11-11 the morning comment on EXP-1843 was posted again by the afternoon
# replay.
#
# The ledger holds one hash per action that was CONFIRMED on the tracker (never
# a rejected or failed one, which must stay retryable). The hash covers the
# queued line *and* the body file it points at: an agent that rewrites
# comments/<KEY>.md and queues the same line again is asking for a new comment.
# ---------------------------------------------------------------------------
applied_ledger="$run_dir/jira-actions.applied"
action_id() {
  local bf; bf=$(jq -r '.body_file // empty' <<<"$1" 2>/dev/null)
  # Read the body only once it passed the check: an unchecked path could be a
  # FIFO or a device and hang the replay. A rejected line hashes alone.
  { print -r -- "$1"; check_body_file "$bf" && cat -- "$body_path"; } | shasum -a 256 | cut -d' ' -f1
}
already_applied() { [[ -f "$applied_ledger" ]] && grep -qxF -- "$1" "$applied_ledger"; }
mark_applied() { dry || print -r -- "$1" >>"$applied_ledger"; }

run_jira() {
  if dry; then
    jlog "DRY: $*"
    return 0
  fi
  "$@" >/dev/null 2>&1
}

# Keys this replay really commented on, and keys an agent queued work for.
# The difference is what an item looks like when a run looked at it and
# dropped it: see the end of the loop.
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
    # The key reaches grep, file names (asks/<key>.adf.json) and CLI arguments.
    # A newline made grep -x match each line alone, so "<junk>\nKEY-1" passed
    # is_eligible; a / or .. would leave asks/, a leading - reads as a flag.
    # Empty stays allowed: create-slice has no key, the others reject it.
    if [[ -n "$key" && ! "$key" =~ '^[A-Za-z][A-Za-z0-9]*-[0-9]+$' ]]; then
      jlog "REJECT $action: key does not look like KEY-123 (${(q+)key})"; continue
    fi

    id=$(action_id "$line")
    if already_applied "$id"; then
      jlog "SKIP $action $key (already applied by an earlier replay of this run)"
      # Keep the park bookkeeping as if it had run now: a comment-only key is
      # parked, one with an assign or transition is not.
      case "$action" in
        comment|ask) commented[$key]=1 ;;
        assign|transition) worked[$key]=1 ;;
      esac
      continue
    fi

    case "$action" in
      comment)
        body_file=$(jq -r '.body_file // empty' <<<"$line")
        is_eligible "$key" || { jlog "REJECT comment: $key not eligible"; continue; }
        if ! check_body_file "$body_file"; then
          jlog "REJECT comment on $key: $(body_rejected "$body_file")"; continue
        fi
        if dry; then
          run_jira thomctl issue comment "$key" -f "$body_path"
        else
          before=$(comment_count "$key")
          thomctl issue comment "$key" -f "$body_path" >/dev/null 2>&1
          after=$(comment_count "$key")
          if [[ -n "$before" && -n "$after" && "$after" -gt "$before" ]]; then
            jlog "OK comment $key (comments $before -> $after)"
            mark_applied "$id"
            commented[$key]=1
          else
            jlog "FAIL comment $key (comment count stayed at ${before:-unknown} — nothing was posted)"
          fi
        fi
        ;;

      ask)
        # Questions only a human can answer before an agent can take the item.
        # One comment that mentions the owner — and the reporter, when that is
        # someone else — then the hitl label, so the next runs leave the item
        # alone until a human answers and removes it. Without the label the
        # run would re-judge it every morning and ask again.
        is_eligible "$key" || { jlog "REJECT ask: $key not eligible"; continue; }
        if ! jq -e '(.questions | type == "array" and length >= 1 and length <= 5)
                    and all(.questions[]; type == "string" and length > 0 and length <= 800)' \
               <<<"$line" >/dev/null 2>&1; then
          jlog "REJECT ask on $key: questions must be 1 to 5 non-empty strings"; continue
        fi
        exclude=(${=PC_EXCLUDE_LABELS:-})
        hitl_label="${exclude[1]:-}"
        if [[ -z "$hitl_label" ]]; then
          jlog "REJECT ask on $key: no exclude label configured, so nothing would stop the next run from asking again"; continue
        fi
        if [[ -z "${PC_TRACKER_ACCOUNT_ID:-}" ]]; then
          jlog "REJECT ask on $key: tracker.owner.tracker_account_id is not set, so the owner cannot be mentioned"; continue
        fi

        reporter=$(acli jira workitem view "$key" --fields reporter --json 2>/dev/null \
                     | jq -c '.fields.reporter // empty | {id: .accountId, name: .displayName}')
        mentions=$(jq -nc --arg id "$PC_TRACKER_ACCOUNT_ID" --arg name "$PC_TRACKER_USER" \
                     --argjson rep "${reporter:-null}" \
                     '[{id: $id, name: $name}] + (if $rep and $rep.id != $id then [$rep] else [] end)')
        body_file="$run_dir/asks/$key.adf.json"
        asks_ok "$body_file" || { jlog "REJECT ask on $key: asks/ or $key.adf.json is a symlink or a directory, or asks/ lies outside the run dir"; continue; }
        tmp=$(mktemp "$run_dir/asks/.$key.XXXXXX") || { jlog "FAIL ask $key: cannot write in asks/"; continue; }
        jq -c --argjson m "$mentions" --arg label "$hitl_label" '
          def t: {type: "text", text: .};
          {type: "doc", version: 1, content: [
            {type: "paragraph", content:
              ([$m[] | ({type: "mention", attrs: {id: .id, text: "@\(.name)"}}, (" " | t))]
               + [("questions before an agent can pick this up. Labelled \($label), so the daily paper-cut run skips it until they are answered:" | t)])},
            {type: "orderedList", content:
              [.questions[] | {type: "listItem", content: [{type: "paragraph", content: [(. | t)]}]}]},
            {type: "paragraph", content: [("Once answered, remove the \($label) label: the next run will pick it up or split it into smaller tickets." | t)]}
          ]}' <<<"$line" >"$tmp"
        mv -f -- "$tmp" "$body_file"

        if dry; then
          jlog "DRY: ask $key — comment mentioning $(jq -r 'map(.name) | join(", ")' <<<"$mentions"), then label $hitl_label"
          continue
        fi

        before=$(comment_count "$key")
        acli jira workitem comment create --key "$key" --body-file "$body_file" >/dev/null 2>&1
        after=$(comment_count "$key")
        if ! [[ -n "$before" && -n "$after" && "$after" -gt "$before" ]]; then
          jlog "FAIL ask $key (comment count stayed at ${before:-unknown} — nothing was posted)"; continue
        fi
        # A posted comment is not enough: if acli took the file for plain text,
        # the ticket now shows raw JSON and nobody was notified. Check that
        # every mention landed, and take the comment back if not.
        read -r cid got <<<"$(last_comment_mentions "$key")"
        missing=$(jq -r --arg got "${got:-}" '[.[].id] - ($got | split(" ")) | length' <<<"$mentions")
        if [[ "$missing" != "0" ]]; then
          acli jira workitem comment delete --key "$key" --id "$cid" >/dev/null 2>&1
          jlog "FAIL ask $key (comment $cid lacked $missing mention(s); deleted it)"; continue
        fi
        jlog "OK ask $key (comment $cid mentions $(jq -r 'map(.name) | join(", ")' <<<"$mentions"))"
        commented[$key]=1
        # Recorded before the label: a failed label must not make a retry post
        # the questions a second time.
        mark_applied "$id"

        thomctl issue label add "$key" "$hitl_label" >/dev/null 2>&1
        if item_labels "$key" | grep -qxF "$hitl_label"; then
          jlog "OK label $key +$hitl_label"
        else
          jlog "FAIL label $key +$hitl_label (the questions are posted, but the next run will judge it again)"
        fi
        ;;

      assign)
        is_eligible "$key" || { jlog "REJECT assign: $key not eligible"; continue; }
        worked[$key]=1
        if dry; then
          run_jira acli jira workitem assign --key "$key" --assignee "$PC_TRACKER_EMAIL"
        else
          acli jira workitem assign --key "$key" --assignee "$PC_TRACKER_EMAIL" >/dev/null 2>&1
          now=$(item_assignee "$key")
          if [[ "$now" == "$PC_TRACKER_EMAIL" || "$now" == "$PC_TRACKER_USER" ]]; then
            jlog "OK assign $key -> $now"
            mark_applied "$id"
          else
            jlog "FAIL assign $key (assignee is '${now:-none}', not $PC_TRACKER_EMAIL)"
          fi
        fi
        ;;

      transition)
        want=$(jq -r '.status // empty' <<<"$line")
        pr=$(jq -r '.pr // empty' <<<"$line")
        is_eligible "$key" || { jlog "REJECT transition: $key not eligible"; continue; }
        # Marked before the status is validated: a rejected transition still
        # means an agent believed there was work on this item.
        worked[$key]=1

        # Two allowed destinations, and nothing else: a run can never mark an
        # item Done, reopen one, or invent a status. The review one additionally
        # demands evidence — see below.
        case "$want" in
          "${PC_STATUS_IN_PROGRESS:-__unset__}")
            ;;
          "${PC_STATUS_IN_REVIEW:-__unset__}")
            # A review transition is a claim that a pull request exists. The
            # agents cannot be trusted for that (a stalled run once queued one
            # with nothing pushed), and neither can a URL they typed: check it.
            if [[ -z "$pr" ]]; then
              jlog "REJECT transition $key -> $want: no pr field, and this status is only reachable with a pull request"; continue
            fi
            # Anchored at both ends, digits only. A glob like `pull/[0-9]*`
            # is not enough: `pull/1387/../../evil` matches it, and `gh` happily
            # normalises that back to PR 1387 — so a URL that is not a pull
            # request URL would pass the check by borrowing a real PR's number.
            if ! [[ "$pr" =~ ^https://github\.com/"$PC_REPO"/pull/[0-9]+$ ]]; then
              jlog "REJECT transition $key -> $want: pr '$pr' is not a pull request URL under $PC_REPO"; continue
            fi
            if [[ "${PAPERCUTS_DRY_JIRA:-0}" == "1" ]]; then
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
            ;;
          *)
            jlog "REJECT transition $key: status '$want' not allowed (only '${PC_STATUS_IN_PROGRESS:-none}' and '${PC_STATUS_IN_REVIEW:-none}')"; continue
            ;;
        esac

        if dry; then
          run_jira acli jira workitem transition --key "$key" --status "$want" --yes
        else
          was=$(item_status "$key")
          acli jira workitem transition --key "$key" --status "$want" --yes >/dev/null 2>&1
          now=$(item_status "$key")
          if [[ "$now" == "$want" ]]; then
            jlog "OK transition $key -> $want"
            mark_applied "$id"
          else
            # Usually the workflow does not allow this jump from where the item
            # currently sits. Name both statuses: that is the whole diagnosis,
            # and it saves opening the board to find it.
            jlog "FAIL transition $key -> $want (item is still in '${now:-unknown}'; the workflow may not allow that jump from '${was:-unknown}')"
          fi
        fi
        ;;

      create-slice)
        title=$(jq -r '.title // empty' <<<"$line")
        body_file=$(jq -r '.body_file // empty' <<<"$line")
        mode=$(jq -r '.mode // "hitl"' <<<"$line")
        relates=$(jq -r '.relates_to // empty' <<<"$line")
        if [[ -z "$title" ]]; then jlog "REJECT create-slice: missing title"; continue; fi
        if ! check_body_file "$body_file"; then
          jlog "REJECT create-slice ($title): $(body_rejected "$body_file")"; continue
        fi
        if [[ -n "$relates" ]] && ! is_eligible "$relates"; then
          jlog "REJECT create-slice: relates_to $relates not eligible"; continue
        fi
        [[ "$mode" == "afk" ]] && flag="--afk" || flag="--hitl"
        if [[ "${PAPERCUTS_DRY_JIRA:-0}" == "1" ]]; then
          jlog "DRY: thomctl issue create --parent $PC_TRACKER_PARENT --title '$title' -f $body_path $flag (then link relates-to ${relates:-none})"
          continue
        fi
        new=$(thomctl issue create --parent "$PC_TRACKER_PARENT" --title "$title" \
                -f "$body_path" $flag --json 2>/dev/null | jq -r '.key // empty')
        if [[ -n "$new" ]]; then
          jlog "OK create-slice $new ($title)"
          mark_applied "$id"
          if [[ -n "$relates" ]]; then
            thomctl issue link add "$new" --relates-to "$relates" >/dev/null 2>&1 \
              && jlog "OK link $new relates-to $relates" \
              || jlog "FAIL link $new relates-to $relates"
          fi
        else
          jlog "FAIL create-slice ($title)"
        fi
        ;;

      *)
        jlog "REJECT: unknown action '$action'"
        ;;
    esac
  done <"$f"
done

# A key that got a comment and no assign or transition is one the run looked
# at and dropped (or split: slices leave the original with a comment only).
# Record its `updated` as it stands now, after every write of this replay —
# a slice link touches the original too — so that tomorrow "unchanged" means
# "nobody but this job has touched it". Dry runs never get here with a key:
# `commented` is only set by a comment that was really posted.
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
