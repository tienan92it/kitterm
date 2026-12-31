import Foundation
import XCTest

/// How `scripts/install.sh` finds the latest version. Each run has a fake
/// `curl` first on `PATH`, so no request leaves the machine. The fake answers
/// the version lookup and refuses every download, so the script always stops
/// before it touches a prefix or `launchctl`.
final class InstallScriptVersionTests: XCTestCase {
    private static let latestPage = "https://github.com/tienan92it/kitterm/releases/latest"
    private static let tagPage = "https://github.com/tienan92it/kitterm/releases/tag/v9.8.7"
    private static let script = CLIFixture.repositoryRoot.appendingPathComponent("scripts/install.sh").path

    private var scratch: URL!
    private var tools: URL { scratch.appendingPathComponent("tools") }
    private var prefix: URL { scratch.appendingPathComponent("prefix") }

    override func setUpWithError() throws {
        scratch = FileManager.default.temporaryDirectory
            .appendingPathComponent("install-script-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tools, withIntermediateDirectories: true)
        // The real curl prints `-w` after a refusal too, so the fake does.
        try writeTool("curl", """
            for argument in "$@"; do
                case "$argument" in https://*) url="$argument" ;; esac
            done
            echo "$url" >> "$FAKE_REQUESTS"
            case "$url" in
                https://github.com/*/releases/latest)
                    printf '%s' "${FAKE_PAGE:-$url}"
                    [ -n "${FAKE_PAGE:-}" ] && exit 0 ;;
            esac
            echo "curl: (22) The requested URL returned error: 403" >&2
            exit 22
            """)
        try writeTool("uname", "echo Darwin")
        try writeTool("sw_vers", "echo 15.0")
        try writeTool("launchctl", "echo launchctl >> \"$FAKE_REQUESTS\"")
    }

    override func tearDownWithError() throws {
        if let scratch { try? FileManager.default.removeItem(at: scratch) }
    }

    func testTheForwardedReleasePageGivesTheVersion() throws {
        let result = try install(page: Self.tagPage)
        XCTAssertEqual(result.requests, [
            Self.latestPage,
            "https://github.com/tienan92it/kitterm/releases/download/v9.8.7/kitterm-v9.8.7-macos-universal.tar.gz",
        ], result.output)
        XCTAssertTrue(result.output.contains("==> downloading kitterm v9.8.7\n"), result.output)
    }

    func testARefusalShowsTheCurlErrorAndHowToNameAVersion() throws {
        let result = try install(page: nil)
        XCTAssertEqual(result.status, 1, result.output)
        XCTAssertEqual(result.requests, [Self.latestPage], result.output)
        XCTAssertTrue(result.output.contains("The requested URL returned error: 403"), result.output)
        XCTAssertTrue(result.output.contains("\(Self.latestPage) failed (curl exit 22)"), result.output)
        assertNamesAVersion(result.output)
    }

    func testAPageThatIsNoReleaseTagIsRefused() throws {
        for page in [
            "https://github.com/login?return_to=%2Ftienan92it%2Fkitterm",
            "https://github.com/tienan92it/kitterm/releases",
            "https://github.com/tienan92it/kitterm/releases/tag/",
            "https://github.com/tienan92it/kitterm/releases/tag/nightly",
            "https://github.com/tienan92it/kitterm/releases/tag/v",
            "https://github.com/tienan92it/kitterm/releases/tag/v..",
            "https://github.com/tienan92it/kitterm/releases/tag/v9.8.7-beta",
            "https://github.com/tienan92it/kitterm/releases/tag/v9.8.7/../../x",
            "https://github.com/tienan92it/kitterm/releases/tag/v9.8.7?next=x",
            "https://portal.example.invalid/releases/tag/v9.8.7",
        ] {
            let result = try install(page: page)
            XCTAssertEqual(result.status, 1, result.output)
            XCTAssertEqual(result.requests, [Self.latestPage], result.output)
            XCTAssertTrue(result.output.contains("forwarded to \(page), which is not a release tag"), result.output)
            assertNamesAVersion(result.output)
        }
    }

    func testANamedVersionMakesNoLookup() throws {
        let result = try install(page: Self.tagPage, version: "v1.2.3")
        XCTAssertEqual(result.requests, [
            "https://github.com/tienan92it/kitterm/releases/download/v1.2.3/kitterm-v1.2.3-macos-universal.tar.gz",
        ], result.output)
    }

    /// The `V=` line of README.md, "Linux", as a reader pastes it.
    func testTheReadmeLineGivesTheSameVersion() throws {
        let readme = try String(
            contentsOf: CLIFixture.repositoryRoot.appendingPathComponent("README.md"), encoding: .utf8
        )
        let lines = readme.split(separator: "\n").filter { $0.hasPrefix("V=$(") }
        XCTAssertEqual(lines.count, 1)
        let command = "\(try XCTUnwrap(lines.first))\necho \"V is <$V>\""

        let good = try run(["-c", command], page: Self.tagPage)
        XCTAssertEqual(good.requests, [Self.latestPage], good.output)
        XCTAssertTrue(good.output.contains("V is <v9.8.7>"), good.output)

        let refused = try run(["-c", command], page: nil)
        XCTAssertEqual(refused.requests, [Self.latestPage], refused.output)
        XCTAssertTrue(refused.output.contains("V is <>"), refused.output)
    }

    // MARK: - Runs

    private struct Run {
        let status: Int32
        let output: String
        /// The URL of each request, in order.
        let requests: [String]
    }

    private func assertNamesAVersion(_ output: String, file: StaticString = #filePath, line: UInt = #line) {
        for command in [
            "curl -fsSL https://kitterm.dev/install.sh | KITTERM_VERSION=vX.Y.Z sh\n",
            "KITTERM_VERSION=vX.Y.Z kitterm upgrade --live\n",
        ] {
            XCTAssertTrue(output.contains(command), output, file: file, line: line)
        }
    }

    /// Runs the installer. Every run ends before the prefix exists.
    private func install(page: String?, version: String? = nil) throws -> Run {
        let result = try run([Self.script], page: page, version: version)
        XCTAssertNotEqual(result.status, 0, result.output)
        XCTAssertFalse(FileManager.default.fileExists(atPath: prefix.path), result.output)
        return result
    }

    /// `page` is where the lookup ends; nil refuses the lookup with a 403.
    private func run(_ arguments: [String], page: String?, version: String? = nil) throws -> Run {
        let log = scratch.appendingPathComponent("requests-\(UUID().uuidString)")
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = arguments
        process.currentDirectoryURL = scratch
        var environment = [
            "PATH": "\(tools.path):/usr/bin:/bin",
            "HOME": scratch.path,
            "KITTERM_PREFIX": prefix.path,
            "KITTERM_STATE_DIR": scratch.appendingPathComponent("state").path,
            "FAKE_REQUESTS": log.path,
        ]
        environment["FAKE_PAGE"] = page
        environment["KITTERM_VERSION"] = version
        process.environment = environment
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        try process.run()
        let output = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        waitForExit(of: process, output: output)
        let requests = (try? String(contentsOf: log, encoding: .utf8)) ?? ""
        XCTAssertFalse(requests.contains("api.github.com"), requests)
        return Run(
            status: process.terminationStatus, output: output,
            requests: requests.split(separator: "\n").map(String.init)
        )
    }

    private func writeTool(_ name: String, _ body: String) throws {
        let url = tools.appendingPathComponent(name)
        try "#!/bin/sh\n\(body)\n".write(to: url, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
    }
}
