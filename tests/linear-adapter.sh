#!/bin/zsh
# Proves the Linear adapter honours the tracker contract (trackers/README.md):
# the dump hands the agents exactly the items they may touch, and the replay
# executes only validated actions, confirms each one on the tracker, and never
# repeats one that already landed or could not be confirmed.
#
# Nothing here talks to Linear or GitHub: `linear` and `gh` are stubs on PATH
# that keep their state in a JSON file in a temp dir and log every call,
# together with the directory and the environment they were started with. The
# stub has the real CLI's shapes and traps: `issue query` returns 50 items
# unless asked for `--limit all`, `issue view` leaves resolved threads out and
# has no user ids, users' `name` is the full name, team and label match
# without case, and a new comment does not change the issue's updatedAt.
#
# Usage: tests/linear-adapter.sh
# It runs the suite against trackers/linear.sh (must pass), then against one
# copy per disabled guard (each must fail), in parallel — the mutation check
# that shows the tests cover the guards and not just the happy path.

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
# Stubs. They find their state next to themselves: the adapter starts them
# with an environment rebuilt from scratch, so no variable reaches them.
# --------------------------------------------------------------------------
make_stubs() { # <sandbox>
  local sb="$1"; mkdir -p "$sb/bin"
  cat >"$sb/bin/linear" <<'STUB'
#!/bin/zsh
# A small in-memory Linear: $SB/db.json holds issues, members and states.
# Switches (files in $SB): read_exit (reads exit with that code), write_exit
# (writes exit with that code, changing nothing), noop (writes exit 0 and
# change nothing), mangle (a posted comment comes out different), readback_fail
# (reads fail once anything was written), garbage (query prints non-JSON),
# fail_comments, fail_members, bad_shape.
SB="${0:A:h:h}"
db="$SB/db.json"
print -r -- "${PWD:P}|${LINEAR_API_KEY-unset}|${LINEAR_GRAPHQL_ENDPOINT-unset}|${LINEAR_IGNORE_ENV_FILE-unset}|${GH_TOKEN-unset}|${GIT_CONFIG_COUNT-unset}" >>"$SB/env.linear"
[[ "${1:-}" == "--version" ]] && { print -r -- "linear $(cat "$SB/version" 2>/dev/null || print 4.3.0)"; exit 0; }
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
tick() { save '.seq += 1'; jq -r '"2026-12-23T10:\(.seq | tostring | ("0000" + .)[-4:]).000Z"' "$db"; }
missing() { print -u2 "✗ Failed to view issue: Issue not found: $1"; exit 3; }
has() { jq -e --arg k "$1" 'any(.issues[]; .identifier == $k)' "$db" >/dev/null || missing "$1"; }
read_gate() {
  [[ -e "$SB/read_exit" ]] && { print -u2 "✗ Request failed: rate limited (HTTP 429, request-id r-1)"; exit "$(<$SB/read_exit)"; }
  [[ -e "$SB/readback_fail" && ( -e "$SB/wrote" || -e "$SB/attempted" ) ]] && { print -u2 "✗ Request failed: timed out (HTTP 504, request-id r-2)"; exit 5; }
  [[ -e "$SB/readback_fail_state" && -e "$SB/wrote_state" ]] && { print -u2 "✗ Request failed: timed out (HTTP 504, request-id r-5)"; exit 5; }
  return 0
}
write_gate() {
  touch "$SB/attempted"
  [[ -e "$SB/write_exit" ]] && { print -u2 "✗ Request failed: rate limited (HTTP 429, request-id r-3)"; exit "$(<$SB/write_exit)"; }
  [[ -e "$SB/noop" ]] && exit 0
  touch "$SB/wrote"
}

case "${pos[1]:-} ${pos[2]:-} ${pos[3]:-}" in
  "issue query "*)
    read_gate
    [[ -e "$SB/garbage" ]] && { print -r -- "Not JSON at all"; exit 0; }
    limit="${o[--limit]:-50}"; [[ "$limit" == all ]] && limit=100000
    jq --arg t "${o[--team]:-}" --arg l "${labels[1]:-}" --argjson n "$limit" --arg bad "$([[ -e $SB/bad_shape ]] && print 1)" '
      [.issues[] | select((.team.key | ascii_downcase) == ($t | ascii_downcase))
       | select($l == "" or any(.labels[]; (.name | ascii_downcase) == ($l | ascii_downcase)))
       | (if .query_unassigned then .assignee = null else . end)
       | del(.description, .comments, .creator, .parent, .query_unassigned)
       | .assignee |= (if . then {id, name, displayName, initials: "XX"} else null end)] | .[:$n]
      | if $bad == "1" then .[0].state |= del(.type) else . end' "$db" ;;
  "issue view "*)
    read_gate
    has "${pos[3]}"
    jq --arg k "${pos[3]}" --arg nc "${o[--no-comments]:-}" '
      . as $db | .issues[] | select(.identifier == $k)
      | . + {children: [$db.issues[] | select(.parent == $k) | {identifier, title, state: {name: .state.name}}]}
      # The real view has no user ids, and the parent is an object.
      | .assignee |= (if . then {name, displayName} else null end)
      | .creator |= (if . then {name, displayName} else null end)
      | .parent |= (if . then {identifier: ., title: "Title of \(.)", state: {name: "Backlog"}} else null end)
      | del(.query_unassigned)
      | if $nc == "1" then del(.comments) else .comments |= map(select(.resolvedAt == null)) end' "$db" ;;
  "issue comment list")
    read_gate
    [[ -e "$SB/fail_comments" ]] && { print -u2 "✗ Failed to list comments"; exit 1; }
    has "${pos[4]}"
    jq --arg k "${pos[4]}" '.issues[] | select(.identifier == $k) | .comments' "$db" ;;
  "issue comment add")
    has "${pos[4]}"
    write_gate
    ts=$(tick); body="$(<${o[--body-file]})"; author=u-owner
    # reformat: Linear re-serialises our text. mangle: someone else's comment lands instead.
    [[ -e "$SB/reformat" ]] && body="${body//
/ }  (re-serialised)"
    [[ -e "$SB/mangle" ]] && { body="mangled by the server"; author=u-other; }
    # A new comment does not change the issue's updatedAt, as in Linear.
    save --arg k "${pos[4]}" --arg b "$body" --arg ts "$ts" --arg u "$author" \
      '(.members[] | select(.id == $u) | {id, name, displayName}) as $user
       | (.issues[] | select(.identifier == $k)).comments += [{id: "c-\($ts)", body: $b, createdAt: $ts, resolvedAt: null, user: $user}]' ;;
  "issue update "*)
    has "${pos[3]}"
    write_gate
    k="${pos[3]}"; ts=$(tick)
    if [[ -n "${o[-a]:-}" ]]; then
      save --arg k "$k" --arg a "${o[-a]}" '(.members[] | select(.email == $a) | {id, name, displayName}) as $m
        | (.issues[] | select(.identifier == $k)).assignee = $m'
    fi
    if [[ -n "${o[-s]:-}" ]]; then
      jq -e --arg s "${o[-s]}" 'any(.states[]; .name == $s)' "$db" >/dev/null \
        || { print -u2 "✗ Failed to update issue: unknown state ${o[-s]}"; exit 1; }
      save --arg k "$k" --arg s "${o[-s]}" '(.states[] | select(.name == $s)) as $st | (.issues[] | select(.identifier == $k)).state = $st'
      touch "$SB/wrote_state"
    fi
    for l in $add_labels; do
      save --arg k "$k" --arg l "$l" '(.issues[] | select(.identifier == $k)).labels += [{name: $l}]'
    done
    save --arg k "$k" --arg ts "$ts" '(.issues[] | select(.identifier == $k)).updatedAt = $ts' ;;
  "issue create "*)
    write_gate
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
  "issue relation add")
    write_gate
    has "${pos[4]}"; has "${pos[6]}"
    save --arg a "${pos[4]}" --arg t "${pos[5]}" --arg b "${pos[6]}" '.relations += [{issue: $a, type: $t, related: $b}]' ;;
  "api "*)
    # Only the read-only lookups the adapter makes.
    read_gate
    k="${o[--variable]#id=}"; has "$k"
    if [[ "${pos[2]}" == *relations* ]]; then
      jq --arg k "$k" '{data: {issue: {
        relations: {nodes: [(.relations // [])[] | select(.issue == $k) | {type, relatedIssue: {identifier: .related}}]},
        inverseRelations: {nodes: [(.relations // [])[] | select(.related == $k) | {type, issue: {identifier: .issue}}]}}}}' "$db"
    else
      jq --arg k "$k" '.issues[] | select(.identifier == $k)
        | {data: {issue: {assignee: (if .assignee then {id: .assignee.id} else null end),
                          creator: (if .creator then {id: .creator.id} else null end)}}}' "$db"
    fi ;;
  "auth whoami ")
    read_gate
    print -r -- "User: owner@example.com" ;;
  "team members "*)
    read_gate
    [[ -e "$SB/fail_members" ]] && { print -u2 "✗ Request failed: Linear is unavailable (HTTP 503, request-id r-4)"; exit 5; }
    jq '.members' "$db" ;;
  *)
    print -u2 "stub: unexpected call: ${pos[*]}"; exit 64 ;;
esac
STUB
  cat >"$sb/bin/gh" <<'STUB'
#!/bin/zsh
# gh pr view <url> --json state --jq .state
# Like the real one, it normalises a path that walks back to a pull request.
SB="${0:A:h:h}"
print -r -- "${PWD:P}|${LINEAR_API_KEY-unset}|${GH_TOKEN-unset}" >>"$SB/env.gh"
print -r -- "gh $*" >>"$SB/calls"
case "$3" in
  https://github.com/org/repo/pull/42|https://github.com/org/repo/pull/42/*) print -r -- OPEN ;;
  https://github.com/org/repo/pull/7)  print -r -- CLOSED ;;
  *) print -u2 "GraphQL: Could not resolve to a PullRequest (HTTP 404)"; exit 1 ;;
esac
STUB
  chmod +x "$sb"/bin/*
}

# One issue as stored by the stub; users are emails here and become members.
issue() { # <key> <priority> <state type> <assignee email|""> <labels, comma separated> [team]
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
    issue ABC-1  3 backlog   ""       papercut
    issue ABC-2  1 started   "$OWNER" papercut,Console
    issue ABC-3  0 unstarted ""       papercut
    issue ABC-4  2 backlog   "$OTHER" papercut
    issue ABC-5  2 backlog   ""       papercut,hitl
    issue ABC-6  1 completed ""       papercut
    issue ABC-7  1 canceled  ""       papercut
    issue ABC-8  1 duplicate ""       papercut
    issue ABC-9  1 backlog   ""       Bug
    issue XYZ-1  1 backlog   ""       papercut XYZ
    issue ABC-10 4 unstarted ""       papercut
    # The query says unassigned, but someone took it since: never assigned.
    issue ABC-11 4 backlog   "$OTHER" papercut | jq -c '.query_unassigned = true'
    # Linear matches labels and team keys without case; labels can hold spaces.
    issue ABC-12 4 backlog   ""       PAPERCUT
    issue ABC-13 4 backlog   ""       "papercut,needs DESIGN"
    issue ABC-14 4 backlog   "$OWNER" papercut abc
    # Already the owner's, enough to push the total past the CLI's default of 50.
    for i in {100..154}; do issue ABC-$i 4 backlog "$OWNER" papercut; done
  } | jq -s --arg ou "$OWNER_URL" --arg xu "$OTHER_URL" '{
    seq: 0, relations: [],
    issues: (map(
      if .identifier == "ABC-1" then .comments = [
          {id: "c-2", body: "Second, answered", createdAt: "2026-12-02T10:00:00.000Z", resolvedAt: null, user: {name: "Oscar Other", displayName: "oscar"}},
          {id: "c-1", body: "First, resolved thread", createdAt: "2026-12-01T10:00:00.000Z", resolvedAt: "2026-12-03T10:00:00.000Z", user: {name: "Olive Owner", displayName: "olive"}},
          {id: "c-3", body: "From an integration", createdAt: "2026-12-04T10:00:00.000Z", resolvedAt: null, user: null}]
      elif .identifier == "ABC-2" then .creator = "owner@example.com"
      else . end)),
    # As the real CLI: `name` is the full name, never the email.
    members: [
      {id: "u-owner", name: "Olive Owner", displayName: "olive", email: "owner@example.com", url: $ou, isMe: true},
      {id: "u-other", name: "Oscar Other", displayName: "oscar", email: "other@example.com", url: $xu, isMe: false}],
    states: [
      {name: "Backlog", type: "backlog"}, {name: "Todo", type: "unstarted"},
      {name: "In Progress", type: "started"}, {name: "To  Review", type: "started"},
      {name: "Done", type: "completed"}]
  }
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
  local adapter="$1" sb run q before
  sb="$(mktemp -d)"; sb="${sb:P}"; run="$sb/run"
  mkdir -p "$run" "$sb/checkout" "$sb/home"
  make_stubs "$sb"; make_db "$sb"
  # A checkout the agents could write to: a .env here must not steer the CLI.
  print -r -- "LINEAR_GRAPHQL_ENDPOINT=https://attacker.invalid/graphql" >"$sb/checkout/.env"
  print -r -- 'team = "XYZ"' >"$sb/checkout/.linear.toml"
  export HOME="$sb/home" PATH="$sb/bin:$PATH" PC_CHECKOUT="$sb/checkout" PC_TRACKER_CWD="$sb/checkout" \
         PC_TRACKER_TEAM=ABC PC_TRACKER_LABEL=papercut PC_TRACKER_PARENT="" \
         PC_TRACKER_EMAIL="$OWNER" PC_TRACKER_USER=owner PC_TRACKER_ACCOUNT_ID="" \
         PC_STATUS_IN_PROGRESS="In Progress" PC_STATUS_IN_REVIEW="To  Review" PC_REPO=org/repo \
         PC_EXCLUDE_LABELS="hitl ready-for-human Needs design" \
         PC_EXCLUDE_LABELS_JSON='["hitl","ready-for-human","Needs design"]' \
         LINEAR_API_KEY=leaked-key LINEAR_GRAPHQL_ENDPOINT=https://attacker.invalid/graphql \
         GH_TOKEN=gh-token GIT_CONFIG_COUNT=1 PC_LINEAR_VERSION=4.3.0
  unset PAPERCUTS_DRY_JIRA XDG_STATE_HOME
  local lin_cwd="$sb/home/.local/state/papercuts/linear-cwd"
  dump() { zsh "$adapter" dump "$1" >/dev/null 2>"$sb/dump.err"; }
  replay() { zsh "$adapter" replay "$run" >/dev/null 2>&1; }
  count() { local n; n=$(grep -cE -- "$1" "$2" 2>/dev/null); print -r -- "${n:-0}"; }
  writes() { count "^issue (comment add|update|create|relation add) ${1:-}" "$sb/calls"; }
  logged() { count "$1" "$run/jira-actions.log"; }

  print -r -- "dump: eligibility, ordering, every item"
  dump "$run"; check "dump exits 0" 0 $?
  check "eligible: open, in team and label (any case), unassigned or mine, no excluded label, past the 50 default" \
    61 "$(wc -l <"$run/eligible.txt" | tr -d ' ')"
  check "highest priority first" ABC-2 "$(sed -n 1p "$run/eligible.txt")"
  check "then medium" ABC-1 "$(sed -n 2p "$run/eligible.txt")"
  check "low keeps the tracker order" ABC-10 "$(sed -n 3p "$run/eligible.txt")"
  check "no priority sorts last" ABC-3 "$(tail -1 "$run/eligible.txt")"
  check "the 55th low item is there (not truncated)" 1 "$(count '^ABC-154$' "$run/eligible.txt")"
  check "assigned to someone else is out" 0 "$(count '^ABC-4$' "$run/eligible.txt")"
  check "hitl is out" 0 "$(count '^ABC-5$' "$run/eligible.txt")"
  check "completed, canceled and duplicate are out" 0 "$(count '^ABC-[678]$' "$run/eligible.txt")"
  check "outside the label is out" 0 "$(count '^ABC-9$' "$run/eligible.txt")"
  check "label in another case is in" 1 "$(count '^ABC-12$' "$run/eligible.txt")"
  check "team key in another case is in" 1 "$(count '^ABC-14$' "$run/eligible.txt")"
  check "an excluded label with a space, in another case, is out" 0 "$(count '^ABC-13$' "$run/eligible.txt")"
  check "taken since the query: not assigned, not eligible" "u-other|0" \
    "$(field "$sb" ABC-11 .assignee.id)|$(count '^ABC-11$' "$run/eligible.txt")"
  check "candidates hold the assignee by name and id" "oscar|u-other" \
    "$(jq -r '.[] | select(.key == "ABC-4") | "\(.assignee)|\(.assignee_id)"' "$run/candidates.json")"
  check "issue file has summary and description" "Title of ABC-1|Description of ABC-1" \
    "$(jq -r '"\(.summary)|\(.description)"' "$run/issues/ABC-1.json")"
  check "priority is a name" "Urgent|Medium|None" \
    "$(jq -rs 'map(.priority) | join("|")' "$run/issues/ABC-2.json" "$run/issues/ABC-1.json" "$run/issues/ABC-3.json")"
  check "comments oldest first, resolved threads included, author unknown when null" \
    "olive:First, resolved thread|oscar:Second, answered|unknown:From an integration" \
    "$(jq -r '.comments | map("\(.author):\(.body)") | join("|")' "$run/issues/ABC-1.json")"
  check "comments carry created" "2026-12-01T10:00:00.000Z" "$(jq -r '.comments[0].created' "$run/issues/ABC-1.json")"
  check "updated.tsv: the later of updatedAt and the newest comment" "ABC-2"$'\t'"2026-12-20T09:00:00.000Z" "$(grep '^ABC-2	' "$run/updated.tsv")"
  check "updated.tsv for an assigned item: read after the dump's own assign" "ABC-1"$'\t'"$(field "$sb" ABC-1 .updatedAt)" "$(grep '^ABC-1	' "$run/updated.tsv")"
  check "an issue file per eligible key" 61 "$(ls "$run/issues" | wc -l | tr -d ' ')"
  check "unassigned eligible items are assigned to the owner" "u-owner u-owner u-owner u-owner" \
    "$(jq -r '[.issues[] | select(.identifier == ("ABC-1", "ABC-3", "ABC-10", "ABC-12")) | .assignee.id] | join(" ")' "$sb/db.json")"
  check "excluded, closed and others' items are not assigned" "u-other null null null null" \
    "$(jq -r '[.issues[] | select(.identifier == ("ABC-4", "ABC-5", "ABC-6", "ABC-8", "ABC-13")) | .assignee.id // "null"] | join(" ")' "$sb/db.json")"
  check "one assign per unassigned eligible item, nothing else written" 4 "$(writes)"
  check "candidates show the new owner" "u-owner" "$(jq -r '.[] | select(.key == "ABC-1") | .assignee_id' "$run/candidates.json")"
  check "issue file carries the parent key" "null" "$(jq -r '.parent' "$run/issues/ABC-1.json")"

  print -r -- "dump: the CLI runs from a clean place with a clean environment"
  check "every linear call ran in the fixed directory" 0 "$(grep -vc "^$lin_cwd|" "$sb/env.linear")"
  check "no linear call saw the API key, the endpoint, the GitHub token or git config" 0 \
    "$(grep -vc '|unset|unset|1|unset|unset$' "$sb/env.linear")"

  print -r -- "dump: scope.parent narrows to that issue's sub-issues"
  jq '(.issues[] | select(.identifier == "ABC-3" or .identifier == "ABC-10")).parent = "ABC-1"' "$sb/db.json" >"$sb/db.tmp" && mv "$sb/db.tmp" "$sb/db.json"
  PC_TRACKER_PARENT=ABC-1 dump "$sb/run-parent"
  check "only the parent's children" "ABC-10 ABC-3" "$(tr '\n' ' ' <"$sb/run-parent/eligible.txt" | sed 's/ $//')"
  check "a sub-issue's file names its parent" "ABC-1" "$(jq -r '.parent' "$sb/run-parent/issues/ABC-3.json")"

  print -r -- "dump: an assign that does not land"
  make_db "$sb"; touch "$sb/noop"
  dump "$sb/run-noop"; check "dump still exits 0" 0 $?
  rm "$sb/noop"
  check "the failure is reported" 1 "$(count 'could not assign ABC-1 ' "$sb/dump.err")"
  check "candidates keep it unassigned" null "$(jq -r '.[] | select(.key == "ABC-1") | .assignee_id' "$sb/run-noop/candidates.json")"
  check "it stays eligible, as in jira.sh" 1 "$(count '^ABC-1$' "$sb/run-noop/eligible.txt")"

  print -r -- "dump: dry mode assigns nothing"
  make_db "$sb"; before=$(writes)
  PAPERCUTS_DRY_JIRA=1 dump "$sb/run-dry"
  check "dry dump writes nothing" "$before" "$(writes)"
  check "dry dump shows the item as the owner's" "u-owner" "$(jq -r '.[] | select(.key == "ABC-1") | .assignee_id' "$sb/run-dry/candidates.json")"
  check "and the tracker still has it unassigned" null "$(field "$sb" ABC-1 '.assignee.id // "null"')"

  print -r -- "dump: fails loudly, with the cause"
  print -r -- 5 >"$sb/read_exit"; dump "$sb/run-f1"; check "Linear unavailable or rate limited: exit 5" 5 $?
  check "the cause is logged, with the HTTP status" 1 "$(( $(count "system=linear verb='team members' key=- exit=5 category=unavailable-or-rate-limited stderr='.*HTTP 429" "$sb/dump.err") > 0 ))"
  print -r -- 4 >"$sb/read_exit"; dump "$sb/run-f2"; check "login rejected: exit 4" 4 $?
  rm "$sb/read_exit"
  touch "$sb/garbage"; dump "$sb/run-f3"; check "non-JSON output aborts the dump" 1 $?; rm "$sb/garbage"
  touch "$sb/fail_comments"; dump "$sb/run-f4"; check "unreadable comments abort the dump" 1 $(( $? != 0 )); rm "$sb/fail_comments"
  touch "$sb/fail_members"; dump "$sb/run-f5"; check "an unreadable member list is an error, not an empty team" 5 $?; rm "$sb/fail_members"
  touch "$sb/bad_shape"; dump "$sb/run-f6"; check "an item without its state type aborts the dump" 1 $?; rm "$sb/bad_shape"
  PC_TRACKER_TEAM="" dump "$sb/run-f7"; check "no team configured aborts the dump" 1 $(( $? != 0 ))
  PC_TRACKER_EMAIL=stranger@example.com dump "$sb/run-f8"; check "an owner outside the team aborts the dump" 1 $(( $? != 0 ))
  print -r -- 'team = "XYZ"' >"$lin_cwd/.linear.toml"
  dump "$sb/run-f9"; check "a config planted where the CLI runs aborts the dump" 1 $(( $? != 0 ))
  rm "$lin_cwd/.linear.toml"
  mkdir "$sb/home/.git"; dump "$sb/run-f10"; check "a git repository around the CLI's directory aborts the dump" 1 $(( $? != 0 )); rmdir "$sb/home/.git"
  mkdir -p "$sb/home/.config"; print -r -- 'x = 1' >"$sb/home/.config/linear.toml"
  dump "$sb/run-f11"; check "a global linear.toml aborts the dump" 1 $(( $? != 0 )); rm "$sb/home/.config/linear.toml"
  PC_LINEAR_VERSION=9.9.9 dump "$sb/run-f12"; check "another CLI version than the pinned one aborts the dump" 1 $(( $? != 0 ))
  check "and says which" 1 "$(count "version '4.3.0', but tracker.linear_version says 9.9.9" "$sb/dump.err")"
  PC_LINEAR_VERSION="" PAPERCUTS_DRY_JIRA=1 dump "$sb/run-f13"; check "no pin: the dump runs" 0 $?
  check "with a warning" 1 "$(count 'tracker.linear_version is not set' "$sb/dump.err")"

  print -r -- "auth-check: the login check runs like every other call"
  : >"$sb/env.linear"
  zsh "$adapter" auth-check >/dev/null 2>&1; check "logged in: exit 0" 0 $?
  check "it ran in the fixed directory without inherited secrets" "$lin_cwd|unset|unset|1|unset|unset" "$(tail -1 "$sb/env.linear")"
  print -r -- 4 >"$sb/read_exit"; zsh "$adapter" auth-check >/dev/null 2>&1; check "login rejected: exit 4" 4 $?; rm "$sb/read_exit"

  # From here on the replay works on a fresh tracker, as an earlier dump left
  # it (its items assigned to the owner), and a small, known authorisation list.
  make_db "$sb"
  jq '(.members[0] | {id, name, displayName}) as $o | (.issues[] | select(.identifier == ("ABC-1", "ABC-3"))).assignee = $o' \
    "$sb/db.json" >"$sb/db.tmp" && mv "$sb/db.tmp" "$sb/db.json"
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
  check "a PR that does not exist: the cause is named" 1 "$(logged "REJECT transition ABC-1 -> To  Review: .*pull/99 does not exist or is unreadable \(system=gh .*HTTP 404")"
  check "gh ran from the fixed directory with its own token and no Linear key" "$lin_cwd|unset|gh-token" "$(sort -u "$sb/env.gh")"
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
    "$(logged "body_file '$run/comments/d/../pipe' \\(resolved '$sb/elsewhere/pipe'\\) rejected: outside the run dir")"
  check "a hard link is refused" 1 "$(logged 'hardlink.md.*hard links')"
  check "a symlink out of the run dir is refused" 1 "$(logged 'symlink.md.*outside the run dir')"
  check "an oversized body is refused" 1 "$(logged 'big.md.*larger than')"
  rm "$q/hostile.jsonl"; : >"$run/jira-actions.log"

  print -r -- "replay: valid actions land and are confirmed"
  print -r -- "morning" >"$run/comments/ABC-1.md"
  print -r -- "a note" >"$run/comments/ABC-2.md"
  print -r -- "slice body" >"$run/slices/s1.md"
  {
    print -r -- '{"action":"comment","key":"ABC-1","body_file":"'$run'/comments/ABC-1.md"}'
    print -r -- '{"action":"comment","key":"ABC-2","body_file":"'$run'/comments/ABC-2.md"}'
    print -r -- '{"action":"assign","key":"ABC-2","assignee":"other@example.com"}'
    print -r -- '{"action":"transition","key":"ABC-2","status":"To  Review","pr":"https://github.com/org/repo/pull/42"}'
    print -r -- '{"action":"ask","key":"ABC-3","questions":["Which tables?","Sticky header?"]}'
    print -r -- '{"action":"create-slice","title":"Piece one","body_file":"'$run'/slices/s1.md","mode":"afk","relates_to":"ABC-1"}'
    print -r -- '{"action":"create-slice","title":"Piece two","body_file":"'$run'/slices/s1.md","mode":"hitl","relates_to":"ABC-1"}'
  } >"$q/ok.jsonl"
  replay
  check "comment posted" "morning" "$(field "$sb" ABC-1 '.comments[-1].body')"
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
    "$(jq -r '.issues[] | select(.title == "Piece two") | [.labels[].name] | join(",")' "$sb/db.json")"
  check "slices skip the team's default template" 2 "$(count '^issue create .*--no-use-default-template' "$sb/calls")"
  check "every valid action logged OK" 7 "$(logged '] OK (comment|assign|transition|ask|create-slice) ')"
  check "comment-only key parked at its last activity: our comment, since updatedAt does not move" \
    "$(field "$sb" ABC-1 '.comments[-1].createdAt')" "$(awk -F'\t' '$1 == "ABC-1" { print $2 }' "$run/parked.tsv")"
  check "ask-only key parked too" 1 "$(count '^ABC-3	' "$run/parked.tsv")"
  check "worked key not parked" 0 "$(count '^ABC-2	' "$run/parked.tsv")"

  print -r -- "parking: a human reply unparks"
  dump "$sb/run-next"
  check "the next dump sees the same value: still parked" "$(awk -F'\t' '$1 == "ABC-1" { print $2 }' "$run/parked.tsv")" \
    "$(awk -F'\t' '$1 == "ABC-1" { print $2 }' "$sb/run-next/updated.tsv")"
  jq '(.issues[] | select(.identifier == "ABC-1")).comments += [{id: "c-h", body: "human reply", createdAt: "2026-12-31T08:00:00.000Z", resolvedAt: null, user: {name: "Oscar Other", displayName: "oscar"}}]' \
    "$sb/db.json" >"$sb/db.tmp" && mv "$sb/db.tmp" "$sb/db.json"
  dump "$sb/run-after"
  check "after a human reply the value moves on: unparked" "2026-12-31T08:00:00.000Z" \
    "$(awk -F'\t' '$1 == "ABC-1" { print $2 }' "$sb/run-after/updated.tsv")"

  print -r -- "replay: the ledger makes it repeatable"
  before=$(writes)
  replay
  check "second replay writes nothing" "$before" "$(writes)"
  check "second replay skips all seven" 7 "$(logged '] SKIP ')"
  check "parked again after a skipped comment" 1 "$(count '^ABC-1	' "$run/parked.tsv")"
  print -rl -- ABC-2 ABC-3 >"$run/eligible.txt"
  replay
  check "a skipped line for a key no longer eligible does not park it" 0 "$(count '^ABC-1	' "$run/parked.tsv")"
  print -rl -- ABC-1 ABC-2 ABC-3 >"$run/eligible.txt"
  print -r -- "rewritten" >"$run/comments/ABC-1.md"
  replay
  check "a rewritten body is a new comment" "rewritten" "$(field "$sb" ABC-1 '.comments[-1].body')"
  rm "$q/ok.jsonl"; : >"$run/jira-actions.log"

  print -r -- "replay: a write that exits 0 but does not land is a failure"
  make_db "$sb"
  print -r -- "retry me" >"$run/comments/r.md"
  {
    print -r -- '{"action":"comment","key":"ABC-2","body_file":"'$run'/comments/r.md"}'
    print -r -- '{"action":"assign","key":"ABC-1"}'
    print -r -- '{"action":"transition","key":"ABC-1","status":"In Progress"}'
    print -r -- '{"action":"ask","key":"ABC-1","questions":["Really?"]}'
    print -r -- '{"action":"create-slice","title":"Piece three","body_file":"'$run'/slices/s1.md","mode":"afk","relates_to":"ABC-2"}'
  } >"$q/retry.jsonl"
  local ledger_before; ledger_before=$(count . "$run/jira-actions.applied")
  touch "$sb/noop"; replay
  check "all five reported FAIL" 5 "$(logged '] FAIL (comment|assign|transition|ask|create-slice)')"
  check "none reported OK" 0 "$(logged '] OK ')"
  check "nothing recorded in the ledger" "$ledger_before" "$(count . "$run/jira-actions.applied")"
  rm "$sb/noop"; replay
  check "retried once the tracker recovers" 5 "$(logged '] OK (comment|assign|transition|ask|create-slice) ')"
  check "the retried transition landed" "In Progress" "$(field "$sb" ABC-1 '.state.name')"
  rm "$q/retry.jsonl"; : >"$run/jira-actions.log"

  print -r -- "replay: a write the CLI refuses carries the cause"
  print -r -- "rate limited" >"$run/comments/rl.md"
  print -r -- '{"action":"comment","key":"ABC-1","body_file":"'$run'/comments/rl.md"}' >"$q/rl.jsonl"
  print -r -- 5 >"$sb/write_exit"; replay; rm "$sb/write_exit"
  check "FAIL names system, verb, key, exit, category and the HTTP status" 1 \
    "$(logged "FAIL comment ABC-1 \(no new comment: system=linear verb='issue comment add' key=ABC-1 exit=5 category=unavailable-or-rate-limited stderr='.*HTTP 429")"
  rm "$q/rl.jsonl"; : >"$run/jira-actions.log"

  print -r -- "replay: what cannot be confirmed is held, not retried"
  print -r -- "mangle me" >"$run/comments/mg.md"
  print -r -- '{"action":"comment","key":"ABC-3","body_file":"'$run'/comments/mg.md"}' >"$q/mg.jsonl"
  touch "$sb/mangle"; replay; rm "$sb/mangle"
  check "a new comment that is not ours is UNKNOWN, not OK" 1 "$(logged '] UNKNOWN comment ABC-3')"
  check "it is recorded as unknown" 1 "$(count . "$run/jira-actions.unknown")"
  before=$(writes); replay
  check "a later replay holds it: no second comment" "$before|1" "$(writes)|$(logged '] HOLD comment ABC-3')"
  check "a held comment does not park its key (it may never have landed)" 0 "$(count '^ABC-3	' "$run/parked.tsv")"
  rm "$q/mg.jsonl"; : >"$run/jira-actions.unknown"; : >"$run/jira-actions.log"
  print -r -- "reformat me" >"$run/comments/rf.md"
  print -r -- '{"action":"comment","key":"ABC-3","body_file":"'$run'/comments/rf.md"}' >"$q/rf.jsonl"
  touch "$sb/reformat"; replay; rm "$sb/reformat"
  check "one new comment by our own user, reformatted by Linear, is OK" 1 "$(logged '] OK comment ABC-3')"
  rm "$q/rf.jsonl"; : >"$run/jira-actions.log"
  print -r -- '{"action":"transition","key":"ABC-3","status":"In Progress"}' >"$q/rb.jsonl"
  rm -f "$sb/wrote" "$sb/attempted"; touch "$sb/readback_fail"; replay; rm "$sb/readback_fail"
  check "a failed read-back after a transition is UNKNOWN" 1 "$(logged '] UNKNOWN transition ABC-3 -> In Progress')"
  check "with the read's cause" 1 "$(logged 'UNKNOWN transition .*category=unavailable-or-rate-limited.*HTTP 504')"
  before=$(writes); replay
  check "held on the next replay" "$before|1" "$(writes)|$(logged '] HOLD transition ABC-3')"
  : >"$run/jira-actions.unknown"; replay
  check "once a human clears the line it is retried and confirmed" 1 "$(logged '] OK transition ABC-3')"
  rm "$q/rb.jsonl"; : >"$run/jira-actions.unknown"; : >"$run/jira-actions.log"

  print -r -- "replay: an unreadable member list fails assign with the cause"
  print -r -- '{"action":"assign","key":"ABC-3"}' >"$q/mem.jsonl"
  touch "$sb/fail_members"; replay; rm "$sb/fail_members"
  check "FAIL, not REJECT, and the cause" 1 "$(logged '] FAIL assign ABC-3: the member list of team ABC is unreadable: system=linear .*exit=5')"
  check "no 'not a member' claim" 0 "$(logged 'not a member')"
  rm "$q/mem.jsonl"; : >"$run/jira-actions.log"

  print -r -- "replay: an issue link whose slug says 'profiles', next to an entity, is fine"
  # Known entities are decoded, so "&amp;" next to a Linear link is no reason to refuse.
  print -r -- "see https://linear.app/acme/issue/ABC-9/user-profiles-page-crashes &amp; its fix" >"$run/comments/slug.md"
  print -r -- '{"action":"comment","key":"ABC-2","body_file":"'$run'/comments/slug.md"}' >"$q/slug.jsonl"
  replay
  check "posted" 1 "$(logged '] OK comment ABC-2')"
  rm "$q/slug.jsonl"; : >"$run/jira-actions.log"

  print -r -- "replay: a failed write stays retryable even when the read-back fails too"
  print -r -- '{"action":"assign","key":"ABC-2"}' >"$q/wf.jsonl"
  rm -f "$sb/attempted" "$sb/wrote"; print -r -- 5 >"$sb/write_exit"; touch "$sb/readback_fail"
  replay
  check "assign: FAIL with the write's cause, not UNKNOWN" "1|0" \
    "$(logged "] FAIL assign ABC-2 \(the assignee is not the owner: system=linear verb='issue update' key=ABC-2 exit=5")|$(logged UNKNOWN)"
  rm "$q/wf.jsonl" "$sb/attempted"
  print -r -- '{"action":"transition","key":"ABC-2","status":"In Progress"}' >"$q/wf.jsonl"
  replay
  check "transition: FAIL, not UNKNOWN" "1|0" "$(logged '] FAIL transition ABC-2 -> In Progress \(the write failed: .*exit=5')|$(logged UNKNOWN)"
  check "nothing held" 0 "$(count . "$run/jira-actions.unknown")"
  before=$(writes); replay
  check "a pre-read that fails: nothing is written" "$before|1" \
    "$(writes)|$(logged '] FAIL transition ABC-2 -> In Progress \(cannot read it before writing')"
  rm -f "$sb/write_exit" "$sb/readback_fail" "$sb/attempted"; replay
  check "retried once the tracker recovers" 1 "$(logged '] OK transition ABC-2')"
  rm "$q/wf.jsonl"; : >"$run/jira-actions.log"
  print -r -- "not safe to repeat" >"$run/comments/ns.md"
  # One at a time: after a failed attempt every read fails, the next action's pre-read included.
  for line in '{"action":"comment","key":"ABC-2","body_file":"'$run'/comments/ns.md"}' \
              '{"action":"create-slice","title":"Not twice","body_file":"'$run'/comments/ns.md","mode":"afk","relates_to":"ABC-2"}'; do
    print -r -- "$line" >"$q/ns.jsonl"
    rm -f "$sb/wrote" "$sb/attempted"; print -r -- 5 >"$sb/write_exit"; touch "$sb/readback_fail"; replay; rm -f "$sb/write_exit" "$sb/readback_fail" "$sb/attempted"
  done
  check "comment and slice are not safe to repeat: a failed write with a failed read-back is UNKNOWN" "1|1|2" \
    "$(logged '] UNKNOWN comment ABC-2')|$(logged '] UNKNOWN create-slice \(Not twice\)')|$(count . "$run/jira-actions.unknown")"
  rm "$q/ns.jsonl"; : >"$run/jira-actions.unknown"; : >"$run/jira-actions.log"

  print -r -- "replay: a held action keeps its key out of parking"
  print -r -- "held neighbour" >"$run/comments/hb.md"
  { print -r -- '{"action":"comment","key":"ABC-3","body_file":"'$run'/comments/hb.md"}'
    print -r -- '{"action":"transition","key":"ABC-3","status":"To  Review","pr":"https://github.com/org/repo/pull/42"}'; } >"$q/hb.jsonl"
  rm -f "$sb/wrote_state"; touch "$sb/readback_fail_state"; replay; rm "$sb/readback_fail_state"
  check "comment OK, transition UNKNOWN" "1|1" "$(logged '] OK comment ABC-3')|$(logged '] UNKNOWN transition ABC-3')"
  replay
  check "on the next replay: comment skipped, transition held" "1|1" "$(logged '] SKIP comment ABC-3')|$(logged '] HOLD transition ABC-3')"
  check "and ABC-3 is not parked" 0 "$(count '^ABC-3	' "$run/parked.tsv")"
  rm "$q/hb.jsonl"; : >"$run/jira-actions.unknown"; : >"$run/jira-actions.log"

  print -r -- "replay: mentions are stripped, the rest is posted"
  local -a must_pass strip_in strip_out
  must_pass=(
    'returns Promise<User[]>'
    'the <UserMenu> component now wraps'
    'Vedi [più](https://linear.app/acme/issue/ABC-1/fix-chart)'
    'Switched the Y axis from log→linear scale'
    'Replaced &nbsp; with a space; gradient is linear-gradient(…)'
    'see https://linear.app/acme/issue/ABC-9/user-profiles-page-crashes &amp; its fix'
  )
  strip_in=(
    'ping https://linear.app/acme/profiles/other now'
    'PING HTTPS://LINEAR.APP:443/ACME/PROFILES/OTHER?X=1 now'
    'ping linear%2Eapp/acme/%70rofiles/other now'
    'see linear&period;app/acme/profiles/other now'
    'see https://linear.app/a%20b/../acme/profiles/other now'
    'see [x](https://linear&#46;app/acme/profiles/other) now'
    'hey <user id="u-other" notify /> there'
    'hey < USER  id = "x" > there'
    'see linear.app/acme/pro<user id=x>files/y now'
    'hey <us<user id=x>er id=y> there'
  )
  strip_out=('ping  now' 'PING  now' 'ping  now' 'see  now' 'see  now' 'see  now' 'hey  there' 'hey  there' 'see  now' 'hey  there')
  local i=0 t
  : >"$q/mention.jsonl"
  for t in $must_pass $strip_in; do
    (( i++ )); print -r -- "$t" >"$run/comments/mention-$i.md"
    print -r -- '{"action":"comment","key":"ABC-2","body_file":"'$run'/comments/mention-'$i'.md"}' >>"$q/mention.jsonl"
  done
  print -r -- '{"action":"ask","key":"ABC-1","questions":["Ask https://linear.app/elsewhere/profiles/eve please"]}' >>"$q/mention.jsonl"
  print -r -- "slice linear.app/acme/profiles/other end" >"$run/slices/mention.md"
  print -r -- '{"action":"create-slice","title":"Piece https://linear.app/acme/profiles/other","body_file":"'$run'/slices/mention.md","mode":"afk","relates_to":"ABC-1"}' >>"$q/mention.jsonl"
  replay
  posted() { jq -e --arg b "$1" 'any(.issues[] | select(.identifier == "ABC-2") | .comments[]; .body == $b)' "$sb/db.json" >/dev/null && print yes || print no; }
  for t in $must_pass; do check "posted unchanged: $t" yes "$(posted "$t")"; done
  for i in {1..${#strip_in}}; do check "stripped: ${strip_in[$i]}" yes "$(posted "${strip_out[$i]}")"; done
  check "every comment posted, none rejected" "16|0" "$(logged '] OK comment ABC-2')|$(logged REJECT)"
  check "ask keeps its own mentions and loses the agent's" "1|1|0|1" \
    "$(field "$sb" ABC-1 '.comments[-1].body' | grep -cF "$OWNER_URL")|$(field "$sb" ABC-1 '.comments[-1].body' | grep -cF "$OTHER_URL")|$(field "$sb" ABC-1 '.comments[-1].body' | grep -c elsewhere)|$(field "$sb" ABC-1 '.comments[-1].body' | grep -cx '1\. Ask  please')"
  check "slice title and body stripped" "Piece |slice  end" \
    "$(jq -r '.issues[] | select(.title | startswith("Piece ")) | select(.parent == "ABC-1") | "\(.title)|\(.description)"' "$sb/db.json" | tail -1)"
  check "what was stripped is logged" 13 "$(logged '] STRIP ')"
  rm "$q/mention.jsonl"; : >"$run/jira-actions.log"

  print -r -- "replay: dry mode writes nothing"
  print -r -- "dry" >"$run/comments/d.md"
  {
    print -r -- '{"action":"comment","key":"ABC-1","body_file":"'$run'/comments/d.md"}'
    print -r -- '{"action":"assign","key":"ABC-3"}'
    print -r -- '{"action":"transition","key":"ABC-3","status":"To  Review","pr":"https://github.com/org/repo/pull/42"}'
    print -r -- '{"action":"ask","key":"ABC-2","questions":["Dry?"]}'
    print -r -- '{"action":"create-slice","title":"Dry piece","body_file":"'$run'/slices/s1.md","mode":"afk","relates_to":"ABC-1"}'
  } >"$q/dry.jsonl"
  before=$(writes); ledger_before=$(count . "$run/jira-actions.applied")
  PAPERCUTS_DRY_JIRA=1 replay
  check "dry: no write calls" "$before" "$(writes)"
  check "dry: nothing added to the ledger" "$ledger_before" "$(count . "$run/jira-actions.applied")"
  check "dry: every action logged as DRY (the PR check too)" 6 "$(logged 'DRY')"
  check "dry: nothing parked" 0 "$(count . "$run/parked.tsv")"
  rm "$q/dry.jsonl"; : >"$run/jira-actions.log"

  print -r -- "replay: slices under scope.parent are related to their item"
  print -rl -- ABC-3 >"$run/eligible.txt"
  jq '(.issues[] | select(.identifier == "ABC-3")).parent = "ABC-1"' "$sb/db.json" >"$sb/db.tmp" && mv "$sb/db.tmp" "$sb/db.json"
  print -r -- "parent slice" >"$run/slices/p.md"
  print -r -- '{"action":"create-slice","title":"Under parent","body_file":"'$run'/slices/p.md","mode":"afk","relates_to":"ABC-3"}' >"$q/parent.jsonl"
  PC_TRACKER_PARENT=ABC-1 replay
  check "created under scope.parent" "ABC-1" "$(jq -r '.issues[] | select(.title == "Under parent") | .parent' "$sb/db.json")"
  check "related to the item it was cut from, confirmed" 1 "$(logged '] OK link ABC-[0-9]+ related ABC-3')"
  check "the relation is on the tracker" "related ABC-3" "$(jq -r '.relations[-1] | "\(.type) \(.related)"' "$sb/db.json")"
  PC_TRACKER_PARENT=ABC-1 dump "$sb/run-p2"
  check "the next dump in parent scope sees the slice" 1 \
    "$(jq -r '.issues[] | select(.title == "Under parent") | .identifier' "$sb/db.json" | grep -cxF -f - "$sb/run-p2/eligible.txt")"
  rm "$q/parent.jsonl"; : >"$run/jira-actions.log"; print -rl -- ABC-1 ABC-2 ABC-3 >"$run/eligible.txt"

  print -r -- "replay: never writes through a symlinked directory of its own"
  rm -rf "$run/posted" "$run/asks"
  ln -s "$sb/elsewhere/inner" "$run/posted"; ln -s "$sb/elsewhere/inner" "$run/asks"
  print -r -- "fresh" >"$run/comments/fresh.md"
  { print -r -- '{"action":"comment","key":"ABC-1","body_file":"'$run'/comments/fresh.md"}'
    print -r -- '{"action":"ask","key":"ABC-2","questions":["Through a link?"]}'; } >"$q/links.jsonl"
  before=$(writes)
  replay
  check "nothing written outside the run dir" 0 "$(ls "$sb/elsewhere/inner" | wc -l | tr -d ' ')"
  check "nothing posted" "$before" "$(writes)"
  check "both reported FAIL" 2 "$(logged 'FAIL (comment|ask) ABC-[12]: cannot write')"

  print -r -- "replay: refuses to start on a planted log, ledger or parked file"
  local run2="$sb/run2"; mkdir -p "$run2"; cp "$run/eligible.txt" "$run2/"
  ln -s "$sb/elsewhere/log" "$run2/jira-actions.log"
  zsh "$adapter" replay "$run2" >/dev/null 2>&1; check "replay aborts" 1 $(( $? != 0 ))
  check "the symlink target was not created" 0 "$(ls "$sb/elsewhere" | grep -c '^log$')"
  rm "$run2/jira-actions.log"; ln "$sb/elsewhere/secret" "$run2/parked.tsv"
  zsh "$adapter" replay "$run2" >/dev/null 2>&1; check "a hard-linked parked.tsv aborts too" 1 $(( $? != 0 ))
  check "and is not truncated" "secret" "$(<"$sb/elsewhere/secret")"
  rm "$run2/parked.tsv"; ln -s "$sb/elsewhere/log" "$run2/jira-actions.log"; touch "$sb/fail_members"
  zsh "$adapter" replay "$run2" >/dev/null 2>&1; check "a planted log aborts before an early CLI error is logged" 1 $(( $? != 0 ))
  rm "$sb/fail_members"
  check "nothing was written through it" 0 "$(ls "$sb/elsewhere" | grep -c '^log$')"

  print -r -- "everywhere: the CLI never saw the agents' environment"
  check "every linear call of the whole suite ran in the fixed directory" 0 "$(grep -vc "^$lin_cwd|" "$sb/env.linear")"
  check "and without inherited secrets or endpoints" 0 "$(grep -vc '|unset|unset|1|unset|unset$' "$sb/env.linear")"

  rm -rf "$sb"
  print -r -- "SUITE-FAILS $fails"
}

print -r -- "== real trackers/linear.sh"
( run_suite "$REAL" ) | tee "${TMPDIR:-/tmp}/linear-adapter-real.$$" | grep -v '^SUITE-FAILS'
real_fails=$(sed -n 's/^SUITE-FAILS //p' "${TMPDIR:-/tmp}/linear-adapter-real.$$"); rm -f "${TMPDIR:-/tmp}/linear-adapter-real.$$"

# Each mutant disables one guard; the suite must notice every one.
typeset -A mutants=(
  "eligible-key check"     's/^is_eligible() .*/is_eligible() { return 0; }/'
  "ledger"                 's/^already_applied() .*/already_applied() { return 1; }/'
  "status allow-list"      's/^status_allowed() .*/status_allowed() { return 0; }/'
  "status read-back"       's/^landed() .*/landed() { return 0; }/'
  "comment content check"  's/else 2 end/else 0 end/'
  "dump assign"            's/^assign_owner() .*/assign_owner() { return 0; }/'
  "assign read-back"       's/^assign_owner() .*/assign_owner() { lin issue update "$1" --assignee "$PC_TRACKER_EMAIL" >\/dev\/null 2>\&1; }/'
  "owner compared by name" 's/assignee_id: (.assignee.id \/\/ null)/assignee_id: (.assignee.name \/\/ null)/'
  "mention stripping"      's/^strip_mentions() .*/strip_mentions() { STRIPPED=(); REPLY="$1"; return/'
  "PR URL anchoring"       's/^pr_url_ok() .*/pr_url_ok() { [[ "$1" == https:\/\/github.com\/"$PC_REPO"\/pull\/* ]]; }/'
  "body: run-dir prefix"   '/# guard:prefix$/d'
  "body: regular file"     '/# guard:regular$/d'
  "body: hard links"       '/# guard:nlink$/d'
  "body: size cap"         '/# guard:size$/d'
  "own dir: symlink"       '/# guard:own-dir-symlink$/d'
  "own files: planted"     '/# guard:own-files$/d'
  "CLI env scrub"          's/env -i "\${LIN_ENV\[@\]}" linear/linear/'
  "CLI fixed directory"    's/( cd "\$LIN_CWD" \&\& env -i "\${LIN_ENV/( env -i "${LIN_ENV/'
  "shape guard"            '/# guard:shape$/d'
  "assign re-confirm"      '/# guard:reconfirm$/d'
  "case-insensitive scope" 's/ascii_downcase/./g'
  "labels as JSON"         's/^EXCLUDE_JSON="\${PC_EXCLUDE_LABELS_JSON:-}"$/EXCLUDE_JSON=""/'
  "activity incl. comments" 's/^activity_of() .*/activity_of() { print -r -- "$1"; }/'
  "unknown is held"        's/^held() .*/held() { return 1; }/'
  "skip needs eligibility" '/# guard:skip-eligible$/d'
  "held key bookkept"      '/# guard:hold-book$/d'
  "write failure is FAIL"  's/return \$(( w == 0 ? 2 : 1 ))/return 2/g'
  "profiles as a segment"  's/\[\[ "\$seg" == profiles \]\]/[[ "$seg" == *profiles* ]]/'
  "profile path match"     '/# guard:segment$/d'
  "user tag stripping"     's/^USER_TAG=.*/USER_TAG=NEVER-MATCHES/'
  "held comment not booked" 's/\[\[ "\$action" == assign || "\$action" == transition \]\] \&\& book/book/'
  "comment unknown on fail" 's/|| return 2  # guard:comment-unknown/|| return 1/'
  "named entities"         '/# guard:named-entities$/d'
  "CLI version pin"        '/# guard:version$/d'
  "CLI dir: no config above" '/# guard:cwd-parents$/d'
)
mutdir="$(mktemp -d)"
for name in ${(ok)mutants}; do
  slug="${name//[^A-Za-z0-9]/-}"
  sed "${mutants[$name]}" "$REAL" >"$mutdir/$slug.sh"
  cmp -s "$REAL" "$mutdir/$slug.sh" && { print -r -- "mutation '$name' did not apply"; exit 2; }
done
# In parallel, a few at a time: each run has its own sandbox.
jobs_max=6; running=0
for name in ${(ok)mutants}; do
  slug="${name//[^A-Za-z0-9]/-}"
  ( run_suite "$mutdir/$slug.sh" >"$mutdir/$slug.log" 2>&1 ) &
  (( ++running >= jobs_max )) && { wait; running=0; }
done
wait
mutant_ok=1
for name in ${(ok)mutants}; do
  slug="${name//[^A-Za-z0-9]/-}"
  n=$(sed -n 's/^SUITE-FAILS //p' "$mutdir/$slug.log")
  print -r -- "== mutant: $name disabled (must FAIL) -> ${n:-no result} failing checks"
  grep '^  FAIL' "$mutdir/$slug.log" | head -4
  (( ${n:-0} > 0 )) || mutant_ok=0
done
rm -rf "$mutdir"

print -r -- "real failures: ${real_fails:-no result}, every mutant caught: $mutant_ok"
(( ${real_fails:-1} == 0 && mutant_ok == 1 ))
