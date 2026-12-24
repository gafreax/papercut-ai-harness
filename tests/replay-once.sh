#!/bin/zsh
# Proves the Jira broker does not repeat an action that already succeeded.
#
# Background: on 2026-11-11 two runs shared one run directory, the queue file
# EXP-1843.jsonl still held the morning's lines, and the afternoon replay
# posted the morning comment again. Nothing here talks to Jira: `acli`,
# `thomctl` and `gh` are stubs on PATH that keep their state in a temp dir and
# log every call.
#
# Usage: tests/replay-once.sh
# It runs the suite against trackers/jira.sh (must pass), then against mutant
# copies that each undo one guard (must fail) — the mutation check that shows
# the tests cover the fix and not just the happy path: the ledger check, and
# the checks on the untrusted body_file and asks/ paths (see run_mutant below).

set -uo pipefail
HERE="${0:A:h}"
REAL="$HERE/../trackers/jira.sh"

fails=0
check() { # <description> <expected> <actual>
  if [[ "$2" == "$3" ]]; then print -r -- "  ok   $1"
  else print -r -- "  FAIL $1 (expected $2, got $3)"; (( fails++ )); fi
}

make_stubs() { # <sandbox>
  local sb="$1"; mkdir -p "$sb/bin"
  print -r -- "0" >"$sb/comments"; : >"$sb/labels"; print -r -- "Open" >"$sb/status"; print -r -- "nobody" >"$sb/assignee"
  cat >"$sb/bin/acli" <<'STUB'
#!/bin/zsh
# acli jira workitem view KEY --fields F --json | assign | transition
sub="$3"
case "$sub" in
  view)
    case "$6" in
      comment)  jq -nc --argjson n "$(<$SB/comments)" --argjson last "$(cat $SB/lastbody 2>/dev/null || print '{}')" \
                  '{fields:{comment:{comments:([range($n)|{id:"\(.)",body:{}}] | if $n > 0 then .[-1].body = $last else . end)}}}' ;;
      labels)   jq -nc --rawfile l $SB/labels '{fields:{labels:($l | split("\n") | map(select(. != "")))}}' ;;
      status)   jq -nc --arg s "$(<$SB/status)" '{fields:{status:{name:$s}}}' ;;
      assignee) jq -nc --arg a "$(<$SB/assignee)" '{fields:{assignee:{emailAddress:$a}}}' ;;
      updated)  print -r -- '{"fields":{"updated":"2026-11-11T10:00:00.000+0100"}}' ;;
    esac ;;
  assign)     print -r -- "assign $*" >>$SB/calls; [[ -e $SB/fail ]] || print -r -- "me@example.com" >$SB/assignee ;;
  transition) print -r -- "transition $*" >>$SB/calls; [[ -e $SB/fail ]] || print -r -- "In Progress" >$SB/status ;;
  comment)    # acli jira workitem comment create --key KEY --body-file F
    print -r -- "ask $6 $(jq -r '[.. | objects | select(.type == "text") | .text] | join(" ")' "$8")" >>$SB/calls
    [[ -e $SB/fail ]] && exit 0
    cp "$8" $SB/lastbody; print -r -- $(( $(<$SB/comments) + 1 )) >$SB/comments ;;
esac
STUB
  cat >"$sb/bin/thomctl" <<'STUB'
#!/bin/zsh
if [[ "$1 $2" == "issue comment" ]]; then
  print -r -- "comment $3 $(cat "$5")" >>$SB/calls
  print -r -- "path $5" >>$SB/calls
  [[ -e $SB/fail ]] || print -r -- $(( $(<$SB/comments) + 1 )) >$SB/comments
elif [[ "$1 $2" == "issue create" ]]; then
  print -r -- "create $*" >>$SB/calls
  print -r -- '{"key":"ABC-9"}'
elif [[ "$1 $2 $3" == "issue label add" ]]; then
  print -r -- "$5" >>$SB/labels
fi
STUB
  print -r -- '#!/bin/zsh' >"$sb/bin/gh"
  chmod +x "$sb"/bin/*
}

run_suite() { # <jira.sh to test>
  local jira="$1" sb run
  sb="$(mktemp -d)"; run="$sb/run"
  mkdir -p "$run/jira-actions" "$run/comments" "$sb/checkout"
  make_stubs "$sb"
  export SB="$sb" PATH="$sb/bin:$PATH" PC_CHECKOUT="$sb/checkout" PC_TRACKER_EMAIL=me@example.com \
         PC_TRACKER_USER=me PC_STATUS_IN_PROGRESS="In Progress" PC_STATUS_IN_REVIEW="In Review" \
         PC_REPO=org/repo PC_EXCLUDE_LABELS=hitl PC_TRACKER_PARENT=ABC-0 PC_TRACKER_ACCOUNT_ID=acc-1
  unset PAPERCUTS_DRY_JIRA
  print -r -- "EXP-1" >"$run/eligible.txt"
  local q="$run/jira-actions/EXP-1.jsonl"
  replay() { zsh "$jira" replay "$run" >/dev/null 2>&1; }
  calls() { local n; n=$(grep -c "^$1 " "$sb/calls" 2>/dev/null); print -r -- "${n:-0}"; }

  print -r -- "morning" >"$run/comments/EXP-1.md"
  { print -r -- '{"action":"comment","key":"EXP-1","body_file":"'$run'/comments/EXP-1.md"}'
    print -r -- '{"action":"assign","key":"EXP-1"}'
    print -r -- '{"action":"transition","key":"EXP-1","status":"In Progress"}'; } >"$q"

  print -r -- "same file replayed twice"
  replay; replay
  check "one comment" 1 "$(calls comment)"
  check "one assign" 1 "$(calls assign)"
  check "one transition" 1 "$(calls transition)"

  print -r -- "second run appends to the same queue (the 2026-11-11 incident)"
  print -r -- "afternoon" >"$run/comments/EXP-1b.md"
  print -r -- '{"action":"comment","key":"EXP-1","body_file":"'$run'/comments/EXP-1b.md"}' >>"$q"
  replay
  check "only the new comment is added" 2 "$(calls comment)"
  check "morning comment not reposted" 1 "$(grep -c 'comment EXP-1 morning' $sb/calls)"

  print -r -- "same line, rewritten body file = a new comment"
  print -r -- "rewritten" >"$run/comments/EXP-1.md"
  replay
  check "rewritten body is posted" 3 "$(calls comment)"

  print -r -- "failed actions stay retryable"
  print -r -- "retry me" >"$run/comments/EXP-1c.md"
  print -r -- '{"action":"comment","key":"EXP-1","body_file":"'$run'/comments/EXP-1c.md"}' >>"$q"
  touch "$sb/fail"; replay
  check "nothing posted while failing" 3 "$(<$sb/comments)"
  rm "$sb/fail"; replay
  check "posted once the tracker recovers" 4 "$(<$sb/comments)"

  # replay_within: 0 if the replay ends within 5s; on a hang, unblock it.
  replay_within() {
    zsh "$jira" replay "$run" >/dev/null 2>&1 & local pid=$! i
    for i in {1..50}; do kill -0 $pid 2>/dev/null || { wait $pid; return 0; }; sleep 0.1; done
    pkill -f -- "$run/" ; kill $pid 2>/dev/null; wait $pid 2>/dev/null; return 1
  }
  ok_in_log() { local n; n=$(grep -cF -- "$1" "$run/jira-actions.log" 2>/dev/null); print -r -- "${n:-0}"; }

  print -r -- "body_file outside the run dir is rejected (the queue is untrusted)"
  print -r -- "outside" >"$sb/outside.md"
  { print -r -- '{"action":"comment","key":"EXP-1","body_file":"'$run'/../outside.md"}'
    print -r -- '{"action":"create-slice","title":"t","body_file":"'$run'/../outside.md"}'; } >>"$q"
  replay
  check "no comment from <run_dir>/../" 0 "$(grep -c 'comment EXP-1 outside' $sb/calls)"
  check "no slice from <run_dir>/../" 0 "$(calls create)"
  check "the reject names reason, raw and canonical path" 1 "$(ok_in_log "REJECT comment on EXP-1: body_file outside ('$run/../outside.md' -> '${sb:A}/outside.md')")"

  print -r -- "a symlink out of the run dir is rejected"
  ln -s "$sb/outside.md" "$run/comments/escape.md"
  { print -r -- '{"action":"comment","key":"EXP-1","body_file":"'$run'/comments/escape.md"}'
    print -r -- '{"action":"create-slice","title":"s","body_file":"'$run'/comments/escape.md"}'; } >>"$q"
  replay
  check "no comment through a symlink" 0 "$(grep -c 'comment EXP-1 outside' $sb/calls)"
  check "no slice through a symlink" 0 "$(calls create)"

  print -r -- "a hard link to a file outside is rejected"
  ln "$sb/outside.md" "$run/comments/hard.md"
  print -r -- '{"action":"comment","key":"EXP-1","body_file":"'$run'/comments/hard.md"}' >>"$q"
  replay
  check "no comment through a hard link" 0 "$(grep -c 'comment EXP-1 outside' $sb/calls)"

  print -r -- "an oversized body_file is rejected"
  head -c 70000 /dev/zero | tr '\0' b >"$run/comments/big.md"
  print -r -- '{"action":"comment","key":"EXP-1","body_file":"'$run'/comments/big.md"}' >>"$q"
  replay
  check "no comment from a file over the cap" 0 "$(grep -c 'comment EXP-1 bbbb' $sb/calls)"

  print -r -- "a relative body_file is rejected, even one that lands in the run dir"
  print -r -- "relative" >"$run/comments/rel.md"
  print -r -- '{"action":"comment","key":"EXP-1","body_file":"../run/comments/rel.md"}' >>"$q"
  replay
  check "no comment from a relative path" 0 "$(grep -c 'comment EXP-1 relative' $sb/calls)"

  print -r -- "the tracker reads the canonical path that was checked"
  print -r -- "canonical" >"$run/comments/EXP-1d.md"
  print -r -- '{"action":"comment","key":"EXP-1","body_file":"'$run'/comments/../comments/EXP-1d.md"}' >>"$q"
  replay
  check "comment posted" 1 "$(grep -c 'comment EXP-1 canonical' $sb/calls)"
  check "path handed over has no .." 0 "$(grep -c '^path .*/\.\./' $sb/calls)"

  print -r -- "a missing body_file is logged as missing"
  print -r -- '{"action":"comment","key":"EXP-1","body_file":"'$run'/comments/nope.md"}' >>"$q"
  replay
  check "reason is missing" 1 "$(ok_in_log "REJECT comment on EXP-1: body_file missing ('$run/comments/nope.md'")"

  print -r -- "a key that is not KEY-123 is rejected before any use"
  # A newline makes grep -x match each line on its own, so this passed
  # is_eligible; the / and .. would then reach asks/<key>.adf.json.
  print -r -- '{"action":"ask","key":"../x\nEXP-1","questions":["shape?"]}' >>"$q"
  print -r -- '{"action":"comment","key":"x\nEXP-1","body_file":"'$run'/comments/EXP-1.md"}' >>"$q"
  print -r -- '{"action":"comment","key":"-EXP-1","body_file":"'$run'/comments/EXP-1.md"}' >>"$q"
  replay
  check "no ask for a malformed key" 0 "$(grep -c 'shape?' $sb/calls)"
  check "no comment for a key with a newline" 0 "$(grep -cx 'comment x' $sb/calls)"
  check "all rejected for their shape" 3 "$(ok_in_log 'key does not look like KEY-123')"

  print -r -- "a legit create-slice goes through"
  mkdir -p "$run/slices"; print -r -- "slice body" >"$run/slices/s1.md"
  print -r -- '{"action":"create-slice","title":"legit","body_file":"'$run'/slices/s1.md"}' >>"$q"
  replay
  check "slice created" 1 "$(ok_in_log 'OK create-slice ABC-9 (legit)')"

  print -r -- "a FIFO as body_file does not hang the replay"
  mkfifo "$run/comments/pipe"
  print -r -- '{"action":"comment","key":"EXP-1","body_file":"'$run'/comments/pipe"}' >>"$q"
  check "replay finished within 5s" 0 "$(replay_within; print $?)"
  rm -f "$run/comments/pipe"   # the line stays queued: later replays must not meet it

  print -r -- "check and read see the same file (.. folded before symlinks)"
  # The kernel resolves comments/d/.. to slices/, a regular slices/pipe; :A
  # folds the .. first and lands on the FIFO comments/pipe.
  mkdir -p "$run/slices/sub"; ln -s "$run/slices/sub" "$run/comments/d"
  print -r -- "decoy" >"$run/slices/pipe"; mkfifo "$run/comments/pipe"
  print -r -- '{"action":"comment","key":"EXP-1","body_file":"'$run'/comments/d/../pipe"}' >>"$q"
  check "replay finished within 5s" 0 "$(replay_within; print $?)"
  rm -f "$run/comments/pipe"

  print -r -- "a legit ask posts the questions and labels the item"
  print -r -- '{"action":"ask","key":"EXP-1","questions":["why?"]}' >>"$q"
  replay
  check "questions posted" 1 "$(grep -c '^ask EXP-1 .*why?' $sb/calls)"
  check "hitl label added" 1 "$(grep -cx hitl $sb/labels)"

  print -r -- "a failed ask is retried, over the file the first try left"
  print -r -- '{"action":"ask","key":"EXP-1","questions":["again?"]}' >>"$q"
  touch "$sb/fail"; replay; rm "$sb/fail"; replay
  check "retry posted" 2 "$(grep -c '^ask EXP-1 .*again?' $sb/calls)"
  check "both asks confirmed" 2 "$(ok_in_log 'OK ask EXP-1')"

  print -r -- "ask does not write through a planted hard link"
  rm -f "$run/asks/EXP-1.adf.json"; ln "$sb/outside.md" "$run/asks/EXP-1.adf.json"
  print -r -- '{"action":"ask","key":"EXP-1","questions":["hard?"]}' >>"$q"
  replay
  check "file outside the run dir untouched" outside "$(<$sb/outside.md)"

  print -r -- "ask refuses a planted symlink as its body file"
  rm -f "$run/asks/EXP-1.adf.json"; ln -s "$sb/outside.md" "$run/asks/EXP-1.adf.json"
  print -r -- '{"action":"ask","key":"EXP-1","questions":["how?"]}' >>"$q"
  replay
  check "file outside the run dir untouched" outside "$(<$sb/outside.md)"

  print -r -- "ask refuses an asks dir that points out of the run dir"
  rm -rf "$run/asks"; mkdir -p "$sb/elsewhere"; ln -s "$sb/elsewhere" "$run/asks"
  print -r -- '{"action":"ask","key":"EXP-1","questions":["where?"]}' >>"$q"
  replay
  check "nothing written outside the run dir" 0 "$(ls -A $sb/elsewhere | wc -l | tr -d ' ')"

  rm -rf "$sb"
}

print -r -- "== real trackers/jira.sh"
run_suite "$REAL"
real_fails=$fails

# run_mutant <label> <sed expression>: the suite must FAIL against the mutant.
mutants_caught=0 mutants_total=0
run_mutant() {
  local m="$(mktemp -d)/jira.sh"
  print -r -- "== mutant: $1 (must FAIL)"
  sed "$2" "$REAL" >"$m"
  cmp -s "$REAL" "$m" && { print -r -- "mutation did not apply: $1"; exit 2; }
  fails=0; run_suite "$m"
  (( mutants_total++ )); (( fails > 0 )) && (( mutants_caught++ ))
  print -r -- "   $1: $fails failure(s)"
}

run_mutant "ledger check disabled"         's/^already_applied() .*/already_applied() { return 1; }/'
run_mutant "body_file not canonicalised"   's/^\( *local p=\)\${raw:A} root=\${run_dir:A}/\1$raw root=$run_dir/'
run_mutant ":a, which does not resolve symlinks" '/^ *local p=/s/:A}/:a}/g'
run_mutant "relative paths allowed"        '/body_reject=relative/d'
run_mutant "non-regular files allowed"     '/body_reject="not regular"; return 1; }$/{/-f /d;}'
run_mutant "no size cap"                   '/body_reject="too big"/d'
run_mutant "hard links allowed"            '/body_reject="hard link"/d'
run_mutant "action_id reads unchecked"     's/check_body_file "$bf" \&\& cat -- "$body_path"/cat -- "$bf"/'
run_mutant "tracker gets the raw path"     's/thomctl issue comment "$key" -f "$body_path"/thomctl issue comment "$key" -f "$body_file"/'
run_mutant "missing reported as not regular" '/body_reject=missing; return 1; }$/{/-e /d;}'
run_mutant "key shape not checked"         '/key does not look like KEY-123/d'
run_mutant "asks dir not checked"          's/^ *asks_ok "$body_file" || .*/:/'
run_mutant "every ask rejected"            's/^asks_ok() {/asks_ok() { return 1/'
run_mutant "ask writes in place"           's|^ *tmp=$(mktemp .*|tmp=$body_file|'

print -r -- "real failures: $real_fails, mutants caught: $mutants_caught/$mutants_total"
(( real_fails == 0 && mutants_caught == mutants_total ))
