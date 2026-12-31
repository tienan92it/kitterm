import Foundation
import XCTest

@testable import KittermCLI

/// The step `kitterm upgrade` starts with, with a fake `curl` first on `PATH`
/// and a fake installer. No test here uses the network, runs the real
/// installer, or runs `kitterm upgrade`.
final class InstallerStepTests: XCTestCase {
    private var dir: URL!
    private var ran: URL { dir.appendingPathComponent("ran") }

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("installer-step-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: dir)
    }

    func testARefusedDownloadIsAFailedUpgrade() throws {
        try fakeCurl(installer: "", exit: 22, error: "curl: (22) The requested URL returned error: 403")
        let result = upgradeStep()
        XCTAssertEqual(result.failure, """
            upgrade failed: curl: (22) The requested URL returned error: 403
            The installer could not be downloaded from https://kitterm.dev/install.sh; nothing changed.
            """)
        XCTAssertEqual(try requests(), "-fsSL https://kitterm.dev/install.sh\n")
    }

    func testADownloadThatStopsHalfwayRunsNothing() throws {
        try fakeCurl(installer: "touch \"$RAN\"", exit: 18, error: "curl: (18) end of response with bytes missing")
        let failure = try XCTUnwrap(upgradeStep().failure)
        XCTAssertTrue(failure.contains("curl: (18) end of response with bytes missing"), failure)
        XCTAssertFalse(FileManager.default.fileExists(atPath: ran.path))
    }

    func testAnEmptyDownloadIsAFailedUpgrade() throws {
        for installer in ["", "\n \n"] {
            try fakeCurl(installer: installer)
            XCTAssertEqual(upgradeStep().failure, """
                upgrade failed: the download is empty
                The installer could not be downloaded from https://kitterm.dev/install.sh; nothing changed.
                """)
        }
    }

    func testAGoodDownloadRunsWithTheUpgradeEnvironment() throws {
        try fakeCurl(installer: """
            set -eu
            echo "quiet on success"
            echo "$KITTERM_PREFIX|$KITTERM_DEFER_RESTART|$KITTERM_VERSION" > "$RAN"
            """)
        let result = upgradeStep()
        XCTAssertNil(result.failure)
        XCTAssertEqual(result.err, "")
        XCTAssertEqual(
            try String(contentsOf: ran, encoding: .utf8),
            "\(dir.appendingPathComponent("prefix").path)|1|v1.2.3\n"
        )
    }

    func testAnInstallerThatFailsShowsAllItPrinted() throws {
        try fakeCurl(installer: "echo '==> a step'; echo 'error: a reason' >&2; exit 3")
        let result = upgradeStep()
        XCTAssertEqual(result.failure, "upgrade failed: installer exited with status 3")
        XCTAssertEqual(result.err, "==> a step\nerror: a reason\n")
    }

    // MARK: - Runs

    /// `failure` is the text that `kitterm upgrade` prints after `error: `.
    private func upgradeStep() -> (failure: String?, err: String) {
        var err = ""
        do {
            try InstallerStep.run(
                prefix: dir.appendingPathComponent("prefix"),
                environment: [
                    "PATH": "\(dir.path):/usr/bin:/bin",
                    "RAN": ran.path,
                    "KITTERM_VERSION": "v1.2.3",
                    "KITTERM_PREFIX": "/the/callers/own",
                ],
                err: { err += $0 }
            )
            return (nil, err)
        } catch {
            return (error.localizedDescription, err)
        }
    }

    private func requests() throws -> String {
        try String(contentsOf: dir.appendingPathComponent("requests"), encoding: .utf8)
    }

    private func fakeCurl(installer: String, exit: Int = 0, error: String = "") throws {
        try installer.write(to: dir.appendingPathComponent("installer"), atomically: true, encoding: .utf8)
        let curl = dir.appendingPathComponent("curl")
        try """
            #!/bin/sh
            echo "$@" >> '\(dir.path)/requests'
            cat '\(dir.path)/installer'
            [ -z '\(error)' ] || echo '\(error)' >&2
            exit \(exit)
            """.write(to: curl, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: curl.path)
    }
}
