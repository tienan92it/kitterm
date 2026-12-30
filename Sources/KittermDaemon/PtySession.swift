#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif
import Foundation
import KittermProtocol
import NIOConcurrencyHelpers
import NIOCore
import NIOPosix

public enum PtyError: Error, LocalizedError {
    case forkFailed(errno: Int32)
    case ioctlFailed
    case closed

    public var errorDescription: String? {
        switch self {
        case .forkFailed(let code):
            return "pty spawn failed errno=\(code) (\(String(cString: strerror(code))))"
        case .ioctlFailed: return "PTY ioctl failed"
        case .closed: return "PTY is closed"
        }
    }
}

/// One login-shell PTY with one controller and any number of observers.
///
/// Uses `openpty` + `posix_spawn` of `kitterm-spawn-helper` (not `forkpty`) so
/// spawning stays safe inside the multi-threaded NIO daemon. The helper acquires
/// a controlling TTY (`TIOCSCTTY`) so ISIG delivers SIGINT on Ctrl+C / VINTR.
///
/// PTY I/O is driven by an `NIOPipeBootstrap` channel on the daemon event loop,
/// in both directions — NIO retries partial writes that the non-blocking master
/// fd cannot take at once. The master fd itself is kept for `ioctl` and close.
public final class PtySession: @unchecked Sendable {
    /// This session's identity, minted before the shell is spawned so the child
    /// can be told what it is (`KITTERM_SESSION_ID`). `SessionRegistry` keys on
    /// this rather than minting its own, so a session has exactly one id and an
    /// agent's hook can name the pane it is running in.
    public let sessionID: UUID
    public let pid: pid_t
    public let shellPath: String
    public let initialCwd: String
    /// Name of the session profile this shell was started from, if any.
    /// Metadata only (fleet view); the profile's command was injected as
    /// initial input by the spawner.
    public let profileName: String?
    /// A program created this session over the HTTP API (`POST /api/sessions`)
    /// rather than a browser opening a tab. Grants orchestrated linger
    /// semantics even with no labels, so an unlabelled API session cannot be
    /// reaped out from under the program that made it.
    public let spawnedByAPI: Bool
    public private(set) var cols: UInt16
    public private(set) var rows: UInt16

    /// Orchestrator tags (`?label=run:abc,node:build`). Their presence also
    /// means a program created this session, which the registry uses to decide
    /// how long to hold it after its client goes away. Replaceable after spawn
    /// (`PATCH /api/sessions/<id>`), hence lock-guarded.
    public var labels: SessionLabels {
        stateLock.withLock { labelsStorage }
    }

    /// Should the registry hold this session for the orchestrated linger
    /// window and keep it readable after its shell exits?
    public var isOrchestrated: Bool {
        spawnedByAPI || !labels.isEmpty
    }

    /// Human-readable name shown as the row headline in the fleet view and as
    /// the pane's tab title. nil means unnamed.
    public var name: String? {
        stateLock.withLock { nameStorage }
    }

    /// Free-text status note ("waiting on review", a PR link). Metadata only.
    public var note: String? {
        stateLock.withLock { noteStorage }
    }

    private let masterFD: Int32
    /// The single domain for every mutable field below. Rules, in order:
    ///
    /// 1. Never invoke a client callback while holding it — snapshot the
    ///    handlers, release, then call. Callbacks re-enter this class
    ///    (`write`, `pauseReading`, …) and the lock is not recursive.
    /// 2. Never block on the event loop while holding it. `terminate` used to
    ///    `wait()` on a channel close here while `write()` entered the lock
    ///    *from* the loop, which deadlocked the daemon.
    ///
    /// Channel methods (`setOption`, `close`) are thread-safe in NIO and hop to
    /// the loop themselves, so they need neither the lock nor a manual hop.
    private let stateLock = NIOLock()
    private var readChannel: Channel?
    private weak var eventLoop: EventLoop?
    private var readingPaused = false
    private var terminated = false
    private var exitNotified = false
    /// How the shell exited, once it has. Readable after the shell is gone so a
    /// caller can see why a node stopped.
    private var shellExitCode: Int32?
    /// The last command a program submitted through the input route, used to
    /// name the next command when the shell does not report one itself.
    private var submittedCommand: String?
    /// Backing stores for `labels`/`name`/`note` (lock-guarded; see above).
    private var labelsStorage: SessionLabels
    private var nameStorage: String?
    private var noteStorage: String?
    /// When output last arrived. A fact the fleet view and a foreman use to
    /// judge "stuck" (working, but silent for minutes) — the daemon ships the
    /// timestamp, never the judgment.
    private var lastOutputAtStorage: Date?
    /// The latest Claude Code hook report (`AgentStatus`); nil for a session
    /// whose agent has never reported.
    private var agentStatusStorage: AgentStatus?
    /// The Claude Code session id and transcript path the hooks carry
    /// (`AgentJoin`); nil for a session that never ran `claude`.
    private var agentJoinStorage: AgentJoin?
    /// The Claude Code sessions whose hooks this pane refused
    /// (`admitAgentJoin`), so the feed hears each one once. Past
    /// `maxRefusedJoins` the set starts over. Not carried through a live
    /// upgrade: the successor's first refusal of a stranger is one more event.
    private var refusedJoinIDs: Set<String> = []
    static let maxRefusedJoins = 32
    /// The last verdict of `ownsHook(fromCwd:)`, with the three paths and
    /// the store generation it was judged under.
    private var hookOwnerCache: (
        hookCwd: String, paneCwd: String, leaderCwd: String?, generation: Int, owned: Bool
    )?
    /// Pushes a rename to the attached controller so an open tab follows a
    /// foreman's rename without a reload. Set at attach, cleared at detach.
    private var onTitle: ((String) -> Void)?

    /// Every output byte flows through this ring; reattach gap-replay,
    /// observer catch-up, and tail replay are all snapshots of it. Offsets
    /// never restart, so a detached shell keeps writing freely — old bytes
    /// rotate out instead of pausing reads at a cap.
    private var log = SessionLog()
    /// Stream offset of the last byte delivered to a controller (0 before the
    /// first adoption). Clients that cannot name their own offset replay the
    /// gap from here.
    private var detachOffset: UInt64 = 0
    /// Input written before the reader channel exists, flushed on adoption.
    private var pendingInput = Data()
    /// How many `write` calls the session has taken. A test reads it to
    /// prove a shell command went in one write and a paced body in pieces.
    private var inputWriteCount = 0
    var inputWrites: Int { stateLock.withLock { inputWriteCount } }
    private var attached = false
    private var onOutput: ((Data) -> Void)?
    private var onExit: ((Int32) -> Void)?
    /// Hears every `commandEnd` mark with its exit code, on the event loop
    /// with the lock released. The registry sets it, so what a shell says
    /// about a finished command reaches a listener that is not a hook route
    /// (`PushNotifier` learns `failed` this way). A prompt mark never fires
    /// it, so the byte path pays only for the once-per-command case.
    private var onCommandEnd: ((Int32) -> Void)?
    /// Called, with the lock released, when a `commandEnd` mark with a
    /// non-zero exit lands in an orchestrated session, with the command it
    /// closed as `/commands` numbers it. The registry sets it to append
    /// `command.failed` to the event feed. Separate from `onCommandEnd` so
    /// that listener's path is untouched; nil, exit 0, or a browser session
    /// pays nothing, and a stray end that pairs to no command fires nothing.
    private var onCommandFailed: ((SessionCommand) -> Void)?
    /// Called, with the lock released, for every `commandEnd` mark that
    /// closes a paired command, whatever its exit, with the command as
    /// `/commands` numbers it. The registry sets it so a `git push` or a
    /// `gh pr` command nudges the pull request cache (`PullNudger`). Nil
    /// pays nothing; set, a chunk with a `commandEnd` mark pays the one
    /// pairing pass the waiters and the failure event already share.
    private var onCommandEnded: ((SessionCommand) -> Void)?
    /// Live cwd tracking: a low-frequency poll of the shell's own directory via
    /// `proc_pidinfo`, so the client learns `cd`s even when the shell emits no
    /// OSC 7 (a bare macOS zsh does not). Diff-gated to one frame per change.
    private var onCwd: ((String) -> Void)?
    private var lastPolledCwd: String?
    private var cwdTask: RepeatedTask?
    /// Whether a cwd poll is scheduled. A test reads it to prove that a
    /// detach or a terminate leaves none behind.
    var cwdPollScheduled: Bool { stateLock.withLock { cwdTask != nil } }
    /// The project the cwd resolved to (`ProjectStore.resolve`), with the
    /// cwd and the store generation it was resolved under. Resolved again
    /// only when either moves (`project(forCwd:)`), never on the byte path.
    private var projectStorage: ResolvedProject?
    private var projectCwd: String?
    private var projectGeneration = -1

    public struct ObserverHandlers {
        let onOutput: (Data) -> Void
        let onExit: (Int32) -> Void
        let onResize: (UInt16, UInt16) -> Void
        /// Optional so an older call site keeps compiling; a nil observer just
        /// misses live renames until its next adopt.
        let onTitle: ((String) -> Void)?

        public init(
            onOutput: @escaping (Data) -> Void,
            onExit: @escaping (Int32) -> Void,
            onResize: @escaping (UInt16, UInt16) -> Void,
            onTitle: ((String) -> Void)? = nil
        ) {
            self.onOutput = onOutput
            self.onExit = onExit
            self.onResize = onResize
            self.onTitle = onTitle
        }
    }

    /// Read-only mirrors of this session (observer mode).
    private var observers: [UUID: ObserverHandlers] = [:]
    /// Shell-integration marks, indexed from the output stream itself so a
    /// session nobody is watching is still legible (see `OscMarkScanner`).
    private var markStore = SessionMarkStore()
    /// Reads OSC 133/633 out of the PTY stream. Touched only from
    /// `handleRead`, i.e. only on the event loop, so it lives outside the lock.
    private var markScanner = OscMarkScanner()
    /// Callers blocked on "tell me when command N finishes", completed from
    /// `handleRead` as the closing mark is indexed.
    private var commandWaiters: [(index: Int, promise: EventLoopPromise<Void>)] = []
    /// Optional asciinema recorder (daemon `--record`).
    private var recorder: SessionRecorder?
    /// Optional disk spill (`--retain-logs`) so ranges older than the ring are
    /// still readable. Set once at attach time and never mutated after.
    private var logStore: SessionLogStore?

    private init(
        sessionID: UUID,
        pid: pid_t,
        masterFD: Int32,
        shellPath: String,
        initialCwd: String,
        profileName: String?,
        labels: SessionLabels,
        name: String?,
        note: String?,
        spawnedByAPI: Bool,
        cols: UInt16,
        rows: UInt16
    ) {
        self.sessionID = sessionID
        self.pid = pid
        self.masterFD = masterFD
        self.shellPath = shellPath
        self.initialCwd = initialCwd
        self.profileName = profileName
        self.labelsStorage = labels
        self.nameStorage = name
        self.noteStorage = note
        self.spawnedByAPI = spawnedByAPI
        self.cols = cols
        self.rows = rows
    }

    deinit {
        terminate()
    }

    /// Rebuild a session around a PTY master another process opened (live
    /// upgrade, `docs/live-upgrade.md`). No `openpty`, no spawn: the shell is
    /// already running and is still this process's child, because `exec`
    /// kept the pid. A session whose shell had already exited arrives with
    /// no fd and stays readable for its records, as it was.
    ///
    /// The master carries `FD_CLOEXEC` again from here, the same as a
    /// spawned one, so a later session's helper cannot inherit it.
    init(adopting state: TakeoverState.SessionState, ring: Data) {
        self.sessionID = state.sessionID
        self.pid = state.pid
        self.shellPath = state.shellPath
        self.initialCwd = state.initialCwd
        self.profileName = state.profileName
        self.labelsStorage = SessionLabels(state.labels)
        self.nameStorage = state.name
        self.noteStorage = state.note
        self.spawnedByAPI = state.spawnedByAPI
        self.cols = state.cols
        self.rows = state.rows
        self.lastPolledCwd = state.lastPolledCwd
        self.submittedCommand = state.submittedCommand
        self.shellExitCode = state.shellExitCode
        self.exitNotified = state.exitNotified
        self.detachOffset = state.detachOffset
        self.log = SessionLog(restoring: ring, head: state.logHead)
        self.markStore = SessionMarkStore(
            restoring: state.marks.compactMap(\.mark),
            droppedCommands: state.droppedCommands
        )
        self.lastOutputAtStorage = state.lastOutputAt.map { Date(timeIntervalSince1970: Double($0) / 1000) }
        self.agentStatusStorage = state.agentStatus?.status
        if let sessionID = state.agentSessionID, let path = state.agentTranscript {
            self.agentJoinStorage = AgentJoin(sessionID: sessionID, transcriptPath: path)
        }
        // A shell the old process had already seen exit is a record, not a
        // terminal: no fd to read, no child to wait for.
        if let fd = state.fd, !state.terminated, !state.exitNotified {
            self.masterFD = fd
            _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
            self.terminated = false
            startExitWatcher()
        } else {
            if let fd = state.fd { _ = close(fd) }
            self.masterFD = -1
            self.terminated = true
        }
    }

    /// Close the reader channel and wait for it: no more `handleRead`, so the
    /// ring and the marks are final, and NIO's `dup` of the master is closed
    /// before `exec` could leak it. The master itself stays open. Bytes the
    /// shell writes from here on wait in the kernel's PTY buffer for the
    /// successor's reader. Called from off the event loop by the takeover
    /// path only; the session is otherwise untouched and can take a new
    /// reader (`makeReader`) later.
    func releaseReader() -> EventLoopFuture<Void>? {
        let channel: Channel? = stateLock.withLock {
            let channel = readChannel
            readChannel = nil
            return channel
        }
        guard let channel else { return nil }
        channel.close(promise: nil)
        return channel.closeFuture
    }

    /// Everything the successor needs to rebuild this session, plus the ring
    /// bytes to write beside it. Call after `releaseReader` completed, so
    /// nothing appends while the snapshot is taken; the recorder and the log
    /// store are drained here so no queued write is lost to `exec`.
    func handoffState(ringFile: String, heldSince: Date?) -> (state: TakeoverState.SessionState, ring: Data) {
        let snapshot = stateLock.withLock {
            (
                state: TakeoverState.SessionState(
                    fd: terminated ? nil : masterFD,
                    sessionID: sessionID,
                    pid: pid,
                    shellPath: shellPath,
                    initialCwd: initialCwd,
                    profileName: profileName,
                    labels: labelsStorage.values,
                    name: nameStorage,
                    note: noteStorage,
                    spawnedByAPI: spawnedByAPI,
                    cols: cols,
                    rows: rows,
                    lastPolledCwd: lastPolledCwd,
                    submittedCommand: submittedCommand,
                    terminated: terminated,
                    shellExitCode: shellExitCode,
                    exitNotified: exitNotified,
                    detachOffset: detachOffset,
                    logHead: log.head,
                    ringFile: ringFile,
                    marks: markStore.marks.map(TakeoverState.MarkRecord.init),
                    droppedCommands: markStore.firstRetainedIndex - 1,
                    lastOutputAt: lastOutputAtStorage.map { Int64($0.timeIntervalSince1970 * 1000) },
                    agentStatus: agentStatusStorage.map(TakeoverState.AgentStatusRecord.init),
                    recorder: nil,
                    logStore: nil,
                    heldSince: heldSince.map { Int64($0.timeIntervalSince1970 * 1000) },
                    agentSessionID: agentJoinStorage?.sessionID,
                    agentTranscript: agentJoinStorage?.transcriptPath
                ),
                ring: log.retainedBytes(),
                recorder: recorder,
                logStore: logStore
            )
        }
        var state = snapshot.state
        // Outside the lock: each drain blocks on its own queue.
        if let recorder = snapshot.recorder {
            recorder.drain()
            state.recorder = TakeoverState.RecorderState(
                path: recorder.fileURL.path,
                startedAt: Int64(recorder.startedAt.timeIntervalSince1970 * 1000)
            )
        }
        if let store = snapshot.logStore {
            state.logStore = store.handoffState()
        }
        return (state, snapshot.ring)
    }

    /// Wire the files a predecessor kept for this session (live upgrade):
    /// the cast continues with its original time base, the retained log
    /// with its recorded offsets. A file that cannot be reopened is dropped
    /// with a log line; the session itself is unaffected.
    func reattachFiles(from state: TakeoverState.SessionState) {
        if let cast = state.recorder {
            if let recorder = SessionRecorder(
                reopening: URL(fileURLWithPath: cast.path),
                startedAt: Date(timeIntervalSince1970: Double(cast.startedAt) / 1000)
            ) {
                attachRecorder(recorder)
            } else {
                FileHandle.standardError.write(
                    Data("kitterm: takeover: cannot reopen recording \(cast.path)\n".utf8)
                )
            }
        }
        if let retained = state.logStore {
            if let store = SessionLogStore(
                reopening: URL(fileURLWithPath: retained.path),
                maxBytes: KittermConstants.retainedLogBytes,
                fileBase: retained.fileBase,
                streamEnd: retained.streamEnd
            ) {
                stateLock.withLock { logStore = store }
            } else {
                FileHandle.standardError.write(
                    Data("kitterm: takeover: cannot reopen retained log \(retained.path)\n".utf8)
                )
            }
        }
    }

    public static func spawn(
        cols: UInt16 = KittermConstants.defaultCols,
        rows: UInt16 = KittermConstants.defaultRows,
        cwd: String? = nil,
        histFile: String? = nil,
        profileName: String? = nil,
        labels: SessionLabels = SessionLabels(),
        name: String? = nil,
        note: String? = nil,
        spawnedByAPI: Bool = false
    ) throws -> PtySession {
        // Before the environment is built: the child is told this, which is how
        // an agent's hook running inside the pane can name the pane.
        let sessionID = UUID()
        let shell = resolvedShell()
        let startCwd = cwd ?? FileManager.default.homeDirectoryForCurrentUser.path
        // A per-pane HISTFILE lets up-arrow survive a restart with this pane's
        // own commands; seed it once from the shell's global history.
        if let histFile {
            seedHistoryFile(histFile, shell: shell)
        }
        var win = winsize(
            ws_row: rows,
            ws_col: cols,
            ws_xpixel: 0,
            ws_ypixel: 0
        )

        var master: Int32 = -1
        var slave: Int32 = -1
        errno = 0
        guard openpty(&master, &slave, nil, nil, &win) == 0, master >= 0, slave >= 0 else {
            throw PtyError.forkFailed(errno: errno)
        }
        // openpty leaves the master inheritable. Darwin's spawn closes
        // everything undeclared, but Linux has no such flag — so without this
        // every later session would inherit the masters of the ones before it,
        // and could read their output.
        _ = fcntl(master, F_SETFD, FD_CLOEXEC)

        // Darwin hands these back as pointers, glibc as structs.
        #if canImport(Darwin)
        var attrs: posix_spawnattr_t?
        var actions: posix_spawn_file_actions_t?
        #else
        var attrs = posix_spawnattr_t()
        var actions = posix_spawn_file_actions_t()
        #endif
        guard posix_spawnattr_init(&attrs) == 0 else {
            _ = close(master)
            _ = close(slave)
            throw PtyError.forkFailed(errno: errno)
        }
        guard posix_spawn_file_actions_init(&actions) == 0 else {
            posix_spawnattr_destroy(&attrs)
            _ = close(master)
            _ = close(slave)
            throw PtyError.forkFailed(errno: errno)
        }
        defer {
            posix_spawnattr_destroy(&attrs)
            posix_spawn_file_actions_destroy(&actions)
            _ = close(slave)
        }

        #if canImport(Darwin)
        posix_spawnattr_setflags(
            &attrs,
            Int16(POSIX_SPAWN_SETSID | POSIX_SPAWN_CLOEXEC_DEFAULT)
        )
        #else
        // Neither flag exists here: the helper calls setsid() itself, and
        // there is no close-everything-by-default, which is why the master is
        // marked close-on-exec at creation instead.
        #endif

        posix_spawn_file_actions_adddup2(&actions, slave, STDIN_FILENO)
        posix_spawn_file_actions_adddup2(&actions, slave, STDOUT_FILENO)
        posix_spawn_file_actions_adddup2(&actions, slave, STDERR_FILENO)
        if master != STDIN_FILENO && master != STDOUT_FILENO && master != STDERR_FILENO {
            posix_spawn_file_actions_addclose(&actions, master)
        }
        if slave != STDIN_FILENO && slave != STDOUT_FILENO && slave != STDERR_FILENO {
            posix_spawn_file_actions_addclose(&actions, slave)
        }

        // Written to the slave before the shell starts, so it is already in the
        // pty buffer when the first prompt arrives and cannot interleave with
        // it. Going in through the pty (rather than synthesising a frame) means
        // recording, the replay tail, and observers all pick it up unchanged.
        if let banner = LastLogin.banner(forSlave: slave) {
            _ = banner.withCString { ptr in
                systemWrite(slave, ptr, strlen(ptr))
            }
        }

        let helperPath = try SpawnHelperPath.resolve()
        let shellName = URL(fileURLWithPath: shell).lastPathComponent
        let argv0 = "-" + shellName

        func dupCString(_ string: String) -> UnsafeMutablePointer<CChar> {
            string.withCString { strdup($0)! }
        }
        let helperPtrs: [UnsafeMutablePointer<CChar>?] = [
            dupCString(helperPath),
            dupCString(startCwd),
            dupCString(shell),
            dupCString(argv0),
        ]
        defer {
            for ptr in helperPtrs where ptr != nil {
                free(ptr)
            }
        }
        var argv: [UnsafeMutablePointer<CChar>?] = helperPtrs
        argv.append(nil)

        let envPairs = buildChildEnvironment(sessionID: sessionID, histFile: histFile)
        var envPointers: [UnsafeMutablePointer<CChar>?] = envPairs.map { strdup($0) }
        envPointers.append(nil)
        defer {
            for ptr in envPointers where ptr != nil {
                free(ptr)
            }
        }

        var childPid: pid_t = 0
        let spawnRC = helperPath.withCString { path in
            posix_spawn(&childPid, path, &actions, &attrs, &argv, &envPointers)
        }
        guard spawnRC == 0, childPid > 0 else {
            _ = close(master)
            throw PtyError.forkFailed(errno: spawnRC == 0 ? errno : spawnRC)
        }

        let flags = fcntl(master, F_GETFL)
        _ = fcntl(master, F_SETFL, flags | O_NONBLOCK)

        let session = PtySession(
            sessionID: sessionID,
            pid: childPid,
            masterFD: master,
            shellPath: shell,
            initialCwd: startCwd,
            profileName: profileName,
            labels: labels,
            name: name,
            note: note,
            spawnedByAPI: spawnedByAPI,
            cols: cols,
            rows: rows
        )
        session.startExitWatcher()
        return session
    }

    /// Register the PTY master fd with the NIO event loop for reads.
    func makeReader(group: EventLoopGroup, eventLoop: EventLoop) -> EventLoopFuture<Void> {
        if eventLoop.inEventLoop {
            return makeReaderOnEventLoop(group: group, eventLoop: eventLoop)
        }
        return eventLoop.flatSubmit {
            self.makeReaderOnEventLoop(group: group, eventLoop: eventLoop)
        }
    }

    private func makeReaderOnEventLoop(group: EventLoopGroup, eventLoop: EventLoop) -> EventLoopFuture<Void> {
        eventLoop.preconditionInEventLoop()
        let alreadyReading: Bool = stateLock.withLock {
            guard readChannel == nil, !terminated else { return true }
            self.eventLoop = eventLoop
            return false
        }
        guard !alreadyReading else {
            return eventLoop.makeSucceededFuture(())
        }

        let readFD = dup(masterFD)
        guard readFD >= 0 else {
            return eventLoop.makeFailedFuture(PtyError.forkFailed(errno: errno))
        }

        let session = self
        return NIOPipeBootstrap(group: group)
            .channelOption(ChannelOptions.autoRead, value: true)
            .channelInitializer { channel in
                channel.pipeline.addHandler(PtyReadHandler(session: session))
            }
            .takingOwnershipOfDescriptor(inputOutput: readFD)
            .map { channel in
                // `terminate()` may have run while the bootstrap was in flight;
                // adopting the channel then would leak it past shutdown.
                let queued: Data? = self.stateLock.withLock { () -> Data? in
                    guard !self.terminated else { return nil }
                    self.readChannel = channel
                    let pending = self.pendingInput
                    self.pendingInput = Data()
                    return pending
                }
                guard let queued else {
                    channel.close(promise: nil)
                    return
                }
                // Input that arrived before the channel existed goes out first,
                // ahead of anything written after adoption.
                if !queued.isEmpty { self.writeToChannel(channel, queued) }
            }
    }

    /// Called on the event loop by `PtyReadHandler`.
    func handleRead(_ buffer: inout ByteBuffer) {
        guard buffer.readableBytes > 0 else { return }
        let chunk = Data(buffer: buffer)

        // Read marks out of the stream before taking the lock. The scanner is
        // loop-confined (only this method feeds it, always on the event loop),
        // so it needs no lock, and scanning outside means the lock is held for
        // no longer than it was before marks were the daemon's business.
        //
        // `logHeadUnlocked` is exact here for the same reason the attach
        // snapshot is safe: the PTY reader and everything that appends to the
        // log share this one thread, so nothing can slip in between reading the
        // head and appending the chunk below.
        let markHits = markScanner.scan(chunk, baseOffset: logHeadUnlocked)

        // Snapshot under the lock, then call out with it released: the output
        // handlers below re-enter this class. Detached output only rotates the
        // log — reads never pause for it, so a long-running program keeps
        // making progress while no client is watching.
        var readyWaiters: [EventLoopPromise<Void>] = []
        var endedCommands: [(handler: (Int32) -> Void, exit: Int32)] = []
        var failedCommands: [(handler: (SessionCommand) -> Void, command: SessionCommand)] = []
        // The `commandEnd` marks of this chunk that carry a non-zero exit, when
        // this session reports failures: paired below, once, with the waiters.
        var failedEnds: [(offset: UInt64, exit: Int32)] = []
        var closedCommands: [(handler: (SessionCommand) -> Void, command: SessionCommand)] = []
        var closedEnds: [UInt64] = []
        let dispatch: (recorder: SessionRecorder?,
                       logStore: SessionLogStore?,
                       observers: [(Data) -> Void],
                       controller: ((Data) -> Void)?)? = stateLock.withLock {
            guard !terminated, !readingPaused else { return nil }
            log.append(chunk)
            // One clock read per batched PTY read (already coalesced at ~2ms),
            // not per byte — below KittermBench's noise floor.
            lastOutputAtStorage = Date()
            for hit in markHits {
                // Only kitterm's own snippet and VS Code emit the command line
                // (OSC 633;E). A shell carrying someone else's OSC 133 — iTerm2,
                // Powerlevel10k — marks the command but never names it. When a
                // program submitted the command we already know the text, so
                // use it rather than leave the record anonymous.
                var command = hit.command
                if hit.kind == .preExec, command == nil, let submitted = submittedCommand {
                    command = submitted
                    submittedCommand = nil
                }
                markStore.append(
                    SessionMark(
                        offset: hit.offset,
                        kind: hit.kind,
                        exit: hit.exit,
                        command: command
                    )
                )
                if hit.kind == .commandEnd, let handler = onCommandEnd {
                    endedCommands.append((handler, hit.exit ?? 0))
                }
                if hit.kind == .commandEnd, onCommandEnded != nil {
                    closedEnds.append(hit.offset)
                }
                // The failure event. Only a non-zero exit in an orchestrated
                // session (a program's, not a browser tab's) with a listener
                // is a candidate; a browser tab, exit 0 and a prompt mark cost
                // nothing here.
                if hit.kind == .commandEnd, let exit = hit.exit, exit != 0,
                   onCommandFailed != nil, spawnedByAPI || !labelsStorage.isEmpty {
                    failedEnds.append((hit.offset, exit))
                }
            }
            // Only a closing mark can satisfy a waiter or fail a command, so
            // the pairing pass — O(sessionMarkCap) tiny structs — is skipped
            // entirely for the prompt marks that make up most traffic, and
            // runs once for a chunk that needs it for both.
            let sawEnd = markHits.contains(where: { $0.kind == .commandEnd })
            if (sawEnd && !commandWaiters.isEmpty) || !failedEnds.isEmpty || !closedEnds.isEmpty {
                let commands = SessionCommands.pair(
                    from: markStore.marks,
                    firstIndex: markStore.firstRetainedIndex
                )
                if !commandWaiters.isEmpty {
                    let finished = Set(commands.filter { !$0.running }.map(\.index))
                    commandWaiters.removeAll { waiter in
                        guard finished.contains(waiter.index) else { return false }
                        readyWaiters.append(waiter.promise)
                        return true
                    }
                }
                // The command a D mark closed is the one whose end sits at that
                // mark's offset, and its index is the one `/commands` prints
                // because it is the same pairing over the same store. A D that
                // closed nothing — a shell's first prompt, the second of two
                // integrations both ending one command — fires nothing.
                if let handler = onCommandFailed {
                    for end in failedEnds {
                        guard let failed = commands.first(where: { $0.endOffset == end.offset }),
                              failed.exit == end.exit
                        else { continue }
                        failedCommands.append((handler, failed))
                    }
                }
                if let handler = onCommandEnded {
                    for offset in closedEnds {
                        guard let closed = commands.first(where: { $0.endOffset == offset }) else { continue }
                        closedCommands.append((handler, closed))
                    }
                }
            }
            let observerOutputs = observers.values.map(\.onOutput)
            let controller = attached ? onOutput : nil
            return (recorder, logStore, observerOutputs, controller)
        }
        // Outside the lock: these callbacks re-enter this class. The failure
        // event lands before a waiter on the command is answered, so a caller
        // that waits on command N and then reads the feed always finds it.
        for failed in failedCommands { failed.handler(failed.command) }
        for promise in readyWaiters { promise.succeed(()) }
        for ended in endedCommands { ended.handler(ended.exit) }
        for closed in closedCommands { closed.handler(closed.command) }
        guard let dispatch else { return }

        dispatch.recorder?.recordOutput(chunk)
        dispatch.logStore?.append(chunk)
        for observer in dispatch.observers {
            observer(chunk)
        }
        dispatch.controller?(chunk)
    }

    func readChannelClosed() {
        stateLock.withLock { readChannel = nil }
    }

    /// Send input to the shell.
    ///
    /// Writes go through the reader channel rather than straight to the master
    /// fd. The fd is non-blocking, so a large paste fills the PTY buffer and
    /// returns `EAGAIN` part-way; the old direct loop dropped the remainder,
    /// silently truncating input. NIO keeps the unwritten tail and drains it
    /// when the fd is writable again.
    ///
    /// Ordering follows the caller. In the daemon that is a single controller
    /// on one event loop, so input stays in sequence.
    public func write(_ data: Data) throws {
        guard !data.isEmpty else { return }
        let flush: (channel: Channel, bytes: Data)? = try stateLock.withLock {
            guard !terminated else { throw PtyError.closed }
            inputWriteCount += 1
            pendingInput.append(data)
            // No reader yet: hold the bytes until the channel is adopted. The
            // daemon always calls `makeReader` before wiring a client, so this
            // is the startup gap only.
            guard let channel = readChannel else { return nil }
            let bytes = pendingInput
            pendingInput = Data()
            return (channel, bytes)
        }
        guard let flush else { return }
        writeToChannel(flush.channel, flush.bytes)
    }

    /// The process group that holds the terminal: its leader's pid, and the
    /// name the leader was started under when the kernel still knows it.
    ///
    /// `tcgetpgrp` on the master names the foreground process group, and the
    /// leader's `argv[0]` says what it was invoked as (ADR 0004): a launcher
    /// that execs a versioned binary keeps the pid and the argv, so `claude`
    /// stays `claude` where the executable path reads `2.1.263`. The
    /// executable's basename is the fallback for a leader with no readable
    /// argv. Both are microsecond kernel reads, so a caller asks at request
    /// time — the listing row, the linger clock, the Enter key — and nothing
    /// on the output path ever asks. Nil when no group has claimed the tty yet (the helper is still
    /// starting) or the session has terminated: the master fd is closed
    /// then, and its number may already name another file. Internal so a
    /// test can wait for the shell itself to hold the terminal, which
    /// `foregroundIsShell` alone cannot tell from nothing holding it yet.
    var foregroundLeader: (group: pid_t, name: String?)? {
        guard stateLock.withLock({ !terminated }) else { return nil }
        let group = tcgetpgrp(masterFD)
        guard group > 0 else { return nil }
        let name = Self.invocationName(ofPID: group)
            ?? Self.executablePath(ofPID: group).map { URL(fileURLWithPath: $0).lastPathComponent }
        return (group, name)
    }

    /// The program that took the terminal from the shell — `claude` in a
    /// crew session, `vim` mid-rebase, `cat` — by the name it was started
    /// under (`argv[0]`, see `foregroundLeader`), or nil
    /// when the shell itself is reading, nothing holds the tty yet, or the
    /// session has terminated. A leader the kernel can no longer name, and
    /// that is not the shell's own pid, reads as `pid <n>`: something other
    /// than the shell held the tty a moment ago, and the linger clock must
    /// not reap on a race. The spawn helper is nobody: it claims the tty and
    /// then execs the shell under the same pid, so a read in that window
    /// (CI's runners hit it, a fast machine rarely does) is the shell
    /// starting, not a program that took the terminal. A name, not a path:
    /// it is what a fleet row shows and a foreman compares against, and
    /// `exec claude` keeps the shell's pid.
    public var foregroundProgram: String? {
        guard let leader = foregroundLeader else { return nil }
        guard let name = leader.name else { return leader.group == pid ? nil : "pid \(leader.group)" }
        return isShellName(name) ? nil : name
    }

    /// Whether a shell is reading the terminal, or a program has taken the
    /// foreground (`claude`, `vim`, `ssh`, a `sleep`).
    ///
    /// The leader is judged by name rather than by pid: `exec claude` keeps
    /// the shell's pid and is still a program, a nested `zsh` is still a
    /// shell, and macOS's `/bin/sh` re-executes itself as `bash`. No group yet
    /// (the helper has not claimed the tty) or an error (the pty is gone)
    /// reads as the shell, which keeps the old behaviour for every caller that
    /// never asked.
    public var foregroundIsShell: Bool {
        foregroundProgram == nil
    }

    /// The most a canonical-mode tty keeps of one line: `MAX_INPUT` on
    /// Darwin, the N_TTY line buffer less one on Linux. A line that grows
    /// past it with no newline is cut there (measured 2026-09-07: Darwin
    /// kept 1024 bytes of a 2051-byte line, rang a bell per byte after, and
    /// the reader never saw a line; Linux kept 4095 of 5005 and delivered
    /// the cut line). The input route refuses a larger body while the
    /// terminal is in canonical mode, unless the caller forces it.
    #if canImport(Darwin)
    public static let canonicalLineBytes = 1024
    #else
    public static let canonicalLineBytes = 4095
    #endif

    /// Whether the terminal is in canonical (cooked) mode: the kernel holds
    /// a line until its newline and hands the reader whole lines. A `sleep`,
    /// a program that has not yet set raw mode, or a shell reading a here-doc
    /// leaves it set; an interactive `claude`, `vim`, or a shell's line editor
    /// clears it. Read with `tcgetattr` on the master, which reports the
    /// slave's settings on Darwin and Linux (measured, in both modes and
    /// after the reader exits). Nil when the pty is gone.
    public var inputIsCanonical: Bool? {
        guard stateLock.withLock({ !terminated }) else { return nil }
        var attributes = termios()
        guard tcgetattr(masterFD, &attributes) == 0 else { return nil }
        return attributes.c_lflag & tcflag_t(ICANON) != 0
    }

    /// The spawned shell, any shell that reads a line feed as Enter, or the
    /// helper that is about to exec the shell.
    private func isShellName(_ name: String) -> Bool {
        name == URL(fileURLWithPath: shellPath).lastPathComponent
            || Self.shellNames.contains(name)
            || name == SpawnHelperPath.name
    }

    /// Programs that read a line feed as Enter, whichever one was spawned.
    private static let shellNames: Set<String> = [
        "sh", "bash", "zsh", "fish", "dash", "ksh", "tcsh", "csh",
    ]

    /// How long a typed chunk settles before Enter follows it, for a program
    /// reading raw keys. Claude Code treats a chunk of text with `\r` on the
    /// end as one paste and keeps the `\r` as text; a separate key 20ms later
    /// submits (measured against 2.1.260), so 100ms is a wide margin.
    public static let programEnterDelay: UInt64 = 100_000_000  // nanoseconds

    /// The most a program in the foreground gets in one write, and the pause
    /// before the next piece.
    ///
    /// The kernel loses nothing here: a Darwin pty hands a raw-mode reader at
    /// most 1022 bytes (`TTYHOG - 2`) per read and the master goes unwritable
    /// until the reader drains it, which NIO waits for (measured: 8 KiB
    /// through one `write` reaches a slow raw reader whole). The loss is in
    /// the program. Claude Code drops every full read but the last when a
    /// paste arrives as fast as it can read it: 2.1.260 kept 59 of 2104
    /// bytes, 672 of 1695 and 177 of 1200 from one write — the tail past the
    /// 1022-byte reads — and 2.1.263 kept 16 of 8193 and 34 of 16387 while
    /// taking 7004 whole. The same bytes in pieces with a pause between them
    /// arrive whole on both versions: 512 bytes every 100ms, 1022 bytes every
    /// 20ms and 2044 bytes every 100ms, each at 8 KiB. 512 bytes every 50ms
    /// sits inside that envelope with a margin on both axes, and keeps two
    /// pieces under one kernel read should the reader fall behind a pause.
    /// A 64 KiB body (`maxInputBytes`) takes about 6.5s.
    ///
    /// Time paces the pieces because nothing on the master says the reader
    /// has taken them: `FIONREAD` and `TIOCOUTQ` on the master count the
    /// other direction, the slave is closed after spawn, and Darwin's kqueue
    /// write filter reports its room as zero (measured).
    public static let inputPieceBytes = 512
    public static let inputPiecePause: UInt64 = 50_000_000  // nanoseconds

    /// Type `text` as whoever reads the terminal takes it: one write for the
    /// shell, paced pieces for a program (`inputPieceBytes`).
    public func typeText(_ text: Data) async throws {
        guard !foregroundIsShell else {
            try write(text)
            return
        }
        try await writePaced(text)
    }

    /// Type `text` and press Enter, as whoever reads the terminal expects it.
    /// Returns the byte count written.
    ///
    /// A shell at its prompt takes the text and a line feed in one write —
    /// the contract every caller of the input route already relies on, and
    /// what names the command it creates. A program that took the foreground
    /// reads raw keys, and a keyboard's Enter is a carriage return: Claude
    /// Code's prompt keeps a bare line feed as text and never submits, while
    /// `\r` submits. The text goes in paced pieces, then the key in its own
    /// write after a settle, or the pair arrives as one paste whose Enter is
    /// swallowed. A cooked-mode program still sees a newline, because the tty
    /// maps `\r` to `\n` (ICRNL). An empty `text` presses Enter alone.
    public func typeLine(_ text: Data) async throws -> Int {
        guard !foregroundIsShell else {
            let line = text + Data("\n".utf8)
            noteSubmittedCommand(line)
            try write(line)
            return line.count
        }
        if !text.isEmpty {
            try await writePaced(text)
            try await Task.sleep(nanoseconds: Self.programEnterDelay)
        }
        try write(Data("\r".utf8))
        return text.count + 1
    }

    /// Write `text` in pieces of `inputPieceBytes`, `inputPiecePause` apart.
    /// The sleeps suspend the caller's task, never an event loop.
    private func writePaced(_ text: Data) async throws {
        var start = text.startIndex
        while start < text.endIndex {
            let end = min(text.endIndex, start + Self.inputPieceBytes)
            try write(text[start..<end])
            start = end
            if start < text.endIndex {
                try await Task.sleep(nanoseconds: Self.inputPiecePause)
            }
        }
    }

    /// Called with the lock released — `writeAndFlush` runs the pipeline inline
    /// when already on the event loop.
    private func writeToChannel(_ channel: Channel, _ bytes: Data) {
        var buffer = channel.allocator.buffer(capacity: bytes.count)
        buffer.writeBytes(bytes)
        channel.writeAndFlush(buffer, promise: nil)
    }

    public func resize(cols: UInt16, rows: UInt16) throws {
        let c = min(max(cols, 1), KittermConstants.maxCols)
        let r = min(max(rows, 1), KittermConstants.maxRows)
        let notify: (recorder: SessionRecorder?, resizes: [(UInt16, UInt16) -> Void]) =
            try stateLock.withLock {
                guard !terminated else { throw PtyError.closed }
                try setWindowSize(cols: c, rows: r)
                self.cols = c
                self.rows = r
                return (recorder, observers.values.map(\.onResize))
            }
        notify.recorder?.recordResize(cols: c, rows: r)
        for handler in notify.resizes {
            handler(c, r)
        }
    }

    /// The one `TIOCSWINSZ` write, for `resize` and the repaint nudge.
    /// Called under `stateLock` with the session alive. The kernel sends
    /// `SIGWINCH` to the foreground group when the size changed.
    private func setWindowSize(cols: UInt16, rows: UInt16) throws {
        var win = winsize(ws_row: rows, ws_col: cols, ws_xpixel: 0, ws_ypixel: 0)
        // The request argument is UInt on Linux and Int32 on Darwin.
        #if canImport(Darwin)
        let request = TIOCSWINSZ
        #else
        let request = UInt(TIOCSWINSZ)
        #endif
        guard ioctl(masterFD, request, &win) == 0 else {
            throw PtyError.ioctlFailed
        }
    }

    /// How long the window stays one row short before `nudgeWindowSize`
    /// restores it. Measured 2026-10-30 against an idle `claude` in a pane
    /// at 120x32: two writes with no pause between them coalesce into one
    /// `SIGWINCH` that reports the old size, and nothing repaints (0 bytes
    /// in four runs); 2 ms apart and more, each write repaints the whole
    /// screen (1685 bytes each). 50 ms keeps a margin on a loaded machine
    /// and is under what a person sees.
    static let windowNudgeRestoreDelay = TimeAmount.milliseconds(50)

    /// Make the foreground program repaint its screen for a client that
    /// just attached (ADR 0006): shrink the window by one row, then restore
    /// it after `windowNudgeRestoreDelay`, each a `TIOCSWINSZ` the kernel
    /// turns into a `SIGWINCH`. A full-screen program answers each with a
    /// full frame, which reaches the new client through the normal read
    /// path, after its replayed tail. The held `cols` and `rows`, the
    /// observers and the recorder never see the one-row size: the restore
    /// re-applies whatever the session holds then, so a resize that lands
    /// between the two writes wins. Returns false and writes nothing while
    /// the shell itself reads the terminal (its prompt needs no repaint, and
    /// the replay holds the scrollback) or the session is gone.
    ///
    /// `foregroundIsShell` is the same microsecond kernel read the listing
    /// row makes; this runs once per attach, never on the output path.
    @discardableResult
    public func nudgeWindowSize() -> Bool {
        guard !foregroundIsShell else { return false }
        let written: (ok: Bool, loop: EventLoop?) = stateLock.withLock {
            guard !terminated else { return (false, nil) }
            let shrunk = rows > 1 ? rows - 1 : rows + 1
            guard (try? setWindowSize(cols: cols, rows: shrunk)) != nil else { return (false, nil) }
            return (true, eventLoop)
        }
        guard written.ok else { return false }
        guard let loop = written.loop else {
            // No reader loop to come back on: restore at once rather than
            // leave the window a row short.
            restoreWindowSize()
            return true
        }
        loop.scheduleTask(in: Self.windowNudgeRestoreDelay) { [weak self] in
            self?.restoreWindowSize()
        }
        return true
    }

    /// The second half of `nudgeWindowSize`: the size the session holds now.
    private func restoreWindowSize() {
        stateLock.withLock {
            guard !terminated else { return }
            _ = try? setWindowSize(cols: cols, rows: rows)
        }
    }

    public var isRunning: Bool {
        stateLock.withLock { !terminated }
    }

    /// Absolute stream offset of the next output byte (the log head). A
    /// promoted observer attaches with `.sinceOffset(logHead)` — it has been
    /// receiving live output all along, so any replay would duplicate bytes.
    public var logHead: UInt64 {
        stateLock.withLock { log.head }
    }

    /// The log head read without the lock. Only correct on the event-loop
    /// thread, where nothing else can append; `handleRead` uses it to position
    /// marks it found before it takes the lock to append their bytes.
    private var logHeadUnlocked: UInt64 {
        log.head
    }

    public var observerCount: Int {
        stateLock.withLock { observers.count }
    }

    /// The PTY's current size, as the controller last set it. What a
    /// renderer outside the daemon needs to lay the output out the way the
    /// pane does (`GET …/output`, `read_screen`).
    public var paneSize: (cols: UInt16, rows: UInt16) {
        stateLock.withLock { (cols, rows) }
    }

    public func addObserver(_ id: UUID, handlers: ObserverHandlers) -> SessionLog.Snapshot {
        stateLock.withLock {
            observers[id] = handlers
            return log.tail(maxBytes: KittermConstants.sessionObserverReplayMaxBytes)
        }
    }

    public func removeObserver(_ id: UUID) {
        stateLock.withLock { _ = observers.removeValue(forKey: id) }
    }

    /// Bounded so a caller cannot pile up connections against one session.
    public static let maxCommandWaiters = 64

    /// What asking to wait on a command got you.
    public enum CommandWaitOutcome {
        /// Already finished — answer the caller now.
        case finished
        /// Registered; this completes when the closing mark is indexed.
        case waiting(EventLoopFuture<Void>)
        /// This session already has `maxCommandWaiters` callers blocked on it.
        case tooManyWaiters
    }

    /// Ask to be told when command `index` (1-based) has finished. Waiting on
    /// one that has not started is legitimate: a caller writes input and waits
    /// on the command it just created, and those race by nature.
    public func awaitCommandEnd(
        index: Int,
        on eventLoop: EventLoop
    ) -> CommandWaitOutcome {
        stateLock.withLock {
            let commands = SessionCommands.pair(
                from: markStore.marks,
                firstIndex: markStore.firstRetainedIndex
            )
            if let existing = commands.first(where: { $0.index == index }), !existing.running {
                return .finished
            }
            guard commandWaiters.count < Self.maxCommandWaiters else {
                return .tooManyWaiters
            }
            let promise = eventLoop.makePromise(of: Void.self)
            commandWaiters.append((index, promise))
            return .waiting(promise.futureResult)
        }
    }

    /// Drop a timed-out waiter so it stops counting against the cap. The
    /// promise is completed, not discarded — NIO traps an uncompleted one, and
    /// the caller has already answered, so its `whenComplete` is a no-op.
    public func cancelCommandWait(_ future: EventLoopFuture<Void>) {
        let removed = stateLock.withLock { () -> [EventLoopPromise<Void>] in
            var taken: [EventLoopPromise<Void>] = []
            commandWaiters.removeAll { waiter in
                guard waiter.promise.futureResult === future else { return false }
                taken.append(waiter.promise)
                return true
            }
            return taken
        }
        for promise in removed { promise.succeed(()) }
    }

    public func appendMark(_ mark: SessionMark) {
        stateLock.withLock { markStore.append(mark) }
    }

    /// Set, or clear, the listener for `commandEnd` marks. Called once by
    /// the registry when it admits the session.
    public func setCommandEndHandler(_ handler: ((Int32) -> Void)?) {
        stateLock.withLock { onCommandEnd = handler }
    }

    /// Set, or clear, the listener for a failed command in an orchestrated
    /// session (`command.failed` on the event feed). Called once by the
    /// registry when it admits the session.
    public func setCommandFailedHandler(_ handler: ((SessionCommand) -> Void)?) {
        stateLock.withLock { onCommandFailed = handler }
    }

    /// Set, or clear, the listener for every paired command that ended
    /// (`PullNudger`). Called by the registry when it admits the session.
    public func setCommandEndedHandler(_ handler: ((SessionCommand) -> Void)?) {
        stateLock.withLock { onCommandEnded = handler }
    }

    public func marksSnapshot() -> [SessionMark] {
        stateLock.withLock { markStore.marks }
    }

    /// This session's commands, numbered stably. Prefer this to pairing
    /// `marksSnapshot()` by hand, which renumbers from 1 once the window slides.
    public func commandsSnapshot() -> [SessionCommand] {
        stateLock.withLock {
            SessionCommands.pair(
                from: markStore.marks,
                firstIndex: markStore.firstRetainedIndex
            )
        }
    }

    /// Oldest command still retained; anything below it has aged out.
    public var firstRetainedCommandIndex: Int {
        stateLock.withLock { markStore.firstRetainedIndex }
    }

    /// A command's captured output for the agent-facing API. `data` is the tail
    /// `maxBytes` of the requested range (older bytes are what an agent least
    /// needs when a command floods); `total` is the full range size and
    /// `truncated`/`pruned` say whether bytes were dropped for the cap or
    /// rotated out of the ring.
    public struct OutputRange: Sendable {
        public let data: Data
        public let start: UInt64
        public let total: Int
        public let truncated: Bool
        public let pruned: Bool
    }

    /// Output bytes in `[from, to)`, falling back to retained output on disk
    /// when the range has rotated out of the ring.
    ///
    /// Asynchronous because that fallback reads a file, which must not happen
    /// on the event loop; `completion` fires on the store's queue, so callers
    /// hop back to their own loop.
    public func outputRange(
        from: UInt64,
        to: UInt64,
        maxBytes: Int,
        completion: @escaping @Sendable (OutputRange) -> Void
    ) {
        let ring = outputRange(from: from, to: to, maxBytes: maxBytes)
        let store = stateLock.withLock { logStore }
        guard ring.pruned, let store else { return completion(ring) }
        // The file does not begin at stream offset zero — the store attaches
        // after the shell has already printed — so `SessionLogStore` holds that
        // origin and translates. Ask it in stream offsets.
        let end = min(to, logHead)
        let start = end > UInt64(maxBytes) ? max(from, end - UInt64(maxBytes)) : from
        store.read(from: start, to: end) { data, actualStart in
            let total = Int(end - min(from, end))
            completion(
                OutputRange(
                    data: data,
                    start: actualStart,
                    total: total,
                    truncated: total > maxBytes,
                    // Only still pruned if even the file no longer has it.
                    pruned: actualStart > from
                )
            )
        }
    }

    /// Output bytes in `[from, to)` (pass a large `to` for a still-running
    /// command to read up to now), bounded to the tail `maxBytes`. Ring only —
    /// use the asynchronous overload to fall back to retained output. Read
    /// under the lock, like the other log accessors.
    public func outputRange(from: UInt64, to: UInt64, maxBytes: Int) -> OutputRange {
        stateLock.withLock {
            let end = min(to, log.head)
            let reqStart = min(from, end)
            let total = Int(end - reqStart)
            let pruned = from < log.base
            let boundedStart = total > maxBytes ? end - UInt64(maxBytes) : reqStart
            let snap = log.range(from: boundedStart, to: end)
            return OutputRange(
                data: snap.data,
                start: snap.start,
                total: total,
                truncated: total > maxBytes,
                pruned: pruned
            )
        }
    }

    func attachRecorder(_ recorder: SessionRecorder) {
        stateLock.withLock { self.recorder = recorder }
    }

    /// The store's first byte is whatever arrives next, so `make` is handed
    /// the current head to use as the file's origin.
    func attachLogStore(_ make: (UInt64) -> SessionLogStore?) {
        stateLock.withLock {
            if let store = make(log.head) { self.logStore = store }
        }
    }

    /// How a newly attaching controller wants missed output replayed.
    public enum ReplayRequest: Equatable {
        /// Client counted its received bytes; replay everything after them.
        case sinceOffset(UInt64)
        /// Fresh page with no screen state; replay the recent tail only.
        case tail(maxBytes: Int)
        /// Client cannot name an offset (old client, or the startup gap
        /// before the first adoption); replay the gap since the last
        /// delivered byte.
        case fromDetachPoint
    }

    /// Returns the replay snapshot instead of delivering it through
    /// `onOutput`, so the caller can frame it (e.g. announce offsets) before
    /// any live bytes. Safe because the handler and the PTY reader share the
    /// daemon's single event-loop thread: no output can interleave between
    /// this returning and the caller sending the snapshot.
    @discardableResult
    public func attach(
        onOutput: @escaping (Data) -> Void,
        onExit: @escaping (Int32) -> Void,
        onCwd: ((String) -> Void)? = nil,
        onTitle: ((String) -> Void)? = nil,
        replay: ReplayRequest = .fromDetachPoint
    ) -> SessionLog.Snapshot {
        let resumed: (snapshot: SessionLog.Snapshot, wasPaused: Bool) = stateLock.withLock {
            self.onOutput = onOutput
            self.onExit = onExit
            self.onCwd = onCwd
            self.onTitle = onTitle
            attached = true
            let snapshot: SessionLog.Snapshot
            switch replay {
            case .sinceOffset(let offset):
                snapshot = log.snapshot(from: offset)
            case .tail(let maxBytes):
                snapshot = log.tail(maxBytes: maxBytes)
            case .fromDetachPoint:
                let gap = log.snapshot(from: detachOffset)
                if gap.pruned {
                    // Requesters on this path are old clients that ignore the
                    // resync flag and append the replay to their stale screen.
                    // A full-ring append would garble it for minutes; a small
                    // tail bounds the damage the same way a fresh page does.
                    let tail = log.tail(
                        maxBytes: KittermConstants.sessionObserverReplayMaxBytes
                    )
                    snapshot = SessionLog.Snapshot(
                        data: tail.data,
                        start: tail.start,
                        pruned: true
                    )
                } else {
                    snapshot = gap
                }
            }
            // Everything up to head is now the controller's; a re-attach
            // without an intervening detach must not replay it again.
            detachOffset = log.head
            let wasPaused = readingPaused
            readingPaused = false
            return (snapshot, wasPaused)
        }
        if resumed.wasPaused { setChannelAutoRead(true) }
        if onCwd != nil { startCwdPolling() }
        return resumed.snapshot
    }

    public func detach(onExitWhileDetached: ((Int32) -> Void)? = nil) {
        let state: (wasPaused: Bool, missedExit: Int32?) = stateLock.withLock {
            attached = false
            onOutput = nil
            onExit = onExitWhileDetached
            onCwd = nil
            onTitle = nil
            // The controller saw everything up to here; the gap for the next
            // offset-less attach starts now.
            detachOffset = log.head
            let paused = readingPaused
            readingPaused = false
            // `deliverExit` fires once and never again. A shell that exited
            // before this handler was installed (an API spawn whose command
            // failed at once) would otherwise be an exit nobody hears about.
            let missed = exitNotified ? shellExitCode : nil
            return (paused, missed)
        }
        // After `onCwd` is cleared, so a start that races this call either
        // stored its poll already or schedules none.
        stopCwdPolling()
        if state.wasPaused { setChannelAutoRead(true) }
        if let code = state.missedExit {
            onExitWhileDetached?(code)
        }
    }

    // MARK: - Live cwd polling

    /// Cadence for the cwd poll. 2s is imperceptible for "restore where I was"
    /// while keeping the syscall rate negligible on the shared event loop.
    private static let cwdPollInterval = TimeAmount.seconds(2)

    /// Read the shell process's own working directory.
    ///
    /// Both forms are a kernel-state read rather than blocking I/O — a
    /// `proc_pidinfo` call on Darwin, a `readlink` of a procfs symlink on
    /// Linux — and both return nil for a reaped pid or any failure, so the
    /// caller never throws and the poll simply keeps its last answer.
    static func currentDirectory(ofPID pid: pid_t) -> String? {
        #if canImport(Darwin)
        var info = proc_vnodepathinfo()
        let size = Int32(MemoryLayout<proc_vnodepathinfo>.size)
        let rc = proc_pidinfo(pid, PROC_PIDVNODEPATHINFO, 0, &info, size)
        guard rc == size else { return nil }
        return withUnsafeBytes(of: &info.pvi_cdir.vip_path) { raw in
            let cString = raw.baseAddress!.assumingMemoryBound(to: CChar.self)
            let path = String(cString: cString)
            return path.isEmpty ? nil : path
        }
        #else
        // `readlink`, not `realpath`: the target may have been deleted or be
        // unreachable, and we want whatever the kernel says the cwd is rather
        // than a resolution that can fail or block on a dead mount.
        var buffer = [CChar](repeating: 0, count: Int(PATH_MAX))
        let count = readlink("/proc/\(pid)/cwd", &buffer, buffer.count - 1)
        guard count > 0 else { return nil }
        buffer[count] = 0
        let path = String(cString: buffer)
        return path.isEmpty ? nil : path
        #endif
    }

    /// The name a process was started under: the last path component of its
    /// `argv[0]`, less the `-` a login shell carries. Nil for a reaped pid,
    /// an empty argv, or any failure. `KERN_PROCARGS2` on Darwin and
    /// `/proc/<pid>/cmdline` on Linux both read the live argv, so a program
    /// that rewrote its title reads as that title, as in `ps`. The same kind
    /// of kernel-state read as `currentDirectory`.
    static func invocationName(ofPID pid: pid_t) -> String? {
        let pair = argv0And1(ofPID: pid)
        guard let argv0 = pair.0, !argv0.isEmpty else { return nil }
        var name = URL(fileURLWithPath: argv0).lastPathComponent
        if name.hasPrefix("-") { name.removeFirst() }
        // Node-based CLI wrappers (such as `gemini`, whose shebang is
        // `#!/usr/bin/env node`) have `argv[0] == "node"` and the script
        // path in `argv[1]`. Unwrap `gemini` / `gemini.js` so `foregroundProgram`
        // reports `"gemini"` instead of `"node"`.
        if name == "node", let argv1 = pair.1, !argv1.isEmpty {
            let script = URL(fileURLWithPath: argv1).lastPathComponent
            if script == "gemini" || script == "gemini.js" {
                return "gemini"
            }
        }
        return name.isEmpty ? nil : name
    }

    /// A process's `argv[0]` and `argv[1]` as the kernel holds them, or nils
    /// for any failure.
    private static func argv0And1(ofPID pid: pid_t) -> (String?, String?) {
        #if canImport(Darwin)
        guard let args = procArgs(ofPID: pid) else { return (nil, nil) }
        let start0 = args.strings
        guard start0 < args.buffer.count else { return (nil, nil) }
        let end0 = args.buffer[start0..<args.buffer.count].firstIndex(of: 0) ?? args.buffer.count
        let a0 = String(decoding: args.buffer[start0..<end0], as: UTF8.self)
        var a1: String?
        if args.argc >= 2 {
            let start1 = end0 + 1
            if start1 < args.buffer.count {
                let end1 = args.buffer[start1..<args.buffer.count].firstIndex(of: 0) ?? args.buffer.count
                a1 = String(decoding: args.buffer[start1..<end1], as: UTF8.self)
            }
        }
        return (a0, a1)
        #else
        let fd = open("/proc/\(pid)/cmdline", O_RDONLY | O_CLOEXEC)
        guard fd >= 0 else { return (nil, nil) }
        defer { _ = close(fd) }
        var bytes: [UInt8] = []
        var chunk = [UInt8](repeating: 0, count: 4096)
        while true {
            let count = read(fd, &chunk, chunk.count)
            guard count > 0 else { break }
            bytes.append(contentsOf: chunk[0..<count])
            if bytes.filter({ $0 == 0 }).count >= 2 { break }
        }
        guard !bytes.isEmpty else { return (nil, nil) }
        let parts = bytes.split(separator: 0, maxSplits: 2, omittingEmptySubsequences: false)
        let a0 = parts.first.map { String(decoding: $0, as: UTF8.self) }
        let a1 = parts.count >= 2 ? String(decoding: parts[1], as: UTF8.self) : nil
        return (a0, a1)
        #endif
    }

    /// The value of `name` in a process's environment as the kernel holds
    /// it, or nil for a reaped pid, a variable it does not carry, or any
    /// failure (`running-servers` round 3): a pane's shell exports
    /// `KITTERM_SESSION_ID`, and a server keeps it after it leaves the
    /// terminal and its starter exits, so the variable attributes a server
    /// no tty and no parent chain can. The same `KERN_PROCARGS2` buffer as
    /// `argv0`: the strings after the `argc` argv strings are the
    /// environment. `/proc/<pid>/environ` on Linux.
    static func environmentValue(ofPID pid: pid_t, name: String) -> String? {
        let prefix = Array("\(name)=".utf8)
        #if canImport(Darwin)
        guard let args = procArgs(ofPID: pid) else { return nil }
        var index = args.strings
        var skipped = 0
        // Past the argv strings, then one environment string at a time.
        while index < args.buffer.count {
            let end = args.buffer[index..<args.buffer.count].firstIndex(of: 0) ?? args.buffer.count
            if skipped < args.argc {
                skipped += 1
            } else if args.buffer[index..<end].starts(with: prefix) {
                return String(decoding: args.buffer[(index + prefix.count)..<end], as: UTF8.self)
            }
            index = end + 1
        }
        return nil
        #else
        let fd = open("/proc/\(pid)/environ", O_RDONLY | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        defer { _ = close(fd) }
        var bytes: [UInt8] = []
        var chunk = [UInt8](repeating: 0, count: 4096)
        while true {
            let count = read(fd, &chunk, chunk.count)
            guard count > 0 else { break }
            bytes.append(contentsOf: chunk[0..<count])
        }
        for entry in bytes.split(separator: 0) where entry.starts(with: prefix) {
            return String(decoding: entry.dropFirst(prefix.count), as: UTF8.self)
        }
        return nil
        #endif
    }

    #if canImport(Darwin)
    /// The `KERN_PROCARGS2` buffer of a process: an Int32 `argc`, the exec
    /// path, NUL padding, then the argv strings and the environment, each
    /// NUL-terminated; `strings` is the offset of the first argv string.
    /// Nil for a reaped pid or any failure.
    private static func procArgs(ofPID pid: pid_t) -> (buffer: [UInt8], argc: Int, strings: Int)? {
        var mib: [Int32] = [CTL_KERN, KERN_PROCARGS2, pid]
        var size = 0
        guard sysctl(&mib, 3, nil, &size, nil, 0) == 0, size > MemoryLayout<Int32>.size else { return nil }
        var buffer = [UInt8](repeating: 0, count: size)
        guard sysctl(&mib, 3, &buffer, &size, nil, 0) == 0, size > MemoryLayout<Int32>.size else { return nil }
        let argc = buffer.withUnsafeBytes { $0.load(as: Int32.self) }
        guard argc > 0 else { return nil }
        var index = MemoryLayout<Int32>.size
        while index < size, buffer[index] != 0 { index += 1 }
        while index < size, buffer[index] == 0 { index += 1 }
        guard index < size else { return nil }
        return (Array(buffer[0..<size]), Int(argc), index)
    }
    #endif

    /// The executable a process is running, or nil for a reaped pid or any
    /// failure. The same kind of kernel-state read as `currentDirectory`.
    static func executablePath(ofPID pid: pid_t) -> String? {
        #if canImport(Darwin)
        // PROC_PIDPATHINFO_MAXSIZE is a macro Swift cannot see: 4 * MAXPATHLEN.
        var buffer = [CChar](repeating: 0, count: 4 * Int(PATH_MAX))
        let count = proc_pidpath(pid, &buffer, UInt32(buffer.count))
        guard count > 0 else { return nil }
        return String(cString: buffer)
        #else
        var buffer = [CChar](repeating: 0, count: Int(PATH_MAX))
        let count = readlink("/proc/\(pid)/exe", &buffer, buffer.count - 1)
        guard count > 0 else { return nil }
        buffer[count] = 0
        return String(cString: buffer)
        #endif
    }

    /// The shell's working directory as last observed by the poll, for readers
    /// on other threads (the session-list API). Falls back to the spawn cwd
    /// before the first poll.
    public var currentCwd: String {
        stateLock.withLock { lastPolledCwd ?? initialCwd }
    }

    /// The shell's working directory right now, read from the kernel. The
    /// poll only runs while a controller is attached, so a detached session's
    /// `currentCwd` freezes at detach time — exactly the sessions the fleet
    /// view supervises. `proc_pidinfo` is a microsecond read, so the listing
    /// API asks the kernel directly and falls back to the last-known value.
    public var liveCwd: String {
        Self.currentDirectory(ofPID: pid) ?? currentCwd
    }

    /// `cwdTask` is read and written under `stateLock` only. The check and
    /// the store are one critical section, and `detach` and `terminate` stop
    /// the poll after they change the state this checks, so a start that
    /// races either of them leaves no poll. `scheduleRepeatedTask` is
    /// thread-safe and only queues the task: it runs no callback and does
    /// not wait on the loop.
    private func startCwdPolling() {
        stateLock.withLock {
            guard !terminated, onCwd != nil, cwdTask == nil, let eventLoop else { return }
            // Seed only when nothing was ever polled: a reattach must not
            // regress a fresher value back to the spawn cwd.
            if lastPolledCwd == nil { lastPolledCwd = initialCwd }
            cwdTask = eventLoop.scheduleRepeatedTask(
                initialDelay: Self.cwdPollInterval,
                delay: Self.cwdPollInterval
            ) { [weak self] _ in
                self?.pollCwd()
            }
        }
    }

    /// Takes the task under the lock, so two callers never release the same
    /// task, and cancels it with the lock released. `cancel()` is
    /// thread-safe and hops to the loop itself.
    private func stopCwdPolling() {
        let task: RepeatedTask? = stateLock.withLock {
            let task = cwdTask
            cwdTask = nil
            return task
        }
        task?.cancel()
    }

    private func pollCwd() {
        guard let path = Self.currentDirectory(ofPID: pid) else { return }
        // Read, compare, and store the cwd under the lock so the session-list
        // API can read it from another thread; call the client callback with
        // the lock released, per the class invariant.
        let callback: ((String) -> Void)? = stateLock.withLock {
            guard path != lastPolledCwd else { return nil }
            lastPolledCwd = path
            return onCwd
        }
        guard let callback else { return }
        // The cwd moved, so the project may have. The resolution is a run of
        // `stat` calls that a dead mount can block, so it never runs here on
        // the event loop: it goes to the project queue and lands in the cache
        // when it is done. The listing row compares the cached cwd with the
        // kernel's and resolves again itself when the two differ.
        Self.projectQueue.async { [weak self] in _ = self?.project(forCwd: path) }
        callback(path)
    }

    /// One serial queue for every session's poll-driven resolution. Serial,
    /// so a stalled mount delays the other sessions' resolutions and nothing
    /// else; the loop and the listing never wait on it.
    private static let projectQueue = DispatchQueue(label: "kitterm.project-resolve", qos: .utility)

    // MARK: - Project

    /// The project last resolved for this session, or nil before the first
    /// resolution and outside every project. The cached fact; readers on
    /// other threads take it without a resolution.
    public var project: ResolvedProject? {
        stateLock.withLock { projectStorage }
    }

    /// The project for `cwd`, resolved through `ProjectStore.shared` only
    /// when `cwd` differs from the one the cached project was resolved for
    /// or the projects file changed since. The cwd poll queues this on a
    /// change while a controller is attached; the listing row calls it on
    /// the registry actor with the kernel's cwd, which covers a detached
    /// session the poll does not run for. A resolution is a bounded run of
    /// `stat` calls, never on the output path and never on an event loop.
    public func project(forCwd cwd: String) -> ResolvedProject? {
        let store = ProjectStore.shared
        let generation = store.generation
        let cached: ResolvedProject?? = stateLock.withLock {
            guard projectCwd == cwd, projectGeneration == generation else { return nil }
            return .some(projectStorage)
        }
        if let cached { return cached }
        let resolved = store.resolve(cwd: cwd)
        stateLock.withLock {
            projectStorage = resolved
            projectCwd = cwd
            projectGeneration = generation
        }
        return resolved
    }

    public func pauseReading() {
        let changed = stateLock.withLock { () -> Bool in
            guard !readingPaused else { return false }
            readingPaused = true
            return true
        }
        if changed { setChannelAutoRead(false) }
    }

    public func resumeReading() {
        let changed = stateLock.withLock { () -> Bool in
            guard readingPaused else { return false }
            readingPaused = false
            return true
        }
        if changed { setChannelAutoRead(true) }
    }

    /// Channel options are thread-safe and hop to the loop internally, so this
    /// is called with the lock released.
    private func setChannelAutoRead(_ enabled: Bool) {
        let channel = stateLock.withLock { readChannel }
        channel?.setOption(ChannelOptions.autoRead, value: enabled).whenFailure { _ in }
    }

    public func terminate() {
        // Everything that can block — closing the channel, signalling the child
        // — happens after the lock is released. Waiting on the event loop while
        // holding it deadlocks against `write()`, which the loop itself calls.
        typealias Shutdown = (channel: Channel?, recorder: SessionRecorder?, logStore: SessionLogStore?)
        let shutdown: Shutdown? = stateLock.withLock {
            guard !terminated else { return nil }
            terminated = true
            let channel = readChannel
            let recorder = self.recorder
            self.readChannel = nil
            self.recorder = nil
            // The shell is going away; undelivered input has nowhere to go.
            pendingInput = Data()
            _ = close(masterFD)
            return (channel, recorder, nil)
        }
        // After `terminated` is set, so a start that races this call either
        // stored its poll already or schedules none.
        stopCwdPolling()
        guard let shutdown else { return }

        // Answer blocked callers now. `deliverExit` does this too, but a
        // terminate may never reach it, and a dropped promise is a NIO leak.
        failCommandWaiters()
        shutdown.recorder?.close()
        // Thread-safe and non-blocking: NIO hops to the loop itself.
        shutdown.channel?.close(promise: nil)
        if kill(pid, 0) == 0 {
            kill(-pid, SIGHUP)
            let child = pid
            DispatchQueue.global().asyncAfter(deadline: .now() + 0.5) {
                if kill(child, 0) == 0 {
                    kill(-child, SIGKILL)
                }
            }
        }
    }

    private func startExitWatcher() {
        let watchedPid = pid
        DispatchQueue.global(qos: .utility).async { [weak self] in
            var status: Int32 = 0
            let waited = waitpid(watchedPid, &status, 0)
            guard waited == watchedPid else { return }
            let code: Int32
            if _WSTATUS(status) == 0 {
                code = (status >> 8) & 0xff
            } else if (((status & 0x7f) + 1) >> 1) > 0 {
                code = 128 + (status & 0x7f)
            } else {
                code = -1
            }
            guard let self else { return }
            // Deliver on the event loop so exit cannot overtake output that is
            // still queued there; fall back to direct delivery pre-reader.
            let loop = self.stateLock.withLock { self.eventLoop }
            if let loop {
                loop.execute { self.deliverExit(code) }
            } else {
                self.deliverExit(code)
            }
        }
    }

    /// Remember what a program asked the shell to run, so the command it
    /// creates can be named even when the shell does not report one.
    ///
    /// Only whole submissions count: a partial write, or a keystroke answering
    /// a prompt, is not a command. Multi-line input names the first command
    /// only — the shell reports the rest, or they stay anonymous.
    public func noteSubmittedCommand(_ data: Data) {
        guard let text = String(data: data, encoding: .utf8), text.hasSuffix("\n") else { return }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.count <= KittermConstants.maxTitleLength else { return }
        stateLock.withLock { submittedCommand = trimmed }
    }

    /// Exit code, once the shell has exited.
    public var exitCode: Int32? {
        stateLock.withLock { shellExitCode }
    }

    /// When output last arrived, or nil if the shell has printed nothing yet.
    public var lastOutputAt: Date? {
        stateLock.withLock { lastOutputAtStorage }
    }

    /// The latest hook report, if any.
    public var agentStatus: AgentStatus? {
        stateLock.withLock { agentStatusStorage }
    }

    /// Record what a hook just reported. A newer report replaces an older one
    /// — only the latest matters, and its timestamp is the evidence the merge
    /// rule weighs — so every hook is recorded, even a repeat.
    ///
    /// Returns true when the report is a transition: a different status than
    /// the last one recorded, or the same `needs-input` with a different
    /// message. The caller appends one `agent.status` event per transition,
    /// so a busy agent's `PreToolUse` per tool call (dozens a minute) reaches
    /// the feed as one `working`, not as one event per call.
    ///
    /// The memory of the last transition is the stored report itself. It is
    /// carried through a live-upgrade takeover (`TakeoverState` restores it,
    /// and the feed keeps its epoch and cursor), so a `working` after the
    /// takeover stays silent. It ends with the session: a shell that exits
    /// is reaped with its report, and a fresh session's first report is
    /// always a transition.
    ///
    /// `ownJobs` is the count of running background jobs a `Stop` named; it
    /// rides on the `completed` report. Any change in the count (`0 -> N`,
    /// `N -> M`, `N -> 0`) is a transition, while an unchanged count (`0 -> 0`,
    /// `N -> N`) stays silent: the idle notice is dropped while a count stands
    /// (`recordAgentNotification`), so without this the `Stop` of the turn that
    /// reports the job's result would be a `completed` after a `completed`, and
    /// the feed would not hear it.
    @discardableResult
    public func recordAgentStatus(_ report: AgentReport, message: String?, ownJobs: Int = 0) -> Bool {
        stateLock.withLock {
            recordAgentStatusLocked(report, message: message, ownJobs: ownJobs)
        }
    }

    /// Record a `Notification` hook atomically under `stateLock`: while the
    /// standing report ended with a running job of its own, an `idle_prompt`
    /// notice is dropped without replacing the standing `completed` report.
    @discardableResult
    public func recordAgentNotification(message: String?, isIdleNotice: Bool) -> Bool {
        stateLock.withLock {
            if isIdleNotice, agentStatusStorage?.endedWithOwnJob == true {
                return false
            }
            return recordAgentStatusLocked(.needsInput, message: message, ownJobs: 0)
        }
    }

    private func recordAgentStatusLocked(_ report: AgentReport, message: String?, ownJobs: Int) -> Bool {
        let previous = agentStatusStorage
        let next = AgentStatus(report: report, message: message, at: Date(), ownJobs: ownJobs)
        agentStatusStorage = next
        let countChanged = (previous?.ownJobs ?? 0) != next.ownJobs
        return previous?.report != report || previous?.message != message || countChanged
    }

    /// The Claude Code session that ran here, if a hook has named one.
    public var agentJoin: AgentJoin? {
        stateLock.withLock { agentJoinStorage }
    }

    /// Record the `session_id` and `transcript_path` a hook carried. Every
    /// hook carries them, so this runs once per hook, and the latest wins:
    /// a second `claude` in the same shell replaces the first. A repeat is a
    /// lock and two string compares; nothing is emitted, because the join is
    /// a fact for a later reader, not a transition the feed should hear.
    public func recordAgentJoin(_ join: AgentJoin) {
        stateLock.withLock {
            if agentJoinStorage != join { agentJoinStorage = join }
        }
    }

    /// Record the join a hook carried, unless the hook is a stranger's.
    ///
    /// The daemon exports `KITTERM_SESSION_ID` into every shell, and a
    /// process that inherits it can later host a conversation that belongs
    /// to another pane (a Claude Code background process, issue #181). Its
    /// hooks name this pane. A hook is a stranger's when this pane already
    /// holds a join with another `session_id` and the payload's `cwd` is
    /// outside the pane's project (`ownsHook`). The pane then keeps its
    /// join, and the caller records no status and holds no approval.
    ///
    /// Every other hook is accepted as before: the first join (the pane has
    /// no owner yet, so there is nothing to protect), the same `session_id`
    /// again, a second `claude` whose `cwd` is in the pane's project or in
    /// the project of the pane's foreground program, and a payload with no
    /// usable `cwd`, which cannot be judged. The same or the
    /// first `session_id` costs one lock and one compare. Called off the
    /// event loop, because `ownsHook` can resolve a project.
    public func admitAgentJoin(_ join: AgentJoin, cwd: String?) -> AgentJoinAdmission {
        guard let held = agentJoin, held.sessionID != join.sessionID,
              let cwd, !ownsHook(fromCwd: cwd)
        else {
            recordAgentJoin(join)
            return .accepted
        }
        let first = stateLock.withLock {
            if refusedJoinIDs.count >= Self.maxRefusedJoins { refusedJoinIDs = [] }
            return refusedJoinIDs.insert(join.sessionID).inserted
        }
        return .refused(first: first)
    }

    /// Does a hook sent from `hookCwd` belong to this pane? The pane has two
    /// reference directories: the shell's cwd, and the cwd of the process
    /// that leads the terminal's foreground group (`foregroundLeader`), so a
    /// `(cd other && claude)` or a nested shell that changed directory still
    /// counts. A background process that inherited the pane's environment
    /// is not the foreground, so its cwd is no reference. The hook belongs
    /// when it passes `hook(at:isIn:orUnder:)` against either reference.
    /// Both sides use the cwd resolution alone, with no `project:` label
    /// override. The hook's path is made real first, because the kernel
    /// reports a process's cwd as a real path.
    ///
    /// The last verdict is kept with what it was judged under. A stranger's
    /// hooks repeat one cwd, so after the first each costs the kernel reads
    /// (two `proc_pidinfo`, one `tcgetpgrp`, the leader's argv), a `stat` of
    /// the projects file and four compares; the `realpath` and the `.git`
    /// walk run again only when a path or the file moved.
    func ownsHook(fromCwd hookCwd: String) -> Bool {
        let paneCwd = liveCwd
        let leaderCwd = foregroundLeader.flatMap { Self.currentDirectory(ofPID: $0.group) }
        let generation = ProjectStore.shared.generation
        let cached: Bool? = stateLock.withLock {
            guard let last = hookOwnerCache, last.hookCwd == hookCwd, last.paneCwd == paneCwd,
                  last.leaderCwd == leaderCwd, last.generation == generation
            else { return nil }
            return last.owned
        }
        if let cached { return cached }
        let realCwd = ProjectStore.canonicalRoot(hookCwd)
        var owned = Self.hook(at: realCwd, isIn: project(forCwd: paneCwd), orUnder: paneCwd)
        // The store resolves the leader's cwd: `project(forCwd:)` would
        // replace the session's cached project with the leader's.
        if !owned, let leaderCwd, leaderCwd != paneCwd {
            owned = Self.hook(at: realCwd, isIn: ProjectStore.shared.resolve(cwd: leaderCwd), orUnder: leaderCwd)
        }
        stateLock.withLock {
            hookOwnerCache = (
                hookCwd: hookCwd, paneCwd: paneCwd, leaderCwd: leaderCwd, generation: generation, owned: owned
            )
        }
        return owned
    }

    /// The test of one reference directory of the pane, with the project it
    /// resolves to. Inside a project, the hook's path must resolve to the
    /// same root, or to a root at or under it, or to a root that holds it:
    /// a registered root inside a checkout then matches the checkout and its
    /// worktrees, which resolve to the checkout's root. Outside every
    /// project, the hook's path must be the reference directory or under it.
    private static func hook(at realCwd: String, isIn project: ResolvedProject?, orUnder cwd: String) -> Bool {
        guard let root = project?.root else {
            return ProjectStore.isPrefix(ProjectStore.normalize(cwd), of: realCwd)
        }
        guard let other = ProjectStore.shared.resolve(cwd: realCwd)?.root else { return false }
        return ProjectStore.isPrefix(root, of: other) || ProjectStore.isPrefix(other, of: root)
    }

    /// Rename the session, pushing the new name to the attached controller and
    /// every observer so open tabs follow without a reload. nil clears the
    /// name; clients receive an empty title and fall back to their own.
    public func setName(_ name: String?) {
        let push: (title: String, handlers: [(String) -> Void], loop: EventLoop?) = stateLock.withLock {
            nameStorage = name
            var handlers: [(String) -> Void] = []
            if attached, let controller = onTitle { handlers.append(controller) }
            handlers.append(contentsOf: observers.values.compactMap(\.onTitle))
            return (name ?? "", handlers, eventLoop)
        }
        guard !push.handlers.isEmpty else { return }
        // The handlers write to WebSocket channels, which NIO allows only from
        // their event loop — and this may be called from a Task thread (the
        // PATCH route resolves the session inside the registry actor). Hop,
        // the way `startExitWatcher` delivers an exit; pre-reader there is no
        // loop and no client to push to either.
        let deliver = {
            for handler in push.handlers { handler(push.title) }
        }
        if let loop = push.loop {
            loop.execute(deliver)
        } else {
            deliver()
        }
    }

    /// Update the free-text note. Metadata only — nothing to push, the fleet
    /// view reads it on its next poll.
    public func setNote(_ note: String?) {
        stateLock.withLock { noteStorage = note }
    }

    /// Replace the label set. Adding labels to a browser session makes it
    /// orchestrated (the longer linger window) from then on — deliberate: a
    /// program that adopts a session takes responsibility for it.
    public func updateLabels(_ labels: SessionLabels) {
        stateLock.withLock { labelsStorage = labels }
    }

    /// Drop retained output. Separate from `terminate()` so a session can
    /// outlive its shell with its records intact; the registry calls this when
    /// it finally reaps the session.
    public func discardRetainedOutput() {
        let store = stateLock.withLock { () -> SessionLogStore? in
            let store = logStore
            logStore = nil
            return store
        }
        store?.close()
    }

    /// A dead shell finishes nobody's command; release waiters now rather than
    /// leaving them to time out.
    private func failCommandWaiters() {
        let promises = stateLock.withLock { () -> [EventLoopPromise<Void>] in
            let pending = commandWaiters.map(\.promise)
            commandWaiters.removeAll()
            return pending
        }
        for promise in promises { promise.succeed(()) }
    }

    private func deliverExit(_ code: Int32) {
        let handlers: (controller: ((Int32) -> Void)?, observers: [(Int32) -> Void])? =
            stateLock.withLock {
                guard !exitNotified else { return nil }
                exitNotified = true
                shellExitCode = code
                // A shell that dies mid-command never sends the mark closing
                // it, which would leave that command running forever and give
                // a waiter nothing to read. Close it with the shell's own exit.
                let open = SessionCommands.pair(
                    from: markStore.marks,
                    firstIndex: markStore.firstRetainedIndex
                ).last
                if open?.running == true {
                    markStore.append(
                        SessionMark(
                            offset: logHeadUnlocked,
                            kind: .commandEnd,
                            exit: code,
                            command: nil
                        )
                    )
                }
                return (onExit, observers.values.map(\.onExit))
            }
        guard let handlers else { return }
        failCommandWaiters()
        handlers.controller?(code)
        for observerExit in handlers.observers {
            observerExit(code)
        }
    }

    private static func resolvedShell() -> String {
        if let shell = ProcessInfo.processInfo.environment["SHELL"], !shell.isEmpty,
           FileManager.default.isExecutableFile(atPath: shell) {
            return shell
        }
        for candidate in ["/bin/zsh", "/bin/bash", KittermConstants.defaultShellFallback] {
            if FileManager.default.isExecutableFile(atPath: candidate) {
                return candidate
            }
        }
        return KittermConstants.defaultShellFallback
    }

    private static func buildChildEnvironment(
        sessionID: UUID,
        histFile: String? = nil
    ) -> [String] {
        var env = ProcessInfo.processInfo.environment
        for key in KittermConstants.ptyEnvDenylist {
            env.removeValue(forKey: key)
        }
        env["TERM"] = KittermConstants.termType
        env["COLORTERM"] = KittermConstants.colortermValue
        env["KITTERM_DAEMON_CHILD"] = "1"
        // What a Claude Code hook puts in a header so the daemon knows which
        // pane asked. Exported rather than discovered, because a hook config is
        // static and cannot look this up.
        env["KITTERM_SESSION_ID"] = sessionID.uuidString
        if env["CLICOLOR"] == nil {
            env["CLICOLOR"] = KittermConstants.clicolorDefault
        }
        if env["LSCOLORS"] == nil {
            env["LSCOLORS"] = KittermConstants.lscolorsDefault
        }
        // zsh and bash both honour HISTFILE; fish keeps its own db and ignores it.
        if let histFile {
            env["HISTFILE"] = histFile
        }
        return env.map { "\($0.key)=\($0.value)" }
    }

    /// Copy the shell's global history into a fresh per-pane file so up-arrow
    /// still shows prior commands. Only on first creation — a restored pane's
    /// file already holds its own accumulated history.
    static func seedHistoryFile(_ path: String, shell: String) {
        let fm = FileManager.default
        try? fm.createDirectory(
            at: URL(fileURLWithPath: path).deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        guard !fm.fileExists(atPath: path) else { return }

        let home = fm.homeDirectoryForCurrentUser
        let globalName = shell.hasSuffix("bash") ? ".bash_history" : ".zsh_history"
        let global = home.appendingPathComponent(globalName)
        if fm.fileExists(atPath: global.path) {
            try? fm.copyItem(at: global, to: URL(fileURLWithPath: path))
        } else {
            fm.createFile(atPath: path, contents: nil)
        }
    }
}

private func _WSTATUS(_ status: Int32) -> Int32 {
    status & 0x7f
}

private extension Data {
    init(buffer: ByteBuffer) {
        self = buffer.withUnsafeReadableBytes { raw in
            Data(raw)
        }
    }
}
