#!/bin/zsh -l
# papercuts-daily.sh — one unattended pass over the paper-cut backlog.
#
# An orchestrator model picks a few genuinely small tickets, delegates each to
# a worker agent in its own git worktree, and leaves reviewable pull requests.
# The agents run sandboxed; this script is the unsandboxed broker around them:
#
#   before  — dumps the tracker (the agents cannot authenticate, by design)
#   during  — hands down a GitHub token so push and `gh` work inside the sandbox
#   after   — replays the tracker actions the agents queued, validating each
#
# Everything project-specific comes from config/config.json. See
# docs/HOW-IT-WORKS.md for why it is shaped this way.
#
# Modes:
#   (none)         full run: agents work, push, open PRs, tracker is updated
#   --dry          rehearsal: agents do the real work but CANNOT publish — the
#                  GitHub token is withheld, so push and `gh` fail by
#                  construction rather than by good behaviour — and tracker
#                  actions are only logged
#   --replay-only  skip dump and agents; only execute the queued actions of an
#                  existing run dir (the newest one, or PAPERCUTS_RUN_DIR);
#                  actions that already succeeded are not repeated
#
# Shebang is `zsh -l` on purpose: launchd starts jobs with a bare environment,
# so the login profile is what puts node/pnpm, the tracker CLIs and gh on PATH.

set -uo pipefail

MODE="${1:-full}"

HARNESS_DIR="${0:A:h:h}"
CONFIG="${PAPERCUTS_CONFIG:-$HARNESS_DIR/config/config.json}"

# PAPERCUTS_DRY_JIRA only silences the tracker broker. On a full run that would
# be a trap: the agents would still push branches and open real PRs while the
# name suggests nothing happens. Only --dry, which also withholds the token,
# may set it alongside an agent run.
if [[ "${PAPERCUTS_DRY_JIRA:-0}" == "1" && "$MODE" == "full" ]]; then
  print -r -- "PAPERCUTS_DRY_JIRA only suppresses tracker writes — the agents would still push and open PRs. Use --dry for a rehearsal, or --replay-only to test the broker." >&2
  exit 2
fi

# A rehearsal must not write to the tracker from its very first step: the dump
# assigns unassigned items, and it runs before the token handling further down.
[[ "$MODE" == "--dry" ]] && export PAPERCUTS_DRY_JIRA=1

[[ -f "$CONFIG" ]] || { print -r -- "no config at $CONFIG — copy config/config.example.json and edit it (or run the activate-papercuts skill)" >&2; exit 1; }

command -v jq >/dev/null 2>&1 || { print -r -- "jq is required" >&2; exit 1; }

# --------------------------------------------------------------------------
# Config
# --------------------------------------------------------------------------
cfg() { jq -r "$1 // empty" "$CONFIG"; }
cfg_arr() { jq -r "$1 // [] | .[]" "$CONFIG"; }
expand() { print -r -- "${1/#\~/$HOME}"; }

PROJECT_NAME="$(cfg '.project.name')"
CHECKOUT="$(expand "$(cfg '.project.checkout')")"
MAX_ITEMS="$(cfg '.run.max_items')"
ORCH_MODEL="$(cfg '.run.orchestrator_model')"
WORKER_MODEL="$(cfg '.run.worker_model')"
TURBO_CONCURRENCY="$(cfg '.run.turbo_concurrency')"
TRACKER_KIND="$(cfg '.tracker.kind')"
WORKSPACE_ROOT="$(expand "$(cfg '.sandbox.workspace_root')")"

TRACKER="$HARNESS_DIR/trackers/${TRACKER_KIND}.sh"
[[ -f "$TRACKER" ]] || { print -r -- "unknown tracker kind '$TRACKER_KIND' (no $TRACKER)" >&2; exit 1; }

STATE_DIR="${PAPERCUTS_STATE_DIR:-$HARNESS_DIR/.state}"
LOG_DIR="$STATE_DIR/logs"
mkdir -p "$LOG_DIR"
TODAY="$(date +%Y-%m-%d)"
# In a multi-repo run (bin/papercuts-all.sh sets PAPERCUTS_MULTI) each project
# gets its own log, so one repository's day can be read without the others'.
LOG="$LOG_DIR/papercuts-$TODAY${PAPERCUTS_MULTI:+-$PROJECT_NAME}.log"
# One directory per run, not per day. The queue, report, blocked.txt, prompt and
# ref snapshots all live here and are written assuming nobody else has touched
# them; on 2026-11-11 two runs shared a per-day directory and the second replay
# re-posted the first one's comment on EXP-1843. A re-run must start empty.
# --replay-only has no run of its own: it targets the newest existing one.
RUN_STAMP="$(date +%Y-%m-%dT%H%M%S)"
if [[ -n "${PAPERCUTS_RUN_DIR:-}" ]]; then
  RUN_DIR="$PAPERCUTS_RUN_DIR"
elif [[ "$MODE" == "--replay-only" ]]; then
  RUN_DIR="$(setopt NULL_GLOB; print -r -- "$STATE_DIR"/runs/*(/On[1]))"
  [[ -n "$RUN_DIR" ]] || { print -r -- "no run directory under $STATE_DIR/runs to replay" >&2; exit 1; }
else
  RUN_DIR="$STATE_DIR/runs/$RUN_STAMP"
fi
LOCK="$STATE_DIR/.lock"

log() { print -r -- "[$(date +%H:%M:%S)] $*" >>"$LOG"; }

source "$HARNESS_DIR/bin/papercuts-lib.sh"

# Items a previous run dropped and nobody has touched since. See park_filter in
# bin/papercuts-lib.sh for why this exists and how an item gets out of it.
PARKED_FILE="$STATE_DIR/parked.tsv"

# A run that fails at 06:00 and says nothing is indistinguishable from a run
# that never happened — which is how three days of blocked work went unnoticed.
# Every run ends with a notification, success or not.
#
# A banner is gone in seconds, so the notification is also appended to a plain
# file (notify.journal): one place to look at, on any OS, that still says what
# happened hours later. A missing file for today means the job never ran.
notify() {
  local title="$1" body="$2"
  # Multi-repo: every outcome goes into the run's summary, which papercuts-all.sh
  # turns into one notification; a project's quiet day adds no banner of its
  # own, and every other banner says which repository it is about.
  if [[ -n "${PAPERCUTS_MULTI:-}" ]]; then
    [[ -n "${PAPERCUTS_SUMMARY:-}" ]] && print -r -- "$PROJECT_NAME: ${title#Paper cuts: } — $body" >>"$PAPERCUTS_SUMMARY"
    [[ "$title" == "Paper cuts: nothing to do" ]] && return 0
    title="${title/#Paper cuts:/Paper cuts · $PROJECT_NAME:}"
  fi
  [[ "$(cfg '.notify.enabled')" == "true" ]] || return 0
  local journal="$(cfg '.notify.journal')"
  if [[ -n "$journal" ]]; then
    journal="$(expand "${journal//\{date\}/$TODAY}")"
    mkdir -p "${journal:h}" \
      && print -r -- "- $(date +%H:%M) **$title** — $body (log: \`$LOG\`)" >>"$journal" \
      || log "could not write the notification journal $journal"
  fi
  local custom="$(cfg '.notify.command')"
  if [[ -n "$custom" ]]; then
    PC_TITLE="$title" PC_BODY="$body" sh -c "$custom" >>"$LOG" 2>&1
  elif [[ "$(uname)" == "Darwin" ]]; then
    # osascript needs its own quotes escaped, and a stray one silently drops
    # the whole notification.
    local t="${title//\"/\\\"}" b="${body//\"/\\\"}"
    osascript -e "display notification \"$b\" with title \"$t\"" >>"$LOG" 2>&1
  elif command -v notify-send >/dev/null; then
    notify-send "$title" "$body" >>"$LOG" 2>&1
  fi
}

# A banner is transient. If it fires while the Mac is locked, while Focus is
# on, or while nobody is looking, nothing is left behind and the next day's
# identical failure looks like the first one. That is exactly how the tracker
# token expired on 2026-08-24 and went unnoticed for 27 consecutive aborts.
# The streak file is the durable half: the count survives on disk until a run
# gets through, and it goes into the notification text so a repeat cannot read
# like a one-off.
STREAK_FILE="$STATE_DIR/consecutive-aborts${PAPERCUTS_MULTI:+.$PROJECT_NAME}"

# The file holds "<count> <first-failure date>". The date has to be carried
# inside it: the file's own mtime is rewritten by every abort, so it would
# always read as today and the streak would lose the one fact that matters —
# how long this has been broken.
#
# bump_streak sets STREAK_N and STREAK_FIRST. It is shared by abort and by a
# run the environment blocked, which the streak counts the same way: both will
# repeat every day until someone fixes the cause.
bump_streak() {
  STREAK_N=0 STREAK_FIRST="$TODAY"
  if [[ -r "$STREAK_FILE" ]]; then
    read -r STREAK_N STREAK_FIRST <"$STREAK_FILE"
    [[ -n "$STREAK_FIRST" ]] || STREAK_FIRST="$TODAY"
  fi
  (( STREAK_N = STREAK_N + 1 ))
  print -r -- "$STREAK_N $STREAK_FIRST" >"$STREAK_FILE"
}

abort() {
  local body="$1"
  bump_streak
  log "ABORT: $body"
  if (( STREAK_N > 1 )); then
    log "       $STREAK_N run consecutivi falliti, il primo il $STREAK_FIRST"
    notify "Paper cuts: $STREAK_N run falliti di fila (dal $STREAK_FIRST)" "$body"
  else
    notify "Paper cuts: run aborted" "$body"
  fi
  exit 1
}

# One run at a time: a previous run still chewing through worktrees must not be
# joined by a second one.
if ! mkdir "$LOCK" 2>/dev/null; then
  log "SKIP: a previous run still holds $LOCK"
  exit 0
fi
trap 'rmdir "$LOCK" 2>/dev/null' EXIT INT TERM

log "=== run start (mode=$MODE, project=$PROJECT_NAME, tracker=$TRACKER_KIND) ==="

# Belt and braces on PATH. install.sh freezes the installing shell's PATH into
# the plist, but a job started another way (or a profile that moved) can still
# arrive without the directories that hold the toolchain: `zsh -l` skips .zshrc
# when non-interactive, which is where version-manager shims usually live.
for extra in "$HOME/bin" "$HOME/.local/bin" /opt/homebrew/bin /usr/local/bin; do
  [[ -d "$extra" && ":$PATH:" != *":$extra:"* ]] && PATH="$extra:$PATH"
done
# Version-manager shims go in front of everything, Homebrew included. A login
# shell puts /opt/homebrew/bin first, so a Homebrew node one patch ahead of the
# version the repository pins wins silently — and a patch can ship a new ICU,
# which changes date formatting and fails tests that pass in CI. Shims resolve
# the version from the checkout the command runs in, worktrees included.
for shims in "$HOME/.local/share/mise/shims" "$HOME/.asdf/shims"; do
  [[ -d "$shims" ]] && path=("$shims" ${path:#$shims})
done
export PATH

# Credentials a human has to renew: notify and wait for the login before any
# work starts. In a multi-repo pass papercuts-all.sh has already done this once
# for every project.
if [[ -z "${PAPERCUTS_MULTI:-}" && "$MODE" != "--replay-only" ]]; then
  zsh "$HARNESS_DIR/bin/preflight.sh" --wait --config "$CONFIG" --log "$LOG" \
    || abort "credentials still expired after the preflight wait (see preflight in $LOG)"
fi

# The tracker CLI is required too, but only the adapter knows its name.
required=(claude git gh jq)
case "$TRACKER_KIND" in
  jira)   required+=(thomctl acli); tracker_auth_check="acli jira auth status" ;;
  # Through the adapter, so the check runs where and how the adapter runs
  # the CLI (never with a .env from the current directory).
  linear) required+=(linear);       tracker_auth_check="zsh $HARNESS_DIR/trackers/linear.sh auth-check" ;;
  *)      tracker_auth_check="" ;;
esac
for bin in $required; do
  if ! command -v "$bin" >/dev/null 2>&1; then
    log "       PATH was: $PATH"
    log "       If this ran from launchd, reinstall with bin/install.sh from an interactive shell that can see $bin."
    abort "$bin not found on PATH"
  fi
done

cd "$CHECKOUT" || abort "checkout not found: $CHECKOUT"

# Config the tracker adapter reads from the environment.
export PC_CHECKOUT="$CHECKOUT"
tracker_cwd="$(cfg '.tracker.cwd')"
export PC_TRACKER_CWD="${tracker_cwd:+$(expand "$tracker_cwd")}"
export PC_TRACKER_PARENT="$(cfg '.tracker.scope.parent')"
export PC_TRACKER_LABEL="$(cfg '.tracker.scope.label')"
# Linear scopes by team as well as by label or parent; other trackers ignore it.
export PC_TRACKER_TEAM="$(cfg '.tracker.scope.team')"
# Linear only: the CLI version the adapter accepts (unset: a warning).
export PC_LINEAR_VERSION="$(cfg '.tracker.linear_version')"
export PC_TRACKER_USER="$(cfg '.tracker.owner.tracker_user')"
export PC_TRACKER_EMAIL="$(cfg '.tracker.owner.tracker_email')"
# Needed only by `ask`: a mention is addressed by account id, not by name.
export PC_TRACKER_ACCOUNT_ID="$(cfg '.tracker.owner.tracker_account_id')"
export PC_EXCLUDE_LABELS="$(cfg_arr '.tracker.exclude_labels' | tr '\n' ' ')"
# The same list as a JSON array, for trackers whose labels can contain spaces.
export PC_EXCLUDE_LABELS_JSON="$(jq -c '.tracker.exclude_labels // []' "$CONFIG")"
# The only two statuses the broker may move an item to. `in_progress_status` is
# the older single-status spelling, still honoured so an existing config works.
export PC_STATUS_IN_PROGRESS="$(cfg '.tracker.statuses.in_progress // .tracker.in_progress_status')"
export PC_STATUS_IN_REVIEW="$(cfg '.tracker.statuses.in_review')"
# The broker verifies a review transition against a real pull request, so it
# needs to know which repository the URL is allowed to point at.
export PC_REPO="$(cfg '.project.repo')"

agent_status=0
if [[ "$MODE" == "--replay-only" ]]; then
  log "replay-only: skipping the tracker dump and the agent run, brokering $RUN_DIR"
  [[ -f "$RUN_DIR/eligible.txt" ]] || abort "no eligible.txt in $RUN_DIR"
else

# Pin core.hooksPath to an absolute path, every run, from out here where we are
# allowed to write .git/config.
#
# Worktrees share the main checkout's config, and hook installers rewrite that
# key to a RELATIVE path on every install — which then resolves against each
# worktree, where the hook directory does not exist. Git skips missing hooks
# *silently*, so the result is pushes that run no checks and look successful.
# An absolute value makes every worktree inherit the hooks that do exist; the
# agents install with the installer disabled so they cannot undo it.
hooks_path="$(cfg '.verify.hooks_path')"
if [[ -n "$hooks_path" ]]; then
  hooks_path="$(expand "${hooks_path//\{checkout\}/$CHECKOUT}")"
  if [[ -d "$hooks_path" ]]; then
    current="$(git config --get core.hooksPath 2>/dev/null)"
    if [[ "$current" != "$hooks_path" ]]; then
      git config core.hooksPath "$hooks_path" \
        && log "pinned core.hooksPath: '$current' -> '$hooks_path'" \
        || log "WARN: could not pin core.hooksPath (hooks may not run in worktrees)"
    fi
  else
    log "WARN: verify.hooks_path does not exist ($hooks_path) — hooks will not run in fresh worktrees"
  fi
fi

git fetch origin --prune >>"$LOG" 2>&1 || log "WARN: git fetch failed, continuing"

mkdir -p "$RUN_DIR/issues" "$RUN_DIR/jira-actions" "$RUN_DIR/slices" "$RUN_DIR/comments" "$RUN_DIR/pr-bodies"

# `gh pr create --label` fails outright when the label does not exist, losing
# an otherwise finished PR at the last step. Create them here, from outside the
# sandbox, rather than making the agents handle it.
repo="$(cfg '.project.repo')"
# One label per line, compared by exact name: a label may contain spaces, and
# word-splitting it once created "100" and "Papercuts" for "100 Papercuts".
existing_labels="$(gh label list -R "$repo" --limit 500 --json name -q '.[].name' 2>>"$LOG")" \
  || log "WARN: could not list labels on $repo — trying to create the configured ones anyway"
# A rehearsal writes nothing to GitHub, labels included: it opens no PR to need one.
[[ "$MODE" == "--dry" ]] || cfg_arr '.pull_request.labels' | while IFS= read -r label; do
  [[ -n "$label" ]] || continue
  if ! grep -qxF -- "$label" <<<"$existing_labels"; then
    gh label create "$label" -R "$repo" --color D4C5F9 \
      --description "Opened by the unattended paper-cut run" >>"$LOG" 2>&1 \
      && log "created missing label: $label" \
      || log "WARN: could not create label '$label' — PRs asking for it will fail"
  fi
done

# Snapshot of remote branches, to tell afterwards what this run actually
# published rather than trusting the report's own account of itself.
git ls-remote --heads origin 2>/dev/null | awk '{print $2}' | sort >"$RUN_DIR/refs-before.txt"

# --------------------------------------------------------------------------
# Before the run: dump the tracker
# --------------------------------------------------------------------------
# The agents are sandboxed and the tracker CLIs authenticate from the keyring,
# which the sandbox blocks. So everything they need to READ is dumped here;
# everything they want to WRITE goes through the broker at the bottom.
# An adapter may say why it failed: 4 = the login was rejected, 5 = the
# tracker was unreachable or rate limited. Anything else keeps the old hint.
zsh "$TRACKER" dump "$RUN_DIR" >>"$LOG" 2>&1
dump_rc=$?
case "$dump_rc" in
  0) ;;
  4) abort "tracker dump failed — the tracker rejected the login${tracker_auth_check:+ ('$tracker_auth_check')}" ;;
  5) abort "tracker dump failed — the tracker was unreachable or rate limited the request; nothing to renew, try again later (details in $LOG)" ;;
  *) abort "tracker dump failed — is the CLI still authenticated?${tracker_auth_check:+ ('$tracker_auth_check')}" ;;
esac

# Before anything reads eligible.txt: it is both the agents' whole world and
# the broker's authorisation list, so an item held out here can be neither
# re-judged nor commented on again.
park_filter "$RUN_DIR/eligible.txt" "$RUN_DIR/updated.tsv" "$PARKED_FILE" "$RUN_DIR/parked-skipped.txt"
parked_count=$(wc -l <"$RUN_DIR/parked-skipped.txt" | tr -d ' ')

# Multi-repo: the scope holds items for every repository of the run, so keep
# only the ones whose code lives here. See bin/route.sh.
if [[ -n "${PAPERCUTS_ROUTES:-}" ]]; then
  if zsh "$HARNESS_DIR/bin/route.sh" "$RUN_DIR" "$PAPERCUTS_ROUTES" "$PROJECT_NAME" "${PAPERCUTS_DEFAULT_PROJECT:-$PROJECT_NAME}" >>"$LOG" 2>&1; then
    log "routed here: $(cut -f1 "$RUN_DIR/routing.tsv" | tr '\n' ' ')— elsewhere: $(cut -f1,2 "$RUN_DIR/routed-away.tsv" | tr '\t\n' ': ')"
  else
    abort "routing failed — see $RUN_DIR/route.err"
  fi
fi

eligible_count=$(wc -l <"$RUN_DIR/eligible.txt" | tr -d ' ')
log "eligible candidates: $eligible_count ($(tr '\n' ' ' <"$RUN_DIR/eligible.txt")), parked: $parked_count"
if [[ "$eligible_count" -eq 0 ]]; then
  log "nothing eligible today — not starting the agent"
  if (( parked_count > 0 )); then
    notify "Paper cuts: nothing to do" "No new eligible item. $parked_count already dropped and unchanged since: $(tr '\n' ' ' <"$RUN_DIR/parked-skipped.txt")"
  else
    notify "Paper cuts: nothing to do" "No eligible item in the backlog today."
  fi
  # A run that got this far did not abort. With parking, this early exit is the
  # ordinary quiet day, so it has to close an abort streak like the bottom does.
  rm -f "$STREAK_FILE"
  exit 0
fi

# --------------------------------------------------------------------------
# Materialise the prompt and the sandbox settings for this run
# --------------------------------------------------------------------------
"$HARNESS_DIR/bin/render.sh" "$CONFIG" "$RUN_DIR" >>"$LOG" 2>&1 || abort "could not render prompt/settings"

export TURBO_CONCURRENCY="${TURBO_CONCURRENCY:-2}"

# gh and git read their credentials from the macOS keyring, which the sandbox
# blocks by design. This script is NOT sandboxed, so it reads the token once
# and hands it down: gh picks up GH_TOKEN, git gets a credential helper via
# GIT_CONFIG_* (no global git config is touched).
if [[ "$MODE" == "--dry" ]]; then
  # The rehearsal withholds the token on purpose: without it nothing inside the
  # sandbox can reach GitHub with write rights, so "do not push" is enforced by
  # the absence of credentials instead of by the agents' obedience.
  export PAPERCUTS_NO_PUBLISH=1
  export PAPERCUTS_DRY_JIRA=1
  log "dry run: no GitHub token exported, tracker actions will only be logged"
else
  GH_TOKEN="$(gh auth token 2>/dev/null)"
  if [[ -z "$GH_TOKEN" ]]; then
    abort "no GitHub token — is the login keyring unlocked?"
  fi
  export GH_TOKEN
  export GIT_CONFIG_COUNT=1
  export GIT_CONFIG_KEY_0=credential.helper
  export GIT_CONFIG_VALUE_0='!f() { test "$1" = get && printf "username=x-access-token\npassword=%s\n" "$GH_TOKEN"; }; f'
fi

# Private package registries with short-lived tokens (a cloud artifact
# registry, say) are logged into here, outside the sandbox, which can neither
# read cloud credentials nor write the user .npmrc. The token is refreshed in
# the background until the agents are done, since a run can outlive it. A
# failed login aborts: an install that 401s inside a worktree would otherwise
# surface only as one more failed item.
REGISTRY_LOGIN="$(cfg '.verify.registry_login')"
# Not needed on days the base branch installs from the local package store
# (see registry_login_skippable in bin/papercuts-lib.sh).
if [[ -n "$REGISTRY_LOGIN" ]] \
   && registry_login_skippable "$CONFIG" "$(<"$RUN_DIR/install-cmd")" "$CHECKOUT" "$HARNESS_DIR"; then
  REGISTRY_LOGIN=""
fi
if [[ -n "$REGISTRY_LOGIN" ]]; then
  registry_login() { ( cd "$CHECKOUT" && eval "$REGISTRY_LOGIN" ) >>"$LOG" 2>&1; }
  registry_login_preflight "$CONFIG" "$LOG" "$HARNESS_DIR" \
    || abort "credentials still expired after the preflight wait, which the registry login needs (see preflight in $LOG)"
  registry_login || abort "registry login failed — are the cloud credentials still valid? (verify.registry_login)"
  refresh_minutes="$(cfg '.verify.registry_login_refresh_minutes')"
  refresh_minutes="${refresh_minutes:-45}"
  ( while sleep $(( refresh_minutes * 60 )); do
      registry_login || log "registry token refresh failed"
    done ) &
  REFRESHER_PID=$!
  trap 'kill "$REFRESHER_PID" 2>/dev/null; rmdir "$LOCK" 2>/dev/null' EXIT INT TERM
  log "registry login ok; refreshing every ${refresh_minutes} min"
fi

# Worktrees are created here, outside the sandbox. Since Claude Code 2.1.328 the
# sandbox keeps the repository's .git/worktrees read-only, except for the
# worktrees the session was started with (--add-dir). A worker that runs
# `git worktree add` itself fails halfway, as on 2026-11-19 with EXP-1739, and
# even a worktree that exists cannot take a commit unless it was handed over at
# start. So every eligible key gets its worktree now, detached at the base, and
# is passed to the session; the worker only creates its branch inside it.
BASE_BRANCH="$(cfg '.project.base_branch')"
wt_pattern="$(expand "$(cfg '.project.worktree_pattern')")"
wt_pattern="${wt_pattern//\{project\}/$PROJECT_NAME}"
typeset -a WT_ADD_DIRS PRECREATED
while IFS= read -r key; do
  [[ -n "$key" ]] || continue
  wt="${wt_pattern//\{key\}/$key}"
  if [[ ! -e "$wt" ]]; then
    if git -C "$CHECKOUT" worktree add -q --detach "$wt" "origin/$BASE_BRANCH" >>"$LOG" 2>&1; then
      PRECREATED+=("$wt")
      log "worktree ready: $wt (detached at origin/$BASE_BRANCH)"
    else
      log "WARN: could not create worktree $wt — $key cannot be worked on this run"
      continue
    fi
  fi
  # The pin above lives in the shared .git/config, and anything else working
  # in the same repository while the run is going can rewrite it: on
  # 2026-11-23 a hook installer run by another session, between the pin and
  # the workers, put the relative path back, and every worker stopped at the
  # hook probe. A per-worktree value outranks the shared one, so the pin is
  # repeated in each worktree the run hands out, where nothing else writes.
  if [[ -n "${hooks_path:-}" && -d "$hooks_path" ]]; then
    if [[ "$(git -C "$CHECKOUT" config --get --bool extensions.worktreeConfig 2>/dev/null)" == "true" ]]; then
      git -C "$wt" config --worktree core.hooksPath "$hooks_path" \
        || log "WARN: could not pin core.hooksPath in $wt"
    fi
  fi
  WT_ADD_DIRS+=(--add-dir "$wt")
done <"$RUN_DIR/eligible.txt"

export PAPERCUTS_RUN_DIR="$RUN_DIR"
export PAPERCUTS_WORKER_MODEL="$WORKER_MODEL"
export PAPERCUTS_MAX_ITEMS="$MAX_ITEMS"

# Containment, not trust: the rendered settings turn the sandbox on with
# failIfUnavailable, confine writes to the workspace root and forbid escaping
# via dangerouslyDisableSandbox. acceptEdits + additionalDirectories keeps the
# file tools inside the workspace too — no bypassPermissions anywhere.
# Advisor agents for the review gate, when render.sh wrote their definitions.
AGENT_ARGS=()
[[ -s "$RUN_DIR/agents.json" ]] && AGENT_ARGS=(--agents "$RUN_DIR/agents.json")

claude -p "$(<"$RUN_DIR/prompt.md")" \
  --model "$ORCH_MODEL" \
  "${AGENT_ARGS[@]}" \
  --settings "$RUN_DIR/sandbox-settings.json" \
  --permission-mode acceptEdits \
  --add-dir "$WORKSPACE_ROOT" \
  "${WT_ADD_DIRS[@]}" \
  >>"$LOG" 2>&1
agent_status=$?
log "agent run finished (exit $agent_status)"
[[ -n "${REFRESHER_PID:-}" ]] && kill "$REFRESHER_PID" 2>/dev/null

# The sandbox cannot remove a worktree either, so the ones created above and
# left unused go here: no local changes and no commit beyond the base. Anything
# else — a branch with commits, uncommitted work — is the worker's and stays.
for wt in "${PRECREATED[@]}"; do
  [[ -d "$wt" ]] || continue
  [[ -z "$(git -C "$wt" status --porcelain 2>/dev/null)" ]] || continue
  [[ -z "$(git -C "$wt" rev-list "origin/$BASE_BRANCH..HEAD" 2>/dev/null)" ]] || continue
  wt_branch="$(git -C "$wt" branch --show-current 2>/dev/null)"
  if git -C "$CHECKOUT" worktree remove "$wt" >>"$LOG" 2>&1; then
    log "removed unused worktree $wt"
    if [[ -n "$wt_branch" ]] && ! git -C "$CHECKOUT" ls-remote --exit-code --heads origin "$wt_branch" >/dev/null 2>&1; then
      git -C "$CHECKOUT" branch -D "$wt_branch" >>"$LOG" 2>&1 && log "deleted empty branch $wt_branch"
    fi
  else
    log "WARN: could not remove unused worktree $wt"
  fi
done

fi  # end of the full-run block skipped by --replay-only

# --------------------------------------------------------------------------
# After the run: replay the queued tracker actions
# --------------------------------------------------------------------------
zsh "$TRACKER" replay "$RUN_DIR" >>"$LOG" 2>&1
log "tracker replay done — outcomes in $RUN_DIR/jira-actions.log"

# The adapter writes parked.tsv only for comments it actually posted, so a dry
# run, which posts nothing, parks nothing.
park_record "$RUN_DIR/parked.tsv" "$PARKED_FILE" "$TODAY"

# --------------------------------------------------------------------------
# Outcome: what got out, and what is stuck
# --------------------------------------------------------------------------
# Only branches this job would have created. The worktree glob below also
# matches the human's own worktrees, and the remote gets everyone's branches:
# counting all new remote heads reported "6 PR opened" on 2026-11-10 when the
# job had opened none of them.
branch_re="^$(cfg '.project.branch_pattern')"
branch_re="${branch_re//\{key\}/[A-Z]+-[0-9]+}"
branch_re="${branch_re//\{slug\}/.+}"

published=0
if [[ -f "$RUN_DIR/refs-before.txt" ]]; then
  git ls-remote --heads origin 2>/dev/null | awk '{print $2}' | sort >"$RUN_DIR/refs-after.txt"
  published=$(comm -13 "$RUN_DIR/refs-before.txt" "$RUN_DIR/refs-after.txt" \
    | sed 's#^refs/heads/##' | grep -cE "$branch_re")
fi

# Worktrees holding commits that never reached the remote. This is the state the
# job sat in for three days without telling anyone: work done, nothing shipped.
typeset -a pending unknown
# Oldest commit still waiting to be pushed. "2 branches to publish" reads the
# same on day one and on day four, so the age goes into the notification.
pending_since=""
wt_glob="$(expand "$(cfg '.project.worktree_pattern')")"
wt_glob="${wt_glob//\{project\}/$PROJECT_NAME}"
wt_glob="${wt_glob//\{key\}/*}"
setopt NULL_GLOB
# branch_re (above) again: reporting the human's own unpushed work as "the job
# has something to publish" would make the notification untrustworthy — the
# one thing it cannot afford to be.

for d in ${~wt_glob}; do
  [[ -e "$d/.git" ]] || continue
  branch="$(git -C "$d" branch --show-current 2>/dev/null)" || continue
  [[ -n "$branch" ]] || continue
  [[ "$branch" =~ $branch_re ]] || continue
  case "$(branch_publication_state "$d" "$branch" "$PC_REPO" "$(cfg '.project.base_branch')")" in
    pending)
      pending+=("$branch")
      committed="$(git -C "$d" log -1 --format=%cs 2>/dev/null)"
      [[ -n "$committed" && ( -z "$pending_since" || "$committed" < "$pending_since" ) ]] \
        && pending_since="$committed"
      ;;
    unknown) unknown+=("$branch") ;;
  esac
done

summary="published: $published, pending: ${#pending}, unknown: ${#unknown}"
[[ ${#pending} -gt 0 ]] && log "UNPUBLISHED WORK: ${pending[*]}"
[[ ${#unknown} -gt 0 ]] && log "UNVERIFIED (GitHub unreachable, may or may not be merged): ${unknown[*]}"
log "outcome — $summary"

# An unverified branch is named in every notification that can carry it, and
# gets one of its own when nothing else is wrong: otherwise a GitHub outage
# would end the day as "nothing to do", which is the lie this block exists to
# prevent.
unverified_note=""
[[ ${#unknown} -gt 0 ]] && unverified_note=" Could not check with GitHub: ${unknown[*]}."

# The agent writes blocked.txt when the run environment, not the ticket, stopped
# a worker (permission denied, sandbox refusal, expired login). Without it, a
# run that never got to write code ended the day as "nothing to do — Run OK",
# as it did on 2026-11-04 when pnpm install was refused.
blocked_file="$RUN_DIR/blocked.txt"
blocked=""
[[ -s "$blocked_file" ]] && blocked="$(tr '\n' ' ' <"$blocked_file")"
if [[ -n "$blocked" ]]; then
  bump_streak
  log "BLOCKED: $blocked"
  (( STREAK_N > 1 )) && log "         $STREAK_N run consecutivi falliti, il primo il $STREAK_FIRST"
fi

if [[ $agent_status -ne 0 ]]; then
  notify "Paper cuts: run failed" "exit $agent_status. See $LOG.$unverified_note"
elif [[ -n "$blocked" && "$published" -eq 0 ]]; then
  notify "Paper cuts: blocked by the environment ($STREAK_N run di fila, dal $STREAK_FIRST)" \
         "$blocked See $RUN_DIR/report.md.$unverified_note"
elif [[ ${#pending} -gt 0 ]]; then
  notify "Paper cuts: ${#pending} branch(es) to publish, waiting since ${pending_since:-$TODAY}" \
         "${pending[*]} — committed but not pushed. $published PR opened.$unverified_note"
elif [[ ${#unknown} -gt 0 ]]; then
  notify "Paper cuts: ${#unknown} branch(es) not verified" \
         "GitHub could not be asked whether ${unknown[*]} landed. $published PR opened. See $LOG"
elif [[ "$published" -gt 0 ]]; then
  notify "Paper cuts: $published PR opened" "All work published. Nothing pending."
else
  notify "Paper cuts: nothing to do" "No eligible quick win today. Run OK."
fi

# Reaching the bottom means the broker did its job, whatever the agent's exit
# code: the streak counts aborts and blocked runs, not empty days.
[[ -z "$blocked" ]] && rm -f "$STREAK_FILE"

log "=== run end (exit $agent_status) ==="
exit $agent_status
