#!/bin/zsh
# Proves the runner skips the registry login only when the base branch
# installs without it, and logs in whenever that is not certain.
#
# Background: from 2026-11-28 to 11-30 the run waited every day for the cloud
# login behind the package registry, although the local package store held
# every package the base branch needed. Nothing here contacts a registry: the
# repository is a local bare one and the "install" succeeds while a file
# exists.
#
# Usage: tests/registry-login.sh
# It runs the suite against bin/papercuts-lib.sh (must pass), then against a
# copy per broken behaviour (each must fail), listed at the bottom.

set -uo pipefail
HERE="${0:A:h}"
REAL="$HERE/../bin/papercuts-lib.sh"
HARNESS="$HERE/.."

fails=0
check() { # <description> <expected> <actual>
  if [[ "$2" == "$3" ]]; then print -r -- "  ok   $1"
  else print -r -- "  FAIL $1 (expected $2, got $3)"; (( fails++ )); fi
}

g() { git -c user.name=t -c user.email=t@example.com -c init.defaultBranch=main "$@"; }

make_config() { # <sandbox> <jq object merged into verify>
  jq -n "$2"' as $v | {project: {base_branch: "main"}, preflight: {unless_timeout_seconds: 10},
    verify: ({registry_login: "login", install: "online"} + $v)}' >"$1/config.json"
}

# Prints "needed" or "not-needed" for one call.
decide() { # <lib> <sandbox> <install command>
  ( LOGFILE="$2/log"
    log() { print -r -- "$*" >>"$LOGFILE"; }
    source "$1"
    registry_login_skippable "$2/config.json" "$3" "$2/checkout" "$HARNESS" ) \
    && print not-needed || print needed
}

suite() { # <lib>
  local lib="$1" sb ok
  sb="$(mktemp -d)"
  g init -q --bare "$sb/origin.git"; g clone -q "$sb/origin.git" "$sb/seed" 2>/dev/null
  touch "$sb/seed/lock"; g -C "$sb/seed" add lock; g -C "$sb/seed" commit -qm base; g -C "$sb/seed" push -q origin main
  g clone -q "$sb/origin.git" "$sb/checkout"
  ok="test -e $sb/store-ok && touch $sb/probed"

  touch "$sb/store-ok"
  make_config "$sb" '{offline_install: "offline", registry_login_unless_offline: true}'
  check "store enough: login skipped" not-needed "$(decide $lib $sb "$ok")"
  check "store enough: log says so" 1 "$(grep -c 'registry login not needed' $sb/log)"

  rm "$sb/store-ok" "$sb/probed"
  check "store not enough: login needed" needed "$(decide $lib $sb "$ok")"

  touch "$sb/store-ok"
  make_config "$sb" '{offline_install: "offline"}'
  check "flag off: login needed, base branch not probed" "needed no" \
    "$(decide $lib $sb "$ok") $([[ -e $sb/probed ]] && print yes || print no)"

  make_config "$sb" '{registry_login_unless_offline: true}'
  check "no offline install configured: login needed" needed "$(decide $lib $sb "$ok")"
  check "no offline install configured: warned" 1 "$(grep -c 'WARN: verify.registry_login_unless_offline' $sb/log)"
  rm -rf "$sb"

  # The login is needed after all, and the preflight had skipped it on its
  # unless: the preflight's rules apply again, so an expired login waits.
  sb="$(mktemp -d)"
  jq -n '{notify: {enabled: false}, preflight: {wait_minutes: 1, retries: 1,
    checks: [{name: "Cloud", test: "false", fix: "login", unless: "true"}]}}' >"$sb/config.json"
  check "needed after all: expired login holds the run" 1 "$(preflight_again $lib $sb)"
  jq '.preflight.checks[0].test = "true"' "$sb/config.json" >"$sb/c2" && mv "$sb/c2" "$sb/config.json"
  check "needed after all: valid login lets it through" 0 "$(preflight_again $lib $sb)"
  jq '.preflight.checks[0].test = "false" | del(.preflight.checks[0].unless)' "$sb/config.json" >"$sb/c2" && mv "$sb/c2" "$sb/config.json"
  check "no unless anywhere: the first preflight was enough, nothing runs" 0 "$(preflight_again $lib $sb)"
  rm -rf "$sb"
}

# Prints the exit status of registry_login_preflight.
preflight_again() { # <lib> <sandbox>
  ( LOGFILE="$2/log"
    log() { print -r -- "$*" >>"$LOGFILE"; }
    source "$1"
    PAPERCUTS_PREFLIGHT_WAIT_SECONDS=1 PAPERCUTS_PREFLIGHT_POLL_SECONDS=1 \
      registry_login_preflight "$2/config.json" "$2/log" "$HARNESS" )
  print $?
}

print -r -- "bin/papercuts-lib.sh (registry_login_skippable, registry_login_preflight):"
suite "$REAL"
real_fails=$fails

mutate() { # <label> <sed expression>
  local mutant="$(mktemp -d)/papercuts-lib.sh"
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
mutate "flag ignored" 's/^  \[\[ "\$(jq -r .\.verify\.registry_login_unless_offline \/\/ false. "\$config")" == "true" \]\] || return 1/  true/' || caught=0
mutate "unless still on in the second preflight" 's/^  PAPERCUTS_PREFLIGHT_IGNORE_UNLESS=1 zsh/  zsh/' || caught=0
mutate "probe result ignored" 's/^  if (( rc == 0 )); then/  if true; then/' || caught=0
mutate "offline install not required" '/WARN: verify.registry_login_unless_offline needs/{n;s/^    return 1$/    :/;}' || caught=0

print -r -- ""
if (( real_fails == 0 && caught )); then
  print -r -- "PASS: suite green on the real script, every mutant caught"
  exit 0
fi
print -r -- "FAIL: real=$real_fails failure(s), mutants caught=$caught"
exit 1
