# Facts

Repository facts that a later round must not rediscover: measured
behaviour of the toolchain, the daemon, the pane, and the loop. One
bullet per fact, newest first inside its topic, each with its date and
source in parentheses. A goal-local finding stays in that goal's round
record. A foreman appends; the human prunes at every direction check. A
fact that becomes a rule moves to `LOOP.md`; one that becomes a design
decision moves to `docs/adr/`.

## Toolchain

- A text search does not see a name inside a PNG or a `.pen` export. To
  remove a name from the tree, also look at each tracked picture:
  `docs/images/*.png` are copies of `design/exports`, and
  `docs/goals/*/corpus/` holds real screenshots (2027-01-02, PR #236).
- `https://kitterm.dev/install.sh` forwards to `scripts/install.sh` on
  `main`: a change of that file reaches every installed version at the
  merge, with no release. The code of `kitterm upgrade` itself changes only
  with a release (2026-12-31, PR #234).
- `api.github.com` refuses a network after 60 anonymous requests in one
  hour, with a 403. `github.com/<repo>/releases/latest` forwards to
  `.../releases/tag/<tag>` and uses no API request (2026-12-31, PR #234).
- `curl ... | sh` exits 0 when `curl` fails: the pipe has the status of
  `sh`, and `sh` with no input succeeds (2026-12-31, PR #234).
- The four test bundles can run at the same time with `xcrun xctest
  .build/debug/<name>.xctest`, and `-XCTest <Target>.<Class>,...` runs a
  part of one. In parts by class the full suite took 86 s, with the daemon
  bundle after the others and `RepaintNudgeTests` last and alone; that test
  failed once with all bundles together (2026-12-31, PR #234).
- `swift build --build-tests --sanitize=thread --scratch-path <dir> -j 4`
  took 85 seconds, and `swift test --skip-build` with the same flags and a
  `--filter` names a data race by file and line. It found in one run the
  cause of a signal 11 that 90 plain runs did not repeat (2026-12-30, PR
  #228).
- GitHub also cancels the `macos-15` jobs of `ci.yml` after 15 minutes when
  no runner takes them: the conclusion is `cancelled`, no step ran, and
  `gh pr checks` shows `fail`. Read the job's annotations before you treat
  it as a red floor. It happened on `6d93359` and `942ed4b`, and the next
  push got its runners (2026-12-29, `foreman-consistency` round 1). On
  `5b18e77` the `test` job needed two `gh run rerun <id> --failed` (round 2).
- A push to an open pull request that changes only `docs/goals/` skips the
  `macos-15` jobs when both were green on the sha before and `main` is
  inside that sha; `scripts/ci-scope.sh` decides, and any doubt runs
  everything. A second push of documents runs everything again, because a
  skipped job is not green: put the facts and the record in one push
  (2026-12-31, `docs-commits-skip-macos`).
- Access times show which test reads which document: `touch -a` the files
  to an old time, run one test class, then `find <dir> -anewer <marker>`.
  A loop over every class also starts the real `claude` of
  `ClaudePromptSubmitTests` (2026-12-31, `docs-commits-skip-macos`).
- GitHub can cancel the `macos` job of the release workflow before a
  runner takes it ("The job was not acquired by Runner of type hosted
  even after multiple attempts"), and `publish` is then skipped. The tag
  is not at fault: `gh run rerun <id> --failed` succeeded on the third
  attempt for `v0.53.0` (2026-11-18, release of PR #222).
- A scratch daemon for `KittermBench` needs `kitterm-spawn-helper` beside
  the binary. `swift build -c release --product kitterm` builds the one
  product, and every session of that daemon then fails; the bench prints
  "Socket is not connected". Build the product `kitterm-spawn-helper`
  too (2026-11-17, `fleet-first-paint` round 2).
- `RepaintNudgeTests` is flaky. `testTwoAttachesInOneWindowStillEndAtTheHeldSize`
  failed once locally in `round-commands` round 3 and once in `ci.yml`
  on PR #217 (`19390fe`); `testAttachToAProgramNudgesTheSizeAndRestoresIt`
  failed once in `ci.yml` on PR #219 (`1f52152`). Each change touched no
  file near the suite, and the next run of the same code passed. Run
  the failed job again before you treat it as a regression (2026-11-17,
  chore `model-pricing-rates`).
- `Web/terminal/src/terminal-app.ts` imports xterm and touches the DOM, so
  no vitest file can import it; a rule it owns is not directly unit-testable.
  Extract the pure decision into its own module and test that instead:
  `boot-plan.ts` (`planBoot`, `persistedLayout`) holds the boot and persist
  rules `terminal-app.ts` delegates to, so the `/?session=` reload path is
  pinned without a DOM. The app's call site still needs a browser check
  (2026-10-30, chore `session-link-reload`).

- `git status --porcelain=v2 --ignored=matching` costs nothing measurable
  beside a plain status on this repository (`.build`, `.playwright-mcp`,
  `Web/terminal/node_modules`): both `real 0.02s`. `--ignored=matching`
  (not `--ignored=no-matching`) with `--untracked-files=normal` names one
  `!` record per top-level ignored path, a directory ending in `/`, and
  never descends into it — exactly the shape the `/edit` tree's dimmed
  entries need, no `git check-ignore` call required (2026-10-25,
  `code-editor` round 13).
- `PullRequestStatusTests.testAGhThatIgnoresSIGTERMIsKilledWithItsGroup`
  can fail once under a full local `swift test` (the fake `gh` writes its
  pid file late); it passes alone and on CI. Rerun it alone before
  treating it as a regression (2026-10-22, `screen-state` round 4).

- git sends a hook's stdout to stderr, so a failing hook's first
  printed line is a git command's first stderr line; on git 2.39
  `switch --end-of-options -c <name>` refuses (`switch --create <name>`
  works), and `for-each-ref` takes `--` and `--end-of-options`
  (2026-10-19, `code-editor` round 6).

- `O_NOFOLLOW_ANY | O_NOFOLLOW` is `EINVAL` on macOS 26.6.2 (`open` and
  `openat`); `O_NOFOLLOW_ANY` alone refuses a symlink in every
  component, the last included, and a firmlink (`/Users`,
  `/private/var`) is not a symlink to it. `URL.standardizedFileURL`
  rewrites `/private/var/…` to `/var/…` only when the path exists
  (2026-10-19, `code-editor` round 3).

- xterm.js 6.0.0's DECRQM answer (`requestMode`) throws `ReferenceError: i
  is not defined` in the Vite bundle (not in `lib/xterm.mjs`), and the throw
  ends the parser's write loop: the pane freezes on its last line. Any
  `CSI ? Ps $ p` triggers it, and lazygit sends four before its first frame,
  so lazygit never drew in a pane on main. The pane answers DECRQM itself
  from `Terminal.modes` (`decrqm.ts`) and returns true (2026-10-18,
  `code-editor` round 1).

- `tokens.css` derives `--ui-bg-sunken` by mixing `--ui-bg` 75 % toward
  black, so on a light theme a sunken well (the preview's code) is dark
  under dark text (2026-10-16, `markdown-preview` round 2).

- The daemon writes `last-run.json` before it binds its port, so the pid in
  that file does not mean that a request can connect. A test that sends a
  request to a real `serve` waits for `/api/health` first (2027-01-02,
  PR #237).
- `runDaemon` installs its `SIGTERM` handler shortly after the bind. A
  `SIGTERM` between the two ends the daemon with no `stopped` record. This
  is read from the code, not seen in a run (2027-01-02, PR #237).

- `PreviousRunReportTests.testAKilledRunIsReportedAsUnrecordedWithItsPidTimeAndSessions`
  failed once on PR CI with "Could not connect to the server" on a docs-only
  PR and passed on the rerun: a real-daemon start race. Rerun it before you
  treat it as a regression (2026-10-14, chore `docs-refresh`). It failed a
  second time on PR CI and passed on the rerun (2027-01-01, PR #236). The
  cause is removed (2027-01-02, PR #237): a new failure is no longer that race.

- macOS gives another process's environment (`KERN_PROCARGS2`, the
  strings after argv) to the same user for a non-platform binary only:
  `env FOOX=1 /bin/sleep` reads no `FOOX`, a `cc`-built binary does.
  `kubectl`, `postgres`, `node` and Homebrew `python` servers carry the
  pane's `KITTERM_SESSION_ID`; build a test's listener with `cc`, not
  `/bin/sleep` or `/usr/bin/nc` (2026-10-13, `running-servers` round 3).
- `ps -wwE` prints no environment for a process that rewrote its title
  (`next-server`), while the raw `KERN_PROCARGS2` buffer still holds it;
  read the buffer, not `ps` (2026-10-13, `running-servers` round 3).

- On the Linux toolchain `DispatchQueue.concurrentPerform` takes a
  `@Sendable` closure; macOS accepts an `inout` or pointer capture
  there and `linux-build` does not. Hand the jobs in as a constant and
  collect the answers in a `NIOLockedValueBox` (2026-10-13,
  `running-servers` round 1).
- `ProcessTable.read` (libproc, every pid's fds) takes 2.3 to 2.8 ms
  for 476 processes and 35 listeners on this Mac; the 0.5 s HTTP probe
  is what bounds a read with new listeners (514 ms) (2026-10-13,
  `running-servers` round 1).

- The Linux docker pipe tars `git ls-files`, so a file that is not in
  the index is absent in the container, with no error: `git add` a new
  file before the run. With `--build-tests` the pipe takes about 90 s
  with the cache volume (2026-09-28, `linux-tests-compile` round 2).
- On Linux, one test file with an import that does not resolve (`import
  Darwin`, `import CryptoKit`) fails the whole test target, and swiftc
  repeats that one error against every file in it, with or without
  `-Xswiftc -continue-building-after-errors`. Clear the module-level
  imports first; only then does a count of a target's errors mean
  anything. `KittermProtocolTests` and `KittermScreenTests` compile on
  Linux today (2026-09-28, `linux-tests-compile` round 1).
- The ring leads the socket: the daemon appends a session's output to
  its ring, then batches to clients. An assertion that the ring equals
  a client's stream holds only at a quiet point, so wait for the
  session's last byte, not its first echo (2026-09-23,
  green-ci-again round 3).

- A regex for a git short sha must not require a digit: about one
  7-character sha in a thousand is `a`-`f` alone, and a pattern that
  wants a digit drops it silently (2026-09-23, green-ci-again round 2).
- A fixture loop that makes commits does not sample shas independently:
  commits within the same second share a tree and a time and so repeat
  the same sha. Pin a date (`GIT_COMMITTER_DATE=@<epoch>`) to reach a
  chosen sha instead of looping (2026-09-23, green-ci-again round 2).

- A `SIGPIPE` race in a shell pipeline becomes deterministic when the
  writer's input is larger than the pipe buffer: the writer blocks in
  `write`, the reader exits, and the writer always takes the signal.
  256 KiB was enough. Use it to pin a flake instead of looping
  (2026-09-23, green-ci-again round 1).
- `set -o pipefail` in a wrapper script reports the *writer's* status
  when the reader exits early, so a wrapper that hands stdin on with
  `printf ... | inner` reports 141 rather than the inner's own status.
  A wrapper whose job is to pass a status through does not set
  `pipefail` (2026-09-23, green-ci-again round 1).

- Skipping the Linux build hides a real class of error, not just a slow
  gate. Linux Swift 6.1 rejects concurrency that the macOS toolchain
  accepts. On 2026-09-11 `agent-push` round 2 was green on macOS with 668
  tests and failed CI with `capture of 'change' with non-sendable type
  '() -> (HTTPResponseStatus, String)' in a '@Sendable' closure`. The fix
  was one annotation. A round that touches `Sources/` and skips the Linux
  build should say so and expect that class of failure.
  (2026-09-11, `agent-push` round 2)
- The Linux build runs locally without a bind mount, which is what
  colima's dead sshfs rules out. Pipe the tree in:
  `git ls-files -z | tar -c --null -T - -f - | docker run -i --rm -v
  /tmp/kitterm-linux-cache:/root/.cache swift:6.1 bash -c 'mkdir -p /src
  && tar x -C /src && cd /src && swift build'`. It builds in about 75 s
  with the cache volume. Match the image tag to `.github/workflows/`.
  (2026-09-11, `agent-push` round 2)
- colima's sshfs mount can be dead while the VM is up, so a docker run
  with `-v $PWD:/src` sees an empty directory and the build silently
  tests nothing. Pipe a tar of `HEAD` into the container instead:
  `git archive HEAD | docker run -i ... `. Seen in three rounds across
  two goals on 2026-09-10, so assume it rather than test for it; a colima
  restart is the real fix and is the human's to make.
  (2026-09-10, `daemon-last-words` rounds 1 and 2, `foreman-harness`
  round 2)
- This machine runs near its memory limit: on 2026-09-09 swap was
  7.66 GB of 8 GB used, with a docker VM the largest consumer. A Swift
  build spike is then enough for the kernel to kill the kitterm daemon
  silently, with no crash report, and its launchd `KeepAlive` agent
  restarts it with a new pid and a fresh epoch. Three restarts happened
  that afternoon; each one killed every session. Run one heavy build at a
  time, and commit a crew's work as it lands.
- A live check of the CLI runs `.build/debug/kitterm` (fresh after `swift
  test`), because `swift run` needs `Package.swift` in the cwd.
  `KITTERM_STATE_DIR` isolates the state. (2026-09-08, round 3)
- The Linux docker build re-points `.build/debug` at the Linux tree; the
  next `swift build` restores it. Run it alone, after `swift test`, never
  while a test run shares `.build`. (2026-09-08, rounds 6 and 7)
- The web package manager is pnpm. `npx pnpm@10` re-downloads and hangs;
  run `Web/terminal/node_modules/.bin/{tsc,vite,vitest}`. (2026-09-04)
- `swift test` runs on macOS only; seven test files use `Bundle(for:)`.
  Linux CI runs `swift build`. (2026-09-04)
- A local `swift test` can print one total for each test bundle, and the
  last total covers `KittermCLITests` only: a crew read `Executed 442
  tests` through `tail` and reported it as the full suite, which CI counts
  as 1,617. Read the exit code of `swift test`, not the last total.
  (2026-12-30, `price-current-models`)
- `KittermBench` `TUI-redraw` is flaky when it races shell startup;
  re-run before treating a low byte count as a regression. (2026-09-04)
- `Tests/KittermCLITests/MCPToolsTests.swift` pins the MCP tool count;
  every new tool changes that line. (2026-09-08, round 1)

## Daemon and API

- A new pane reports the folder of the daemon for its first moments, because
  `kitterm-spawn-helper` changes the directory after `posix_spawn`. On
  v0.56.0, 22 of 40 new panes did so at the first `GET /api/sessions`, and 0
  of 40 after one second. A test waits for the folder before it reads `cwd`
  (2026-12-30, PR #227).
- Two `TIOCSWINSZ` writes with no pause between them coalesce into one
  `SIGWINCH` that reports the old size, so a full-screen program repaints
  nothing (0 bytes in 4 runs against an idle `claude` at 120x32). Writes
  2 ms apart and more each deliver a `SIGWINCH` and a full repaint (1685
  bytes each). A repaint-on-attach nudge (shrink one row, restore) uses a
  50 ms gap for margin (2026-10-30, `observer-repaint` round 1, ADR 0006).

- The daemon reads a query with Foundation's `URLComponents.queryItems`
  (RFC 3986), which keeps a `+` as a literal `+`. `URLSearchParams`'s own
  `toString()` form-encodes a space as `+`, so a client that builds a
  query with it sends a path with a space as `+`, and the daemon 404s:
  `GET /api/files?path=/x/Minimal+code+editor&hidden=1` answers 404, the
  same request with `%20` answers 200. The web client's `query.ts`
  (`queryString`) encodes with `encodeURIComponent` instead, so a space
  is `%20` and a literal `+` is `%2B`; the daemon does not change, because
  `kitterm open` sends a literal `+` unencoded (`URLComponents` in
  `KittermMain.swift`) and a daemon that decoded `+` would break `~/c++`.
  (2026-10-25, chore `query-space`, v0.48.0)

- A transcript's last **assistant** line is not near the end of the
  file. Over the 40 newest on 2026-09-18 it sat within 4 KiB in 3 of 40,
  within 64 KiB in 39, and within 256 KiB in 40 — p50 6.8 KiB, p90
  13 KiB, max 101 KiB. The tail is tool results, the `cost-state` line,
  the last prompt and attachments. A search for `"model":"` anywhere in
  the tail matches lines that are not assistant turns and will report a
  short tail as sufficient when it is not.
  (2026-09-18, agent-dashboard round 5)

- `--lan` with no `--trusted-host` grants unauthenticated full access to
  anything that reaches the daemon through a loopback proxy. In
  `AccessPolicy.decide`, an empty `trustedHosts` makes `viaTrustedHost`
  false, the proxy's peer is loopback, and `lanEnabled` skips the
  rejection check, so the branch returns `.allow(.full)`. Behind
  `tailscale serve` that is the whole tailnet, and it defeats the token
  grades and `--agent-control`. Measured: `200` full with `--lan` alone,
  `403 non-loopback Host` with neither flag, `403 missing or invalid
  token` with `--trusted-host` either way. Always pass `--trusted-host`
  behind a proxy. (2026-09-11, `agent-push` round 1)
- `tailscale cert` on macOS runs sandboxed. It writes only inside
  `~/Library/Containers/io.tailscale.ipn.macos/Data` and cannot write an
  absolute path, so every renewal for the daemon's own TLS listener is a
  copy, a `chmod 600` and a restart. `tailscale serve` avoids this
  because `tailscaled` keeps the key. (2026-09-11, `agent-push` round 1)
- `PtySession.foregroundIsShell` is true in three cases, not one: the
  shell reads the terminal, nothing has claimed the tty yet, or the spawn
  helper holds it before it execs the shell. So it is a no-op as a "the
  shell is ready" gate, and `!foregroundIsShell` names any program rather
  than a chosen one. Wait for the program by name, or for
  `inputIsCanonical == false`, whichever the next lines need
  (`Tests/KittermDaemonTests/ForegroundWait.swift`). Measured 2026-09-10
  with a spawn-helper shim that slept 3 s.
- The kernel reports a shell's cwd as a real path, `/private/var/…` on
  macOS; Foundation's `resolvingSymlinksInPath()` keeps `/var/…`, so a
  registered root must go through `realpath(3)`. `Projects.canonicalRoot`
  does. (2026-09-08, round 1)
- `PtySession`'s cwd poll runs only while a controller is attached; a
  detached crew session needs a row-time check against the kernel cwd
  for any poll-driven field. (2026-09-08, round 1)
- A registered root that is a parent of a git checkout swallows that
  checkout's sessions: a registered prefix beats the git walk. A proposal
  to reverse the order is open. (2026-09-08, round 2)
- A hook can name a session id the daemon no longer has: a `claude`
  started before a daemon restart keeps the old `KITTERM_SESSION_ID`, and
  the fleet view then shows an approval with no pane. (2026-09-08)
- A `note` from `post_note` lives only in the 1024-event ring and is lost
  on restart; the round record is the durable copy. (2026-09-08)
- The linger clock reaps an idle shell, not a working session (ADR 0002);
  a forgotten crew session with `claude` in the foreground stays until a
  foreman ends it. (2026-09-04)
- Since v0.22.0 `kitterm upgrade --live` keeps sessions, ids, and the
  event `epoch`; verified again on 2026-09-08 with v0.23.0. (2026-09-07)

## Crew pane

- Claude Code 2.1.358 clears the screen once, at its start, then repaints
  only the cells that change. The oldest visible cell is 346 KiB of output
  back at the median and 3.1 MiB at p99 (208 archived streams), so a render
  of a short tail loses the input box and the status bar. A session with
  over 4 MiB of output can still lose rows: the ring holds no more
  (2026-12-31, PR #233).
- Claude Code 2.1.358 shows no elapsed count on the spinner line for about
  the first 4 s of a turn, and puts a running hook's text before the count.
  It prints `esc to interrupt` in the status bar, unlike 2.1.292
  (2026-12-31, PR #233).
- Each `screen_state` call writes to `~/.kitterm/screen-state.log`, and each
  `unknown` answer replaces the oldest of 50 saved samples. A script that
  polls a pane pushed out every earlier sample. Poll with a scratch
  `KITTERM_STATE_DIR` and `kitterm mcp --port 3418` (2026-12-31, PR #233).
- `agentModel` of a session row needs the kitterm hooks and one answered
  turn; else the field is absent. Seen live for `claude` only
  (2026-12-31, PR #233).
- A pane's login shell sets `PATH` again, so a fake agent that sits first
  on the daemon's `PATH` does not start: the real one does. A real `agy`
  updates itself in the background when it starts (1.5.30 to 1.6.6). For a
  fake agent, give the daemon a `SHELL` wrapper that sets the pane's `PATH`
  last, and run `command -v <agent>` in a pane first (2026-12-30, PR #230).
- On folders new to the agent, `foreman start` found the real trust
  question of `claude` 2.1.358 in 0.55 s and 0.29 s, and of `agy` in 2.59 s.
  `gemini` is not measured (2026-12-30, PR #230).
- A running `claude` reads a changed `SKILL.md` when the skill is invoked
  again, by `/name` and by the Skill tool. Measured on Claude Code 2.1.358
  with one `claude -p --input-format stream-json` process and a scratch
  project skill: turn 1 answered the old token, turn 2 the new one. Not
  measured: the interactive pane, a skill under `~/.claude/skills`, `agy`,
  `gemini` (2026-12-29, `foreman-consistency` round 2).
- In an interactive pane, the Skill call directly after `kitterm skills
  install --agent claude` returned the old text of a skill under
  `~/.claude/skills`, while the file on disk was new. A second call some
  tool calls later returned the new text. Seen once; the cause is not
  measured (2026-12-30, PR #229).
- In auto mode, Claude Code 2.1.358 shows a permission dialog for a
  `bash -c` script that runs `rm`, and the dialog says that it blocks the
  request by itself after about 2 minutes. The crew then went on by itself.
  Give a crew's scratch check as plain commands, with no `bash -c` and no
  `rm` (2026-12-29, `foreman-consistency` round 2).
- `screen_state` answers `trust-dialog` for a pane whose scrollback quotes
  "Yes, I trust this folder", here a `FOREMAN:` message that named the
  option, while the crew waited on its own job. Do not quote a dialog's
  option text in a message to a crew, and read the screen before you act
  on that answer (2026-12-29, `foreman-consistency` round 1, Claude Code
  2.1.358).
- On Claude Code 2.1.330 the `Stop` hook payload carries
  `background_tasks`, one entry per running job (`type` `shell` or
  `monitor`, `status` `running`), and an empty list on the `Stop` after
  the job ends. The idle `Notification` carries `notification_type:
  "idle_prompt"` and came 60 s after `Stop`. The idle notice can also
  arrive after a new turn has started: a crew that got a `FOREMAN:`
  message inside those 60 s read `needs-input` while its spinner ran
  (2026-11-22, chore `own-job-status`, PR #223).
- A crew started with the crew settings file needs a `kitterm` on its
  `PATH` that has `round guard`. The hook is `kitterm round guard ||
  exit 2`, so an older build, or none, refuses every Bash call of the
  crew. With the plain command the hook failed open and a force push
  ran. Check with `kitterm round guard --check` (2026-11-11,
  `one-rule-one-place/rounds/002.md`).
- Claude Code loads `AGENTS.md` whole into every session that starts in
  a repository with no `CLAUDE.md`, and reads it again from the cache on
  every request. At 333 lines and 178 KB it was the larger part of a crew's
  first request: `claude -p` measured 101,664 input tokens at `d3a7711`
  and 36,017 once the specification moved to `docs/`. Keep `AGENTS.md` to
  what an agent cannot read from the code; `AgentsFileTests` holds it to
  200 lines (2026-11-10, `lean-context` round 1).
- A headless Chromium screenshot of the terminal page at
  `device_scale_factor=2` paints no pane text (the canvases stay blank); at
  scale 1 the same page paints. Take the 1200 px and 390 px shots at scale
  1 (2026-10-18, `code-editor` round 1).
- The Python Playwright 1.57 on this machine (`python3 -m playwright`,
  browsers under `~/Library/Caches/ms-playwright`) drives a touch drag with
  a CDP session: `Input.dispatchTouchEvent` `touchStart`, `touchMove` per
  step, `touchEnd` on a `has_touch` context; `page.mouse.click` takes no
  `modifiers` there, so a ⌘-click is `keyboard.down("Meta")`, the click,
  `keyboard.up("Meta")` (2026-10-18, `code-editor` round 1).

- A background `nc -k -l … &` in a test pane reads the tty, gets
  `SIGTTIN` and stops, and a stopped process acts on no `SIGTERM`: two
  `nc` leaked on the first run. Give such a listener `</dev/null` and
  `SIGKILL` it in `tearDown` (2026-10-13, `running-servers` round 1).

- A Sonnet 5 crew ended its turn to wait for PR CI in a background
  shell and posted no `DONE` note; the turn stayed at an empty prompt
  until the foreman's `FOREMAN: continue`. Ask a crew to wait for
  `gh pr checks <N> --watch` in the foreground, then post `DONE`
  (2026-10-12, chore `foreman-protocol`).

- Post a finding in a note **before** the last step, not with it. On
  2026-09-17 a crew lost its whole turn to `API Error: Can't reach the
  API server (ENOTFOUND)` after ten retries over 83 minutes, with
  nothing committed. Two conclusions it had posted first were the only
  thing the respawn inherited, and they saved the round.
  (2026-09-18, agent-dashboard round 2)

- Two concurrent `Bash` calls in one crew turn share one shell and one
  cwd. A `cd` in the first moves the second, and round 5 lost a
  `git add AGENTS.md` to "pathspec did not match". Use an absolute path
  or `git -C <root>`. (2026-09-16, workspace-ledger round 5)
- `node -e "import('./stub.mjs')"` starts the listener and never returns.
  Syntax-check a module with `node --check`.
  (2026-09-16, workspace-ledger round 5)

- A scratch `CLAUDE_CONFIG_DIR` reads "Not logged in": the keychain entry
  is keyed by the config directory. A live check keeps the human's own
  directory and overrides the run with `claude --settings <file>`.
  (2026-09-16, workspace-ledger round 4)
- `disableAllHooks: true` also stops the `statusLine` command, so a run
  with it set produces zero renders. Without it, the human's global Stop
  hook fires to 3418 even from a scratch daemon's session.
  (2026-09-16, workspace-ledger round 4)

- A headless browser will not show a notification permission prompt, and
  `pushManager.subscribe` hangs on it forever. Grant the permission on the
  context instead: `page.context().grantPermissions(['notifications'])`.
  That is one line, and it blocked `agent-push` for three rounds because
  round 1 recorded the obstacle without it. (2026-09-11, `agent-push`
  round 4)
- When a command says something surprising about the repository, check
  the remote before acting on it. On 2026-09-11 a crew concluded that the
  previous round's code lived only on its branch, rebased onto that
  branch, and lost eleven minutes; the round had been squash-merged and
  `git log origin/main --oneline` would have shown it. (2026-09-11,
  `agent-push` round 4)
- A crew that runs `kitterm serve` must still set `KITTERM_STATE_DIR`
  **and** a free port, but a mistake no longer costs the live daemon its
  pid file. `serve` used to write the pid and the port before it bound, so
  a second daemon aimed at `~/.kitterm` clobbered the live daemon's pid
  even when its own bind then failed; `livePid()` read that dead pid,
  deleted the file, and reported "kitterm not running" while the daemon
  served on. That happened three times on 2026-09-10 and the foreman
  repaired the file by hand each time. Fixed on 2026-09-11 in `5c92731`
  (#96): `runDaemon` takes an `onListening` hook and `serve` writes both
  files from it, after the bind. `PidAfterBindTests` pins it with two real
  processes. A losing `serve` now writes nothing and logs `Address already
  in use (errno: 48)`. (2026-09-11, `fix/pid-after-bind`)
- A `serve` that loses the bind still writes one misleading line into the
  state directory's `server.log` first: the previous-run reader runs
  before the bind, so it reports the **live** daemon as a run that "ended
  with no recorded reason". It is only a log line and nothing else acts on
  it, but it is in the file a human reads to diagnose a restart.
  (2026-09-11, `fix/pid-after-bind`)
- An escape byte does not survive an MCP client's JSON string argument,
  and kitterm is not the layer that loses it. Measured 2026-09-10 by
  driving `kitterm mcp` with a hand-written JSON-RPC line into a pane
  running `xxd`: `text` spelled as a JSON escape arrives whole
  (`1b 5b 42`), a raw escape byte makes `JSONSerialization` reject the
  line so the call vanishes with no reply, and a doubly escaped spelling
  types six literal bytes. A client that strips control characters is
  what turns the Down arrow into two ordinary characters. Since round 1
  of `foreman-harness`, `send_input` takes `keys` (`up`, `down`, `left`,
  `right`, `enter`, `escape`, `ctrl-c`); use it for any key, and never
  try to carry a control byte in `text`. This corrects the entry written
  on 2026-09-09, which blamed the bridge.
- A `claude` pane's raw output is not a transcript: Claude Code redraws
  in fragments with cursor moves, so a search of the retained log or the
  output route for a phrase the pane showed finds nothing. Read a pane
  with `read_screen`; post what must be found later as a note.
  (2026-09-09, round 8)
- A fresh `claude` in a folder it has not seen shows the trust dialog
  even when the parent folder is trusted; answer it with one Down arrow
  and Enter in two calls, only when the cwd is a repository the human
  named. (2026-09-09, round 8)
- Since v0.21.1 the daemon types a body into a program in 512-byte pieces
  50 ms apart; before that Claude Code kept only the last read of a fast
  paste (59 of 2104 bytes on 2.1.260). A 64 KiB body takes about 6.5 s.
  Send one prompt in one call; never split it. (2026-09-07)
- Since v0.21.2 a body over 1024 bytes into a cooked reader answers 409;
  Darwin keeps 1024 bytes of a canonical line, Linux 4095. (2026-09-07)
- Since v0.20.0 `send_input` with `enter:true` presses Enter the way the
  reader expects, and `read_screen` marks dim runs `{dim}…{/dim}`; an
  empty Claude Code prompt shows a dim ghost suggestion. (2026-09-04)
- `claude --resume` needs the full transcript UUID; a prefix opens the
  picker, which finds nothing in a worktree cwd. (2026-09-07)
- Claude Code 2.1.292 printed no `esc to interrupt` in any recorded
  turn; a busy turn shows a spinner line or a pending `⏺` tool call
  (2026-10-07, `screen-state` round 1).
- A Sonnet 5 crew posted its PLAN note after it had written the code in
  two rounds running, though the brief asked for it first; check that
  the PLAN note arrived before the crew's first edit (2026-10-07,
  `screen-state` rounds 2 and 3).
- `pen interactive --out <new file>` starts a new `.pen` from an empty
  canvas, and six exports at scale 2 took 12 s; a variable is refused
  as `x`, `y` or a frame width (numbers only), and a horizontal row does
  not wrap, so a line with inline code is broken by hand per width
  (2026-10-16, `markdown-preview` round 2).
- The pen.dev CLI edits a `.pen` file headless, with no desktop window:
  `pen interactive --in <file> --out <file>` takes the same `execute`
  calls as the Pencil MCP, and `save()` writes the file. It does not
  touch Pen's active editor, which another project's crew may hold. A
  PNG `Export` of a 1200 px frame timed out after 55 s in that mode
  (2026-10-08, `value-lifetime`).
- On Claude Code 2.1.322 an idle pane keeps `lastOutputAt` still: a
  detached pane at its prompt did not move it for 584 s. So quiet output
  is a usable stall signal beside the agent's state. This replaces the
  2026-10-08 fact that redraws kept `lastOutputAt` fresh
  (`value-lifetime` round 1). The status bar of 2.1.322 reads
  `· 1 shell, 1 monitor ·` while the crew waits on its own jobs, and can
  show `← 1 agent` with no agent running (2026-11-11,
  `one-rule-one-place/rounds/002.md`). A crew can stop
  on an account's model limit ("You've reached your Fable limit") and wait
  at its prompt with no note; switch the pane with `/model` (2026-10-07,
  `screen-state` round 1). This fact replaces the 2026-10-07 advice to
  watch `lastOutputAt` (pruned 2026-11-10, `lean-context`).
- A Claude Code update of 2026-10-08 held a long `send_input` text in the
  box with "Removed 1 invisible character · review and press Enter to
  send", and the paste's own Enter did not submit it. Read the screen
  after a long `send_input`; on that line, press Enter again
  (`keys: ["enter"]`) (2026-10-09, `value-lifetime` round 2).
- A crew ran `git stash` to revert its fix for a fail-before proof. The
  stash stack is shared by every worktree of the repository, so a pop
  can take another session's entry; use a WIP commit or a second
  worktree for that proof (2026-10-09, `value-lifetime` round 5).
- A key of the touch row that sends bytes overtakes a word that an input
  method still holds; a key press on the terminal's own field does not:
  xterm sends the held word first (`TerminalPane.pressEnter`, seen in
  headless Chromium). From the code, Esc, Tab, Ctrl and the arrows still
  send bytes (2027-01-01, PR #235).
- Headless WebKit has no soft keyboard, and its touch context needs
  `maxTouchPoints` set by hand before `isTouchPrimary()` is true. Simulate
  the keyboard with `--keyboard-height` (2027-01-01, PR #235).

## Fleet view

- The renamed Ultra ($200) Claude plan has no rolling 5-hour cap, so
  Claude Code's statusline stops posting the `five_hour` quota window and
  posts `seven_day` alone every render; measured on this account 2026-11-02,
  `five_hour` last arrived ~48 h ago (reset 48 h past, 1%) while `seven_day`
  came 31 s ago. Round 18's merge keeps a window a post omits, so a removed
  window lingers until a consumer judges it dead; `quotaPanel` now drops a
  window past its reset whose own post is older than its period
  (`agent-dashboard` round 24).

- The human's zsh loads iTerm2's shell integration, which sends OSC 133
  marks but no command line (OSC 633;E), so the daemon cannot name a
  command the human types there; `gh pr list` of this repository takes
  about 2 to 3 s (2026-10-18, `sessions-workflow` round 8).

- `overflow-wrap: anywhere` on a prose container lowers every word's
  min-content width to one character, so a table inside it shrinks its
  auto-sized columns letter by letter (`Sender` stacked one letter per
  line); use `break-word` on the prose and `normal` on `th, td`
  (2026-10-17, `markdown-preview` round 4).

- Photograph a page that lists the repository's own records against the
  real records at least once a goal, not only against a fixture. Every
  test drove two or three goals; the page only failed with eleven, and
  twelve proposal lines from closed goals held the first screen for four
  rounds before round 5's live screenshot showed them. A fixture proves
  the rule; the real tree proves the page.
  (2026-09-16, workspace-ledger round 6)

- A text field under 16 px makes iOS Safari zoom the page on focus, and
  it stays zoomed after blur. The page's other text is 12 and 13 px, so
  `.reply-input` carries 16 px alone. The alternative, a viewport
  `maximum-scale=1`, stops pinch-zoom for every reader on every browser
  and is rejected. (2026-09-16, workspace-ledger round 3)

- A test that builds its fixtures from the current clock proves only what
  is true today. Round 3 shipped a restart line that printed a bare
  "10:35 PM", with a green suite and a real `kill -9` behind it, because
  every test and every screenshot ran on the day the code was written. A
  stamp that can be old carries its date: `archivedFold` already did
  this, and `restartNotice` now does. Drive such a function with a fixed
  reference time, and test the midnight case in both directions.
  (2026-09-11, `daemon-last-words` round 4)
- The two muted text steps cannot carry the pages to 4.5:1 on their own.
  The surfaces are lifted from `--ui-bg` toward `--ui-lift`, so on a theme
  whose foreground sits near the floor, no colour dimmer than the
  foreground clears a lifted surface. Proved by setting both
  `--ui-text-muted` and `--ui-text-faint` to `--ui-text` itself: 32
  pair-and-theme cases still fail. The lever is the surface elevation.
  (2026-09-10, `contrast-tokens` round 2)
- `--ui-text-muted` is 82% of `--ui-text` and `--ui-text-faint` is 72%,
  both mixed toward `--ui-bg`. These are a floor, not a preference: a
  dimmer step drops pairs under 4.5:1 on `solarized-dark`, `synthwave-84`
  and `one-dark`. A brighter step passes more pairs but puts muted above
  body text in rank, which was built, photographed and rejected.
  (2026-09-10, `contrast-tokens` round 2)
- A `.css?raw` import returns an empty string under vitest, because
  vitest's css-disable plugin empties any id that holds `.css?`. A test
  that must read a stylesheet reads it with `node:fs` at test time
  instead. (2026-09-10, `contrast-tokens` round 1)
- The two pages use 45 distinct text-and-background pairs over 150 text
  rules, and 39 of the 45 miss 4.5:1 on at least one bundled theme. All
  17 bundled themes are dark. No text is large by the WCAG definition:
  the largest is the 20 px h1 at weight 600, under the 18.66 px bold
  threshold, so every pair takes 4.5:1 and none takes 3:1.
  (2026-09-10, `contrast-tokens` round 1)
- `sessions.ts` runs on import; page logic goes in a pure module with
  tests (`sessions-model.ts`, `approval-format.ts`). (2026-09-08)
- The page's own contrast pairs are pinned by `theme-contrast.test.ts`
  across every bundled theme; a new element adds its pair in the same
  round. `--ui-text-muted` is under 4.5:1 on 10 of 16 themes at the token
  level. (2026-09-08, rounds 5 and 7)
- A link that opens a served file must be checked on a browser that does
  not render the file's type: `text/markdown` with `nosniff` downloads on
  Chrome and Firefox; the routes serve `text/plain`. (2026-09-09, round 7)

## Foreman

- A foreman from `kitterm foreman start --agent claude` (v0.57.2) ran a
  one-round goal with no help: start to pull request ready in about 2.5
  minutes, and the cleanup after "merged". It used a scratch project, a
  scratch daemon, a bare `origin` on disk and a local script as `gh`. The
  global agent hooks report to 3418, so a scratch project needs hooks for
  the scratch port in its own `.claude/settings.json`. Not tested: a
  repository with CI, `agy`, `gemini`, a failed round (2026-12-31, live test).
- Claude Code 2.1.322 can write its `cost-state` line before the last
  `assistant` line of the session. `TranscriptBill` then reads the bill
  as stale and answers `noCostStateLine`, and no later bill comes once
  the archive ends the pane. In `round-commands` round 2 the bill
  ($3.54, `totalDuration` 957 s) sat one line above the crew's final
  text, written 10 s after the request before it. A retry does not
  help; read the `cost-state` line of the transcript by hand (2026-11-11,
  `round-commands/rounds/002.md`).
- `git merge-tree` proves two branches merge as text, not that the
  result builds. When one PR adds a check, the other PR's new code has
  never met it: PR #168 added `--build-tests` to Linux CI, PR #169
  added a test file without the Linux import guard, both were green,
  and `main` went red after both merged. Rebuild every open branch
  against a new check before merging (2026-09-28,
  `linux-tests-compile` round 3).
- Take a finished item out of `## Queue` when it goes into `## Done`.
  A slug in both sections reads as `pending`, because pending wins over
  done, so a finished task shows unfinished on the page and carries no
  pull request. Two of `green-ci-again`'s three did (2026-09-24).
- Write `PR #N` into the round record's `- Result:` line and into the
  `STATE.md` Done bullet's first line when the pull request opens. The
  fleet view reads the task's pull request from that bullet and the
  round's from that line; a bullet naming only a sha shows no pull
  request on the page. The foreman told another project's foreman this
  and then made the same mistake in five of its own records
  (2026-09-24, after green-ci-again; first recorded 2026-09-20,
  landing-page round 2, and merged with that duplicate 2026-11-10).

- The installed daemon serves `Web/terminal/dist` of this checkout
  (`~/.kitterm/web-root`), so a `vite build` with no `--outDir` swaps the
  live page for the branch's. A floor builds to a scratch directory
  (2026-09-19, round 11).
- A `.pen` file under `design/` is the human's design. The foreman reads
  it, exports its frames, and hands the crew the differences; it never
  edits an approved frame. The designs moved from goal corpora to
  `design/` on 2026-10-05 (`sessions-workflow` round 1). Round 10 of `agent-dashboard` replaced two frames with a
  tracing of the shipped page and the human closed Pen without saving
  (2026-09-18, round 10).
- The Pencil MCP `execute` tool edits the active Pen editor, whatever
  its `filePath` says, and the tools cannot open, create or save a file.
  A crew that copied `dashboard.pen` with `cp` and passed the copy's path
  drew into the open original's buffer. Have the human open or Save As
  the target file in Pen first, then check `get_app_state` names it
  (2026-10-03, `sessions-workflow` round 1).
- Pencil keeps every edit in the editor's buffer until the human saves
  in Pen. A saved file kept the values of line heights bound to a
  variable but lost the binding, and lost a text underline (2026-10-05,
  `sessions-workflow` round 1).
- The LaunchAgent sets no `PATH`, so the daemon runs with
  `/usr/bin:/bin` and finds no Homebrew tool. `PullRequestStatus`
  searches `/opt/homebrew/bin`, `/usr/local/bin` and `~/.local/bin`
  after the daemon's `PATH` (2026-10-05, `sessions-workflow` round 2).
- `DispatchSpecificKey` is not `Sendable` on Linux, so a static key
  fails `linux-build` and passes on macOS; keep it in a `Sendable` box
  (2026-10-05, `sessions-workflow` round 2).
- A daemon started for a screenshot overwrites `~/.kitterm/port` and
  `pid`, and an MCP bridge binds its port once at start, so the
  session's `kitterm mcp` follows the wrong daemon until it reconnects.
  Run a scratch daemon with its own state directory (2026-09-18, round 10).
- Write the `- Cost:` line at collect, or the goal prices at nothing. The
  daily rollup keys on the directory a transcript ran in; a goal is a set
  of round records, not a directory. The line in each record is the only
  join between the two, so a goal whose records carry no line shows no
  cost on the page. The foreman had written none for `workspace-ledger`;
  the four lines were back-filled in `9e38335` and the goal then read
  $55.58. (2026-09-16, workspace-ledger round 5)

- A crew branches from `origin/main`, never from another goal's branch.
  Round 3 branched from `d7439ce` on the capability 1 branch; capability
  1 then merged to `main` as a squash, so the rebase hit an add/add
  conflict on the whole goal package and the round's five-file diff had
  to be re-applied onto `main` on a fresh branch. When an item needs
  another branch's code, the foreman merges that branch first.
  (2026-09-16, workspace-ledger round 3). The foreman cuts the goal's
  branch from `origin/main` in its own worktree; this replaces the
  2026-09-08 rule to commit to the base branch before a round (pruned
  2026-11-10, `lean-context`).

- Gate a merge on the check's conclusion, never on `mergeable`. On
  2026-09-16 the foreman's merge script waited for `mergeable` to read
  `MERGEABLE` and merged #113 while its test job read `fail`, because
  the repository has no branch protection and `mergeable` only means the
  branches combine. `gh pr checks <n>` must show every job `pass` before
  `gh pr merge`. The red test was a live-repository assertion that broke
  the moment `main` moved; it is a smoke test now.
  (2026-09-16, `cost-per-round` round 4). The foreman no longer merges:
  the human does (`LOOP.md`, "The pull request"). The rule holds for
  whoever merges (marked 2026-11-10, `lean-context`).
- A test that pins the real `docs/goals/` output breaks on the next round
  record. The fixture pins the exact table; the live repository gets a
  smoke test. (2026-09-16, `cost-per-round` round 4)
- A plan row that names a token must name everything the token paints. On
  2026-09-11 a row called `--ui-bg-sunken` "the file preview's
  background"; it also paints `.extra-keys`, `.file-picker-header`,
  `.file-picker-hint` and `.intro-logo`, so darkening it changed five
  surfaces and not one. The crew found this itself and gathered the extra
  evidence unprompted, which is what kept the round honest. Grep the
  token before writing the row. (2026-09-11, `contrast-tokens` round 7)
- A round whose job is to move a value until a number passes must first
  set that value to its extreme and count what still fails. Two rounds in
  a row ended by proving their own lever insufficient, and both proved it
  that way in minutes. A recommendation that names a lever should carry
  the number the lever reaches, before the human spends a budget on it.
  (2026-09-11, `contrast-tokens` round 3)
- A round can be recorded as done and then fail review. The loop closes a
  round on a green floor and a clean diff; the human's rule puts the
  review before the merge, which is after the round closes. On 2026-09-10
  round 4 of `foreman-harness` was written up as complete, and two
  reviewers then found four defects in it. Do not treat a round record as
  final until the review returns. (2026-09-10, `foreman-harness` round 5)
- Two blind reviewers are worth their cost on a document change. Both
  found the same hole in a substring check and described it the same way:
  a file can carry the exact marker while stating the rule backwards. One
  wrote the inverted sentence out, the crew used it as an acceptance test,
  and the foreman ran it again against the finished file.
  (2026-09-10, `foreman-harness` round 5)
- A round that needs a change under a path it may not write delivers a
  command, not a description. On 2026-09-10 a crew wrote the patch for
  `docs/goals/LOOP.md` as one `git show ... | sed ... | git apply -C1
  --recount -` line, proved it by running it against a copy in a scratch
  tree and diffing byte for byte, and said plainly it had not run the
  suite green. The foreman ran that one command and the floor went green
  on the first try. (2026-09-10, `foreman-harness` round 4)
- A capability whose deliverable spans the crew's files and a
  foreman-owned file is red at the crew's last commit by construction,
  and the round is not failed. Expect the handoff and read the red floor
  as the handoff. (2026-09-10, `foreman-harness` round 4)
- Before starting a round, read the other open rounds' plan rows and name
  the shared file in the prompt. On 2026-09-10 the foreman gave
  `daemon-last-words` and `contrast-tokens` the same
  `Web/terminal/src/theme-contrast.test.ts` in the same hour. The queue is
  scheduled by the `Updated` date, not by the files a capability names, so
  nothing in the loop catches the collision. The second crew found it
  itself and said so in its first note. (2026-09-10, `daemon-last-words`
  round 3)
- After a round's floor, either send the prompt or record why not. On
  2026-09-10 the foreman spawned a pane, ran its floor, turned to another
  goal, and left it idle for twenty minutes with no task. The loop says
  to commit to the base before the prompt; it never said to send the
  prompt, because that was assumed. (2026-09-10, `foreman-harness`
  round 3)
- `post_note` caps a note at 2048 bytes and cuts what is over rather than
  refusing it, so a crew that reads its own note back sees the truncation
  and posts again. Ask for a note under the cap and say what the cap
  does. (2026-09-10, `daemon-last-words` round 1)
- One crew, one worktree. Two crews in one checkout cut branches from
  whatever `HEAD` happens to be and rebase over each other; on
  2026-09-10 that put one round's commit under another's branch and cost
  a rescue, though nothing was lost. (2026-09-10)
- Never move `HEAD` in a checkout a crew is using. On 2026-09-10 the
  foreman ran a verification build on one crew's branch in the shared
  checkout while a second crew was live; the second crew had made its own
  worktree and lost nothing, but it had cut its branch while `HEAD` sat
  on the first crew's, so its base carried the other round's commit.
  Verify a branch in a worktree of your own, or wait until the crew ends.
- A crew that spawns its own helper session copies the round's four
  labels onto it, so a scan by label counts the helper as a round
  session. Track the id you spawned when you watch a round.
- Never generate machine-wide load on the machine that hosts the crew.
  On 2026-09-09 a round ran `swift test` twenty times under eight `yes`
  processes; the load starved the daemon, its launchd `KeepAlive` agent
  restarted it with a new pid and a fresh epoch, and every crew session
  and its uncommitted work died. Reproduce a race by widening its window
  in a scratch copy of the test, which is deterministic, not by loading
  the machine, which is probabilistic and dangerous.
- Match a process by its executable, never by a bare string. Cleaning up
  that load with a `yes` pattern also matched `ssh -F ...` command lines
  and killed two of the human's `fly ssh console` connections. Use
  `pkill -x <name>` or match on `$11` of `ps` output, and list what will
  die before killing it.
- A foreman wakes only when a background command exits.
  `kitterm foreman watch`, run with `run_in_background`, is that command:
  it exits on a watched crew's note, state change, or exit, or on its
  heartbeat (2026-10-30, PR #208). It replaces the 2026-09-06 shell loop
  that polled `GET /api/sessions` every 10 s (pruned 2026-11-10,
  `lean-context`).
- A review gate on `main...<top>` found one blocking and twenty-two
  should-fix items across four dimensions that five green floors did not;
  four reviewers plus one crew fit the three-session cap two at a time,
  the whole gate in 30 minutes. (2026-09-08, round 5)
- A review session that reads only through `git show <branch>:<path>`
  can share a checkout with a crew that edits another branch.
  (2026-09-08, round 4)
- Deleting a stacked PR's base branch closes the PR and GitHub refuses to
  reopen it until the branch exists again; retarget every remaining PR to
  `main` before the first `--delete-branch`. After `git merge origin/main
  -X ours` into a stacked branch, check `git diff <pre-merge> HEAD` is
  empty: the merge re-adds what the branch deleted. `gh pr edit` fails
  with a Projects (classic) error; `gh api -X PATCH … -F body=@file`
  works. (2026-09-08, merge of rounds 1 to 5)
- The installed `foreman-loop` skill ran three rounds on a fixture goal
  in 10 minutes 21 seconds with no human input and stopped at the budget
  with the digest shape from `LOOP.md`; it left the package uncommitted
  until told. (2026-09-09, round 8)
- `kitterm service install --help` ran the real command: no subcommand
  checked for `--help`, and `DaemonFlags.parse` keeps the flags it knows
  and silently drops the rest, so the command rewrote
  `~/Library/LaunchAgents/com.kitterm.daemon.plist` with `serve --port
  3418` alone and restarted the daemon — `--agent-control` and
  `--retain-logs` were lost and every pane's program died.
  `upgrade --help`, `restart --help`, `stop --help`, and `start --help`
  were the same risk, since none of them checked their own arguments
  either. (2026-10-30, `cli-help`)
