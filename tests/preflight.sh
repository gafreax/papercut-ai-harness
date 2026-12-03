#!/bin/zsh
# Proves the credential preflight stops a run on an expired login and lets it
# through once the human renews it.
#
# Background: on 2026-11-21 and 2026-11-23 the cloud login behind the package
# registry had expired overnight; the run aborted two minutes in with
# "registry login failed" and the day's work was lost. Nothing here talks to a
# cloud: the "credential" is a file in a temp dir, valid while it exists, and
# notifications go to a file instead of the screen.
#
# Usage: tests/preflight.sh
# It runs the suite against bin/preflight.sh (must pass), then against a copy
# per mutated behaviour (must fail) — the mutation check that shows the tests
# cover the check and not just the exit path.

set -uo pipefail
HERE="${0:A:h}"
REAL="$HERE/../bin/preflight.sh"

fails=0
check() { # <description> <expected> <actual>
  if [[ "$2" == "$3" ]]; then print -r -- "  ok   $1"
  else print -r -- "  FAIL $1 (expected $2, got $3)"; (( fails++ )); fi
}

make_config() { # <sandbox> [jq object merged into the check]
  local sb="$1" extra="${2:-{\}}"
  jq -n --arg sb "$sb" "$extra"' as $extra | {
    run: {schedule: "10:00"},
    notify: {enabled: true, journal: null, command: ("printf \"%s|%s\\n\" \"$PC_TITLE\" \"$PC_BODY\" >>" + $sb + "/notified")},
    preflight: {
      checks: [{name: "Test login", test: ("test -e " + $sb + "/valid"), fix: "touch valid"} + $extra],
      wait_minutes: 1, remind_minutes: 30, retries: 2, check_timeout_seconds: 5
    }
  }' >"$sb/config.json"
}

zmodload zsh/datetime
age_file() { # <hours> <file>: create the file as if written <hours> ago
  local stamp; strftime -s stamp '%Y%m%d%H%M.%S' $(( EPOCHSECONDS - $1 * 3600 ))
  touch -t "$stamp" "$2"
}

lines() { [[ -e "$1" ]] && wc -l <"$1" | tr -d ' ' || print 0; }
hits() { [[ -e "$2" ]] && { grep -c -- "$1" "$2" || true; } || print 0; }

suite() { # <preflight script>
  local script="$1" sb rc
  export PAPERCUTS_PREFLIGHT_RETRY_DELAY=0 PAPERCUTS_PREFLIGHT_POLL_SECONDS=1
  # The config says one minute; the wait itself is the same code either way.
  export PAPERCUTS_PREFLIGHT_WAIT_SECONDS=6

  sb="$(mktemp -d)"; make_config "$sb"; touch "$sb/valid"
  zsh "$script" --warn --config "$sb/config.json" --log "$sb/log"; rc=$?
  check "valid login: --warn exits 0" 0 $rc
  check "valid login: no notification" 0 "$(lines $sb/notified)"
  rm -rf "$sb"

  sb="$(mktemp -d)"; make_config "$sb"
  zsh "$script" --warn --config "$sb/config.json" --log "$sb/log"; rc=$?
  check "expired login: --warn exits 1" 1 $rc
  check "expired login: --warn notifies once" 1 "$(lines $sb/notified)"
  check "expired login: notification names the fix" 1 "$(hits 'touch valid' $sb/notified)"
  rm -rf "$sb"

  # The human logs in three seconds into the wait.
  sb="$(mktemp -d)"; make_config "$sb"
  ( sleep 3; touch "$sb/valid" ) &
  zsh "$script" --wait --config "$sb/config.json" --log "$sb/log"; rc=$?
  wait
  check "login during the wait: --wait exits 0" 0 $rc
  check "login during the wait: log says it resumed" 1 "$(hits 'credentials valid after' $sb/log)"
  rm -rf "$sb"

  # Nobody logs in: the wait (1 min) runs out.
  sb="$(mktemp -d)"; make_config "$sb"
  zsh "$script" --wait --config "$sb/config.json" --log "$sb/log"; rc=$?
  check "no login: --wait exits 1" 1 $rc
  check "no login: abort is notified" 1 "$(hits 'run aborted, login not renewed' $sb/notified)"
  rm -rf "$sb"

  # A login under a session-length policy passes its test right up to the
  # minute it expires. On 2026-11-25 the 09:00 check said ok, the session ran
  # out at 09:19 and the 10:00 run waited two hours for nobody. With
  # max_age_hours the check also asks how long ago the login happened.
  sb="$(mktemp -d)"; make_config "$sb" '{issued_file: ($sb + "/valid"), max_age_hours: 22}'
  age_file 23 "$sb/valid"
  zsh "$script" --warn --config "$sb/config.json" --log "$sb/log"; rc=$?
  check "old login, test still passing: --warn exits 1" 1 $rc
  check "old login: notification names the fix" 1 "$(hits 'touch valid' $sb/notified)"
  check "old login: log says how old it is" 1 "$(hits 'logged in 23 h ago' $sb/log)"
  rm -rf "$sb"

  sb="$(mktemp -d)"; make_config "$sb" '{issued_file: ($sb + "/valid"), max_age_hours: 22}'
  age_file 21 "$sb/valid"
  zsh "$script" --warn --config "$sb/config.json" --log "$sb/log"; rc=$?
  check "login within max age: --warn exits 0" "0 0" "$rc $(lines $sb/notified)"
  rm -rf "$sb"

  # Renewing the login rewrites the file: the wait ends.
  sb="$(mktemp -d)"; make_config "$sb" '{issued_file: ($sb + "/valid"), max_age_hours: 22}'
  age_file 23 "$sb/valid"
  ( sleep 3; touch "$sb/valid" ) &
  zsh "$script" --wait --config "$sb/config.json" --log "$sb/log"; rc=$?
  wait
  check "old login renewed during the wait: --wait exits 0" 0 $rc
  rm -rf "$sb"

  # The registry login is needed only to download packages the local store
  # lacks. From 2026-11-28 to 11-30 the run waited every day for a login it
  # did not need: `unless` says when a failing check does not matter.
  sb="$(mktemp -d)"; make_config "$sb" '{unless: ("touch " + $sb + "/unless-ran")}'
  zsh "$script" --warn --config "$sb/config.json" --log "$sb/log"; rc=$?
  check "expired login not needed: --warn exits 0" 0 $rc
  check "expired login not needed: no notification" 0 "$(lines $sb/notified)"
  check "expired login not needed: log says so" 1 "$(hits 'not needed: Test login' $sb/log)"
  rm -rf "$sb"

  sb="$(mktemp -d)"; make_config "$sb" '{unless: "false"}'
  zsh "$script" --warn --config "$sb/config.json" --log "$sb/log"; rc=$?
  check "expired login, unless fails: --warn exits 1" 1 $rc
  check "expired login, unless fails: notification names the fix" 1 "$(hits 'touch valid' $sb/notified)"
  rm -rf "$sb"

  sb="$(mktemp -d)"; make_config "$sb" '{issued_file: ($sb + "/valid"), max_age_hours: 22, unless: "true"}'
  age_file 23 "$sb/valid"
  zsh "$script" --warn --config "$sb/config.json" --log "$sb/log"; rc=$?
  check "old login not needed: --warn exits 0" "0 0" "$rc $(lines $sb/notified)"
  rm -rf "$sb"

  # While the run waits for a human the store does not change, and each try
  # of the unless can take a minute: it runs once, before the wait.
  sb="$(mktemp -d)"; make_config "$sb" '{unless: ("print x >>" + $sb + "/unless-runs; false")}'
  ( sleep 4; touch "$sb/valid" ) &
  zsh "$script" --wait --config "$sb/config.json" --log "$sb/log"; rc=$?
  wait
  check "unless during a wait: runs once, then the login ends the wait" "0 1" "$rc $(lines $sb/unless-runs)"
  rm -rf "$sb"

  # Two expired logins, one of them not needed. The human renews the other
  # one during the wait: the run starts, and nobody is asked for the login
  # that was not needed.
  sb="$(mktemp -d)"; make_config "$sb" '{unless: "true"}'
  jq --arg sb "$sb" '.preflight.checks += [{name: "Other login", test: ("test -e " + $sb + "/other"), fix: "touch other"}]' \
    "$sb/config.json" >"$sb/c2" && mv "$sb/c2" "$sb/config.json"
  ( sleep 4; touch "$sb/other" ) &
  zsh "$script" --wait --config "$sb/config.json" --log "$sb/log"; rc=$?
  wait
  check "not needed stays not needed during the wait" "0 0" "$rc $(hits 'touch valid' $sb/notified)"
  rm -rf "$sb"

  # The runner found the login needed after all: unless is off, the run waits.
  sb="$(mktemp -d)"; make_config "$sb" '{unless: "true"}'
  PAPERCUTS_PREFLIGHT_IGNORE_UNLESS=1 zsh "$script" --warn --config "$sb/config.json" --log "$sb/log"; rc=$?
  check "unless turned off by the runner: the login is needed" 1 $rc
  rm -rf "$sb"

  # The unless has its own deadline, not the check's.
  sb="$(mktemp -d)"; make_config "$sb" '{unless: "sleep 3"}'
  jq '.preflight.unless_timeout_seconds = 1' "$sb/config.json" >"$sb/c2" && mv "$sb/c2" "$sb/config.json"
  zsh "$script" --warn --config "$sb/config.json" --log "$sb/log"; rc=$?
  check "unless past its deadline: the check is needed" 1 $rc
  rm -rf "$sb"

  # A valid login never pays for the unless (it can take a minute).
  sb="$(mktemp -d)"; make_config "$sb" '{unless: ("touch " + $sb + "/unless-ran")}'; touch "$sb/valid"
  zsh "$script" --warn --config "$sb/config.json" --log "$sb/log"; rc=$?
  check "valid login: unless not run" "0 no" "$rc $([[ -e $sb/unless-ran ]] && print yes || print no)"
  rm -rf "$sb"

  # No checks configured: nothing to do, nothing said.
  sb="$(mktemp -d)"; print -r -- '{"notify":{"enabled":true,"command":"touch '"$sb"'/notified"}}' >"$sb/config.json"
  zsh "$script" --wait --config "$sb/config.json" --log "$sb/log"; rc=$?
  check "no checks: exits 0 without notifying" "0 no" "$rc $([[ -e $sb/notified ]] && print yes || print no)"
  rm -rf "$sb"
}

print -r -- "bin/preflight.sh:"
suite "$REAL"
real_fails=$fails

mutate() { # <label> <sed expression>
  local mutant="$(mktemp -d)/preflight.sh"
  sed "$2" "$REAL" >"$mutant"
  cmp -s "$REAL" "$mutant" && { print -r -- "mutation did not apply ($1)"; exit 2; }
  fails=0
  print -r -- "mutant ($1) — expected to fail:"
  suite "$mutant" >/dev/null
  rm -rf "${mutant:h}"
  print -r -- "  $fails failure(s)"
  (( fails > 0 ))
}

caught=1
mutate "every check reports valid" 's/^      if run_test "\$test"; then ok=1; break; fi/      ok=1; break/' || caught=0
# The 2026-11-25 failure, exactly: only the test is looked at, not the age.
mutate "login age ignored" 's/^    if (( ok )) \&\& \[\[ -n "\$max_age" \]\]; then/    if false; then/' || caught=0
mutate "unless ignored" 's/^  \[\[ -n "\$2" \]\] \&\& (( EVAL_UNLESS )) || return 1/  return 1/' || caught=0
mutate "not needed forgotten during the wait" 's/^  (( \${+NOT_NEEDED\[\$1\]} )) \&\& return 0$/  :/' || caught=0
mutate "runner cannot turn unless off" '/PAPERCUTS_PREFLIGHT_IGNORE_UNLESS:-/d' || caught=0
mutate "unless rerun on every poll" 's/^EVAL_UNLESS=0$/EVAL_UNLESS=1/' || caught=0
mutate "unless under the check's deadline" 's/^  run_test "\$2" "\$UNLESS_TIMEOUT"; rc=\$?/  run_test "$2"; rc=$?/' || caught=0
mutate "unless always passes" 's/^  run_test "\$2" "\$UNLESS_TIMEOUT"; rc=\$?/  rc=0/' || caught=0

print -r -- ""
if (( real_fails == 0 && caught )); then
  print -r -- "PASS: suite green on the real script, every mutant caught"
  exit 0
fi
print -r -- "FAIL: real=$real_fails failure(s), mutants caught=$caught"
exit 1
