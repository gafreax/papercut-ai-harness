#!/bin/zsh
# Proves the Linear adapter honours the tracker contract (trackers/README.md):
# the dump hands the agents exactly the items they may touch, and the replay
# executes only validated actions, confirms each one on the tracker, and never
# repeats one that already landed.
#
# Nothing here talks to Linear or GitHub: `linear` and `gh` are stubs on PATH
# that keep their state in a JSON file in a temp dir and log every call. The
# `linear` stub mimics the two traps of the real CLI that the adapter must not
# fall into: `issue query` returns 50 items unless asked for `--limit all`, and
# `issue view` leaves resolved comment threads out.
#
# Usage: tests/linear-adapter.sh
# It runs the suite against trackers/linear.sh (must pass), then against one
# copy per disabled guard (each must fail) — the mutation check that shows the
# tests cover the guards and not just the happy path.

set -uo pipefail
HERE="${0:A:h}"
REAL="$HERE/../trackers/linear.sh"

fails=0
check() { # <description> <expected> <actual>
  if [[ "$2" == "$3" ]]; then print -r -- "  ok   $1"
  else print -r -- "  FAIL $1 (expected $2, got $3)"; (( fails++ )); fi
}

OWNER=owner@example.com
OWNER_URL=https://linear.app/acme/profiles/owner
OTHER=other@example.com
OTHER_URL=https://linear.app/acme/profiles/other

# --------------------------------------------------------------------------
# Stubs
# --------------------------------------------------------------------------
make_stubs() { # <sandbox>
  local sb="$1"; mkdir -p "$sb/bin"
  cat >"$sb/bin/linear" <<'STUB'
#!/bin/zsh
# A small in-memory Linear: $SB/db.json holds issues, members and states.
# Switches: $SB/fail_read (every read exits 1), $SB/garbage (query prints
# non-JSON and exits 0), $SB/noop (writes exit 0 and change nothing),
# $SB/fail_comments (comment list exits 1).
db="$SB/db.json"
[[ "${1:-}" == "--no-input" ]] || { print -u2 "stub: called without --no-input"; exit 64; }
shift
print -r -- "$*" >>"$SB/calls"

pos=(); labels=(); add_labels=(); typeset -A o
while (( $# )); do
  case "$1" in
    --team|--limit|--body-file|-a|--assignee|-s|--state|-t|--title|--description-file|--parent|--variable)
      o[$1]="$2"; shift 2 ;;
    -l|--label) labels+=("$2"); shift 2 ;;
    --add-label) add_labels+=("$2"); shift 2 ;;
    -*) o[$1]=1; shift ;;
    *) pos+=("$1"); shift ;;
  esac
done
o[-a]="${o[-a]:-${o[--assignee]:-}}"; o[-s]="${o[-s]:-${o[--state]:-}}"; o[-t]="${o[-t]:-${o[--title]:-}}"

save() { jq "$@" "$db" >"$db.tmp" && mv "$db.tmp" "$db"; }
tick() { save '.seq += 1'; jq -r '"2026-12-23T10:00:\(.seq | tostring | if length < 2 then "0" + . else . end).000Z"' "$db"; }
missing() { print -u2 "✗ Failed to view issue: Issue not found: $1"; exit 3; }
has() { jq -e --arg k "$1" 'any(.issues[]; .identifier == $k)' "$db" >/dev/null || missing "$1"; }
write_ok() { [[ ! -e "$SB/noop" ]]; }

case "${pos[1]:-} ${pos[2]:-} ${pos[3]:-}" in
  "issue query "*)
    [[ -e "$SB/fail_read" ]] && { print -u2 "✗ Failed to query issues: network"; exit 1; }
    [[ -e "$SB/garbage" ]] && { print -r -- "Not JSON at all"; exit 0; }
    limit="${o[--limit]:-50}"; [[ "$limit" == all ]] && limit=100000
    jq --arg t "${o[--team]:-}" --arg l "${labels[1]:-}" --argjson n "$limit" '
      [.issues[] | select(.team.key == $t) | select($l == "" or any(.labels[]; .name == $l))
       | del(.description, .comments, .creator, .parent)
      | .assignee |= (if . then {id, name, displayName, initials: "XX"} else null end)] | .[:$n]' "$db" ;;
  "issue view "*)
    [[ -e "$SB/fail_read" ]] && exit 1
    has "${pos[3]}"
    jq --arg k "${pos[3]}" --arg nc "${o[--no-comments]:-}" '
      . as $db | .issues[] | select(.identifier == $k)
      | . + {children: [$db.issues[] | select(.parent == $k) | {identifier, title, state: {name: .state.name}}]}
      # The real view has no user ids, and the parent is an object.
      | .assignee |= (if . then {name, displayName} else null end)
      | .creator |= (if . then {name, displayName} else null end)
      | .parent |= (if . then {identifier: ., title: "Title of \(.)", state: {name: "Backlog"}} else null end)
      | if $nc == "1" then del(.comments) else .comments |= map(select(.resolvedAt == null)) end' "$db" ;;
  "issue comment list")
    [[ -e "$SB/fail_read" || -e "$SB/fail_comments" ]] && exit 1
    has "${pos[4]}"
    jq --arg k "${pos[4]}" '.issues[] | select(.identifier == $k) | .comments' "$db" ;;
  "issue comment add")
    has "${pos[4]}"
    write_ok || exit 0
    ts=$(tick)
    save --arg k "${pos[4]}" --arg b "$(<${o[--body-file]})" --arg ts "$ts" \
      '(.issues[] | select(.identifier == $k)) |= (.comments += [{body: $b, createdAt: $ts, resolvedAt: null,
         user: {name: "owner@example.com", displayName: "Owner"}}] | .updatedAt = $ts)' ;;
  "issue update "*)
    has "${pos[3]}"
    write_ok || exit 0
    k="${pos[3]}"; ts=$(tick)
    if [[ -n "${o[-a]:-}" ]]; then
      save --arg k "$k" --arg a "${o[-a]}" '(.members[] | select(.email == $a) | {id, name, displayName}) as $m
        | (.issues[] | select(.identifier == $k)).assignee = $m'
    fi
    if [[ -n "${o[-s]:-}" ]]; then
      jq -e --arg s "${o[-s]}" 'any(.states[]; .name == $s)' "$db" >/dev/null \
        || { print -u2 "✗ Failed to update issue: unknown state ${o[-s]}"; exit 1; }
      save --arg k "$k" --arg s "${o[-s]}" '(.states[] | select(.name == $s)) as $st | (.issues[] | select(.identifier == $k)).state = $st'
    fi
    for l in $add_labels; do
      save --arg k "$k" --arg l "$l" '(.issues[] | select(.identifier == $k)).labels += [{name: $l}]'
    done
    save --arg k "$k" --arg ts "$ts" '(.issues[] | select(.identifier == $k)).updatedAt = $ts' ;;
  "issue create "*)
    write_ok || exit 0
    [[ -n "${o[--parent]:-}" ]] && has "${o[--parent]}"
    ts=$(tick); n=$(jq '.issues | length + 1000' "$db")
    save --arg id "ABC-$n" --arg t "${o[-t]}" --arg d "$(<${o[--description-file]})" \
      --arg team "${o[--team]}" --arg p "${o[--parent]:-}" --arg ts "$ts" \
      --argjson labels "$(print -rl -- $labels | jq -R '{name: .}' | jq -sc .)" '
      .issues += [{identifier: $id, title: $t, description: $d, url: "https://linear.app/acme/issue/\($id)",
        updatedAt: $ts, priority: 0, state: {name: "Backlog", type: "backlog"}, assignee: null,
        labels: $labels, team: {key: $team}, parent: (if $p == "" then null else $p end),
        creator: (.members[0] | {id, name, displayName}), comments: []}]'
    print -r -- "Created ABC-$n" ;;
  "api "*)
    # Only the read-only identity lookup the adapter makes.
    [[ -e "$SB/fail_read" ]] && exit 1
    k="${o[--variable]#id=}"; has "$k"
    jq --arg k "$k" '.issues[] | select(.identifier == $k)
      | {data: {issue: {assignee: (if .assignee then {id: .assignee.id} else null end),
                        creator: (if .creator then {id: .creator.id} else null end)}}}' "$db" ;;
  "team members "*)
    [[ -e "$SB/fail_read" ]] && exit 1
    jq '.members' "$db" ;;
  *)
    print -u2 "stub: unexpected call: ${pos[*]}"; exit 64 ;;
esac
STUB
  cat >"$sb/bin/gh" <<'STUB'
#!/bin/zsh
# gh pr view <url> --json state --jq .state
# Like the real one, it normalises a path that walks back to a pull request.
print -r -- "gh $*" >>"$SB/calls"
case "$3" in
  https://github.com/org/repo/pull/42|https://github.com/org/repo/pull/42/*) print -r -- OPEN ;;
  https://github.com/org/repo/pull/7)  print -r -- CLOSED ;;
  *) print -u2 "no pull request found"; exit 1 ;;
esac
STUB
  chmod +x "$sb"/bin/*
}

# One issue as `linear issue query --json` returns it, plus what `view` adds.
issue() { # <key> <priority> <state type> <assignee email|""> <labels csv> [team]
  jq -nc --arg k "$1" --argjson p "$2" --arg st "$3" --arg a "$4" --arg l "$5" --arg t "${6:-ABC}" '{
    identifier: $k, title: "Title of \($k)", description: "Description of \($k)",
    url: "https://linear.app/acme/issue/\($k)", updatedAt: "2026-12-20T09:00:00.000Z",
    priority: $p,
    state: ({backlog: {name: "Backlog"}, unstarted: {name: "Todo"}, started: {name: "In Progress"},
             completed: {name: "Done"}, canceled: {name: "Canceled"}, duplicate: {name: "Duplicate"}}[$st] + {type: $st}),
    assignee: (if $a == "" then null else $a end),
    labels: ($l | split(",") | map({name: .})), team: {key: $t}, parent: null,
    creator: "other@example.com", comments: []}'
}

make_db() { # <sandbox>
  local sb="$1"
  {
    issue ABC-1  3 backlog   ""      papercut
    issue ABC-2  1 started   "$OWNER" papercut,Console
    issue ABC-3  0 unstarted ""      papercut
    issue ABC-4  2 backlog   "$OTHER" papercut
    issue ABC-5  2 backlog   ""      papercut,hitl
    issue ABC-6  1 completed ""      papercut
    issue ABC-7  1 canceled  ""      papercut
    issue ABC-8  1 duplicate ""      papercut
    issue ABC-9  1 backlog   ""      Bug
    issue XYZ-1  1 backlog   ""      papercut XYZ
    issue ABC-10 4 unstarted ""      papercut
    # Enough low-priority items to push the total past the CLI's default of 50.
    # Already the owner's, so the dump has nothing to assign among them.
    for i in {100..154}; do issue ABC-$i 4 backlog "$OWNER" papercut; done
  } | jq -s --arg ou "$OWNER_URL" --arg xu "$OTHER_URL" '{
    seq: 0,
    issues: (map(
      if .identifier == "ABC-1" then .comments = [
          {body: "Second, answered", createdAt: "2026-12-02T10:00:00.000Z", resolvedAt: null, user: {name: "other@example.com", displayName: "Other"}},
          {body: "First, resolved thread", createdAt: "2026-12-01T10:00:00.000Z", resolvedAt: "2026-12-03T10:00:00.000Z", user: {name: "owner@example.com", displayName: "Owner"}},
          {body: "From an integration", createdAt: "2026-12-04T10:00:00.000Z", resolvedAt: null, user: null}]
      elif .identifier == "ABC-2" then .creator = "owner@example.com"
      else . end)),
    # As the real CLI: `name` is the full name, never the email.
    members: [
      {id: "u-owner", name: "Olive Owner", displayName: "olive", email: "owner@example.com", url: $ou},
      {id: "u-other", name: "Oscar Other", displayName: "oscar", email: "other@example.com", url: $xu}],
    states: [
      {name: "Backlog", type: "backlog"}, {name: "Todo", type: "unstarted"},
      {name: "In Progress", type: "started"}, {name: "To  Review", type: "started"},
      {name: "Done", type: "completed"}]
  }
  # Users as the API has them: an id, the full name, a display name.
  | .members as $m
  | .issues |= map(.assignee |= (. as $e | if . then ($m[] | select(.email == $e) | {id, name, displayName}) else null end)
                 | .creator |= (. as $e | $m[] | select(.email == $e) | {id, name, displayName}))
  ' >"$sb/db.json"
}

field() { jq -r --arg k "$2" ".issues[] | select(.identifier == \$k) | $3" "$1/db.json"; }

# --------------------------------------------------------------------------
# Suite
# --------------------------------------------------------------------------
run_suite() { # <linear.sh to test>
  local adapter="$1" sb run
  sb="$(mktemp -d)"; run="$sb/run"
  mkdir -p "$run" "$sb/checkout"
  make_stubs "$sb"; make_db "$sb"
  export SB="$sb" PATH="$sb/bin:$PATH" PC_CHECKOUT="$sb/checkout" PC_TRACKER_CWD="" \
         PC_TRACKER_TEAM=ABC PC_TRACKER_LABEL=papercut PC_TRACKER_PARENT="" \
         PC_TRACKER_EMAIL="$OWNER" PC_TRACKER_USER=owner PC_TRACKER_ACCOUNT_ID="" \
         PC_STATUS_IN_PROGRESS="In Progress" PC_STATUS_IN_REVIEW="To  Review" \
         PC_REPO=org/repo PC_EXCLUDE_LABELS="hitl ready-for-human"
  unset PAPERCUTS_DRY_JIRA
  dump() { zsh "$adapter" dump "$1" >/dev/null 2>&1; }
  replay() { zsh "$adapter" replay "$run" >/dev/null 2>&1; }
  count() { local n; n=$(grep -cE -- "$1" "$2" 2>/dev/null); print -r -- "${n:-0}"; }
  writes() { count "^issue (comment add|update|create) ${1:-}" "$sb/calls"; }
  logged() { count "$1" "$run/jira-actions.log"; }

  print -r -- "dump: eligibility, ordering, every item"
  dump "$run"; check "dump exits 0" 0 $?
  check "eligible count: open, in team and label, unassigned or mine, no hitl, past the 50 default" \
    59 "$(wc -l <"$run/eligible.txt" | tr -d ' ')"
  check "highest priority first" ABC-2 "$(sed -n 1p "$run/eligible.txt")"
  check "then medium" ABC-1 "$(sed -n 2p "$run/eligible.txt")"
  check "low keeps the tracker order" ABC-10 "$(sed -n 3p "$run/eligible.txt")"
  check "no priority sorts last" ABC-3 "$(tail -1 "$run/eligible.txt")"
  check "the 55th low item is there (not truncated)" 1 "$(grep -cx ABC-154 "$run/eligible.txt")"
  check "assigned to someone else is out" 0 "$(grep -cx ABC-4 "$run/eligible.txt")"
  check "hitl is out" 0 "$(grep -cx ABC-5 "$run/eligible.txt")"
  check "completed, canceled and duplicate are out" 0 "$(grep -cxE 'ABC-[678]' "$run/eligible.txt")"
  check "outside the label is out" 0 "$(grep -cx ABC-9 "$run/eligible.txt")"
  check "candidates hold the assignee by name and id" "oscar|u-other" \
    "$(jq -r '.[] | select(.key == "ABC-4") | "\(.assignee)|\(.assignee_id)"' "$run/candidates.json")"
  check "candidates carry summary and status" "Title of ABC-2|In Progress" \
    "$(jq -r '.[] | select(.key == "ABC-2") | "\(.summary)|\(.status)"' "$run/candidates.json")"
  check "issue file has summary and description" "Title of ABC-1|Description of ABC-1" \
    "$(jq -r '"\(.summary)|\(.description)"' "$run/issues/ABC-1.json")"
  check "priority is a name" "Urgent|Medium|None" \
    "$(jq -rs 'map(.priority) | join("|")' "$run/issues/ABC-2.json" "$run/issues/ABC-1.json" "$run/issues/ABC-3.json")"
  check "comments oldest first, resolved threads included, author unknown when null" \
    "Owner:First, resolved thread|Other:Second, answered|unknown:From an integration" \
    "$(jq -r '.comments | map("\(.author):\(.body)") | join("|")' "$run/issues/ABC-1.json")"
  check "comments carry created" "2026-12-01T10:00:00.000Z" "$(jq -r '.comments[0].created' "$run/issues/ABC-1.json")"
  check "updated.tsv verbatim, read after the dump's own assign" "ABC-1"$'\t'"$(field "$sb" ABC-1 .updatedAt)" "$(grep '^ABC-1	' "$run/updated.tsv")"
  check "updated.tsv verbatim for an untouched item" "ABC-2"$'\t'"2026-12-20T09:00:00.000Z" "$(grep '^ABC-2	' "$run/updated.tsv")"
  check "an issue file per eligible key" 59 "$(ls "$run/issues" | wc -l | tr -d ' ')"
  check "unassigned eligible items are assigned to the owner" "u-owner u-owner u-owner" \
    "$(jq -r '[.issues[] | select(.identifier == ("ABC-1", "ABC-3", "ABC-10")) | .assignee.id] | join(" ")' "$sb/db.json")"
  check "excluded, closed and others' items are not assigned" "u-other null null null" \
    "$(jq -r '[.issues[] | select(.identifier == ("ABC-5", "ABC-6", "ABC-8", "ABC-4")) | .assignee.id // "null"] | join(" ")' "$sb/db.json")"
  check "one assign per unassigned eligible item, nothing else written" 3 "$(writes)"
  check "candidates show the new owner" "u-owner" "$(jq -r '.[] | select(.key == "ABC-1") | .assignee_id' "$run/candidates.json")"
  check "the owner's own items are eligible, though their name is not the email" 1 "$(count '^ABC-2$' "$run/eligible.txt")"
  check "issue file carries the parent key" "null" "$(jq -r '.parent' "$run/issues/ABC-1.json")"

  print -r -- "dump: scope.parent narrows to that issue's sub-issues"
  jq '(.issues[] | select(.identifier == "ABC-3" or .identifier == "ABC-10")).parent = "ABC-1"' "$sb/db.json" >"$sb/db.tmp" && mv "$sb/db.tmp" "$sb/db.json"
  PC_TRACKER_PARENT=ABC-1 dump "$sb/run-parent"
  check "only the parent's children" "ABC-10 ABC-3" "$(tr '\n' ' ' <"$sb/run-parent/eligible.txt" | sed 's/ $//')"
  check "a sub-issue's file names its parent" "ABC-1" "$(jq -r '.parent' "$sb/run-parent/issues/ABC-3.json")"

  print -r -- "dump: an assign that does not land"
  make_db "$sb"; touch "$sb/noop"
  zsh "$adapter" dump "$sb/run-noop" >/dev/null 2>"$sb/noop.err"; check "dump still exits 0" 0 $?
  rm "$sb/noop"
  check "the failure is reported" 1 "$(count 'could not assign ABC-1 ' "$sb/noop.err")"
  check "candidates keep it unassigned" null "$(jq -r '.[] | select(.key == "ABC-1") | .assignee_id' "$sb/run-noop/candidates.json")"
  check "it stays eligible, as in jira.sh" 1 "$(count '^ABC-1$' "$sb/run-noop/eligible.txt")"

  print -r -- "dump: dry mode assigns nothing"
  make_db "$sb"; before=$(writes)
  PAPERCUTS_DRY_JIRA=1 dump "$sb/run-dry"
  check "dry dump writes nothing" "$before" "$(writes)"
  check "dry dump shows the item as the owner's" "u-owner" "$(jq -r '.[] | select(.key == "ABC-1") | .assignee_id' "$sb/run-dry/candidates.json")"
  check "and the tracker still has it unassigned" null "$(field "$sb" ABC-1 '.assignee.id // "null"')"

  print -r -- "dump: fails loudly"
  touch "$sb/fail_read"; dump "$sb/run-fail"; check "CLI failure aborts the dump" 1 $(( $? != 0 )); rm "$sb/fail_read"
  touch "$sb/garbage"; dump "$sb/run-garbage"; check "non-JSON output aborts the dump" 1 $(( $? != 0 )); rm "$sb/garbage"
  touch "$sb/fail_comments"; dump "$sb/run-nocomments"; check "unreadable comments abort the dump" 1 $(( $? != 0 )); rm "$sb/fail_comments"
  PC_TRACKER_TEAM="" dump "$sb/run-noteam"; check "no team configured aborts the dump" 1 $(( $? != 0 ))
  PC_TRACKER_EMAIL=stranger@example.com dump "$sb/run-stranger"; check "an owner outside the team aborts the dump" 1 $(( $? != 0 ))

  # From here on the replay works on a fresh tracker and a small, known
  # authorisation list.
  make_db "$sb"
  print -rl -- ABC-1 ABC-2 ABC-3 >"$run/eligible.txt"
  mkdir -p "$run/jira-actions" "$run/comments" "$run/slices"
  q="$run/jira-actions"

  print -r -- "replay: validation"
  print -r -- "hello" >"$run/comments/ok.md"
  print -r -- "outside" >"$sb/outside.md"
  {
    print -r -- '{"action":"comment","key":"ABC-4","body_file":"'$run'/comments/ok.md"}'
    print -r -- '{"action":"comment","key":"","body_file":"'$run'/comments/ok.md"}'
    print -r -- '{"action":"comment","key":"@git","body_file":"'$run'/comments/ok.md"}'
    print -r -- '{"action":"comment","key":"https://linear.app/acme/issue/ABC-4\nABC-1","body_file":"'$run'/comments/ok.md"}'
    print -r -- '{"action":"comment","key":"ABC-1","body_file":"'$sb'/outside.md"}'
    print -r -- '{"action":"comment","key":"ABC-1","body_file":"'$run'/../outside.md"}'
    print -r -- '{"action":"assign","key":"ABC-4"}'
    print -r -- '{"action":"transition","key":"ABC-1","status":"Done"}'
    print -r -- '{"action":"transition","key":"ABC-1","status":"To  Review"}'
    print -r -- '{"action":"transition","key":"ABC-1","status":"To  Review","pr":"https://github.com/org/repo/pull/42/../../x"}'
    print -r -- '{"action":"transition","key":"ABC-1","status":"To  Review","pr":"https://github.com/evil/repo/pull/42"}'
    print -r -- '{"action":"transition","key":"ABC-1","status":"To  Review","pr":"https://github.com/org/repo/pull/99"}'
    print -r -- '{"action":"transition","key":"ABC-1","status":"To  Review","pr":"https://github.com/org/repo/pull/7"}'
    print -r -- '{"action":"transition","key":"ABC-4","status":"In Progress"}'
    print -r -- '{"action":"ask","key":"ABC-1","questions":[]}'
    print -r -- '{"action":"ask","key":"ABC-4","questions":["Why?"]}'
    print -r -- '{"action":"create-slice","title":"Piece","body_file":"'$run'/comments/ok.md","mode":"afk","relates_to":"ABC-4"}'
    print -r -- '{"action":"create-slice","title":"","body_file":"'$run'/comments/ok.md","mode":"afk","relates_to":"ABC-1"}'
    print -r -- '{"action":"create-slice","title":"Piece","body_file":"'$sb'/outside.md","mode":"afk","relates_to":"ABC-1"}'
    print -r -- '{"action":"close","key":"ABC-1"}'
    print -r -- 'not json'
  } >"$q/bad.jsonl"
  before=$(writes)
  replay
  check "nothing invalid reached the tracker" "$before" "$(writes)"
  check "every invalid line rejected" 21 "$(logged REJECT)"
  check "the PR checks ran for the well-formed URLs only" 2 "$(count '^gh ' "$sb/calls")"
  rm "$q/bad.jsonl"; : >"$run/jira-actions.log"

  print -r -- "replay: hostile body files are refused without being read"
  # A replay that reads a FIFO blocks forever: run it with a deadline, and
  # open the FIFOs for writing afterwards so a stuck reader is released.
  replay_bounded() {
    zsh "$adapter" replay "$run" >/dev/null 2>&1 &
    local pid=$! i
    for i in {1..150}; do
      kill -0 $pid 2>/dev/null || { wait $pid; return $?; }
      sleep 0.2
    done
    kill $pid 2>/dev/null
    for f in "$run/comments/pipe" "$sb/elsewhere/pipe"; do [[ -p "$f" ]] && { exec 3<>"$f"; exec 3>&-; }; done
    return 124
  }
  mkdir -p "$sb/elsewhere/inner"
  print -r -- "secret" >"$sb/elsewhere/secret"
  mkfifo "$run/comments/pipe" "$sb/elsewhere/pipe"
  ln -s "$sb/elsewhere/inner" "$run/comments/d"
  ln "$sb/elsewhere/secret" "$run/comments/hardlink.md"
  ln -s "$sb/elsewhere/secret" "$run/comments/symlink.md"
  head -c 70000 /dev/zero | tr '\0' a >"$run/comments/big.md"
  {
    print -r -- '{"action":"comment","key":"ABC-1","body_file":"'$run'/comments/pipe"}'
    print -r -- '{"action":"comment","key":"ABC-1","body_file":"'$run'/comments/d/../pipe"}'
    print -r -- '{"action":"comment","key":"ABC-1","body_file":"'$run'/comments/hardlink.md"}'
    print -r -- '{"action":"comment","key":"ABC-1","body_file":"'$run'/comments/symlink.md"}'
    print -r -- '{"action":"create-slice","title":"Big","body_file":"'$run'/comments/big.md","mode":"afk","relates_to":"ABC-1"}'
  } >"$q/hostile.jsonl"
  before=$(writes)
  replay_bounded; check "the replay finishes (no FIFO read)" 0 $?
  check "nothing hostile reached the tracker" "$before" "$(writes)"
  check "a FIFO in the run dir is refused" 1 "$(logged 'comments/pipe.*not a regular file')"
  check "a FIFO behind a symlinked dir is refused, raw and resolved path named" 1 \
    "$(logged "body_file '$run/comments/d/../pipe' \\(resolved '${sb:P}/elsewhere/pipe'\\) rejected: outside the run dir")"
  check "a hard link is refused" 1 "$(logged 'hardlink.md.*hard links')"
  check "a symlink out of the run dir is refused" 1 "$(logged 'symlink.md.*outside the run dir')"
  check "an oversized body is refused" 1 "$(logged 'big.md.*larger than')"
  rm "$q/hostile.jsonl"; : >"$run/jira-actions.log"

  print -r -- "replay: valid actions land and are confirmed"
  print -r -- "morning" >"$run/comments/ABC-1.md"
  print -r -- "slice body https://linear.app/acme/profiles/other end" >"$run/slices/s1.md"
  print -r -- "ping https://linear.app/acme/profiles/other?x=1 and linear.app/other-ws/profiles/bob/activity ok" >"$run/comments/ABC-2.md"
  {
    print -r -- '{"action":"comment","key":"ABC-1","body_file":"'$run'/comments/ABC-1.md"}'
    print -r -- '{"action":"comment","key":"ABC-2","body_file":"'$run'/comments/ABC-2.md"}'
    print -r -- '{"action":"assign","key":"ABC-2","assignee":"other@example.com"}'
    print -r -- '{"action":"transition","key":"ABC-2","status":"To  Review","pr":"https://github.com/org/repo/pull/42"}'
    print -r -- '{"action":"ask","key":"ABC-3","questions":["Which tables?","Sticky header?","Ask https://linear.app/elsewhere/profiles/eve please"]}'
    print -r -- '{"action":"create-slice","title":"Piece one","body_file":"'$run'/slices/s1.md","mode":"afk","relates_to":"ABC-1"}'
    print -r -- '{"action":"create-slice","title":"Piece two https://linear.app/acme/profiles/other","body_file":"'$run'/slices/s1.md","mode":"hitl","relates_to":"ABC-1"}'
  } >"$q/ok.jsonl"
  replay
  check "comment posted" "morning" "$(field "$sb" ABC-1 '.comments[-1].body')"
  check "profile URLs stripped from an agent comment" "ping  and  ok" "$(field "$sb" ABC-2 '.comments[-1].body')"
  check "profile URL stripped from an agent question" 0 "$(field "$sb" ABC-3 '.comments[-1].body' | grep -c 'elsewhere/profiles')"
  check "the question itself is kept" 1 "$(field "$sb" ABC-3 '.comments[-1].body' | grep -c '^3\. Ask  please$')"
  check "profile URL stripped from a slice body" "slice body  end" \
    "$(jq -r '.issues[] | select(.title == "Piece one") | .description' "$sb/db.json")"
  check "every strip logged (two slice bodies, one title)" 5 "$(logged 'STRIP profile')"
  check "assign goes to the owner, whatever the queue says" "u-owner" "$(field "$sb" ABC-2 '.assignee.id')"
  check "transition to a two-space status" "To  Review" "$(field "$sb" ABC-2 '.state.name')"
  check "ask mentions the owner by profile URL" 1 "$(field "$sb" ABC-3 '.comments[-1].body' | grep -cF "$OWNER_URL")"
  check "ask mentions the reporter too" 1 "$(field "$sb" ABC-3 '.comments[-1].body' | grep -cF "$OTHER_URL")"
  check "ask lists the questions" 2 "$(field "$sb" ABC-3 '.comments[-1].body' | grep -cE '^[12]\. (Which tables|Sticky header)\?$')"
  check "ask adds the first exclude label" "hitl" "$(field "$sb" ABC-3 '[.labels[].name] | map(select(. == "hitl")) | join(",")')"
  check "ask keeps the other labels" "papercut" "$(field "$sb" ABC-3 '.labels[0].name')"
  check "afk slice: sub-issue of relates_to, scope label only" "ABC-1|papercut" \
    "$(jq -r '.issues[] | select(.title == "Piece one") | "\(.parent)|\([.labels[].name] | join(","))"' "$sb/db.json")"
  check "hitl slice also carries the hitl label" "papercut,hitl" \
    "$(jq -r '.issues[] | select(.title | startswith("Piece two")) | [.labels[].name] | join(",")' "$sb/db.json")"
  check "profile URL stripped from a slice title" "Piece two " "$(jq -r '.issues[] | select(.title | startswith("Piece two")) | .title' "$sb/db.json")"
  check "slices skip the team's default template" 2 "$(grep -c '^issue create .*--no-use-default-template' "$sb/calls")"
  check "every valid action logged OK" 7 "$(logged '] OK (comment|assign|transition|ask|create-slice) ')"
  check "comment-only key parked with the value after the write" "$(field "$sb" ABC-1 .updatedAt)" \
    "$(awk -F'\t' '$1 == "ABC-1" { print $2 }' "$run/parked.tsv")"
  check "ask-only key parked too" 1 "$(grep -c '^ABC-3	' "$run/parked.tsv")"
  check "worked key not parked" 0 "$(grep -c '^ABC-2	' "$run/parked.tsv")"

  print -r -- "replay: the ledger makes it repeatable"
  before=$(writes)
  replay
  check "second replay writes nothing" "$before" "$(writes)"
  check "second replay skips all seven" 7 "$(logged SKIP)"
  check "parked again after a skipped comment" 1 "$(grep -c '^ABC-1	' "$run/parked.tsv")"
  print -r -- "rewritten" >"$run/comments/ABC-1.md"
  replay
  check "a rewritten body is a new comment" "rewritten" "$(field "$sb" ABC-1 '.comments[-1].body')"
  rm "$q/ok.jsonl"; : >"$run/jira-actions.log"

  print -r -- "replay: a write that exits 0 but does not land is a failure"
  print -r -- "retry me" >"$run/comments/r.md"
  {
    print -r -- '{"action":"comment","key":"ABC-2","body_file":"'$run'/comments/r.md"}'
    print -r -- '{"action":"assign","key":"ABC-1"}'
    print -r -- '{"action":"transition","key":"ABC-1","status":"In Progress"}'
    print -r -- '{"action":"ask","key":"ABC-1","questions":["Really?"]}'
    print -r -- '{"action":"create-slice","title":"Piece three","body_file":"'$run'/slices/s1.md","mode":"afk","relates_to":"ABC-2"}'
  } >"$q/retry.jsonl"
  ledger_before=$(count . "$run/jira-actions.applied")
  touch "$sb/noop"; replay
  check "all five reported FAIL" 5 "$(logged '] FAIL ')"
  check "none reported OK" 0 "$(logged '] OK ')"
  check "nothing recorded in the ledger" "$ledger_before" "$(count . "$run/jira-actions.applied")"
  rm "$sb/noop"; replay
  check "retried once the tracker recovers" 5 "$(logged '] OK (comment|assign|transition|ask|create-slice) ')"
  check "the retried transition landed" "In Progress" "$(field "$sb" ABC-1 '.state.name')"
  rm "$q/retry.jsonl"; : >"$run/jira-actions.log"

  print -r -- "replay: dry mode writes nothing"
  print -r -- "dry" >"$run/comments/d.md"
  {
    print -r -- '{"action":"comment","key":"ABC-1","body_file":"'$run'/comments/d.md"}'
    print -r -- '{"action":"assign","key":"ABC-3"}'
    print -r -- '{"action":"transition","key":"ABC-3","status":"To  Review","pr":"https://github.com/org/repo/pull/42"}'
    print -r -- '{"action":"ask","key":"ABC-2","questions":["Dry?"]}'
    print -r -- '{"action":"create-slice","title":"Dry piece","body_file":"'$run'/slices/s1.md","mode":"afk","relates_to":"ABC-1"}'
  } >"$q/dry.jsonl"
  before=$(writes); ledger_before=$(grep -c . "$run/jira-actions.applied")
  PAPERCUTS_DRY_JIRA=1 replay
  check "dry: no write calls" "$before" "$(writes)"
  check "dry: nothing added to the ledger" "$ledger_before" "$(grep -c . "$run/jira-actions.applied")"
  check "dry: every action logged as DRY (the PR check too)" 6 "$(logged 'DRY')"
  check "dry: nothing parked" 0 "$(grep -c . "$run/parked.tsv")"

  print -r -- "replay: never writes through a symlinked directory of its own"
  rm "$q/dry.jsonl"; : >"$run/jira-actions.log"
  rm -rf "$run/posted" "$run/asks"
  ln -s "$sb/elsewhere/inner" "$run/posted"; ln -s "$sb/elsewhere/inner" "$run/asks"
  print -r -- "fresh" >"$run/comments/fresh.md"
  { print -r -- '{"action":"comment","key":"ABC-1","body_file":"'$run'/comments/fresh.md"}'
    print -r -- '{"action":"ask","key":"ABC-2","questions":["Through a link?"]}'; } >"$q/links.jsonl"
  before=$(writes)
  unset PAPERCUTS_DRY_JIRA; replay
  check "nothing written outside the run dir" 0 "$(ls "$sb/elsewhere/inner" | wc -l | tr -d ' ')"
  check "nothing posted" "$before" "$(writes)"
  check "both reported FAIL" 2 "$(logged 'FAIL (comment|ask) ABC-[12]: cannot write')"

  print -r -- "replay: refuses to start on a planted log, ledger or parked file"
  run2="$sb/run2"; mkdir -p "$run2"; cp "$run/eligible.txt" "$run2/"
  ln -s "$sb/elsewhere/log" "$run2/jira-actions.log"
  zsh "$adapter" replay "$run2" >/dev/null 2>&1; check "replay aborts" 1 $(( $? != 0 ))
  check "the symlink target was not created" 0 "$(ls "$sb/elsewhere" | grep -c '^log$')"
  rm "$run2/jira-actions.log"; ln "$sb/elsewhere/secret" "$run2/parked.tsv"
  zsh "$adapter" replay "$run2" >/dev/null 2>&1; check "a hard-linked parked.tsv aborts too" 1 $(( $? != 0 ))
  check "and is not truncated" "secret" "$(<"$sb/elsewhere/secret")"

  rm -rf "$sb"
}

print -r -- "== real trackers/linear.sh"
run_suite "$REAL"
real_fails=$fails

# Each mutant disables one guard; the suite must notice every one.
typeset -A mutants=(
  "eligible-key check"   's/^is_eligible() .*/is_eligible() { return 0; }/'
  "ledger"               's/^already_applied() .*/already_applied() { return 1; }/'
  "status allow-list"    's/^status_allowed() .*/status_allowed() { return 0; }/'
  "status read-back"     's/^landed() .*/landed() { return 0; }/'
  "comment read-back"    's/^comment_landed() .*/comment_landed() { return 0; }/'
  "body: run-dir prefix"   '/# guard:prefix$/d'
  "body: regular file"     '/# guard:regular$/d'
  "body: hard links"       '/# guard:nlink$/d'
  "body: size cap"         '/# guard:size$/d'
  "own dir: symlink"       '/# guard:own-dir-symlink$/d'
  "own files: planted"     '/# guard:own-files$/d'
  "dump assign"          's/^assign_owner() .*/assign_owner() { return 0; }/'
  "assign read-back"     's/^assign_owner() .*/assign_owner() { lin issue update "$1" --assignee "$PC_TRACKER_EMAIL" >\/dev\/null 2>\&1; }/'
  "owner compared by name" 's/assignee_id: (.assignee.id \/\/ null)/assignee_id: (.assignee.name \/\/ null)/'
  "profile URL strip"    's/^strip_profiles() .*/strip_profiles() { cat; }/'
  "PR URL anchoring"     's/^pr_url_ok() .*/pr_url_ok() { [[ "$1" == https:\/\/github.com\/"$PC_REPO"\/pull\/* ]]; }/'
)
mutant_ok=1
for name in ${(ok)mutants}; do
  print -r -- "== mutant: $name disabled (must FAIL)"
  mutant="$(mktemp -d)/linear.sh"
  sed "${mutants[$name]}" "$REAL" >"$mutant"
  cmp -s "$REAL" "$mutant" && { print -r -- "mutation '$name' did not apply"; exit 2; }
  fails=0
  run_suite "$mutant" >"$mutant.log"
  grep FAIL "$mutant.log"
  print -r -- "   -> $fails failing checks"
  (( fails > 0 )) || mutant_ok=0
done

print -r -- "real failures: $real_fails, every mutant caught: $(( mutant_ok ))"
(( real_fails == 0 && mutant_ok == 1 ))
