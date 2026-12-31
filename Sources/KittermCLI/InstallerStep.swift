import Foundation

/// The first step of `kitterm upgrade`: download the official installer, then
/// run it. Both parts throw, so a failure ends the upgrade before
/// `skills update` and before any takeover.
enum InstallerStep {
    static let url = "https://kitterm.dev/install.sh"

    /// Installs into `prefix` with the caller's `environment`, which can name
    /// `KITTERM_VERSION`. The installer is told not to restart the daemon.
    /// `err` gets everything the installer printed when it fails.
    static func run(prefix: URL, environment: [String: String], err: (String) -> Void) throws {
        let script = try download(environment: environment)

        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", script]
        // The installer asks nothing; it must not read the user's terminal.
        process.standardInput = FileHandle.nullDevice
        var environment = environment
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
            err(output)
            throw CLIError.upgradeFailed(
                detail: "installer exited with status \(process.terminationStatus)"
            )
        }
    }

    /// The installer's text. Not `curl … | sh`: a pipe reports the status of
    /// `sh` alone, and `sh` with no input succeeds.
    private static func download(environment: [String: String]) throws -> String {
        let process = Process()
        // Through `env`, so `curl` is the one on the caller's PATH.
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = ["curl", "-fsSL", url]
        process.environment = environment
        let body = Pipe()
        let errors = Pipe()
        process.standardOutput = body
        process.standardError = errors
        do {
            try process.run()
        } catch {
            throw downloadFailed(error.localizedDescription)
        }
        // One after the other is safe: with `-sS` curl writes one error line,
        // which cannot fill the second pipe.
        let script = String(decoding: body.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        let reason = String(decoding: errors.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            throw downloadFailed(reason.isEmpty ? "curl exited \(process.terminationStatus)" : reason)
        }
        guard !script.allSatisfy(\.isWhitespace) else {
            throw downloadFailed("the download is empty")
        }
        return script
    }

    private static func downloadFailed(_ reason: String) -> CLIError {
        .upgradeFailed(detail: "\(reason)\nThe installer could not be downloaded from \(url); nothing changed.")
    }
}
