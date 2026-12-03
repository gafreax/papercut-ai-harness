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
# Usage: offline-probe.sh --install CMD [--base BRANCH] <checkout> [<checkout> ...]

set -u

usage() { print -r -- "usage: offline-probe.sh --install CMD [--base BRANCH] <checkout>..." >&2; exit 2; }
INSTALL="" BASE="main"
typeset -a CHECKOUTS
while (( $# )); do
  case "$1" in
    --install) (( $# >= 2 )) || usage; INSTALL="$2"; shift ;;
    --base)    (( $# >= 2 )) || usage; BASE="$2"; shift ;;
    -*)        usage ;;
    *)         CHECKOUTS+=("${1/#\~/$HOME}") ;;
  esac
  shift
done
[[ -n "$INSTALL" && ${#CHECKOUTS} -gt 0 ]] || usage

# The temporary worktree must not outlive the probe, also when the preflight
# kills it at its deadline.
TMP="" CO=""
cleanup() {
  [[ -n "$TMP" ]] || return 0
  [[ -n "$CO" ]] && git -C "$CO" worktree remove --force "$TMP/wt" >/dev/null 2>&1
  rm -rf "$TMP"
  [[ -n "$CO" ]] && git -C "$CO" worktree prune >/dev/null 2>&1
  TMP=""
}
trap cleanup EXIT
trap 'cleanup; exit 143' TERM INT HUP

for CO in "${CHECKOUTS[@]}"; do
  # Best effort: offline, the last fetched base is still the best guess.
  git -C "$CO" fetch -q origin "$BASE" >/dev/null 2>&1 \
    || print -r -- "offline-probe: could not fetch origin/$BASE in $CO, using the last fetched one"
  TMP="$(mktemp -d)"
  if ! git -C "$CO" worktree add -q --detach "$TMP/wt" "origin/$BASE" >"$TMP/out" 2>&1; then
    print -r -- "offline-probe: FAILED $CO — cannot check out origin/$BASE:"
    tail -n 5 "$TMP/out"
    exit 1
  fi
  ( cd "$TMP/wt" && zsh -c "$INSTALL" ) >"$TMP/out" 2>&1
  rc=$?
  if (( rc != 0 )); then
    print -r -- "offline-probe: FAILED $CO at origin/$BASE (exit $rc) — last lines of the install:"
    tail -n 15 "$TMP/out"
    exit 1
  fi
  print -r -- "offline-probe: ok $CO at origin/$BASE"
  cleanup
done
exit 0
