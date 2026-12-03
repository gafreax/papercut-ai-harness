#!/bin/zsh
# papercuts-lib.sh — decisions the runner makes about the world, before and
# after a run, kept out of papercuts-daily.sh so they can be called and
# checked on their own. Sourced, not executed. Every function expects the
# caller to define `log` (the runner's goes to the day's log file).

# --------------------------------------------------------------------------
# Can this run do without the registry login?
# --------------------------------------------------------------------------
# Returns 0 only when it surely can: any other status, an error included,
# means log in, so a bug here costs a login and never a run. The login is only needed to
# download packages the local store does not have; from 2026-11-28 to 11-30
# the run waited every day for a login it did not need. With
# verify.registry_login_unless_offline, the base branch is installed in a
# throwaway worktree (bin/offline-probe.sh) with the workers' own install
# command, under the preflight's `unless` deadline. Anything unexpected —
# the flag off, no offline install configured, the probe failing — means the
# login is needed, as before.
registry_login_skippable() { # <config> <install command> <checkout> <harness dir>
  local config="$1" install="$2" checkout="$3" harness="$4" base timeout out rc
  [[ "$(jq -r '.verify.registry_login_unless_offline // false' "$config")" == "true" ]] || return 1
  if [[ -z "$(jq -r '.verify.offline_install // empty' "$config")" || -z "$install" ]]; then
    log "WARN: verify.registry_login_unless_offline needs verify.offline_install — logging in"
    return 1
  fi
  base="$(jq -r '.project.base_branch // "main"' "$config")"
  timeout="$(jq -r '.preflight.unless_timeout_seconds // 300' "$config")"
  # The probe runs the base branch's install scripts outside the sandbox, on
  # commits nobody has looked at yet: it gets none of the run's publishing
  # credentials. The fetch uses the user's own git credentials, as a pull
  # would.
  out="$(env -u GH_TOKEN -u GITHUB_TOKEN -u GIT_CONFIG_COUNT -u GIT_CONFIG_KEY_0 -u GIT_CONFIG_VALUE_0 \
           zsh "$harness/bin/offline-probe.sh" --install "$install" --base "$base" \
           --timeout "$timeout" "$checkout" 2>&1)"
  rc=$?
  print -r -- "$out" | while IFS= read -r line; do log "  $line"; done
  if (( rc == 0 )); then
    log "registry login not needed: the base branch installs without it"
    return 0
  fi
  log "registry login needed: the base branch does not install without it"
  return 1
}

# --------------------------------------------------------------------------
# The login is needed after all: hold the run to the preflight again
# --------------------------------------------------------------------------
# The preflight may have let the run through because a check's `unless` said
# the login was not needed, and the base branch moved before the runner's own
# probe (a lockfile change is enough, see docs/HOW-IT-WORKS.md). The login
# then has to meet the preflight's rules after all, the age rule included:
# the preflight runs again with `unless` off and waits for the human as it
# did before `unless` existed. Without any `unless` in the config the first
# preflight already held the run to them, so nothing runs.
registry_login_preflight() { # <config> <log file> <harness dir>
  jq -e '[.preflight.checks // [] | .[] | .unless // empty] | length > 0' "$1" >/dev/null || return 0
  log "registry login needed: checking the credentials again without unless"
  PAPERCUTS_PREFLIGHT_IGNORE_UNLESS=1 zsh "$3/bin/preflight.sh" --wait --config "$1" --log "$2"
}

# --------------------------------------------------------------------------
# Is a branch still waiting to be published?
# --------------------------------------------------------------------------
# Prints one of:
#   pending   commits exist that are not on the remote and not in any PR
#   landed    every local commit is in a PR that GitHub reports MERGED or CLOSED
#   unknown   GitHub could not be asked — distinct from both, on purpose
#   clean     nothing ahead
#
# Counting commits against the base branch is not enough once the remote
# branch is gone. The project squash-merges, and deletes the branch after the
# merge: the squash commit on main has a new SHA, so the original commits stay
# "ahead" forever. That is how three merged PRs were reported every morning as
# "3 branch(es) to publish" from 2026-08-15 to 2026-10-01. Only the code host
# knows the branch landed, so it is asked — but only in that one case, to keep
# a run with nothing to report from making network calls.
#
# A merged PR settles it only if it contains what is on disk: a commit made
# locally after the merge is still unpublished work, so the local HEAD must be
# one of the PR's commits. And a failed `gh` is reported as `unknown`, never
# folded into `landed` or `pending`: a network error must not read as
# "all clear", and it must not raise a false alarm either.
branch_publication_state() {
  local dir="$1" branch="$2" repo="$3" base="$4"
  local ahead head prs

  if git -C "$dir" rev-parse --verify -q "origin/$branch" >/dev/null 2>&1; then
    # The remote branch exists, so it is the honest reference: anything ahead
    # of it was not pushed, whatever any PR says.
    ahead=$(git -C "$dir" rev-list --count "origin/$branch..HEAD" 2>/dev/null || print 0)
    (( ahead > 0 )) && print pending || print clean
    return 0
  fi

  ahead=$(git -C "$dir" rev-list --count "origin/$base..HEAD" 2>/dev/null || print 0)
  (( ahead > 0 )) || { print clean; return 0; }

  # The same change may already be on the base under another SHA: the PR was
  # rebased or amended on the remote after this worktree committed, then
  # squash-merged. Its HEAD is then not among the PR's commits, and the check
  # below would call it pending forever (EXP-1742, 2026-11-11). `git cherry`
  # compares patch content, not SHAs: no "+" line means every local commit
  # has an equivalent on the base.
  if ! git -C "$dir" cherry "origin/$base" HEAD 2>/dev/null | grep -q '^+'; then
    log "not pending: $branch is $ahead commit(s) ahead of origin/$base by SHA, but every patch is already on origin/$base"
    print landed
    return 0
  fi

  head=$(git -C "$dir" rev-parse HEAD 2>/dev/null)
  # stderr kept apart from the JSON: gh prints notices there ("a new release is
  # available") even when it succeeds, and mixed in they would break the parse.
  local errf="${TMPDIR:-/tmp}/papercuts-gh.$$" err
  prs=$(gh pr list -R "$repo" --head "$branch" --state all --json state,commits 2>"$errf")
  local gh_status=$?
  err="$(<"$errf")"; rm -f "$errf"
  if (( gh_status != 0 )) || ! jq -e 'type == "array"' <<<"$prs" >/dev/null 2>&1; then
    log "WARN: could not ask GitHub about $branch ($ahead commit(s) ahead of origin/$base): exit $gh_status ${err//$'\n'/ }"
    print unknown
    return 0
  fi

  # An open PR means the work is still in flight; it outranks an older closed
  # one on the same head. A merged or closed PR only counts if it holds HEAD.
  if jq -e 'any(.[]; .state == "OPEN")' <<<"$prs" >/dev/null 2>&1; then
    print pending
  elif jq -e --arg head "$head" \
         'any(.[]; (.state == "MERGED" or .state == "CLOSED") and any(.commits[]; .oid == $head))' \
         <<<"$prs" >/dev/null 2>&1; then
    log "not pending: $branch is $ahead commit(s) ahead of origin/$base by SHA, but its PR is $(jq -r '[.[].state] | unique | join("/")' <<<"$prs") and contains HEAD (${head[1,9]})"
    print landed
  else
    print pending
  fi
}

# --------------------------------------------------------------------------
# Items a previous run already dropped
# --------------------------------------------------------------------------
# The orchestrator is told to read an item's comments before re-judging it,
# but the dump never contains them (`thomctl issue view` does not return
# comments). So it re-judged the same two items every morning, reached the
# same verdict, and posted the same explanation again: one new comment per
# item per day.
#
# The fix lives here, outside the agents: the ledger records, for every item a
# run touched with comments only, the item's `updated` timestamp as read back
# right after the run's own last write. While the tracker still reports that
# exact value, nobody has touched the item since — no human comment, no edit —
# and it is held out of eligible.txt. Any change moves `updated`, and the item
# is a candidate again. Exact string equality, not a date comparison: no
# timezone parsing, no clock skew between this machine and the tracker.
#
# Ledger lines: <KEY> TAB <updated as the tracker reported it> TAB <date parked>

# Removes parked, unchanged items from <eligible> in place and lists them in
# <parked_out>. <updated> holds "<KEY> TAB <updated>" for this run's dump.
# An item whose current `updated` could not be read stays eligible: a missed
# read must cost one duplicate comment at worst, never hide an item for good.
park_filter() {
  local eligible="$1" updated="$2" ledger="$3" parked_out="$4"
  local key upd on
  local -A now was since
  local -a keep

  : >"$parked_out"
  [[ -s "$ledger" ]] || return 0

  if [[ -r "$updated" ]]; then
    while IFS=$'\t' read -r key upd; do
      [[ -n "$key" ]] && now[$key]="$upd"
    done <"$updated"
  fi
  while IFS=$'\t' read -r key upd on; do
    [[ -n "$key" ]] || continue
    was[$key]="$upd"
    since[$key]="$on"
  done <"$ledger"

  while read -r key; do
    [[ -n "$key" ]] || continue
    if [[ -z "${was[$key]:-}" ]]; then
      keep+=("$key")
    elif [[ -z "${now[$key]:-}" ]]; then
      log "WARN: $key was dropped on ${since[$key]}, but its last update could not be read — re-evaluating it rather than hiding it"
      keep+=("$key")
    elif [[ "${now[$key]}" == "${was[$key]}" ]]; then
      log "parked: $key — dropped on ${since[$key]}, unchanged on the tracker since"
      print -r -- "$key" >>"$parked_out"
    else
      log "unparked: $key changed on the tracker after it was dropped on ${since[$key]} (${was[$key]} -> ${now[$key]})"
      keep+=("$key")
    fi
  done <"$eligible"

  # `print -l` with no arguments still prints a newline, which `wc -l` would
  # count as one eligible item.
  if (( ${#keep} )); then
    print -rl -- "${keep[@]}" >"$eligible"
  else
    : >"$eligible"
  fi
}

# Merges this run's "<KEY> TAB <updated>" lines into the ledger, replacing any
# older entry for the same key, stamped with <date>.
park_record() {
  local run_parked="$1" ledger="$2" date="$3"
  [[ -s "$run_parked" ]] || return 0
  local tmp="$ledger.tmp.$$"
  [[ -e "$ledger" ]] || : >"$ledger"
  awk -F'\t' -v OFS='\t' -v date="$date" '
    NR == FNR { if ($1 != "") fresh[$1] = $2; next }
    !($1 in fresh)
    END { for (k in fresh) print k, fresh[k], date }
  ' "$run_parked" "$ledger" >"$tmp" && mv "$tmp" "$ledger"
  log "parked for the next runs: $(cut -f1 "$run_parked" | tr '\n' ' ')"
}
