import Foundation

/// The last step of `kitterm upgrade`: the binary that the installer just
/// wrote runs `skills update`, because the running binary holds the old
/// skill text. A failure prints its reason and returns, so a skill never
/// fails an upgrade.
enum SkillsUpgradeStep {
    /// The line of `skills update` when no default directory holds a skill.
    static let nothingInstalled = "no kitterm skill installed"
    /// The first word of a line that names a file `skills update` handled.
    private static let fileVerbs = ["updated ", "wrote ", "edited ", "missing "]

    /// Run `<binary> skills update`. Each line it prints goes to `out`,
    /// except `unchanged` and `nothingInstalled`, so an upgrade with nothing
    /// to update stays quiet. After a failed run the lines of the files it
    /// handled still go to `out`, and the rest is the reason on `err`. The
    /// answer is true when the run wrote a skill file.
    @discardableResult
    static func run(binary: URL, out: (String) -> Void, err: (String) -> Void) -> Bool {
        let process = Process()
        process.executableURL = binary
        process.arguments = ["skills", "update"]
        // One pipe for both streams: a failure's reason is whatever it printed.
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        do {
            try process.run()
        } catch {
            err("skills not updated: \(binary.path): \(error.localizedDescription)")
            return false
        }
        // Read before waiting: a full pipe buffer would deadlock the child.
        let output = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        process.waitUntilExit()
        let lines = output.split(separator: "\n").map(String.init)
            .filter { !$0.hasPrefix("unchanged ") && $0 != nothingInstalled }
        let wrote = lines.contains { $0.hasPrefix("updated ") || $0.hasPrefix("wrote ") }
        guard process.terminationStatus == 0 else {
            let handled = lines.filter { line in fileVerbs.contains { line.hasPrefix($0) } }
            handled.forEach(out)
            let rest = lines.filter { !handled.contains($0) }
            let reason = rest.isEmpty ? "no output" : rest.joined(separator: "\n")
            err("skills not updated: `\(binary.path) skills update` exited \(process.terminationStatus): \(reason)")
            return wrote
        }
        lines.forEach(out)
        return wrote
    }

    /// What `kitterm upgrade` prints when the staged version already runs.
    /// It says `nothing changed` only when no skill file was written.
    static func alreadyNewest(version: String, skillsWritten: Bool) -> String {
        skillsWritten
            ? "kitterm \(version) is already the newest release; the skills above were updated"
            : "kitterm \(version) is already the newest release — nothing changed"
    }
}
