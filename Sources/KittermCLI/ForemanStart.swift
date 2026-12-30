import Foundation
import KittermDaemon

/// `kitterm foreman start <scope> [--agent agy|gemini|claude] [--port <n>]
/// [--json]` — one pane for a foreman, with the name and the labels that
/// `LOOP.md`, "One foreman for every scope", gives it.
///
/// The steps, in order. Nothing changes before the last one:
///
/// 1. The scope is an existing directory, as a real path, and a valid value
///    of a label (`SessionLabels.isValidValue`): a pane without its
///    `scope:` label would claim its cwd only.
/// 2. `GET /api/sessions`. A live session that `isForeman` accepts, whose
///    `claimedScope` is the scope, holds it or sits inside it, refuses the
///    start. The caller's own pane counts: a foreman cannot start a second
///    one in its own scope.
/// 3. `POST /api/sessions` with the scope as cwd, the name `foreman`, the
///    labels `crew:foreman` and `scope:<real path>`, and the agent's start
///    line as the first input. The pane gets no `KITTERM_ROUND_GUARD` and no
///    crew settings file: those bound a crew.
/// 4. With a `StartLook`, the command reads the pane's screen until it
///    shows a known state or the time ends, and reports which
///    (`AgentState`). It reads only: it sends the pane no input. The
///    command line passes `StartLook.standard`.
extension ForemanCommand {
    static let paneName = "foreman"

    /// The line typed at the pane's first prompt. Each one starts the agent
    /// with the `foreman-loop` skill as its first prompt. The `claude` form
    /// is the skill's slash command; the `agy` and `gemini` forms come from
    /// their `--help` text and are not measured live.
    static func startLine(_ agent: SkillAgent) -> String {
        switch agent {
        case .claude: return "claude \"/foreman-loop\""
        case .agy: return "agy --prompt-interactive \"Run the foreman-loop skill\""
        case .gemini: return "gemini --prompt-interactive \"Run the foreman-loop skill\""
        }
    }

    struct StartOptions: Equatable {
        var scope: String
        var agent: SkillAgent = .agy
        var port: Int?
        var json = false

        static func parse(_ args: [String]) throws -> StartOptions {
            var positional: [String] = []
            var agent = SkillAgent.agy
            var port: Int?
            var json = false
            var index = 0
            func value(_ flag: String) throws -> String {
                index += 1
                guard index < args.count else { throw CLIError.usage("\(flag) needs a value\n\(usage)") }
                return args[index]
            }
            while index < args.count {
                let arg = args[index]
                switch arg {
                case "--agent":
                    let text = try value(arg)
                    guard let known = SkillAgent(rawValue: text) else {
                        throw CLIError.usage("--agent takes agy, gemini or claude, not \(text)\n\(usage)")
                    }
                    agent = known
                case "--port":
                    let text = try value(arg)
                    guard let number = Int(text), (1...65535).contains(number) else {
                        throw CLIError.usage("--port takes a port number, not \(text)\n\(usage)")
                    }
                    port = number
                case "--json":
                    json = true
                default:
                    if arg.hasPrefix("-") { throw CLIError.unknownOption("kitterm: unknown option \(arg)\n\(usage)") }
                    positional.append(arg)
                }
                index += 1
            }
            guard positional.count == 1 else { throw CLIError.usage(usage) }
            return StartOptions(scope: positional[0], agent: agent, port: port, json: json)
        }
    }

    /// How long step 4 reads the pane's screen, and how often.
    struct StartLook: Equatable {
        var wait: TimeInterval
        var poll: TimeInterval = 0.25

        /// What the command line passes. A known state ends the look early,
        /// so only a pane with no known state costs the whole time.
        static let standard = StartLook(wait: 10)
    }

    /// What the pane showed during the look. The pane is open in each case.
    enum AgentState: String, Equatable {
        /// The agent asks whether it can trust the folder, and waits.
        case trustQuestion = "trust-question"
        case running
        /// No known state in the time. This is no verdict on the agent.
        case unknown
    }

    /// Reads the states of the look in order and gives the answer as soon
    /// as there is one. A turn in progress, an own job and a permission
    /// question each show an agent that runs. A prompt state counts only
    /// on two reads in a row: a trust question that is half drawn can have
    /// its selection mark at the cursor before its trust sentence is on
    /// the screen. `nil` is a read that failed; it resets the count.
    struct StartWatch {
        private var promptSeen = false

        mutating func take(_ state: ScreenState.Value?) -> AgentState? {
            switch state {
            case .trustDialog:
                return .trustQuestion
            case .working, .waitingOnOwnJob, .permissionDialog:
                return .running
            case .promptEmpty, .promptHasText:
                if promptSeen { return .running }
                promptSeen = true
                return nil
            case .agentExited, .unknown, nil:
                promptSeen = false
                return nil
            }
        }
    }

    struct Started: Equatable {
        var session: String
        var scope: String
        var url: String
        var agent: String
        /// Nil when the command did not look at the pane.
        var state: AgentState?
        /// The seconds of the look, for the line of `unknown`.
        var waited: TimeInterval = 0

        var lines: [String] {
            var lines = ["session  \(session)", "scope    \(scope)", "url      \(url)", "agent    \(agent)"]
            switch state {
            case .trustQuestion:
                lines.append("""
                    state    the agent waits for your answer to its trust question about this folder; \
                    answer it in the pane at \(url)
                    """)
            case .unknown:
                lines.append("""
                    state    not known: the pane showed no known agent screen in \
                    \(String(format: "%g", waited)) s; look at the pane at \(url)
                    """)
            case .running, nil:
                break
            }
            return lines
        }

        func json() throws -> String {
            var object = ["session": session, "scope": scope, "url": url, "agent": agent]
            if let state { object["state"] = state.rawValue }
            let data = try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys, .withoutEscapingSlashes])
            return String(decoding: data, as: UTF8.self)
        }
    }

    /// Why no pane opened. Nothing changed.
    struct StartRefused: Error, LocalizedError, Equatable {
        var reason: String
        var errorDescription: String? { "foreman start: \(reason)\nnothing changed" }
    }

    /// The first live foreman among `rows` whose claimed scope is `scope`,
    /// holds it, or sits inside it: the conflict of `LOOP.md`, "One foreman
    /// for every scope". It reads a row with the two tests of `catch-up`.
    static func conflict(scope: String, rows: [[String: Any]]) -> (id: String, scope: String)? {
        for row in rows where RoundCommand.isLive(row) {
            let labels = RoundCommand.labels(row)
            guard isForeman(labels), let cwd = row["cwd"] as? String else { continue }
            let claimed = claimedScope(labels: labels, cwd: cwd)
            if ProjectStore.isPrefix(scope, of: claimed) || ProjectStore.isPrefix(claimed, of: scope) {
                return (row["id"] as? String ?? "?", claimed)
            }
        }
        return nil
    }

    /// `look` nil opens the pane and does not look at it.
    static func start(_ args: [String], look: StartLook? = nil, out: (String) -> Void) throws {
        let options = try StartOptions.parse(args)
        var started = try start(options)
        if let look, let port = options.port ?? KittermMain.readPort() {
            started.state = agentState(session: started.session, client: MCPHTTPClient(port: port), look: look)
            started.waited = look.wait
        }
        if options.json {
            out(try started.json())
        } else {
            started.lines.forEach(out)
        }
    }

    static func start(_ options: StartOptions) throws -> Started {
        // 1. the scope
        let scope = try ProjectCommand.canonicalRoot(options.scope)
        guard SessionLabels.isValidValue(scope) else {
            throw StartRefused(reason: """
                the scope \(scope) cannot be the value of the scope: label. A value holds \
                1 to \(SessionLabels.maxValueLength) characters of a-z, A-Z, 0-9 and . _ - : / \
                (no space); use a directory whose real path holds only those
                """)
        }

        // 2. the daemon and the conflict
        guard let port = options.port ?? KittermMain.readPort() else {
            throw StartRefused(reason: "no port file at \(DaemonPaths.portFile.path); start the daemon or pass --port")
        }
        let client = MCPHTTPClient(port: port)
        let rows = try RoundCommand.sessions(client).get { StartRefused(reason: $0) }
        if let held = conflict(scope: scope, rows: rows) {
            throw StartRefused(reason: """
                session \(held.id) is a live foreman with the scope \(held.scope), \
                which is, holds or sits inside \(scope); end it first
                """)
        }

        // 3. the pane
        let line = startLine(options.agent)
        let call = MCPTools.Call(method: "POST", path: "/api/sessions", jsonBody: [
            "name": paneName, "cwd": scope, "input": line + "\n",
            "labels": [crewKey: foremanCrew, SessionLabels.scopeKey: scope],
        ])
        switch client.send(call, timeout: RoundCommand.daemonTimeoutSeconds) {
        case .failure(let why):
            throw StartRefused(reason: "no answer on port \(port) (\(why))")
        case .success(let status, _, let data):
            let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
            guard status == 201 || status == 200, let id = json?["id"] as? String else {
                let detail = json?["error"] as? String ?? String(decoding: data.prefix(200), as: UTF8.self)
                throw StartRefused(reason: "port \(port) answered \(status) to POST /api/sessions: \(detail)")
            }
            let page = json?["pagePath"] as? String ?? "/?session=\(id)"
            return Started(session: id, scope: scope, url: "http://127.0.0.1:\(port)\(page)", agent: line)
        }
    }

    /// Step 4. Reads the pane with `ScreenStateReport.read`, the read of
    /// the `screen_state` tool, each `look.poll` seconds for `look.wait`
    /// seconds at most. A read that fails is no known state: the pane is
    /// open, so the look never fails the command.
    static func agentState(session: String, client: MCPHTTPClient, look: StartLook) -> AgentState {
        let deadline = Date().addingTimeInterval(look.wait)
        var watch = StartWatch()
        while true {
            let reading = try? ScreenStateReport.read(
                arguments: ["session": session], client: client, timeout: RoundCommand.daemonTimeoutSeconds
            ).get()
            if let state = watch.take(reading?.answer.result.state) { return state }
            guard Date().addingTimeInterval(look.poll) < deadline else { return .unknown }
            Thread.sleep(forTimeInterval: look.poll)
        }
    }
}
