# kitterm control plane

This file holds the section `AGENTS.md` carried until 2026-11-10 (goal `lean-context`), moved here unchanged. A round that changes this surface updates this file.

## Control plane (`docs/goals/`)

- The repository is the control plane for agent work on it. `docs/goals/` holds the
  small package from "Building autonomous goal loops that deliver" (jx0.ca). Two files
  belong to the project: `LOOP.md` (procedure, authority tiers, budget, stop rules,
  round record shape) and `facts.md` (what a later round must not rediscover). Each
  goal is one folder, `docs/goals/<slug>/`: `goal.md` (objective, exclusions,
  completion condition), `plan.md` (the floor and the capability order), `STATE.md`,
  `corpus/` (approved requests), `rounds/` (one record per round). A goal's status is
  the `- Status:` line of its `STATE.md` (`active`, `waiting`, `stopped`, `done`); a
  goal never moves and there is no done folder
- Two files, two scopes. `facts.md` holds repository facts by topic, one dated bullet
  per fact with its source; only a repository fact goes there, and a goal-local finding
  stays in its round record; the human prunes it at every direction check. `STATE.md`
  is short: the `- Status:`, `- Round: N of M`, `- Rounds total:`, `- Last floor:`, and
  `- Updated:` lines, then `## Queue`, `## Failures`, `## Proposals waiting on the
  human`, `## Done`, and `## Next action`, and nothing else; narrative goes to
  `rounds/`. The card parses the status, round, and next-action lines, so their shape
  is an interface (`KnowledgeSummary`)
- Read `LOOP.md`, `facts.md`, and the goal's `goal.md` and `STATE.md` before you start a
  task here. Append a fact you had to measure to `facts.md`. Respect the authority tiers
  in `LOOP.md`: `goal.md`, `corpus/`, and an existing check are frozen inside a round;
  `plan.md`, `LOOP.md`, and `docs/adr/` take a proposal in the round record, not an edit
- The daemon reads this package for the fleet view and never writes it. The foreman
  (`docs/foreman.md`) runs `kitterm round open`, which opens each goal's draft pull
  request on `goal/<slug>` (a chore's on `chore/<slug>`) before its crew starts, and
  `kitterm round close`, which writes `rounds/NNN.md` and the round's `STATE.md`
  lines; the foreman fills the record, appends to `facts.md`, and commits and pushes
  the package on the goal's branch after every round; the crew pushes to that
  branch and never to `main`, and the human merges each pull request
  (`LOOP.md`, "The pull request")
- `examples/goals/` holds the generic templates: `LOOP.md` and `facts.md` for the
  project, and `examples/goals/goal/` for one goal folder. `kitterm project init <path>`
  writes the two project files into a project's knowledge directory and registers the
  project; `kitterm project init --refresh <path>` rewrites `LOOP.md` alone from the
  template when the file is byte for byte one of the template's shipped versions
  (`GoalsTemplates.loopHistory`, the SHA-256 of each; a change to the template appends
  the old hash, and `GoalsTemplatesTests` pins the current one) and refuses a file edited
  by hand, a current file, and a symlink, with nothing written; `kitterm project init
  --refresh --check <path>` writes nothing and prints `<path>: current|behind|edited`
  instead (`GoalsTemplates.loopState`, the one comparison both share, so the two can
  never disagree), exiting 0 for all three and 1 for a missing `LOOP.md`, a symlink, or
  a root that is not a directory; `--check` needs `--refresh`; `kitterm goal new <path> <slug>` writes `docs/goals/<slug>/` from the goal
  template with the slug in `STATE.md` and refuses an existing folder; `kitterm goal
  list <path>` prints each goal folder's slug and status; `kitterm goal cost <path>
  [<slug>] [--json]` prints the ledger (`GoalLedger.swift`): per goal and per round,
  dollars, tokens, the cache-read share of input, wall-clock, the API time beside it
  (`totalAPIDuration`, a dash when the round's bill came from a `Cost:` line rather
  than a transcript — that line carries no API time — or predates the bill; the
  goal's total sums only the rounds that have one, because `totalDuration` counts
  the time a session was open, not the time it worked, and a round left open
  overnight otherwise reads as hours of work), tests added (the first
  `N new` of the record's `## Floor`), files changed (`git diff --name-only
  <base>..<result>` from the record's `Base:` and `Result:` shas, a hex word of 7 to 40
  characters, the one with a digit preferred when a line holds both; a dash when a line
  names none or git fails, and then one footer line per such round that says which line
  or what git said, `git diff --name-only X..Y exited 128: fatal: …` (`FilesChanged`,
  `filesChangedReason` in `--json`), because a dash with no reason hid a parser that
  read a digitless sha as no sha, round 2 of `green-ci-again`), the decision and the PR
  a standalone `- Result:` bullet names, else the one riding `Result:` on the
  `- Base:` line (the bullet wins when a record carries both, the same rule
  `KnowledgeSummary.roundRecord` reads the PR by, `record-parsers-agree`), with
  totals per goal and a footer for the rounds that
  predate the bill. For every session a record's
  `Sessions:` line names, the archive's transcript (`agentTranscript`, under
  `KITTERM_STATE_DIR`) wins when `TranscriptBill` reads a bill from it, else the
  record's `Cost:` line at the same position is parsed; `--json` prints one object per
  round with the transcript's field names unrounded and `null` where a line-sourced
  round cannot know a number. `GoalsTemplates.swift` embeds
  both sets and `GoalsTemplatesTests` pins the two equal, so edit the file under
  `examples/goals/` and paste it into the constant. `GoalsLayoutDocsTests` greps
  `AGENTS.md`, `docs/foreman.md`, `docs/architecture.md`, `examples/`, and the embedded
  strings for a path of the old flat layout (a goal file or `rounds/` directly under
  `docs/goals/`, or a `done/` folder) and fails on any
- `kitterm archive cost <id> [--line | --json]` (`ArchiveCommand.swift`) reads an
  archived session's bill with no daemon: it opens the archive's join under
  `~/.kitterm/archive` (`KITTERM_STATE_DIR` moves it) and reads the transcript with
  the same readers `GoalLedger` uses, so the two never disagree on a number.
  `--line` (the default) prints the round record's `- Cost:` line in `LOOP.md`'s
  shape, or `- Cost: none recorded (<reason>)` when the transcript holds no bill;
  `--json` prints the bill as `GET /api/archives/<id>/cost` answers it. The line
  still prints on stdout either way; the exit code is 0 for a bill or a transcript
  with no bill, and 1, with the id and the path on stderr, for an id that is not a
  UUID, a missing archive, a missing transcript join, or a transcript that does not
  open. `kitterm round close` archives the round's sessions and writes, with this
  reader, one `- Cost:` line per session the round record's `Sessions:` line names,
  in that order, under the record's header
- `kitterm foreman start <scope> [--agent agy|gemini|claude] [--port <n>] [--json]`
  (`ForemanStart.swift`) opens one pane for a foreman with one
  `POST /api/sessions`: the cwd is the scope as a real path, the name is
  `foreman`, and the labels are `crew:foreman` and `scope:<real path>`. The
  first input starts the agent on the `foreman-loop` skill: `agy` (the
  default) with `agy --prompt-interactive "Run the foreman-loop skill"`,
  `gemini` with `gemini --prompt-interactive "Run the foreman-loop skill"`,
  and `claude` with `claude "/foreman-loop"`. The `agy` and `gemini` lines
  come from the `--help` text of each agent and are not measured live. The
  pane gets no `KITTERM_ROUND_GUARD` and no crew settings file: those bound a
  crew. The command prints `session`, `scope`, `url` and `agent`, one line
  each, or one object with `--json`.
  The command then reads the pane's screen each 0.25 s for 10 s at most
  (`StartLook.standard`), with `ScreenStateReport.read`, the read of the
  `screen_state` tool. It sends the pane no input and has no flag that
  skips the agent's trust question. The pane is open in each of the three
  results, so the exit code is 0:
  - `trust-dialog`: the agent asks whether it can trust the folder, and does
    not load the skill before the person answers. The command prints
    `state    the agent waits for your answer to its trust question about
    this folder; answer it in the pane at <url>`, on one line;
  - `working`, `waiting-on-own-job` or `permission-dialog`, or a prompt
    state on two reads in a row: the agent runs. The command returns at
    once and prints no fifth line. One prompt state is not enough, because
    a trust question that is half drawn can read as a prompt;
  - no such state in the time, or reads that fail: the command prints
    `state    not known: the pane showed no known agent screen in 10 s;
    look at the pane at <url>`, on one line. This line is no verdict on
    the agent: the agent can be slow, absent from `PATH`, or on a screen
    that `ScreenState` has no rule for.

  With `--json` the object gets one more field, `state`, with the value
  `trust-question`, `running` or `unknown`.
  It refuses, prints `foreman start: <reason>` and `nothing changed`, and
  exits 1 in these cases:
  - a live session that `ForemanCommand.isForeman` accepts claims the scope,
    a directory above it or a directory under it
    (`ForemanCommand.claimedScope`, the two tests of `catch-up`). The reason
    names that session and its scope. The caller's own pane counts. A
    foreman in another scope is no conflict;
  - the scope is not a directory, or its real path is no valid label value
    (`SessionLabels.isValidValue`: 1 to 256 characters of `a-z`, `A-Z`,
    `0-9` and `. _ - : /`, so no space);
  - the daemon does not answer, or runs with no `--agent-control`.

  `ForemanStartTests` proves each case with a scratch daemon in process, and
  `ForemanStartScreenTests` proves the three results of the look.
- `ForemanCommand.isForeman` reads a session's labels: `crew:foreman` is a
  foreman. `crew:foreman-<anything>`, the label of a pane from before
  `foreman start`, is a foreman only when the session is no crew: it has no
  `goal:` label, no `pr:` label, and its `task:` label is not the same slug.
  A chore's crew carries `crew:<slug>`, `pr:<N>` and `task:<slug>`, or the
  item of `--task`, so the crew of the chore `foreman-event-driven` is no
  foreman. `kitterm round open` refuses the slug `foreman`, because
  `crew:foreman` always reads as a foreman.
- `kitterm foreman catch-up [--scope <path>] [--json]` (`ForemanCommand.swift`)
  prints what a new foreman reads first, for the scope directory (`--scope`,
  else the cwd, as a real path) and nothing outside it: the predecessor (the
  newest live or archived session that `isForeman` accepts, whose `scope:` label, else
  whose cwd, is the scope or under it; every live one is listed, the caller's
  own `KITTERM_SESSION_ID` left out) with its note and the last assistant text
  of its transcript (`TranscriptLastMessage`, one 256 KiB tail read, a
  `continued-in` record followed), the goals not done of each project whose
  root is under the scope, the live sessions with a `goal:` label, and the
  worktrees under each project's `.claude/worktrees/`. It reads the archives,
  `projects.json` and the goal folders with no daemon, asks `GET /api/sessions`
  for the live rows, says so in one line when the daemon does not answer, and
  writes nothing
- `kitterm foreman watch --session <id> [--session <id> ...] [--since <seq>]
  [--epoch <id>] [--heartbeat <seconds>] [--timeout <seconds>] [--port <n>]
  [--quiet-working] [--json]` (`ForemanCommand.swift`) blocks on `GET /api/events` (the same
  `MCPTools.Call`/`MCPHTTPClient` path `catch-up` uses: no `curl`, no new
  route) and exits the moment an event whose `session` is one of
  `--session` is a `note`, an `agent.status` of any kind, an
  `approval.pending`, a `command.failed`, or a `session.exited`/`removed`,
  printing it; a non-matching event advances the cursor silently. With
  `--quiet-working`, an `agent.status` whose status is `working` does not
  match, because no rule of the foreman acts on it. A crew that ends its
  turn with a background job of its own still running sends `completed`
  as any ended turn does, and the printed line adds `ownJobs=N`
  (`docs/http-api.md`, `POST /api/hooks`). The watch exits on that event
  as on every `completed`; the count is information and changes no rule.
  The idle notice after such a turn sends no `needs-input`. It also
  exits on a heartbeat (no match within `--heartbeat`, default 1200s) or on
  a daemon epoch change or a pruned cursor, printing that marker instead,
  and always prints the `next`/`epoch` cursor to resume from with no gap.
  With no `--since` it bootstraps at the current head with one no-wait
  poll, so nothing already posted is replayed. `--port` overrides the port
  file, like `mcp`'s own override, for a scratch daemon. It exits non-zero
  when the daemon does not answer, so a caller re-checks rather than loops
  forever.
  It blocks for the run and never daemonizes — it is the command a foreman
  runs in the background (`run_in_background`) and re-invokes itself on, not
  one that returns and keeps going
- `kitterm round open <root> <slug> --task <item> [--chore] [--title <text>]
  [--body <text>] [--knowledge <dir>] [--port <n>] [--json]`
  (`RoundCommand.swift`) does every step of a round before the crew's prompt,
  in this order:
  1. `daemon`: `GET /api/sessions`. A session that has not exited and
     carries `crew:<slug>` refuses the round, and nothing changes. The slug
     `foreman` is refused before this step.
  2. `base`: the base branch by `KnowledgeBase.baseBranch` (`origin/HEAD`,
     else `main`, else `master`), then a fetch of it.
  3. `branch`: `goal/<slug>` (`chore/<slug>` with `--chore`), from the local
     branch, else `origin/<branch>`, else `origin/<base>`.
  4. `worktree`: `<root>/.claude/worktrees/<slug>` on that branch.
  5. `goal`: the goal folder in the worktree holds `STATE.md` with the item
     under `## Queue`. The round is the highest `rounds/NNN.md` plus one. A
     chore has no folder and gets one empty opening commit.
  6. `pull request`: the open pull request of the branch (`gh pr list
     --head`). With none, the command writes `, round R.` on the queue line,
     commits the goal folder, pushes, and runs `gh pr create --draft`.
     `--title` defaults to `<slug>: <goal.md title>`, `--body` to a pointer
     at `goal.md`.
  7. `queue line`: the item's first line becomes `<head>, round R, PR #N.`;
     the command commits the goal folder and pushes, never with force.
  8. `spawn`: `POST /api/sessions` with the worktree as cwd, the name
     `<slug> round <R>` (the slug for a chore), and the labels `crew`,
     `goal`, `round`, `task` and `pr` (`crew`, `task` and `pr` for a chore).
     It types no input and starts no `claude`.

  It prints `session`, `worktree`, `branch`, `pr`, `round` and `base` (the
  worktree's `HEAD` after the last push), one per line; `--json` prints one
  object with the same keys plus `task`, `slug` and `chore`. Each step reuses
  what exists, so a second run after a failure continues: it does not create
  a branch, a worktree or a pull request twice. A failure prints
  `round open: <step> failed: <reason>` and what already exists, and exits 1.
  It never merges, force-pushes or marks a pull request ready. Every `git`
  and `gh` runs through one `Runner`, so `RoundOpenTests` uses a fake `gh`, a
  scratch repository with a bare remote, and a scratch daemon in process
- `kitterm round close <root> <slug> [--chore] [--commit] [--no-checks]
  [--decision done|failed|propose] [--round <n>] [--bill-timeout <s>] [--foreman-session <id>] [--knowledge <dir>]
  [--port <n>]` (`RoundCloseCommand.swift`, the text in `RoundRecord.swift`)
  does every step after the crew's `DONE` note that needs no judgment, in
  this order:
  1. `daemon`: `GET /api/sessions`.
  2. `worktree`: `<root>/.claude/worktrees/<slug>`, its branch, and the goal
     folder in it (`chores/` with `--chore`).
  3. `sessions`: the round is `--round`, else the `round:` label of the live
     sessions with `crew:<slug>`, else of the newest archive with it. The
     round's sessions are the live and the archived ones with
     `crew:<slug>`, `goal:<slug>` and `round:<R>` (`crew:<slug>` alone for a
     chore). A helper with `crew:helper` is not one of them.
  4. `archive`: `POST /api/sessions/<id>/archive` for each live one.
  5. `bills`: `ArchiveCommand.answer`, the reader of `kitterm archive cost`,
     for each session, again every 2 s until every bill reads or
     `--bill-timeout` (default 60 s) ends. A session still without a bill
     gets `- Cost: none recorded (<reason>)`.
  6. `record`: `rounds/NNN.md` in the shape of `LOOP.md`, "The round
     record", written once and never rewritten. The title is the `task:`
     label. `Started` is the first `timestamp` of the earliest session's
     Claude Code transcript, because a session row carries no creation
     time; `Ended` is the time of the run. `Sessions:` names each model in
     parentheses. `Base:` is the merge base with `origin/<base>` on round 1,
     else the `Result:` sha of the previous record; `Result:` is the
     worktree's `HEAD`, the branch and `PR #N` from the `pr:` label. One
     `- Cost:` line per session follows, then one `- Foreman:` line: the
     turns of the transcript of the session `KITTERM_SESSION_ID` names
     (`--foreman-session` overrides) stamped between `Started` and `Ended`,
     its subagents' too, priced by `ModelPricing`
     (`TranscriptEstimateCache.estimate(forTranscriptAt:from:to:)`), as
     `- Foreman: ~$D · Nk in (C% cached) · Nk out`, or
     `- Foreman: none recorded (<reason>)` with no session, no transcript or
     no turn. A model `ModelPricing` does not know adds
     ` · unpriced <model>`: its tokens count and its dollars do not. The six sections each hold the marker line
     `[foreman writes this]`; `Floor` holds two, `before:` and `after:`.
  7. `state`: `- Round: n` grows by the rounds `- Rounds total:` has not
     counted, `- Rounds total:` becomes R, `- Updated:` becomes the day, and
     `--decision` files the item: `done` (the default) moves it from
     `## Queue` to `## Done` as
     ``- `<item>`, round R, `<sha>`, PR #N. See `rounds/NNN.md`.``,
     `failed` moves the same line to `## Failures`, and `propose` leaves the
     item under `## Queue`. A later run, which finds the round counted,
     keeps the item where the first run filed it; a `--decision` that names
     another place refuses. `Status` and `Last floor` stay the foreman's.
  8. `checks`, with `--commit` only: it refuses while a marker line remains
     in the record, and, for a `done` round or a chore, while
     `gh pr checks <N> --json name,bucket` names a check that is not `pass`
     or `skipping`, or no check:
     `round close: checks failed: PR #N is not green on its head: test fail,
     linux-build pending; wait for green, or pass --no-checks for a
     repository with no CI`. A `failed` or `propose` round names the red
     check in one stderr line and commits. `--no-checks` skips the read.
  9. `commit`, with `--commit` only: one commit of the goal folder, with
     the message `<slug>: round <n> record`, and a push, never with force. The push starts a new CI run on the head.

  `--chore` writes `chores/<ISO date>-<slug>.md` in place of steps 6 and 7:
  the marker, the model, `PR #N` and the cost line. The command prints
  `file`, `round`, `decision`, `sessions` and `markers`, and `commit` after
  `--commit`.
  A second run reuses the archives, the record and the `STATE.md` edit. A
  failure prints `round close: <step> failed: <reason>` and what already
  exists, and exits 1. It never merges, never marks a pull request ready,
  and runs no floor. `RoundCloseTests` proves each field with a scratch
  repository, a scratch daemon in process and fixture transcripts.
- `examples/foreman/crew-policy.toml` (embedded as `ForemanSkills.crewPolicy`,
  for Gemini CLI `--policy`) and `examples/foreman/crew-settings.json`
  (embedded as `ForemanSkills.crewSettings`, for Claude Code `--settings`) are
  the static guardrail files of a crew session. `kitterm skills install` writes
  the skills and support files under `<dir>/foreman-loop/` (default
  `~/.gemini/config/skills` for Antigravity CLI; `--agent gemini` writes to
  `~/.gemini/skills`; `--agent claude` writes to `~/.claude/skills`), and
  prints one line per file: `wrote`, `updated`, or `unchanged`.
  `kitterm skills list` prints each skill's name and description.
  Each file under `examples/foreman/*.md` is the one source of a skill, embedded
  byte for byte. The markers `{{agy}}`, `{{gemini}}`, `{{claude}}` and `{{all}}`
  bound the text of one agent; a marker can name several agents
  (`{{agy,claude}}`), and the text after it, up to the next marker, goes only
  to them. `ForemanSkills.render` writes the variant of the `--agent`: `agy`
  when the flag is absent, with `--dir` too. A variant holds its own start
  command, guard and dialog text and names no model, and an unknown marker
  fails the install and `SkillVariantsTests`. `<id>` below is the foreman's
  own model, its `agentModel`, unless a reason names another; the skill's
  "The model" holds the rule. The `gemini` variant starts a crew with
  `KITTERM_ROUND_GUARD=1 gemini --model <id> --skip-trust --policy ~/.gemini/skills/foreman-loop/crew-policy.toml`,
  the `claude` variant with
  `claude --model '<id>' --settings ~/.claude/skills/foreman-loop/crew-settings.json`.
  The `claude` line quotes the id: zsh reads an ending such as `[1m]` as a
  glob and fails with `no matches found`.
  The `agy` variant
  starts each Antigravity CLI crew with
  `KITTERM_ROUND_GUARD=1 agy --model <id> --mode auto`, so no session of the
  foreman or the human enables the dynamic crew guard. Both static files and
  the dynamic guard refuse `gh pr merge`, `kitterm start`, `stop` and
  `restart`, and edits under `.github/workflows/`, `docs/goals/*/goal.md`, or
  `docs/goals/*/corpus/`. `CrewSettingsTests` pins the support files and their
  embedded copies.
- `kitterm skills check [--agent <agent>] [--dir <path>]` writes nothing and
  prints one line per installed file, `<state> <path>`:

  | State | Meaning |
  |---|---|
  | `current` | the bytes this binary writes for the agent |
  | `behind` | a text that kitterm wrote before: an older release, or the variant of another agent |
  | `edited` | any other bytes, a symlink, or a file that cannot be read; the line gives the reason in brackets |
  | `missing` | no file |

  With no flag it covers each of the three default directories that holds
  the `SKILL.md` of a kitterm skill, with the variant of that directory, and
  prints `no kitterm skill installed` when none does. With a flag it covers
  the five files of that one directory. `--dir` with no `--agent` takes the
  agent whose default directory it is. For any other directory, `check` and
  `update` refuse with exit 2 and ask for `--agent`: a guessed agent would
  read every file of another agent as `behind`, and `update` would rewrite
  them. `skills install` keeps its default, `agy`. `SkillHistory` holds the SHA-256 of
  every text by installed path: the 49 source files of v0.19.0 to v0.56.0,
  then each rendered variant and each support file. `SkillHistoryTests`
  fails when a current text is absent. In a checkout with the release tags
  it also reads every tag's `examples/foreman/` and fails when a released
  text is absent; without tags that test is skipped.
- `kitterm skills update [--agent <agent>] [--dir <path>]` covers the same
  files. It rewrites a `behind` file and prints `updated`. It leaves an
  `edited` file, and the line names the command that overwrites the edits:
  `kitterm skills install --agent <agent>`. It never writes through a
  symlink: a linked file, or a file in a linked skill directory, reads
  `edited`. A file that exists and cannot be read reads `edited` too, never
  `missing`, and `update` does not write it. It installs no missing skill. It writes a missing support file
  only beside a `SKILL.md` that is current after the run. A write that
  fails prints `failed <path>: <reason>`, and the run goes on with the next
  file and the next directory. The command then exits 1 with the count of
  failed writes.
- `kitterm upgrade` runs `<prefix>/bin/kitterm skills update` after the
  installer ends, because the binary that runs the upgrade holds the old
  text. The step runs with or without a daemon, and when the staged version
  already runs. It prints the lines except `unchanged` and
  `no kitterm skill installed`, so it stays quiet with nothing to update. A
  failure prints `skills not updated: <reason>` after the lines of the files
  that the run did handle, and the upgrade goes on (`SkillsUpgradeStep`).
  When the staged version already runs, the last line says
  `nothing changed` only if no skill file was written. v0.56.0 and older have no such step, so the first
  upgrade from one of them updates no skill.
- `kitterm round guard [--check]` (`RoundGuard.swift`) is the dynamic tool
  guard for what a static prefix rule cannot match. It reads hook JSON on stdin
  (not with `--check`) from Antigravity CLI (`PreToolUse` camelCase `toolCall`
  on `run_command`, `write_file`, and `edit_file`, returning stdout
  `{"decision":"deny","reason":...}` via `kitterm hooks relay` when
  `KITTERM_ROUND_GUARD=1`), Claude Code (`PreToolUse` on `Bash`), or Gemini CLI
  (`BeforeTool` on `run_shell_command`, `ShellTool`, `write_file`, and
  `replace`). It splits shell commands at `&&`, `||`, `;`, `|`, a newline and a
  parenthesis, follows `cd` and `git -C`, `--git-dir` and `--work-tree`, and
  reads past compound keywords, wrappers, substitutions, `sh -c`/`bash -c`/`zsh
  -c`/`eval`, and shell here-documents. It refuses force pushes, pushes to the
  base branch, dynamic push destinations, `gh pr merge`, `kitterm
  start|stop|restart`, and writes to `.github/workflows/`,
  `docs/goals/*/goal.md`, or `docs/goals/*/corpus/`. `--check` prints
  `kitterm round guard: ready`. `RoundGuardTests` proves each refusal.
- `design/` at the root holds every approved design: `foundation.md` (the
  tokens, marks, fonts and rules every page follows), `palette.md`,
  one `.pen` file per surface (`dashboard.pen`, `sessions.pen`) and
  `exports/` (a PNG per approved frame). A goal does not copy a design
  into its `corpus/`; its corpus names the commit of the frames the human
  approved. A crew draws only in the file Pen has open (`facts.md`)
- A chore's line lives in its own file, `docs/goals/chores/<ISO date>-<slug>.md`,
  one file per chore so two chore pull requests opened the same day merge in
  either order with no conflict; `CHORES.md` keeps the lines written before
  2026-09-30 as history and gains no new line
