#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif
import Foundation
#if canImport(FoundationNetworking)
// URLSession and friends are a separate module outside Apple's platforms.
import FoundationNetworking
#endif
import KittermDaemon
import KittermProtocol

/// Diagnostics to stderr without touching the `stderr` global, which glibc
/// exposes as a mutable var that Swift 6 refuses to share across concurrency
/// domains. The handle carries no such baggage and behaves the same.
func writeError(_ message: String) {
    FileHandle.standardError.write(Data(message.utf8))
}

@main
enum KittermMain {
    static func main() {
        let args = Array(CommandLine.arguments.dropFirst())
        // Checked before any subcommand runs, so `kitterm service install
        // --help` prints and exits rather than reaching `DaemonFlags.parse`
        // (see `HelpRequest`). No subcommand carries its own section yet, so
        // every topic prints the whole usage.
        if HelpRequest.decide(args) != nil {
            printUsage()
            exit(0)
        }
        guard let command = args.first else {
            printUsage()
            exit(2)
        }

        do {
            switch command {
            case "start":
                let rest = Array(args.dropFirst())
                try DaemonFlags.validate(rest)
                try start(parsePort(rest), flags: DaemonFlags.parse(rest))
            case "stop":
                try stop()
            case "status":
                try status()
            case "restart":
                try restart(args.dropFirst())
            case "open":
                try openShell(at: args.dropFirst().first(where: { !$0.hasPrefix("-") }))
            case "edit":
                try editInBrowser(at: args.dropFirst().first(where: { !$0.hasPrefix("-") }))
            case "service":
                try service(args.dropFirst())
            case "upgrade", "update":
                let rest = Array(args.dropFirst())
                try UpgradeFlags.validate(rest)
                try upgrade(restartAfter: rest.contains("--restart"), live: rest.contains("--live"))
            case "integrate":
                // Snippet only, nothing else on stdout — it is made for piping:
                //   kitterm integrate >> ~/.zshrc
                //   kitterm integrate bash | ssh vm 'cat >> ~/.bashrc'
                switch args.dropFirst().first ?? "zsh" {
                case "zsh":
                    print(ShellIntegration.zsh, terminator: "")
                case "bash":
                    print(ShellIntegration.bash, terminator: "")
                case let shell:
                    throw CLIError.usage("kitterm integrate [zsh|bash] — no snippet for \(shell)")
                }
            case "hooks":
                try HooksCommand.run(args.dropFirst())
            case "token":
                try tokenCommand(args.dropFirst())
            case "project":
                try ProjectCommand.run(args.dropFirst())
            case "goal":
                try GoalCommand.run(args.dropFirst())
            case "archive":
                try ArchiveCommand.run(args.dropFirst())
            case "screen-state":
                try ScreenStateCommand.run(args.dropFirst())
            case "foreman":
                try ForemanCommand.runFromCommandLine(args.dropFirst())
            case "round" where args.dropFirst().first == "guard":
                exit(RoundGuard.run(
                    Array(args.dropFirst(2)), input: { FileHandle.standardInput.readDataToEndOfFile() },
                    out: { print($0) }, err: { writeError($0 + "\n") }
                ))
            case "round":
                try RoundCommand.run(args.dropFirst())
            case "skills":
                try SkillsCommand.run(args.dropFirst())
            case "statusline":
                try StatuslineCommand.run(args.dropFirst())
            case "identity":
                try SigningIdentity.command(args.dropFirst())
            case "version", "--version", "-v":
                print(installedVersion() ?? "dev")
            case "serve":
                // Internal: foreground daemon process, exec'd by launchd and
                // by a live takeover. Deliberately not `DaemonFlags.validate`
                // — a daemon that refused to boot on a flag from an older
                // plist would be worse than one that silently ignores it.
                try serve(port: parsePort(args.dropFirst()), flags: DaemonFlags.parse(args))
            case "mcp":
                // Stdio MCP server for a foreman agent. Proxies the HTTP API of
                // the running daemon; `--port` overrides the discovered port.
                let port = parsePortFlag(args.dropFirst()) ?? readPort() ?? KittermConstants.defaultPort
                MCPBridge.run(port: port)
            default:
                writeError("Unknown command: \(command)\n")
                printUsage()
                exit(2)
            }
        } catch let error as CLIError {
            if case .unknownOption = error {
                writeError("\(error.localizedDescription)\n")
                exit(2)
            }
            writeError("error: \(error.localizedDescription)\n")
            exit(1)
        } catch {
            writeError("error: \(error.localizedDescription)\n")
            exit(1)
        }
    }

    /// `kitterm token create|list|revoke` — named persistent LAN tokens.
    /// Only hashes are stored; the plaintext prints once on stdout (pipeable)
    /// with guidance on stderr. Revocation applies to a running daemon on its
    /// next request (the store reloads on file change).
    private static func tokenCommand<S: Sequence>(_ args: S) throws where S.Element == String {
        let array = Array(args)
        switch array.first {
        case "create":
            guard let name = array.dropFirst().first(where: { !$0.hasPrefix("-") }) else {
                throw CLIError.usage("usage: kitterm token create <name> [--watch]")
            }
            guard TokenStore.isValidName(name) else {
                throw CLIError.usage(
                    "invalid token name \"\(name)\" (letters, digits, . _ -, ≤\(TokenStore.maxNameLength) chars)"
                )
            }
            var tokens = TokenStore.load()
            guard !tokens.contains(where: { $0.name == name }) else {
                throw CLIError.usage("token \"\(name)\" already exists — revoke it first")
            }
            let grade: TokenGrade = hasFlag("--watch", array) ? .watch : .full
            let token = TokenStore.generate(grade: grade)
            tokens.append(
                NamedToken(name: name, hash: TokenStore.hash(token), grade: grade, created: Date())
            )
            try TokenStore.save(tokens)
            print(token)
            let hint = grade == .watch
                ? "watch-only: can observe sessions and read the API, never type or take control"
                : "full access"
            FileHandle.standardError.write(Data("""
            token "\(name)" created (\(hint)).
            Shown once — only its hash is stored. Use on another device:
              http://<lan-ip>:<port>/sessions?token=\(token)
            Revoke anytime with: kitterm token revoke \(name)

            """.utf8))
        case "list":
            let tokens = TokenStore.load()
            if tokens.isEmpty {
                print("no named tokens — create one with: kitterm token create <name> [--watch]")
                return
            }
            let formatter = ISO8601DateFormatter()
            for token in tokens.sorted(by: { $0.created < $1.created }) {
                let created = token.created == .distantPast
                    ? "-"
                    : formatter.string(from: token.created)
                print("\(token.name)\t\(token.grade.rawValue)\t\(created)")
            }
        case "revoke":
            guard let name = array.dropFirst().first(where: { !$0.hasPrefix("-") }) else {
                throw CLIError.usage("usage: kitterm token revoke <name>")
            }
            var tokens = TokenStore.load()
            guard tokens.contains(where: { $0.name == name }) else {
                throw CLIError.usage("no token named \"\(name)\" (see: kitterm token list)")
            }
            tokens.removeAll { $0.name == name }
            try TokenStore.save(tokens)
            print("revoked \"\(name)\" — applies to a running daemon immediately")
        default:
            throw CLIError.usage("usage: kitterm token create <name> [--watch] | list | revoke <name>")
        }
    }

    private static func printUsage() {
        print(
            """
            kitterm — Mac loopback terminal daemon

            Usage:
              kitterm --help | -h | help
                                      # this usage; works after any command too
              kitterm start [--port PORT] [--lan] [--record] [--agent-control]
                            [--trusted-host NAME] [--tls-cert FILE --tls-key FILE [--tls-port PORT]]
              kitterm stop
              kitterm status
              kitterm restart [same flags as start]
              kitterm open [PATH]     # browser shell in PATH (default: cwd)
              kitterm edit [PATH]     # the editor page for a file or a folder (default: cwd)
              kitterm service install [daemon flags]
              kitterm service uninstall | status
              kitterm service sync    # rewrite the plist from this build, no restart
              kitterm upgrade [--live | --restart]
                                      # install the latest release; --live takes
                                      # over in place (panes keep running),
                                      # --restart restarts the daemon (drops panes)
              kitterm integrate [zsh|bash]
              kitterm hooks [--agent claude|gemini|agy] | install [--agent agy|gemini] [--dir DIR] | relay [--port N]
                                      # agent hook config, Antigravity/Gemini installer, or command-hook relay
              kitterm mcp             # stdio MCP server: the foreman toolset
              kitterm token create <name> [--watch] | list | revoke <name>
              kitterm project add <path> [--name NAME] [--knowledge DIR] | list | remove <id>
              kitterm project init <path> [--name NAME] [--knowledge DIR] [--refresh]
                                      # write docs/goals/LOOP.md and facts.md, then add;
                                      # --refresh rewrites an unedited LOOP.md from the template
              kitterm goal new <path> <slug> [--knowledge DIR]
                                      # write docs/goals/<slug>/ from the template
              kitterm goal list <path> [--knowledge DIR]
                                      # one line per goal folder: slug and status
              kitterm goal cost <path> [<slug>] [--knowledge DIR] [--json]
                                      # the ledger: dollars, tokens, wall-clock per round
              kitterm archive cost <id> [--line | --json]
                                      # an archived session's bill, no daemon needed:
                                      # the round record's `- Cost:` line, or the
                                      # bill as GET /api/archives/<id>/cost gives it
              kitterm screen-state stats [--days N] [--json]
                                      # count per state and the unknown share from
                                      # ~/.kitterm/screen-state.log, no daemon needed
              kitterm screen-state capture on|off|status
                                      # keep each unknown screen in
                                      # ~/.kitterm/screen-unknown/ (local only, 0600)
              kitterm screen-state samples [--print N] [--json] [--clear]
                                      # list the captured screens, print one, or
                                      # remove them all
              kitterm foreman start SCOPE [--agent agy|gemini|claude] [--port N] [--json]
                                      # open one pane for a foreman of the
                                      # scope directory and start the agent
              kitterm foreman catch-up [--scope PATH] [--json]
                                      # what a new foreman reads first, for one
                                      # scope (default: the working directory)
              kitterm foreman watch --session ID [--session ID ...]
                                      [--since N] [--epoch ID] [--heartbeat S]
                                      [--timeout S] [--port N] [--quiet-working] [--json]
                                      # block on the event feed; exit on the
                                      # first matching event, a heartbeat, or
                                      # an epoch change; run it in the
                                      # background, it does not daemonize
              kitterm round open ROOT SLUG --task ITEM [--chore] [--title T]
                                      [--body B] [--knowledge DIR] [--port N] [--json]
                                      # the branch, the worktree, the draft PR,
                                      # the queue line and the crew session of
                                      # one round; no claude, no prompt
              kitterm round close ROOT SLUG [--chore] [--commit] [--no-checks]
                                      [--decision done|failed|propose] [--round N]
                                      [--bill-timeout S] [--foreman-session ID]
                                      [--knowledge DIR] [--port N]
                                      # archive the round's sessions, read their
                                      # bills, write rounds/NNN.md and STATE.md
              kitterm round guard [--check]
                                      # the PreToolUse hook of a crew session:
                                      # refuses a push to the base branch, a
                                      # force push, kitterm start|stop|restart
              kitterm skills install [--agent agy|gemini|claude] [--dir DIR] | list
                                      # write the foreman skills into ~/.gemini/config/skills (default), ~/.gemini/skills, or ~/.claude/skills
              kitterm skills check|update [--agent agy|gemini|claude] [--dir DIR]
                                      # name each installed skill file as current, behind, edited
                                      # or missing; update rewrites the files that are behind
              kitterm statusline install [--agent claude|agy] [--dir DIR] | print [--agent claude|agy]
                                      # wrap Claude Code or Antigravity CLI statusline so it posts
                                      # the quota (and agy tool confirmations) to the daemon
              kitterm identity [status|setup|sign]
              kitterm version

            identity gives the binaries a stable local signing identity, so
            macOS file-access grants (Full Disk Access included) survive
            upgrades instead of dying with each release's ad-hoc hash. setup
            runs once; every later install re-signs automatically.

            start runs the daemon under launchd for this login session, so panes
            are attributed to kitterm rather than to whichever terminal launched
            it — that attribution decides which app macOS names in file-access
            prompts, and which app the resulting grant belongs to.
            service install makes the same job persist across logins.

            --lan binds all interfaces; non-loopback clients need a token:
            the ephemeral one printed at start (~/.kitterm/token), the
            watch-only one (~/.kitterm/token-watch, observers who can never
            type or take control), or a named token from `kitterm token`
            (hashed, persistent, revocable without restart). --lan needs
            --trusted-host: without one a proxy on loopback would inherit
            full access with no token, so the daemon refuses to start.
            --tls-cert/--tls-key add an encrypted listener on PORT+1 (or
            --tls-port) for other devices, while the plain listener stays on
            loopback. Bring a real certificate — `tailscale cert <name>` is
            free and publicly trusted; kitterm never generates one.
            --trusted-host NAME lets the daemon answer to a public name behind
            a reverse proxy or on an overlay network (repeatable). Those
            requests are treated as remote: they must present a token, so the
            proxy cannot become an unauthenticated way in.
            --record writes each session to ~/.kitterm/recordings/*.cast
            (asciinema v2 — replay with `asciinema play`).
            --agent-control enables POST /api/sessions/<id>/input, letting any
            client the access policy admits type into any shell as your user.

            integrate prints shell integration for shells without native
            OSC 133 marks. Local: kitterm integrate >> ~/.zshrc
            Remote VM/container: kitterm integrate bash | ssh vm 'cat >> ~/.bashrc'

            hooks prints agent hook config so session status and permission
            prompts reach /sessions. For Gemini CLI, run `kitterm hooks install
            --agent gemini` to merge `kitterm hooks relay` into
            ~/.gemini/settings.json (or `kitterm hooks --agent gemini` to print
            it). For Claude Code, merge `kitterm hooks` into
            ~/.claude/settings.json.

            mcp is a stdio MCP server that hands a coding agent the "foreman"
            toolset — spawn and name crew sessions, watch their typed states,
            send input, wait on the event feed, post notes. It needs
            --agent-control on the daemon for the tools that drive shells.
            Register it once:
              Gemini CLI:  gemini mcp add kitterm kitterm mcp
              Claude Code: claude mcp add kitterm -- kitterm mcp

            project registers a directory in ~/.kitterm/projects.json, so
            /sessions groups its shells under one card (a registered root,
            else the nearest .git; see docs/http-api.md "Projects"). project init
            also writes the project files of the goal loop (LOOP.md and
            facts.md, from examples/goals/) into --knowledge, default
            docs/goals, and never overwrites a file. With --refresh it
            rewrites LOOP.md alone, only when the file is still one of the
            template's versions; a file edited by hand is refused.

            goal new writes one goal folder, <knowledge>/<slug>/, from the
            template under examples/goals/goal/ (goal.md, plan.md, STATE.md,
            corpus/, rounds/) with the slug in STATE.md; it refuses an
            existing folder. goal list prints each goal folder's slug and
            the Status line of its STATE.md, active first. goal cost prints
            the ledger per goal and per round from the round records and
            the archives under ~/.kitterm (KITTERM_STATE_DIR): dollars,
            tokens by kind, the cache-read share of input, wall-clock, tests
            added, files changed from git, the decision and the PR, with
            totals per goal; --json prints the same numbers unrounded. None
            needs the project registered.

            foreman start opens one pane named foreman in the scope
            directory, with the labels crew:foreman and scope:<real path>,
            and types the line that starts the agent (default agy) on the
            foreman-loop skill. It prints the session id, the scope and the
            pane's URL. It then reads the pane's screen for 10 s at most and
            types nothing: when the agent asks whether it can trust the
            folder, one more line says that the agent waits for your answer
            in the pane; when the pane shows no known agent screen in that
            time, one more line says so. The pane is open in both cases and
            the exit code is 0. It opens nothing and exits 1 when a live foreman
            holds the scope, a directory above it or a directory under it,
            when the scope is not a directory or cannot be a label value
            (no space), or when the daemon does not answer or runs with no
            --agent-control.

            foreman catch-up prints the work of the foreman before this one,
            for the projects whose root is the scope directory or under it:
            the predecessor (the newest live or archived session labelled
            crew:foreman whose scope: label, else whose cwd, is in the scope)
            with its note and the last assistant message of its transcript;
            each project's goals that are not done; the live sessions with a
            goal: label; and the worktrees under .claude/worktrees/. It
            prints nothing from outside the scope and writes nothing. The
            files need no daemon; when the daemon does not answer, one line
            says so and the live sessions are left out.

            foreman watch blocks on GET /api/events (a Swift HTTP client,
            like catch-up: no curl, no new route) and exits the moment an
            event for one of its --session ids is a note, an agent.status
            of any kind, an approval.pending, a command.failed, or a
            session.exited/removed, printing it; it also exits on a
            heartbeat (default 1200s, no match within it) or on a daemon
            epoch change (or a pruned cursor), printing that marker
            instead, and always prints the next since/epoch cursor to
            resume from. With no --since it starts at the current head, so
            nothing already posted is replayed. --quiet-working skips an
            agent.status whose status is working. --port overrides the port
            file, for a scratch daemon. It exits non-zero when the
            daemon does not answer. It blocks for the run, so it is the one
            command in this list meant to run in the background
            (run_in_background) rather than to finish and return; it never
            daemonizes itself.

            round open does every step of a round before the crew's prompt.
            It refuses while a session that has not exited carries
            crew:SLUG, and it refuses the slug foreman, which names a
            foreman's own pane. It then takes the base branch (origin/HEAD, else main,
            else master), the branch goal/SLUG (chore/SLUG with --chore) from
            origin/BASE, and the worktree ROOT/.claude/worktrees/SLUG. The
            round is the highest rounds/NNN.md of the goal folder plus one,
            and the item must be under ## Queue of its STATE.md. With no open
            pull request for the branch, it commits the queue line, pushes,
            and runs gh pr create --draft. It writes ", round R, PR #N." on
            the queue line, commits and pushes, and spawns one shell session
            in the worktree with the labels crew, goal, round, task and pr.
            It prints the session id, the worktree, the branch, the pull
            request number, the round and the base sha (the worktree's HEAD);
            --json prints one object. Each step reuses what exists, so a
            second run after a failure continues. A failure names its step
            and what already exists, and exits 1. It never merges,
            force-pushes or marks a pull request ready.

            round close does every step after the crew's DONE note that needs
            no judgment. The round is --round, else the round: label of the
            live sessions with crew:SLUG, else of the newest archive with it.
            It archives each live session with crew:SLUG and round:R, then
            reads each bill as `kitterm archive cost` does, again every 2 s
            until all read or --bill-timeout ends (default 60); a session
            still without one gets "- Cost: none recorded (<reason>)". It
            writes rounds/NNN.md once: the header (Started is the first
            timestamp of the earliest session's transcript, Ended is now),
            one Cost line per session, one "- Foreman:" line, and the six
            sections. The Foreman line prices the turns between Started and
            Ended in the transcript of KITTERM_SESSION_ID, or of
            --foreman-session. Each section holds the marker line
            "[foreman writes this]", and Floor holds two (before:, after:);
            replace each one. It updates Round, Rounds total and Updated in
            STATE.md and files the item by --decision: done (the default)
            moves it to ## Done, failed to ## Failures, propose leaves it
            under ## Queue. A later run keeps what the first run filed.
            --commit refuses while a marker remains, and, for a done round,
            while gh pr checks on the pull request is not green (--no-checks
            skips that for a repository with no CI), then commits the goal folder once and
            pushes, never with force. --chore writes chores/<ISO date>-SLUG.md with
            the marker, the model, the PR and the cost, and no record. It
            prints the file, the round, the sessions and the marker count.
            It never merges, marks a pull request ready, or runs a floor.

            skills install writes the reference foreman skills under
            examples/foreman/ (foreman-loop, review-crew, triage) to
            <dir>/<name>/SKILL.md, and prints one line per file: wrote,
            updated, or unchanged. --agent picks the variant, which starts
            crews with that agent, and the default directory: agy (the
            default) ~/.gemini/config/skills, gemini ~/.gemini/skills,
            claude ~/.claude/skills. --dir alone writes the agy variant.
            skills list prints each skill's name and description.
            skills check writes nothing and prints one line per installed
            file: current, behind (a text an older kitterm wrote), edited or
            missing, then the path. With no --agent and no --dir it covers
            each of the three default directories that holds a kitterm skill.
            --dir alone takes the agent whose default directory it is; for
            any other directory check and update exit 2 and ask for --agent.
            skills update rewrites each behind file, leaves an edited file
            and names it, and installs no skill that is missing. A symlink,
            or a file that cannot be read, reads edited with the reason:
            update never writes one. A write that fails prints failed, the
            path and the reason; the run goes on and then exits 1. kitterm
            upgrade runs the new build's skills update after the installer.

            Session profiles (~/.kitterm/profiles.json) name connect commands
            run at session start — open /?profile=<name> or use /sessions:
              { "profiles": [ { "name": "vm", "command": "ssh dev-vm" } ] }

            Default port: \(KittermConstants.defaultPort)
            State: ~/.kitterm/{pid,port,server.log}
            Browser: http://kitterm.localhost:<port>/ (after Web/terminal build)
            """
        )
    }

    private static func hasFlag<S: Sequence>(_ flag: String, _ args: S) -> Bool
    where S.Element == String {
        args.contains(flag)
    }

    /// `--trusted-host <name>` (repeatable, or `--trusted-host=<name>`): the
    /// public names this daemon answers to behind a proxy or on an overlay
    /// network. Requests naming one are treated as remote and need a token.
    /// `--name value` or `--name=value`.
    static func parseOption<S: Sequence>(_ name: String, _ args: S) -> String?
    where S.Element == String {
        let array = Array(args)
        for (index, arg) in array.enumerated() {
            if arg == name, index + 1 < array.count, !array[index + 1].hasPrefix("--") {
                return array[index + 1]
            }
            if arg.hasPrefix("\(name)=") {
                let value = String(arg.dropFirst(name.count + 1))
                if !value.isEmpty { return value }
            }
        }
        return nil
    }

    static func parseTrustedHosts<S: Sequence>(_ args: S) -> Set<String>
    where S.Element == String {
        var hosts: Set<String> = []
        let array = Array(args)
        var i = 0
        while i < array.count {
            if array[i] == "--trusted-host", i + 1 < array.count, !array[i + 1].hasPrefix("--") {
                hosts.insert(array[i + 1])
                i += 2
                continue
            }
            if array[i].hasPrefix("--trusted-host=") {
                let value = String(array[i].dropFirst("--trusted-host=".count))
                if !value.isEmpty { hosts.insert(value) }
            }
            i += 1
        }
        return hosts
    }

    /// `--port` if the caller gave one, else nil — so a command can fall back
    /// to the running daemon's discovered port rather than the default.
    private static func parsePortFlag<S: Sequence>(_ args: S) -> Int? where S.Element == String {
        let array = Array(args)
        var i = 0
        while i < array.count {
            if array[i] == "--port", i + 1 < array.count, let value = Int(array[i + 1]) {
                return value
            }
            if array[i].hasPrefix("--port="), let value = Int(array[i].dropFirst(7)) {
                return value
            }
            i += 1
        }
        return nil
    }

    private static func parsePort<S: Sequence>(_ args: S) -> Int where S.Element == String {
        var port = KittermConstants.defaultPort
        let array = Array(args)
        var i = 0
        while i < array.count {
            if array[i] == "--port", i + 1 < array.count, let value = Int(array[i + 1]) {
                port = value
                i += 2
                continue
            }
            if array[i].hasPrefix("--port="), let value = Int(array[i].dropFirst(7)) {
                port = value
            }
            i += 1
        }
        return port
    }

    private static func serve(port: Int, flags: DaemonFlags) throws {
        try DaemonPaths.ensureStateDirectory()
        redirectLogs(to: DaemonPaths.logFile)

        // `--takeover <dir>` is how a daemon that exec'd this one hands its
        // sessions over (`docs/live-upgrade.md`). The argv after `serve`
        // is what this process gives its own successor, less that pair.
        let arguments = Array(CommandLine.arguments.dropFirst())
        let takeover = TakeoverOptions(
            adoptFrom: parseOption("--takeover", arguments).map { URL(fileURLWithPath: $0, isDirectory: true) },
            stateDirectory: DaemonPaths.takeoverDirectory,
            relaunchArguments: arguments
        )
        // `pid` and `port` are claimed only once this process holds the
        // port. A second `serve` on the same state directory loses the bind
        // and exits, and the files must still name the daemon that won —
        // `livePid()` deletes a pid file that names a dead process, after
        // which `kitterm stop` cannot find the daemon that is serving. A
        // takeover successor is the same pid (`exec`), so it rewrites the
        // same values. Best-effort: a daemon that cannot write them still
        // serves; the log says so, and `stop` then needs the pid by hand.
        try runDaemon(config: flags.daemonConfig(port: port), takeover: takeover) {
            let pid = ProcessInfo.processInfo.processIdentifier
            do {
                try "\(pid)".write(to: DaemonPaths.pidFile, atomically: true, encoding: .utf8)
                try "\(port)".write(to: DaemonPaths.portFile, atomically: true, encoding: .utf8)
            } catch {
                writeError("kitterm: could not write pid/port files: \(error.localizedDescription)\n")
            }
        }
    }

    /// Both listeners, labelled, after a successful start.
    private static func printListeners(port: Int, flags: DaemonFlags) {
        print("Local:  http://kitterm.localhost:\(port)/  (loopback only)")
        if let tlsPort = try? flags.tlsConfig(port: port)?.port {
            let host = flags.trustedHosts.sorted().first ?? "<your-host>"
            print("Remote: https://\(host):\(tlsPort)/  (TLS)")
            if flags.trustedHosts.isEmpty {
                print("        add --trusted-host <name-on-your-certificate> so share links are correct")
            }
            if let token = awaitToken() {
                print("Token:  \(token)")
            }
        }
    }

    /// `kitterm restart` — restarts whichever mechanism owns the daemon.
    private static func restart<S: Sequence>(_ args: S) throws where S.Element == String {
        let array = Array(args)
        try DaemonFlags.validate(array)
        // The daemon reads a restart and a stop as the same SIGTERM, so say
        // which this is before anything signals (`StopIntent`): the stop path
        // reads the file once, for this pid alone, and records `restarted`.
        // No live pid means nothing to restart, and a start is not a restart.
        if let pid = livePid() {
            StopIntent.write(.restarted, pid: pid, to: DaemonPaths.stopIntentFile)
        }
        // Only the login agent's plist is configuration of record. A session job
        // from `kitterm start` is not — restarting it with new flags just
        // rewrites it, which is what it did before launchd owned the daemon.
        // A moved state directory is a separate daemon, never the service's,
        // so it takes the stop-and-start path as `stop` and `start` do.
        if !DaemonPaths.isStateDirectoryOverridden, loginAgentInstalled(), serviceLoaded() {
            // The service's plist is the configuration of record; restarting
            // with different flags must go through `service install`.
            guard array.isEmpty else {
                throw CLIError.serviceFailed(
                    action: "restart",
                    detail: "the kitterm service manages the daemon; to change flags run: kitterm service install \(array.joined(separator: " "))"
                )
            }
            // A plist this build refuses would come back as a KeepAlive loop
            // with the refusal in server.log; say it here instead.
            if let arguments = installedServiceArguments() {
                _ = try DaemonFlags.parse(arguments).validatedTrustedHosts()
            }
            // kickstart restarts the process against the definition launchd is
            // already holding, so a plist the installer rewrote since bootstrap
            // would survive a restart untouched — which is exactly how a daemon
            // kept coming back at background QoS after the fix was installed.
            // Reload the job outright when the two disagree. Restart drops
            // panes either way, so this costs nothing extra beyond a bootout.
            if let stale = staleLoadedSpawnType() {
                print("the service is loaded as \(stale) but its plist now says \(plistProcessType);")
                print("reloading the job so the file takes effect")
                _ = launchctl(["bootout", "gui/\(getuid())/\(serviceLabel)"])
                waitForServiceUnloaded()
                // Clear persisted disabled state, or bootstrap fails with 119.
                _ = launchctl(["enable", "gui/\(getuid())/\(serviceLabel)"])
                let reload = launchctl(["bootstrap", "gui/\(getuid())", launchAgentPlist.path])
                guard reload.status == 0 else {
                    throw CLIError.serviceFailed(
                        action: "launchctl bootstrap",
                        detail: reload.output.isEmpty ? "launchctl exited \(reload.status)" : reload.output
                    )
                }
            } else {
                let result = launchctl(["kickstart", "-k", "gui/\(getuid())/\(serviceLabel)"])
                guard result.status == 0 else {
                    throw CLIError.serviceFailed(
                        action: "launchctl kickstart",
                        detail: result.output.isEmpty ? "launchctl exited \(result.status)" : result.output
                    )
                }
            }
            let port = readPort() ?? KittermConstants.defaultPort
            let deadline = Date().addingTimeInterval(3)
            while Date() < deadline {
                if isHealthy(port: port) {
                    print("kitterm service restarted (port \(port))")
                    return
                }
                Thread.sleep(forTimeInterval: 0.05)
            }
            throw CLIError.serviceFailed(
                action: "restart",
                detail: "service restarted but the daemon is not healthy on port \(port); see ~/.kitterm/server.log"
            )
        }
        try stop(ignoreMissing: true)
        try start(
            parsePort(array),
            flags: DaemonFlags.parse(array)
        )
    }

    private static func start(
        _ port: Int,
        flags: DaemonFlags,
        openBrowser: Bool = true
    ) throws {
        // Validate here, in the terminal the user is looking at: `serve`
        // redirects its own output to ~/.kitterm/server.log, so a bad flag or
        // an unreadable certificate would otherwise fail invisibly and only
        // surface as "daemon exited before becoming healthy".
        if let tls = try flags.tlsConfig(port: port) {
            _ = try tls.makeSSLContext()
        }
        _ = try flags.validatedSessionLinger()
        _ = try flags.validatedTrustedHosts()
        try DaemonPaths.ensureStateDirectory()
        if let existing = livePid() {
            print("kitterm already running (pid \(existing), port \(readPort() ?? port))")
            return
        }
        // The override means a deliberately separate daemon, which is not a
        // competitor for the service's port and must not be refused on its
        // behalf.
        if !DaemonPaths.isStateDirectoryOverridden, loginAgentInstalled(), serviceLoaded() {
            // The login agent owns the daemon (it may be mid-respawn right now);
            // a competitor would just fight it for the port.
            throw CLIError.serviceFailed(
                action: "start",
                detail: "the kitterm service manages the daemon; use `kitterm restart`, `kitterm service install` to reconfigure, or `kitterm service uninstall` to remove it"
            )
        }

        if let occupant = portListenerDescription(port: port) {
            throw CLIError.portInUse(port: port, occupant: occupant)
        }

        let executable = try serviceExecutablePath(action: "start")
        // launchd, not this shell — see bootstrapSessionJob for why the parent
        // decides what every pane's file-access prompts are attributed to.
        var detached: Process?
        #if canImport(Darwin)
        // Rooting a scratch daemon at the shared launchd label would boot out
        // the installed one first. A moved state directory says this is not
        // that daemon, so it runs detached instead — no warning, because here
        // detached is the intended mode rather than a fallback.
        if DaemonPaths.isStateDirectoryOverridden {
            detached = try spawnDetached(executable: executable, port: port, flags: flags)
        } else {
            do {
                try bootstrapSessionJob(executable: executable, port: port, flags: flags)
            } catch {
                // No gui domain to bootstrap into (a plain ssh login). Starting
                // anyway beats refusing, but this is exactly the case that leaks the
                // caller's identity into every pane, so it must not pass silently.
                writeError("warning: could not start under launchd: \(error.localizedDescription)\n")
                writeError("         falling back to a daemon detached from this shell. It keeps this\n")
                writeError("         session's file-access identity, so macOS prompts for panes will\n")
                writeError("         name the launching app rather than kitterm.\n")
                detached = try spawnDetached(executable: executable, port: port, flags: flags)
            }
        }
        #else
        // There is no launchd to bootstrap into, so detached is not a fallback
        // here — it is the only mode, and the identity caveat above is a macOS
        // concern. Warning about it would be noise on every container start.
        detached = try spawnDetached(executable: executable, port: port, flags: flags)
        #endif

        // Wait briefly for health.
        let deadline = Date().addingTimeInterval(3)
        var healthy = false
        while Date() < deadline {
            if isHealthy(port: port) {
                healthy = true
                break
            }
            Thread.sleep(forTimeInterval: 0.05)
        }

        if !healthy {
            if let occupant = portListenerDescription(port: port) {
                throw CLIError.portInUse(port: port, occupant: occupant)
            }
            throw CLIError.daemonExited
        }

        // `serve` writes the pid file itself; the launchd job has no other pid to
        // fall back on, so only the detached path fills a gap here.
        if livePid() == nil, let detached {
            try "\(detached.processIdentifier)".write(
                to: DaemonPaths.pidFile,
                atomically: true,
                encoding: .utf8
            )
            try "\(port)".write(to: DaemonPaths.portFile, atomically: true, encoding: .utf8)
        }

        let pidNote = (livePid() ?? detached?.processIdentifier).map { " (pid \($0))" } ?? ""
        let plainlyExternal = flags.lan && flags.tlsCert == nil
        print("kitterm started on \(plainlyExternal ? "0.0.0.0" : KittermConstants.defaultHost):\(port)\(pidNote)")
        if flags.tlsCert != nil {
            printListeners(port: port, flags: flags)
            if flags.lan {
                print("(--lan is redundant with TLS: plaintext stays on loopback)")
            }
        } else if flags.lan {
            printLANAccess(port: port)
        }
        if !flags.trustedHosts.isEmpty, flags.tlsCert == nil {
            printProxyAccess(port: port, hosts: flags.trustedHosts)
        }
        if openBrowser {
            openBrowserIfPossible(port: port)
        }
    }

    /// The command line of a live process, `ps -o args=`, split on blanks;
    /// nil when `ps` answers nothing. Every daemon flag is blank-free, so the
    /// split is exact for the one caller, `upgrade`.
    static func processArguments(pid: pid_t) -> [String]? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/ps")
        process.arguments = ["-o", "args=", "-p", "\(pid)"]
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        guard (try? process.run()) != nil else { return nil }
        let output = String(
            data: pipe.fileHandleForReading.readDataToEndOfFile(),
            encoding: .utf8
        ) ?? ""
        process.waitUntilExit()
        let words = output.split(whereSeparator: { $0 == " " || $0 == "\n" || $0 == "\t" }).map(String.init)
        return words.isEmpty ? nil : words
    }

    /// The `ProgramArguments` of the installed LaunchAgent, nil when the file
    /// is absent or unreadable (`service sync` reports that case itself).
    private static func installedServiceArguments() -> [String]? {
        guard let data = try? Data(contentsOf: launchAgentPlist),
              let parsed = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil),
              let dictionary = parsed as? [String: Any]
        else { return nil }
        return dictionary["ProgramArguments"] as? [String]
    }

    /// The daemon writes the token at bind time; give it a moment.
    private static func awaitToken() -> String? {
        let deadline = Date().addingTimeInterval(1)
        while Date() < deadline {
            let token = (try? String(contentsOf: DaemonPaths.tokenFile, encoding: .utf8))?
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if let token, !token.isEmpty { return token }
            Thread.sleep(forTimeInterval: 0.05)
        }
        return nil
    }

    /// Behind a proxy / on an overlay network the daemon stays on loopback,
    /// so the useful line is the public name plus the token those requests
    /// must carry — they get no local trust.
    private static func printProxyAccess(port: Int, hosts: Set<String>) {
        for host in hosts.sorted() {
            print("Trusted host: \(host) (requests naming it need a token)")
        }
        if let token = awaitToken() {
            print("Token: \(token)  — append ?token=<token> once; a cookie carries it after that")
        } else {
            print("Token: see ~/.kitterm/token")
        }
        print("Point your proxy or `tailscale serve` at http://127.0.0.1:\(port)")
    }

    /// Best-effort LAN URL with the auth token for other devices.
    private static func printLANAccess(port: Int) {
        guard let token = awaitToken() else {
            print("LAN token: see ~/.kitterm/token")
            return
        }
        let ip = lanIPAddress() ?? "<lan-ip>"
        print("LAN access: http://\(ip):\(port)/?token=\(token)")
        print("(anyone with this link gets a shell as your user — share carefully)")
        // Plaintext HTTP: the token and every keystroke cross the network in
        // the clear, so the warning belongs next to the link, not only in the
        // README. Browsers also withhold the clipboard API from non-HTTPS LAN
        // origins, which silently disables copy/paste in the terminal there.
        print("WARNING: plain HTTP — token and keystrokes are unencrypted on this network.")
        print("         Trusted networks only; prefer an SSH tunnel or a private overlay network.")
    }

    private static func lanIPAddress() -> String? {
        for interface in ["en0", "en1"] {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/sbin/ipconfig")
            process.arguments = ["getifaddr", interface]
            let pipe = Pipe()
            process.standardOutput = pipe
            process.standardError = FileHandle.nullDevice
            guard (try? process.run()) != nil else { continue }
            process.waitUntilExit()
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            if let ip = String(data: data, encoding: .utf8)?
                .trimmingCharacters(in: .whitespacesAndNewlines),
                !ip.isEmpty {
                return ip
            }
        }
        return nil
    }

    /// `kitterm open [path]` — new browser shell in the given directory.
    private static func openShell(at rawPath: String?) throws {
        let fm = FileManager.default
        let base = rawPath ?? fm.currentDirectoryPath
        let expanded: String
        if base == "~" {
            expanded = fm.homeDirectoryForCurrentUser.path
        } else if base.hasPrefix("~/") {
            expanded = fm.homeDirectoryForCurrentUser.path + String(base.dropFirst(1))
        } else if base.hasPrefix("/") {
            expanded = base
        } else {
            expanded = URL(fileURLWithPath: fm.currentDirectoryPath)
                .appendingPathComponent(base).standardizedFileURL.path
        }
        var isDirectory: ObjCBool = false
        guard fm.fileExists(atPath: expanded, isDirectory: &isDirectory), isDirectory.boolValue else {
            throw CLIError.notADirectory(path: expanded)
        }

        let port = readPort() ?? KittermConstants.defaultPort
        if livePid() == nil {
            try start(port, flags: DaemonFlags(), openBrowser: false)
        }

        var components = URLComponents(string: "http://kitterm.localhost:\(port)/")!
        components.queryItems = [URLQueryItem(name: "cwd", value: expanded)]
        let url = components.url!.absoluteString
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/open")
        process.arguments = [url]
        try process.run()
        print("opened \(url)")
    }

    /// `kitterm edit [path]` — the `/edit` page for a file or a folder
    /// (`code-editor` round 7). The path resolves as `open` resolves one,
    /// must exist, the daemon starts when none runs, as for `open`, and the
    /// browser opens on `EditCommand.url`; with no opener the URL is printed.
    private static func editInBrowser(at rawPath: String?) throws {
        let fm = FileManager.default
        let path = try EditCommand.existing(
            EditCommand.resolve(rawPath, cwd: fm.currentDirectoryPath, home: fm.homeDirectoryForCurrentUser.path)
        )
        let port = readPort() ?? KittermConstants.defaultPort
        if livePid() == nil {
            try start(port, flags: DaemonFlags(), openBrowser: false)
        }
        let url = EditCommand.url(port: port, path: path)
        if EditCommand.openInBrowser(url) {
            print("opened \(url)")
        } else {
            print(url)
        }
    }

    /// Opens the browser client when a built web UI is available. Best-effort; never fails start.
    private static func openBrowserIfPossible(port: Int) {
        let url = "http://kitterm.localhost:\(port)/"
        // Only auto-open when static assets exist (production serve path).
        guard StaticFileServer.resolveRoot() != nil else { return }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/open")
        process.arguments = [url]
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try? process.run()
    }

    // MARK: - LaunchAgent (opt-in auto-start)

    private static let serviceLabel = "com.kitterm.daemon"

    private static var launchAgentPlist: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/LaunchAgents/\(serviceLabel).plist")
    }

    /// The plist `kitterm start` loads. Deliberately outside
    /// ~/Library/LaunchAgents so launchd never picks it up at login — it shares
    /// the label with the login agent, which keeps the two mutually exclusive.
    private static var sessionPlist: URL {
        DaemonPaths.stateDirectory.appendingPathComponent("\(serviceLabel).plist")
    }

    /// True when `kitterm service install` has written the login agent. The
    /// session job started by `kitterm start` shares the label but not the file,
    /// so this is what distinguishes "starts on login" from "started this time".
    private static func loginAgentInstalled() -> Bool {
        FileManager.default.fileExists(atPath: launchAgentPlist.path)
    }

    private static func service<S: Sequence>(_ args: S) throws where S.Element == String {
        let array = Array(args)
        switch array.first ?? "status" {
        case "install":
            try DaemonFlags.validate(array)
            try installService(port: parsePort(array), flags: DaemonFlags.parse(array))
        case "uninstall":
            try uninstallService()
        case "status":
            serviceStatus()
        case "sync":
            try syncService()
        default:
            writeError("usage: kitterm service install|uninstall|status|sync\n")
            exit(2)
        }
    }

    /// Rewrite the installed LaunchAgent from this build's template.
    ///
    /// The template lives in the binary, so a release that changes it reaches
    /// an existing service only if something regenerates the file — the
    /// installer replaces binaries but has always re-bootstrapped whatever
    /// plist was already on disk. That is how a daemon kept running at the old
    /// QoS after the build that fixed it was installed.
    ///
    /// Deliberately does not stop, bootout, or bootstrap anything: `upgrade`
    /// stages a build without dropping live panes, and a sync that restarted
    /// the daemon would take the panes with it.
    ///
    /// What it must not do is claim more than it did. A written file is not a
    /// loaded job — launchd holds the definition it read at bootstrap, so the
    /// new plist does *not* apply at the next daemon start, only at the next
    /// bootout/bootstrap (a login, or `kitterm restart`). Saying otherwise is
    /// how a QoS fix shipped, installed, and stayed inert with nothing on
    /// screen to suggest it had. See `loadedSpawnType(from:)`.
    private static func syncService() throws {
        guard loginAgentInstalled() else {
            throw CLIError.serviceFailed(
                action: "service sync",
                detail: "no login agent installed — run `kitterm service install`"
            )
        }
        let changed = try syncServicePlist(at: launchAgentPlist)
        print(changed ? "service plist updated" : "service plist already matches this build")

        // Report against the job launchd actually holds, not against what we
        // just wrote. A sync that changed nothing can still sit in front of a
        // stale loaded job, and a sync that changed the file is already applied
        // if the service was never bootstrapped.
        if let stale = staleLoadedSpawnType() {
            print("the running service is still \(stale); launchd loaded that definition at bootstrap")
            print("and a daemon restart reuses it. it applies at your next login, or now with")
            print("`kitterm restart` (drops live panes)")
        }
    }

    /// Returns true when the file changed. Split out so it can be tested
    /// against a temporary plist rather than the real LaunchAgent.
    static func syncServicePlist(at plist: URL) throws -> Bool {
        let data: Data
        do {
            data = try Data(contentsOf: plist)
        } catch {
            throw CLIError.serviceFailed(
                action: "service sync",
                detail: "cannot read \(plist.path): \(error.localizedDescription)"
            )
        }
        let parsed = try? PropertyListSerialization.propertyList(
            from: data,
            options: [],
            format: nil
        )
        // The arguments are carried over rather than regenerated: the port and
        // flags in there were chosen at install time and are recorded nowhere
        // else, so rebuilding them from defaults would quietly drop --lan, a
        // TLS pair, or a non-default port.
        guard
            let dictionary = parsed as? [String: Any],
            let programArguments = dictionary["ProgramArguments"] as? [String],
            !programArguments.isEmpty
        else {
            throw CLIError.serviceFailed(
                action: "service sync",
                detail: "\(plist.path) has no usable ProgramArguments; "
                    + "run `kitterm service install` to rewrite it"
            )
        }

        // KeepAlive tells the two jobs apart, and a login agent that lost it
        // would stop coming back after a crash. Absent means the login agent's
        // own default rather than the session job's.
        let keepAlive = dictionary["KeepAlive"] as? Bool ?? true
        let body = launchdPlistBody(programArguments: programArguments, keepAlive: keepAlive)
        if let existing = try? String(contentsOf: plist, encoding: .utf8), existing == body {
            return false
        }
        do {
            try body.write(to: plist, atomically: true, encoding: .utf8)
        } catch {
            throw CLIError.serviceFailed(
                action: "service sync",
                detail: "cannot write \(plist.path): \(error.localizedDescription)"
            )
        }
        return true
    }

    /// The ProcessType launchd is actually running the loaded job under, which
    /// is not necessarily the one in the file on disk.
    ///
    /// launchd reads a job's plist exactly once, at bootstrap, and keeps that
    /// definition in memory for as long as the job stays loaded. Rewriting the
    /// file changes nothing that is running, and — the part that cost a release
    /// — nothing that is *restarting* either: a KeepAlive respawn, `launchctl
    /// kickstart -k`, and therefore `kitterm restart` all reuse the cached
    /// definition. Only bootout followed by bootstrap re-reads the file, which
    /// is also what a logout and the next login do.
    ///
    /// That is why `service sync` alone could not deliver the QoS fix: it wrote
    /// Interactive into the file, the daemon restarted under the Background
    /// definition launchd still held, and everything looked applied.
    ///
    /// Parsed from `launchctl print`, which reports the loaded value as
    /// `spawn type = interactive (4)`.
    static func loadedSpawnType(from output: String) -> String? {
        for line in output.split(separator: "\n") {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard trimmed.hasPrefix("spawn type = ") else { continue }
            let value = trimmed.dropFirst("spawn type = ".count)
            // "interactive (4)" — the numeric code is launchd's, not ours.
            let name = value.split(separator: "(").first?
                .trimmingCharacters(in: .whitespaces) ?? ""
            return name.isEmpty ? nil : name
        }
        return nil
    }

    /// True when `loaded` describes a job launchd would run differently from the
    /// plist this build writes. Absent means launchd did not report one, which
    /// is not evidence of a mismatch — say nothing rather than cry wolf.
    static func spawnTypeIsStale(loaded: String?) -> Bool {
        guard let loaded else { return false }
        return loaded.caseInsensitiveCompare(plistProcessType) != .orderedSame
    }

    /// The loaded job's ProcessType when it disagrees with the file, else nil.
    private static func staleLoadedSpawnType() -> String? {
        let result = launchctl(["print", "gui/\(getuid())/\(serviceLabel)"])
        // Not loaded at all: the next bootstrap reads the file, so nothing is
        // stale and there is nothing to warn about.
        guard result.status == 0 else { return nil }
        let loaded = loadedSpawnType(from: result.output)
        return spawnTypeIsStale(loaded: loaded) ? loaded : nil
    }

    /// True when the LaunchAgent is bootstrapped into the user's gui session.
    private static func serviceLoaded() -> Bool {
        launchctl(["print", "gui/\(getuid())/\(serviceLabel)"]).status == 0
    }

    /// Block until launchd has finished dropping the job, or three seconds pass.
    ///
    /// `bootout` is asynchronous: it returns once the job is marked for removal,
    /// while the daemon it owns can still be alive and holding the port.
    /// Bootstrapping into that window loads a job whose first act is a failed
    /// bind, which KeepAlive then turns into a crash loop. `service install`
    /// never noticed because the work it does between the two — stopping any
    /// manual daemon, then probing the port for a foreign listener — covers the
    /// same gap by accident.
    ///
    /// Returning on timeout rather than throwing is deliberate: bootstrap
    /// reports a genuine failure far better than a guess about why the job is
    /// still listed.
    private static func waitForServiceUnloaded() {
        let deadline = Date().addingTimeInterval(3)
        while Date() < deadline {
            if !serviceLoaded() { return }
            Thread.sleep(forTimeInterval: 0.1)
        }
    }

    /// The executable path a launchd job can outlive: absolute, existing, and
    /// preferring the stable `<prefix>/bin/kitterm` wrapper over the internal
    /// `<prefix>/lib/kitterm/kitterm` it execs (both resolve helper + web root).
    private static func serviceExecutablePath(action: String) throws -> String {
        let raw = ResolveExecutable.path()
        guard raw.hasPrefix("/"), FileManager.default.isExecutableFile(atPath: raw) else {
            throw CLIError.serviceFailed(
                action: action,
                detail: "cannot resolve an absolute path to the kitterm binary (got \"\(raw)\"); run kitterm via its installed path"
            )
        }
        let url = URL(fileURLWithPath: raw).standardizedFileURL
        if url.deletingLastPathComponent().lastPathComponent == "kitterm",
           url.deletingLastPathComponent().deletingLastPathComponent().lastPathComponent == "lib" {
            let wrapper = url
                .deletingLastPathComponent()  // lib/kitterm
                .deletingLastPathComponent()  // lib
                .deletingLastPathComponent()  // prefix
                .appendingPathComponent("bin/kitterm")
            if FileManager.default.isExecutableFile(atPath: wrapper.path) {
                return wrapper.path
            }
        }
        if url.pathComponents.contains(".build") {
            print("warning: launchd job points at a build-tree binary (\(url.path));")
            print("         it breaks if the build directory is cleaned or moved")
        }
        return url.path
    }

    // MARK: - Upgrade

    /// The install prefix this binary lives under, or nil for a dev/unknown
    /// layout. Installed layout is always `<prefix>/lib/kitterm/kitterm`.
    private static func installedPrefix() -> URL? {
        InstallLayout.prefix(forExecutable: ResolveExecutable.path())
    }

    /// Version string packaged at `<prefix>/share/kitterm/VERSION`, or nil.
    /// This is what is *on disk* — after a deferred upgrade a running daemon is
    /// still serving the previous one, which `daemonVersion(port:)` reports.
    private static func installedVersion() -> String? {
        InstallLayout.versionOnDisk(executablePath: ResolveExecutable.path())
    }

    /// The version of the daemon currently answering on `port`, or nil if none
    /// is. Asked over loopback rather than inferred, because the whole point of
    /// a deferred upgrade is that the files on disk no longer describe it.
    private static func daemonVersion(port: Int) -> String? {
        guard let url = URL(string: "http://127.0.0.1:\(port)/api/version") else {
            return nil
        }
        var request = URLRequest(url: url, timeoutInterval: 0.5)
        request.setValue("127.0.0.1:\(port)", forHTTPHeaderField: "Host")
        let sem = DispatchSemaphore(value: 0)
        // The semaphore below is the happens-before; the compiler cannot see it.
        nonisolated(unsafe) var version: String?
        let task = URLSession.shared.dataTask(with: request) { data, response, _ in
            defer { sem.signal() }
            guard let http = response as? HTTPURLResponse, http.statusCode == 200,
                  let data,
                  let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
            else { return }
            version = json["running"] as? String
        }
        task.resume()
        _ = sem.wait(timeout: .now() + 0.7)
        return version
    }

    /// Reinstall the latest release into this binary's own prefix by running the
    /// official installer, which handles checksum and quarantine.
    ///
    /// The installer is told **not** to restart the daemon. Stopping it closes
    /// every PTY master fd and so kills every live pane, which is why upgrading
    /// used to be something you could only do from outside kitterm. The new
    /// build is staged on disk and takes over at the next daemon start —
    /// automatic at the next login when the service is installed.
    private static func upgrade(restartAfter: Bool = false, live: Bool = false) throws {
        guard let prefix = installedPrefix() else {
            throw CLIError.upgradeUnavailable(
                detail: "kitterm is not running from an installed location "
                    + "(\(ResolveExecutable.path())). Reinstall from https://kitterm.dev instead."
            )
        }

        // Ask the daemon before the files change: afterwards, what is on disk no
        // longer describes what is running.
        let port = readPort() ?? KittermConstants.defaultPort
        let runningBefore = daemonVersion(port: port)
        // The staged build refuses `--lan` without `--trusted-host`
        // (`DaemonFlags.validatedTrustedHosts`). Staged under a daemon that
        // runs so, it would take over at the next start, refuse, and leave
        // launchd restarting it into the same refusal with the message in
        // server.log. Read the running daemon's own arguments and say it
        // here, where it was typed, with nothing changed.
        if let pid = livePid(), let arguments = processArguments(pid: pid) {
            do {
                _ = try DaemonFlags.parse(arguments).validatedTrustedHosts()
            } catch {
                throw CLIError.upgradeFailed(
                    detail: "\(error.localizedDescription). The upgrade is not staged: the new build "
                        + "refuses the running daemon's flags (\(arguments.dropFirst().joined(separator: " "))), "
                        + "so restart it with --trusted-host <your public name> first"
                )
            }
        }
        print("upgrading kitterm in \(prefix.path) …")

        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", "curl -fsSL https://kitterm.dev/install.sh | sh"]
        var environment = ProcessInfo.processInfo.environment
        environment["KITTERM_PREFIX"] = prefix.path
        environment["KITTERM_DEFER_RESTART"] = "1"
        process.environment = environment
        // Quiet by default — this has to be runnable from a pane without taking
        // over the screen. Captured rather than discarded: a failure prints all
        // of it, so nothing is swallowed.
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe

        do {
            try process.run()
        } catch {
            throw CLIError.upgradeFailed(detail: error.localizedDescription)
        }
        // Read before waiting: a full pipe buffer would deadlock the child.
        let output = String(
            data: pipe.fileHandleForReading.readDataToEndOfFile(),
            encoding: .utf8
        ) ?? ""
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            FileHandle.standardError.write(Data(output.utf8))
            throw CLIError.upgradeFailed(
                detail: "installer exited with status \(process.terminationStatus)"
            )
        }

        // Before any return below, so it also runs with no daemon and when the
        // staged version is the one that runs already.
        let skillsWritten = SkillsUpgradeStep.run(
            binary: prefix.appendingPathComponent("bin/kitterm"),
            out: { print($0) }, err: { writeError($0 + "\n") }
        )

        let staged = installedVersion() ?? "unknown"
        guard let runningBefore else {
            print("kitterm \(staged) installed; no daemon was running, so the next start uses it")
            return
        }
        if runningBefore == staged {
            print(SkillsUpgradeStep.alreadyNewest(version: staged, skillsWritten: skillsWritten))
            return
        }

        // The installer restarts the daemon on the one upgrade that migrates to
        // the versioned web layout. Its output is captured, so that would
        // otherwise take the panes away with no explanation on screen.
        let runningAfter = daemonVersion(port: port)
        guard let runningAfter else {
            print("kitterm \(staged) installed, but the daemon is not answering on port \(port).")
            print("check `kitterm status`; ~/.kitterm/server.log has the detail")
            return
        }
        if runningAfter != runningBefore {
            print("kitterm \(staged) installed. Completing it needed a daemon restart, so live")
            print("panes were dropped — that happens once, on the move to the new layout.")
            return
        }

        if live {
            try takeOverLive(staged: staged, port: port)
            return
        }
        if restartAfter {
            try takeOverNow(staged: staged)
            return
        }
        print("kitterm \(staged) staged. The daemon is still \(runningBefore) and your panes are untouched.")
        if loginAgentInstalled() {
            print("it takes over now with `kitterm upgrade --live` (panes keep running),")
            print("at your next login, or with `kitterm upgrade --restart` (drops live panes)")
        } else {
            print("it takes over on the next `kitterm restart` (drops live panes)")
        }
    }

    /**
     Replace the running daemon with the staged build in place, keeping every
     pane (`docs/live-upgrade.md`).

     The daemon execs the new binary: same pid, same launchd job, same shells.
     Only its sockets die, and every client reconnects. The launchd agent is
     required because it is the recovery net: if the new binary crashes after
     the exec, `KeepAlive` restarts it clean, which is today's `--restart`
     outcome; without the agent that crash would strand the daemon down. Linux
     has no such supervisor here, so the flag refuses there.
     */
    private static func takeOverLive(staged: String, port: Int) throws {
        #if os(Linux)
        throw CLIError.upgradeFailed(
            detail: "kitterm \(staged) is staged, but --live needs a supervisor to restart the daemon "
                + "if the new build crashes after the exec, and kitterm has none on Linux yet. "
                + "Run `kitterm restart` (drops live panes)."
        )
        #else
        guard loginAgentInstalled(), serviceLoaded() else {
            throw CLIError.upgradeFailed(
                detail: "kitterm \(staged) is staged, but --live needs the launchd service "
                    + "(`kitterm service install`): it is what restarts the daemon if the new "
                    + "build crashes after the exec. Without it, `kitterm upgrade --restart` "
                    + "from outside kitterm."
            )
        }
        print("kitterm \(staged) staged; the daemon is taking it over in place.")
        print("panes stay open and reconnect; nothing running in them is touched.")
        switch requestTakeover(port: port) {
        case .refused(let detail):
            throw CLIError.upgradeFailed(detail: detail)
        case .accepted(let pid):
            let deadline = Date().addingTimeInterval(10)
            while Date() < deadline {
                if let running = daemonVersion(port: port), running == staged {
                    print("kitterm \(staged) is running (pid \(pid), port \(port)); the panes were kept")
                    return
                }
                Thread.sleep(forTimeInterval: 0.1)
            }
            let running = daemonVersion(port: port) ?? "not answering"
            throw CLIError.upgradeFailed(
                detail: "the daemon did not come back as \(staged) (it is \(running)); see ~/.kitterm/server.log"
            )
        }
        #endif
    }

    private enum TakeoverAnswer {
        case accepted(pid: Int)
        case refused(String)
    }

    /// `POST /api/upgrade/takeover`: the daemon's pid on acceptance, or the
    /// reason it refused.
    private static func requestTakeover(port: Int) -> TakeoverAnswer {
        guard let url = URL(string: "http://127.0.0.1:\(port)/api/upgrade/takeover") else {
            return .refused("bad port \(port)")
        }
        var request = URLRequest(url: url, timeoutInterval: 15)
        request.httpMethod = "POST"
        request.setValue("127.0.0.1:\(port)", forHTTPHeaderField: "Host")
        let sem = DispatchSemaphore(value: 0)
        // The semaphore below is the happens-before; the compiler cannot see it.
        nonisolated(unsafe) var outcome: TakeoverAnswer = .refused("no answer from the daemon on port \(port)")
        let task = URLSession.shared.dataTask(with: request) { data, response, error in
            defer { sem.signal() }
            if let error {
                outcome = .refused(error.localizedDescription)
                return
            }
            guard let http = response as? HTTPURLResponse, let data,
                  let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
            else {
                outcome = .refused("malformed answer from the daemon")
                return
            }
            if http.statusCode == 200, let pid = json["pid"] as? Int {
                outcome = .accepted(pid: pid)
            } else {
                outcome = .refused(json["error"] as? String ?? "daemon answered \(http.statusCode)")
            }
        }
        task.resume()
        _ = sem.wait(timeout: .now() + 16)
        return outcome
    }

    /**
     Restart into the staged build, in a way that survives being typed inside a
     kitterm pane.

     The pane's shell is a child of the daemon and dies with it, taking this
     process along — which is why upgrading used to need a native terminal. On
     the launchd path that is fine anyway: `kickstart -k` is a single atomic
     order, and once `launchctl` has returned, launchd finishes the restart no
     matter what happens to us. The goodbye is printed *before* the order, so
     it reaches the pane; nothing printed after is guaranteed to.

     Without the service there is no launchd to finish the job, and a stop
     followed by a start would strand the daemon dead when this process dies
     between the two. That path refuses rather than gambles.
     */
    private static func takeOverNow(staged: String) throws {
        guard loginAgentInstalled(), serviceLoaded() else {
            throw CLIError.upgradeFailed(
                detail: "kitterm \(staged) is staged, but --restart needs the launchd service "
                    + "(`kitterm service install`); from a pane, a plain stop-and-start dies "
                    + "with the pane between the two. Run `kitterm restart` from outside kitterm."
            )
        }
        print("kitterm \(staged) staged; restarting the daemon now.")
        print("live panes drop and reconnect — the page respawns them where they were.")
        let result = launchctl(["kickstart", "-k", "gui/\(getuid())/\(serviceLabel)"])
        guard result.status == 0 else {
            throw CLIError.serviceFailed(
                action: "launchctl kickstart",
                detail: result.output.isEmpty ? "launchctl exited \(result.status)" : result.output
            )
        }
        // Reached only when run from outside kitterm; a pane is gone by now.
        let port = readPort() ?? KittermConstants.defaultPort
        let deadline = Date().addingTimeInterval(3)
        while Date() < deadline {
            if isHealthy(port: port) {
                print("kitterm \(staged) is running (port \(port))")
                return
            }
            Thread.sleep(forTimeInterval: 0.05)
        }
        print("restarted, but the daemon is not answering yet; see ~/.kitterm/server.log")
    }

    /// Shared plist body for both launchd jobs. RunAtLoad is always true — it is
    /// what makes `launchctl bootstrap` actually start the daemon. Whether the
    /// job restarts itself is KeepAlive; whether it returns at login is decided
    /// by where the plist lives, not by anything in here.
    ///
    /// ProcessType is Interactive, not Background. launchd applies the job's
    /// process type as a QoS clamp, and every pane, shell, and coding agent the
    /// daemon forks inherits it for that process's whole life. Under Background
    /// the clamp confines the whole tree to the efficiency cores: on an M4 Pro a
    /// fixed CPU benchmark takes ~1.9s under Background against ~0.39s under
    /// Interactive, and the Background numbers also scatter (1.5-2.3s) where the
    /// Interactive ones do not — felt as slow tab creation, keystroke lag, and
    /// commands that run long. The daemon is on the interactive path, so it is
    /// not a background job however little of its own CPU it burns.
    static func launchdPlistBody(
        executable: String,
        port: Int,
        flags: DaemonFlags,
        keepAlive: Bool
    ) -> String {
        launchdPlistBody(
            programArguments: [executable, "serve", "--port", "\(port)"] + flags.serveArguments,
            keepAlive: keepAlive
        )
    }

    /// The ProcessType every plist this build writes carries. Named once so the
    /// staleness check compares against the same value the template emits
    /// rather than a second copy of the string that can drift from it.
    static let plistProcessType = "Interactive"

    /// The same body from an argument vector taken as-is. `service sync` needs
    /// this: it refreshes the template around the arguments an existing job was
    /// installed with, which is the only way to change the plist without
    /// guessing at a port and flags the user chose once and never restated.
    static func launchdPlistBody(
        programArguments: [String],
        keepAlive: Bool
    ) -> String {
        let entries = programArguments
            .map { "\t\t<string>\(xmlEscaped($0))</string>" }
            .joined(separator: "\n")
        return """
        <?xml version="1.0" encoding="UTF-8"?>
        <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
        <plist version="1.0">
        <dict>
        \t<key>Label</key>
        \t<string>\(serviceLabel)</string>
        \t<key>ProgramArguments</key>
        \t<array>
        \(entries)
        \t</array>
        \t<key>RunAtLoad</key>
        \t<true/>
        \t<key>KeepAlive</key>
        \t\(keepAlive ? "<true/>" : "<false/>")
        \t<key>ProcessType</key>
        \t<string>\(plistProcessType)</string>
        </dict>
        </plist>

        """
    }

    /// Start the daemon as a launchd job scoped to this login session.
    ///
    /// The reason is TCC attribution, not tidiness. A daemon spawned straight
    /// from this shell keeps the file-access identity of whichever terminal app
    /// ran `kitterm start` — for the daemon's whole multi-day lifetime — and
    /// every pane and coding agent under it inherits that identity. Prompts and
    /// grants then land on iTerm, Terminal, or whatever else happened to launch
    /// it, and change meaning the next time you start from somewhere else.
    /// Under launchd the daemon is responsible for itself, so panes attribute
    /// to kitterm and nothing leaks in from the launching terminal.
    ///
    /// No KeepAlive: `kitterm start` has never resurrected a daemon that exited,
    /// and `kitterm service install` remains how you ask for that.
    private static func bootstrapSessionJob(
        executable: String,
        port: Int,
        flags: DaemonFlags
    ) throws {
        try DaemonPaths.ensureStateDirectory()
        let plist = sessionPlist
        try launchdPlistBody(
            executable: executable,
            port: port,
            flags: flags,
            keepAlive: false
        ).write(to: plist, atomically: true, encoding: .utf8)

        // A job already loaded under this label would fail bootstrap with EEXIST.
        _ = launchctl(["bootout", "gui/\(getuid())/\(serviceLabel)"])
        // Clear persisted disabled state (System Settings toggle, or a past
        // `launchctl disable`) — otherwise bootstrap fails with error 119.
        _ = launchctl(["enable", "gui/\(getuid())/\(serviceLabel)"])

        let result = launchctl(["bootstrap", "gui/\(getuid())", plist.path])
        guard result.status == 0 else {
            throw CLIError.serviceFailed(
                action: "launchctl bootstrap",
                detail: result.output.isEmpty ? "launchctl exited \(result.status)" : result.output
            )
        }
    }

    /// Fallback for sessions with no gui domain to bootstrap into — a plain ssh
    /// login being the ordinary case. Callers must say what this costs.
    private static func spawnDetached(
        executable: String,
        port: Int,
        flags: DaemonFlags
    ) throws -> Process {
        // Avoid wiring parent FileHandles into the child — that has broken
        // forkpty in practice on macOS when stdio is inherited from Process.
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = ["serve", "--port", "\(port)"] + flags.serveArguments
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        return process
    }

    private static func installService(
        port: Int,
        flags: DaemonFlags
    ) throws {
        let executable = try serviceExecutablePath(action: "service install")
        // Refuse here, in the terminal: a plist launchd cannot start is a
        // KeepAlive loop whose only trace is server.log.
        _ = try flags.validatedTrustedHosts()
        let plist = launchAgentPlist
        try FileManager.default.createDirectory(
            at: plist.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )

        // A foreground `serve` under launchd — KeepAlive restarts it on crash.
        try launchdPlistBody(
            executable: executable,
            port: port,
            flags: flags,
            keepAlive: true
        ).write(to: plist, atomically: true, encoding: .utf8)

        // Replacing an existing agent requires unloading it first; do it before
        // the pid-file stop so KeepAlive can't respawn what we just stopped.
        _ = launchctl(["bootout", "gui/\(getuid())/\(serviceLabel)"])
        // The login agent supersedes any session job left by `kitterm start`.
        try? FileManager.default.removeItem(at: sessionPlist)
        // A manually started daemon would hold the port against the agent.
        try? stop(ignoreMissing: true, quiet: true)

        // A foreign listener would leave the agent crash-looping on bind.
        if let occupant = portListenerDescription(port: port) {
            throw CLIError.portInUse(port: port, occupant: occupant)
        }

        // Clear any persisted disabled state (System Settings toggle, or a past
        // `launchctl disable`) — otherwise bootstrap fails with error 119.
        _ = launchctl(["enable", "gui/\(getuid())/\(serviceLabel)"])

        let result = launchctl(["bootstrap", "gui/\(getuid())", plist.path])
        guard result.status == 0 else {
            throw CLIError.serviceFailed(
                action: "launchctl bootstrap",
                detail: result.output.isEmpty ? "launchctl exited \(result.status)" : result.output
            )
        }

        // bootstrap only loads the job; confirm the daemon actually serves.
        let deadline = Date().addingTimeInterval(3)
        var healthy = false
        while Date() < deadline {
            if isHealthy(port: port) {
                healthy = true
                break
            }
            Thread.sleep(forTimeInterval: 0.05)
        }
        guard healthy else {
            throw CLIError.serviceFailed(
                action: "service start",
                detail: "agent loaded but the daemon is not healthy on port \(port); see ~/.kitterm/server.log"
            )
        }

        print("kitterm service installed — starts on login (port \(port))")
        print("plist: \(plist.path)")
        print("disable with: kitterm service uninstall")
    }

    private static func uninstallService() throws {
        // Bootout first, unconditionally: the job can be loaded even when the
        // plist file is gone (deleted by hand), and would otherwise keep
        // KeepAlive-respawning until logout.
        let bootout = launchctl(["bootout", "gui/\(getuid())/\(serviceLabel)"])
        let plist = launchAgentPlist
        let hadPlist = FileManager.default.fileExists(atPath: plist.path)
        if hadPlist {
            try FileManager.default.removeItem(at: plist)
        }
        if hadPlist || bootout.status == 0 {
            print("kitterm service uninstalled")
        } else {
            print("kitterm service is not installed")
        }
    }

    /// Which plist launchd currently has loaded under our label, if any. The
    /// session job from `kitterm start` shares the label, so "the label is
    /// loaded" is not the same question as "the login agent is loaded".
    private static func loadedJobPlistPath() -> String? {
        let result = launchctl(["print", "gui/\(getuid())/\(serviceLabel)"])
        guard result.status == 0 else { return nil }
        for line in result.output.split(separator: "\n") {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("path = ") {
                return String(trimmed.dropFirst("path = ".count))
            }
        }
        return nil
    }

    private static func serviceStatus() {
        let loaded = loadedJobPlistPath()
        guard FileManager.default.fileExists(atPath: launchAgentPlist.path) else {
            print("kitterm service not installed")
            if loaded != nil {
                print("(a session daemon from `kitterm start` is running; it ends at logout)")
            }
            return
        }
        if loaded == launchAgentPlist.path {
            print("kitterm service installed and loaded (\(launchAgentPlist.path))")
        } else {
            print("kitterm service installed but not loaded (\(launchAgentPlist.path))")
            if loaded != nil {
                print("(a session daemon from `kitterm start` holds the label instead)")
            }
        }
    }

    private static func launchctl(_ arguments: [String]) -> (status: Int32, output: String) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/launchctl")
        process.arguments = arguments
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        do {
            try process.run()
        } catch {
            return (-1, "\(error)")
        }
        // Read before waiting: launchctl output is small, but a full pipe
        // buffer would deadlock the child against waitUntilExit().
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        let text = String(data: data, encoding: .utf8)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return (process.terminationStatus, text)
    }

    private static func xmlEscaped(_ value: String) -> String {
        value
            .replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
    }

    private static func stop(ignoreMissing: Bool = false, quiet: Bool = false) throws {
        // A launchd-managed daemon must be booted out, not signalled —
        // KeepAlive would respawn it within seconds of a plain SIGTERM.
        var wasService = false
        // A moved state directory means this is not the installed daemon, and
        // the launchd label is fixed — booting it out here would kill whatever
        // the user is actually working in. Signal our own pid and nothing else.
        if !DaemonPaths.isStateDirectoryOverridden, serviceLoaded() {
            // Only the login agent comes back by itself; a session job is gone
            // for good once booted out, so the messages below differ.
            wasService = loginAgentInstalled()
            _ = launchctl(["bootout", "gui/\(getuid())/\(serviceLabel)"])
        }
        try? FileManager.default.removeItem(at: sessionPlist)

        guard let pid = livePid() else {
            if wasService, !quiet {
                print("kitterm service stopped (unloaded until next login; `kitterm service uninstall` removes it)")
            } else if !ignoreMissing, !quiet {
                print("kitterm is not running")
            }
            return
        }
        kill(pid, SIGTERM)
        let deadline = Date().addingTimeInterval(2)
        while Date() < deadline, kill(pid, 0) == 0 {
            Thread.sleep(forTimeInterval: 0.05)
        }
        if kill(pid, 0) == 0 {
            kill(pid, SIGKILL)
        }
        try? FileManager.default.removeItem(at: DaemonPaths.pidFile)
        if quiet { return }
        if wasService {
            print("kitterm stopped (was pid \(pid); service unloaded until next login — `kitterm service uninstall` removes it)")
        } else {
            print("kitterm stopped (was pid \(pid))")
        }
    }

    private static func status() throws {
        if let pid = livePid() {
            let port = readPort() ?? KittermConstants.defaultPort
            let health = isHealthy(port: port) ? "healthy" : "process alive, health check failed"
            print("kitterm running pid=\(pid) port=\(port) (\(health))")
        } else {
            print("kitterm not running")
            exit(1)
        }
    }

    private static func livePid() -> pid_t? {
        guard let text = try? String(contentsOf: DaemonPaths.pidFile, encoding: .utf8),
              let pid = pid_t(text.trimmingCharacters(in: .whitespacesAndNewlines)),
              pid > 0
        else {
            return nil
        }
        if kill(pid, 0) == 0 {
            return pid
        }
        try? FileManager.default.removeItem(at: DaemonPaths.pidFile)
        return nil
    }

    static func readPort() -> Int? {
        guard let text = try? String(contentsOf: DaemonPaths.portFile, encoding: .utf8) else {
            return nil
        }
        return Int(text.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    private static func isHealthy(port: Int) -> Bool {
        guard let url = URL(string: "http://127.0.0.1:\(port)/api/health") else {
            return false
        }
        var request = URLRequest(url: url, timeoutInterval: 0.3)
        request.setValue("127.0.0.1:\(port)", forHTTPHeaderField: "Host")
        let sem = DispatchSemaphore(value: 0)
        // The semaphore below is the happens-before; the compiler cannot see it.
        nonisolated(unsafe) var ok = false
        let task = URLSession.shared.dataTask(with: request) { data, response, _ in
            defer { sem.signal() }
            guard let http = response as? HTTPURLResponse, http.statusCode == 200,
                  let data,
                  let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  json["ok"] as? Bool == true
            else { return }
            ok = true
        }
        task.resume()
        _ = sem.wait(timeout: .now() + 0.4)
        return ok
    }

    private static func redirectLogs(to url: URL) {
        let path = url.path
        let fd = open(path, O_WRONLY | O_CREAT | O_APPEND, 0o644)
        guard fd >= 0 else { return }
        dup2(fd, STDOUT_FILENO)
        dup2(fd, STDERR_FILENO)
        if fd > STDERR_FILENO {
            close(fd)
        }
    }

    /// Best-effort `lsof` summary of whoever is listening on the port.
    private static func portListenerDescription(port: Int) -> String? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/sbin/lsof")
        process.arguments = ["-nP", "-iTCP:\(port)", "-sTCP:LISTEN"]
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        do {
            try process.run()
            process.waitUntilExit()
        } catch {
            return nil
        }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        guard let text = String(data: data, encoding: .utf8)?
            .trimmingCharacters(in: .whitespacesAndNewlines),
            !text.isEmpty
        else {
            return nil
        }
        let lines = text.split(separator: "\n")
        guard lines.count >= 2 else { return text }
        // COMMAND PID USER FD TYPE DEVICE SIZE/OFF NODE NAME
        let cols = lines[1].split(whereSeparator: { $0.isWhitespace })
        if cols.count >= 2 {
            return "\(cols[0]) (pid \(cols[1]))"
        }
        return String(lines[1])
    }
}

enum CLIError: Error, LocalizedError {
    case daemonExited
    case portInUse(port: Int, occupant: String)
    case notADirectory(path: String)
    case noSuchPath(path: String)
    case serviceFailed(action: String, detail: String)
    case upgradeUnavailable(detail: String)
    case upgradeFailed(detail: String)
    case usage(String)
    /// An argument that is not a known flag or a known flag's value
    /// (`DaemonFlags.validate`, `UpgradeFlags.validate`). The message is the
    /// complete two-line text to print as-is; `main()` exits 2 for this case,
    /// the same code the top-level unknown-command and malformed-argv paths
    /// use, because the fix is naming the right flag, not retrying.
    case unknownOption(String)

    var errorDescription: String? {
        switch self {
        case .serviceFailed(let action, let detail):
            return "\(action) failed: \(detail)"
        case .daemonExited:
            return "daemon exited before becoming healthy; see ~/.kitterm/server.log"
        case .portInUse(let port, let occupant):
            return """
            port \(port) is already in use by \(occupant). \
            Stop that process, or run: kitterm start --port <other>
            """
        case .notADirectory(let path):
            return "not a directory: \(path)"
        case .noSuchPath(let path):
            return "no such file or directory: \(path)"
        case .upgradeUnavailable(let detail):
            return "cannot upgrade: \(detail)"
        case .upgradeFailed(let detail):
            return "upgrade failed: \(detail)"
        case .usage(let detail):
            return detail
        case .unknownOption(let detail):
            return detail
        }
    }
}

enum ResolveExecutable {
    static func path() -> String {
        let arg0 = CommandLine.arguments[0]
        if arg0.hasPrefix("/") {
            return arg0
        }
        if arg0.contains("/") {
            let cwd = FileManager.default.currentDirectoryPath
            return URL(fileURLWithPath: cwd).appendingPathComponent(arg0).path
        }
        // Look up on PATH
        if let pathEnv = ProcessInfo.processInfo.environment["PATH"] {
            for dir in pathEnv.split(separator: ":") {
                let candidate = URL(fileURLWithPath: String(dir)).appendingPathComponent(arg0).path
                if FileManager.default.isExecutableFile(atPath: candidate) {
                    return candidate
                }
            }
        }
        return arg0
    }
}
