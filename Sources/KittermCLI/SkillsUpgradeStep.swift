import Foundation

/// The last step of `kitterm upgrade`: the binary that the installer just
/// wrote runs `skills update`, because the running binary holds the old
/// skill text. A failure prints its reason and returns, so a skill never
/// fails an upgrade.
enum SkillsUpgradeStep {
    /// Run `<binary> skills update`. Each line it prints goes to `out`,
    /// except `unchanged`, so an upgrade with nothing to update stays quiet.
    static func run(binary: URL, out: (String) -> Void, err: (String) -> Void) {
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
            return
        }
        // Read before waiting: a full pipe buffer would deadlock the child.
        let output = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            let reason = output.isEmpty ? "no output" : output
            err("skills not updated: `\(binary.path) skills update` exited \(process.terminationStatus): \(reason)")
            return
        }
        for line in output.split(separator: "\n") where !line.hasPrefix("unchanged ") {
            out(String(line))
        }
    }
}
