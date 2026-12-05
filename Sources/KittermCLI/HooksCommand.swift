#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import KittermDaemon
import KittermProtocol

/// `kitterm hooks` — print or install agent hook configuration, or relay an
/// Antigravity CLI / Gemini CLI command hook payload on stdin to the local
/// kitterm daemon.
///
/// Subcommands / flags:
/// - `kitterm hooks [--agent claude|gemini|agy]` — print the hook block JSON
///   (default `claude` for backwards compatibility with existing scripts).
/// - `kitterm hooks install [--agent agy|gemini] [--dir <path>]` — install
///   kitterm's hooks: for `agy` (default), merge the `"kitterm"` group into
///   `<dir>/hooks.json` (default `~/.gemini/config`); for `gemini`, merge into
///   `<dir>/settings.json` (default `~/.gemini`). Preserves all other groups.
/// - `kitterm hooks relay [--port <n>]` — read a hook JSON payload from stdin,
///   enforce `RoundGuard` when `KITTERM_ROUND_GUARD=1`, POST to
///   `http://127.0.0.1:<port>/api/hooks` with `X-Kitterm-Session`, and print
///   valid JSON (`{"decision":"allow"}` for Antigravity `PreToolUse`/`Stop`,
///   `{}` otherwise) so the agent never breaks outside kitterm.
enum HooksCommand {
    static let usage = """
    usage: kitterm hooks [--agent claude|gemini|agy]
           kitterm hooks install [--agent agy|gemini] [--dir <path>]
           kitterm hooks relay [--port <n>]
    """

    static var defaultAgyDirectory: String {
        NSHomeDirectory() + "/.gemini/config"
    }

    static var defaultGeminiDirectory: String {
        if let dir = ProcessInfo.processInfo.environment["GEMINI_CLI_HOME"], !dir.isEmpty { return dir }
        return NSHomeDirectory() + "/.gemini"
    }

    static func run<S: Sequence>(
        _ args: S,
        out: (String) -> Void = { print($0) },
        input: () -> Data = { FileHandle.standardInput.readDataToEndOfFile() }
    ) throws where S.Element == String {
        let array = Array(args)
        switch array.first {
        case "install":
            try install(Array(array.dropFirst()), out: out)
        case "relay":
            let code = try relay(Array(array.dropFirst()), input: input, out: out)
            if code != 0 { exit(code) }
        default:
            let agent = try parsePrintAgent(array)
            switch agent {
            case .claude:
                out(AgentHooks.settingsJSON(port: KittermMain.readPort() ?? KittermConstants.defaultPort))
            case .gemini:
                out(AgentHooks.geminiSettingsJSON())
            case .agy:
                out(AgentHooks.agyHooksJSON())
            }
        }
    }

    enum Agent: String {
        case claude
        case gemini
        case agy
    }

    private static func parsePrintAgent(_ args: [String]) throws -> Agent {
        var agent = Agent.claude
        var index = 0
        while index < args.count {
            let arg = args[index]
            switch arg {
            case "--agy":
                agent = .agy
            case "--gemini":
                agent = .gemini
            case "--claude":
                agent = .claude
            case "--agent":
                guard index + 1 < args.count else { throw CLIError.usage("--agent needs a value\n\(usage)") }
                guard let parsed = Agent(rawValue: args[index + 1]) else {
                    throw CLIError.usage("unknown agent \(args[index + 1]); expected claude, gemini, or agy\n\(usage)")
                }
                agent = parsed
                index += 1
            case _ where arg.hasPrefix("--agent="):
                let raw = String(arg.dropFirst("--agent=".count))
                guard let parsed = Agent(rawValue: raw) else {
                    throw CLIError.usage("unknown agent \(raw); expected claude, gemini, or agy\n\(usage)")
                }
                agent = parsed
            default:
                throw CLIError.usage("unknown option \(arg)\n\(usage)")
            }
            index += 1
        }
        return agent
    }

    // MARK: - install (Antigravity hooks.json / Gemini CLI settings.json)

    static func install(_ args: [String], out: (String) -> Void) throws {
        var agent: Agent = .agy
        var directory: String?
        var index = 0
        while index < args.count {
            let arg = args[index]
            switch arg {
            case "--agy":
                agent = .agy
            case "--gemini":
                agent = .gemini
            case "--agent":
                guard index + 1 < args.count else { throw CLIError.usage("--agent needs a value\n\(usage)") }
                let raw = args[index + 1]
                guard let parsed = Agent(rawValue: raw), parsed == .agy || parsed == .gemini else {
                    throw CLIError.usage("hooks install supports --agent agy or --agent gemini (for Claude Code, merge `kitterm hooks` into ~/.claude/settings.json)\n\(usage)")
                }
                agent = parsed
                index += 1
            case _ where arg.hasPrefix("--agent="):
                let raw = String(arg.dropFirst("--agent=".count))
                guard let parsed = Agent(rawValue: raw), parsed == .agy || parsed == .gemini else {
                    throw CLIError.usage("hooks install supports --agent agy or --agent gemini\n\(usage)")
                }
                agent = parsed
            case "--dir":
                guard index + 1 < args.count else { throw CLIError.usage("--dir needs a value\n\(usage)") }
                directory = args[index + 1]
                index += 1
            case _ where arg.hasPrefix("--dir="):
                directory = String(arg.dropFirst("--dir=".count))
            default:
                throw CLIError.usage("unknown option \(arg)\n\(usage)")
            }
            index += 1
        }
        switch agent {
        case .agy:
            let targetDir = resolveDirectory(directory) ?? defaultAgyDirectory
            try installAgy(directory: targetDir, out: out)
        case .gemini:
            let targetDir = resolveDirectory(directory) ?? defaultGeminiDirectory
            try installGemini(directory: targetDir, out: out)
        case .claude:
            throw CLIError.usage("hooks install supports --agent agy or --agent gemini\n\(usage)")
        }
    }

    /// Merge kitterm's Antigravity hook group (`"kitterm"`) into
    /// `<directory>/hooks.json`, preserving every other hook group.
    static func installAgy(directory: String, out: (String) -> Void) throws {
        let root = URL(fileURLWithPath: directory, isDirectory: true)
        let hooksFile = root.appendingPathComponent("hooks.json")
        let existed = FileManager.default.fileExists(atPath: hooksFile.path)
        let existingBytes = try? Data(contentsOf: hooksFile)

        var config: [String: Any]
        if let existingBytes, !existingBytes.isEmpty {
            guard let object = try? JSONSerialization.jsonObject(with: existingBytes) as? [String: Any] else {
                throw CLIError.usage("\(hooksFile.path) is not a JSON object; fix it before installing")
            }
            config = object
        } else {
            config = [:]
        }

        config["kitterm"] = AgentHooks.agyHookGroup()

        let encoded = try JSONSerialization.data(
            withJSONObject: config,
            options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        ) + Data("\n".utf8)

        if existingBytes == encoded {
            out("unchanged \(hooksFile.path)")
            return
        }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try encoded.write(to: hooksFile, options: .atomic)
        out("\(existed ? "updated" : "wrote") \(hooksFile.path)")
    }

    private static func resolveDirectory(_ path: String?) -> String? {
        guard let path, !path.isEmpty else { return nil }
        if path == "~" || path.hasPrefix("~/") {
            return NSHomeDirectory() + path.dropFirst()
        }
        if path.hasPrefix("/") { return path }
        return FileManager.default.currentDirectoryPath + "/" + path
    }

    /// Merge kitterm's Gemini CLI hooks into `<directory>/settings.json`,
    /// preserving all other keys and non-kitterm hook entries.
    static func installGemini(directory: String, out: (String) -> Void) throws {
        let root = URL(fileURLWithPath: directory, isDirectory: true)
        let settingsFile = root.appendingPathComponent("settings.json")
        let existed = FileManager.default.fileExists(atPath: settingsFile.path)
        let existingBytes = try? Data(contentsOf: settingsFile)

        var settings: [String: Any]
        if let existingBytes {
            guard let object = try? JSONSerialization.jsonObject(with: existingBytes) as? [String: Any] else {
                throw CLIError.usage("\(settingsFile.path) is not a JSON object; fix it before installing")
            }
            settings = object
        } else {
            settings = [:]
        }

        var hooksConfig = settings["hooksConfig"] as? [String: Any] ?? [:]
        hooksConfig["enabled"] = true
        settings["hooksConfig"] = hooksConfig

        var hooks = settings["hooks"] as? [String: Any] ?? [:]
        for (eventName, desiredGroups) in AgentHooks.geminiHookEntries() {
            let existingGroups = hooks[eventName] as? [[String: Any]] ?? []
            let filtered = existingGroups.filter { !isKittermRelayGroup($0) }
            hooks[eventName] = filtered + desiredGroups
        }
        settings["hooks"] = hooks

        let encoded = try JSONSerialization.data(
            withJSONObject: settings,
            options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        ) + Data("\n".utf8)

        if existingBytes == encoded {
            out("unchanged \(settingsFile.path)")
            return
        }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try encoded.write(to: settingsFile, options: .atomic)
        out("\(existed ? "updated" : "wrote") \(settingsFile.path)")
    }

    private static func isKittermRelayGroup(_ group: [String: Any]) -> Bool {
        guard let list = group["hooks"] as? [[String: Any]], !list.isEmpty else { return false }
        return list.allSatisfy { hook in
            (hook["name"] as? String) == "kitterm"
                || ((hook["command"] as? String)?.contains("kitterm hooks relay") == true)
        }
    }

    // MARK: - relay (stdin -> POST /api/hooks -> stdout)

    static let relayTimeoutSeconds: TimeInterval = 5

    static func relay(
        _ args: [String],
        input: () -> Data,
        sessionID: String? = ProcessInfo.processInfo.environment["KITTERM_SESSION_ID"],
        roundGuardEnabled: Bool = ProcessInfo.processInfo.environment["KITTERM_ROUND_GUARD"] == "1",
        portProvider: () -> Int? = { KittermMain.readPort() },
        post: ((Int, String, Data) -> Data?)? = nil,
        out: (String) -> Void,
        err: (String) -> Void = { writeError($0 + "\n") }
    ) throws -> Int32 {
        var explicitPort: Int?
        var index = 0
        while index < args.count {
            let arg = args[index]
            switch arg {
            case "--port":
                guard index + 1 < args.count else { throw CLIError.usage("--port needs a value\n\(usage)") }
                guard let n = Int(args[index + 1]), (1...65535).contains(n) else {
                    throw CLIError.usage("--port takes a port number, not \(args[index + 1])\n\(usage)")
                }
                explicitPort = n
                index += 1
            default:
                throw CLIError.usage("unknown option \(arg)\n\(usage)")
            }
            index += 1
        }
        let body = input()
        let parsed = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any]
        let agyEvent = parsed?["hookEventName"] as? String
        let fallbackOutput = (agyEvent == "PreToolUse" || agyEvent == "Stop")
            ? #"{"decision":"allow"}"#
            : "{}"

        // When a crew session sets KITTERM_ROUND_GUARD=1, enforce RoundGuard
        // before relaying to the daemon:
        // - Antigravity CLI `PreToolUse` -> stdout `{"decision":"deny","reason":...}` (exit 0)
        // - Gemini CLI `BeforeTool` -> stderr reason (exit 2)
        if roundGuardEnabled, let object = parsed {
            if agyEvent == "PreToolUse" {
                if let reason = RoundGuard.agyRefusal(object: object) {
                    let message = "kitterm round guard refused: \(reason). A crew session never does this; "
                        + "post a BLOCKER note if the round needs it."
                    out(RoundGuard.agyDenyJSON(reason: message))
                    return 0
                }
            } else if (object["hook_event_name"] as? String) == "BeforeTool" {
                let code = RoundGuard.run([], input: { body }, out: { _ in }, err: err)
                if code != 0 {
                    return code
                }
            }
        }
        guard let sessionID, !sessionID.isEmpty,
              let port = explicitPort ?? portProvider(),
              !body.isEmpty
        else {
            out(fallbackOutput)
            return 0
        }
        let sender = post ?? defaultPost
        if let response = sender(port, sessionID, body),
           !response.isEmpty,
           (try? JSONSerialization.jsonObject(with: response)) is [String: Any] {
            out(String(decoding: response, as: UTF8.self))
        } else {
            out(fallbackOutput)
        }
        return 0
    }

    private static func defaultPost(port: Int, sessionID: String, body: Data) -> Data? {
        guard let url = URL(string: "http://127.0.0.1:\(port)/api/hooks") else { return nil }
        var request = URLRequest(url: url, timeoutInterval: relayTimeoutSeconds)
        request.httpMethod = "POST"
        request.setValue("127.0.0.1:\(port)", forHTTPHeaderField: "Host")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(sessionID, forHTTPHeaderField: "X-Kitterm-Session")
        request.httpBody = body

        let sem = DispatchSemaphore(value: 0)
        nonisolated(unsafe) var responseData: Data?
        let task = URLSession.shared.dataTask(with: request) { data, response, error in
            defer { sem.signal() }
            guard error == nil, let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
                return
            }
            responseData = data
        }
        task.resume()
        if sem.wait(timeout: .now() + relayTimeoutSeconds + 2) == .timedOut {
            task.cancel()
            return nil
        }
        return responseData
    }
}
