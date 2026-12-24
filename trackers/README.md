# Tracker adapters

The harness never talks to an issue tracker directly. It shells out to one
adapter, chosen by `tracker.kind` in `config.json`. Swapping Jira for Trello,
GitHub Issues or anything else means writing one file here — nothing else in
the harness changes.

## Why an adapter and not a library call

The agents run **sandboxed** and cannot authenticate: CLIs like `acli` and `gh`
read their credentials from the macOS keyring, which the sandbox blocks by
design (see `docs/HOW-IT-WORKS.md`). So the adapter runs **outside** the
sandbox, in the runner, twice per run:

- **before** the agents start — dump everything they need to read into files;
- **after** they exit — replay the actions they queued, validating each one.

That is not a workaround, it is the security boundary: the agents can propose
tracker writes but never perform them, and the runner is the only thing holding
credentials.

## Contract

An adapter is an executable shell script sourced with `TRACKER_CMD` set to one
of the verbs below. It must implement exactly these:

### `dump <run_dir>`

Write, into `<run_dir>`:

| File | Content |
|---|---|
| `candidates.json` | array of `{key, summary, status, assignee, labels, url}` |
| `eligible.txt` | one key per line — the **only** keys the agents may act on |
| `issues/<KEY>.json` | full item: description **and** comments |
| `updated.tsv` | optional: `<KEY> TAB <last-updated>` per eligible key, the tracker's value verbatim |

Eligibility is the adapter's job: drop anything closed, assigned to somebody
other than `tracker.owner.tracker_user`, or carrying a label in
`tracker.exclude_labels`. Whatever lands in `eligible.txt` is what `replay`
will accept later — the two must agree, because that file is the authorisation
list.

Exit non-zero if the tracker cannot be reached. The runner aborts rather than
starting agents with a stale or empty view.

### `replay <run_dir>`

Read every `<run_dir>/jira-actions/*.jsonl` (one file per item, one JSON object
per line) and execute the actions. **Validate before executing** — the queue is
written by agents and is untrusted input:

- reject any `key` not in `eligible.txt`;
- reject any `body_file` outside `<run_dir>`;
- reject any status other than the two in `tracker.statuses`;
- for `tracker.statuses.in_review`, additionally require a `pr` field matching
  `https://github.com/<project.repo>/pull/<digits>` **exactly** (anchored at
  both ends — a glob lets `pull/1/../../x` through, and the code host will
  cheerfully resolve it back to PR 1) and confirm with the code host that the
  pull request exists;
- assign only to `tracker.owner`;
- reject unknown verbs;
- be repeatable: record every action confirmed on the tracker (hash of the
  queued line plus its body file) in `<run_dir>/jira-actions.applied` and skip
  it on a later replay of the same directory. Failed or rejected actions are not
  recorded, so `--replay-only` can retry them without repeating the ones that
  landed.

Log every outcome — accepted and rejected — to `<run_dir>/jira-actions.log`.
Honour `PAPERCUTS_DRY_JIRA=1` by logging what would run instead of running it.

Optionally write `<run_dir>/parked.tsv`: `<KEY> TAB <last-updated>` for every
key that received a comment that was really posted and no `assign` or
`transition`, with the last-updated value read back **after** all of this
replay's writes. Together with `updated.tsv` from `dump`, it lets the runner
hold back items a previous run already dropped until they change (see the
README). An adapter that writes neither file simply never parks anything.

**Confirm every write by reading the item back.** Do not report success from a
CLI's exit code: `thomctl` and `acli` both print `✗ Failure: …` and exit `0`, so
a status trusted blindly logs `OK transition` for a transition that never
happened. Read the status back and compare it to the target; read the assignee
back; compare the comment count before and after. This is the same defect class
as an uninstalled git hook — it looks exactly like success.

### Action verbs

```json
{"action":"comment","key":"ABC-1","body_file":"<abs path inside run dir>"}
{"action":"assign","key":"ABC-1"}
{"action":"transition","key":"ABC-1","status":"In Progress"}
{"action":"transition","key":"ABC-1","status":"In Review","pr":"https://github.com/my-org/my-app/pull/42"}
{"action":"create-slice","title":"...","body_file":"<abs path>","mode":"afk|hitl","relates_to":"ABC-1"}
{"action":"ask","key":"ABC-1","questions":["Which tables are in scope?","Should the header stick to the page or to the table?"]}
```

`create-slice` is how an agent says "this is too big, here are the pieces". The
adapter creates each piece under the configured scope and links it back.

`ask` is how an agent says "a human has to decide this first". The adapter
posts the questions as one comment that mentions the owner and, when it is
someone else, the reporter, then adds the first `exclude_labels` entry (the
`hitl` label) so later runs skip the item until a human removes it. Mentions
need the owner's account id: `tracker.owner.tracker_account_id` in Jira. Linear
needs no id: a mention is the member's profile URL, which the adapter looks up
by `tracker.owner.tracker_email` in the team's member list.

## Status

| Adapter | State |
|---|---|
| `jira.sh` | working — Jira via `thomctl` (PRD/sub-issue verbs) and `acli` (assign/transition) |
| `linear.sh` | working — Linear via the `linear` CLI (schpet/linear-cli 4.x); tested against a stub, see below |
| `trello.sh` | skeleton — verbs stubbed, mapping notes inside |
| `github-issues.sh` | skeleton — verbs stubbed, mapping notes inside |

The two skeletons exist to keep the seam honest: if the contract only ever had
one implementation, it would quietly grow Jira-shaped assumptions.

### Linear

Set `tracker.kind` to `"linear"` and `tracker.scope.team` to the team key
(`ABC`). The scope is that team plus `scope.label`, `scope.parent` (its
sub-issues), or both; team and labels match without case, as in Linear. The
owner is `tracker.owner.tracker_email`, looked up in the team's member list
and compared by user id from there; `tracker_user` and `tracker_account_id`
are not used. Status names are the team's workflow state names, verbatim
(`linear team states <TEAM>` lists them; a double space in a name matters).

- The CLI never runs in the checkout: it loads `.env` and `.linear.toml` from
  its working directory, and a `.env` there can point it, API key included,
  at another host. It runs from an empty directory under
  `~/.local/state/papercuts/`, with `.env` loading off and an environment
  rebuilt from scratch; `gh` likewise, keeping only its own token. The
  adapter refuses to start if a `.env`, `.linear.toml`, `linear.toml` or
  `.git` or `.jj` could configure the CLI there. `linear.sh auth-check` checks the
  login the same way: use it in the preflight check and nowhere call
  `linear` directly.
- The CLI version is pinned: set `tracker.linear_version` to the exact
  `linear --version`, and run `brew pin linear` so Homebrew does not upgrade
  it behind your back. Any other version stops the adapter; unset only warns.
- Every failed CLI call is logged as one `ERROR system=… verb=… key=… exit=…
  category=… stderr=…` line, using the exit codes `linear --help` documents
  (4 login rejected, 5 unreachable or rate limited, …), and FAIL/REJECT lines
  quote it. `dump` exits 4 or 5 in those two cases, so the runner's hint names
  the real cause.
- Eligible: an open state type (triage, backlog, unstarted, started — so
  completed, canceled and duplicate are out), unassigned or the owner's, none
  of `exclude_labels` (passed as `PC_EXCLUDE_LABELS_JSON`, since a Linear
  label can contain spaces). As in `jira.sh`, the dump assigns the unassigned
  ones to the owner, after a fresh read confirms nobody took them meanwhile.
  It aborts if the CLI's JSON lacks a state type, team key or assignee id.
- `updated.tsv` and `parked.tsv` hold an item's last activity: the later of
  `updatedAt` and its newest comment, because a comment does not change
  `updatedAt` in Linear and a human reply must unpark the item.
- Agent-written text (comments, `ask` questions, slice titles and bodies) is
  posted without the Linear profile links and `<user id=…>` tags in it: in
  Linear Markdown either one notifies the person. A link counts when, once
  percent-escapes and HTML entities are decoded, its host is `linear.app` and
  a path segment is exactly `profiles`; an issue whose slug contains
  "profiles", or code such as `<User[]>`, is left alone. What was stripped is
  logged. The only mentions are the ones `ask` adds itself.
- `create-slice` needs `relates_to`. With `scope.parent` the slice is a
  sub-issue of that parent, related to `relates_to`; with a label scope only,
  a sub-issue of `relates_to`. It carries `scope.label`; mode `hitl`, the
  default, also gets the first `exclude_labels` entry. The CLI prints no key,
  so creation is confirmed by the parent's new child.
- A comment is confirmed by finding its text among the new comments, not by a
  count. Every write is preceded by a read: if the item cannot be read,
  nothing is written. When the write reported success but its read-back
  fails, the action is `UNKNOWN`: recorded in `jira-actions.unknown` and
  held from automatic retry until a human has checked the item and deleted
  the line. A failed assign or transition stays a retryable FAIL; a
  comment, `ask` or slice is not safe to repeat, so when its read-back fails
  it is `UNKNOWN` even if the write itself reported an error.
- `ask` adds the label with `--add-label`, never `--label`, which replaces the
  whole set.
- `tests/linear-adapter.sh` covers the contract against `linear` and `gh`
  stubs, with one mutant per guard.
