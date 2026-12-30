import Foundation
import NIOCore
import NIOPosix
import XCTest

@testable import KittermDaemon

/// The cwd poll of `PtySession` is one `RepeatedTask` that `attach` starts
/// and that `detach` and `terminate` stop. The daemon calls `detach` on the
/// event loop (a browser disconnects) and `terminate` on the registry's
/// thread (a pane is killed or archived), so the two can run at the same
/// time on one session. Each case here runs that pair from two threads on
/// many sessions with a real event loop, and then reads whether a poll is
/// still scheduled.
final class CwdPollRaceTests: XCTestCase {
    private static let rounds = 150

    override class func setUp() {
        super.setUp()
        // The spawn helper is built beside the test bundle, not on PATH.
        let buildDir = Bundle(for: CwdPollRaceTests.self).bundleURL.deletingLastPathComponent()
        setenv("PATH", buildDir.path + ":" + (ProcessInfo.processInfo.environment["PATH"] ?? ""), 1)
        setenv("SHELL", "/bin/sh", 1)
    }

    /// A browser disconnects while its pane is killed: both calls stop the
    /// same poll.
    func testDetachAgainstTerminateStopsThePollOnce() throws {
        let group = MultiThreadedEventLoopGroup(numberOfThreads: 1)
        defer { try? group.syncShutdownGracefully() }

        for round in 0..<Self.rounds {
            let session = try Self.sessionWithALivePoll(on: group)
            XCTAssertTrue(session.cwdPollScheduled, "round \(round): the attach starts a poll")

            Self.race({ session.detach() }, { session.terminate() })

            XCTAssertFalse(session.cwdPollScheduled, "round \(round): a poll outlived the session")
            XCTAssertFalse(session.isRunning)
        }
    }

    /// A browser attaches while its pane is killed: whichever call wins, the
    /// terminated session keeps no poll.
    func testAttachAgainstTerminateLeavesNoPoll() throws {
        let group = MultiThreadedEventLoopGroup(numberOfThreads: 1)
        defer { try? group.syncShutdownGracefully() }

        for round in 0..<Self.rounds {
            let session = try Self.sessionWithALivePoll(on: group)
            session.detach()
            XCTAssertFalse(session.cwdPollScheduled, "round \(round): the detach stops the poll")

            Self.race(
                { session.attach(onOutput: { _ in }, onExit: { _ in }, onCwd: { _ in }) },
                { session.terminate() }
            )

            XCTAssertFalse(session.cwdPollScheduled, "round \(round): a poll outlived the session")
            XCTAssertFalse(session.isRunning)
        }
    }

    // MARK: - Helpers

    private static func sessionWithALivePoll(on group: EventLoopGroup) throws -> PtySession {
        let session = try PtySession.spawn(cols: 80, rows: 24, cwd: NSTemporaryDirectory())
        try session.makeReader(group: group, eventLoop: group.next()).wait()
        session.attach(onOutput: { _ in }, onExit: { _ in }, onCwd: { _ in })
        return session
    }

    /// Run the two calls on two threads at the same time and return when
    /// both are done.
    private static func race(_ first: @escaping @Sendable () -> Void, _ second: @escaping @Sendable () -> Void) {
        let calls = [first, second]
        DispatchQueue.concurrentPerform(iterations: calls.count) { index in
            calls[index]()
        }
    }
}
