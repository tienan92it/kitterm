# kitterm architecture

kitterm is a loopback terminal daemon. It serves an [xterm.js](https://xtermjs.org)
client over a local HTTP and WebSocket server, so a browser tab becomes a real shell
with a controlling TTY. The daemon is Swift and [SwiftNIO](https://github.com/apple/swift-nio).
No Node runs on the hot path.

This document describes the system for a contributor. It states the parts, the
session lifecycle, and the two data flows that carry most of the product value:
reconnect replay and program control. The source of truth for behaviour is
[`AGENTS.md`](../AGENTS.md); this document adds the shape.

## System overview

One process serves two kinds of client. A browser tab attaches over one WebSocket and
gets a shell. A program drives sessions over a read-mostly HTTP API. Both pass the same
access policy. Both reach the same `SessionRegistry`, which owns every `PtySession`.

![kitterm system architecture](diagrams/system-architecture.svg)

The design holds three properties.

- **One process, no terminal emulation.** The daemon never interprets screen state.
  The client owns the grid, the cursor, and every CSI or SGR sequence. The one bounded
  exception is `OscMarkScanner`. It matches OSC 133 and OSC 633 marks in the output
  stream, so an unwatched session still has a command index.
  A rendered screen exists for the foreman (`read_screen`), but the MCP bridge
  renders it in its own process from the raw tail the daemon serves. See ADR 0001
  (`adr/0001-read-screen-in-the-bridge.md`). `screen_state`, the same bridge, runs
  rules over that render and the session's `foregroundProgram` and answers one of
  eight states (`prompt-empty`, `working`, `trust-dialog`, and so on) with no
  further daemon call; it logs each answer to `~/.kitterm/screen-state.log`,
  which `kitterm screen-state stats` reads. With `kitterm screen-state capture
  on` it also keeps the rendered screen of each `unknown` answer under
  `~/.kitterm/screen-unknown/` (0600, 50 files and 2 MiB at most, local only),
  which `kitterm screen-state samples` lists and prints, so the missing rules
  can be written from real screens.
- **Durability by design.** Every output byte flows through a 4 MiB ring
  (`SessionLog`) with absolute stream offsets. A reconnect replays the exact bytes the
  client missed. State lives in `~/.kitterm/`, so a restart restores each pane.
- **Access by grade.** Loopback is trusted. `--lan` and reverse proxies require a
  token. A **full** token can do everything. A **watch** token can only observe.

### Components

| Component | File | Responsibility |
|---|---|---|
| `AccessPolicy` | `AccessPolicy.swift` | Validate Host and Origin; grade the token |
| WebSocket handler | `WebSocketSessionHandler.swift` | Attach a client; carry the binary protocol |
| `HTTPAPIHandler` | `HTTPAPIHandler.swift` | Serve the JSON and byte routes under `/api` |
| `SessionRegistry` | `SessionRegistry.swift` | Hold sessions; run linger and reap |
| `PtySession` | `PtySession.swift` | Own the shell master fd; batch output |
| `SessionLog` | `SessionLog.swift` | 4 MiB ring; absolute offsets; snapshot replay |
| `OscMarkScanner` | `OscMarkScanner.swift` | Index OSC 133/633 marks in the stream |
| `kitterm-spawn-helper` | `KittermSpawnHelper/main.c` | Give the shell a controlling TTY |
| `ScreenRenderer` | `KittermScreen/ScreenRenderer.swift` | Render a raw tail to a text grid, in the CLI only |

The spawn helper must sit beside the `kitterm` binary. A controlling TTY is required so
that `Ctrl+C` becomes `SIGINT`.

## Session lifecycle

A session lives from spawn to reap. The shell exit is a phase, not the end. This matters
for a program: a labelled session that a program made outlives its shell, so a crashed
orchestrator finds its work still reportable.

![kitterm session lifecycle](diagrams/session-lifecycle.svg)

The lifecycle holds four rules.

- **Detach, do not kill.** A dropped socket detaches the PTY. The shell keeps running.
  The client auto-reconnects with backoff and on focus, online, and visible events.
- **Two linger windows.** A browser session waits 300 seconds
  (`sessionDetachLingerSeconds`). A labelled session waits the linger window (3600
  seconds default, `orchestratedSessionLingerSeconds`, `--session-linger` to change).
- **The clock reaps an idle shell, not a working session.** At the end of its window a
  labelled session gets a fresh window when a program other than the shell holds the
  terminal, or when output arrived during the window (ADR 0002). A foreman never
  attaches, so this is what keeps a crew session alive while it works. A labelled
  shell at its prompt that printed nothing for a whole window is reaped. A browser
  session is reaped at its window whatever the shell is doing.
- **Exit is reportable.** A labelled session that loses its shell is kept with
  `exited: true` and `exitCode`. Its `/commands` and retained output still answer. An
  unlabelled session is reaped as soon as its shell exits.
- **Reap cleans up.** Reap deletes the session's retained logs and dropped files.

`DELETE /api/sessions/<id>` ends a session and its shell now. It is the counterpart to
the long detach window. It is destructive, so it needs `--agent-control` and a full
token.

## Data flow: reconnect and replay

A transient disconnect must lose no output. The client counts the bytes it received. On
reconnect, it names the offset, and the daemon replays exactly the gap.

![Reconnect and exact-gap replay](diagrams/reconnect-sequence.svg)

The flow has four parts.

1. **Live.** `PtySession` appends every output byte to the ring at an absolute offset.
   The daemon batches the bytes to the client (about 2 ms or 64 KB). The client counts
   what it receives. The ring leads the socket: `GET /api/sessions/<id>/output` reads
   the ring, so it can hold bytes no client has received yet, and the stream a client
   assembled equals the ring only once the session is quiet.
2. **Detached.** The socket drops. The WebSocket handler detaches the session but keeps
   reading the PTY. Output still appends to the ring. The ring rotates past 4 MiB. The
   read side never pauses.
3. **Reconnect.** The client reconnects with `?since=<offset>`. The handler sends an
   `S->C 8 logState` frame, then the exact gap bytes. When the offset is still in the
   ring, the resync bit is 0. When the offset rotated out, the daemon replays the full
   ring and sets the resync bit.
4. **Respawn.** The session the client names is gone: the daemon restarted, or the
   reaper ended the session. The handler spawns a new shell. The offset names the dead
   stream, so the handler ignores it. The handler replays the new shell from its first
   byte and sets the resync bit (`WebSocketSessionHandler.resolveReplay`).

This property is what makes a reload or a sleep and wake lossless without any read-side
draining. A live upgrade extends the same idea across a binary swap; see
[live-upgrade.md](live-upgrade.md).

## Data flow: drive a shell from a program

A program tags a session, writes a command, blocks for the exit code, and reads the
output. This is the `execute()` contract that an agent framework wants. The three routes
map to write, wait, and read.

![Drive a shell from a program](diagrams/agent-drive-sequence.svg)

The contract has three routes.

- **Write.** `POST /api/sessions/<id>/input` types raw bytes into the shell. The caller
  includes its own `\n`, and sends `\x03` for `Ctrl-C`. This route needs
  `--agent-control`. It is capped at 64 KiB (`maxInputBytes`). A body over 1 KiB is
  refused with 409 while a cooked reader holds the terminal, because the kernel cuts a
  canonical-mode line there; `?force=1` overrides (ADR 0003).
- **Wait.** `GET /api/sessions/<id>/commands/<n>/wait` holds the response until command
  `n` finishes (default 30 s, max 300 s, `commandWaitMaxSeconds`). It is read-only. A
  timeout is not an error; it answers `{running: true, timedOut: true}`, and the caller
  asks again.
- **Read.** `GET /api/sessions/<id>/commands/<n>/output` returns the command's bytes,
  capped at 256 KiB (`apiCommandOutputMaxBytes`, tail on overflow).

Two properties make this robust.

- **Stable command numbers.** `OscMarkScanner` indexes marks even when nobody watches
  the session. The `index` is stable for the session's life. An index that aged out of
  the mark window answers 410, not 404.
- **A named command.** Most shells emit OSC 133 marks but never say what ran. A command
  submitted through `POST /input` names the command it creates, so `command` is not null
  on a normal setup. A command line that the shell does report always wins.

### Hooks and the pane join

`POST /api/hooks` is where a coding agent session (Antigravity CLI `agy`,
Gemini CLI, or Claude Code) reports on itself and asks a human. For Antigravity
CLI, `kitterm hooks install` wires `kitterm hooks relay` into `SessionStart`,
`PreInvocation`, `PreToolUse`, and `Stop` (`PreToolUse` and `Stop` answer
`{"decision":"allow"}`); for Gemini CLI, `kitterm hooks install --agent gemini`
wires `kitterm hooks relay` into `~/.gemini/settings.json` for `SessionStart`,
`BeforeAgent`, `BeforeTool`, `Notification` (with a `"Tool permission needed"`
fallback for `ToolPermission`), and `AfterAgent`; for Claude Code, `PreToolUse`,
`Notification`, and `Stop` record the pane's agent state and answer `{}` at
once, while `PermissionRequest` is held until a human allows or denies it from
any device.

The same route joins a pane to its agent session. Every hook payload carries
`session_id`/`transcript_path` (or camelCase `conversationId`/`transcriptPath`
from Antigravity CLI); the pane keeps both as `agentSessionId` and
`agentTranscript` from whichever hook arrives first. Antigravity CLI trajectory
transcripts (`~/.gemini/antigravity-cli/brain/<id>/.system_generated/logs/transcript.jsonl`,
read by `AgyTranscript`), Claude Code JSONL transcripts (`~/.claude/projects/`),
and Gemini CLI JSONL/JSON transcripts (`~/.gemini/tmp/<project>/chats/session-*.jsonl`,
read by `GeminiTranscript`) are all read for the bill, live estimate, model
name, last message, and daily `UsageRollup`. A pane that already holds a join refuses a hook whose `cwd` resolves outside that join's
project (`PtySession.admitAgentJoin`): the pane keeps its old join and status,
a `PermissionRequest` from the stranger is never held, and the event feed
records one `agent.join-mismatch` per refused `session_id` per pane. This
closes a real failure: a background process that inherited the pane's
`KITTERM_SESSION_ID` environment variable can host an unrelated agent
conversation, and without the check its hooks silently took over the pane's
reported state.

### The bill

A session that ran `claude` carries the Claude Code session id and the transcript path
its hooks named, as `agentSessionId` and `agentTranscript` on the row and in the archive.
`GET /api/sessions/<id>/cost` reads the transcript's last line, the `cost-state` line
Claude Code writes when a session ends, and answers its numbers under the transcript's own
field names, unrounded: dollars, wall-clock, API time, lines added and removed, and tokens
by kind per model. The daemon computes nothing and stores nothing; the file is the record.

`TranscriptBill` does the read off the event loop, on its own queue: it seeks to the end
and takes one 64 KiB `pread`, so a transcript of tens of megabytes costs the same as a
short one. Only the last newline-terminated line counts. A file that ends mid-line is a
writer mid-write, and a last line that is a turn is a session still running or resumed
after its last end. Both answer `hasBill: false` with a reason, because "no bill yet" is a
true statement and zeros would be a false one. A `cost-state` line with no model is a bill
of zero, and answers as one. Full grade only: the bill is what a watch token exists to
withhold.

The bill is the last `cost-state` line when no `assistant` line follows it: Claude Code
appends records with no usage after it (`queue-operation` at exit, `ai-title`,
`agent-name`, `system`, a typed-in resume's `user` and `attachment` lines), and since
`agent-dashboard` round 19 `TranscriptBill.parseTail` walks the complete lines of the
64 KiB tail from the end, over every such record, until a `cost-state` or an `assistant`
line decides; measured 2026-09-21 over 654 transcripts, the bill and its trailing records
were 2686 bytes at most. A running session has no bill and, since `agent-dashboard`
round 16, an estimate. When the last deciding line is a turn, the same route walks the transcript's `"type":"assistant"`
lines after the last `cost-state` line, sums each request's `message.usage` per
`message.model` (one request is several lines with one usage; the lines of a request sit
together, so a line whose `requestId` is the previous counted one's is skipped), and
prices the sum with `ModelPricing`, the one price table in the daemon: Anthropic's
first-party rates per model, a cache write priced by its TTL from `usage.cache_creation`,
long context at the standard rate. The answer is `estimated: true` with `estimate
{costUSD, modelUsage, inTokens, cacheReadTokens, outTokens, turns, subagentFiles, asOf,
startTime, unpricedModels}`; the bill wins the moment it lands, and `estimateReason` says `noTurns`
or `transcriptTooLarge` when there is neither. `TranscriptEstimateCache` keeps, per
path, the byte offset the sum reached with the running sums, keyed by size and mtime
like the model cache, so an unchanged file costs one `stat` and a grown file reads only
the bytes past the last complete line it summed; a file that shrank or whose mtime went
backwards is read from zero, a line that fails to parse is skipped, and a session whose
files together are over 512 MiB is not estimated, because their first walk would hold the
serial transcript queue for minutes. A session's subagents write their turns to
`<session>/subagents/*.jsonl`, on the parent's bill, and the estimate sums them with the
parent's: every file is its own entry read from its own offset, the directory is listed
on every call so a new file is read whole and a vanished one drops its share, a subagent
turn from before the parent's first turn after its last `cost-state` line is skipped as
the old bill's, and `subagentFiles` says how many files were read. Measured 2026-09-20
over 141 finished transcripts over $1: the estimate sits 1.25% under the bill at the
median, because the bill also counts requests that wrote no turn (a retry, an
interrupted request). The bill and the rollup still price nothing: the estimate is the
one figure that is priced, and the page marks it `~`.

The bill exists only after the session ends, because Claude Code writes `cost-state` at
exit, and archiving a session is what ends it. So the route a foreman reads at collect
time is `GET /api/archives/<id>/cost`, the same shape, read through the join the archive
keeps: archive, then read. `kitterm goal cost <path> [<slug>]` reads the same way for a
whole knowledge package (`GoalLedger`): for every session a round record names, the
archive's transcript when it reads as a bill, else the record's own `Cost:` line, and
prints per round the dollars, the tokens, the cache-read share of input, the wall-clock,
the tests added, the files changed from `git diff`, the decision and the PR, with totals
per goal. A round whose files git did not count prints a dash and a footer line with the
reason, git's own `fatal:` line included; nothing git writes to stderr is dropped. The
transcript is exact and the line is rounded, so `--json` carries the transcript's field
names wherever one was read.

### The model

A session row also says which model its agent runs on, `agentModel` and
`agentModelName`, from the same transcript: the `message.model` of the last assistant
line. `TranscriptModel` reads one 256 KiB `pread` of the tail, on the bill's queue, off
the loop and off the registry actor. The window is measured, not assumed: the end of a
transcript is tool results and bookkeeping lines, and over the 40 newest transcripts the
last assistant line sat within 4 KiB of the end in 3, within 64 KiB in 39, and within
256 KiB in all 40. `TranscriptModelCache` keys the answer by path with the file's size
and mtime, so a session list costs one `stat` per session that has a transcript and a
read only of a file that grew. A grown file whose window holds no assistant line, which
a long tool result makes, keeps the model the path last yielded; a path never seen, a
session with no assistant turn, and a `<synthetic>` line yield nothing, so the row
prints nothing rather than a guess. The name is derived once, in `ModelName`, by the
rule in `design/foundation.md`; the page prints what
the daemon sends.

### The rollup

Claude Code deletes a transcript thirty days after its last write, and every dollar and
token the dashboard could show lives in those transcripts. So the daemon keeps a daily
rollup of its own, `~/.kitterm/usage-daily.json`, and `GET /api/usage/daily?from=&to=`
serves any range from it, one zero-filled entry per day with a per-project split and a
per-model split.

`UsageRollup` refreshes on start and every five minutes, on its own queue and never on
the event loop: one listing per project directory under `~/.claude/projects/`, one `stat`
per transcript, and a full read only of a file whose size or mtime changed, or whose
record an older reader wrote (`readerVersion` on every record, `TranscriptUsage.readerVersion`;
round 19 of `agent-dashboard` raised it to 2 when a bill behind trailing lines became a
bill, so a file the old reader judged unbilled is read once more and billed, while a
record whose transcript is gone keeps what it has; a format version bump would drop the
file whole, days of gone transcripts included). The file is
keyed by transcript, not by day: a record holds what `TranscriptUsage` read from one
session — the bill's total, the project its cwd resolved to, and tokens per day — and a
day is a sum over the records at serve time. That is what makes the rollup never lose a
day: a refresh replaces only the records of transcripts it can still see, a record whose
transcript is gone is never visited, and nothing subtracts.

Dollars are the transcript's own `totalCostUSD`, never priced from a table. A session
inside one day puts its whole bill on that day, exact. A session across midnight is split
by each day's share of the session's tokens, which is an apportionment and not a
measurement, and the route reports that part of each day's cost as `apportionedUSD`. The
day is the daemon's local zone, named in the answer, because the transcript stamps every
turn in UTC and an evening's work in `+07` would otherwise land on tomorrow. Tokens come
from every assistant line, each `requestId` counted once, because one request is written
as several lines carrying the same `usage`. Full grade only, like the bill.

The split by model comes from the bill's own `modelUsage` map, kept on each record since
2026-09-18, and each day takes its token share of every model's dollars and tokens, the
same share that splits the session's total. A record written before the map was kept
loads as it is and is read once more while its transcript is on disk; once the
transcript is gone its dollars stay in the total and in no model's row, and the route
reports them as `unsplitUSD`, so the model rows plus `unsplitUSD` equal the total.

### The quota

The quota is not on disk anywhere. Claude Code hands its statusline script a JSON
object on stdin at every render, and that object carries `rate_limits`: `five_hour`,
`seven_day` and `spend_limit`, each with a `used_percentage` and an epoch-seconds
`resets_at`, present only for a Pro or Max subscriber, only after the session's first
API response, and dropped once its own reset passes. Nothing else ever sees it, and
there is no per-model field, so the account page's per-model row cannot be built here.

So the daemon is given it. `kitterm statusline install` writes a wrapper,
`<claude dir>/kitterm-statusline.sh`, and points `settings.json`'s `statusLine.command`
at it, keeping every other key. The wrapper reads stdin once, posts the `rate_limits`
object to `POST /api/usage/limits` in the background with a two-second cap and every
descriptor closed, only when the object changed since the last post or a minute passed,
and skips the post when the daemon's port file is absent, `jq` is missing, or the render
carries no `rate_limits`. Then it hands the same stdin to the command that was configured
before, on a marked line a reinstall reads back, so the human's own statusline is never
opened and never lost. The prompt does not wait: the script exits before the connection
opens, with the daemon up or down. The wrapper's exit status is that command's own: the
hand-off is a pipe, and a statusline that exits before it reads stdin leaves the writer to
take `SIGPIPE`, so the wrapper sets no `pipefail` and never reports the writer's 141 as its
own status.

`UsageLimitsStore` merges every post over the windows it holds, whichever session posted
it, because the quota is one account's and a render does not always carry every window:
each window the post carries replaces that key at the post's time, a window the post does
not carry keeps its last value and its own `receivedAt`, and the oldest goes past
`maxWindows` (`UsageLimits.merging`; before round 18 of `agent-dashboard` a post replaced
the whole reading, and a post without `five_hour` made the Session row vanish). It writes
the windows to `~/.kitterm/usage-limits.json` (version 2, a time per window; a version-1
file loads with every window at the file's time) so a restart does not turn "read four
minutes ago" into "never read". `GET /api/usage/limits` serves every window held with its
own `receivedAt` and `ageSeconds`, the newest post's at the top level, and `stale` past an
hour on that post: a statusline renders only
while a session is active, so a reading ages whenever the human is away from every pane,
stays exact while no other device spends the same account, and goes wrong silently when
one does; an hour is a fifth of the shortest window. The page draws one bar per window
as a track with a fill and the percentage beside it, the fill in the accent under 80 %
and the fill and the percentage in the caution colour at 80 % and over, with its reset
as a clock time in the viewer's zone (`resets today 20:20`, `resets tomorrow 04:00`,
`resets Sep 25, 04:00`; the band alone keeps the countdown), prints the age after the
last bar, adds a window's own age after its reset time when an older post carried it
(`resets today 21:40 · read 12m ago`, more than a minute older than the newest post),
keeps a stale reading's fill grey, keeps a window past its reset at its last value with
the fill and the percentage in the faint grey and `reset · read 1d 19h ago` from its own
age in its reset cell (never `resets … ago`), and says in words when no reading has ever
arrived. Full grade only
on both routes, like the bill and the rollup.

### The numbers on the page

The fleet view puts the rollup where the reader holds the work. Above the quota sits
one panel, `USAGE`: the range's total, marked `if billed at full API rate` because
`totalCostUSD` is the pay-as-you-go price on any plan and a subscriber pays a flat fee,
one bar per day, and two radio groups, cost or tokens and 7, 30 or 90 days, whose
choice the browser keeps. Under the bars the panel says what the numbers are made of:
the part apportioned across midnight by token share, which is not a measurement, and
the sessions that have turns and no bill yet, whose tokens are in and whose dollars are
not. An empty range draws its axis and says so. The page asks the route every thirty
seconds and at once on a toggle, because a 90-day answer with its per-project split is
tens of kilobytes and the rollup itself refreshes every five minutes.

Every workspace, project and goal heading then carries its own number. A project's is
the range's bucket at its root, which is the root the rollup resolved each transcript's
cwd to, worktrees folded in; a workspace's is the sum over every bucket whose root its
directory is or holds, by the rule that homes a loose shell, so the foreman's own
sessions in the workspace directory count toward the workspace. No cache share sits
beside the dollars: `docs/goals/agent-dashboard/corpus/valuemaxxing.md` measured it at
95–99% on every session over $5 but three, a constant that carries no information, so
since `agent-dashboard` round 6 it appears only as the `LEAKS` exception line, from the
rollup's `lowCache` list. A heading the report
does not name prints `$0.00`, because "nothing" is an answer and an absent number
would read as "not loaded"; every number is absent together for a watch token, which
the route refuses.

A goal's number has a different source, because the rollup keys on a transcript's cwd
and a goal is a set of round records. `KnowledgeSummary` sums the `- Cost:` line of
every `rounds/<N>.md` in the goal folder, the line `LOOP.md` defines and the foreman
writes from `GET /api/archives/<id>/cost`, and serves `costUSD`, `inTokens` and
`cacheReadTokens` beside the goal's other fields. The three are absent when no record
carries a line, so a goal that predates the bill prints nothing rather than a zero.
`kitterm goal cost` reads the same line through the same parser, and prefers the
archived transcript where one still exists, so its total can differ from the page's by
the line's rounding to cents and whole thousands. The knowledge route answers at watch
grade, and so does the record file that holds the line; the summed number adds nothing
a watch reader could not already open.

Since `agent-dashboard` round 15 the tree's number column is the cost at every level
and nothing else. A task's is the `- Cost:` line of the one round its `STATE.md` line
names, when that record started in the range; a session's is its transcript bill, which
the page reads from `GET /api/sessions/<id>/cost` every thirty seconds for a row that
carries an `agentTranscript`, and which exists only once `claude` has exited; a
working session prints the route's estimate as `~$4.20` (round 16), its tooltip
`estimated from 12 turns · updated 12s ago`, and the bill with no `~` once it lands,
while an idle shell where an agent ran prints what it cost. An estimate is on its own
line and on no figure above it, because the rollup counts a session only once its
transcript is billed; the project's tooltip says `+ ~$4.20 running` while one of its
sessions is estimated. Every level with no source prints `–`, never a zero; with no rollup, the column
is absent, because every cost leaves the page together for a watch token. `round 6`
and a goal's `r6/3` moved to the name's tooltip. `PR #124` is a link wherever the page
prints a pull request number: `GET /api/projects` carries `pullRequestBase`, read off
each root's `origin` remote by `RemoteOrigins` (one `git remote get-url origin` per
root every five minutes, on its own queue) and parsed by `PullRequestBase` for the
three GitHub forms, with an SSH config host alias after `github.com` allowed
(`git@github.com-work:owner/repo.git`; `[A-Za-z0-9_-]`, no `.`); a remote off GitHub,
or none, carries no field and the page prints the number as text.

### What the spend bought

Four panels between the meters and the tree say what the range's dollars delivered
(`sessions-value.ts`, pure and tested; `design/foundation.md`, "The panels"). The
counts are the repositories' own history, not the rollup: `RepositoryYield` runs
`git log --first-parent` on the remote's branch in each project root, off the loop and
kept five minutes (a request answers what is kept and never waits for `git`; the
answers live in `yield-cache.json`), and counts a first-parent commit whose subject ends in `(#N)` or
starts with `Merge pull request` as a merged pull request, its insertions as merged
lines, and a tag created in the range as a release; `GET /api/yield` serves them. A root
that is not a checkout has no history and every count is absent; a checkout with no
remote has commits but no pull requests, and its releases are still counted. The hours
of model time are the bills' `totalAPIDuration`, which the rollup now keeps per record
beside `totalLinesAdded`, and the split by role reads the transcript's directory: a cwd
under `.claude/worktrees/` is a crew, everything else a root session. A unit cost
divides the spend by the count; the hour's divides only the dollars of the sessions that
carry a duration. The `WHERE` panel's count and pull-request columns change with the
filter, as the `Components` frame draws them: a project's goals and merged pull requests,
a goal's tasks and pull requests, a task's working time (its rounds' wall time from their
`Cost:` lines) and its one pull request, a role's share of the range and its API hours.
The goal grouping lists every goal; the task grouping folds the rounds with no `Cost:`
line and no pull request into one `N more rounds` row. At every grouping a row with no
source prints a dash, never a zero, and the dollars nothing claims are a row of their
own, which at the goal grouping is the largest bar.

Every figure follows the one range the `USAGE` toggles set (7d, 30d, 90d), the same
`from` and `to` the rollup answers: the band's spend, the four tiles and the summary line
(the rollup and `GET /api/yield` are asked for it), `MODELS` (the rollup's split), a
project's and a workspace's cost in the tree (the rollup's buckets), and every figure read
from a round record — a goal's spend in `WHERE` and in the tree (`goalCost`), a task's
row, and the `LEAKS` round counts — which `roundsInRange` filters by the record's
`- Started:` day. A record with no start day is in no range. A toggle change asks the two
routes and repaints every one of them (`sessions-range-page.test.ts`). The two routes load
apart (`fleet-first-paint` round 1): the rollup's figures repaint when the rollup answers,
and the figures that read the yield wait for the yield of the same range, so no figure
divides one range's spend by another range's counts. The page
refuses what the research refuses: no quality
rate (every round on record says `done`), no rework rate (two fix commits are noise),
and no money value for the human's time (nothing here knows their rate, and the page
takes no input).

Two charts under the tiles, `TOTALS` and `UNIT COSTS`, read a second route,
`GET /api/yield/daily?from=&to=` (`RepositoryYields.dailyReport`): the
day-by-day counts behind two lifetime views, and both follow the `USAGE`
range like every other panel. `TOTALS` indexes spend, merged PRs, merged
lines, and releases to their value at the later of the range's first day and
a base day (the first run of seven days whose spend is at least a quarter of
the median), and plots their growth on a log axis. `UNIT COSTS` plots the
dollar-per-PR, dollar-per-1k-lines, dollar-per-release, and dollar-per-hour
within the range, on a log dollar axis, each line drawn only once its range
holds 5 PRs, 3 releases, 1,000 lines, or 1 model hour. The `USAGE` toggle
also gains an `all` range, which starts at the first spend day (or reaches
back 400 days until the lifetime route answers) and drives every figure on
the page the same way 7d, 30d, and 90d do.

### The pull requests and the knowledge

The fleet view's `REVIEW` rows and each goal's pull-request state come from
`GET /api/projects/<id>/pulls`. `PullRequestStatus` runs `gh pr list
--state all` for the project's GitHub repository on its own queue
(`kitterm.pulls`), under a 20 s timeout with its own process group, and
never on the loop: a request answers the cached list and triggers a refresh
when the last one ended the repository's interval ago or more. The interval
is 15 s while the repository has open work (a pull request whose checks
run, one changed in the last five minutes, or a live session labelled
`pr:<N>` for an open one) and 180 s otherwise, under a ceiling of 24 reads
a minute over every repository. A `git push` or a `gh pr` command that ends
in a pane of the project, and a crew's `PROGRESS` or `DONE` note, nudge a
read at once (`PullNudge`), five seconds after the last one at the
earliest. A read that changes the answer appends `pulls.changed` to the
event feed, and the fleet view asks that project at once. `ci` reduces
`statusCheckRollup` to one word (`failing`, `pending`, `passing`, or absent
with no checks). A failed read keeps the last good list and reports why
(`gh is not installed`, `gh is not logged in`, a timeout, an exit code) with
the age of that last read. Full grade only.

`GET /api/projects/<id>/knowledge` used to read `docs/goals/` from the
working tree, which nobody pulls after a merge. `KnowledgeBase` now reads it
from `origin/<base>` instead: one `git fetch` of the base branch and any open
`goal/<slug>` branch, on the serial queue `kitterm.knowledge-base`, with
`GIT_TERMINAL_PROMPT=0` and the branch name validated before it ever reaches
a `git` argument. The summaries then come from `git ls-tree` and
`git cat-file` against the fetched commit, with no working tree, no index,
and no `HEAD` touched. A goal still open on its own branch reads from that
branch; everything else reads from the base. A fetch that fails keeps the
last good read and reports why, with that read's age. Watch grade, like the
rest of the knowledge routes.

### The servers

`GET /api/servers` lists the user's listening TCP sockets, for the `SERVERS`
section of the fleet view. `ProcessTable` reads them from the kernel with
`libproc` (a few milliseconds for hundreds of processes), and `HTTPProbe`
asks one `HEAD / HTTP/1.0` per server; both run on `ListeningServers`'s own
queue (`kitterm.servers`), never on the loop, and a request answers the
three-second cache without waiting for a read or a probe. A server is joined
to a session first by the `KITTERM_SESSION_ID` its pane's shell exported into
its environment (it survives past the server's own starter exiting), then by
its controlling tty, then by its parent chain to a session's shell pid; the
tty and the chain are the fallback for an Apple platform binary (`/bin/sleep`,
`/usr/bin/nc`), because the kernel withholds another process's environment
only for such a binary; a `cc`-built or a Homebrew or npm binary of the same
user is readable. Full grade only; `supported: false` on Linux, where no
reader exists yet.

### The git reads

`GET /api/git/status?path=&session=` and `GET /api/git/diff?path=&session=&staged=`
feed the `/edit` page's git tab (`code-editor` round 5, phase 3 of ADR 0005). The
repository is the one of the file's parent directory, as `git rev-parse
--show-toplevel` names it (cached a minute per directory), so a file in a worktree
reads the worktree's own status; it must sit on one chain with the project that
would jail the file's save (`FileEdit.locate`), and a path outside both is 404.
`GitRead` runs every command through `KnowledgeBase.run` (its own process group, a
20 s timeout, no prompt, literal pathspecs) with `--no-optional-locks -c
core.fsmonitor= -c color.ui=false` before the subcommand, so a poll never takes
`index.lock` from under an agent's `git commit` and a repository's own config runs
no program on a plain status; the reads of one repository run on one serial queue,
never on the loop. The status is `status --porcelain=v2 -z --branch`, parsed by
`GitStatus.parse` (pure, every record kind, paths with spaces and newlines under
`-z`), with `+a −d` per file from one `diff --numstat -z HEAD` and an untracked
file's lines counted by the daemon; an `ETag` over the body answers 304 to the
page's 3 s poll. The status also carries `ignored` (round 13): `--ignored=matching`
names a top-level ignored path without descending into it, a directory ending in
`/`, capped at `GitStatus.maxIgnored` with `ignoredTruncated` set past the cap,
never in `files` or `counts` — the tree dims such a path and still lists it. The
diff is `diff --numstat -p [--cached] -- <path>` (one command gives the counts and
the patch), `--no-index /dev/null` for an untracked file, cut at 512 KiB with
`truncated` true. Full grade only, like the file routes. The status also lists the
local `branches` (round 6) for the page's switcher.

### The git writes

`POST /api/git/stage`, `unstage`, `commit`, `push` and `branch` are the writes of the
same tab (`GitWrite`, `code-editor` round 6, phase 4 of ADR 0005). The body is JSON
(`{path, session?, paths?, message?, switch?, create?}`); the repository is resolved
as the reads resolve it, and the command runs on the repository's serial queue, never
on the loop. Every command is one of a fixed allowlist with fixed options: `add --
<paths>`, `restore --staged -- <paths>` (`rm --cached -r --force -- <paths>` in a
repository with no commit yet), `commit -F -` with the message on stdin and the user's
global config kept (so the name, the email and the signing key apply, and the
repository's hooks run; a signing failure is reported, never retried unsigned), `push
--end-of-options <remote> refs/heads/<branch>:<upstream ref>` or `push --set-upstream
--end-of-options origin <branch>` with no upstream, never `--force`, and `switch
--end-of-options <name>` or `switch --create <name>`. A ref goes after
`--end-of-options`, a path after `--`, and a path or a name that starts with `-`, an
absolute path, a `..` component, or a branch name `git check-ref-format --branch` does
not answer unchanged is refused (400) before any `git` runs. A held `index.lock` is 409
before the command and from git's own error, and the lock is never deleted; a failed
command is 502 with its first useful stderr line (`git push exited 1: ! [rejected] …`)
and the last 8 lines it printed; a credential prompt fails fast under the no-prompt
environment of `KnowledgeBase`; `commit` and `push` get 120 s, the others 20 s. Full
grade and `--agent-control`, because a commit runs repository code as the user (the
power of `POST /input`), with the save route's editor header and exact `Origin`; the
status route's `writes` says whether this daemon takes them. One JSON line per attempt
past the grade check lands in `~/.kitterm/edits.log` with the kind, the paths or the
branch, and the status, never the message.

## Security model

kitterm has no multi-user model. It serves shells as the user who runs it. Anyone who
can reach it has a shell. The controls below decide who can reach it.

- **Loopback by default.** The daemon binds `127.0.0.1` and validates Host and Origin
  against loopback names. This is the standard DNS-rebinding defence.
- **Two listeners, never one.** The plain listener stays on loopback. `--tls-cert` and
  `--tls-key` add an encrypted listener on `port+1`. When TLS is on, `--lan` no longer
  widens the plain listener, so TLS removes plaintext from the network.
- **`--trusted-host NAME`.** This names a public name that the daemon answers to behind
  a proxy. A request that names one is treated as remote and must present a token, even
  though the proxy connects from loopback. This stops the proxy from leaking loopback's
  trust. Set it whenever a proxy fronts the daemon. Without it, `--lan` makes the daemon
  read the proxy's loopback connection as local and skip the token
  ([Reaching the daemon from a phone](#reaching-the-daemon-from-a-phone)), so **`--lan`
  without `--trusted-host` does not start.** `serve`, `start`, `service install` and a
  service `restart` refuse with one sentence and exit 1:

  ```
  error: --lan must be given with --trusted-host <your public name>: without it a proxy on loopback inherits full access with no token
  ```

  `serve` writes the sentence to `server.log`; the other commands print it. `kitterm
  upgrade` reads the running daemon's argv and refuses to stage a build while it carries
  the combination, with the same sentence and `The upgrade is not staged`, so a person
  upgrading into this reads it where they typed. A live takeover into this build from an
  older CLI is not caught: the successor refuses before it adopts, the panes go, and
  launchd restarts it into the same refusal, which `server.log` and `kitterm restart`
  then print. A `--trusted-host` the daemon cannot match (`mac.tailnet.ts.nett`) is
  accepted, because the daemon has no source of truth for its own name; the first
  loopback request per unmatched name writes one warning line to `server.log` that names
  the host it saw and the hosts it holds (`UnmatchedHostLog`).
- **`/api/lan` answers the tokens to the grade.** A caller the policy graded full gets
  `token` and `watchToken`. A watch-grade caller gets `{ok, enabled, url}` and no token.
  The peer address decided this before, and a watch token through a `--trusted-host`
  proxy is a loopback peer, so it was handed the control token, which spawns a shell.
- **Token grades.** A **full** token can do everything. A **watch** token can observe
  sessions and read the API, but can never type, take control, or open a shell. The
  WebSocket handler takes a watch-only path that cannot reach `spawnNew`. `POST /input`
  answers 403 for a watch token.
- **`--agent-control` is a separate switch.** It adds the one write route
  (`POST /input`). Default off. It stops a program from driving your shell; it is not
  about a person dropping a file into their own browser.
- **The writes outside `~/.kitterm/`.** Every HTTP route that writes to disk writes under
  `~/.kitterm/`, except `PUT /api/files/content`, the editor's save (ADR 0005, phase 2a),
  and the five `POST /api/git/*` routes, its git writes (phase 4, round 6), which write
  a project's repository through `git` alone, at full grade plus `--agent-control`.
  It writes one existing regular file inside a project. The jail root is the project
  root of the file's parent directory; every component below it is opened from the
  root's descriptor with `O_NOFOLLOW_ANY` (`O_NOFOLLOW` on Linux), so a symlink below the
  root is refused; `.git` is refused by name in any case and by inode; a hard link and a
  FIFO are refused; the save is a temporary file beside the target and a rename;
  `If-Match` carries the SHA-256 the read gave as `ETag`, 412 on a mismatch and 428 when
  missing; `X-Kitterm-Editor: 1` and an `Origin` equal to the request's own scheme and
  host are required; and one JSON line per attempt lands in `~/.kitterm/edits.log` with
  the token kind, the path, the size and both hashes, never the content. Full grade
  only, no `--agent-control`: a person saving their own file in their own browser.

## Reaching the daemon from a phone

A phone needs a secure context. A browser registers a service worker only over HTTPS
with a certificate that validates against the device's trust store, or on `localhost`.
A self-signed certificate does not qualify, so the transport decides whether the fleet
view can ever notify a phone.

**kitterm fronts the daemon with `tailscale serve` and requires `--trusted-host`.** The
tailnet issues a publicly trusted certificate for the machine's MagicDNS name.
`tailscaled` terminates TLS and proxies to the plain loopback listener. The phone
installs no certificate, and nothing reaches the public internet.

The human runs two commands once:

```
tailscale serve --bg --https=443 http://127.0.0.1:3418
kitterm restart --trusted-host <machine>.<tailnet>.ts.net
```

The phone then opens `https://<machine>.<tailnet>.ts.net/sessions.html?token=…` once.
The daemon sets the auth cookie, so later visits carry no token in the URL.

### Consequences

- **The origin carries no port.** It survives a daemon restart, a port change and a
  live upgrade. A service worker registration and a push subscription outlive all
  three, because the browser keys both to the origin.
- **`tailscaled` owns the certificate and renews it.** kitterm reads no private key on
  this path, and `--tls-cert` stays unused.
- **`--trusted-host` is not optional.** The proxy connects from loopback. Without the
  flag, and with `--lan`, the daemon read that peer as local and granted full access to
  the whole tailnet with no token. That would defeat both the token grades and
  `--agent-control`, so the daemon now refuses to start on that combination
  ([Security](#security)). With the flag, the request is remote and must present a
  token.
- **`tailscale serve` injects `Tailscale-User-*` headers.** kitterm ignores them. The
  token remains the only credential.
- **The cost: the tailnet becomes a dependency.** The MagicDNS name does not resolve on
  a public resolver, and the `100.64.0.0/10` address does not route. A phone off the
  tailnet cannot open the page at all.
- **The option closed: a phone on the LAN with no Tailscale.** That phone needs the
  daemon's own TLS listener instead.

The daemon's own listener (`--lan --tls-cert --tls-key`) stays supported and reaches a
LAN phone. It costs more to keep: `tailscale cert` on macOS runs sandboxed and writes
only inside `~/Library/Containers/io.tailscale.ipn.macos/Data`, so every renewal is a
copy, a `chmod 600` and a daemon restart. `NIOSSLContext` loads the files once in
`DaemonServer.start()`. The origin also carries the TLS port, so changing `--tls-port`
discards every registration on every phone.

### The subscription the daemon keeps

`POST /api/push/subscriptions` stores the browser's own `PushSubscription.toJSON()`
(`{endpoint, keys: {p256dh, auth}}`) in `~/.kitterm/push.json`; `DELETE` with
`{endpoint}` forgets it. Both are full grade only, with no `--agent-control`: a
person registers their own phone, and a watch token exists to withhold the answer,
so it does not get the question either. The store (`PushSubscriptionStore`) keeps
one entry per endpoint. A second post of the same endpoint replaces its keys and
answers `200` where the first answered `201`, because the page cannot know whether
the daemon still holds its subscription and posts on every load. The file is
`0600`, versioned like `last-run.json`, and holds nothing but the endpoint, its two
keys, and when it was first stored: no session, no project, no token. A subscription
names a browser; the message that names a session is composed at send time.

Every run builds the store from the file, so the subscription is known again after
a restart and after a live upgrade, whose successor reads the same file rather than
carrying it through `TakeoverState`. When a push service answers `410 Gone`, the
sender removes the endpoint with the same call `DELETE` uses; the store does not
watch for it, because the sender is the one that sees the answer.

### The message the daemon sends

`PushNotifier` sends one message per subscription when a session enters
`needs-input`, `needs-approval` or `failed`, and nothing for `working`, `idle`,
`completed`, `exited` or `unknown`. The message is an RFC 8291 `aes128gcm` body
sealed for one browser's keys, with a VAPID token (RFC 8292) signed over the
endpoint's origin. The payload names the session, its state, the row's name and
project, the reason (the hook's message, the tool that waits, or `exit N: <command>`),
a composed `title` and `body`, and `url: /?session=<id>`. `TTL` is one hour and
`Urgency` is `high`.

**Where the transition is observed.** The daemon never advances a state machine.
`mergedState` is computed at read time from a hook report, a pending approval and the
shell's marks, so no one place knows the merged state changed. The notifier is told at
each place the evidence changes, and it remembers the last state per session. That
memory turns "the evidence changed" into "the state changed":

- `HTTPAPIHandler.emitAgentStatus`, which already fires only on a hook transition,
  and the `approval.pending` append and the held decision's completion, answered or
  expired. Each hands over `MergedSessionState.merge` computed exactly as the row
  computes it, with the approval store read on the loop.
- `PtySession.setCommandEndHandler`, which the registry sets on every session it
  admits (`SessionRegistryObserver`). A `commandEnd` mark with a non-zero exit is
  `failed`; that state had no event before, and this handler fires once per command,
  off the lock, so the byte path pays nothing for prompt marks.

**One per transition.** The same state again is silent, whatever the hook's words. A
transition out of an actionable state resets the memory, so the next `needs-input` is
a message again. The memory lives in this process only. A restart ends every shell, so
nothing that was waiting exists to be told about twice. A live upgrade restores each
session's last hook report, which gates the `agent.status` transition at its source, so
an unchanged state is silent before it reaches the notifier.

**A turn that ends with its own job running.** Coding agents report background
jobs on two distinct shapes, and the daemon handles each explicitly:
Antigravity CLI (`agy`) sends `fullyIdle: false` on `Stop` with no job count
and no follow-up `idle_prompt` notice, so `Stop`/`AfterAgent` guards on
`(event?["fullyIdle"] as? Bool) != false` and holds `working` until a later
`Stop` reports idle. Claude Code 2.1.330+ sends `background_tasks` on `Stop`
with an exact count and fires `Notification` (`notification_type:
"idle_prompt"`) 60 s later. `AgentStatus.runningJobs` counts the entries whose
`status` is `running`, whatever their `type`, and `AgentStatus.init` enforces
`ownJobs = report == .completed ? max(0, ownJobs) : 0`.
`HTTPAPIHandler.handleHookEvent` records `completed` with that count in
`ownJobs`; `GET /api/sessions` exposes `agent.ownJobs` as an integer (only
while `mergedState` is `completed`, which only that hook report gives), while
the `agent.status` event on `GET /api/events` carries `data.ownJobs` as a
string when the count is above zero. `MergedSessionState.merge` does not read
the count, so the state is the same with and without a job. The one change for
Claude Code is at the source of the transition: `PtySession.recordAgentNotification`
checks `endedWithOwnJob` and records `.needsInput` atomically under a single
`stateLock`, dropping an `idle_prompt` notice while the standing report is
`completed` with `ownJobs > 0`, so the feed and the notifier see no
`needs-input`. No time limit applies. Because that notice no longer stands
between two `Stop`s, `PtySession.recordAgentStatus` treats any change in
`ownJobs` (`0 -> N`, `N -> M`, `N -> 0`) as a transition while `0 -> 0` and
`N -> N` stay silent, so a `Stop` after a job starts or ends still reaches the
feed. Gemini CLI (`BeforeAgent`/`BeforeTool`/`AfterAgent`) sends neither
`background_tasks` nor `fullyIdle` and follows the plain `working`/`needs-input`/`completed`
path. The count goes through a live upgrade (`TakeoverState`, an optional
field, sanitized through `AgentStatus.init`). The signal is the hook payload
and not the screen: the daemon does not emulate a terminal (ADR 0001), and the
status bar rule `waiting-on-own-job` stays in the CLI (`ScreenState.swift`) for
`screen_state`. A payload without the fields acts as before. The limit of the
rule: a question in the last message of such a Claude turn gets no `needs-input`
from the idle notice; the row reads `completed` with the count, and the
`completed` event still wakes a watcher.

**Rate limit.** At most 4 messages per session per 60 seconds. A message past the
limit is dropped and logged, not queued: a human told four times in a minute that one
session needs them is looking at it already, and a queue would deliver a state the
session has left.

**Off the loop.** `observe` takes a lock, updates two dictionaries and starts a `Task`.
The session lookup, the encryption and the HTTP round trip run in that task. A push
service that answers `404` or `410` has forgotten the subscription for good (RFC 8030),
and the notifier forgets it through the same `remove(endpoint:)` that `DELETE` uses.

**The VAPID pair.** `~/.kitterm/vapid.json` holds the P-256 private key at `0600`, in
its own file because it is a daemon secret and `push.json` holds only what the browser
handed the page. A browser binds its subscription to the public key it subscribed with,
so a fresh pair per run would make every stored subscription answer `403` after the
first restart. The pair is generated once, and a file that is not owner-only is
replaced and the replacement logged, because it invalidates every subscription on
every phone. The page reads the public key from `GET /api/push/vapid` when it
subscribes.

Measured on the live feed on 2026-09-11: Claude Code sends `Stop` and then a
`Notification` 60 seconds later when nobody answers, so a finished turn becomes one
message after a minute of silence. No `Notification` arrived beside a held
`PermissionRequest`, so one question is one message.

### The page asks, and says

The fleet view carries one switch under its head, `Notify this device`, with the
reason beside it when pressing it could not work. `pushToggle` in `sessions-model.ts`
decides the switch from what the page knows: the token's grade, whether the origin is
secure and the browser has `PushManager`, `Notification.permission`, whether the
daemon holds the subscription, and whether a change is in flight. `sessions.ts` only
paints it, under one `data-focus` key, so a repaint gives focus back.

- **Hidden for a watch client.** The switch is not disabled but absent, because the
  daemon would refuse the subscription and the page should not offer what it will
  refuse.
- **Disabled, with the reason, where pressing it could not work**: no push in this
  browser (iOS wants the page on the Home Screen first), an http origin, a daemon
  before the vapid route, and `denied`. `denied` is the state that matters most: the
  browser asks once and never again, so the line says the site's notifications are
  blocked and points at the browser's site settings, rather than leaving a switch
  that does nothing.
- **On and off** otherwise. On asks the browser first, inside the tap, then registers
  the worker, reads the key, subscribes with `userVisibleOnly` and posts the
  subscription. Off tells the daemon first, while the endpoint is still known, and
  then drops the browser's side either way, because an endpoint the browser gave up
  answers the daemon `410` and the daemon forgets it. The page re-posts a held
  subscription on every load, which the store answers `200` for, and a subscription
  bound to another key than the daemon's is dropped and made again.

**`GET /api/push/vapid`** answers `{ok, publicKey}`, the `applicationServerKey`. It is
full grade only, and not because the key is secret: it rides in the `k=` of every
message and the push service hands it to any browser. The gate is the feature's
boundary. A watch client cannot subscribe, so a key would only let its page build a
subscription the daemon then refuses, after asking the browser for a permission the
page cannot take back.

**The bundle on the wire** (chore `asset-delivery`): `vite build` ends with the
`precompress` plugin of `vite.config.ts`, which writes a `.br` and a `.gz` beside
each text asset (`src/precompress.ts` holds the list, the same as
`StaticFileServer.isCompressible`); the daemon sends a sibling and never
compresses (`docs/http-api.md`, "Static files"). The terminal page's entry does
not import `file-preview.ts`, `markdown-view.ts`, `markdown.ts` or `highlight.ts`
statically (`entry-split.test.ts`). `preview-loader.ts` asks for that chunk once,
when the page is idle after the first terminal output, and keeps the module: a
page that stays open across an upgrade then has the preview, though the new web
root no longer holds the old chunk name. A use before the idle load starts the
load at once; a load that fails shows `Could not load the preview` on the pane,
and the next use asks again (`preview-loader.test.ts`).

**The service worker** is `Web/terminal/public/sw.js`, copied into the bundle unbuilt
and served at `/sw.js` from the web root, which is what gives it the scope `/` and
control of `/sessions` and `/`. A worker served under a path controls only that path.
It is plain JS with no imports, because a worker registered without `type: "module"`
cannot import and a hashed bundle name would change its URL on every build. On `push`
it shows the daemon's `title` and `body` as they are, tagged `session:<id>` so a later
message about the same session replaces the earlier one, with `url` in the
notification's data. On `notificationclick` it opens `/?session=<id>` on this origin,
focusing a window already there and opening one otherwise, which is the case when the
page is closed; a URL on another origin, or none, opens `/sessions`. `sw.test.ts` runs
the file in a fake `self`.

**Measured on 2026-09-11** against a scratch daemon behind `tailscale serve` with
`--trusted-host`, from Google Chrome 152 driven by Playwright with the notification
permission granted on the context, which is what round 1's headless run could not do.
`pushManager.subscribe` returned a real `fcm.googleapis.com` endpoint. Corpus request
`01-phone-walks-away`: one notification `alpha needs input` / `kitterm · Claude needs
your permission to use Bash` 400 ms after the `Notification` hook, nothing more in the
next 84 seconds, one `beta needs approval` / `kitterm · Bash` 160 ms after the held
`PermissionRequest`, nothing for `PreToolUse`, `Stop` or the approval's answer, read
back from `registration.getNotifications()`. `push.json` held one subscription at
`0600`. A watch client saw no switch and got `403` from both routes. After the switch
was turned off the file was empty and a fresh `needs-input` produced nothing. The tap
itself was not automated: a notification is the OS's to click, so the pane it opens is
proved by the notification's `data.url` and by `sw.test.ts`, not by a driven click.

### The measurement that settled it

Measured on 2026-09-11 against a scratch daemon under `KITTERM_STATE_DIR`, on
`genos-pro.tail66794d.ts.net`, with Chromium driven from this machine.

- Both routes give a real secure context. `curl` with no `-k` reported
  `ssl_verify_result=0` and TLSv1.3, and the page reported `isSecureContext: true`.
  `navigator.serviceWorker.register('/sw.js')` reached `activated`, and after a reload
  with no token in the URL the registration still controlled the page. `PushManager`
  was present on both. `tailscale serve` also proxied the `/ws` upgrade.
- The certificate is a 90-day Let's Encrypt certificate for the MagicDNS name only.
  `tailscale cert` writes the key `0600` and renews only when it is called.
- `dig @1.1.1.1 <machine>.<tailnet>.ts.net` returned nothing; the tailnet resolver
  returned the `100.x` address.
- Behind `tailscale serve`, `GET /api/sessions` with no token answered: `200` and full
  access with `--lan` and no `--trusted-host` (a combination the daemon refuses to start
  on since `proxy-is-a-boundary` round 2); `403 non-loopback Host` with neither
  flag; `403 missing or invalid token` with `--trusted-host`, with or without `--lan`.
  A full token then answered `200`.

## The binary protocol

The client and the daemon speak a small binary protocol over the WebSocket
(`KittermProtocol`). The first byte is the opcode.

| Direction | Byte | Payload |
|---|---|---|
| C→S | `0` | UTF-8 or raw input |
| C→S | `1` | resize: `cols:u16 rows:u16` |
| C→S | `2` / `3` | pause / resume |
| C→S | `5` | requestControl: an observer takes over live |
| S→C | `0` | raw PTY output |
| S→C | `2` | session meta |
| S→C | `3` | cwd |
| S→C | `4` | exit code `i32` |
| S→C | `5` | session id (reattach key) |
| S→C | `7` | role: `0` controller, `1` observer |
| S→C | `8` | logState: resync flag, offset, replay length |

Opcode `4` from the client is deprecated. The daemon reads marks from the PTY stream
itself, so it ignores a client-sent mark to avoid double counting.

## State on disk

State lives in `~/.kitterm/`. The default port is 3418.

```
~/.kitterm/
├── pid, port                 daemon identity
├── server.log
├── token, token-watch        ephemeral LAN tokens (persist across restarts)
├── tokens.json               named tokens (SHA-256 hashes only)
├── recordings/               asciinema casts (--record)
├── drops/<session>/<name>    files dropped into a session from the browser
├── lastlogin                 timestamp of the previous session
├── profiles.json             named connect commands
├── projects.json             registered projects (kitterm project add|init)
├── logs/<session>.log        retained output (--retain-logs)
├── history/<key>             per-pane shell history
├── archive/<id>/             archived sessions (archive.json with the Claude Code
│                             session id and transcript path when hooks named them,
│                             output.log)
├── respawn.json              names and labels of live sessions, for a respawn
├── last-run.json             how the last run ended, or nothing where its end should be
├── stop-intent.json          `kitterm restart`'s word for the SIGTERM it is about to send,
│                             consumed by the daemon's stop path
├── push.json                 Web Push subscriptions, one per browser endpoint (0600)
├── usage-daily.json          the daily cost and token rollup, one record per transcript
│                             read, kept after Claude Code deletes the transcript (0600)
├── usage-limits.json         the quota windows the statusline posted, a time per window (0600)
├── yield-cache.json          what `git` answered for each root and range, behind the two
│                             yield routes, so a restart keeps the figures (0600; per route
│                             the 4 newest ranges whole, older ones up to 64 answers,
│                             none unasked for 48 hours)
├── vapid.json                the VAPID key pair every subscription is bound to (0600)
├── takeover/                 live-upgrade handoff, between execv and adoption
├── web-root                  the web bundle the running daemon pinned
├── screen-state.log[.1]      one JSON line per `screen_state` answer (0600,
│                             rotated past 1 MiB, one old file kept); read by
│                             `kitterm screen-state stats`
├── screen-state.json         `{"captureUnknown": true|false}`, the switch of the
│                             unknown capture (0600; `kitterm screen-state capture`)
├── screen-unknown/<time>-<session>.txt
│                             the rendered screen of each `unknown` answer while the
│                             capture is on (the directory 0700, each file 0600, at
│                             most 50 files and 2 MiB, the oldest removed first);
│                             never sent anywhere, a screen can hold a secret; read by
│                             `kitterm screen-state samples`
└── edits.log[.1]             one JSON line per `PUT /api/files/content` and `POST
                              /api/git/*` attempt (0600, rotated past 1 MiB, one old file
                              kept): the audit of the routes that write outside this
                              directory; never the content, never the commit message
```

The order is the order `DaemonPaths.swift` declares them.

## Regenerate the diagrams

The diagrams come from JSON specifications in `docs/diagrams/`. The
[archify](https://github.com/tt-a1i/archify) tool renders and validates them. Each
`.svg` is the tool's own dual-theme export, so it needs no external font or stylesheet.

| Diagram | Specification | Type |
|---|---|---|
| System architecture | `diagrams/system.architecture.json` | architecture |
| Session lifecycle | `diagrams/session.lifecycle.json` | lifecycle |
| Reconnect and replay | `diagrams/reconnect.sequence.json` | sequence |
| Drive from a program | `diagrams/agent-drive.sequence.json` | sequence |

To validate and re-render one diagram, run the tool against its specification:

```sh
archify validate <type> docs/diagrams/<name>.json --quality showcase
archify deliver  <type> docs/diagrams/<name>.json docs/diagrams/<name>.html --quality showcase
```

The `.html` output is an interactive viewer. It has a theme switch, pan and zoom, and an
export menu. The committed `.svg` files come from that menu's dual-theme SVG export.
