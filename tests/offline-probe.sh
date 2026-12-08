#!/bin/zsh
# Proves the offline probe judges the base branch as it is on the remote, not
# the checkout as it happens to be, and leaves nothing behind.
#
# Background: from 2026-11-28 to 11-30 the run waited every day for a cloud
# login that only downloading private packages needs, while the machine's
# package store already held every package the base branch uses. The probe is
# what tells the two cases apart. Nothing here installs anything: the
# "lockfile" is a file listing one package, the "store" is a directory, and
# the install command succeeds when the store holds the listed package.
#
# Usage: tests/offline-probe.sh
# It runs the suite against bin/offline-probe.sh (must pass), then against a
# copy per broken behaviour (each must fail), listed at the bottom.

set -uo pipefail
HERE="${0:A:h}"
REAL="$HERE/../bin/offline-probe.sh"

fails=0
check() { # <description> <expected> <actual>
  if [[ "$2" == "$3" ]]; then print -r -- "  ok   $1"
  else print -r -- "  FAIL $1 (expected $2, got $3)"; (( fails++ )); fi
}

g() { git -c user.name=t -c user.email=t@example.com -c init.defaultBranch=main "$@"; }

# <sandbox> <name>: a bare origin and a checkout of it whose origin/main is one
# commit behind the remote — the remote's lockfile moved to pkg-new, the
# checkout's last fetch still says pkg-old.
make_repo() {
  local sb="$1" name="$2"
  g init -q --bare "$sb/$name.git"
  g clone -q "$sb/$name.git" "$sb/$name-seed" 2>/dev/null
  print -r -- pkg-old >"$sb/$name-seed/lock"
  g -C "$sb/$name-seed" add lock; g -C "$sb/$name-seed" commit -qm old; g -C "$sb/$name-seed" push -q origin main
  g clone -q "$sb/$name.git" "$sb/$name"
  print -r -- pkg-new >"$sb/$name-seed/lock"
  g -C "$sb/$name-seed" commit -qam new; g -C "$sb/$name-seed" push -q origin main
}

worktrees() { git -C "$1" worktree list | wc -l | tr -d ' '; }

suite() { # <probe script>
  local script="$1" sb rc install
  sb="$(mktemp -d)"; mkdir "$sb/store"
  make_repo "$sb" a; make_repo "$sb" b
  install="test -e $sb/store/\$(cat lock)"

  touch "$sb/store/pkg-new"
  zsh "$script" --install "$install" "$sb/a" "$sb/b" >"$sb/out" 2>&1; rc=$?
  check "store holds what the remote base needs: exits 0" 0 $rc
  check "no temporary worktree left behind" "1 1" "$(worktrees $sb/a) $(worktrees $sb/b)"

  rm "$sb/store/pkg-new"; touch "$sb/store/pkg-old"
  zsh "$script" --install "$install" "$sb/a" >"$sb/out" 2>&1; rc=$?
  check "store holds only what the stale checkout needs: exits 1" 1 $rc
  check "failure names the checkout" 1 "$(grep -c "FAILED $sb/a" $sb/out)"
  check "no temporary worktree left behind after a failure" 1 "$(worktrees $sb/a)"

  # One checkout out of two cannot install: the probe as a whole fails.
  touch "$sb/store/pkg-new"; print -r -- pkg-missing >"$sb/b-seed/lock"
  g -C "$sb/b-seed" commit -qam missing; g -C "$sb/b-seed" push -q origin main
  zsh "$script" --install "$install" "$sb/a" "$sb/b" >"$sb/out" 2>&1; rc=$?
  check "second checkout cannot install: exits 1" 1 $rc

  # An install that hangs (a dead network) is stopped at the deadline, with
  # everything it started.
  zsh "$script" --timeout 1 --install "sh -c 'sleep 4 & sleep 4'; touch $sb/finished" "$sb/a" >"$sb/out" 2>&1; rc=$?
  sleep 1
  check "install past the deadline: exits 1" 1 $rc
  check "install past the deadline: never finished, nothing left running" "no 0" \
    "$([[ -e $sb/finished ]] && print yes || print no) $(pgrep -f 'sleep 4' | wc -l | tr -d ' ')"
  check "install past the deadline: no temporary worktree left behind" 1 "$(worktrees $sb/a)"

  # Killed from outside, as the preflight does at the unless deadline.
  zsh "$script" --install "sh -c 'sleep 5 & sleep 5'" "$sb/a" >"$sb/out" 2>&1 &
  local pid=$!
  sleep 1.5; kill $pid; wait $pid; rc=$?
  sleep 0.5
  check "killed: exits 143, nothing left running, no worktree left behind" "143 0 1" \
    "$rc $(pgrep -f 'sleep 5' | wc -l | tr -d ' ') $(worktrees $sb/a)"

  zsh "$script" "$sb/a" >/dev/null 2>&1; rc=$?
  check "no install command: usage error" 2 $rc
  rm -rf "$sb"
}

print -r -- "bin/offline-probe.sh:"
suite "$REAL"
real_fails=$fails

mutate() { # <label> <sed expression>
  local mutant="$(mktemp -d)/offline-probe.sh"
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
mutate "never fetches" 's/^  if ! git -C "\$CO" fetch -q origin "\$BASE" >"\$TMP\/fetch" 2>&1; then/  if false; then/' || caught=0
mutate "nothing cleaned up when killed" "/^trap 'cleanup; exit 143' TERM\$/d" || caught=0
mutate "deadline ignored" 's/^    if (( TIMEOUT > 0 \&\& EPOCHREALTIME - started >= TIMEOUT )); then/    if false; then/' || caught=0
mutate "installs in the checkout" 's/^  ( cd "\$TMP\/wt" \&\& /  ( cd "$CO" \&\& /' || caught=0

print -r -- ""
if (( real_fails == 0 && caught )); then
  print -r -- "PASS: suite green on the real script, every mutant caught"
  exit 0
fi
print -r -- "FAIL: real=$real_fails failure(s), mutants caught=$caught"
exit 1
