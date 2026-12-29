import Foundation

/// `kitterm skills install|check|update|list` — the reference foreman skills under
/// `examples/foreman/`, embedded in the binary as `ForemanSkills`, written
/// where Antigravity CLI (default), Gemini CLI, or Claude Code reads a skill:
/// `<dir>/<name>/SKILL.md`, with the crew policy and settings files beside
/// the `foreman-loop` skill. `--agent` selects the variant of the skill text
/// as well as the directory: each variant starts its own agent. `check`
/// names the state of each installed file and writes nothing; `update`
/// rewrites the files that are `behind` (`SkillHistory`).
enum SkillsCommand {
    static let usage =
        "usage: kitterm skills install|check|update [--agent agy|gemini|claude] [--dir <path>] | list"

    /// Where `install` writes without `--dir` or `--agent` (Antigravity CLI default).
    static var defaultDirectory: String {
        agyDefaultDirectory
    }

    static var agyDefaultDirectory: String {
        NSHomeDirectory() + "/.gemini/config/skills"
    }

    static var geminiDefaultDirectory: String {
        if let dir = ProcessInfo.processInfo.environment["GEMINI_CLI_HOME"], !dir.isEmpty {
            return dir + "/skills"
        }
        return NSHomeDirectory() + "/.gemini/skills"
    }

    static var claudeDefaultDirectory: String {
        if let dir = ProcessInfo.processInfo.environment["CLAUDE_CONFIG_DIR"], !dir.isEmpty {
            return dir + "/skills"
        }
        return NSHomeDirectory() + "/.claude/skills"
    }

    /// The default directory of each agent, in the order `check` and
    /// `update` visit them.
    static var defaultDirectories: [(agent: SkillAgent, directory: String)] {
        [(.agy, agyDefaultDirectory), (.gemini, geminiDefaultDirectory), (.claude, claudeDefaultDirectory)]
    }

    /// Run one subcommand. `out` takes every line meant for stdout, so a
    /// test reads what the user would. A test passes its own `defaults` and
    /// `known` hashes, so it never reads the real home.
    static func run<S: Sequence>(
        _ args: S,
        defaults: [(agent: SkillAgent, directory: String)] = defaultDirectories,
        known: [String: Set<String>] = SkillHistory.hashes,
        out: (String) -> Void = { print($0) }
    ) throws where S.Element == String {
        let array = Array(args)
        switch array.first {
        case "install":
            let target = try target(Array(array.dropFirst()), defaults: defaults)
            try install(directory: target.directory, agent: target.agent, out: out)
        case "check", "update":
            let options = try options(Array(array.dropFirst()))
            let targets: [(directory: String, agent: SkillAgent)]
            if options.directory == nil, options.agent == nil {
                // No flag: every default directory that holds a kitterm skill.
                targets = defaults.filter { holdsSkill($0.directory) }.map { ($0.directory, $0.agent) }
                if targets.isEmpty { out("no kitterm skill installed") }
            } else {
                targets = [try target(Array(array.dropFirst()), defaults: defaults)]
            }
            for target in targets {
                let hint = installCommand(directory: target.directory, agent: target.agent, defaults: defaults)
                let files = try inspect(directory: target.directory, agent: target.agent, known: known)
                if array.first == "check" {
                    files.forEach { out(line($0, hint: hint)) }
                } else {
                    try update(files, hint: hint, out: out)
                }
            }
        case "list":
            guard array.count == 1 else { throw CLIError.usage(usage) }
            list(out: out)
        default:
            throw CLIError.usage(usage)
        }
    }

    /// Parse `[--agent agy|gemini|claude] [--dir <path>]`. The agent, `agy`
    /// when absent, selects the variant; without `--dir` it also selects the
    /// directory. A relative path is taken from the cwd; a leading `~` is the
    /// home directory.
    private static func target(
        _ args: [String], defaults: [(agent: SkillAgent, directory: String)]
    ) throws -> (directory: String, agent: SkillAgent) {
        let options = try options(args)
        let agent = options.agent ?? .agy
        guard let directory = options.directory else {
            guard let found = defaults.first(where: { $0.agent == agent }) else {
                throw CLIError.usage("no default directory for \(agent.rawValue); give --dir")
            }
            return (found.directory, agent)
        }
        if directory == "~" || directory.hasPrefix("~/") {
            return (NSHomeDirectory() + directory.dropFirst(), agent)
        }
        if directory.hasPrefix("/") { return (directory, agent) }
        return (FileManager.default.currentDirectoryPath + "/" + directory, agent)
    }

    /// The two flags as typed: nil for a flag that is absent.
    private static func options(_ args: [String]) throws -> (directory: String?, agent: SkillAgent?) {
        var directory: String?
        var agentName: String?
        var index = 0
        while index < args.count {
            let arg = args[index]
            switch arg {
            case "--dir":
                guard index + 1 < args.count else { throw CLIError.usage("--dir needs a value") }
                directory = args[index + 1]
                index += 2
                continue
            case _ where arg.hasPrefix("--dir="):
                directory = String(arg.dropFirst("--dir=".count))
            case "--agent":
                guard index + 1 < args.count else { throw CLIError.usage("--agent needs a value") }
                agentName = args[index + 1]
                index += 2
                continue
            case _ where arg.hasPrefix("--agent="):
                agentName = String(arg.dropFirst("--agent=".count))
            default:
                throw CLIError.usage("unknown option \(arg)\n\(usage)")
            }
            index += 1
        }
        var agent: SkillAgent?
        if let agentName {
            guard let named = SkillAgent(rawValue: agentName) else {
                throw CLIError.usage("unknown agent \(agentName); expected agy, gemini, or claude\n\(usage)")
            }
            agent = named
        }
        if let directory, directory.isEmpty { throw CLIError.usage("--dir needs a value") }
        return (directory, agent)
    }

    /// Write the variant of every skill for `agent` to `<dir>/<name>/SKILL.md`, and each support file
    /// (`foreman-loop/crew-settings.json`) to its path under `<dir>`. Print
    /// one line per file: `wrote` for a new file, `updated` for a file whose
    /// bytes differed, `unchanged` for a file that already matched. An
    /// unchanged file is not rewritten, so its mtime stays.
    static func install(directory: String, agent: SkillAgent = .agy, out: (String) -> Void) throws {
        let root = URL(fileURLWithPath: directory, isDirectory: true)
        for (path, contents) in try ForemanSkills.installed(for: agent) {
            let file = root.appendingPathComponent(path)
            let folder = file.deletingLastPathComponent()
            let bytes = Data(contents.utf8)
            let verb: String
            if let existing = try? Data(contentsOf: file) {
                if existing == bytes {
                    out("unchanged \(file.path)")
                    continue
                }
                verb = "updated"
            } else {
                verb = "wrote"
            }
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try bytes.write(to: file, options: .atomic)
            out("\(verb) \(file.path)")
        }
    }

    // MARK: - check and update

    /// One installed file as `check` and `update` see it.
    struct InstalledFile {
        /// The path under the skills directory, `foreman-loop/SKILL.md`.
        let path: String
        let file: URL
        /// The text this binary writes for the agent.
        let contents: String
        let state: SkillState
        /// Why `update` never writes this file, whatever its bytes: it or
        /// its skill directory is a symlink, or it exists and cannot be
        /// read. Its state is then `edited`. Nil for every other file.
        let refusal: String?
    }

    /// True when `directory` holds the `SKILL.md` of one kitterm skill.
    static func holdsSkill(_ directory: String) -> Bool {
        ForemanSkills.files.contains {
            FileManager.default.fileExists(atPath: directory + "/" + $0.name + "/SKILL.md")
        }
    }

    /// The state of every file `install` writes for `agent` under
    /// `directory`. It reads and writes nothing else. Only a file that does
    /// not exist is `missing`: one that exists and cannot be read is
    /// `edited`, with the error as its reason.
    static func inspect(
        directory: String, agent: SkillAgent, known: [String: Set<String>] = SkillHistory.hashes
    ) throws -> [InstalledFile] {
        let root = URL(fileURLWithPath: directory, isDirectory: true)
        return try ForemanSkills.installed(for: agent).map { path, contents in
            let file = root.appendingPathComponent(path)
            func refused(_ reason: String) -> InstalledFile {
                InstalledFile(path: path, file: file, contents: contents, state: .edited, refusal: reason)
            }
            if isSymlink(file.deletingLastPathComponent().path) || isSymlink(file.path) {
                return refused("a symlink: kitterm does not write through it")
            }
            let data: Data?
            do {
                _ = try FileManager.default.attributesOfItem(atPath: file.path)
                data = try Data(contentsOf: file)
            } catch CocoaError.fileReadNoSuchFile, CocoaError.fileNoSuchFile {
                data = nil
            } catch {
                return refused("cannot be read, so kitterm does not write it: \(error.localizedDescription)")
            }
            let state = SkillHistory.state(of: data, expected: contents, known: known[path] ?? [])
            return InstalledFile(path: path, file: file, contents: contents, state: state, refusal: nil)
        }
    }

    private static func isSymlink(_ path: String) -> Bool {
        (try? FileManager.default.attributesOfItem(atPath: path)[.type] as? FileAttributeType) == .typeSymbolicLink
    }

    /// The command that overwrites the files of one directory.
    private static func installCommand(
        directory: String, agent: SkillAgent, defaults: [(agent: SkillAgent, directory: String)]
    ) -> String {
        let isDefault = defaults.contains { $0.agent == agent && $0.directory == directory }
        return "kitterm skills install --agent \(agent.rawValue)" + (isDefault ? "" : " --dir \(directory)")
    }

    /// `<state> <path>`, and for an `edited` file the reason in brackets.
    private static func line(_ file: InstalledFile, hint: String) -> String {
        let line = "\(file.state.rawValue) \(file.file.path)"
        guard file.state == .edited else { return line }
        return line + " (\(file.refusal ?? "\(hint) overwrites the edits"))"
    }

    /// Rewrite each `behind` file and print `updated`. A `current` file
    /// prints `unchanged`, and an `edited` file its `check` line. A missing
    /// support file is written (`wrote`) when the `SKILL.md` of its skill is
    /// current after this run; a missing skill stays `missing`, so `update`
    /// installs no skill.
    private static func update(_ files: [InstalledFile], hint: String, out: (String) -> Void) throws {
        var currentSkills: Set<String> = []
        for file in files {
            let skill = String(file.path.prefix { $0 != "/" })
            let isSkill = file.path.hasSuffix("/SKILL.md")
            switch file.state {
            case .current:
                if isSkill { currentSkills.insert(skill) }
                out("unchanged \(file.file.path)")
            case .behind:
                try Data(file.contents.utf8).write(to: file.file, options: .atomic)
                if isSkill { currentSkills.insert(skill) }
                out("updated \(file.file.path)")
            case .missing where !isSkill && currentSkills.contains(skill):
                try Data(file.contents.utf8).write(to: file.file, options: .atomic)
                out("wrote \(file.file.path)")
            case .edited, .missing:
                out(line(file, hint: hint))
            }
        }
    }

    /// One line per skill: the name and the description from its frontmatter.
    static func list(out: (String) -> Void) {
        for (name, contents) in ForemanSkills.files {
            out("\(name)\t\(ForemanSkills.description(of: contents))")
        }
    }
}
