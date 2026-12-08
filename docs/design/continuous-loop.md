# Design: a continuous, low-impact loop

Status: proposal. Replaces the once-a-day batch (`bin/papercuts-all.sh` at a
fixed hour) with a loop that works one item at a time whenever the machine is
idle, carries each item from "triaged" to "merged and closed", and reports
every morning.

Builds on two open changes, which land first: the review gate (#1) and the
login-age preflight (#2).

## Why change

The daily batch has three problems that showed up in practice:

1. **Blocked items stay blocked forever.** When the run needs a decision it
   posts questions and adds the `hitl` label. Unblocking needs a human to
   remove the label, and in some tracker setups the label field is not even
   visible in the UI. Twenty items sat behind labels nobody could see.
2. **One window a day.** If the login expired or the sandbox refused a tool at
   that hour, the day is lost, and the item is "parked" until it changes.
3. **The run stops at "PR open".** Merging, closing the item and checking the
   result are left to a human, so the report cannot say what actually shipped.

## The loop

```text
loop forever
  wait until the machine is idle (see "Low impact")
  preflight: credentials valid, main's CI green  -> otherwise sleep, report once
  pick the next item (priority order) whose state says it is due
  advance that item by exactly one stage
  persist its state
```

One stage per iteration, one item at a time. A crash or a reboot loses at most
the stage in progress; the next iteration resumes from the saved state.

### Item stages

```text
new ──triage──┬── workable ─> implement ─> verify ─> guard ─> review ─> pr-open ─> CI
              │                                                 │                   │
              │                                  blocking, after│fix round ─┐       ├── merge-ready
              │                                                           ▼       │     │ shadow: log only
              ├── needs-answer (questions posted)               needs-human       │     └── merged ──> closed
              │        │ a human replies                       (stop, report) <───┘ red CI
              │        └──────────────> new
              ├── not-a-papercut (comment, stop)
              └── obsolete (comment with evidence, stop)
```

Every check that can stop an item runs **before** anything leaves the
machine: nothing is pushed and no PR exists until verify, guard and review
have all passed. A PR is therefore always something a human could merge.

- **triage** — `claude -p` with a read-only prompt: read the item, its
  comments and the code, and return JSON: `workable` (with a two-sentence
  definition of done), `ask` (1–5 questions, each one carrying the finding that
  prompted it), `not-a-papercut` or `obsolete` (with evidence). No writes.
- **needs-answer** — the runner posts the questions and adds its own label.
  **The runner, not a human, removes that label**: at each pass it reads the
  comments, and a comment newer than its question comment that is not its own
  (its comments carry a fixed marker line) counts as an answer and sends the
  item back to triage, answer included. A human never has to touch a label.
- **implement** — one worker (`claude -p`) in its own worktree, test first.
- **verify** — run by the runner, not by the model (see "Proof").
- **guard** — deterministic policy check on the diff (see "Hard limits").
- **review** — the review gate from #1, on the local diff against the base
  branch, before any push:
  - the code-review skill (repository standards, and the item as the spec);
  - the advisors in parallel (`review.advisors`), each a separate agent with
    a fresh context and one lens: principal engineer (regressions, untested
    behaviour, drift from the item), security (attack surface the diff adds),
    reliability (deployability, rollback, observability).
  Blocking findings go back to the worker once (`max_fix_rounds`), and the
  runner re-runs verify and guard on the fixed diff before reviewing again.
  Still blocking after that: `needs-human`, nothing pushed. Non-blocking
  findings are written into the PR body under its risk section, never as
  comments.
- **pr-open** — push with hooks on, open a ready-for-review PR.
- **merge-ready → merged → closed** — see "Merging".

## Hard limits

The orchestrator is told the rules, but the rules are **enforced by the
runner on the diff**, after the worker and again before the push, because a
prompt is a request and a check is a guarantee. Any hit sends the item to
`needs-human` with the reason, and no PR is opened:

| Never automated | How the runner detects it |
|---|---|
| Configuration changes | paths matching `config.guard.deny_paths` (defaults: `**/*.config.*`, `.github/**`, `**/.env*`, `Dockerfile*`, infra dirs, agent instruction files) |
| Architecture decisions | any file under the ADR directory (`docs/adr/**` by default) |
| Migrations | migration directories and schema files (`**/migrations/**`, `*.sql`, schema definitions) |
| Dependency changes | `package.json` dependency blocks, lockfiles |
| Generated contracts | generated API types and documents, unless regenerated by the repo's own check and unchanged after it |
| Large changes | more than `max_files` files, `max_lines` changed lines, or more than one package |

Each project in `config/projects.json` can add to the deny list, never remove
from it (same rule as the sandbox lists today).

## Proof that the problem is solved

The worker must leave evidence the runner can re-check, not a claim:

- **A test that was red and is now green.** The worker records the test file
  and the command. The runner re-runs it on the fix (green), then on the base
  with only the test file applied (must be red). A test that passes without the
  fix proves nothing and blocks the item.
- **Frontend:** component and story interaction tests in a real browser
  (the repo's existing browser test runner), scoped to the touched files. When
  the item is visual, the repo's visual-reference check runs on the touched
  stories only, and any changed reference goes to a human: the loop never
  regenerates references. Full end-to-end suites are not run per item — they
  cost minutes of a busy machine and test a deployed environment, not the
  branch; they stay a separate, post-merge smoke.
- **Backend (later, per repository):** an item is workable only if the
  repository declares a `verify.backend_script` that exercises the change
  against local, disposable dependencies (containers or emulators), never a
  shared or deployed environment. No script, no backend work.
- The full repository checks run in the pre-push hook as today.

## Merging

`config.merge.mode`: `off` | `shadow` | `on`.

A PR is merge-ready when **all** of these hold, each checked by the runner:

- not a draft, branch up to date with the base;
- every required CI check green on the head commit;
- the base branch's own CI green (never merge onto a red main);
- the review gate returned no blocking findings after the last fix round;
- the guard passed on the final diff, and the red→green proof re-ran;
- the project is in `merge.projects` (initially: frontend only).

In `shadow` the runner writes "would merge, because …" to the item's state and
the report, and leaves the PR to a human. After two weeks the shadow decisions
are compared with what humans actually did; `on` is switched by hand. In `on`
it squash-merges, waits for the base branch CI, transitions the item to done
and records the merge commit. A red base CI after a merge stops all merging
and is the first line of the next report.

## Low impact

- **Idle only:** on AC power, and no keyboard or mouse input for at least 5
  minutes (`ioreg` HIDIdleTime). Checked before every stage.
- **The human comes back mid-stage:** the stage finishes, at background
  priority, and no new stage starts. Suspending processes would make test
  timeouts fire on resume.
- **Background priority** for everything the loop starts (`taskpolicy -b`):
  macOS throttles CPU and disk for it as soon as anything else needs them.
- **One item, one worker, one test run at a time.** Daily caps on items
  started and on model turns per stage (`--max-turns`).
- launchd keeps the loop alive (`KeepAlive`), so a crash restarts it.

## Credentials

A loop that runs unattended cannot stop every morning for a browser login.
Two separate problems hide behind "credentials keep expiring":

1. **Where secrets live.** Today they sit in each tool's own store (the
   macOS keychain, `~/.config/gcloud`, `gh`'s config). Nothing lists them,
   nothing checks them, and none of it moves to another machine.
2. **What kind of credential each one is.** An interactive login (browser
   OAuth with a short session) expires by design, whatever stores it. A store
   fixes problem 1 only; problem 2 needs non-interactive credentials.

### One vault, behind one interface

The runner never calls a secret store directly. It calls
`bin/secret.sh get <name>`, and `config.secrets.backend` decides what answers:

| Backend | What it is | Runs on | Trade-off |
|---|---|---|---|
| `sops` (first) | one encrypted file (`secrets.enc.yaml`) | anything with two static binaries | no server; the age key file is the master secret, protected by disk encryption and `0600` |
| `openbao` (target) | OpenBao server, the open-source fork of HashiCorp Vault | a server you run | audit log, per-secret policies, leases; one more service to keep alive |
| `env` | plain environment variables | anything | for CI and tests only |

**SOPS** ("Secrets OPerationS") encrypts the values of a YAML or JSON file
and leaves the keys readable, so the file can be diffed and backed up;
**age** is the small encryption tool that holds the key. `sops edit` opens
the decrypted file in an editor and re-encrypts it on save.

The plan is `sops` now and `openbao` once the loop moves to a server: same
secret names, same `bin/secret.sh get` calls, one config line changes.
Moving the `sops` setup to a Linux machine means copying the encrypted file
and the age key, nothing else. A new backend is one more case in
`bin/secret.sh`, like a new tracker adapter.

Secrets are handed to a stage as environment variables for that one process,
never written to the run directory, never passed to the model's sandbox
beyond what the stage needs (the worker gets the forge token for push, not
the tracker credentials).

### Which credential, per service

| Service | Used for | Credential to store | Expires |
|---|---|---|---|
| Model (Claude Code) | every `claude -p` | long-lived token from `claude setup-token` (`CLAUDE_CODE_OAUTH_TOKEN`) | about a year |
| Forge (GitHub) | push, PRs, checks, merge | fine-grained token limited to the configured repositories (contents, pull requests, checks) | per org policy, at most a year |
| Tracker (Jira today) | read items, comment, labels, transitions | API token of the owner's account | at most a year |
| Cloud package registry | `pnpm install` of private packages | none in the vault: see below | — |
| Chat (Slack) | not used by the loop | — | — |

Every entry carries its expiry date in the vault. The preflight from #2 reads
those dates: thirty days before one expires, the morning report says so;
on the day, the loop stops and the report's first line says which secret to
renew and how. A secret is renewed by editing the vault (`sops edit`), never by
pasting it into a chat or a prompt.

### The private package registry, without a service account

The cloud login (application default credentials) is needed only to download
private packages, and the organisation's session policy expires it about
daily. A service account is not an option. The loop avoids needing the login
instead of storing it:

- An item can never change dependencies (see "Hard limits"), so a worktree
  only ever needs packages that are already in the base branch's lockfile.
- Worktrees install with `pnpm install --offline`, from the machine's shared
  package store, which never contacts the registry.
- The store is filled whenever the login is valid: by the owner's own work
  during the day, and by the preflight, which runs `pnpm fetch` on the base
  branch while the login is still fresh.
- Only when the base branch adds a private package the store does not have
  does an offline install fail. Then the item waits, and the report asks for
  the login once, naming the package. This happens when dependencies change,
  not every day.
- Correction (2026-12-03, found while implementing it): with
  `minimumReleaseAge` set, pnpm checks the lockfile against the registry's
  publish dates even with `--offline`, and caches the result per lockfile
  content. So the first install after *any* lockfile change on the base
  branch needs the registry, private packages included. The store-warming
  step above has to cover that check too (an online install of the base
  branch's lockfile, not only `pnpm fetch`, which is still to be verified).

To verify in step 1 of the rollout: that the pre-push hook and the repository
checks also run without registry access once the store is warm.

## Morning report

At a fixed hour, from the item states (verified live against the tracker and
the forge, not from the loop's memory):

1. **Merged and closed** since the last report — PR, item, merge commit.
2. **Would have merged** (shadow mode) — and why.
3. **Open PRs** waiting for a human, with the reason (review finding, visual
   change, guard hit).
4. **Needs your answer** — the open questions, verbatim, with links.
5. **Broken** — expired logins, red base CI, sandbox refusals, with the fix.

Written to the daily journal file that the owner's morning tooling already
reads (`notify.journal`), and announced with a desktop notification. No mail:
it would need one more credential, and the journal is already where the
morning starts. Other channels (a push notification service, a chat message)
are `notify.*` adapters that can be added later; none is needed now.

## Trackers

The tracker adapter (`trackers/*.sh`) grows from "list, comment, transition"
to also: comments since a given one, add and remove a label, and close. A
second backend (for example Linear) is a new adapter file with the same
functions; nothing above the adapter knows which tracker it talks to.

## Rollout

1. Item state store and the stage machine, driving today's prompts — the
   daily job keeps running alongside in `--dry`.
2. Triage and answer detection (auto-unblock).
3. Guard and red→green proof.
4. Morning report in the journal.
5. Idle-only launchd loop; retire the daily job.
6. Merge in `shadow`; after two weeks, decide on `on`.
7. Backend repositories, one by one, each with its verify script.

## Open questions

- What counts as an answer when the runner and the owner post from the same
  account: the marker line covers it, but only if the runner never omits it.
- How long an item may sit in `needs-human` before the report stops listing
  it every day.
- When to move from `sops` to `openbao`: with the move to a server, or
  earlier if a second machine needs the same secrets.
