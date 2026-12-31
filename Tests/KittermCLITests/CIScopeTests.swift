import Foundation
import XCTest

/// `scripts/ci-scope.sh` on a scratch git repository: `main` holds the base,
/// the branch `change` holds a code commit (the sha before the push), and
/// each case adds the commit of the push. Then the list of the Linux step
/// is checked against the test sources of this checkout.
final class CIScopeTests: XCTestCase {
    private var scratch: URL!
    private var before = ""

    private static let script = CLIFixture.repositoryRoot
        .appendingPathComponent("scripts/ci-scope.sh").path

    override func setUpWithError() throws {
        guard FileManager.default.isExecutableFile(atPath: "/usr/bin/env"),
              try run("git", ["--version"]).status == 0,
              try run("sh", ["-c", "true"]).status == 0
        else { throw XCTSkip("git or sh is not available here") }
        scratch = FileManager.default.temporaryDirectory
            .appendingPathComponent("ci-scope-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
        try git("init", "-q", "-b", "main")
        try git("config", "user.email", "scope@example.invalid")
        try git("config", "user.name", "scope")
        try git("config", "commit.gpgsign", "false")
        try write("Sources/main.swift", "print(1)\n")
        try write("docs/goals/facts.md", "# Facts\n")
        try commit("base")
        try git("switch", "-q", "-c", "change")
        try write("Sources/main.swift", "print(2)\n")
        try commit("code")
        before = try sha("HEAD")
    }

    override func tearDownWithError() throws {
        if let scratch { try? FileManager.default.removeItem(at: scratch) }
    }

    // MARK: - docs

    func testOnlyGoalDocumentsAfterAGreenShaGivesDocs() throws {
        try write("docs/goals/chores/2026-01-01-sample.md", "- a record\n")
        try write("docs/goals/facts.md", "# Facts\n\n- one\n")
        try commit("record")
        let result = try scope()
        XCTAssertEqual(result.word, "docs", result.output)
        XCTAssertEqual(result.status, 0, result.output)
    }

    // MARK: - full, one case per reason

    func testAMissingArgumentGivesFull() throws {
        try commitRecord()
        try assertFull(try scope(arguments: [before, "HEAD"]), "usage:")
    }

    func testAnEmptyShaBeforeGivesFull() throws {
        try commitRecord()
        try assertFull(try scope(arguments: ["", "HEAD", "main"]), "an empty ref")
    }

    func testAShaBeforeThatDoesNotResolveGivesFull() throws {
        try commitRecord()
        let unknown = String(repeating: "0", count: 40)
        try assertFull(try scope(arguments: [unknown, "HEAD", "main"]), "cannot resolve '\(unknown)'")
    }

    func testAHeadThatDoesNotResolveGivesFull() throws {
        try commitRecord()
        try assertFull(try scope(arguments: [before, "no-such-ref", "main"]), "cannot resolve 'no-such-ref'")
    }

    func testABaseThatDoesNotResolveGivesFull() throws {
        try commitRecord()
        try assertFull(try scope(arguments: [before, "HEAD", "origin/main"]), "cannot resolve 'origin/main'")
    }

    func testACancelledTestJobGivesFull() throws {
        try commitRecord()
        try assertFull(try scope(test: "cancelled"), "the job test")
    }

    func testASkippedReleaseBuildJobGivesFull() throws {
        try commitRecord()
        try assertFull(try scope(releaseBuild: "skipped"), "the job release-build")
    }

    /// The workflow passes an empty value when the query fails or finds no
    /// check run.
    func testAnEmptyResultValueGivesFull() throws {
        try commitRecord()
        try assertFull(try scope(test: ""), "the job test")
        try assertFull(try scope(releaseBuild: ""), "the job release-build")
        try assertFull(try scope(test: nil, releaseBuild: nil), "the job test")
    }

    func testABaseThatMovedAfterTheShaBeforeGivesFull() throws {
        try commitRecord()
        try git("switch", "-q", "main")
        try write("Sources/other.swift", "print(3)\n")
        try commit("main moves")
        try git("switch", "-q", "change")
        try assertFull(try scope(), "is not an ancestor")
    }

    func testAnEmptyDiffGivesFull() throws {
        try git("commit", "-q", "--allow-empty", "-m", "empty")
        try assertFull(try scope(), "the diff is empty")
    }

    func testAPathOutsideTheGoalDocumentsGivesFull() throws {
        try commitRecord()
        try write("docs/architecture.md", "# Architecture\n")
        try commit("another document")
        try assertFull(try scope(), "not under docs/goals/: docs/architecture.md")
    }

    func testAFileRenamedFromOutsideGivesFull() throws {
        try git("mv", "Sources/main.swift", "docs/goals/main.swift")
        try commit("move in")
        try assertFull(try scope(), "not under docs/goals/: Sources/main.swift")
    }

    /// git prints a non-ASCII name in quotes with escapes; the script does
    /// not decode it, so the path is not under `docs/goals/`.
    func testAPathThatGitQuotesGivesFull() throws {
        try write("docs/goals/chores/caf\u{e9}.md", "- a record\n")
        try commit("quoted")
        try assertFull(try scope(), "not under docs/goals/: \"docs/goals/chores/caf")
    }

    // MARK: - the list of the Linux step

    /// A test file that looks up the repository and names `docs/goals` but
    /// reads no file there. Each entry says why.
    private static let notReaders = [
        "CLIFixture": "the helper that holds the lookup, not a test class",
        "CrewSettingsTests": "the text is a permission rule in a fixture",
        "ForemanCatchUpTests": "its goal folders are in a scratch project",
        "ProcessWaitTests": "the text is a reference in a comment",
        "ProjectCommandTests": "the text is the knowledge field of a scratch project",
        "ProjectRouteTests": "the text is the knowledge field of a scratch project",
        "ProxyBoundaryTests": "the text is a reference in a comment",
    ]

    /// The deterministic part of the list: a test file that has a repository
    /// lookup and the text `docs/goals` is in `LINUX_TESTS` of the script,
    /// or in `notReaders`. It does not see a reader that goes through a
    /// helper in another file.
    func testEveryTestFileThatNamesTheGoalDocumentsIsInTheLinuxList() throws {
        let tests = CLIFixture.repositoryRoot.appendingPathComponent("Tests")
        let enumerator = try XCTUnwrap(FileManager.default.enumerator(atPath: tests.path))
        var candidates: Set<String> = []
        var classes: Set<String> = []
        for case let relative as String in enumerator where relative.hasSuffix(".swift") {
            let url = tests.appendingPathComponent(relative)
            let text = try String(contentsOf: url, encoding: .utf8)
            let name = url.deletingPathExtension().lastPathComponent
            classes.insert("\(relative.split(separator: "/")[0]).\(name)")
            let looksUp = text.contains("repositoryRoot") || text.contains("#filePath")
            if looksUp, text.contains("docs/goals") { candidates.insert(name) }
        }
        XCTAssertGreaterThan(candidates.count, 10, "the scan found the test sources")

        let listed = try linuxTests()
        XCTAssertEqual(Set(listed).count, listed.count, "a class is listed twice")
        for entry in listed {
            XCTAssertTrue(classes.contains(entry), "\(entry) is in LINUX_TESTS but Tests/ has no such file")
        }
        let names = Set(listed.map { String($0.split(separator: ".").last ?? "") })
        for name in candidates.sorted() where !names.contains(name) && Self.notReaders[name] == nil {
            XCTFail("""
                \(name).swift looks up the repository and names docs/goals. Add its class to \
                LINUX_TESTS in scripts/ci-scope.sh, or to notReaders here with the reason.
                """)
        }
        for name in Self.notReaders.keys.sorted() {
            XCTAssertTrue(candidates.contains(name), "\(name) is in notReaders but is no candidate now")
            XCTAssertFalse(names.contains(name), "\(name) is in notReaders and in LINUX_TESTS")
        }
    }

    func testTheLinuxArgumentsSkipOneTestOfAListedClass() throws {
        let result = try run("sh", [Self.script, "--linux-tests"])
        XCTAssertEqual(result.status, 0, result.output)
        let words = result.output.split(whereSeparator: { $0 == " " || $0 == "\n" }).map(String.init)
        let skip = try XCTUnwrap(words.firstIndex(of: "--skip"), result.output)
        XCTAssertEqual(words.filter { $0 == "--skip" }.count, 1, result.output)
        let skipped = try XCTUnwrap(words.dropFirst(skip + 1).first, result.output)
        let owner = String(skipped.split(separator: "/")[0])
        XCTAssertTrue(try linuxTests().contains { $0.hasSuffix(".\(owner)") }, result.output)
    }

    // MARK: - Scratch repository

    /// The `<target>.<class>` entries that `--linux-tests` prints as filters.
    private func linuxTests() throws -> [String] {
        let result = try run("sh", [Self.script, "--linux-tests"])
        XCTAssertEqual(result.status, 0, result.output)
        let words = result.output.split(whereSeparator: { $0 == " " || $0 == "\n" }).map(String.init)
        var entries: [String] = []
        for (index, word) in words.enumerated() where word == "--filter" && index + 1 < words.count {
            let filter = words[index + 1]
            XCTAssertTrue(filter.hasSuffix("/"), "the filter \(filter) ends at the class name")
            entries.append(String(filter.dropLast()))
        }
        XCTAssertFalse(entries.isEmpty, result.output)
        return entries
    }

    private func assertFull(
        _ result: (status: Int32, word: String, output: String), _ reason: String,
        file: StaticString = #filePath, line: UInt = #line
    ) throws {
        XCTAssertEqual(result.word, "full", result.output, file: file, line: line)
        XCTAssertEqual(result.status, 0, result.output, file: file, line: line)
        XCTAssertTrue(result.output.contains("ci-scope: full: "), result.output, file: file, line: line)
        XCTAssertTrue(result.output.contains(reason), result.output, file: file, line: line)
    }

    /// Runs the script. `word` is the last line of its output: the script
    /// prints the reason first, on stderr, then the one word on stdout.
    private func scope(
        arguments: [String]? = nil, test: String? = "success", releaseBuild: String? = "success"
    ) throws -> (status: Int32, word: String, output: String) {
        var environment = ProcessInfo.processInfo.environment
        environment["TEST_RESULT"] = test
        environment["RELEASE_BUILD_RESULT"] = releaseBuild
        let result = try run("sh", [Self.script] + (arguments ?? [before, "HEAD", "main"]), environment: environment)
        let word = result.output.split(separator: "\n").last.map(String.init) ?? ""
        return (result.status, word, result.output)
    }

    private func commitRecord() throws {
        try write("docs/goals/chores/2026-01-01-sample.md", "- a record\n")
        try commit("record")
    }

    private func write(_ path: String, _ text: String) throws {
        let url = scratch.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try text.write(to: url, atomically: true, encoding: .utf8)
    }

    private func commit(_ message: String) throws {
        try git("add", "-A")
        try git("commit", "-q", "-m", message)
    }

    private func sha(_ ref: String) throws -> String {
        let result = try run("git", ["rev-parse", ref])
        XCTAssertEqual(result.status, 0, result.output)
        return result.output.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func git(_ arguments: String...) throws {
        let result = try run("git", arguments)
        XCTAssertEqual(result.status, 0, "git \(arguments.joined(separator: " ")): \(result.output)")
    }

    private func run(
        _ tool: String, _ arguments: [String], environment: [String: String]? = nil
    ) throws -> (status: Int32, output: String) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = [tool] + arguments
        if let scratch { process.currentDirectoryURL = scratch }
        if let environment { process.environment = environment }
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        try process.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        let output = String(decoding: data, as: UTF8.self)
        waitForExit(of: process, output: output)
        return (process.terminationStatus, output)
    }
}
