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

    private func run(_ binary: URL) -> (out: [String], err: [String], wrote: Bool) {
        var out: [String] = []
        var err: [String] = []
        let wrote = SkillsUpgradeStep.run(binary: binary, out: { out.append($0) }, err: { err.append($0) })
        return (out, err, wrote)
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
        XCTAssertTrue(result.wrote)
    }

    /// A failed update prints its reason and returns: the step cannot throw,
    /// so it cannot fail the upgrade. The files that the run did update are
    /// still named, and the failed file is in the reason.
    func testAFailedUpdatePrintsItsReasonAndTheUpdatedLines() throws {
        let fake = try binary("""
            echo 'failed /s/foreman-loop/SKILL.md: no permission'
            echo 'updated /s/triage/SKILL.md'
            echo 'unchanged /s/review-crew/SKILL.md'
            echo 'error: skills update failed: 1 of the files could not be written' >&2
            exit 1
            """)
        let result = run(fake)
        XCTAssertEqual(result.out, ["updated /s/triage/SKILL.md"])
        XCTAssertEqual(result.err.count, 1)
        XCTAssertTrue(result.err[0].hasPrefix("skills not updated: `\(fake.path) skills update` exited 1: "), result.err[0])
        XCTAssertTrue(result.err[0].contains("failed /s/foreman-loop/SKILL.md: no permission"), result.err[0])
        XCTAssertTrue(result.err[0].contains("error: skills update failed"), result.err[0])
        XCTAssertFalse(result.err[0].contains("unchanged"), result.err[0])
        XCTAssertTrue(result.wrote)
    }

    /// With no skill installed, and with nothing to update, the step prints
    /// nothing and reports that it wrote nothing.
    func testTheStepStaysQuietWithNoSkillAndWithNothingToUpdate() throws {
        for script in ["echo 'no kitterm skill installed'", "echo 'unchanged /s/triage/SKILL.md'", "true"] {
            let result = run(try binary(script))
            XCTAssertEqual(result.out, [], script)
            XCTAssertEqual(result.err, [], script)
            XCTAssertFalse(result.wrote, script)
        }
        // An edited file is named, and it is no write.
        let edited = run(try binary("echo 'edited /s/triage/SKILL.md (x overwrites the edits)'"))
        XCTAssertEqual(edited.out.count, 1)
        XCTAssertFalse(edited.wrote)
        // The real command prints the line that the step drops.
        var lines: [String] = []
        try SkillsCommand.run(["update"], defaults: [(.agy, dir.appendingPathComponent("none").path)]) { lines.append($0) }
        XCTAssertEqual(lines, [SkillsUpgradeStep.nothingInstalled])
    }

    /// `kitterm upgrade` says `nothing changed` only when no skill was written.
    func testTheUpgradeLineSaysNothingChangedOnlyWhenNoSkillWasWritten() {
        XCTAssertEqual(
            SkillsUpgradeStep.alreadyNewest(version: "v1.2.3", skillsWritten: false),
            "kitterm v1.2.3 is already the newest release — nothing changed"
        )
        let line = SkillsUpgradeStep.alreadyNewest(version: "v1.2.3", skillsWritten: true)
        XCTAssertFalse(line.contains("nothing changed"), line)
        XCTAssertTrue(line.contains("v1.2.3") && line.contains("skills"), line)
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
