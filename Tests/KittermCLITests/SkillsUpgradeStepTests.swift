import Foundation
import XCTest

@testable import KittermCLI

/// The step `kitterm upgrade` runs after the installer (`foreman-consistency`,
/// completion condition 4), with a fake binary: a shell script in a scratch
/// directory. No test here runs an installer or a real `kitterm`.
final class SkillsUpgradeStepTests: XCTestCase {
    private var dir: URL!

    override func setUpWithError() throws {
        dir = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("kitterm-upgrade-step-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: dir)
    }

    private func binary(_ script: String) throws -> URL {
        let file = dir.appendingPathComponent("kitterm")
        try Data("#!/bin/sh\n\(script)\n".utf8).write(to: file)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: file.path)
        return file
    }

    private func run(_ binary: URL) -> (out: [String], err: [String]) {
        var out: [String] = []
        var err: [String] = []
        SkillsUpgradeStep.run(binary: binary, out: { out.append($0) }, err: { err.append($0) })
        return (out, err)
    }

    /// The new binary gets `skills update`, and its lines reach the user,
    /// except the files that did not change.
    func testTheStepRunsSkillsUpdateAndRelaysItsLines() throws {
        let args = dir.appendingPathComponent("args")
        let fake = try binary("""
            echo "$@" > '\(args.path)'
            echo 'updated /s/foreman-loop/SKILL.md'
            echo 'edited /s/triage/SKILL.md (kitterm skills install --agent claude overwrites the edits)'
            echo 'unchanged /s/review-crew/SKILL.md'
            """)
        let result = run(fake)
        XCTAssertEqual(try String(contentsOf: args, encoding: .utf8), "skills update\n")
        XCTAssertEqual(
            result.out,
            [
                "updated /s/foreman-loop/SKILL.md",
                "edited /s/triage/SKILL.md (kitterm skills install --agent claude overwrites the edits)",
            ]
        )
        XCTAssertEqual(result.err, [])
    }

    /// A failed update prints its reason and returns: the step cannot throw,
    /// so it cannot fail the upgrade.
    func testAFailedUpdatePrintsItsReason() throws {
        let fake = try binary("echo 'updated /s/a'; echo 'error: disk full' >&2; exit 3")
        let result = run(fake)
        XCTAssertEqual(result.out, [], "a failed run relays nothing as done")
        XCTAssertEqual(result.err.count, 1)
        XCTAssertTrue(result.err[0].hasPrefix("skills not updated: `\(fake.path) skills update` exited 3: "), result.err[0])
        XCTAssertTrue(result.err[0].contains("error: disk full"), result.err[0])
    }

    /// A build with no `skills update`, or no binary at all, is a reason too.
    func testAMissingBinaryPrintsItsReason() {
        let missing = dir.appendingPathComponent("absent/kitterm")
        let result = run(missing)
        XCTAssertEqual(result.out, [])
        XCTAssertEqual(result.err.count, 1)
        XCTAssertTrue(result.err[0].hasPrefix("skills not updated: \(missing.path): "), result.err[0])
    }
}
