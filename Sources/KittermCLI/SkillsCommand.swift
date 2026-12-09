import Foundation

/// `kitterm skills install|list` — the reference foreman skills under
/// `examples/foreman/`, embedded in the binary as `ForemanSkills`, written
/// where Antigravity CLI (default), Gemini CLI, or Claude Code reads a skill:
/// `<dir>/<name>/SKILL.md`, with the crew policy and settings files beside
/// the `foreman-loop` skill.
enum SkillsCommand {
    static let usage = "usage: kitterm skills install [--agent agy|gemini|claude] [--dir <path>] | list"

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

    /// Run one subcommand. `out` takes every line meant for stdout, so a
    /// test reads what the user would.
    static func run<S: Sequence>(_ args: S, out: (String) -> Void = { print($0) }) throws
    where S.Element == String {
        let array = Array(args)
        switch array.first {
        case "install":
            try install(directory: try directory(Array(array.dropFirst())), out: out)
        case "list":
            guard array.count == 1 else { throw CLIError.usage(usage) }
            list(out: out)
        default:
            throw CLIError.usage(usage)
        }
    }

    /// Parse `[--agent agy|gemini|claude] [--dir <path>]`. A relative path is
    /// taken from the cwd; a leading `~` is the home directory.
    private static func directory(_ args: [String]) throws -> String {
        var directory: String?
        var agent: String?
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
                agent = args[index + 1]
                index += 2
                continue
            case _ where arg.hasPrefix("--agent="):
                agent = String(arg.dropFirst("--agent=".count))
            default:
                throw CLIError.usage("unknown option \(arg)\n\(usage)")
            }
            index += 1
        }
        if let directory {
            guard !directory.isEmpty else { throw CLIError.usage("--dir needs a value") }
            if directory == "~" || directory.hasPrefix("~/") {
                return NSHomeDirectory() + directory.dropFirst()
            }
            if directory.hasPrefix("/") { return directory }
            return FileManager.default.currentDirectoryPath + "/" + directory
        }
        switch agent {
        case nil, "agy":
            return agyDefaultDirectory
        case "gemini":
            return geminiDefaultDirectory
        case "claude":
            return claudeDefaultDirectory
        case let other?:
            throw CLIError.usage("unknown agent \(other); expected agy, gemini, or claude\n\(usage)")
        }
    }

    /// Write every skill to `<dir>/<name>/SKILL.md`, and each support file
    /// (`foreman-loop/crew-settings.json`) to its path under `<dir>`. Print
    /// one line per file: `wrote` for a new file, `updated` for a file whose
    /// bytes differed, `unchanged` for a file that already matched. An
    /// unchanged file is not rewritten, so its mtime stays.
    static func install(directory: String, out: (String) -> Void) throws {
        let root = URL(fileURLWithPath: directory, isDirectory: true)
        for (path, contents) in ForemanSkills.installed {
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

    /// One line per skill: the name and the description from its frontmatter.
    static func list(out: (String) -> Void) {
        for (name, contents) in ForemanSkills.files {
            out("\(name)\t\(ForemanSkills.description(of: contents))")
        }
    }
}
