#!/bin/zsh
# offline-probe.sh — can today's base branch be installed without a login?
#
# A private package registry behind a cloud login that a session policy
# expires daily, with no service account allowed, cost the job three days
# (2026-11-28 to 11-30) waiting for a login nobody gave. Yet the login is only
# needed to DOWNLOAD a private package. A run cannot change dependencies, so
# its worktrees only need what the base branch's lockfile already lists, and
# the machine's package store usually holds all of it from the owner's own
# work. Then the install works offline and nobody needs to log in.
#
# For each checkout: fetch the base branch, check it out in a temporary
# detached worktree, run the install command there, remove the worktree. Exits
# 0 when every checkout installs; 1 as soon as one does not, after printing
# the tail of the install's output (a missing package is named there).
#
# It reads no config: the preflight (an `unless` command) and the runner
# (verify.registry_login_unless_offline) call it with what they know. The
# command runs as given, so it carries any wrapper it needs (a version
# manager's `exec`, say) and may be a fallback chain such as
# `<install> --offline || <install>`.
#
# --timeout SECONDS bounds each install (0, the default, means none): an
# install that hangs on a dead network must not hold up the run.
#
# Usage: offline-probe.sh --install CMD [--base BRANCH] [--timeout SECONDS] <checkout>...

set -u
zmodload zsh/datetime

usage() { print -r -- "usage: offline-probe.sh --install CMD [--base BRANCH] [--timeout SECONDS] <checkout>..." >&2; exit 2; }
INSTALL="" BASE="main" TIMEOUT=0
typeset -a CHECKOUTS
while (( $# )); do
  case "$1" in
    --install) (( $# >= 2 )) || usage; INSTALL="$2"; shift ;;
    --base)    (( $# >= 2 )) || usage; BASE="${2:-main}"; shift ;;
    --timeout) [[ "${2:-}" == <-> ]] || usage; TIMEOUT="$2"; shift ;;
    -*)        usage ;;
    *)         CHECKOUTS+=("${1/#\~/$HOME}") ;;
  esac
  shift
done
[[ -n "$INSTALL" && ${#CHECKOUTS} -gt 0 ]] || usage

# Neither the install nor the temporary worktree may outlive the probe, also
# when the preflight kills it at its deadline. A script has no job control,
# so the install cannot get a process group of its own: its process tree is
# walked instead, children first, so the package manager's workers go too.
TMP="" CURRENT_CHECKOUT="" INSTALL_PID=""
kill_tree() {
  local child
  for child in $(pgrep -P "$1"); do kill_tree "$child"; done
  kill -TERM "$1" 2>/dev/null
}
stop_install() {
  [[ -n "$INSTALL_PID" ]] || return 0
  kill_tree "$INSTALL_PID"
  wait "$INSTALL_PID" 2>/dev/null
  INSTALL_PID=""
}
cleanup() {
  stop_install
  [[ -n "$TMP" ]] || return 0
  git -C "$CURRENT_CHECKOUT" worktree remove --force "$TMP/wt" >/dev/null 2>&1
  rm -rf "$TMP"
  git -C "$CURRENT_CHECKOUT" worktree prune >/dev/null 2>&1
  TMP=""
}
trap cleanup EXIT
trap 'cleanup; exit 143' TERM
trap 'cleanup; exit 130' INT
trap 'cleanup; exit 129' HUP

for CURRENT_CHECKOUT in "${CHECKOUTS[@]}"; do
  CO="$CURRENT_CHECKOUT"
  # Best effort: offline, the last fetched base is still the best guess.
  TMP="$(mktemp -d)"
  if ! git -C "$CO" fetch -q origin "$BASE" >"$TMP/fetch" 2>&1; then
    print -r -- "offline-probe: could not fetch origin/$BASE in $CO, using the last fetched one — git said:"
    tail -n 3 "$TMP/fetch"
  fi
  if ! git -C "$CO" worktree add -q --detach "$TMP/wt" "origin/$BASE" >"$TMP/out" 2>&1; then
    print -r -- "offline-probe: FAILED $CO — cannot check out origin/$BASE:"
    tail -n 5 "$TMP/out"
    exit 1
  fi
  ( cd "$TMP/wt" && exec zsh -c "$INSTALL" ) >"$TMP/out" 2>&1 &
  INSTALL_PID=$!
  started=$EPOCHREALTIME
  while kill -0 "$INSTALL_PID" 2>/dev/null; do
    if (( TIMEOUT > 0 && EPOCHREALTIME - started >= TIMEOUT )); then
      stop_install
      print -r -- "offline-probe: FAILED $CO at origin/$BASE — install still running after ${TIMEOUT}s, stopped; last lines:"
      tail -n 15 "$TMP/out"
      exit 1
    fi
    sleep 0.2
  done
  wait "$INSTALL_PID"; rc=$?
  INSTALL_PID=""
  if (( rc != 0 )); then
    print -r -- "offline-probe: FAILED $CO at origin/$BASE (exit $rc) — last lines of the install:"
    tail -n 15 "$TMP/out"
    exit 1
  fi
  print -r -- "offline-probe: ok $CO at origin/$BASE"
  cleanup
done
exit 0
