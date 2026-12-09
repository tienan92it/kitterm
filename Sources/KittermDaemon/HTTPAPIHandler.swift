import Foundation
import KittermProtocol
import NIOCore
import NIOHTTP1

final class HTTPAPIHandler: ChannelInboundHandler, RemovableChannelHandler, @unchecked Sendable {
    typealias InboundIn = HTTPServerRequestPart
    typealias OutboundOut = HTTPServerResponsePart

    private let registry: SessionRegistry
    private let staticRoot: URL?
    private let policy: AccessPolicy
    private let port: Int
    /// Whether the write route (`POST /api/sessions/<id>/input`) is enabled.
    /// Off unless the daemon was started with `--agent-control`.
    private let agentControl: Bool
    /// Tool calls waiting on a human. Shared across connections — the hook that
    /// registers one and the phone that answers it are different requests.
    private let approvals: ApprovalStore
    /// The shared spawn path, so `POST /api/sessions` creates sessions through
    /// exactly the steps a browser tab does.
    private let spawnService: SessionSpawnService
    /// The daemon-wide event feed behind `GET /api/events`. Handler call sites
    /// append status/approval/rename/note events here.
    private let eventLog: EventLog
    /// This connection arrived on the TLS listener, so auth cookies may carry
    /// `Secure`.
    private let connectionIsTLS: Bool
    /// Port of the TLS listener, when one is running — used to build the
    /// external URL that share links are made from.
    private let tlsPort: Int?
    /// The WebSocket upgrader, so that a session can still be opened on a
    /// connection that has already served an API request. See
    /// `restoreUpgradeHandler(context:)`.
    private let webSocketUpgrader: (any HTTPServerProtocolUpgrader)?
    /// The live-upgrade coordinator behind `POST /api/upgrade/takeover`; nil
    /// in a handler built without a server behind it, where the route
    /// answers 503.
    private let takeover: TakeoverController?
    /// Registered projects and the cwd resolution behind the `project` row
    /// field, `GET /api/projects`, and the `?project=` filters.
    private let projects: ProjectStore
    /// Web Push subscriptions behind `POST` and `DELETE
    /// /api/push/subscriptions`; nil in a handler built without one, where
    /// the routes answer 503 like `takeover`.
    private let pushSubscriptions: PushSubscriptionStore?
    /// Told when a session's state may have changed, from the three places
    /// on this handler where the evidence does; nil where no phone can be
    /// reached (a handler built without a server).
    private let pushNotifier: PushNotifier?
    /// The pair behind `GET /api/push/vapid`, whose public half a page
    /// subscribes with; nil in a handler built without one, where the
    /// route answers 503.
    private let vapidKeys: VAPIDKeys?
    /// The daily cost and token rollup behind `GET /api/usage/daily`; nil
    /// in a handler built without one, where the route answers 503.
    private let usageRollup: UsageRollup?
    /// The repositories' own history behind `GET /api/yield`; nil in a
    /// handler built without one, where the route answers 503.
    private let repositoryYields: RepositoryYields?
    /// The `origin` remote per project root, for `pullRequestBase` on
    /// `GET /api/projects`; nil in a handler built without one, where no
    /// project carries the field.
    private let remoteOrigins: RemoteOrigins?
    /// Each GitHub repository's pull requests behind
    /// `GET /api/projects/<id>/pulls`; nil in a handler built without one,
    /// where the route answers 503.
    private let pullRequestStatus: PullRequestStatus?
    /// Reads a repository at once after a crew's `PROGRESS` or `DONE` note
    /// (`POST /api/sessions/<id>/events`); nil in a handler built without
    /// one.
    private let pullNudger: PullNudger?
    /// Each registered project's knowledge package on its merged base
    /// branch, behind the two knowledge routes; nil in a handler built
    /// without one, where both routes read the working tree.
    private let knowledgeBase: KnowledgeBase?
    /// The newest quota reading behind `POST` and `GET /api/usage/limits`;
    /// nil in a handler built without one, where the routes answer 503.
    private let usageLimits: UsageLimitsStore?
    /// The user's listening servers behind `GET /api/servers`; nil in a
    /// handler built without one, where the route answers 503.
    private let listeningServers: ListeningServers?
    /// The git reads of the `/edit` page's git tab behind `GET /api/git/status`
    /// and `GET /api/git/diff`; nil in a handler built without one, where
    /// both routes answer 503.
    private let gitRead: GitRead?
    /// The git writes of the git tab behind `POST /api/git/{stage,unstage,
    /// commit,push,branch}` (round 6); nil in a handler built without one.
    private let gitWrite: GitWrite?
    /// The model per live session's transcript, for the `agentModel` field
    /// of a session row; nil in a handler built without one, where the row
    /// carries no model. One cache per daemon, shared by every connection.
    private let transcriptModels: TranscriptModelCache?
    /// The live estimate per running session's transcript, for the cost
    /// routes' `estimate` when the transcript has no bill yet; nil in a
    /// handler built without one, where the routes answer the bill alone.
    /// One cache per daemon, shared by every connection.
    private let transcriptEstimates: TranscriptEstimateCache?
    private var pendingHead: HTTPRequestHead?
    /// Accumulated request body, capped at `maxInputBytes`; only the input
    /// route reads it. `bodyOverflow` trips once the cap is exceeded so a large
    /// upload can't grow this unbounded — the route then answers 413.
    private var pendingBody: [UInt8] = []
    private var bodyOverflow = false
    /// How much body this request may carry. Input is a command line; a drop is
    /// a file, so the cap is set per route once the head names one.
    private var bodyLimit = KittermConstants.maxInputBytes

    init(
        registry: SessionRegistry,
        policy: AccessPolicy = .loopbackOnly,
        port: Int = KittermConstants.defaultPort,
        agentControl: Bool = false,
        approvals: ApprovalStore = ApprovalStore(),
        spawnService: SessionSpawnService? = nil,
        eventLog: EventLog = EventLog(),
        connectionIsTLS: Bool = false,
        tlsPort: Int? = nil,
        staticRoot: URL? = StaticFileServer.cachedRoot,
        webSocketUpgrader: (any HTTPServerProtocolUpgrader)? = nil,
        takeover: TakeoverController? = nil,
        projects: ProjectStore = .shared,
        pushSubscriptions: PushSubscriptionStore? = nil,
        pushNotifier: PushNotifier? = nil,
        vapidKeys: VAPIDKeys? = nil,
        usageRollup: UsageRollup? = nil,
        repositoryYields: RepositoryYields? = nil,
        remoteOrigins: RemoteOrigins? = nil,
        pullRequestStatus: PullRequestStatus? = nil,
        pullNudger: PullNudger? = nil,
        knowledgeBase: KnowledgeBase? = nil,
        usageLimits: UsageLimitsStore? = nil,
        listeningServers: ListeningServers? = nil,
        gitRead: GitRead? = nil,
        gitWrite: GitWrite? = nil,
        transcriptModels: TranscriptModelCache? = nil,
        transcriptEstimates: TranscriptEstimateCache? = nil
    ) {
        self.registry = registry
        self.projects = projects
        self.policy = policy
        self.port = port
        self.agentControl = agentControl
        self.approvals = approvals
        self.spawnService = spawnService ?? SessionSpawnService(registry: registry)
        self.eventLog = eventLog
        self.connectionIsTLS = connectionIsTLS
        self.tlsPort = tlsPort
        self.staticRoot = staticRoot
        self.webSocketUpgrader = webSocketUpgrader
        self.takeover = takeover
        self.pushSubscriptions = pushSubscriptions
        self.pushNotifier = pushNotifier
        self.vapidKeys = vapidKeys
        self.usageRollup = usageRollup
        self.repositoryYields = repositoryYields
        self.remoteOrigins = remoteOrigins
        self.pullRequestStatus = pullRequestStatus
        self.pullNudger = pullNudger
        self.knowledgeBase = knowledgeBase
        self.usageLimits = usageLimits
        self.listeningServers = listeningServers
        self.gitRead = gitRead
        self.gitWrite = gitWrite
        self.transcriptModels = transcriptModels
        self.transcriptEstimates = transcriptEstimates
    }

    /// Put a fresh upgrade handler back in front of us so the *next* request on
    /// this connection can still open a session.
    ///
    /// `HTTPServerUpgradeHandler` is one-shot: the first non-upgrade request
    /// removes it for good. Browsers never notice, since a WebSocket gets its
    /// own socket — but a client pooling one connection for both the REST API
    /// and `/ws` (Node's `fetch` and `WebSocket` share a pool) then 404s on
    /// every session after the first. The handshake still runs through NIO's
    /// own code; this only decides when an upgrader is present.
    ///
    /// Best-effort: if the pipeline is not the shape
    /// `configureHTTPServerPipeline` builds, leave it alone. The cost of doing
    /// nothing is the 404 we had before.
    private func restoreUpgradeHandler(context: ChannelHandlerContext) {
        guard let upgrader = webSocketUpgrader else { return }
        let sync = context.pipeline.syncOperations
        // Nothing has displaced it yet.
        guard (try? sync.handler(type: HTTPServerUpgradeHandler.self)) == nil else { return }
        guard let encoder = try? sync.handler(type: HTTPResponseEncoder.self),
              let decoder = try? sync.handler(type: ByteToMessageHandler<HTTPRequestDecoder>.self)
        else { return }
        // Every HTTP handler but the encoder must come out before frames flow,
        // or it will parse WebSocket bytes as HTTP. Same set
        // `configureHTTPServerPipeline` hands the upgrader.
        let optionalHandlers: [RemovableChannelHandler?] = [
            try? sync.handler(type: HTTPServerPipelineHandler.self),
            try? sync.handler(type: NIOHTTPResponseHeadersValidator.self),
            try? sync.handler(type: HTTPServerProtocolErrorHandler.self),
        ]
        let extraHTTPHandlers: [RemovableChannelHandler] = [decoder] + optionalHandlers.compactMap { $0 }
        let fresh = HTTPServerUpgradeHandler(
            upgraders: [upgrader],
            httpEncoder: encoder,
            extraHTTPHandlers: extraHTTPHandlers,
            upgradeCompletionHandler: { [weak self] upgradeContext in
                guard let self else { return }
                _ = upgradeContext.pipeline.removeHandler(self)
            }
        )
        try? sync.addHandler(fresh, position: .before(self))
    }

    /// `POST /api/sessions/<uuid>/files` — the one route whose body is a file.
    private static func isDropUpload(_ head: HTTPRequestHead) -> Bool {
        guard head.method == .POST else { return false }
        let path = head.uri.split(separator: "?", maxSplits: 1).first.map(String.init) ?? head.uri
        return path.hasPrefix("/api/sessions/") && path.hasSuffix("/files")
    }

    /// `PUT /api/files/content` — the body is the new bytes of a file, so
    /// the cap is the read cap (`FileEdit.maxBytes`), not a command line's.
    private static func isEditorSave(_ head: HTTPRequestHead) -> Bool {
        guard head.method == .PUT else { return false }
        let path = head.uri.split(separator: "?", maxSplits: 1).first.map(String.init) ?? head.uri
        return path == "/api/files/content"
    }

    /// How much body a request may carry, by the route its head names.
    private static func bodyLimit(for head: HTTPRequestHead) -> Int {
        if isDropUpload(head) { return KittermConstants.maxDropBytes }
        if isEditorSave(head) { return FileEdit.maxBytes }
        return KittermConstants.maxInputBytes
    }

    /// Whether an auth cookie set on this request may carry `Secure`.
    ///
    /// True on the TLS listener. Also true when a trusted proxy reports it
    /// terminated TLS: `X-Forwarded-Proto` is honoured *only* for this, only
    /// from a loopback peer, and only when public hosts are configured — the
    /// worst a forged header can do is make a cookie stricter, and it never
    /// touches an access decision.
    private func cookiesMayBeSecure(head: HTTPRequestHead, context: ChannelHandlerContext) -> Bool {
        if connectionIsTLS { return true }
        guard !policy.trustedHosts.isEmpty,
              AccessPolicy.isLoopback(context.channel.remoteAddress),
              let proto = head.headers["x-forwarded-proto"].first
        else {
            return false
        }
        return proto.split(separator: ",").first?
            .trimmingCharacters(in: .whitespaces)
            .lowercased() == "https"
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        switch unwrapInboundIn(data) {
        case .head(let head):
            pendingHead = head
            pendingBody.removeAll(keepingCapacity: true)
            bodyOverflow = false
            bodyLimit = Self.bodyLimit(for: head)
        case .body(let buffer):
            guard !bodyOverflow else { break }
            if pendingBody.count + buffer.readableBytes > bodyLimit {
                bodyOverflow = true
                pendingBody.removeAll(keepingCapacity: false)
                break
            }
            pendingBody.append(contentsOf: buffer.readableBytesView)
        case .end:
            guard let head = pendingHead else { return }
            pendingHead = nil
            let body = Data(pendingBody)
            let overflow = bodyOverflow
            pendingBody.removeAll(keepingCapacity: true)
            bodyOverflow = false
            // Before serving, so a client pipelining `/ws` behind this request
            // finds an upgrader waiting.
            restoreUpgradeHandler(context: context)
            handle(head: head, body: body, bodyOverflow: overflow, context: context)
        }
    }

    private func handle(
        head: HTTPRequestHead,
        body: Data,
        bodyOverflow: Bool,
        context: ChannelHandlerContext
    ) {
        let grade: TokenGrade
        var authCookie: String?
        switch policy.decide(
            remote: context.channel.remoteAddress,
            headers: head.headers,
            uri: head.uri
        ) {
        case .allow(let allowed):
            grade = allowed
        case .allowSettingCookie(let allowed, let cookie):
            grade = allowed
            authCookie = cookie
        case .reject(let reason):
            // A browser navigation gets a page it can act on; everything else
            // keeps the JSON contract. An installed app has no address bar, so
            // a JSON body is a dead end there — this form is the only way back
            // in once its cookie has lapsed or was never set.
            if Self.wantsHTML(head.headers) {
                writeHTML(
                    status: .forbidden,
                    body: Self.tokenPromptPage(reason: reason),
                    context: context,
                    version: head.version
                )
            } else {
                writeJSON(
                    status: .forbidden,
                    body: #"{"ok":false,"error":"\#(reason)"}"#,
                    context: context,
                    version: head.version,
                    keepAlive: false
                )
            }
            return
        }

        let path = uriPath(head.uri)

        switch (head.method, path) {
        case (.GET, "/api/health"):
            let promise = context.eventLoop.makePromise(of: Int.self)
            promise.completeWithTask {
                await self.registry.count
            }
            promise.futureResult.whenComplete { result in
                let sessions: Int
                switch result {
                case .success(let count):
                    sessions = count
                case .failure:
                    sessions = -1
                }
                let body = #"{"ok":true,"sessions":\#(sessions)}"#
                self.writeJSON(
                    status: .ok,
                    body: body,
                    context: context,
                    version: head.version,
                    keepAlive: head.isKeepAlive
                )
            }
        case (.GET, "/api/version"):
            // `running` is this process; `installed` is what a restart would
            // pick up. They differ after `kitterm upgrade`, which stages a new
            // build without stopping the daemon so live panes survive.
            let running = BuildVersion.running
            let installed = BuildVersion.onDisk()
            let payload: [String: Any] = [
                "ok": true,
                "running": running,
                "installed": installed,
                "updatePending": installed != running,
            ]
            let body: String
            if let data = try? JSONSerialization.data(withJSONObject: payload),
               let text = String(data: data, encoding: .utf8) {
                body = text
            } else {
                body = #"{"ok":false,"error":"encoding failed"}"#
            }
            writeJSON(
                status: .ok,
                body: body,
                context: context,
                version: head.version,
                keepAlive: head.isKeepAlive
            )
        case (.POST, "/api/upgrade/takeover"):
            serveTakeover(grade: grade, head: head, context: context)
        case (.GET, "/api/lan"):
            // Share-link support: the LAN base URL, plus the token pair — but
            // only for a caller the policy graded full. The grade, never the
            // peer address: a watch token through a `--trusted-host` proxy
            // connects from loopback, and a peer check handed it the control
            // token, which spawns a shell (`docs/goals/proxy-is-a-boundary`,
            // round 2). A watch caller gets the URL and `enabled` alone, the
            // shape the page already handles as a link with no token.
            let body: String
            var tokenField = ""
            if grade == .full, let token = policy.token {
                tokenField += #","token":"\#(token)""#
            }
            if grade == .full, let watch = policy.watchToken {
                tokenField += #","watchToken":"\#(watch)""#
            }
            // Where another device should reach this daemon, in preference
            // order: the public name over TLS (a cert never matches a bare
            // IP), then a public name behind a proxy, then the plaintext LAN
            // IP. The share and watch buttons build their links from this, so
            // getting it right here is what keeps them correct everywhere.
            if let external = externalBase() {
                body = #"{"ok":true,"enabled":true,"url":"\#(external)"\#(tokenField)}"#
            } else if policy.lanEnabled, let ip = NetworkInterfaces.primaryLANIPv4() {
                body = #"{"ok":true,"enabled":true,"url":"http://\#(ip):\#(port)"\#(tokenField)}"#
            } else {
                body = #"{"ok":true,"enabled":false}"#
            }
            writeJSON(
                status: .ok,
                body: body,
                context: context,
                version: head.version,
                keepAlive: head.isKeepAlive
            )
        case (.GET, "/api/sessions"):
            serveSessions(head: head, context: context)
        case (.GET, "/api/projects"):
            serveProjects(head: head, context: context)
        case (.POST, "/api/sessions"):
            serveSpawn(
                body: body,
                bodyOverflow: bodyOverflow,
                grade: grade,
                head: head,
                context: context
            )
        case (.GET, "/api/profiles"):
            // Full grade only. Profiles are connect commands (ssh hosts,
            // docker invocations) a watch client could never run anyway —
            // serving them would leak infrastructure for no benefit, and the
            // 403 is what tells the fleet page to hide the launcher.
            guard grade == .full else {
                writeJSON(
                    status: .forbidden,
                    body: #"{"ok":false,"error":"watch-only token"}"#,
                    context: context, version: head.version, keepAlive: false
                )
                return
            }
            serveProfiles(head: head, context: context)
        case (.POST, _) where path.hasPrefix("/api/sessions/") && path.hasSuffix("/archive"):
            serveArchive(path: path, grade: grade, head: head, context: context)
        case (.GET, "/api/archives"):
            serveArchiveList(head: head, context: context)
        case (.GET, _) where path.hasPrefix("/api/archives/") && path.hasSuffix("/output"):
            serveArchiveOutput(path: path, head: head, context: context)
        case (.GET, "/api/usage/daily"):
            serveUsageDaily(grade: grade, head: head, context: context)
        case (.GET, "/api/yield"):
            serveYield(grade: grade, head: head, context: context)
        case (.GET, "/api/yield/daily"):
            serveYieldDaily(grade: grade, head: head, context: context)
        case (.GET, "/api/usage/limits"):
            serveUsageLimits(grade: grade, head: head, context: context)
        case (.GET, "/api/servers"):
            serveServers(grade: grade, head: head, context: context)
        case (.POST, "/api/usage/limits"):
            serveUsageLimitsPost(body: body, bodyOverflow: bodyOverflow, grade: grade, head: head, context: context)
        case (.GET, _) where path.hasPrefix("/api/archives/") && path.hasSuffix("/cost"):
            serveArchiveCost(path: path, grade: grade, head: head, context: context)
        case (.GET, _) where path.hasPrefix("/api/archives/"):
            serveArchiveDetail(path: path, head: head, context: context)
        case (.DELETE, _) where path.hasPrefix("/api/archives/"):
            serveArchiveDelete(path: path, grade: grade, head: head, context: context)
        case (.GET, _) where path.hasPrefix("/api/sessions/") && path.hasSuffix("/marks"):
            serveMarks(path: path, head: head, context: context)
        case (.GET, _) where path.hasPrefix("/api/sessions/") && path.hasSuffix("/commands"):
            serveCommands(path: path, head: head, context: context)
        case (.GET, _)
            where path.hasPrefix("/api/sessions/") && path.contains("/commands/")
                && path.hasSuffix("/wait"):
            serveCommandWait(path: path, head: head, context: context)
        case (.GET, _)
            where path.hasPrefix("/api/sessions/") && path.contains("/commands/")
                && path.hasSuffix("/output"):
            serveCommandOutput(path: path, head: head, context: context)
        case (.GET, _) where path.hasPrefix("/api/sessions/") && path.hasSuffix("/output"):
            // After the command-output case, so this is the session-wide
            // tail: `/api/sessions/<id>/output`.
            serveOutputTail(path: path, head: head, context: context)
        case (.GET, _) where path.hasPrefix("/api/sessions/") && path.hasSuffix("/cost"):
            serveSessionCost(path: path, grade: grade, head: head, context: context)
        case (.GET, _) where path.hasPrefix("/api/sessions/"):
            // After every suffixed sessions route, so this only catches the
            // bare `/api/sessions/<id>` — one session's listing row.
            serveSessionDetail(path: path, head: head, context: context)
        case (.DELETE, _) where path.hasPrefix("/api/sessions/"):
            serveDelete(path: path, grade: grade, head: head, context: context)
        case (.PATCH, _) where path.hasPrefix("/api/sessions/"):
            serveSessionPatch(
                path: path,
                body: body,
                bodyOverflow: bodyOverflow,
                grade: grade,
                head: head,
                context: context
            )
        case (.POST, _) where path.hasPrefix("/api/sessions/") && path.hasSuffix("/input"):
            serveInput(
                path: path,
                body: body,
                bodyOverflow: bodyOverflow,
                grade: grade,
                head: head,
                context: context
            )
        case (.POST, _) where path.hasPrefix("/api/sessions/") && path.hasSuffix("/files"):
            serveDrop(
                path: path,
                body: body,
                bodyOverflow: bodyOverflow,
                grade: grade,
                head: head,
                context: context
            )
        case (.GET, "/api/events"):
            serveEvents(head: head, context: context)
        case (.POST, _) where path.hasPrefix("/api/sessions/") && path.hasSuffix("/events"):
            serveNote(
                path: path,
                body: body,
                bodyOverflow: bodyOverflow,
                grade: grade,
                head: head,
                context: context
            )
        case (.POST, "/api/hooks"):
            serveHook(
                body: body,
                bodyOverflow: bodyOverflow,
                grade: grade,
                head: head,
                context: context
            )
        case (.GET, "/api/approvals"):
            serveApprovals(head: head, context: context)
        case (.POST, _) where path.hasPrefix("/api/approvals/"):
            serveApprovalDecision(
                path: path,
                body: body,
                grade: grade,
                head: head,
                context: context
            )
        case (.POST, "/api/push/subscriptions"), (.DELETE, "/api/push/subscriptions"):
            servePushSubscription(
                method: head.method,
                body: body,
                bodyOverflow: bodyOverflow,
                grade: grade,
                head: head,
                context: context
            )
        case (.GET, "/api/push/vapid"):
            servePushKey(grade: grade, head: head, context: context)
        case (.GET, "/api/files"):
            serveFileListing(grade: grade, head: head, context: context)
        case (.GET, "/api/files/stat"):
            serveFileStat(grade: grade, head: head, context: context)
        case (.GET, "/api/files/content"):
            serveFileContent(grade: grade, head: head, context: context)
        case (.GET, "/api/files/project"):
            serveFileProject(grade: grade, head: head, context: context)
        case (.GET, "/api/files/index"):
            serveFilesIndex(grade: grade, head: head, context: context)
        case (.GET, "/api/git/status"):
            serveGitStatus(grade: grade, head: head, context: context)
        case (.GET, "/api/git/diff"):
            serveGitDiff(grade: grade, head: head, context: context)
        case (.POST, "/api/git/stage"):
            serveGitWrite(kind: .stage, body: body, bodyOverflow: bodyOverflow, grade: grade, head: head, context: context)
        case (.POST, "/api/git/unstage"):
            serveGitWrite(kind: .unstage, body: body, bodyOverflow: bodyOverflow, grade: grade, head: head, context: context)
        case (.POST, "/api/git/commit"):
            serveGitWrite(kind: .commit, body: body, bodyOverflow: bodyOverflow, grade: grade, head: head, context: context)
        case (.POST, "/api/git/push"):
            serveGitWrite(kind: .push, body: body, bodyOverflow: bodyOverflow, grade: grade, head: head, context: context)
        case (.POST, "/api/git/branch"):
            serveGitWrite(kind: .branch, body: body, bodyOverflow: bodyOverflow, grade: grade, head: head, context: context)
        case (.PUT, "/api/files/content"):
            serveFileSave(
                body: body,
                bodyOverflow: bodyOverflow,
                grade: grade,
                head: head,
                context: context
            )
        case (.GET, _) where Self.pullsProjectID(path: path) != nil:
            servePulls(id: Self.pullsProjectID(path: path) ?? "", grade: grade, head: head, context: context)
        case (.GET, _) where path.hasPrefix("/api/projects/"):
            serveKnowledge(path: path, head: head, context: context)
        case (.GET, _) where path.hasPrefix("/api/"):
            writeJSON(
                status: .notFound,
                body: #"{"ok":false,"error":"not found"}"#,
                context: context,
                version: head.version,
                keepAlive: false
            )
        case (.GET, "/sessions"):
            // The fleet view is a distinct page; `/` stays "open a tab, get a
            // shell". Extensionless URL, static file behind it.
            serveStatic(path: "/sessions.html", head: head, context: context, authCookie: authCookie,
                        secureCookie: cookiesMayBeSecure(head: head, context: context))
        case (.GET, "/md"):
            // The Markdown page, the same way: `?path=` or `?project=&path=`
            // name the file, and the page reads it through the API.
            serveStatic(path: "/md.html", head: head, context: context, authCookie: authCookie,
                        secureCookie: cookiesMayBeSecure(head: head, context: context))
        case (.GET, "/edit"):
            // The editor page (`code-editor` round 4): `?path=` and `?session=`
            // name the file, and the page reads and saves it through the API.
            serveStatic(path: "/edit.html", head: head, context: context, authCookie: authCookie,
                        secureCookie: cookiesMayBeSecure(head: head, context: context))
        case (.GET, _):
            serveStatic(path: path, head: head, context: context, authCookie: authCookie,
                        secureCookie: cookiesMayBeSecure(head: head, context: context))
        default:
            writeJSON(
                status: .notFound,
                body: #"{"ok":false,"error":"not found"}"#,
                context: context,
                version: head.version,
                keepAlive: false
            )
        }
    }

    /// `POST /api/upgrade/takeover` — replace this daemon process with the
    /// binary on disk without dropping a session (`docs/live-upgrade.md`).
    ///
    /// Loopback and full grade: the caller is the machine's own user with
    /// control, and nobody else may exec code in this process. The binary is
    /// run once (`--help`) before anything is touched, the answer goes out
    /// first so a caller inside a pane reads it, and only then do the
    /// listeners close and the handoff begin.
    private func serveTakeover(
        grade: TokenGrade,
        head: HTTPRequestHead,
        context: ChannelHandlerContext
    ) {
        guard AccessPolicy.isLoopback(context.channel.remoteAddress) else {
            writeJSON(
                status: .forbidden,
                body: #"{"ok":false,"error":"takeover is loopback only"}"#,
                context: context, version: head.version, keepAlive: false
            )
            return
        }
        guard grade == .full else {
            writeJSON(
                status: .forbidden,
                body: #"{"ok":false,"error":"watch-only token"}"#,
                context: context, version: head.version, keepAlive: false
            )
            return
        }
        guard let takeover else {
            writeJSON(
                status: .serviceUnavailable,
                body: #"{"ok":false,"error":"takeover is not available in this daemon"}"#,
                context: context, version: head.version, keepAlive: false
            )
            return
        }
        takeover.admit(on: context.eventLoop).whenSuccess { [weak self] admission in
            guard let self else { return }
            switch admission {
            case .inProgress:
                self.writeJSON(
                    status: .conflict,
                    body: #"{"ok":false,"error":"a takeover is already in progress"}"#,
                    context: context, version: head.version, keepAlive: false
                )
            case .invalidBinary(let reason):
                let payload: [String: Any] = ["ok": false, "error": "staged binary failed to run: \(reason)"]
                self.writeJSON(
                    status: .unprocessableEntity,
                    body: Self.encode(payload),
                    context: context, version: head.version, keepAlive: false
                )
            case .accepted(let request):
                let payload: [String: Any] = [
                    "ok": true,
                    "pid": Int(getpid()),
                    "executable": request.executable,
                    "running": BuildVersion.running,
                    "installed": BuildVersion.onDisk(),
                ]
                // The response must be on the wire before the listeners go:
                // the caller may be typing in a pane this daemon serves.
                self.writeJSON(
                    status: .ok,
                    body: Self.encode(payload),
                    context: context, version: head.version, keepAlive: false
                ) {
                    takeover.begin(request)
                }
            }
        }
    }

    private static func encode(_ payload: [String: Any]) -> String {
        if let data = try? JSONSerialization.data(withJSONObject: payload),
           let text = String(data: data, encoding: .utf8) {
            return text
        }
        return #"{"ok":false,"error":"encoding failed"}"#
    }

    /// The base URL other devices should use, when a public name is
    /// configured. Prefers TLS; nil when only the plaintext LAN path exists
    /// (the caller then falls back to the IP).
    private func externalBase() -> String? {
        guard let host = policy.trustedHosts.sorted().first else { return nil }
        if let tls = tlsPort {
            return tls == 443 ? "https://\(host)" : "https://\(host):\(tls)"
        }
        if policy.lanEnabled {
            // Bound externally with no certificate: the name resolves straight
            // to this daemon, so the honest link is plain HTTP on our own
            // port. Claiming https here would hand out links that cannot
            // connect.
            return port == 80 ? "http://\(host)" : "http://\(host):\(port)"
        }
        // Loopback-bound but answering to a public name: something fronts us,
        // and it owns the scheme and port. The bare name is all we can say.
        return "https://\(host)"
    }

    /// `GET /api/sessions` — every live session with its mark-derived state.
    /// The supervision surface: which shells are running, idle, or waiting,
    /// and what each last ran. Read-only.
    private func serveSessions(head: HTTPRequestHead, context: ChannelHandlerContext) {
        // `?label=run:abc` narrows the listing to one graph run — the same
        // syntax sessions are created with, so a caller filters with the string
        // it already has.
        let filter = DaemonServer.queryValue("label", fromRequestURI: head.uri)
        // An empty list would be indistinguishable from "no sessions matched".
        if let filter, !SessionLabels.isValidFilter(filter) {
            writeJSON(
                status: .badRequest,
                body: #"{"ok":false,"error":"label filter must be key:value"}"#,
                context: context, version: head.version, keepAlive: false
            )
            return
        }
        guard let projectFilter = projectFilter(head: head, context: context) else { return }
        let promise = context.eventLoop.makePromise(of: ([SessionRegistry.SessionSummary], [UUID: String]).self)
        promise.completeWithTask {
            var summaries = await self.registry.summaries()
            if let filter {
                summaries = summaries.filter { SessionLabels($0.labels).matches(filter: filter) }
            }
            if let projectFilter {
                summaries = summaries.filter { $0.project?.id == projectFilter }
            }
            return (summaries, await self.modelsOfTranscripts(summaries))
        }
        promise.futureResult.whenComplete { result in
            let (summaries, models) = (try? result.get()) ?? ([], [:])
            // The approval store is loop-confined; this whenComplete runs on the loop.
            let approvalSessions = Set(self.approvals.snapshot().compactMap(\.sessionID))
            let items: [[String: Any]] = summaries.map { summary in
                Self.sessionItem(
                    summary, pendingApproval: approvalSessions.contains(summary.id), model: models[summary.id]
                )
            }
            let body: String
            if let data = try? JSONSerialization.data(withJSONObject: ["ok": true, "sessions": items]),
               let text = String(data: data, encoding: .utf8) {
                body = text
            } else {
                body = #"{"ok":false,"error":"encoding failed"}"#
            }
            self.writeJSON(
                status: .ok,
                body: body,
                context: context,
                version: head.version,
                keepAlive: head.isKeepAlive
            )
        }
    }

    /// The `?project=<id>` filter of a list route: `.some(nil)` for no
    /// filter, `.some(id)` for a valid one, and nil after answering 400 for
    /// a malformed one. An unknown id is the caller's to get an empty list
    /// for, like `?label=`.
    private func projectFilter(head: HTTPRequestHead, context: ChannelHandlerContext) -> String?? {
        let filter = DaemonServer.queryValue("project", fromRequestURI: head.uri)
        if let filter, !ProjectStore.isValidID(filter) {
            badRequest("project filter must be a project id", head: head, context: context)
            return nil
        }
        return .some(filter)
    }

    /// The model per session id for every summary that has a transcript,
    /// read on `TranscriptBill.queue`: off the event loop and off the
    /// registry actor, the way the cost route reads the bill. Empty in a
    /// handler built without a cache.
    private func modelsOfTranscripts(_ summaries: [SessionRegistry.SessionSummary]) async -> [UUID: String] {
        guard let cache = transcriptModels else { return [:] }
        let joins = summaries.compactMap { summary in
            summary.agentJoin.map { (key: summary.id, path: $0.transcriptPath) }
        }
        guard !joins.isEmpty else { return [:] }
        return await withCheckedContinuation { continuation in
            TranscriptBill.queue.async { continuation.resume(returning: cache.models(for: joins)) }
        }
    }

    /// One session's listing row. Shared by the list and the single-session
    /// route so the two can never drift apart. `pendingApproval` (whether a
    /// tool call is blocked on a human) is joined here, beside the session's
    /// own hook report, so a foreman reads one typed status per row instead of
    /// correlating three endpoints itself. `model` is the id the session's
    /// transcript last answered with (`TranscriptModelCache`), or nil.
    private static func sessionItem(
        _ summary: SessionRegistry.SessionSummary,
        pendingApproval: Bool,
        model: String? = nil
    ) -> [String: Any] {
        let agent = summary.agentStatus
        let derived = DerivedSessionState.derive(from: summary.marks)
        let merged = MergedSessionState.merge(
            derived: derived,
            agent: agent,
            pendingApproval: pendingApproval,
            exited: summary.exited
        )
        var item: [String: Any] = [
            "id": summary.id.uuidString,
            "shell": summary.shell,
            "cwd": summary.cwd,
            "pid": summary.pid,
            "attached": summary.attached,
            "observers": summary.observerCount,
            // The mark-only state stays, so anything reading `running|idle|
            // unknown` keeps working; `mergedState` is the richer view.
            "state": derived.state.rawValue,
            "mergedState": merged.rawValue,
            "marks": summary.marks.count,
            "cols": Int(summary.cols),
            "rows": Int(summary.rows),
            // A program made this session: labels or `POST /api/sessions`.
            // The fleet view groups crews under their project by it.
            "orchestrated": summary.orchestrated,
        ]
        // The project the cwd resolved to, or the one a `project:` label
        // named; the registry made both. Absent outside every project.
        if let project = summary.project { item["project"] = project.rowJSON }
        if let command = derived.lastCommand { item["lastCommand"] = command }
        if let exit = derived.lastExit { item["lastExit"] = exit }
        if let profile = summary.profile { item["profile"] = profile }
        // The program that took the terminal from the shell, by name. A
        // foreman tells a crew session at its `claude` prompt from one whose
        // agent has quit back to the shell; the fleet row shows it as a chip.
        // Read from the kernel when the row is built, so it is never stale
        // and costs the output path nothing. Absent when the shell itself is
        // reading, or when nothing holds the tty yet.
        if let program = summary.foregroundProgram { item["foregroundProgram"] = program }
        if let name = summary.name { item["name"] = name }
        if let note = summary.note { item["note"] = note }
        if !summary.labels.isEmpty { item["labels"] = summary.labels }
        if pendingApproval { item["pendingApproval"] = true }
        if let at = summary.lastOutputAt {
            item["lastOutputAt"] = Int(at.timeIntervalSince1970 * 1000)
        }
        if let agent {
            var status: [String: Any] = [
                "status": agent.report.rawValue,
                "at": Int(agent.at.timeIntervalSince1970 * 1000),
            ]
            if let message = agent.message { status["message"] = message }
            // The agent ended its turn with jobs of its own still running.
            // Only while this report is what `mergedState` was read from:
            // the merge gives `completed` from a hook report and from no
            // other evidence, so newer marks, a held approval and an exit
            // each remove the count.
            if merged == .completed, agent.endedWithOwnJob { status["ownJobs"] = agent.ownJobs }
            item["agent"] = status
        }
        // The Claude Code session that ran here, from its hooks: the id and
        // the transcript's path, as the hook gave them. A reader joins the
        // kitterm session to its bill by them; the daemon never opens the
        // file. Absent, both, on a session that never ran `claude`.
        if let join = summary.agentJoin {
            item["agentSessionId"] = join.sessionID
            item["agentTranscript"] = join.transcriptPath
        }
        // The model the transcript's last assistant line names, as the id
        // Claude Code wrote and as the name the page prints (`ModelName`).
        // Absent until the session has an assistant turn: never a guess.
        if let model {
            item["agentModel"] = model
            item["agentModelName"] = ModelName.name(for: model)
        }
        if summary.exited {
            // Kept only so its records can still be read.
            item["exited"] = true
            if let code = summary.exitCode { item["exitCode"] = Int(code) }
        }
        if let since = summary.heldSince {
            // The linger clock is holding a working session (ADR 0002); a
            // foreman decides whether that is still wanted.
            item["heldSince"] = Int(since.timeIntervalSince1970 * 1000)
        }
        return item
    }

    /// `GET /api/sessions/<uuid>` — one session's listing row. What the MCP
    /// bridge and a foreman's deep-read want without fetching the whole fleet.
    private func serveSessionDetail(
        path: String,
        head: HTTPRequestHead,
        context: ChannelHandlerContext
    ) {
        let components = path.split(separator: "/")
        // ["api", "sessions", "<uuid>"]
        guard components.count == 3, let id = UUID(uuidString: String(components[2])) else {
            notFound(context: context, version: head.version)
            return
        }
        let promise = context.eventLoop.makePromise(of: (SessionRegistry.SessionSummary, String?)?.self)
        promise.completeWithTask {
            guard let summary = await self.registry.summary(id) else { return nil }
            return (summary, await self.modelsOfTranscripts([summary])[summary.id])
        }
        promise.futureResult.whenComplete { result in
            guard case .success(.some((let summary, let model))) = result else {
                self.writeJSON(
                    status: .notFound,
                    body: #"{"ok":false,"error":"no such session"}"#,
                    context: context, version: head.version, keepAlive: false
                )
                return
            }
            let pendingApproval = self.approvals.snapshot().contains { $0.sessionID == summary.id }
            var payload = Self.sessionItem(summary, pendingApproval: pendingApproval, model: model)
            payload["ok"] = true
            let body: String
            if let data = try? JSONSerialization.data(withJSONObject: payload),
               let text = String(data: data, encoding: .utf8) {
                body = text
            } else {
                body = #"{"ok":false,"error":"encoding failed"}"#
            }
            self.writeJSON(
                status: .ok,
                body: body,
                context: context, version: head.version, keepAlive: head.isKeepAlive
            )
        }
    }

    /// `GET /api/sessions/<uuid>/cost` — the bill in the session's Claude
    /// Code transcript: what its last `cost-state` line says, read by
    /// `TranscriptBill` from the path the hooks recorded (`agentTranscript`).
    ///
    /// Full grade only: dollars and tokens are the session's accounting, the
    /// class of thing a watch token exists to withhold. No `--agent-control`,
    /// because reading a bill drives nothing.
    ///
    /// 404 when there is no such session, when the session never ran
    /// `claude` (`no transcript`), and when the recorded path does not open
    /// (`transcript not found`, with the path and the reason). A transcript
    /// with no complete `cost-state` line at its end answers 200 with
    /// `hasBill: false` and a `reason`, because "no bill yet" is a true
    /// answer about a running session and not a failure of the request.
    ///
    /// The read opens a file that can be tens of megabytes and that another
    /// process is appending to, so it runs on `TranscriptBill.queue` and the
    /// response comes back through `NIOLoopBound`, the way the push
    /// subscription store's writes do. The loop pays for a registry lookup
    /// and an encode, and nothing else.
    private func serveSessionCost(
        path: String,
        grade: TokenGrade,
        head: HTTPRequestHead,
        context: ChannelHandlerContext
    ) {
        guard grade == .full else {
            writeJSON(
                status: .forbidden,
                body: #"{"ok":false,"error":"watch-only token"}"#,
                context: context, version: head.version, keepAlive: false
            )
            return
        }
        let components = path.split(separator: "/")
        // ["api", "sessions", "<uuid>", "cost"]
        guard components.count == 4, let id = UUID(uuidString: String(components[2])) else {
            notFound(context: context, version: head.version)
            return
        }
        let loop = context.eventLoop
        let bound = NIOLoopBound(context, eventLoop: loop)
        let lookup = loop.makePromise(of: SessionRegistry.SessionSummary?.self)
        lookup.completeWithTask {
            await self.registry.summary(id)
        }
        lookup.futureResult.whenComplete { result in
            guard case .success(.some(let summary)) = result else {
                self.writeJSON(
                    status: .notFound,
                    body: #"{"ok":false,"error":"no such session"}"#,
                    context: bound.value, version: head.version, keepAlive: false
                )
                return
            }
            guard let join = summary.agentJoin else {
                self.writeJSON(
                    status: .notFound,
                    body: #"{"ok":false,"error":"no transcript"}"#,
                    context: bound.value, version: head.version, keepAlive: false
                )
                return
            }
            self.readCost(of: join, preferEstimate: summary.foregroundProgram != nil, on: loop).whenSuccess { (status, body) in
                self.writeJSON(
                    status: status, body: body,
                    context: bound.value, version: head.version,
                    keepAlive: status == .ok && head.isKeepAlive
                )
            }
        }
    }

    /// The body of a cost route for `join`'s transcript: the bill when its
    /// last line is one, else the estimate of the turns after the last bill
    /// (`TranscriptEstimateCache`). Both reads run on `TranscriptBill.queue`,
    /// off the loop; the future completes with the status and the body.
    private func readCost(of join: AgentJoin, preferEstimate: Bool = false, on loop: EventLoop) -> EventLoopFuture<(HTTPResponseStatus, String)> {
        let transcript = join.transcriptPath
        let estimates = transcriptEstimates
        let read = loop.makePromise(of: (HTTPResponseStatus, String).self)
        TranscriptBill.queue.async {
            let outcome: TranscriptBill.Outcome
            if preferEstimate && (GeminiTranscript.isGeminiTranscript(path: transcript) || AgyTranscript.isAgyTranscript(path: transcript)) {
                outcome = .noBill(.noCostStateLine)
            } else {
                outcome = TranscriptBill.read(path: transcript)
            }
            var estimate: TranscriptEstimate.Outcome?
            if case .noBill = outcome, let estimates {
                estimate = estimates.estimate(forTranscriptAt: transcript)
            }
            read.succeed(Self.costBody(outcome, estimate: estimate, join: join))
        }
        return read.futureResult
    }

    /// `GET /api/archives/<uuid>/cost` — the bill of an archived session, the
    /// same shape as `GET /api/sessions/<uuid>/cost`, read through the join
    /// the archive keeps (`agentSessionId`, `agentTranscript`).
    ///
    /// This is the route a foreman reads at collect time: Claude Code writes
    /// the `cost-state` line when it exits, archiving the session is what
    /// ends it, and the live route answers 404 once the session is archived.
    /// So the order is archive, then read here.
    ///
    /// Full grade only, like the session route. 404 `no such archive` when
    /// there is no `archive.json`, 404 `no transcript` when the archive has
    /// no join, 404 `transcript not found` when the recorded path does not
    /// open. The archive file is read on the archive queue and the
    /// transcript on `TranscriptBill.queue`; the loop pays for an encode.
    private func serveArchiveCost(
        path: String,
        grade: TokenGrade,
        head: HTTPRequestHead,
        context: ChannelHandlerContext
    ) {
        guard grade == .full else {
            writeJSON(
                status: .forbidden,
                body: #"{"ok":false,"error":"watch-only token"}"#,
                context: context, version: head.version, keepAlive: false
            )
            return
        }
        let components = path.split(separator: "/")
        // ["api", "archives", "<uuid>", "cost"]
        guard components.count == 4, let id = UUID(uuidString: String(components[2])) else {
            notFound(context: context, version: head.version)
            return
        }
        let loop = context.eventLoop
        let bound = NIOLoopBound(context, eventLoop: loop)
        let lookup = loop.makePromise(of: (exists: Bool, join: AgentJoin?).self)
        SessionArchive.queue.async {
            lookup.succeed((SessionArchive.exists(id), SessionArchive.agentJoin(of: id)))
        }
        lookup.futureResult.whenSuccess { archive in
            guard archive.exists else {
                self.writeJSON(
                    status: .notFound,
                    body: #"{"ok":false,"error":"no such archive"}"#,
                    context: bound.value, version: head.version, keepAlive: false
                )
                return
            }
            guard let join = archive.join else {
                self.writeJSON(
                    status: .notFound,
                    body: #"{"ok":false,"error":"no transcript"}"#,
                    context: bound.value, version: head.version, keepAlive: false
                )
                return
            }
            self.readCost(of: join, preferEstimate: false, on: loop).whenSuccess { (status, body) in
                self.writeJSON(
                    status: status, body: body,
                    context: bound.value, version: head.version,
                    keepAlive: status == .ok && head.isKeepAlive
                )
            }
        }
    }

    /// `GET /api/usage/daily?from=YYYY-MM-DD&to=YYYY-MM-DD` — cost and
    /// tokens per day from the rollup the daemon keeps (`UsageRollup`), one
    /// entry per day in the range, zero-filled, with a per-project split
    /// inside each day and totals per project over the range. Both bounds
    /// are inclusive days in the rollup's own zone, which the answer names
    /// as `timeZone`; `to` defaults to today and `from` to 29 days before
    /// `to`; a range over `UsageRollup.maxRangeDays` is a 400.
    ///
    /// `costUSD` on a day is the dollars attributed to it; `apportionedUSD`
    /// is the part of that which came from a session spanning more than
    /// one day and was split by token share, so a page can say which
    /// numbers are a measurement and which are an apportionment.
    /// `unbilledSessions` had turns that day and no `cost-state` line yet,
    /// so their tokens are in and their dollars are not.
    ///
    /// Full grade only, like the cost routes: the accounting is what a
    /// watch token exists to withhold. The sum runs on `UsageRollup.queue`
    /// and comes back through `NIOLoopBound`; the loop pays for the encode.
    private func serveUsageDaily(grade: TokenGrade, head: HTTPRequestHead, context: ChannelHandlerContext) {
        guard grade == .full else {
            writeJSON(
                status: .forbidden,
                body: #"{"ok":false,"error":"watch-only token"}"#,
                context: context, version: head.version, keepAlive: false
            )
            return
        }
        guard let rollup = usageRollup else {
            writeJSON(
                status: .serviceUnavailable,
                body: #"{"ok":false,"error":"usage rollup unavailable"}"#,
                context: context, version: head.version, keepAlive: false
            )
            return
        }
        let today = DayKey(Date(), in: rollup.timeZone)
        let to: DayKey
        if let text = DaemonServer.queryValue("to", fromRequestURI: head.uri) {
            guard let parsed = DayKey(text) else {
                badRequest("to must be a day, YYYY-MM-DD", head: head, context: context)
                return
            }
            to = parsed
        } else {
            to = today
        }
        let from: DayKey
        if let text = DaemonServer.queryValue("from", fromRequestURI: head.uri) {
            guard let parsed = DayKey(text) else {
                badRequest("from must be a day, YYYY-MM-DD", head: head, context: context)
                return
            }
            from = parsed
        } else {
            from = to.advanced(by: -29)
        }
        guard from <= to else {
            badRequest("from must not be after to", head: head, context: context)
            return
        }
        guard to.number - from.number < UsageRollup.maxRangeDays else {
            badRequest("range must be at most \(UsageRollup.maxRangeDays) days", head: head, context: context)
            return
        }
        let loop = context.eventLoop
        let bound = NIOLoopBound(context, eventLoop: loop)
        let summed = loop.makePromise(of: String.self)
        UsageRollup.queue.async {
            summed.succeed(Self.usageDailyBody(rollup.daily(from: from, to: to)))
        }
        summed.futureResult.whenSuccess { body in
            self.writeJSON(
                status: .ok, body: body,
                context: bound.value, version: head.version, keepAlive: head.isKeepAlive
            )
        }
    }

    /// `GET /api/yield?from=YYYY-MM-DD&to=YYYY-MM-DD` — what every project's
    /// own history delivered over the range (`RepositoryYield`): one entry
    /// per project `GET /api/projects` lists, registered or discovered,
    /// with its merged pull requests, merged lines and releases, or the
    /// counts absent for a root that is not a checkout or has no remote;
    /// then the totals over the projects that had them. The bounds take
    /// the usage route's defaults and refusals. Full grade only, like the
    /// usage route it is read beside: what the spend bought is the spend's
    /// own information class. The request never waits for `git`: it
    /// answers what `RepositoryYields` keeps, with `pending`, `unread`,
    /// `readAt` and `ageSeconds`, and the body is built in a task, never
    /// on the loop.
    private func serveYield(grade: TokenGrade, head: HTTPRequestHead, context: ChannelHandlerContext) {
        guard grade == .full else {
            writeJSON(
                status: .forbidden,
                body: #"{"ok":false,"error":"watch-only token"}"#,
                context: context, version: head.version, keepAlive: false
            )
            return
        }
        guard let yields = repositoryYields else {
            writeJSON(
                status: .serviceUnavailable,
                body: #"{"ok":false,"error":"repository yield unavailable"}"#,
                context: context, version: head.version, keepAlive: false
            )
            return
        }
        guard let (from, to) = dayRange(head: head, context: context, zone: usageRollup?.timeZone ?? .current) else { return }
        let loop = context.eventLoop
        let bound = NIOLoopBound(context, eventLoop: loop)
        let projects = self.projects
        let promise = loop.makePromise(of: String.self)
        promise.completeWithTask {
            let summaries = await self.registry.summaries()
            let registered = projects.registered()
            var byID: [String: RepositoryYields.ProjectRef] = [:]
            for project in registered {
                byID[project.id] = .init(id: project.id, name: project.name, root: project.root, registered: true)
            }
            for project in summaries.compactMap(\.project) where byID[project.id] == nil {
                guard let root = project.root else { continue }
                byID[project.id] = .init(id: project.id, name: project.name, root: root, registered: project.registered)
            }
            let listed = byID.values.sorted { ($0.name.lowercased(), $0.id) < ($1.name.lowercased(), $1.id) }
            // Still in the task, off the loop: the cache read and the
            // encoding of the body, which no `git` read can hold.
            return Self.yieldBody(yields.report(projects: listed, from: from, to: to))
        }
        promise.futureResult.whenComplete { result in
            let body = (try? result.get()) ?? #"{"ok":false,"error":"could not read the repositories"}"#
            self.writeJSON(
                status: .ok, body: body,
                context: bound.value, version: head.version, keepAlive: head.isKeepAlive
            )
        }
    }

    static func yieldBody(_ report: RepositoryYields.Report) -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        guard let data = try? encoder.encode(report), let body = String(data: data, encoding: .utf8) else {
            return #"{"ok":false,"error":"encoding failed"}"#
        }
        return body
    }

    /// `GET /api/yield/daily?from=YYYY-MM-DD&to=YYYY-MM-DD` — the
    /// day-by-day counts the LIFETIME chart needs: for each day in the
    /// range, the merged pull requests, the merged lines added and the
    /// releases, per project and summed over the projects counted,
    /// zero-filled, by the same rules `RepositoryYield` already counts by
    /// (`RepositoryYield.readDaily`). A separate route from `GET
    /// /api/yield`, not a field on it, because the two callers want
    /// different ranges — the VALUE tiles poll the toggled 7d/30d/90d
    /// range while LIFETIME wants one wide range from the first spend day
    /// to today — and a caller who only wants totals should not pay for
    /// the extra `git log` the day-by-day bucketing costs; keeping it
    /// separate also leaves `/api/yield`'s `Report` shape and its tests
    /// untouched. Same bounds, defaults and refusals as `/api/yield`;
    /// full grade only. The request never waits for `git`, as on
    /// `/api/yield`: the reads run on `RepositoryYields.queue`, one `git
    /// log` per project per range, kept in a cache of their own so a
    /// caller of one route never pays for the other's read.
    private func serveYieldDaily(grade: TokenGrade, head: HTTPRequestHead, context: ChannelHandlerContext) {
        guard grade == .full else {
            writeJSON(
                status: .forbidden,
                body: #"{"ok":false,"error":"watch-only token"}"#,
                context: context, version: head.version, keepAlive: false
            )
            return
        }
        guard let yields = repositoryYields else {
            writeJSON(
                status: .serviceUnavailable,
                body: #"{"ok":false,"error":"repository yield unavailable"}"#,
                context: context, version: head.version, keepAlive: false
            )
            return
        }
        guard let (from, to) = dayRange(head: head, context: context, zone: usageRollup?.timeZone ?? .current) else { return }
        let loop = context.eventLoop
        let bound = NIOLoopBound(context, eventLoop: loop)
        let projects = self.projects
        let promise = loop.makePromise(of: String.self)
        promise.completeWithTask {
            let summaries = await self.registry.summaries()
            let registered = projects.registered()
            var byID: [String: RepositoryYields.ProjectRef] = [:]
            for project in registered {
                byID[project.id] = .init(id: project.id, name: project.name, root: project.root, registered: true)
            }
            for project in summaries.compactMap(\.project) where byID[project.id] == nil {
                guard let root = project.root else { continue }
                byID[project.id] = .init(id: project.id, name: project.name, root: root, registered: project.registered)
            }
            let listed = byID.values.sorted { ($0.name.lowercased(), $0.id) < ($1.name.lowercased(), $1.id) }
            // Still in the task, off the loop: the body of a wide range
            // is hundreds of kilobytes to encode.
            return Self.yieldDailyBody(yields.dailyReport(projects: listed, from: from, to: to))
        }
        promise.futureResult.whenComplete { result in
            let body = (try? result.get()) ?? #"{"ok":false,"error":"could not read the repositories"}"#
            self.writeJSON(
                status: .ok, body: body,
                context: bound.value, version: head.version, keepAlive: head.isKeepAlive
            )
        }
    }

    static func yieldDailyBody(_ report: RepositoryYields.DailyReport) -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        guard let data = try? encoder.encode(report), let body = String(data: data, encoding: .utf8) else {
            return #"{"ok":false,"error":"encoding failed"}"#
        }
        return body
    }

    /// The `from` and `to` days of a range query, with the usage route's
    /// defaults (`to` today, `from` 29 days before) and refusals; nil once
    /// a 400 has been written.
    private func dayRange(head: HTTPRequestHead, context: ChannelHandlerContext, zone: TimeZone) -> (DayKey, DayKey)? {
        let today = DayKey(Date(), in: zone)
        let to: DayKey
        if let text = DaemonServer.queryValue("to", fromRequestURI: head.uri) {
            guard let parsed = DayKey(text) else {
                badRequest("to must be a day, YYYY-MM-DD", head: head, context: context)
                return nil
            }
            to = parsed
        } else {
            to = today
        }
        let from: DayKey
        if let text = DaemonServer.queryValue("from", fromRequestURI: head.uri) {
            guard let parsed = DayKey(text) else {
                badRequest("from must be a day, YYYY-MM-DD", head: head, context: context)
                return nil
            }
            from = parsed
        } else {
            from = to.advanced(by: -29)
        }
        guard from <= to else {
            badRequest("from must not be after to", head: head, context: context)
            return nil
        }
        guard to.number - from.number < UsageRollup.maxRangeDays else {
            badRequest("range must be at most \(UsageRollup.maxRangeDays) days", head: head, context: context)
            return nil
        }
        return (from, to)
    }

    /// `POST /api/usage/limits` — take the `rate_limits` object a Claude
    /// Code statusline render was given (`UsageLimits`), and merge it over
    /// what is held: each window it carries replaces that key at the post's
    /// time, and a window it does not carry keeps its last value and time
    /// (`UsageLimits.merging`). The body is that object alone, as `jq -c
    /// '.rate_limits'` prints it; the installed statusline wrapper posts it
    /// in the background, so this route must never be slow and never holds
    /// anything. Answers `{ok, receivedAt, windows}`, `windows` being the
    /// count the post carried.
    ///
    /// Full grade only: a loopback caller is full grade unconditionally,
    /// which is what the statusline is, and a watch token has no business
    /// telling the daemon what the account has spent.
    private func serveUsageLimitsPost(
        body: Data, bodyOverflow: Bool, grade: TokenGrade, head: HTTPRequestHead, context: ChannelHandlerContext
    ) {
        guard grade == .full else {
            writeJSON(
                status: .forbidden,
                body: #"{"ok":false,"error":"watch-only token"}"#,
                context: context, version: head.version, keepAlive: false
            )
            return
        }
        guard let store = usageLimits else {
            writeJSON(
                status: .serviceUnavailable,
                body: #"{"ok":false,"error":"usage limits unavailable"}"#,
                context: context, version: head.version, keepAlive: false
            )
            return
        }
        if bodyOverflow || body.count > UsageLimits.maxBodyBytes {
            writeJSON(
                status: .payloadTooLarge,
                body: #"{"ok":false,"error":"body too large"}"#,
                context: context, version: head.version, keepAlive: false
            )
            return
        }
        guard let json = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any] else {
            badRequest("body must be the rate_limits object", head: head, context: context)
            return
        }
        let reading: UsageLimits
        switch UsageLimits.parse(json) {
        case .success(let parsed): reading = parsed
        case .failure(let invalid):
            badRequest(invalid.reason, head: head, context: context)
            return
        }
        let loop = context.eventLoop
        let bound = NIOLoopBound(context, eventLoop: loop)
        let done = loop.makePromise(of: Void.self)
        UsageLimitsStore.queue.async {
            store.record(reading)
            done.succeed(())
        }
        done.futureResult.whenSuccess {
            self.writeJSON(
                status: .ok,
                body: #"{"ok":true,"receivedAt":\#(reading.receivedAt),"windows":\#(reading.rateLimits.count)}"#,
                context: bound.value, version: head.version, keepAlive: head.isKeepAlive
            )
        }
    }

    /// `GET /api/usage/limits` — every window held and its age:
    /// `{ok, hasReading, receivedAt?, ageSeconds?, stale?, rateLimits?}`.
    /// `rateLimits` holds each window with the statusline's own field names,
    /// so a page reads what the statusline read, plus the `receivedAt` and
    /// `ageSeconds` of the post that carried that window: a post names only
    /// the windows it names, so a window can be older than the reading
    /// (`UsageLimits.merging`). The top-level time and age are the newest
    /// post's. A daemon that was never given one answers `hasReading:
    /// false` and nothing else, which is a plain answer and not an error:
    /// the route exists and the page says so in words. `stale` is the
    /// newest post's `ageSeconds` past `UsageLimits.staleAfterSeconds`; the
    /// page decides what to draw.
    ///
    /// Full grade only, like the cost routes and the rollup: the quota is
    /// the account's accounting, the class of thing a watch token exists to
    /// withhold, and it names how much of the human's plan is spent.
    private func serveUsageLimits(grade: TokenGrade, head: HTTPRequestHead, context: ChannelHandlerContext) {
        guard grade == .full else {
            writeJSON(
                status: .forbidden,
                body: #"{"ok":false,"error":"watch-only token"}"#,
                context: context, version: head.version, keepAlive: false
            )
            return
        }
        guard let store = usageLimits else {
            writeJSON(
                status: .serviceUnavailable,
                body: #"{"ok":false,"error":"usage limits unavailable"}"#,
                context: context, version: head.version, keepAlive: false
            )
            return
        }
        writeJSON(
            status: .ok, body: Self.usageLimitsBody(store.reading, now: Date()),
            context: context, version: head.version, keepAlive: head.isKeepAlive
        )
    }

    private struct LimitsResponse: Encodable {
        /// One window: the statusline's two fields, then when it was read.
        struct Window: Encodable {
            let used_percentage: Double
            let resets_at: Int64
            let receivedAt: Int64
            let ageSeconds: Int
        }

        let ok = true
        let hasReading: Bool
        let receivedAt: Int64?
        let ageSeconds: Int?
        let stale: Bool?
        let rateLimits: [String: Window]?
    }

    static func usageLimitsBody(_ reading: UsageLimits?, now: Date) -> String {
        let response: LimitsResponse
        if let reading {
            response = LimitsResponse(
                hasReading: true, receivedAt: reading.receivedAt, ageSeconds: reading.age(now: now),
                stale: reading.isStale(now: now),
                rateLimits: reading.rateLimits.mapValues { window in
                    LimitsResponse.Window(
                        used_percentage: window.used_percentage, resets_at: window.resets_at,
                        receivedAt: window.receivedAt, ageSeconds: window.age(now: now)
                    )
                }
            )
        } else {
            response = LimitsResponse(hasReading: false, receivedAt: nil, ageSeconds: nil, stale: nil, rateLimits: nil)
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard let data = try? encoder.encode(response), let body = String(data: data, encoding: .utf8) else {
            return #"{"ok":false,"error":"encoding failed"}"#
        }
        return body
    }

    static func usageDailyBody(_ report: UsageRollup.DailyReport) -> String {
        let encoder = JSONEncoder()
        // Project roots keep their slashes; sorted keys so the body reads
        // the same on every run.
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        guard let data = try? encoder.encode(report), let body = String(data: data, encoding: .utf8) else {
            return #"{"ok":false,"error":"encoding failed"}"#
        }
        return body
    }

    /// The response of the cost route: the transcript's own field names,
    /// unrounded, under `bill`, so a consumer's `--json` passes them through.
    /// `hasBill` is false for the two empty cases and `reason` says which.
    /// `estimated` is true when a running session's turns are priced under
    /// `estimate` in place of the bill it does not have yet; the bill wins
    /// once it lands, and `estimateReason` says why there is neither.
    private struct CostResponse: Encodable {
        let ok = true
        let hasBill: Bool
        let estimated: Bool
        let agentSessionId: String
        let agentTranscript: String
        let reason: String?
        let bill: TranscriptBill?
        let estimate: TranscriptEstimate?
        let estimateReason: String?
    }

    static func costBody(
        _ outcome: TranscriptBill.Outcome, estimate: TranscriptEstimate.Outcome?, join: AgentJoin
    ) -> (HTTPResponseStatus, String) {
        let response: CostResponse
        switch outcome {
        case .bill(let bill):
            response = CostResponse(
                hasBill: true, estimated: false, agentSessionId: join.sessionID, agentTranscript: join.transcriptPath,
                reason: nil, bill: bill, estimate: nil, estimateReason: nil
            )
        case .noBill(let why):
            var estimated: TranscriptEstimate?
            var estimateReason: String?
            switch estimate {
            case .estimate(let value): estimated = value
            case .noEstimate(let reason): estimateReason = reason.rawValue
            case .unreadable(let detail): estimateReason = detail
            case nil: break
            }
            response = CostResponse(
                hasBill: false, estimated: estimated != nil, agentSessionId: join.sessionID, agentTranscript: join.transcriptPath,
                reason: why.rawValue, bill: nil, estimate: estimated, estimateReason: estimateReason
            )
        case .unreadable(let detail):
            let body = (try? JSONSerialization.data(withJSONObject: [
                "ok": false,
                "error": "transcript not found",
                "agentTranscript": join.transcriptPath,
                "detail": detail,
            ] as [String: Any]))
                .flatMap { String(data: $0, encoding: .utf8) }
                ?? #"{"ok":false,"error":"transcript not found"}"#
            return (.notFound, body)
        }
        let encoder = JSONEncoder()
        // Slashes in the transcript's path stay as they are; sorted keys so
        // the body reads the same on every run.
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        guard let data = try? encoder.encode(response), let body = String(data: data, encoding: .utf8) else {
            return (.internalServerError, #"{"ok":false,"error":"encoding failed"}"#)
        }
        return (.ok, body)
    }

    /// A request field that failed validation, with the reason for the 400.
    private struct ValidationError: Error {
        let reason: String
    }

    /// Fields a spawn or a patch may carry. Parsed strictly: a program that
    /// misnames a session should hear so, not get a silently unnamed one.
    private struct SessionMetadataFields {
        /// Two-level optionals: outer = "was the key present", inner = the
        /// value ("null clears").
        var name: String??
        var note: String??
        var labels: SessionLabels?

        static func parse(_ json: [String: Any]) -> Result<SessionMetadataFields, ValidationError> {
            var fields = SessionMetadataFields()
            if let raw = json["name"] {
                if raw is NSNull {
                    fields.name = .some(nil)
                } else if let text = raw as? String {
                    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard trimmed.count <= KittermConstants.maxSessionNameLength else {
                        return .failure(ValidationError(
                            reason: "name exceeds \(KittermConstants.maxSessionNameLength) characters"
                        ))
                    }
                    guard !trimmed.unicodeScalars.contains(where: {
                        $0.value < 0x20 || $0.value == 0x7F
                    }) else {
                        return .failure(ValidationError(reason: "name contains control characters"))
                    }
                    fields.name = .some(trimmed.isEmpty ? nil : trimmed)
                } else {
                    return .failure(ValidationError(reason: "name must be a string"))
                }
            }
            if let raw = json["note"] {
                if raw is NSNull {
                    fields.note = .some(nil)
                } else if let text = raw as? String {
                    guard text.count <= KittermConstants.maxSessionNoteLength else {
                        return .failure(ValidationError(
                            reason: "note exceeds \(KittermConstants.maxSessionNoteLength) characters"
                        ))
                    }
                    fields.note = .some(text.isEmpty ? nil : text)
                } else {
                    return .failure(ValidationError(reason: "note must be a string"))
                }
            }
            if let raw = json["labels"] {
                guard let dict = raw as? [String: Any] else {
                    return .failure(ValidationError(reason: "labels must be an object of string values"))
                }
                guard dict.count <= SessionLabels.maxCount else {
                    return .failure(ValidationError(reason: "more than \(SessionLabels.maxCount) labels"))
                }
                var values: [String: String] = [:]
                for (rawKey, rawValue) in dict {
                    let key = rawKey.lowercased()
                    guard let value = rawValue as? String,
                          SessionLabels.isValidKey(key),
                          SessionLabels.isValidValue(value)
                    else {
                        return .failure(ValidationError(reason: "invalid label \(rawKey)"))
                    }
                    values[key] = value
                }
                fields.labels = SessionLabels(values)
            }
            return .success(fields)
        }
    }

    /// `POST /api/sessions` — spawn a session from JSON, the programmatic
    /// counterpart of opening a tab. The one route that creates a shell from a
    /// request body, so it sits behind `--agent-control` + full grade like the
    /// input route: strictly more powerful than typing into an existing shell.
    private func serveSpawn(
        body: Data,
        bodyOverflow: Bool,
        grade: TokenGrade,
        head: HTTPRequestHead,
        context: ChannelHandlerContext
    ) {
        guard grade == .full else {
            writeJSON(
                status: .forbidden,
                body: #"{"ok":false,"error":"watch-only token"}"#,
                context: context, version: head.version, keepAlive: false
            )
            return
        }
        guard agentControl else {
            writeJSON(
                status: .forbidden,
                body: #"{"ok":false,"error":"agent control disabled; start the daemon with --agent-control"}"#,
                context: context, version: head.version, keepAlive: false
            )
            return
        }
        if bodyOverflow {
            writeJSON(
                status: .payloadTooLarge,
                body: #"{"ok":false,"error":"body exceeds \#(KittermConstants.maxInputBytes) bytes"}"#,
                context: context, version: head.version, keepAlive: false
            )
            return
        }
        let json: [String: Any]
        if body.isEmpty {
            json = [:]
        } else if let parsed = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any] {
            json = parsed
        } else {
            badRequest("body must be a JSON object", head: head, context: context)
            return
        }

        let fields: SessionMetadataFields
        switch SessionMetadataFields.parse(json) {
        case .success(let parsed): fields = parsed
        case .failure(let error):
            badRequest(error.reason, head: head, context: context)
            return
        }
        // A program that names a directory wants the error, not a silent
        // fallback to home — unlike a browser deep link, which degrades.
        var cwd: String?
        if let raw = json["cwd"] {
            guard let text = raw as? String, let valid = SessionSpawnService.validatedCwd(text) else {
                badRequest("cwd is not an existing directory", head: head, context: context)
                return
            }
            cwd = valid
        }
        var initialInput: Data?
        if let raw = json["input"] {
            guard let text = raw as? String, !text.isEmpty else {
                badRequest("input must be a non-empty string", head: head, context: context)
                return
            }
            initialInput = Data(text.utf8)
        }
        let profileName = json["profile"] as? String
        let cols = (json["cols"] as? Int).map { UInt16(clamping: $0) }
        let rows = (json["rows"] as? Int).map { UInt16(clamping: $0) }

        let session: PtySession
        do {
            session = try spawnService.prepare(
                SessionSpawnService.Request(
                    cwd: cwd,
                    profileName: profileName,
                    labels: fields.labels ?? SessionLabels(),
                    name: fields.name ?? nil,
                    note: fields.note ?? nil,
                    cols: cols ?? KittermConstants.defaultCols,
                    rows: rows ?? KittermConstants.defaultRows,
                    initialInput: initialInput,
                    spawnedByAPI: true
                )
            )
        } catch SessionSpawnService.SpawnFailure.unknownProfile(let name) {
            badRequest("unknown profile: \(name)", head: head, context: context)
            return
        } catch {
            let reason = (error as? LocalizedError)?.errorDescription ?? "pty spawn failed"
            writeJSON(
                status: .internalServerError,
                body: Self.errorBody(reason),
                context: context, version: head.version, keepAlive: false
            )
            return
        }

        spawnService.activate(session, attached: false, eventLoop: context.eventLoop)
            .whenComplete { result in
                switch result {
                case .success(let id):
                    var payload: [String: Any] = [
                        "ok": true,
                        "id": id.uuidString,
                        // Paths, not URLs: `/api/lan` owns external-URL
                        // construction, and a duplicated rule is a stale link.
                        "wsPath": "/ws?session=\(id.uuidString)",
                        "pagePath": "/?session=\(id.uuidString)",
                    ]
                    if let name = session.name { payload["name"] = name }
                    let body = (try? JSONSerialization.data(withJSONObject: payload))
                        .flatMap { String(data: $0, encoding: .utf8) }
                        ?? #"{"ok":false,"error":"encoding failed"}"#
                    self.writeJSON(
                        status: .created,
                        body: body,
                        context: context, version: head.version, keepAlive: head.isKeepAlive
                    )
                case .failure(let error):
                    let atCapacity: Bool
                    if case SessionSpawnService.SpawnFailure.atCapacity = error {
                        atCapacity = true
                    } else {
                        atCapacity = false
                    }
                    let reason = (error as? LocalizedError)?.errorDescription
                        ?? error.localizedDescription
                    self.writeJSON(
                        status: atCapacity ? .serviceUnavailable : .internalServerError,
                        body: Self.errorBody(reason),
                        context: context, version: head.version, keepAlive: false
                    )
                }
            }
    }

    /// `PATCH /api/sessions/<uuid>` — update name, note, or labels. Metadata
    /// only, so full grade suffices without `--agent-control`: nothing here
    /// drives a shell, same reasoning that keeps approval decisions outside
    /// the flag.
    private func serveSessionPatch(
        path: String,
        body: Data,
        bodyOverflow: Bool,
        grade: TokenGrade,
        head: HTTPRequestHead,
        context: ChannelHandlerContext
    ) {
        guard grade == .full else {
            writeJSON(
                status: .forbidden,
                body: #"{"ok":false,"error":"watch-only token"}"#,
                context: context, version: head.version, keepAlive: false
            )
            return
        }
        let components = path.split(separator: "/")
        // ["api", "sessions", "<uuid>"]
        guard components.count == 3, let id = UUID(uuidString: String(components[2])) else {
            notFound(context: context, version: head.version)
            return
        }
        if bodyOverflow {
            writeJSON(
                status: .payloadTooLarge,
                body: #"{"ok":false,"error":"body exceeds \#(KittermConstants.maxInputBytes) bytes"}"#,
                context: context, version: head.version, keepAlive: false
            )
            return
        }
        guard let json = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any],
              !json.isEmpty
        else {
            badRequest("body must be a JSON object with name, note, or labels",
                       head: head, context: context)
            return
        }
        let fields: SessionMetadataFields
        switch SessionMetadataFields.parse(json) {
        case .success(let parsed): fields = parsed
        case .failure(let error):
            badRequest(error.reason, head: head, context: context)
            return
        }
        struct PatchOutcome { let found: Bool; let newName: String? }
        let promise = context.eventLoop.makePromise(of: PatchOutcome.self)
        promise.completeWithTask {
            guard let session = await self.registry.session(id) else {
                return PatchOutcome(found: false, newName: nil)
            }
            if let name = fields.name {
                session.setName(name)
                await self.registry.nameChanged(id)
            }
            if let note = fields.note { session.setNote(note) }
            if let labels = fields.labels {
                session.updateLabels(labels)
                // The linger window follows the labels; an armed clock must
                // be re-armed with the new one.
                await self.registry.labelsChanged(id)
            }
            return PatchOutcome(found: true, newName: fields.name ?? nil)
        }
        promise.futureResult.whenComplete { result in
            let outcome = (try? result.get()) ?? PatchOutcome(found: false, newName: nil)
            let existed = outcome.found
            if existed, let name = outcome.newName {
                self.eventLog.append(type: "session.renamed", session: id, data: ["name": name])
            }
            self.writeJSON(
                status: existed ? .ok : .notFound,
                body: existed
                    ? #"{"ok":true}"#
                    : #"{"ok":false,"error":"no such session"}"#,
                context: context, version: head.version, keepAlive: existed && head.isKeepAlive
            )
        }
    }

    /// A 400 whose reason is a plain string (no user data needing escaping).
    private func badRequest(_ reason: String, head: HTTPRequestHead, context: ChannelHandlerContext) {
        writeJSON(
            status: .badRequest,
            body: Self.errorBody(reason),
            context: context, version: head.version, keepAlive: false
        )
    }

    /// `{"ok":false,"error":…}` with the reason JSON-escaped — reasons can
    /// carry user strings (a profile name, a label key).
    private static func errorBody(_ reason: String) -> String {
        (try? JSONSerialization.data(withJSONObject: ["ok": false, "error": reason]))
            .flatMap { String(data: $0, encoding: .utf8) }
            ?? #"{"ok":false,"error":"encoding failed"}"#
    }

    /// `DELETE /api/sessions/<uuid>` — end a session and its shell now.
    ///
    /// The counterpart to the long detach window a labelled session gets: a
    /// caller that finished with a node says so, instead of leaving it to time
    /// out. Destructive, so it needs `--agent-control` and a full-grade token
    /// exactly like the input route.
    private func serveDelete(
        path: String,
        grade: TokenGrade,
        head: HTTPRequestHead,
        context: ChannelHandlerContext
    ) {
        guard grade == .full else {
            writeJSON(
                status: .forbidden,
                body: #"{"ok":false,"error":"watch-only token"}"#,
                context: context, version: head.version, keepAlive: false
            )
            return
        }
        guard agentControl else {
            writeJSON(
                status: .forbidden,
                body: #"{"ok":false,"error":"agent control disabled; start the daemon with --agent-control"}"#,
                context: context, version: head.version, keepAlive: false
            )
            return
        }
        let components = path.split(separator: "/")
        // ["api", "sessions", "<uuid>"]
        guard components.count == 3, let id = UUID(uuidString: String(components[2])) else {
            notFound(context: context, version: head.version)
            return
        }
        let promise = context.eventLoop.makePromise(of: Bool.self)
        promise.completeWithTask {
            guard await self.registry.session(id) != nil else { return false }
            await self.registry.remove(id)
            return true
        }
        promise.futureResult.whenComplete { result in
            let existed = (try? result.get()) ?? false
            self.writeJSON(
                status: existed ? .ok : .notFound,
                body: existed
                    ? #"{"ok":true}"#
                    : #"{"ok":false,"error":"no such session"}"#,
                context: context, version: head.version, keepAlive: existed && head.isKeepAlive
            )
        }
    }

    // MARK: - Archive

    /// `POST /api/sessions/<uuid>/archive` — persist a finished session's
    /// evidence (metadata, commands, marks, output) to disk, then end it. The
    /// counterpart to the linger window for a session whose work is done but
    /// worth keeping. Destructive to the live session, so `--agent-control` +
    /// full grade, like `DELETE`.
    ///
    /// Honest scope: this preserves what the session *did*, not what it *was*.
    /// "Resume" is a foreman convention — spawn a new session with the archived
    /// name and cwd and a `resumed-from:<id>` label — not a process restore.
    private func serveArchive(
        path: String,
        grade: TokenGrade,
        head: HTTPRequestHead,
        context: ChannelHandlerContext
    ) {
        guard grade == .full else {
            writeJSON(
                status: .forbidden,
                body: #"{"ok":false,"error":"watch-only token"}"#,
                context: context, version: head.version, keepAlive: false
            )
            return
        }
        guard agentControl else {
            writeJSON(
                status: .forbidden,
                body: #"{"ok":false,"error":"agent control disabled; start the daemon with --agent-control"}"#,
                context: context, version: head.version, keepAlive: false
            )
            return
        }
        let components = path.split(separator: "/")
        // ["api", "sessions", "<uuid>", "archive"]
        guard components.count == 4, let id = UUID(uuidString: String(components[2])) else {
            notFound(context: context, version: head.version)
            return
        }

        enum Outcome { case ok; case noSession; case failed }
        let promise = context.eventLoop.makePromise(of: Outcome.self)
        promise.completeWithTask {
            guard let session = await self.registry.session(id) else { return .noSession }
            // Build the metadata JSON here (before any await): everything that
            // crosses onto the archive queue below is `Data`, which is
            // Sendable, so the [String: Any] arrays never leave this scope.
            // Read the captured output first (ring, or the retained log when
            // older than the ring), bounded to the retained-log ceiling. Its
            // `start` is where `output.log` begins in the absolute stream —
            // the commands' offsets are absolute, so the archive must say so.
            let range = await withCheckedContinuation { continuation in
                session.outputRange(
                    from: 0, to: .max,
                    maxBytes: KittermConstants.retainedLogBytes
                ) { continuation.resume(returning: $0) }
            }
            // The `outputUrl` a live row carries points at a route that 404s
            // the moment this session is removed; an archive reader slices
            // `output.log` by offset instead.
            let commands = session.commandsSnapshot().map { command -> [String: Any] in
                var item = self.commandJSON(command, sessionID: id)
                item.removeValue(forKey: "outputUrl")
                return item
            }
            let marks = session.marksSnapshot().map { Self.markJSON($0) }
            let record = SessionArchive.Record(
                id: id,
                name: session.name,
                note: session.note,
                labels: session.labels.values,
                cwd: session.liveCwd,
                shell: session.shellPath,
                profile: session.profileName,
                exitCode: session.exitCode,
                archivedAt: Date(),
                commands: commands,
                marks: marks,
                outputBase: range.start,
                outputPruned: range.pruned,
                outputBytes: range.data.count,
                agentSessionID: session.agentJoin?.sessionID,
                agentTranscript: session.agentJoin?.transcriptPath
            )
            // Serialize before the next await: only `Data` crosses onto the
            // archive queue, so the [String: Any] arrays never leave here.
            guard let metadata = try? JSONSerialization.data(
                withJSONObject: record.asJSON(), options: [.sortedKeys]
            ) else { return .failed }
            let output = range.data
            let wrote = await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
                SessionArchive.write(id: id, metadata: metadata, output: output) {
                    continuation.resume(returning: $0)
                }
            }
            guard wrote else { return .failed }
            // The evidence is safe on disk; end the live session now.
            await self.registry.remove(id)
            self.eventLog.append(type: "session.archived", session: id, data: [:])
            return .ok
        }
        promise.futureResult.whenComplete { result in
            switch (try? result.get()) ?? .failed {
            case .ok:
                self.writeJSON(
                    status: .ok,
                    body: #"{"ok":true,"id":"\#(id.uuidString)"}"#,
                    context: context, version: head.version, keepAlive: head.isKeepAlive
                )
            case .noSession:
                self.writeJSON(
                    status: .notFound,
                    body: #"{"ok":false,"error":"no such session"}"#,
                    context: context, version: head.version, keepAlive: false
                )
            case .failed:
                self.writeJSON(
                    status: .internalServerError,
                    body: #"{"ok":false,"error":"could not write the archive"}"#,
                    context: context, version: head.version, keepAlive: false
                )
            }
        }
    }

    /// `GET /api/archives` — every archived session's metadata, newest first,
    /// from the list `ArchiveIndex` keeps. The `ETag` covers the whole body;
    /// `If-None-Match` answers 304. Read-only, any grade.
    private func serveArchiveList(head: HTTPRequestHead, context: ChannelHandlerContext) {
        guard let projectFilter = projectFilter(head: head, context: context) else { return }
        let loop = context.eventLoop
        let bound = NIOLoopBound(context, eventLoop: loop)
        let promise = loop.makePromise(of: ArchiveIndex.Body.self)
        // The directory `stat`, a directory read when the list changed, the
        // `project` of each record and the encoding all run on the archive
        // queue; the loop gets the bytes and the tag.
        SessionArchive.list(projects: self.projects, filter: projectFilter) { promise.succeed($0) }
        promise.futureResult.whenSuccess { body in
            var headers = HTTPHeaders()
            headers.add(name: "ETag", value: body.etag)
            headers.add(name: "Cache-Control", value: "no-cache")
            if Self.ifNoneMatch(head.headers, names: body.etag) {
                self.writeBytes(status: .notModified, headers: headers, data: Data(),
                                context: bound.value, version: head.version, keepAlive: head.isKeepAlive)
                return
            }
            headers.add(name: "Content-Type", value: "application/json")
            headers.add(name: "X-Content-Type-Options", value: "nosniff")
            self.writeBytes(status: .ok, headers: headers, data: body.data,
                            context: bound.value, version: head.version, keepAlive: head.isKeepAlive)
        }
    }

    /// `GET /api/projects` — the identity of every project the daemon has
    /// seen: the registered ones (`~/.kitterm/projects.json`, with no
    /// session too) and the ones a live session's cwd discovered. Identity
    /// only, `{id, name, root, registered, knowledge}`, plus `pullRequestBase`
    /// for a root whose `origin` remote is on GitHub (round 15 of
    /// `agent-dashboard`; `RemoteOrigins`, one `git` per root every five
    /// minutes on its own queue): the fleet view counts what it shows from
    /// the session rows, so a count here was a second merge per session per
    /// poll that nobody read. Read-only, any grade.
    private func serveProjects(head: HTTPRequestHead, context: ChannelHandlerContext) {
        let loop = context.eventLoop
        let bound = NIOLoopBound(context, eventLoop: loop)
        let projects = self.projects
        let origins = self.remoteOrigins
        // The registered list is read inside the task, off the loop: the
        // store's reload takes a lock around file I/O, and the loop reads
        // only what the hop delivers. The remotes are read on their own
        // queue, because `git` is a process and a Task's thread is not
        // where one waits.
        let promise = loop.makePromise(of: ([SessionRegistry.SessionSummary], [Project], [String: String]).self)
        promise.completeWithTask {
            let summaries = await self.registry.summaries()
            let registered = projects.registered()
            guard let origins else { return (summaries, registered, [:]) }
            let roots = registered.map(\.root) + summaries.compactMap { $0.project?.root }
            let bases: [String: String] = await withCheckedContinuation { continuation in
                RemoteOrigins.queue.async {
                    continuation.resume(returning: origins.pullRequestBases(roots: roots))
                }
            }
            return (summaries, registered, bases)
        }
        promise.futureResult.whenComplete { result in
            let (summaries, registered, bases) = (try? result.get()) ?? ([], [], [:])
            self.writeJSON(
                status: .ok,
                body: Self.projectsBody(registered: registered, seen: summaries.compactMap(\.project), pullRequestBases: bases),
                context: bound.value, version: head.version, keepAlive: head.isKeepAlive
            )
        }
    }

    /// One item per project id, sorted by name then id. A registered
    /// project wins over a row's copy of it; the rows add the discovered
    /// ones. `pullRequestBases` is keyed by root; a root with no entry
    /// carries no `pullRequestBase`.
    static func projectsBody(registered: [Project], seen: [ResolvedProject], pullRequestBases: [String: String] = [:]) -> String {
        var byID: [String: ResolvedProject] = [:]
        for project in registered { byID[project.id] = ResolvedProject(project) }
        for project in seen where byID[project.id] == nil { byID[project.id] = project }
        let items: [[String: Any]] = byID.values
            .sorted { ($0.name.lowercased(), $0.id) < ($1.name.lowercased(), $1.id) }
            .map { project in
                var item = project.rowJSON
                item["knowledge"] = project.knowledge
                if let root = project.root, let base = pullRequestBases[root] { item["pullRequestBase"] = base }
                return item
            }
        return (try? JSONSerialization.data(withJSONObject: ["ok": true, "projects": items]))
            .flatMap { String(data: $0, encoding: .utf8) }
            ?? #"{"ok":false,"error":"encoding failed"}"#
    }

    /// The project id of `/api/projects/<id>/pulls`, nil for any other path.
    static func pullsProjectID(path: String) -> String? {
        // ["", "api", "projects", "<id>", "pulls"]
        let components = path.split(separator: "/", omittingEmptySubsequences: false)
        guard components.count == 5, components[1] == "api", components[2] == "projects",
              components[4] == "pulls", ProjectStore.isValidID(String(components[3]))
        else { return nil }
        return String(components[3])
    }

    /// `GET /api/projects/<id>/pulls` — the pull requests of the project's
    /// GitHub repository, `{ok, project, readAt?, ageSeconds?, reason?,
    /// pulls}`, from the cache `PullRequestStatus` keeps (`sessions-workflow`
    /// round 2). The request never waits for `gh`: it answers what the
    /// cache holds and starts a read on `PullRequestStatus.queue` when the
    /// last one ended the repository's interval ago or more, 15 s with
    /// open work and 180 s without (`PullRequestStatus.interval`, round 8);
    /// the `pr:` labels of the live sessions, one of the three signs of
    /// open work, come from the registry in one call. A project with no
    /// GitHub remote answers an empty list and the reason. The project is a
    /// registered id or one the store discovered from a session's cwd in
    /// this run (`ProjectStore.discoveredRoot`); any other id is 404, an id
    /// only a `project:` label names included. The `ETag` covers the body
    /// less `ageSeconds`, which changes every second; `If-None-Match`
    /// answers 304. Full grade only: the titles and the branch names of a
    /// repository are not what a watch link shows today.
    private func servePulls(id: String, grade: TokenGrade, head: HTTPRequestHead, context: ChannelHandlerContext) {
        guard grade == .full else {
            writeJSON(
                status: .forbidden,
                body: #"{"ok":false,"error":"watch-only token"}"#,
                context: context, version: head.version, keepAlive: false
            )
            return
        }
        guard let status = pullRequestStatus, let origins = remoteOrigins else {
            writeJSON(
                status: .serviceUnavailable,
                body: #"{"ok":false,"error":"pull request status unavailable"}"#,
                context: context, version: head.version, keepAlive: false
            )
            return
        }
        let loop = context.eventLoop
        let bound = NIOLoopBound(context, eventLoop: loop)
        let projects = self.projects
        // nil for a project the store does not know. The store lookup runs
        // in the task and the remote on its own queue, as `serveProjects`
        // reads them; the snapshot is a lock take, and the `gh` read it
        // schedules runs on `PullRequestStatus.queue`.
        let promise = loop.makePromise(of: PullRequestStatus.Snapshot?.self)
        promise.completeWithTask {
            // A registered id, else the id the store gave a root a
            // session's cwd discovered: two lookups in the store, no
            // session listing on a route the page polls.
            guard let root = projects.registered(id: id)?.root ?? projects.discoveredRoot(id: id) else { return nil }
            let base: String? = await withCheckedContinuation { continuation in
                RemoteOrigins.queue.async {
                    continuation.resume(returning: origins.pullRequestBase(root: root))
                }
            }
            guard let repository = base.flatMap(PullRequestStatus.repository(pullRequestBase:)) else {
                return PullRequestStatus.Snapshot(reason: PullRequestStatus.noRemoteReason)
            }
            // A full-grade page just asked for this repository: the change
            // probe (`corpus/04-change-probe.md`) keeps it watched for
            // `watchSeconds`, apart from this read's own interval.
            status.watch(repository: repository)
            let labelled = await self.registry.labelledPulls()
            status.refreshIfDue(
                repository: repository, project: id,
                labelledPulls: Set(labelled.filter { $0.project == id }.map(\.number))
            )
            return status.snapshot(repository: repository)
        }
        promise.futureResult.whenComplete { result in
            let context = bound.value
            guard let snapshot = (try? result.get()) ?? nil else {
                self.writeJSON(
                    status: .notFound, body: #"{"ok":false,"error":"no such project"}"#,
                    context: context, version: head.version, keepAlive: false
                )
                return
            }
            let (data, etag) = Self.pullsBody(project: id, snapshot: snapshot, now: Date())
            var headers = HTTPHeaders()
            headers.add(name: "ETag", value: etag)
            headers.add(name: "Cache-Control", value: "no-cache")
            if Self.ifNoneMatch(head.headers, names: etag) {
                self.writeBytes(status: .notModified, headers: headers, data: Data(),
                                context: context, version: head.version, keepAlive: head.isKeepAlive)
                return
            }
            headers.add(name: "Content-Type", value: "application/json")
            headers.add(name: "X-Content-Type-Options", value: "nosniff")
            self.writeBytes(status: .ok, headers: headers, data: data,
                            context: context, version: head.version, keepAlive: head.isKeepAlive)
        }
    }

    /// The body of the pulls route and its `ETag`. `readAt` is epoch
    /// milliseconds, like `receivedAt` on the quota; the tag is taken
    /// before `ageSeconds` goes in.
    static func pullsBody(project: String, snapshot: PullRequestStatus.Snapshot, now: Date) -> (Data, String) {
        var item: [String: Any] = ["ok": true, "project": project, "pulls": snapshot.pulls.map(\.json)]
        if let reason = snapshot.reason { item["reason"] = reason }
        if let readAt = snapshot.readAt { item["readAt"] = Int64(readAt.timeIntervalSince1970 * 1000) }
        let options: JSONSerialization.WritingOptions = [.sortedKeys, .withoutEscapingSlashes]
        let stable = (try? JSONSerialization.data(withJSONObject: item, options: options)) ?? Data()
        if let readAt = snapshot.readAt { item["ageSeconds"] = max(0, Int(now.timeIntervalSince(readAt))) }
        let data = (try? JSONSerialization.data(withJSONObject: item, options: options)) ?? stable
        return (data, "\"\(fnv1a(stable))\"")
    }

    /// `GET /api/servers` — the listening servers of the user's processes,
    /// `{ok, supported, readAt?, ageSeconds?, reason?, servers}`, from the
    /// cache `ListeningServers` keeps (`running-servers` round 1): one row
    /// per pid and port with its addresses, program, start time, cwd,
    /// project, the session that
    /// started it (by tty, else by parent chain, with the program between
    /// the shell and the server as `through`) or the launcher outside
    /// kitterm, and whether loopback answers HTTP. The request never waits
    /// for the kernel or a probe: it answers what the cache holds and starts
    /// a read on `ListeningServers.queue` when the last one ended a few
    /// seconds ago or more; the shells it joins against come from the
    /// registry with no kernel read per session. The `ETag` covers the body
    /// less `readAt` and `ageSeconds`; `If-None-Match` answers 304. Full grade only, like
    /// the cost routes: the ports and the programs of this machine are not
    /// what a watch link shows.
    private func serveServers(grade: TokenGrade, head: HTTPRequestHead, context: ChannelHandlerContext) {
        guard grade == .full else {
            writeJSON(
                status: .forbidden,
                body: #"{"ok":false,"error":"watch-only token"}"#,
                context: context, version: head.version, keepAlive: false
            )
            return
        }
        guard let servers = listeningServers else {
            writeJSON(
                status: .serviceUnavailable,
                body: #"{"ok":false,"error":"servers unavailable"}"#,
                context: context, version: head.version, keepAlive: false
            )
            return
        }
        let loop = context.eventLoop
        let bound = NIOLoopBound(context, eventLoop: loop)
        let promise = loop.makePromise(of: ListeningServers.Snapshot.self)
        promise.completeWithTask {
            let links = await self.registry.shellLinks()
            servers.refreshIfDue(links: links)
            return servers.snapshot()
        }
        promise.futureResult.whenComplete { result in
            let context = bound.value
            let snapshot = (try? result.get()) ?? ListeningServers.Snapshot(reason: ListeningServers.notReadReason)
            let (data, etag) = Self.serversBody(snapshot: snapshot, now: Date())
            var headers = HTTPHeaders()
            headers.add(name: "ETag", value: etag)
            headers.add(name: "Cache-Control", value: "no-cache")
            if Self.ifNoneMatch(head.headers, names: etag) {
                self.writeBytes(status: .notModified, headers: headers, data: Data(),
                                context: context, version: head.version, keepAlive: head.isKeepAlive)
                return
            }
            headers.add(name: "Content-Type", value: "application/json")
            headers.add(name: "X-Content-Type-Options", value: "nosniff")
            self.writeBytes(status: .ok, headers: headers, data: data,
                            context: context, version: head.version, keepAlive: head.isKeepAlive)
        }
    }

    /// The body of the servers route and its `ETag`. The tag is taken
    /// before `readAt` and `ageSeconds` go in: the table is read every few
    /// seconds, so a tag over `readAt` would answer 304 to no poll, and
    /// what a page paints is the rows.
    static func serversBody(snapshot: ListeningServers.Snapshot, now: Date) -> (Data, String) {
        var item: [String: Any] = [
            "ok": true, "supported": snapshot.supported, "servers": snapshot.servers.map(\.json),
        ]
        if let reason = snapshot.reason { item["reason"] = reason }
        let options: JSONSerialization.WritingOptions = [.sortedKeys, .withoutEscapingSlashes]
        let stable = (try? JSONSerialization.data(withJSONObject: item, options: options)) ?? Data()
        if let readAt = snapshot.readAt {
            item["readAt"] = Int64(readAt.timeIntervalSince1970 * 1000)
            item["ageSeconds"] = max(0, Int(now.timeIntervalSince(readAt)))
        }
        let data = (try? JSONSerialization.data(withJSONObject: item, options: options)) ?? stable
        return (data, "\"\(fnv1a(stable))\"")
    }

    /// What the knowledge routes answer, decided off the loop and carried
    /// back as bytes.
    private enum KnowledgeAnswer: Sendable {
        case file(KnowledgeFile.Payload)
        case summary(Data)
        case failed(HTTPResponseStatus, String)
    }

    /// `GET /api/projects/<id>/knowledge` — `{ok, project, goals}`: one
    /// `KnowledgeSummary` per goal folder under the knowledge directory
    /// (slug, goal, status, round, budget, next action, proposals, last
    /// round and its record as `<slug>/rounds/NNN.md`), `active` first
    /// (`KnowledgeSummary.isOrderedBefore`), an empty list for a package
    /// with no goal folder. `source` says where the summaries came from:
    /// `origin/<base>`, the tree of the merged base branch that
    /// `KnowledgeBase` fetched, or `working tree` with `sourceReason` when
    /// the cache holds no such tree; `origin/<base>` carries `sourceReason`
    /// too when the latest fetch failed and the local ref was read. Every
    /// goal carries its own `source`: a goal an open pull request's branch
    /// holds is `origin/goal/<slug>` with `pullRequest`, and replaces the
    /// base's goal of that slug; a goal folder only the working tree holds
    /// is `working tree` (`KnowledgeBase.Snapshot.merged`). The request never waits for `git`: it
    /// answers what the cache holds and schedules a read. The `ETag` covers
    /// the whole body, so the fleet view can skip a repaint;
    /// `If-None-Match` answers 304.
    /// `GET /api/projects/<id>/knowledge/<path>` — one file under the
    /// knowledge directory, read-only, jailed (`KnowledgeFile`): a `..`,
    /// `.`, empty segment or absolute path is 400, a symlink anywhere in the
    /// chain or a path that resolves outside is 404, a file over 256 KiB is
    /// 413. Every file is `text/plain`, so a link opens as a page. The file
    /// comes from the commit the summaries came from, else the working tree.
    ///
    /// Any grade: the package is the same information class as a session's
    /// cwd and as `GET /api/projects`, and the daemon never writes it. The
    /// project must be a registered one (404 otherwise, a discovered project
    /// included); a project with no knowledge directory is 404. The store
    /// lookup and every file read run off the loop.
    private func serveKnowledge(path: String, head: HTTPRequestHead, context: ChannelHandlerContext) {
        // ["", "api", "projects", "<id>", "knowledge", "<rest>"]
        let components = path.split(separator: "/", maxSplits: 5, omittingEmptySubsequences: false)
        guard components.count >= 5, components[4] == "knowledge",
              ProjectStore.isValidID(String(components[3]))
        else {
            notFound(context: context, version: head.version)
            return
        }
        let id = String(components[3])
        let relative: String? = components.count == 6 ? KnowledgeFile.relativePath(String(components[5])) : nil
        if components.count == 6, relative == nil {
            writeJSON(
                status: .badRequest,
                body: #"{"ok":false,"error":"path must be relative, without `..`"}"#,
                context: context, version: head.version, keepAlive: false
            )
            return
        }
        let loop = context.eventLoop
        let bound = NIOLoopBound(context, eventLoop: loop)
        let projects = self.projects
        let base = self.knowledgeBase
        let status = self.pullRequestStatus
        let origins = self.remoteOrigins
        let promise = loop.makePromise(of: KnowledgeAnswer.self)
        promise.completeWithTask {
            guard let (root, knowledge) = self.knowledgeLocation(id: id, projects: projects) else {
                return .failed(.notFound, "no such project")
            }
            // The open goal branches, from what the pulls cache holds now:
            // the remote on its own queue as `servePulls` reads it, then a
            // lock take. The `gh` read this schedules runs on
            // `PullRequestStatus.queue`, so a page that never asks the
            // pulls route still feeds the cache.
            var branches: [KnowledgeBase.GoalBranch] = []
            if base != nil, let status, let origins {
                let pullBase: String? = await withCheckedContinuation { continuation in
                    RemoteOrigins.queue.async {
                        continuation.resume(returning: origins.pullRequestBase(root: root))
                    }
                }
                if let repository = pullBase.flatMap(PullRequestStatus.repository(pullRequestBase:)) {
                    status.refreshIfDue(repository: repository, project: id)
                    branches = KnowledgeBase.goalBranches(pulls: status.snapshot(repository: repository).pulls)
                }
            }
            // The fetch this schedules runs on `KnowledgeBase.queue`; the
            // answer below reads what the cache holds now.
            base?.refreshIfDue(root: root, knowledge: knowledge, branches: branches)
            return await withCheckedContinuation { continuation in
                KnowledgeFile.queue.async {
                    continuation.resume(returning: Self.knowledgeAnswer(
                        id: id, root: root, knowledge: knowledge, path: relative, base: base
                    ))
                }
            }
        }
        promise.futureResult.whenComplete { result in
            let context = bound.value
            switch (try? result.get()) ?? .failed(.internalServerError, "could not read the knowledge directory") {
            case .failed(let status, let error):
                self.writeJSON(
                    status: status, body: #"{"ok":false,"error":"\#(error)"}"#,
                    context: context, version: head.version, keepAlive: false
                )
            case .summary(let data):
                let etag = "\"\(Self.fnv1a(data))\""
                var headers = HTTPHeaders()
                headers.add(name: "ETag", value: etag)
                headers.add(name: "Cache-Control", value: "no-cache")
                if Self.ifNoneMatch(head.headers, names: etag) {
                    self.writeBytes(status: .notModified, headers: headers, data: Data(),
                                    context: context, version: head.version, keepAlive: head.isKeepAlive)
                    return
                }
                headers.add(name: "Content-Type", value: "application/json")
                headers.add(name: "X-Content-Type-Options", value: "nosniff")
                self.writeBytes(status: .ok, headers: headers, data: data,
                                context: context, version: head.version, keepAlive: head.isKeepAlive)
            case .file(let payload):
                var headers = HTTPHeaders()
                headers.add(name: "Content-Type", value: payload.contentType)
                // Never guess past the chosen type, never let the response
                // fetch anything, and never let it be framed (`FilePreview`).
                headers.add(name: "X-Content-Type-Options", value: "nosniff")
                headers.add(name: "Content-Security-Policy", value: "default-src 'none'; sandbox")
                headers.add(name: "Cache-Control", value: "no-store")
                headers.add(name: "Content-Disposition", value: "inline")
                self.writeBytes(status: .ok, headers: headers, data: payload.data,
                                context: context, version: head.version, keepAlive: head.isKeepAlive)
            }
        }
    }

    /// The root and the knowledge directory of a registered project id, nil
    /// for any other id: a project a session's cwd discovered is not served,
    /// because the fleet view never asks for one and a watch token would
    /// otherwise read the package of every repository a pane visits. Off
    /// the loop: the store lookup takes its lock.
    private func knowledgeLocation(id: String, projects: ProjectStore) -> (String, String)? {
        guard let project = projects.registered(id: id) else { return nil }
        return (project.root, project.knowledge)
    }

    /// The knowledge queue's part: the summary or the file, with the
    /// failure mapped to its status.
    private static func knowledgeAnswer(
        id: String, root: String, knowledge: String, path: String?, base: KnowledgeBase?
    ) -> KnowledgeAnswer {
        guard let path else {
            let merged = base?.snapshot(root: root, knowledge: knowledge)
            var item: [String: Any] = ["ok": true, "project": id]
            // The working tree is read for every answer: it holds the goal
            // folders that no base and no open branch has yet.
            let disk = KnowledgeFile.summaries(root: root, knowledge: knowledge)
            guard let goals = (merged ?? KnowledgeBase.Snapshot()).merged(disk: disk) else {
                return .failed(.notFound, "no knowledge directory")
            }
            item["goals"] = goals.map(\.json)
            if let merged, merged.goals != nil, let source = merged.source {
                item["source"] = source
                // Set when the latest fetch failed and the local ref was read.
                if let reason = merged.reason { item["sourceReason"] = reason }
            } else {
                item["source"] = KnowledgeBase.workingTree
                item["sourceReason"] = merged?.reason ?? "no base branch reader"
            }
            guard let data = try? JSONSerialization.data(withJSONObject: item, options: [.sortedKeys]) else {
                return .failed(.internalServerError, "encoding failed")
            }
            return .summary(data)
        }
        do {
            if let payload = try base?.file(root: root, knowledge: knowledge, path: path) { return .file(payload) }
            return .file(try KnowledgeFile.read(root: root, knowledge: knowledge, path: path))
        } catch KnowledgeFile.Failure.badPath {
            return .failed(.badRequest, "path must be relative, without `..`")
        } catch KnowledgeFile.Failure.tooLarge {
            return .failed(.payloadTooLarge, "file over \(KnowledgeFile.maxBytes) bytes")
        } catch KnowledgeFile.Failure.refused {
            return .failed(.notFound, "symlink refused")
        } catch {
            return .failed(.notFound, "not found")
        }
    }

    /// Whether the request's `If-None-Match` names `etag`, by the weak
    /// comparison of RFC 9110: the header is a list of tags, and a `W/`
    /// prefix does not count. A proxy that changes the encoding of a body
    /// makes its tag weak, and the page then sends the weak tag back.
    static func ifNoneMatch(_ headers: HTTPHeaders, names etag: String) -> Bool {
        func strong(_ tag: String) -> String {
            let trimmed = tag.trimmingCharacters(in: .whitespaces)
            return trimmed.hasPrefix("W/") ? String(trimmed.dropFirst(2)) : trimmed
        }
        let wanted = strong(etag)
        // The daemon's tags hold no comma, so a split at each comma is exact.
        return headers["if-none-match"].contains { value in
            value.split(separator: ",").contains { strong(String($0)) == wanted }
        }
    }

    /// FNV-1a 64 over the bytes, as 16 hex digits: a stable `ETag` across
    /// daemon restarts, unlike `hashValue`.
    static func fnv1a(_ data: Data) -> String {
        var hash: UInt64 = 0xcbf2_9ce4_8422_2325
        for byte in data {
            hash ^= UInt64(byte)
            hash = hash &* 0x0000_0100_0000_01b3
        }
        return String(hash, radix: 16)
    }

    /// The one write path: one response with the given headers and body.
    /// `Content-Length` and `Connection` are added here. `flushed` runs once
    /// the whole response has been written, before a non-keep-alive
    /// connection is closed. `writeJSON` and `serveFileContent` come
    /// through here too.
    private func writeBytes(
        status: HTTPResponseStatus, headers: HTTPHeaders, data: Data,
        context: ChannelHandlerContext, version: HTTPVersion, keepAlive: Bool,
        flushed: (() -> Void)? = nil
    ) {
        var headers = headers
        headers.add(name: "Content-Length", value: "\(data.count)")
        headers.add(name: "Connection", value: keepAlive ? "keep-alive" : "close")
        context.write(wrapOutboundOut(.head(HTTPResponseHead(version: version, status: status, headers: headers))), promise: nil)
        var buffer = context.channel.allocator.buffer(capacity: data.count)
        buffer.writeBytes(data)
        context.write(wrapOutboundOut(.body(.byteBuffer(buffer))), promise: nil)
        context.writeAndFlush(wrapOutboundOut(.end(nil))).whenComplete { _ in
            flushed?()
            if !keepAlive { context.close(promise: nil) }
        }
    }

    /// `GET /api/archives/<uuid>` — one archive's full metadata.
    private func serveArchiveDetail(path: String, head: HTTPRequestHead, context: ChannelHandlerContext) {
        let components = path.split(separator: "/")
        // ["api", "archives", "<uuid>"]
        guard components.count == 3, let id = UUID(uuidString: String(components[2])) else {
            notFound(context: context, version: head.version)
            return
        }
        let loop = context.eventLoop
        let bound = NIOLoopBound(context, eventLoop: loop)
        let promise = loop.makePromise(of: Data?.self)
        SessionArchive.read(id) { promise.succeed($0) }
        promise.futureResult.whenSuccess { data in
            let context = bound.value
            guard let data, var json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
                self.notFound(context: context, version: head.version)
                return
            }
            json["ok"] = true
            let body = (try? JSONSerialization.data(withJSONObject: json))
                .flatMap { String(data: $0, encoding: .utf8) }
                ?? #"{"ok":false,"error":"encoding failed"}"#
            self.writeJSON(status: .ok, body: body, context: context, version: head.version, keepAlive: head.isKeepAlive)
        }
    }

    /// `GET /api/archives/<uuid>/output` — the archived output bytes.
    private func serveArchiveOutput(path: String, head: HTTPRequestHead, context: ChannelHandlerContext) {
        let components = path.split(separator: "/")
        // ["api", "archives", "<uuid>", "output"]
        guard components.count == 4, let id = UUID(uuidString: String(components[2])) else {
            notFound(context: context, version: head.version)
            return
        }
        let loop = context.eventLoop
        let bound = NIOLoopBound(context, eventLoop: loop)
        let promise = loop.makePromise(of: Data?.self)
        SessionArchive.output(id) { promise.succeed($0) }
        promise.futureResult.whenSuccess { data in
            let context = bound.value
            guard let data else {
                self.notFound(context: context, version: head.version)
                return
            }
            var headers = HTTPHeaders()
            headers.add(name: "Content-Type", value: "application/octet-stream")
            headers.add(name: "Content-Length", value: "\(data.count)")
            headers.add(name: "Connection", value: head.isKeepAlive ? "keep-alive" : "close")
            let responseHead = HTTPResponseHead(version: head.version, status: .ok, headers: headers)
            context.write(self.wrapOutboundOut(.head(responseHead)), promise: nil)
            var buffer = context.channel.allocator.buffer(capacity: data.count)
            buffer.writeBytes(data)
            context.write(self.wrapOutboundOut(.body(.byteBuffer(buffer))), promise: nil)
            context.writeAndFlush(self.wrapOutboundOut(.end(nil))).whenComplete { _ in
                if !head.isKeepAlive { context.close(promise: nil) }
            }
        }
    }

    /// `DELETE /api/archives/<uuid>` — remove an archive permanently, and
    /// append `archive.removed` to the event feed with the archive's id as
    /// `session`. Destructive, so `--agent-control` + full grade.
    private func serveArchiveDelete(
        path: String, grade: TokenGrade, head: HTTPRequestHead, context: ChannelHandlerContext
    ) {
        guard grade == .full else {
            writeJSON(
                status: .forbidden,
                body: #"{"ok":false,"error":"watch-only token"}"#,
                context: context, version: head.version, keepAlive: false
            )
            return
        }
        guard agentControl else {
            writeJSON(
                status: .forbidden,
                body: #"{"ok":false,"error":"agent control disabled; start the daemon with --agent-control"}"#,
                context: context, version: head.version, keepAlive: false
            )
            return
        }
        let components = path.split(separator: "/")
        guard components.count == 3, let id = UUID(uuidString: String(components[2])) else {
            notFound(context: context, version: head.version)
            return
        }
        let loop = context.eventLoop
        let bound = NIOLoopBound(context, eventLoop: loop)
        let promise = loop.makePromise(of: Bool.self)
        SessionArchive.delete(id) { promise.succeed($0) }
        promise.futureResult.whenSuccess { existed in
            // The list changed with no session event: a page that holds the
            // list asks again on this.
            if existed { self.eventLog.append(type: "archive.removed", session: id, data: [:]) }
            self.writeJSON(
                status: existed ? .ok : .notFound,
                body: existed ? #"{"ok":true}"# : #"{"ok":false,"error":"no such archive"}"#,
                context: bound.value, version: head.version, keepAlive: existed && head.isKeepAlive
            )
        }
    }

    /// One mark as JSON, the same shape `/marks` serves.
    private static func markJSON(_ mark: SessionMark) -> [String: Any] {
        var item: [String: Any] = [
            "offset": mark.offset,
            "kind": markKindName(mark.kind),
            "at": Int(mark.at.timeIntervalSince1970 * 1000),
        ]
        if let exit = mark.exit { item["exit"] = exit }
        if let command = mark.command { item["command"] = command }
        return item
    }

    /// `GET /api/sessions/<uuid>/marks` — the session's shell-integration
    /// marks as JSON. Read-only; agents and tooling consume this to answer
    /// "what ran, what did it exit with" without parsing ANSI.
    ///
    /// Serialization runs on the event loop; that is safe only because the
    /// store is hard-capped at `sessionMarkCap` (1000) tiny entries.
    private func serveMarks(
        path: String,
        head: HTTPRequestHead,
        context: ChannelHandlerContext
    ) {
        let components = path.split(separator: "/")
        // ["api", "sessions", "<uuid>", "marks"]
        guard components.count == 4, let id = UUID(uuidString: String(components[2])) else {
            writeJSON(
                status: .notFound,
                body: #"{"ok":false,"error":"not found"}"#,
                context: context,
                version: head.version,
                keepAlive: false
            )
            return
        }
        let promise = context.eventLoop.makePromise(of: [SessionMark]?.self)
        promise.completeWithTask {
            await self.registry.session(id)?.marksSnapshot()
        }
        promise.futureResult.whenComplete { result in
            guard case .success(.some(let marks)) = result else {
                self.writeJSON(
                    status: .notFound,
                    body: #"{"ok":false,"error":"no such session"}"#,
                    context: context,
                    version: head.version,
                    keepAlive: false
                )
                return
            }
            let items: [[String: Any]] = marks.map { mark in
                var item: [String: Any] = [
                    "offset": mark.offset,
                    "kind": Self.markKindName(mark.kind),
                    "at": Int(mark.at.timeIntervalSince1970 * 1000),
                ]
                if let exit = mark.exit { item["exit"] = exit }
                if let command = mark.command { item["command"] = command }
                return item
            }
            let body: String
            if let data = try? JSONSerialization.data(withJSONObject: ["ok": true, "marks": items]),
               let text = String(data: data, encoding: .utf8) {
                body = text
            } else {
                body = #"{"ok":false,"error":"encoding failed"}"#
            }
            self.writeJSON(
                status: .ok,
                body: body,
                context: context,
                version: head.version,
                keepAlive: head.isKeepAlive
            )
        }
    }

    /// `GET /api/files?path=<dir>&session=<uuid>` — list a directory so a
    /// caller can pick a file or folder and insert its real path.
    ///
    /// Full grade only, which is the whole of the access story: anyone who can
    /// reach this can already type `ls` into the session, and the daemon runs
    /// as the user, so the OS decides what is readable. Watch-only callers
    /// cannot type, so they must not be able to browse.
    private func serveFileListing(
        grade: TokenGrade,
        head: HTTPRequestHead,
        context: ChannelHandlerContext
    ) {
        guard grade == .full else {
            writeJSON(
                status: .forbidden,
                body: #"{"ok":false,"error":"watch-only token"}"#,
                context: context, version: head.version, keepAlive: false
            )
            return
        }
        let requested = DaemonServer.queryValue("path", fromRequestURI: head.uri)
        let sessionID = DaemonServer.queryValue("session", fromRequestURI: head.uri)
            .flatMap(UUID.init(uuidString:))
        let showHidden = DaemonServer.queryValue("hidden", fromRequestURI: head.uri) == "1"

        let loop = context.eventLoop
        let boundContext = NIOLoopBound(context, eventLoop: loop)
        let promise = loop.makePromise(of: FileBrowser.Listing?.self)
        promise.completeWithTask {
            // Relative paths resolve against the session's own directory, which
            // is where a caller means when they say "src".
            var cwd: String?
            if let sessionID { cwd = await self.registry.session(sessionID)?.liveCwd }
            let directory = FileBrowser.resolve(requested, base: cwd)
            return try? await withCheckedThrowingContinuation { continuation in
                DispatchQueue.global(qos: .userInitiated).async {
                    continuation.resume(
                        with: Result { try FileBrowser.list(directory, includeHidden: showHidden) }
                    )
                }
            }
        }
        promise.futureResult.whenComplete { result in
            let context = boundContext.value
            guard case .success(.some(let listing)) = result else {
                self.writeJSON(
                    status: .notFound,
                    body: #"{"ok":false,"error":"cannot list that directory"}"#,
                    context: context, version: head.version, keepAlive: false
                )
                return
            }
            var payload: [String: Any] = [
                "ok": true,
                "path": listing.path,
                "entries": listing.entries.map { entry -> [String: Any] in
                    var item: [String: Any] = ["name": entry.name, "dir": entry.isDirectory]
                    if let size = entry.size { item["size"] = size }
                    return item
                },
            ]
            if let parent = listing.parent { payload["parent"] = parent }
            let text = (try? JSONSerialization.data(withJSONObject: payload))
                .flatMap { String(data: $0, encoding: .utf8) }
                ?? #"{"ok":false,"error":"encoding failed"}"#
            self.writeJSON(
                status: .ok, body: text, context: context,
                version: head.version, keepAlive: head.isKeepAlive
            )
        }
    }

    /// `POST /api/sessions/<uuid>/files` — save a file dropped into the
    /// session and answer with the path it landed at.
    ///
    /// A coding agent takes context as paths, so this is what turns "drag a
    /// screenshot onto the pane" into something the agent can read. The name
    /// comes from the `X-Kitterm-Filename` header rather than the URL, so it
    /// never has to survive path parsing.
    ///
    /// Full grade only. Unlike the input route this needs no `--agent-control`:
    /// that flag exists to stop a *program* driving your shell, and this is a
    /// person dropping a file into their own browser — nearer to paste. The
    /// bytes only ever land under kitterm's own drops directory, so it stays a
    /// write into a known place rather than a way to write anywhere.
    private func serveDrop(
        path: String,
        body: Data,
        bodyOverflow: Bool,
        grade: TokenGrade,
        head: HTTPRequestHead,
        context: ChannelHandlerContext
    ) {
        guard grade == .full else {
            writeJSON(
                status: .forbidden,
                body: #"{"ok":false,"error":"watch-only token"}"#,
                context: context, version: head.version, keepAlive: false
            )
            return
        }
        guard !bodyOverflow else {
            writeJSON(
                status: .payloadTooLarge,
                body: #"{"ok":false,"error":"file exceeds \#(KittermConstants.maxDropBytes) bytes"}"#,
                context: context, version: head.version, keepAlive: false
            )
            return
        }
        let components = path.split(separator: "/")
        // ["api", "sessions", "<uuid>", "files"]
        guard components.count == 4, let id = UUID(uuidString: String(components[2])) else {
            notFound(context: context, version: head.version)
            return
        }
        guard !body.isEmpty else {
            writeJSON(
                status: .badRequest,
                body: #"{"ok":false,"error":"empty file"}"#,
                context: context, version: head.version, keepAlive: false
            )
            return
        }
        let rawName = head.headers["x-kitterm-filename"].first
            .flatMap { $0.removingPercentEncoding } ?? "dropped-file"

        let loop = context.eventLoop
        let boundContext = NIOLoopBound(context, eventLoop: loop)
        let promise = loop.makePromise(of: String?.self)
        promise.completeWithTask {
            guard await self.registry.session(id) != nil else { return nil }
            // Writing bytes is blocking work, so it does not run on the loop.
            return try? await withCheckedThrowingContinuation { continuation in
                DispatchQueue.global(qos: .utility).async {
                    continuation.resume(
                        with: Result { try SessionDrops.store(
                            data: body, filename: rawName, sessionID: id
                        ).path }
                    )
                }
            }
        }
        promise.futureResult.whenComplete { result in
            let context = boundContext.value
            guard case .success(.some(let saved)) = result else {
                self.writeJSON(
                    status: .notFound,
                    body: #"{"ok":false,"error":"no such session, or the file could not be saved"}"#,
                    context: context, version: head.version, keepAlive: false
                )
                return
            }
            let payload: [String: Any] = [
                "ok": true,
                "path": saved,
                "name": (saved as NSString).lastPathComponent,
                "bytes": body.count,
            ]
            let text = (try? JSONSerialization.data(withJSONObject: payload))
                .flatMap { String(data: $0, encoding: .utf8) }
                ?? #"{"ok":false,"error":"encoding failed"}"#
            self.writeJSON(
                status: .ok, body: text, context: context,
                version: head.version, keepAlive: head.isKeepAlive
            )
        }
    }

    /// `GET /api/sessions/<uuid>/commands` — the session's commands as JSON,
    /// each with its output byte range and exit code (derived from marks). An
    /// agent reads this to find a command, then fetches its output below.
    private func serveCommands(
        path: String,
        head: HTTPRequestHead,
        context: ChannelHandlerContext
    ) {
        let components = path.split(separator: "/")
        // ["api", "sessions", "<uuid>", "commands"]
        guard components.count == 4, let id = UUID(uuidString: String(components[2])) else {
            notFound(context: context, version: head.version)
            return
        }
        let promise = context.eventLoop.makePromise(of: [SessionCommand]?.self)
        promise.completeWithTask { await self.registry.session(id)?.commandsSnapshot() }
        promise.futureResult.whenComplete { result in
            guard case .success(.some(let commands)) = result else {
                self.writeJSON(
                    status: .notFound,
                    body: #"{"ok":false,"error":"no such session"}"#,
                    context: context, version: head.version, keepAlive: false
                )
                return
            }
            let items = commands.map { self.commandJSON($0, sessionID: id) }
            let body: String
            if let data = try? JSONSerialization.data(withJSONObject: ["ok": true, "commands": items]),
               let text = String(data: data, encoding: .utf8) {
                body = text
            } else {
                body = #"{"ok":false,"error":"encoding failed"}"#
            }
            self.writeJSON(
                status: .ok, body: body, context: context,
                version: head.version, keepAlive: head.isKeepAlive
            )
        }
    }

    /// `GET /api/sessions/<uuid>/commands/<n>/wait?timeout=<seconds>` — hold the
    /// response until command `n` finishes.
    ///
    /// This is what turns kitterm into an `execute()` backend: write a command
    /// with `POST …/input`, block here for its exit code, then read
    /// `…/output`. Read-only, so unlike the input route it needs no
    /// `--agent-control`.
    ///
    /// Waiting for a command that has not started is legitimate — a caller
    /// writes input and immediately waits on the command it just created. A
    /// timeout is not an error: the response says `running: true` and the
    /// caller may ask again, which keeps a slow node from looking like a
    /// failure.
    private func serveCommandWait(
        path: String,
        head: HTTPRequestHead,
        context: ChannelHandlerContext
    ) {
        let components = path.split(separator: "/")
        // ["api", "sessions", "<uuid>", "commands", "<n>", "wait"]
        guard components.count == 6,
              let id = UUID(uuidString: String(components[2])),
              let index = Int(components[4]), index >= 1
        else {
            notFound(context: context, version: head.version)
            return
        }
        let requested = DaemonServer.queryValue("timeout", fromRequestURI: head.uri)
            .flatMap(Int.init) ?? KittermConstants.commandWaitDefaultSeconds
        let timeout = max(1, min(requested, KittermConstants.commandWaitMaxSeconds))

        // The lookup promise, the timeout task and the waiter all complete on
        // this connection's loop, but NIO's closures are `@Sendable` and a
        // `ChannelHandlerContext` is not — so state the affinity rather than
        // capture it bare, which Swift 6.0 rejects outright.
        let loop = context.eventLoop
        let boundContext = NIOLoopBound(context, eventLoop: loop)
        let lookup = loop.makePromise(of: PtySession?.self)
        lookup.completeWithTask { await self.registry.session(id) }
        lookup.futureResult.whenComplete { result in
            let context = boundContext.value
            guard case .success(.some(let session)) = result else {
                self.writeJSON(
                    status: .notFound,
                    body: #"{"ok":false,"error":"no such session"}"#,
                    context: context, version: head.version, keepAlive: false
                )
                return
            }
            // An aged-out index will never be closed by anything, so waiting on
            // it would block to the deadline and then report it still running.
            guard index >= session.firstRetainedCommandIndex else {
                self.writeCommandMissing(gone: true, context: context, version: head.version)
                return
            }
            // The shell is gone, so nothing will ever close a command here.
            // Answer from the record rather than blocking to the deadline.
            guard session.isRunning else {
                self.respondWithCommand(
                    index: index, session: session, id: id, head: head, context: context
                )
                return
            }
            let future: EventLoopFuture<Void>
            switch session.awaitCommandEnd(index: index, on: context.eventLoop) {
            case .tooManyWaiters:
                self.writeJSON(
                    status: .serviceUnavailable,
                    body: #"{"ok":false,"error":"too many waiters on this session"}"#,
                    context: context, version: head.version, keepAlive: false
                )
                return
            case .finished:
                self.respondWithCommand(
                    index: index, session: session, id: id, head: head, context: context
                )
                return
            case .waiting(let registered):
                future = registered
            }
            // First of the two wins; the other is harmless. The flag is shared
            // by the timeout task and the waiter, both on this loop.
            let answered = NIOLoopBoundBox(false, eventLoop: loop)
            let answer: @Sendable (Bool) -> Void = { timedOut in
                let context = boundContext.value
                guard !answered.value else { return }
                answered.value = true
                if timedOut {
                    session.cancelCommandWait(future)
                    self.writeJSON(
                        status: .ok,
                        body: #"{"ok":true,"index":\#(index),"running":true,"timedOut":true}"#,
                        context: context, version: head.version, keepAlive: head.isKeepAlive
                    )
                } else {
                    self.respondWithCommand(
                        index: index, session: session, id: id, head: head, context: context
                    )
                }
            }
            let timeoutTask = loop.scheduleTask(in: .seconds(Int64(timeout))) {
                answer(true)
            }
            future.whenComplete { _ in
                timeoutTask.cancel()
                answer(false)
            }
        }
    }

    /// Answer a wait with the command's own record, or 404 if the shell died
    /// before it ever produced one.
    /// 410 when the index ran and aged out, 404 when it never existed.
    private func writeCommandMissing(
        gone: Bool,
        context: ChannelHandlerContext,
        version: HTTPVersion
    ) {
        writeJSON(
            status: gone ? .gone : .notFound,
            body: gone
                ? #"{"ok":false,"error":"command aged out of this session's history"}"#
                : #"{"ok":false,"error":"no such command"}"#,
            context: context, version: version, keepAlive: false
        )
    }

    private func respondWithCommand(
        index: Int,
        session: PtySession,
        id: UUID,
        head: HTTPRequestHead,
        context: ChannelHandlerContext
    ) {
        let commands = session.commandsSnapshot()
        guard let cmd = commands.first(where: { $0.index == index }) else {
            // A command can age out while its caller is still waiting on it.
            writeCommandMissing(
                gone: index < session.firstRetainedCommandIndex,
                context: context,
                version: head.version
            )
            return
        }
        var payload = commandJSON(cmd, sessionID: id)
        payload["ok"] = true
        let body = (try? JSONSerialization.data(withJSONObject: payload))
            .flatMap { String(data: $0, encoding: .utf8) }
            ?? #"{"ok":false,"error":"encoding failed"}"#
        writeJSON(
            status: .ok, body: body, context: context,
            version: head.version, keepAlive: head.isKeepAlive
        )
    }

    /// One command as JSON.
    ///
    /// Carries what a caller needs to hang its own span on: exact byte range,
    /// exit code, real timings, and a stable URL for the raw output. kitterm
    /// emits no traces of its own — the caller owns the trace context, so the
    /// useful thing is to make these facts attachable to a span it already has.
    private func commandJSON(_ cmd: SessionCommand, sessionID: UUID) -> [String: Any] {
        var item: [String: Any] = [
            "index": cmd.index,
            "startOffset": cmd.startOffset,
            "running": cmd.running,
            "startedAt": Int(cmd.startedAt.timeIntervalSince1970 * 1000),
            "outputUrl": "/api/sessions/\(sessionID.uuidString)/commands/\(cmd.index)/output",
        ]
        if let command = cmd.command { item["command"] = command }
        if let exit = cmd.exit { item["exit"] = exit }
        if let end = cmd.endOffset { item["endOffset"] = end }
        if let endedAt = cmd.endedAt {
            item["endedAt"] = Int(endedAt.timeIntervalSince1970 * 1000)
        }
        if let durationMs = cmd.durationMs { item["durationMs"] = durationMs }
        return item
    }

    /// `GET /api/sessions/<uuid>/commands/<n>/output` — the raw output bytes of
    /// command `n` (1-based). Served as `application/octet-stream`, capped at
    /// `apiCommandOutputMaxBytes` (the tail is returned for a flood); response
    /// headers report the full size and whether bytes were dropped.
    private func serveCommandOutput(
        path: String,
        head: HTTPRequestHead,
        context: ChannelHandlerContext
    ) {
        let components = path.split(separator: "/")
        // ["api", "sessions", "<uuid>", "commands", "<n>", "output"]
        guard components.count == 6,
              let id = UUID(uuidString: String(components[2])),
              let index = Int(components[4]), index >= 1
        else {
            notFound(context: context, version: head.version)
            return
        }
        let cap = KittermConstants.apiCommandOutputMaxBytes
        let promise = context.eventLoop.makePromise(of: PtySession.OutputRange?.self)
        promise.completeWithTask {
            guard let session = await self.registry.session(id) else { return nil }
            // By index, not position: the two diverge once the window slides.
            guard let cmd = session.commandsSnapshot().first(where: { $0.index == index })
            else { return nil }
            // A running command has no end yet — read up to the current head.
            let end = cmd.endOffset ?? UInt64.max
            return await withCheckedContinuation { continuation in
                session.outputRange(from: cmd.startOffset, to: end, maxBytes: cap) { range in
                    continuation.resume(returning: range)
                }
            }
        }
        promise.futureResult.whenComplete { result in
            guard case .success(.some(let range)) = result else {
                self.writeJSON(
                    status: .notFound,
                    body: #"{"ok":false,"error":"no such session or command"}"#,
                    context: context, version: head.version, keepAlive: false
                )
                return
            }
            var headers = HTTPHeaders()
            headers.add(name: "Content-Type", value: "application/octet-stream")
            headers.add(name: "Content-Length", value: "\(range.data.count)")
            headers.add(name: "X-Kitterm-Total-Bytes", value: "\(range.total)")
            headers.add(name: "X-Kitterm-Truncated", value: range.truncated ? "1" : "0")
            headers.add(name: "X-Kitterm-Pruned", value: range.pruned ? "1" : "0")
            headers.add(name: "Connection", value: head.isKeepAlive ? "keep-alive" : "close")
            let responseHead = HTTPResponseHead(version: head.version, status: .ok, headers: headers)
            context.write(self.wrapOutboundOut(.head(responseHead)), promise: nil)
            var buffer = context.channel.allocator.buffer(capacity: range.data.count)
            buffer.writeBytes(range.data)
            context.write(self.wrapOutboundOut(.body(.byteBuffer(buffer))), promise: nil)
            context.writeAndFlush(self.wrapOutboundOut(.end(nil))).whenComplete { _ in
                if !head.isKeepAlive { context.close(promise: nil) }
            }
        }
    }

    /// `GET /api/sessions/<uuid>/output?tail=<bytes>` — the last `tail` bytes
    /// of the session's whole output ring, not one command's. This is what a
    /// renderer outside the daemon needs to show the screen a TUI pane holds
    /// (ADR 0001): `X-Kitterm-Cols` / `-Rows` carry the pane's size, and
    /// `X-Kitterm-Start` / `-Head` the absolute offsets of the first byte and
    /// of the end, so a caller knows the tail begins at a cut. Ring only, read
    /// under the lock on the loop like the command-output route, with the
    /// same cap; the daemon never interprets the bytes.
    private func serveOutputTail(
        path: String,
        head: HTTPRequestHead,
        context: ChannelHandlerContext
    ) {
        let components = path.split(separator: "/")
        // ["api", "sessions", "<uuid>", "output"]
        guard components.count == 4, let id = UUID(uuidString: String(components[2])) else {
            notFound(context: context, version: head.version)
            return
        }
        let cap = KittermConstants.apiCommandOutputMaxBytes
        let requested = DaemonServer.queryValue("tail", fromRequestURI: head.uri)
            .flatMap(Int.init) ?? KittermConstants.apiOutputTailDefaultBytes
        let tail = max(1, min(requested, cap))
        let promise = context.eventLoop.makePromise(
            of: (PtySession.OutputRange, cols: UInt16, rows: UInt16)?.self
        )
        promise.completeWithTask {
            guard let session = await self.registry.session(id) else { return nil }
            let size = session.paneSize
            let range = session.outputRange(from: 0, to: UInt64.max, maxBytes: tail)
            return (range, size.cols, size.rows)
        }
        promise.futureResult.whenComplete { result in
            guard case .success(.some(let found)) = result else {
                self.writeJSON(
                    status: .notFound,
                    body: #"{"ok":false,"error":"no such session"}"#,
                    context: context, version: head.version, keepAlive: false
                )
                return
            }
            let range = found.0
            var headers = HTTPHeaders()
            headers.add(name: "Content-Type", value: "application/octet-stream")
            headers.add(name: "Content-Length", value: "\(range.data.count)")
            headers.add(name: "X-Kitterm-Cols", value: "\(found.cols)")
            headers.add(name: "X-Kitterm-Rows", value: "\(found.rows)")
            headers.add(name: "X-Kitterm-Start", value: "\(range.start)")
            headers.add(name: "X-Kitterm-Head", value: "\(range.start + UInt64(range.data.count))")
            headers.add(name: "Connection", value: head.isKeepAlive ? "keep-alive" : "close")
            let responseHead = HTTPResponseHead(version: head.version, status: .ok, headers: headers)
            context.write(self.wrapOutboundOut(.head(responseHead)), promise: nil)
            var buffer = context.channel.allocator.buffer(capacity: range.data.count)
            buffer.writeBytes(range.data)
            context.write(self.wrapOutboundOut(.body(.byteBuffer(buffer))), promise: nil)
            context.writeAndFlush(self.wrapOutboundOut(.end(nil))).whenComplete { _ in
                if !head.isKeepAlive { context.close(promise: nil) }
            }
        }
    }

    // MARK: - Event feed

    /// `GET /api/events?since=<seq>&epoch=<id>&timeout=<s>&session=<id>` —
    /// the daemon-wide control-plane feed. Returns events newer than `since`
    /// at once, or parks until one arrives (the `/commands/<n>/wait` shape).
    /// One parked request replaces a foreman polling `/api/sessions` for every
    /// crew session. Read-only, so any grade: seeing what an agent is doing is
    /// observation.
    ///
    /// Every answer carries the daemon's `epoch`. A `since` from another epoch
    /// (the caller says so with `epoch=`, or the seq is past this daemon's
    /// head) answers `pruned: true` with this epoch's events from its
    /// `daemon.started` on, so a foreman learns of a restart from the feed it
    /// is already parked on, never from a connection error.
    private func serveEvents(head: HTTPRequestHead, context: ChannelHandlerContext) {
        let since = DaemonServer.queryValue("since", fromRequestURI: head.uri)
            .flatMap(UInt64.init) ?? 0
        let epoch = DaemonServer.queryValue("epoch", fromRequestURI: head.uri)
            .flatMap { $0.isEmpty ? nil : $0 }
        let session = DaemonServer.queryValue("session", fromRequestURI: head.uri)
            .flatMap(UUID.init(uuidString:))
        let requested = DaemonServer.queryValue("timeout", fromRequestURI: head.uri)
            .flatMap(Int.init) ?? KittermConstants.eventWaitDefaultSeconds
        let timeout = max(1, min(requested, KittermConstants.eventWaitMaxSeconds))

        let loop = context.eventLoop
        let boundContext = NIOLoopBound(context, eventLoop: loop)
        // Read-or-park in one lock acquisition, so an event landing between
        // "nothing yet" and "park me" cannot be missed.
        let waiterID: UInt64
        let future: EventLoopFuture<Void>
        switch eventLog.poll(since: since, epoch: epoch, session: session, on: loop) {
        case .ready(let events, let next, let pruned):
            writeEvents(
                (events, next, pruned),
                context: context, version: head.version, keepAlive: head.isKeepAlive
            )
            return
        case .tooManyWaiters:
            writeJSON(
                status: .serviceUnavailable,
                body: #"{"ok":false,"error":"too many event waiters"}"#,
                context: context, version: head.version, keepAlive: false
            )
            return
        case .waiting(let id, let parked):
            waiterID = id
            future = parked
        }
        let answered = NIOLoopBoundBox(false, eventLoop: loop)
        let answer: @Sendable (Bool) -> Void = { timedOut in
            guard !answered.value else { return }
            answered.value = true
            if timedOut { self.eventLog.expire(id: waiterID) }
            // Re-read whatever the wake found (empty on a pure timeout, which
            // is a fine answer — the caller polls again with the same cursor).
            let snapshot = self.eventLog.snapshot(since: since, epoch: epoch, session: session)
            self.writeEvents(
                snapshot,
                context: boundContext.value,
                version: head.version,
                keepAlive: head.isKeepAlive
            )
        }
        let timeoutTask = loop.scheduleTask(in: .seconds(Int64(timeout))) { answer(true) }
        future.whenComplete { _ in
            timeoutTask.cancel()
            answer(false)
        }
    }

    private func writeEvents(
        _ snapshot: (events: [DaemonEvent], next: UInt64, pruned: Bool),
        context: ChannelHandlerContext,
        version: HTTPVersion,
        keepAlive: Bool
    ) {
        let payload: [String: Any] = [
            "ok": true,
            "epoch": eventLog.epoch,
            "events": snapshot.events.map { $0.asJSON() },
            "next": snapshot.next,
            "pruned": snapshot.pruned,
        ]
        let body = (try? JSONSerialization.data(withJSONObject: payload))
            .flatMap { String(data: $0, encoding: .utf8) }
            ?? #"{"ok":false,"error":"encoding failed"}"#
        writeJSON(status: .ok, body: body, context: context, version: version, keepAlive: keepAlive)
    }

    /// Publish a hook-driven status transition to the event feed, so a foreman
    /// parked on `/api/events` wakes the moment a crew agent needs it or
    /// finishes — not on the next 2s poll. Called only when the session says
    /// the report changed (`recordAgentStatus` returns true): a foreman that
    /// blocks on the feed reads one event per transition, never one per tool
    /// call.
    private func emitAgentStatus(
        _ sessionID: UUID, session: PtySession, report: AgentReport, message: String?, ownJobs: Int = 0
    ) {
        var data = ["status": report.rawValue]
        if let message { data["message"] = message }
        if ownJobs > 0 { data["ownJobs"] = String(ownJobs) }
        eventLog.append(type: "agent.status", session: sessionID, data: data)
        observePush(sessionID, session: session, reason: message)
    }

    /// Hand the push notifier the session's state as the row would show it
    /// now. Called on the loop wherever this handler changes the evidence
    /// the merge rule reads: a hook transition, a held approval, its answer.
    /// The merge is the row's own, so the notifier and the fleet view can
    /// never disagree about what state a session entered; `approvals` is
    /// loop-confined, and so is every caller.
    private func observePush(_ sessionID: UUID, session: PtySession, reason: String?) {
        guard let pushNotifier else { return }
        let pending = approvals.snapshot().contains { $0.sessionID == sessionID }
        let state = MergedSessionState.merge(
            derived: DerivedSessionState.derive(from: session.marksSnapshot()),
            agent: session.agentStatus,
            pendingApproval: pending,
            exited: !session.isRunning
        )
        pushNotifier.observe(sessionID, state: state, reason: reason)
    }

    /// `POST /api/sessions/<id>/events` — a crew agent posts a structured note
    /// ("plan ready for review"). The counterpart to `/api/hooks`: an agent
    /// *reporting*, not driving, so full grade without `--agent-control`. The
    /// note lands as a `note` event and, in a foreman loop, wakes the parked
    /// `/api/events`. A note whose first line starts with `PROGRESS ` or
    /// `DONE ` follows a push, so it nudges the pull request cache of the
    /// session's repository (`PullNudger.noted`).
    private func serveNote(
        path: String,
        body: Data,
        bodyOverflow: Bool,
        grade: TokenGrade,
        head: HTTPRequestHead,
        context: ChannelHandlerContext
    ) {
        guard grade == .full else {
            writeJSON(
                status: .forbidden,
                body: #"{"ok":false,"error":"watch-only token"}"#,
                context: context, version: head.version, keepAlive: false
            )
            return
        }
        let components = path.split(separator: "/")
        // ["api", "sessions", "<uuid>", "events"]
        guard components.count == 4, let id = UUID(uuidString: String(components[2])) else {
            notFound(context: context, version: head.version)
            return
        }
        if bodyOverflow {
            writeJSON(
                status: .payloadTooLarge,
                body: #"{"ok":false,"error":"body too large"}"#,
                context: context, version: head.version, keepAlive: false
            )
            return
        }
        guard let json = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any],
              let message = json["message"] as? String, !message.isEmpty
        else {
            badRequest("body must be {message: string}", head: head, context: context)
            return
        }
        var data = ["message": String(message.prefix(KittermConstants.maxEventNoteLength))]
        if let extra = json["data"] as? [String: Any] {
            for (key, value) in extra where value is String {
                data[key] = (value as? String).map { String($0.prefix(KittermConstants.maxEventNoteLength)) }
            }
        }
        let promise = context.eventLoop.makePromise(of: PtySession?.self)
        promise.completeWithTask { await self.registry.session(id) }
        promise.futureResult.whenComplete { result in
            guard let session = (try? result.get()) ?? nil else {
                self.writeJSON(
                    status: .notFound,
                    body: #"{"ok":false,"error":"no such session"}"#,
                    context: context, version: head.version, keepAlive: false
                )
                return
            }
            self.eventLog.append(type: "note", session: id, data: data)
            self.pullNudger?.noted(in: session, message: message)
            self.writeJSON(
                status: .ok,
                body: #"{"ok":true}"#,
                context: context, version: head.version, keepAlive: head.isKeepAlive
            )
        }
    }

    // MARK: - Push subscriptions

    /// `GET /api/push/vapid` answers the daemon's VAPID public key, the
    /// `applicationServerKey` a page hands `pushManager.subscribe`.
    ///
    /// Full grade only, like the subscription routes, and not because the
    /// key is a secret: it is not, it rides in the `k=` of every message the
    /// daemon sends and the push service hands it to any browser that asks.
    /// The gate is the feature's boundary. `goal.md` excludes a watch client
    /// from push entirely, and its `POST /api/push/subscriptions` answers
    /// 403, so a key it could fetch would only let its page build a
    /// subscription the daemon then refuses. One grade at the first step
    /// means the page learns "not for you" before it asks the browser for
    /// permission, which the browser grants once per origin and cannot take
    /// back on the page's behalf.
    private func servePushKey(grade: TokenGrade, head: HTTPRequestHead, context: ChannelHandlerContext) {
        guard grade == .full else {
            writeJSON(
                status: .forbidden,
                body: #"{"ok":false,"error":"watch-only token"}"#,
                context: context, version: head.version, keepAlive: false
            )
            return
        }
        guard let vapidKeys else {
            writeJSON(
                status: .serviceUnavailable,
                body: #"{"ok":false,"error":"no VAPID key"}"#,
                context: context, version: head.version, keepAlive: false
            )
            return
        }
        writeJSON(
            status: .ok,
            body: #"{"ok":true,"publicKey":"\#(vapidKeys.publicKeyBase64URL)"}"#,
            context: context, version: head.version, keepAlive: head.isKeepAlive
        )
    }

    /// `POST /api/push/subscriptions` stores a browser's Web Push
    /// subscription; `DELETE` forgets one. The body is the browser's own
    /// `PushSubscription.toJSON()` for a post, and `{endpoint}` for a delete.
    ///
    /// Full grade only, and never `--agent-control`: a person is registering
    /// their own phone, and a watch token exists to withhold the answer, so
    /// it does not get the question either. A post answers 201 when the
    /// endpoint is new and 200 when it replaced the keys of a stored one, so
    /// a page that posts on every load is never told it did something wrong.
    /// The store's write runs on its own queue, off the loop.
    private func servePushSubscription(
        method: HTTPMethod,
        body: Data,
        bodyOverflow: Bool,
        grade: TokenGrade,
        head: HTTPRequestHead,
        context: ChannelHandlerContext
    ) {
        guard grade == .full else {
            writeJSON(
                status: .forbidden,
                body: #"{"ok":false,"error":"watch-only token"}"#,
                context: context, version: head.version, keepAlive: false
            )
            return
        }
        guard let store = pushSubscriptions else {
            writeJSON(
                status: .serviceUnavailable,
                body: #"{"ok":false,"error":"no subscription store"}"#,
                context: context, version: head.version, keepAlive: false
            )
            return
        }
        if bodyOverflow {
            writeJSON(
                status: .payloadTooLarge,
                body: #"{"ok":false,"error":"body too large"}"#,
                context: context, version: head.version, keepAlive: false
            )
            return
        }
        guard let json = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any] else {
            badRequest("body must be a JSON object", head: head, context: context)
            return
        }
        // What the store does, decided after the body is valid so a 400
        // never leaves a promise behind. The queue's closure is `@Sendable`,
        // so this one must be too; its captures (the store, a parsed
        // subscription, an endpoint string) all are.
        let change: @Sendable () -> (HTTPResponseStatus, String)
        switch method {
        case .POST:
            let subscription: PushSubscription
            switch PushSubscription.parse(json) {
            case .success(let parsed): subscription = parsed
            case .failure(let invalid):
                badRequest(invalid.reason, head: head, context: context)
                return
            }
            change = {
                switch store.upsert(subscription) {
                case .created:
                    return (.created, #"{"ok":true,"created":true,"count":\#(store.count)}"#)
                case .updated:
                    return (.ok, #"{"ok":true,"created":false,"count":\#(store.count)}"#)
                case .full:
                    return (
                        .serviceUnavailable,
                        #"{"ok":false,"error":"too many subscriptions (max \#(PushSubscriptionStore.maxSubscriptions))"}"#
                    )
                }
            }
        default:
            guard let endpoint = json["endpoint"] as? String, !endpoint.isEmpty else {
                badRequest("body must be {endpoint: string}", head: head, context: context)
                return
            }
            change = {
                store.remove(endpoint: endpoint)
                    ? (.ok, #"{"ok":true,"count":\#(store.count)}"#)
                    : (.notFound, #"{"ok":false,"error":"no such subscription"}"#)
            }
        }
        let loop = context.eventLoop
        let bound = NIOLoopBound(context, eventLoop: loop)
        let promise = loop.makePromise(of: (HTTPResponseStatus, String).self)
        PushSubscriptionStore.queue.async { promise.succeed(change()) }
        promise.futureResult.whenSuccess { status, body in
            let ok = status == .ok || status == .created
            self.writeJSON(
                status: status, body: body,
                context: bound.value, version: head.version, keepAlive: ok && head.isKeepAlive
            )
        }
    }

    // MARK: - Agent hooks and approvals

    /// Receive a Claude Code hook event.
    ///
    /// Configured as `"type": "http"` in settings.json, so the agent POSTs the
    /// event here and reads its verdict from *this response body* — status
    /// codes cannot block a tool call, only the JSON can. `PermissionRequest`
    /// is the held event — it fires only when a dialog would show;
    /// `PreToolUse`, `Notification` and `Stop` are informational and answered
    /// at once.
    ///
    /// Anything unrecognised answers 200 with an empty object, so an
    /// over-broad hook config costs nothing and a schema change degrades to
    /// "no opinion" rather than to a wedged agent.
    ///
    /// An agent killed mid-prompt leaves its question listed until the hold
    /// expires: NIO keeps the channel open while a response is outstanding, so
    /// neither `channelInactive` nor `closeFuture` fires (measured, not
    /// assumed). Deciding a dead one is harmless — it answers 404, which the
    /// fleet view treats as "too late" — so the hold's own deadline is left to
    /// clean it up rather than adding a handler ahead of the HTTP pipeline.
    private func serveHook(
        body: Data,
        bodyOverflow: Bool,
        grade: TokenGrade,
        head: HTTPRequestHead,
        context: ChannelHandlerContext
    ) {
        // Full grade only. The hook config URL is always loopback (the agent
        // runs on the daemon's own machine), so this refuses nothing real —
        // but once these events drive a status the fleet view trusts, an
        // ungated route would let a watch caller spoof "completed" on any
        // session.
        guard grade == .full else {
            writeJSON(
                status: .forbidden,
                body: #"{"ok":false,"error":"watch-only token"}"#,
                context: context, version: head.version, keepAlive: false
            )
            return
        }
        guard !bodyOverflow else {
            writeJSON(
                status: .payloadTooLarge,
                body: #"{"ok":false,"error":"hook payload too large"}"#,
                context: context, version: head.version, keepAlive: false
            )
            return
        }
        let event = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any]
        let name = (event?["hook_event_name"] as? String) ?? (event?["hookEventName"] as? String)

        // Which pane asked. The daemon exports KITTERM_SESSION_ID into every
        // shell it spawns; the hook config carries it back in this header.
        let sessionID = head.headers.first(name: "x-kitterm-session")
            .flatMap(UUID.init(uuidString:))

        // Every hook, blocking or not, names the Claude Code session it came
        // from, where its transcript is, and where that session works.
        let join = AgentJoin.parse(event)
        let hookCwd = AgentJoin.hookCwd(event)

        // The status a hook reports lives on the session (its lifetime is the
        // session's), so resolve it first; the rest runs back on this loop.
        // The join is judged and recorded in the same task: telling a
        // stranger's hook from the pane's own can resolve a project, which
        // the loop never does. Stored, never opened.
        let lookupLoop = context.eventLoop
        let lookupContext = NIOLoopBound(context, eventLoop: lookupLoop)
        let lookup = lookupLoop.makePromise(of: (PtySession?, AgentJoinAdmission).self)
        lookup.completeWithTask {
            guard let sessionID, let session = await self.registry.session(sessionID) else {
                return (nil, .accepted)
            }
            return (session, join.map { session.admitAgentJoin($0, cwd: hookCwd) } ?? .accepted)
        }
        lookup.futureResult.whenComplete { result in
            let (session, admission) = (try? result.get()) ?? (nil, .accepted)
            if case .refused(let first) = admission {
                self.refuseStrangerHook(
                    sessionID: sessionID, join: join, cwd: hookCwd, first: first,
                    head: head, context: lookupContext.value
                )
                return
            }
            self.handleHookEvent(
                name: name,
                event: event,
                sessionID: sessionID,
                session: session,
                head: head,
                context: lookupContext.value
            )
        }
    }

    /// Answer a hook the pane it names refused (`PtySession.admitAgentJoin`):
    /// a process that inherited the pane's `KITTERM_SESSION_ID` hosts a
    /// conversation from another project (issue #181). Nothing is recorded
    /// on the pane and nothing is held, a `PermissionRequest` included: the
    /// answer is the `{}` an unknown event gets, at once, so the agent shows
    /// its own dialog. The feed hears `agent.join-mismatch` once per refused
    /// Claude Code session per pane, with what the hook claimed.
    private func refuseStrangerHook(
        sessionID: UUID?,
        join: AgentJoin?,
        cwd: String?,
        first: Bool,
        head: HTTPRequestHead,
        context: ChannelHandlerContext
    ) {
        if first, let sessionID, let join, let cwd {
            eventLog.append(
                type: "agent.join-mismatch",
                session: sessionID,
                data: ["sessionId": join.sessionID, "cwd": cwd, "transcript": join.transcriptPath]
            )
        }
        writeJSON(
            status: .ok, body: "{}",
            context: context, version: head.version, keepAlive: head.isKeepAlive
        )
    }

    /// The hook, once its session is known and its join is on the session
    /// (`serveHook`). Non-blocking events record and answer `{}`;
    /// `PermissionRequest` holds for a human.
    private func handleHookEvent(
        name: String?,
        event: [String: Any]?,
        sessionID: UUID?,
        session: PtySession?,
        head: HTTPRequestHead,
        context: ChannelHandlerContext
    ) {
        guard name == "PermissionRequest" else {
            // A non-blocking event: record what it says about the agent, then
            // answer `{}` at once because nothing waits on it. `PreToolUse`
            // is the `working` edge — the agent is about to run a tool, which
            // clears a stale "needs input"; it fires for every tool call,
            // allowed or not, which is exactly why it must never be the held
            // one. `Notification` means the agent wants the human; `Stop`
            // means its turn finished. Anything else is noted by neither — an
            // unknown event degrades to "no opinion", as it always did.
            //
            // Every hook is recorded on the session (fresh evidence for the
            // merge rule), but the feed hears only a transition: a `working`
            // after a `working` is silent, so the per-tool-call `PreToolUse`
            // stream does not wake a foreman once per call.
            if let sessionID, let session {
                switch name {
                case "PreToolUse", "PreInvocation", "BeforeTool", "BeforeAgent":
                    if session.recordAgentStatus(.working, message: nil) {
                        emitAgentStatus(sessionID, session: session, report: .working, message: nil)
                    }
                case "Notification":
                    // The idle notice after a turn that ended with a job of
                    // its own still running is not a request for the human.
                    // Dropped, so the report stays `completed`.
                    if AgentStatus.isIdleNotice(event), session.agentStatus?.endedWithOwnJob == true {
                        break
                    }
                    let rawMessage = event?["message"] as? String
                    let fallback = (event?["notification_type"] as? String) == "ToolPermission"
                        ? "Tool permission needed"
                        : nil
                    let text = (rawMessage?.isEmpty == false ? rawMessage : fallback)
                    let message = text.map { String($0.prefix(KittermConstants.maxSessionNoteLength)) }
                    if session.recordAgentStatus(.needsInput, message: message) {
                        emitAgentStatus(sessionID, session: session, report: .needsInput, message: message)
                    }
                case "Stop", "AfterAgent":
                    // Antigravity's Stop hook sets `fullyIdle: false` when
                    // background commands are still running; only mark the
                    // session completed once it is idle. Claude Code's Stop
                    // sends `background_tasks` and records `completed` with
                    // the count in `ownJobs`.
                    guard (event?["fullyIdle"] as? Bool) != false else { break }
                    let ownJobs = AgentStatus.runningJobs(in: event)
                    if session.recordAgentStatus(.completed, message: nil, ownJobs: ownJobs) {
                        emitAgentStatus(
                            sessionID, session: session, report: .completed, message: nil, ownJobs: ownJobs
                        )
                    }
                default:
                    break
                }
            }
            let isAgyHook = event?["hookEventName"] is String
            let responseBody = (isAgyHook && (name == "PreToolUse" || name == "Stop"))
                ? #"{"decision":"allow"}"#
                : "{}"
            writeJSON(
                status: .ok, body: responseBody,
                context: context, version: head.version, keepAlive: head.isKeepAlive
            )
            return
        }

        let toolName = event?["tool_name"] as? String ?? "unknown"
        let toolInput = (event?["tool_input"] as? [String: Any])
            .flatMap { try? JSONSerialization.data(withJSONObject: $0) }
            .map { String(decoding: $0, as: UTF8.self) } ?? "{}"

        // Claude would show a permission dialog now. It only fires for a tool
        // the session would actually have asked about — an auto-allowed one
        // never gets here — so the hold below slows nothing that would not
        // have waited on a human anyway. It never fires in `claude -p`, which
        // refuses instead of asking; a non-interactive crew wants
        // `--dangerously-skip-permissions` or `--allowedTools`, not a hold.
        let requested = DaemonServer.queryValue("timeout", fromRequestURI: head.uri)
            .flatMap(Int.init) ?? KittermConstants.approvalHoldDefaultSeconds
        let hold = max(1, min(requested, KittermConstants.approvalHoldMaxSeconds))

        let loop = context.eventLoop
        let boundContext = NIOLoopBound(context, eventLoop: loop)
        let (id, decision) = approvals.register(
            sessionID: sessionID,
            toolName: toolName,
            toolInput: toolInput,
            on: loop
        )
        // A tool call is now blocked on a human — wake anyone parked on the
        // feed so "needs approval" reaches a foreman at once.
        if let sessionID {
            eventLog.append(
                type: "approval.pending",
                session: sessionID,
                data: ["tool": toolName]
            )
            // The session is `needs-approval` now, whatever it said before.
            if let session { observePush(sessionID, session: session, reason: toolName) }
        }
        // The store is the mutual exclusion: resolve and expire both remove the
        // entry first, so exactly one of them completes the promise.
        let timeoutTask = loop.scheduleTask(in: .seconds(Int64(hold))) {
            self.approvals.expire(id: id)
        }
        decision.whenComplete { result in
            timeoutTask.cancel()
            let context = boundContext.value
            let verdict = (try? result.get()) ?? nil
            // Answered or expired, the entry is out of the store: the session
            // has left `needs-approval`, and the notifier must hear that so
            // the next held call is a transition again.
            if let sessionID, let session { self.observePush(sessionID, session: session, reason: nil) }
            self.writeJSON(
                status: .ok,
                body: Self.hookResponse(for: verdict),
                context: context, version: head.version, keepAlive: head.isKeepAlive
            )
        }
    }

    /// The verdict in the shape Claude Code reads for `PermissionRequest`
    /// (`hookSpecificOutput.decision {behavior, message}` — verified against
    /// 2.1.260: allow ran the tool, deny refused it with the message shown).
    /// No decision is an empty object on purpose: the agent then shows its own
    /// dialog in its pane, which is what should happen when nobody answered.
    static func hookResponse(for decision: ApprovalStore.Decision?) -> String {
        guard let decision else { return "{}" }
        var verdict: [String: Any]
        switch decision {
        case .allow:
            verdict = ["behavior": "allow"]
        case .deny(let why):
            verdict = ["behavior": "deny"]
            // Shown to the agent verbatim, so a reason is worth writing.
            if let why, !why.isEmpty { verdict["message"] = why }
        }
        let specific: [String: Any] = [
            "hookEventName": "PermissionRequest",
            "decision": verdict,
        ]
        let payload: [String: Any] = ["hookSpecificOutput": specific]
        return (try? JSONSerialization.data(withJSONObject: payload))
            .map { String(decoding: $0, as: UTF8.self) } ?? "{}"
    }

    /// Everything waiting on a human, for the fleet view.
    private func serveApprovals(head: HTTPRequestHead, context: ChannelHandlerContext) {
        let items: [[String: Any]] = approvals.snapshot().map { pending in
            var item: [String: Any] = [
                "id": pending.id,
                "tool": pending.toolName,
                "input": pending.toolInput,
                "waitingMs": Int(Date().timeIntervalSince(pending.createdAt) * 1000),
            ]
            if let sessionID = pending.sessionID {
                item["session"] = sessionID.uuidString
            }
            return item
        }
        let text = (try? JSONSerialization.data(withJSONObject: ["ok": true, "approvals": items]))
            .map { String(decoding: $0, as: UTF8.self) } ?? #"{"ok":true,"approvals":[]}"#
        writeJSON(
            status: .ok, body: text,
            context: context, version: head.version, keepAlive: head.isKeepAlive
        )
    }

    /// Answer one. Full grade only — deciding for an agent is a human
    /// privilege, and a watch token exists precisely to withhold it.
    private func serveApprovalDecision(
        path: String,
        body: Data,
        grade: TokenGrade,
        head: HTTPRequestHead,
        context: ChannelHandlerContext
    ) {
        guard grade == .full else {
            writeJSON(
                status: .forbidden,
                body: #"{"ok":false,"error":"watch-only token"}"#,
                context: context, version: head.version, keepAlive: false
            )
            return
        }
        let components = path.split(separator: "/")
        // ["api", "approvals", "<id>"]
        guard components.count == 3 else {
            notFound(context: context, version: head.version)
            return
        }
        let id = String(components[2])
        let payload = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any]
        let reason = payload?["reason"] as? String
        let decision: ApprovalStore.Decision
        switch payload?["decision"] as? String {
        case "allow": decision = .allow(reason: reason)
        case "deny": decision = .deny(reason: reason)
        default:
            writeJSON(
                status: .badRequest,
                body: #"{"ok":false,"error":"decision must be \"allow\" or \"deny\""}"#,
                context: context, version: head.version, keepAlive: false
            )
            return
        }
        // The session behind this approval, read before it is resolved away, so
        // the resolved event can name it. Same loop, so no race.
        let approvalSession = approvals.snapshot().first { $0.id == id }?.sessionID
        guard approvals.resolve(id: id, decision: decision) else {
            // Unknown, already answered, or expired — indistinguishable from
            // out here, and all of them mean "too late".
            writeJSON(
                status: .notFound,
                body: #"{"ok":false,"error":"no such pending approval"}"#,
                context: context, version: head.version, keepAlive: false
            )
            return
        }
        let verdict: String
        switch decision {
        case .allow: verdict = "allow"
        case .deny: verdict = "deny"
        }
        eventLog.append(
            type: "approval.resolved",
            session: approvalSession,
            data: ["decision": verdict]
        )
        writeJSON(
            status: .ok, body: #"{"ok":true}"#,
            context: context, version: head.version, keepAlive: head.isKeepAlive
        )
    }

    /// `POST /api/sessions/<uuid>/input` — write the request body verbatim to
    /// the shell's input, as if typed. The body is raw bytes: include your own
    /// newline to submit a command, send `\x03` for Ctrl-C, etc. Capped at
    /// `maxInputBytes`.
    ///
    /// A program that took the foreground gets the body in paced pieces
    /// (`PtySession.typeText`), because Claude Code drops the head of a paste
    /// that arrives faster than it reads; the shell gets it in one write.
    ///
    /// A body over `PtySession.canonicalLineBytes` is refused with 409 while
    /// the terminal is in canonical mode (ADR 0003): the kernel cuts a cooked
    /// line there, so a `sleep`, a program still starting, or a shell in a
    /// here-doc would take the head and lose the rest, and nothing the daemon
    /// writes can change that. The JSON names the reason and the program.
    /// `?force=1` types it anyway, for a caller that knows its reader.
    ///
    /// `?enter=1` presses Enter after the body, as whoever reads the terminal
    /// expects it: a line feed for the shell, a settled carriage return for a
    /// program that took the foreground (`PtySession.typeLine`). A caller
    /// that types into an interactive `claude` needs this — its prompt keeps
    /// a bare `\n` as text — and a foreman cannot tell from outside what is
    /// reading. The body may be empty then: Enter alone answers a dialog.
    ///
    /// This is the one write route. It is off unless the daemon was started
    /// with `--agent-control`, and even then sits behind the same access policy
    /// as every other route — a caller the policy admits can drive any shell as
    /// the invoking user. Input interleaves with whatever a human controller is
    /// typing; there is no separate role.
    private func serveInput(
        path: String,
        body: Data,
        bodyOverflow: Bool,
        grade: TokenGrade,
        head: HTTPRequestHead,
        context: ChannelHandlerContext
    ) {
        // The one write route: full grade only, on top of the opt-in flag.
        guard grade == .full else {
            writeJSON(
                status: .forbidden,
                body: #"{"ok":false,"error":"watch-only token"}"#,
                context: context, version: head.version, keepAlive: false
            )
            return
        }
        guard agentControl else {
            writeJSON(
                status: .forbidden,
                body: #"{"ok":false,"error":"agent control disabled; start the daemon with --agent-control"}"#,
                context: context, version: head.version, keepAlive: false
            )
            return
        }
        let components = path.split(separator: "/")
        // ["api", "sessions", "<uuid>", "input"]
        guard components.count == 4, let id = UUID(uuidString: String(components[2])) else {
            notFound(context: context, version: head.version)
            return
        }
        if bodyOverflow {
            writeJSON(
                status: .payloadTooLarge,
                body: #"{"ok":false,"error":"input exceeds \#(KittermConstants.maxInputBytes) bytes"}"#,
                context: context, version: head.version, keepAlive: false
            )
            return
        }
        func flag(_ name: String) -> Bool {
            DaemonServer.queryValue(name, fromRequestURI: head.uri)
                .map { $0 == "1" || $0 == "true" } ?? false
        }
        let pressEnter = flag("enter")
        let force = flag("force")
        guard !body.isEmpty || pressEnter else {
            writeJSON(
                status: .badRequest,
                body: #"{"ok":false,"error":"empty body"}"#,
                context: context, version: head.version, keepAlive: false
            )
            return
        }

        enum Outcome { case ok(Int); case noSession; case closed; case cooked(program: String?) }
        let promise = context.eventLoop.makePromise(of: Outcome.self)
        promise.completeWithTask {
            guard let session = await self.registry.session(id) else { return .noSession }
            if !force, body.count > PtySession.canonicalLineBytes, session.inputIsCanonical == true {
                return .cooked(program: session.foregroundProgram)
            }
            do {
                if pressEnter { return .ok(try await session.typeLine(body)) }
                session.noteSubmittedCommand(body)
                try await session.typeText(body)
                return .ok(body.count)
            } catch {
                return .closed
            }
        }
        promise.futureResult.whenComplete { result in
            switch (try? result.get()) ?? .closed {
            case .ok(let count):
                self.writeJSON(
                    status: .ok,
                    body: #"{"ok":true,"bytes":\#(count)}"#,
                    context: context, version: head.version, keepAlive: head.isKeepAlive
                )
            case .noSession:
                self.writeJSON(
                    status: .notFound,
                    body: #"{"ok":false,"error":"no such session"}"#,
                    context: context, version: head.version, keepAlive: false
                )
            case .closed:
                self.writeJSON(
                    status: .conflict,
                    body: #"{"ok":false,"error":"session closed"}"#,
                    context: context, version: head.version, keepAlive: false
                )
            case .cooked(let program):
                self.writeJSON(
                    status: .conflict,
                    body: Self.cookedReaderBody(program: program, bytes: body.count),
                    context: context, version: head.version, keepAlive: false
                )
            }
        }
    }

    /// The 409 for a body a cooked reader would cut. The text is what a
    /// foreman reads through `send_input`, so it says what to do; the fields
    /// say the same for a program.
    static func cookedReaderBody(program: String?, bytes: Int) -> String {
        let limit = PtySession.canonicalLineBytes
        let reader = program.map { "`\($0)`" } ?? "the shell"
        let error =
            "cooked reader: \(reader) holds the terminal in canonical mode, which keeps \(limit) bytes "
            + "of a line and drops the rest, so a \(bytes)-byte body would not arrive whole. "
            + "Read the screen and wait for the program to take raw mode (an interactive claude does), "
            + "or type it anyway with ?force=1 (send_input force:true)."
        var fields: [String: Any] = [
            "ok": false,
            "error": error,
            "reason": "cooked",
            "limit": limit,
            "bytes": bytes,
        ]
        fields["foregroundProgram"] = program ?? NSNull()
        let data = (try? JSONSerialization.data(withJSONObject: fields, options: [.sortedKeys])) ?? Data()
        return String(decoding: data, as: UTF8.self)
    }

    /// Shared 404 JSON.
    private func notFound(context: ChannelHandlerContext, version: HTTPVersion) {
        writeJSON(
            status: .notFound,
            body: #"{"ok":false,"error":"not found"}"#,
            context: context, version: version, keepAlive: false
        )
    }

    /// `GET /api/profiles` — the user's named session profiles, so the fleet
    /// page can offer one-click "new session as <profile>" launchers. Same
    /// trust boundary as the session list: the file is the caller's own config
    /// (commands included), and the policy already gates who may ask.
    ///
    /// Synchronous read of a tiny local file on the event loop — the same
    /// class of I/O as static file serving, and only on explicit request.
    private func serveProfiles(head: HTTPRequestHead, context: ChannelHandlerContext) {
        let items: [[String: Any]] = SessionProfiles.load().map { profile in
            var item: [String: Any] = [
                "name": profile.name,
                "command": profile.command,
            ]
            if let cwd = profile.cwd { item["cwd"] = cwd }
            return item
        }
        let body: String
        if let data = try? JSONSerialization.data(withJSONObject: ["ok": true, "profiles": items]),
           let text = String(data: data, encoding: .utf8) {
            body = text
        } else {
            body = #"{"ok":false,"error":"encoding failed"}"#
        }
        writeJSON(
            status: .ok,
            body: body,
            context: context,
            version: head.version,
            keepAlive: head.isKeepAlive
        )
    }

    private static func markKindName(_ kind: MarkKind) -> String {
        switch kind {
        case .promptStart: return "promptStart"
        case .commandStart: return "commandStart"
        case .preExec: return "preExec"
        case .commandEnd: return "commandEnd"
        }
    }

    private func serveStatic(
        path: String,
        head: HTTPRequestHead,
        context: ChannelHandlerContext,
        authCookie: String? = nil,
        secureCookie: Bool = false
    ) {
        guard let root = staticRoot else {
            writeJSON(
                status: .notFound,
                body: #"{"ok":false,"error":"web client not built; run pnpm build in Web/terminal"}"#,
                context: context,
                version: head.version,
                keepAlive: false
            )
            return
        }
        guard !StaticFileServer.isPrecompressedSibling(path),
              let file = StaticFileServer.file(for: path, root: root)
        else {
            notFoundStatic(head: head, context: context)
            return
        }

        // One file read, as before: the sibling the build wrote, when the
        // request accepts its coding, in place of the original. A bundle
        // with no sibling (a dev checkout, an old build) answers the original.
        let compressible = StaticFileServer.isCompressible(file.url.pathExtension)
        var coding: StaticFileServer.ContentCoding?
        var body: Data?
        if compressible {
            for candidate in StaticFileServer.acceptedCodings(head.headers["accept-encoding"]) {
                let sibling = file.url.appendingPathExtension(candidate.fileExtension)
                if let data = try? Data(contentsOf: sibling) {
                    coding = candidate
                    body = data
                    break
                }
            }
        }
        guard let data = body ?? (try? Data(contentsOf: file.url)) else {
            notFoundStatic(head: head, context: context)
            return
        }

        var headers = HTTPHeaders()
        if compressible {
            headers.add(name: "Vary", value: "Accept-Encoding")
        }
        // The cookie carries exactly the token that was presented — a watch
        // token must never be upgraded to the control cookie.
        if let authCookie {
            headers.add(
                name: "Set-Cookie",
                value: AccessPolicy.setCookieHeaderValue(for: authCookie, secure: secureCookie)
            )
        }
        if StaticFileServer.isHashedAsset(file.url, root: root) {
            // The name is a hash of the content: a year, and no revalidation.
            headers.add(name: "Cache-Control", value: "public, max-age=31536000, immutable")
        } else {
            // A page, the worker, the manifest, an icon: the name stays and
            // the content changes with a build, so the browser asks each
            // time and a 304 costs no body. The tag covers the bytes sent,
            // so each coding has its own tag.
            let etag = "\"\(Self.fnv1a(data))\""
            headers.add(name: "Cache-Control", value: "no-cache")
            headers.add(name: "ETag", value: etag)
            if Self.ifNoneMatch(head.headers, names: etag) {
                writeBytes(status: .notModified, headers: headers, data: Data(),
                           context: context, version: head.version, keepAlive: head.isKeepAlive)
                return
            }
        }
        headers.add(name: "Content-Type", value: file.contentType)
        if let coding {
            headers.add(name: "Content-Encoding", value: coding.rawValue)
        }
        writeBytes(status: .ok, headers: headers, data: data,
                   context: context, version: head.version, keepAlive: head.isKeepAlive)
    }

    private func notFoundStatic(head: HTTPRequestHead, context: ChannelHandlerContext) {
        writeJSON(
            status: .notFound,
            body: #"{"ok":false,"error":"not found"}"#,
            context: context,
            version: head.version,
            keepAlive: false
        )
    }

    private func uriPath(_ uri: String) -> String {
        if let q = uri.firstIndex(of: "?") {
            return String(uri[..<q])
        }
        return uri
    }

    /// True when the client asked for a page rather than data — i.e. a browser
    /// navigation. Anything else (fetch, curl, the fleet page's polling) keeps
    /// the JSON error it has always had.
    static func wantsHTML(_ headers: HTTPHeaders) -> Bool {
        headers["accept"].contains { $0.contains("text/html") }
    }

    /// The 403 page: one field, submitted as a plain GET so the token arrives
    /// as `?token=` on the next request and the normal path sets the cookie.
    /// No script, because this page is what a locked-out client sees and it has
    /// to work before anything else does.
    static func tokenPromptPage(reason: String) -> String {
        """
        <!doctype html>
        <html lang="en"><head><meta charset="utf-8">
        <meta name="viewport" content="width=device-width, initial-scale=1, viewport-fit=cover">
        <title>kitterm — token required</title>
        <style>
          :root { color-scheme: dark }
          body { margin:0; min-height:100vh; display:flex; align-items:center;
                 justify-content:center; padding:24px;
                 background:#0d1117; color:#e6edf3;
                 font:16px/1.5 system-ui,-apple-system,sans-serif }
          main { width:min(100%,360px) }
          h1 { margin:0 0 6px; font-size:19px; font-weight:600 }
          p { margin:0 0 18px; color:#8b97a6; font-size:14px }
          form { display:flex; flex-direction:column; gap:10px }
          input { width:100%; box-sizing:border-box; padding:11px 12px;
                  border:1px solid #2b3440; border-radius:8px;
                  background:#161b22; color:#e6edf3;
                  /* 16px or iOS zooms the page when the field takes focus. */
                  font:16px/1.4 ui-monospace,SFMono-Regular,Menlo,monospace }
          input:focus { outline:none; border-color:#58a6ff }
          button { padding:12px; border:0; border-radius:8px;
                   background:#58a6ff; color:#fff; font:600 15px/1 system-ui;
                   cursor:pointer }
        </style></head>
        <body><main>
          <h1>kitterm needs a token</h1>
          <p>\(escapeHTML(reason)). Paste an access token to continue &#8212; this device will stay signed in.</p>
          <form method="get" action="/">
            <input name="token" type="password" inputmode="text" autocomplete="off"
                   autocorrect="off" autocapitalize="off" spellcheck="false"
                   placeholder="access token" aria-label="Access token" autofocus>
            <button type="submit">Continue</button>
          </form>
        </main></body></html>
        """
    }

    /// Minimal escaping for the one interpolated string above.
    static func escapeHTML(_ text: String) -> String {
        text.replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
            .replacingOccurrences(of: "\"", with: "&quot;")
    }

    private func writeHTML(
        status: HTTPResponseStatus,
        body: String,
        context: ChannelHandlerContext,
        version: HTTPVersion
    ) {
        var headers = HTTPHeaders()
        headers.add(name: "Content-Type", value: "text/html; charset=utf-8")
        headers.add(name: "Content-Length", value: String(body.utf8.count))
        headers.add(name: "Cache-Control", value: "no-store")
        headers.add(name: "Connection", value: "close")
        context.write(wrapOutboundOut(.head(HTTPResponseHead(
            version: version, status: status, headers: headers
        ))), promise: nil)
        var buffer = context.channel.allocator.buffer(capacity: body.utf8.count)
        buffer.writeString(body)
        context.write(wrapOutboundOut(.body(.byteBuffer(buffer))), promise: nil)
        context.writeAndFlush(wrapOutboundOut(.end(nil))).whenComplete { _ in
            context.close(promise: nil)
        }
    }

    /// Does each of these paths name anything?
    ///
    /// The client asks before it draws a path in output as a link, because a link
    /// that opens nothing is worse than plain text. It asks about a whole screen
    /// at once: a screen can name files in many directories, and confirming each
    /// through `/api/files` would ship those directories' contents across the wire
    /// just to underline a word.
    ///
    /// Same access story as the listing it sits beside — full grade, no allowlist,
    /// the OS decides what is visible — because this answers strictly less than
    /// the listing already does.
    private func serveFileStat(
        grade: TokenGrade,
        head: HTTPRequestHead,
        context: ChannelHandlerContext
    ) {
        guard grade == .full else {
            writeJSON(
                status: .forbidden,
                body: #"{"ok":false,"error":"watch-only token"}"#,
                context: context, version: head.version, keepAlive: false
            )
            return
        }
        // Repeated `path=` rather than one delimited value: a path may contain
        // any byte except NUL, so there is no separator left to split on.
        let requested = DaemonServer.queryValues("path", fromRequestURI: head.uri)
        guard !requested.isEmpty else {
            writeJSON(
                status: .badRequest,
                body: #"{"ok":false,"error":"no path given"}"#,
                context: context, version: head.version, keepAlive: false
            )
            return
        }
        let capped = Array(requested.prefix(KittermConstants.maxStatBatch))
        let sessionID = DaemonServer.queryValue("session", fromRequestURI: head.uri)
            .flatMap(UUID.init(uuidString:))

        let loop = context.eventLoop
        let boundContext = NIOLoopBound(context, eventLoop: loop)
        let promise = loop.makePromise(of: [FileBrowser.Stat].self)
        promise.completeWithTask {
            // Bound to a `let` before the hop: a `var` captured by the closure
            // below is a data race, and only the stricter toolchain says so.
            let cwd: String? = sessionID == nil
                ? nil
                : await self.registry.session(sessionID!)?.liveCwd
            // Off the event loop: a stat can block on a stalled mount, and the
            // loop is shared with every session's output.
            return await withCheckedContinuation { continuation in
                DispatchQueue.global(qos: .userInitiated).async {
                    continuation.resume(returning: FileBrowser.stat(capped, base: cwd))
                }
            }
        }
        promise.futureResult.whenComplete { result in
            let context = boundContext.value
            guard case .success(let stats) = result else {
                self.writeJSON(
                    status: .internalServerError,
                    body: #"{"ok":false,"error":"stat failed"}"#,
                    context: context, version: head.version, keepAlive: false
                )
                return
            }
            let payload: [String: Any] = [
                "ok": true,
                "paths": stats.map { stat -> [String: Any] in
                    var item: [String: Any] = ["path": stat.requested, "exists": stat.exists]
                    if stat.exists {
                        item["dir"] = stat.isDirectory
                        item["resolved"] = stat.resolved
                    }
                    return item
                },
            ]
            let text = (try? JSONSerialization.data(withJSONObject: payload))
                .flatMap { String(data: $0, encoding: .utf8) }
                ?? #"{"ok":false,"error":"encoding failed"}"#
            self.writeJSON(
                status: .ok, body: text, context: context,
                version: head.version, keepAlive: head.isKeepAlive
            )
        }
    }

    /// A file's bytes, for previewing what a path in output points at.
    ///
    /// Reading is not the risk: a full token can already type `cat`. The risk is
    /// the browser, because this is served from kitterm's own origin — a file
    /// returned as `text/html` or `image/svg+xml` would run its script against
    /// the auth cookie. `FilePreview` therefore never honours a file's own type,
    /// and the headers here say so a second time: nothing is sniffed, nothing
    /// may load, and anything unrecognised is a download rather than a render.
    private func serveFileContent(
        grade: TokenGrade,
        head: HTTPRequestHead,
        context: ChannelHandlerContext
    ) {
        guard grade == .full else {
            writeJSON(
                status: .forbidden,
                body: #"{"ok":false,"error":"watch-only token"}"#,
                context: context, version: head.version, keepAlive: false
            )
            return
        }
        guard let requested = DaemonServer.queryValue("path", fromRequestURI: head.uri) else {
            writeJSON(
                status: .badRequest,
                body: #"{"ok":false,"error":"no path given"}"#,
                context: context, version: head.version, keepAlive: false
            )
            return
        }
        let sessionID = DaemonServer.queryValue("session", fromRequestURI: head.uri)
            .flatMap(UUID.init(uuidString:))

        let loop = context.eventLoop
        let boundContext = NIOLoopBound(context, eventLoop: loop)
        let promise = loop.makePromise(of: FilePreview.Payload?.self)
        promise.completeWithTask {
            let cwd: String? = sessionID == nil
                ? nil
                : await self.registry.session(sessionID!)?.liveCwd
            let url = FileBrowser.resolve(requested, base: cwd)
            // Off the loop: reading a file blocks, and the loop carries every
            // session's output.
            return await withCheckedContinuation { continuation in
                DispatchQueue.global(qos: .userInitiated).async {
                    continuation.resume(returning: try? FilePreview.read(url))
                }
            }
        }
        promise.futureResult.whenComplete { result in
            let context = boundContext.value
            guard case .success(.some(let payload)) = result else {
                self.writeJSON(
                    status: .notFound,
                    body: #"{"ok":false,"error":"cannot read that file"}"#,
                    context: context, version: head.version, keepAlive: false
                )
                return
            }
            // The editor polls for an outside change with the tag it holds:
            // the same bytes answer 304 and nothing else, so a poll every
            // few seconds costs no body. A truncated read has no tag, so it
            // never matches.
            let etag = payload.truncated ? nil : FileEdit.etag(payload.data)
            if let etag, let given = head.headers["if-none-match"].first,
               FileEdit.matches(ifMatch: given, etag: etag) {
                var headers = HTTPHeaders()
                headers.add(name: "ETag", value: etag)
                headers.add(name: "Cache-Control", value: "no-store")
                self.writeBytes(status: .notModified, headers: headers, data: Data(),
                                context: context, version: head.version, keepAlive: head.isKeepAlive)
                return
            }
            var headers = HTTPHeaders()
            headers.add(name: "Content-Type", value: payload.contentType)
            // Never guess past what we chose, never let the response fetch
            // anything, and never let it be framed.
            headers.add(name: "X-Content-Type-Options", value: "nosniff")
            headers.add(name: "Content-Security-Policy", value: "default-src 'none'; sandbox")
            headers.add(name: "Cache-Control", value: "no-store")
            let safeName = FilePreview.headerSafeName(payload.filename)
            headers.add(
                name: "Content-Disposition",
                value: (payload.attachment ? "attachment" : "inline") + "; filename=\"\(safeName)\""
            )
            // Same truncation contract as the command-output route.
            headers.add(name: "X-Kitterm-Total-Bytes", value: "\(payload.totalBytes)")
            headers.add(name: "X-Kitterm-Truncated", value: payload.truncated ? "1" : "0")
            headers.add(name: "X-Kitterm-Kind", value: payload.kind)
            // The save's precondition: the tag of the whole file, so only a
            // read that saw every byte gets one. A truncated read sends none,
            // and the editor refuses to edit what it cannot save whole.
            if let etag {
                headers.add(name: "ETag", value: etag)
            }
            if let mode = payload.mode {
                headers.add(name: "X-Kitterm-Mode", value: String(mode, radix: 8))
            }
            self.writeBytes(status: .ok, headers: headers, data: payload.data,
                            context: context, version: head.version, keepAlive: head.isKeepAlive)
        }
    }

    /// `GET /api/files/project?path=<file>&session=<id>` — where a file sits
    /// for the editor page: the path resolved as the save route resolves it
    /// (lexically, `~` and the session's cwd), and the project that holds it
    /// by the save route's own rule (`FileEdit.jail`: the project of the
    /// parent's real path, the nearest checkout or registered root). Answers
    /// `{ok, path, kind, project {id, name, root, relative}}`, where `kind`
    /// is `file` or `directory` and `relative` is the file's path under the
    /// root as the walk sees it, or `{ok, path, kind}` alone for a file
    /// under no project, so the page says so and still shows the file. A
    /// directory (the folder form of `/edit`, round 7) is located by itself,
    /// `FileEdit.locateDirectory`, so a checkout's root is its own project
    /// with `relative` `""`. 404 when the parent directory does not exist. Full
    /// grade, like the listing; the resolution runs on the edit queue, off
    /// the loop, because `realpath` and the store's `.git` walk touch the
    /// disk.
    private func serveFileProject(
        grade: TokenGrade,
        head: HTTPRequestHead,
        context: ChannelHandlerContext
    ) {
        guard grade == .full else {
            writeJSON(
                status: .forbidden,
                body: #"{"ok":false,"error":"watch-only token"}"#,
                context: context, version: head.version, keepAlive: false
            )
            return
        }
        guard let requested = DaemonServer.queryValue("path", fromRequestURI: head.uri), !requested.isEmpty else {
            writeJSON(
                status: .badRequest,
                body: #"{"ok":false,"error":"no path given"}"#,
                context: context, version: head.version, keepAlive: false
            )
            return
        }
        let sessionID = DaemonServer.queryValue("session", fromRequestURI: head.uri)
            .flatMap(UUID.init(uuidString:))

        let loop = context.eventLoop
        let boundContext = NIOLoopBound(context, eventLoop: loop)
        let projects = self.projects
        let promise = loop.makePromise(of: (String, String, FileEdit.Located?)?.self)
        promise.completeWithTask {
            let cwd: String? = sessionID == nil
                ? nil
                : await self.registry.session(sessionID!)?.liveCwd
            let path = FileEdit.resolve(requested, base: cwd)
            return await withCheckedContinuation { continuation in
                FileEdit.queue.async {
                    // A directory is located by itself (the folder form of
                    // `/edit`, round 7); a file by its parent, as the save is.
                    if let directory = FileEdit.locateDirectory(path, projects: projects) {
                        continuation.resume(returning: (path, "directory", directory.project))
                        return
                    }
                    guard let located = FileEdit.locate(path, projects: projects) else {
                        continuation.resume(returning: nil)
                        return
                    }
                    continuation.resume(returning: (path, "file", located.project))
                }
            }
        }
        promise.futureResult.whenComplete { result in
            let context = boundContext.value
            guard case .success(.some((let path, let kind, let located))) = result else {
                self.writeJSON(
                    status: .notFound,
                    body: #"{"ok":false,"error":"no such directory"}"#,
                    context: context, version: head.version, keepAlive: false
                )
                return
            }
            var payload: [String: Any] = ["ok": true, "path": path, "kind": kind]
            if let located {
                payload["project"] = [
                    "id": located.id, "name": located.name, "root": located.root,
                    "relative": located.relative,
                ]
            }
            let text = (try? JSONSerialization.data(withJSONObject: payload))
                .flatMap { String(data: $0, encoding: .utf8) }
                ?? #"{"ok":false,"error":"encoding failed"}"#
            self.writeJSON(
                status: .ok, body: text, context: context,
                version: head.version, keepAlive: head.isKeepAlive
            )
        }
    }

    // MARK: - Git reads (`code-editor` round 5)

    /// The prelude of both git routes: full grade, a path, the session's
    /// cwd, the lexical resolution, then the repository on the resolve
    /// queue. `body` runs on the repository's own serial queue and answers
    /// through `answer` on the loop.
    private func withGitRepository(
        grade: TokenGrade, head: HTTPRequestHead, context: ChannelHandlerContext,
        body: @escaping @Sendable (GitRead, GitRead.Repository) -> Result<(Data, [String: String]), GitRead.Failure>
    ) {
        guard grade == .full else {
            writeJSON(
                status: .forbidden,
                body: #"{"ok":false,"error":"watch-only token"}"#,
                context: context, version: head.version, keepAlive: false
            )
            return
        }
        guard let gitRead else {
            writeJSON(
                status: .serviceUnavailable,
                body: #"{"ok":false,"error":"git reads unavailable"}"#,
                context: context, version: head.version, keepAlive: false
            )
            return
        }
        guard let requested = DaemonServer.queryValue("path", fromRequestURI: head.uri), !requested.isEmpty else {
            writeJSON(
                status: .badRequest,
                body: #"{"ok":false,"error":"no path given"}"#,
                context: context, version: head.version, keepAlive: false
            )
            return
        }
        let sessionID = DaemonServer.queryValue("session", fromRequestURI: head.uri)
            .flatMap(UUID.init(uuidString:))
        let loop = context.eventLoop
        let boundContext = NIOLoopBound(context, eventLoop: loop)
        let projects = self.projects
        let promise = loop.makePromise(of: Result<(Data, [String: String]), GitRead.Failure>.self)
        promise.completeWithTask {
            let cwd: String? = sessionID == nil
                ? nil
                : await self.registry.session(sessionID!)?.liveCwd
            let path = FileEdit.resolve(requested, base: cwd)
            let located: Result<GitRead.Repository, GitRead.Failure> = await withCheckedContinuation { continuation in
                gitRead.resolveQueue.async { continuation.resume(returning: gitRead.repository(for: path, projects: projects)) }
            }
            guard case .success(let repository) = located else {
                return located.map { _ in (Data(), [:]) }
            }
            return await withCheckedContinuation { continuation in
                gitRead.queue(for: repository.toplevel).async { continuation.resume(returning: body(gitRead, repository)) }
            }
        }
        promise.futureResult.whenComplete { result in
            let context = boundContext.value
            let outcome: Result<(Data, [String: String]), GitRead.Failure> =
                (try? result.get()) ?? .failure(.failed("the read did not complete"))
            switch outcome {
            case .success((let data, let extra)):
                var headers = HTTPHeaders()
                headers.add(name: "Cache-Control", value: "no-cache")
                for (name, value) in extra { headers.add(name: name, value: value) }
                if let etag = extra["ETag"], Self.ifNoneMatch(head.headers, names: etag) {
                    self.writeBytes(status: .notModified, headers: headers, data: Data(),
                                    context: context, version: head.version, keepAlive: head.isKeepAlive)
                    return
                }
                headers.add(name: "Content-Type", value: "application/json")
                headers.add(name: "X-Content-Type-Options", value: "nosniff")
                self.writeBytes(status: .ok, headers: headers, data: data,
                                context: context, version: head.version, keepAlive: head.isKeepAlive)
            case .failure(let failure):
                let status: HTTPResponseStatus
                switch failure {
                case .noProject, .noRepository, .outsideRepository: status = .notFound
                case .gitAbsent: status = .serviceUnavailable
                case .failed: status = .badGateway
                }
                let text = (try? JSONSerialization.data(withJSONObject: ["ok": false, "error": failure.reason]))
                    .flatMap { String(data: $0, encoding: .utf8) } ?? #"{"ok":false,"error":"git failed"}"#
                self.writeJSON(status: status, body: text, context: context, version: head.version, keepAlive: false)
            }
        }
    }

    /// `GET /api/files/index?path=<file or folder>&session=<id>` — the file
    /// index behind the `/edit` page's palette (`code-editor` round 14, rule
    /// 8 of `corpus/07-projects-and-tree.md`): every path of the file's
    /// repository (`GitRead.index`: `git ls-files --cached --others
    /// --exclude-standard`), relative to `root`, with the tree's own
    /// `HIDDEN_NAMES` filtered out, capped at `GitRead.maxIndexFiles` with
    /// `truncated` set past it. An `ETag` over the body answers 304 to
    /// `If-None-Match`. Full grade only, like the other file and git routes.
    private func serveFilesIndex(grade: TokenGrade, head: HTTPRequestHead, context: ChannelHandlerContext) {
        withGitRepository(grade: grade, head: head, context: context) { gitRead, repository in
            do {
                let (files, truncated) = try gitRead.index(of: repository)
                let payload: [String: Any] = ["ok": true, "root": repository.toplevel, "files": files, "truncated": truncated]
                let data = (try? JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys]))
                    ?? Data(#"{"ok":false,"error":"encoding failed"}"#.utf8)
                return .success((data, ["ETag": FileEdit.etag(data)]))
            } catch let failure as GitRead.Failure {
                return .failure(failure)
            } catch {
                return .failure(.failed("\(error)"))
            }
        }
    }

    /// `GET /api/git/status?path=<file>&session=<id>` — the status of the
    /// file's repository (`GitRead.status`): the branch, its upstream and
    /// `ahead`/`behind`, `detached`, one entry per changed file with its
    /// `XY` columns, kind and `+a −d`, the counts, and `ignored` (the paths
    /// `.gitignore` excludes, a directory ending in `/` and not listed again
    /// for what sits under it, capped at `GitStatus.maxIgnored` with
    /// `ignoredTruncated` set past the cap; never in `files` or `counts`).
    /// An `ETag` over the body answers 304 to `If-None-Match`, which is
    /// what the page's 3 s poll sends. Full grade only, like the file routes.
    private func serveGitStatus(grade: TokenGrade, head: HTTPRequestHead, context: ChannelHandlerContext) {
        // `writes`: whether this daemon takes the git writes (round 6), so
        // the page shows its controls or the one sentence that says why not.
        let writes = agentControl && gitWrite != nil
        withGitRepository(grade: grade, head: head, context: context) { gitRead, repository in
            do {
                let report = try gitRead.status(of: repository)
                let data = Self.gitStatusBody(report, toplevel: repository.toplevel, writes: writes)
                return .success((data, ["ETag": FileEdit.etag(data)]))
            } catch let failure as GitRead.Failure {
                return .failure(failure)
            } catch {
                return .failure(.failed("\(error)"))
            }
        }
    }

    static func gitStatusBody(_ report: GitStatus.Report, toplevel: String, writes: Bool = false) -> Data {
        let counts = report.counts
        var payload: [String: Any] = [
            "ok": true, "root": toplevel, "ahead": report.ahead, "behind": report.behind,
            "detached": report.detached, "branches": report.branches, "writes": writes,
            "ignored": report.ignored, "ignoredTruncated": report.ignoredTruncated,
            "files": report.files.map { entry -> [String: Any] in
                var item: [String: Any] = [
                    "path": entry.path, "index": String(entry.index), "worktree": String(entry.worktree),
                    "kind": entry.kind.rawValue,
                ]
                if let orig = entry.origPath { item["origPath"] = orig }
                if let additions = entry.additions { item["additions"] = additions }
                if let deletions = entry.deletions { item["deletions"] = deletions }
                return item
            },
            "counts": [
                "changed": counts.changed, "staged": counts.staged, "unstaged": counts.unstaged,
                "untracked": counts.untracked, "conflicts": counts.conflicts,
            ],
        ]
        if let branch = report.branch { payload["branch"] = branch }
        if let oid = report.oid { payload["oid"] = oid }
        if let upstream = report.upstream { payload["upstream"] = upstream }
        return (try? JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys]))
            ?? Data(#"{"ok":false,"error":"encoding failed"}"#.utf8)
    }

    /// `GET /api/git/diff?path=<file>&session=<id>&staged=0|1` — the unified
    /// diff of one file (`GitRead.diff`): the working tree against the
    /// index, or with `staged=1` the index against `HEAD`; an untracked
    /// file as all added; `+a −d` from `--numstat`; cut at 512 KiB with
    /// `truncated` true. Full grade only.
    private func serveGitDiff(grade: TokenGrade, head: HTTPRequestHead, context: ChannelHandlerContext) {
        let staged = DaemonServer.queryValue("staged", fromRequestURI: head.uri) == "1"
        withGitRepository(grade: grade, head: head, context: context) { gitRead, repository in
            do {
                let diff = try gitRead.diff(of: repository, staged: staged)
                var payload: [String: Any] = [
                    "ok": true, "root": repository.toplevel, "path": repository.relative, "staged": staged,
                    "untracked": diff.untracked, "binary": diff.binary, "diff": diff.text,
                    "truncated": diff.truncated,
                ]
                if let additions = diff.additions { payload["additions"] = additions }
                if let deletions = diff.deletions { payload["deletions"] = deletions }
                let data = (try? JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys]))
                    ?? Data(#"{"ok":false,"error":"encoding failed"}"#.utf8)
                return .success((data, [:]))
            } catch let failure as GitRead.Failure {
                return .failure(failure)
            } catch {
                return .failure(.failed("\(error)"))
            }
        }
    }

    // MARK: - Git writes (`code-editor` round 6)

    /// `POST /api/git/stage|unstage|commit|push|branch` — one git write
    /// (`GitWrite`) on the repository of the body's `path`, resolved as the
    /// reads resolve it. The body is `{path, session?, paths?, message?,
    /// switch?, create?}`: `paths` (relative to the toplevel; the file
    /// itself when absent) for stage and unstage, `message` for commit,
    /// `switch` or `create` for branch. Full grade and `--agent-control`
    /// (a commit runs the repository's hooks as the user, the power of the
    /// input route), with the save route's `X-Kitterm-Editor: 1` and exact
    /// `Origin`; 403 with the reason otherwise. 400 for a malformed body,
    /// an empty message, a bad path or name; 404 outside a repository; 409
    /// `index.lock is held` (the lock is never deleted), a detached head to
    /// push or no remote; 502 with the command's first stderr line and its
    /// last lines; 503 without git. Every attempt past the grade check
    /// leaves one line in `edits.log` with the kind, the paths or the
    /// branch, and the status, never the message.
    private func serveGitWrite(
        kind: GitWrite.Kind,
        body: Data,
        bodyOverflow: Bool,
        grade: TokenGrade,
        head: HTTPRequestHead,
        context: ChannelHandlerContext
    ) {
        guard grade == .full else {
            writeJSON(
                status: .forbidden,
                body: #"{"ok":false,"error":"watch-only token"}"#,
                context: context, version: head.version, keepAlive: false
            )
            return
        }
        let tokenKind = policy.tokenKind(
            remote: context.channel.remoteAddress, headers: head.headers, uri: head.uri
        )
        let json = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any] ?? [:]
        let requested = json["path"] as? String ?? ""
        let paths = (json["paths"] as? [Any])?.compactMap { $0 as? String }
        let branchNamed = (json["switch"] as? String) ?? (json["create"] as? String)
        let loop = context.eventLoop
        let boundContext = NIOLoopBound(context, eventLoop: loop)
        /// The audit line, written where the caller runs (off the loop),
        /// before the answer goes out, so a reader of the log after the
        /// answer finds the line.
        let log: @Sendable (Int, [String]?, String?) -> Void = { status, paths, branch in
            EditLog.append(EditLog.GitEntry(
                at: Date(), token: tokenKind, git: kind, paths: paths, branch: branch, status: status
            ))
        }
        // A refusal decided here, before any repository is touched: logged
        // on the edit queue, then answered on the loop.
        let refuse: (HTTPResponseStatus, String) -> Void = { status, error in
            let text = (try? JSONSerialization.data(withJSONObject: ["ok": false, "error": error]))
                .flatMap { String(data: $0, encoding: .utf8) } ?? #"{"ok":false,"error":"encoding failed"}"#
            FileEdit.queue.async {
                log(Int(status.code), paths, branchNamed)
                loop.execute {
                    self.writeJSON(status: status, body: text, context: boundContext.value, version: head.version, keepAlive: false)
                }
            }
        }
        guard agentControl, let gitWrite, let gitRead else {
            refuse(.forbidden, "agent control disabled; start the daemon with --agent-control")
            return
        }
        guard head.headers["x-kitterm-editor"].first?.trimmingCharacters(in: .whitespaces) == "1" else {
            refuse(.forbidden, "X-Kitterm-Editor: 1 is required")
            return
        }
        let scheme = cookiesMayBeSecure(head: head, context: context) ? "https" : "http"
        guard let host = head.headers["host"].first,
              let origin = head.headers["origin"].first,
              origin == "\(scheme)://\(host)"
        else {
            refuse(.forbidden, "Origin must equal the request's own \(scheme)://<host>")
            return
        }
        guard !bodyOverflow else {
            refuse(.payloadTooLarge, "body exceeds \(KittermConstants.maxInputBytes) bytes")
            return
        }
        guard !body.isEmpty, (try? JSONSerialization.jsonObject(with: body)) is [String: Any] else {
            refuse(.badRequest, "body must be a JSON object")
            return
        }
        guard !requested.isEmpty else {
            refuse(.badRequest, "no path given")
            return
        }
        let message = json["message"] as? String ?? ""
        let create = json["create"] is String
        switch kind {
        case .commit where message.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty:
            refuse(.badRequest, "the message is empty")
            return
        case .branch where branchNamed == nil:
            refuse(.badRequest, "switch or create must name a branch")
            return
        default:
            break
        }
        let sessionID = (json["session"] as? String ?? DaemonServer.queryValue("session", fromRequestURI: head.uri))
            .flatMap(UUID.init(uuidString:))
        let projects = self.projects
        typealias Answer = (HTTPResponseStatus, Data)
        let promise = loop.makePromise(of: Answer.self)
        let encode: @Sendable ([String: Any]) -> Data = { fields in
            (try? JSONSerialization.data(withJSONObject: fields, options: [.sortedKeys]))
                ?? Data(#"{"ok":false,"error":"encoding failed"}"#.utf8)
        }
        promise.completeWithTask {
            let cwd: String? = sessionID == nil
                ? nil
                : await self.registry.session(sessionID!)?.liveCwd
            let path = FileEdit.resolve(requested, base: cwd)
            let located: Result<GitRead.Repository, GitRead.Failure> = await withCheckedContinuation { continuation in
                gitRead.resolveQueue.async { continuation.resume(returning: gitRead.repository(for: path, projects: projects)) }
            }
            guard case .success(let repository) = located else {
                let (status, fields) = Self.gitWriteAnswer(kind: kind, created: create, located.map { _ in (GitWrite.Outcome(), nil) }.mapError { $0 as any Error })
                await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                    FileEdit.queue.async {
                        log(Int(status.code), paths, branchNamed)
                        continuation.resume()
                    }
                }
                return (status, encode(fields))
            }
            return await withCheckedContinuation { continuation in
                gitRead.queue(for: repository.toplevel).async {
                    var named: [String]? = paths
                    let result: Result<(GitWrite.Outcome, [String]?), any Error> = Result {
                        switch kind {
                        case .stage:
                            let list = paths ?? [repository.relative]
                            named = list
                            return (try gitWrite.stage(repository, paths: list), list)
                        case .unstage:
                            let list = paths ?? [repository.relative]
                            named = list
                            return (try gitWrite.unstage(repository, paths: list), list)
                        case .commit:
                            return (try gitWrite.commit(repository, message: message), nil)
                        case .push:
                            return (try gitWrite.push(repository), nil)
                        case .branch:
                            return (try gitWrite.branch(repository, name: branchNamed ?? "", create: create), nil)
                        }
                    }
                    let (status, fields) = Self.gitWriteAnswer(kind: kind, created: create, result)
                    var branch = branchNamed
                    if let found = fields["branch"] as? String { branch = found }
                    let staging = kind == .stage || kind == .unstage
                    log(Int(status.code), staging ? named : nil, staging ? nil : branch)
                    continuation.resume(returning: (status, encode(fields)))
                }
            }
        }
        promise.futureResult.whenComplete { outcome in
            let context = boundContext.value
            let (status, data): Answer = (try? outcome.get())
                ?? (.internalServerError, Data(#"{"ok":false,"error":"the write did not complete"}"#.utf8))
            var headers = HTTPHeaders()
            headers.add(name: "Content-Type", value: "application/json")
            headers.add(name: "Cache-Control", value: "no-store")
            self.writeBytes(
                status: status, headers: headers, data: data,
                context: context, version: head.version, keepAlive: status == .ok && head.isKeepAlive
            )
        }
    }

    /// The status and the JSON fields of one write's outcome: 200 with
    /// `ok`, the command's `lines` and its facts (`oid`, `branch`,
    /// `remote`, `paths`), else the refusal with its sentence and, for a
    /// failed command, the lines it printed.
    static func gitWriteAnswer(
        kind: GitWrite.Kind, created: Bool = false, _ result: Result<(GitWrite.Outcome, [String]?), any Error>
    ) -> (HTTPResponseStatus, [String: Any]) {
        switch result {
        case .success((let outcome, let paths)):
            var fields: [String: Any] = ["ok": true, "lines": outcome.lines]
            for (name, value) in outcome.fields { fields[name] = value }
            if let paths { fields["paths"] = paths }
            if kind == .branch { fields["created"] = created }
            return (.ok, fields)
        case .failure(let error):
            if let read = error as? GitRead.Failure {
                switch read {
                case .noProject, .noRepository, .outsideRepository:
                    return (.notFound, ["ok": false, "error": read.reason])
                case .gitAbsent:
                    return (.serviceUnavailable, ["ok": false, "error": read.reason])
                case .failed:
                    return (.badGateway, ["ok": false, "error": read.reason])
                }
            }
            guard let failure = error as? GitWrite.Failure else {
                return (.internalServerError, ["ok": false, "error": "\(error)"])
            }
            switch failure {
            case .refused(let text): return (.badRequest, ["ok": false, "error": text])
            case .locked: return (.conflict, ["ok": false, "error": failure.reason])
            case .conflict(let text): return (.conflict, ["ok": false, "error": text])
            case .gitAbsent: return (.serviceUnavailable, ["ok": false, "error": failure.reason])
            case .failed(let text, let lines): return (.badGateway, ["ok": false, "error": text, "lines": lines])
            }
        }
    }

    /// `PUT /api/files/content?path=<path>&session=<id>` — replace the bytes
    /// of one existing regular file inside a project (`FileEdit`). The first
    /// route that writes outside `~/.kitterm/` (ADR 0005, phase 2a).
    ///
    /// Full grade, no `--agent-control`: a person saving their own file in
    /// their own browser, the drop route's and `PATCH /api/sessions`'s
    /// argument. Against a cross-site request the route wants two things a
    /// form or a navigation cannot send: `X-Kitterm-Editor: 1` and an
    /// `Origin` equal to this request's own scheme and host; it answers no
    /// CORS header, so a script on another origin reads nothing. `If-Match`
    /// is required (428): the tag the read gave, so an outside edit answers
    /// 412 with the current tag and the page can compare. The body is the
    /// bytes as sent, capped at the read cap (413). Every attempt past the
    /// grade check leaves one line in `edits.log` (`EditLog`).
    private func serveFileSave(
        body: Data,
        bodyOverflow: Bool,
        grade: TokenGrade,
        head: HTTPRequestHead,
        context: ChannelHandlerContext
    ) {
        guard grade == .full else {
            writeJSON(
                status: .forbidden,
                body: #"{"ok":false,"error":"watch-only token"}"#,
                context: context, version: head.version, keepAlive: false
            )
            return
        }
        let tokenKind = policy.tokenKind(
            remote: context.channel.remoteAddress, headers: head.headers, uri: head.uri
        )
        let requested = DaemonServer.queryValue("path", fromRequestURI: head.uri) ?? ""
        let newHash = FileEdit.hashName(body)
        let bytes = body.count
        // A refusal decided here, before any file is touched: answered at
        // once, logged on the edit queue with the path as requested.
        let refuse: (HTTPResponseStatus, String) -> Void = { status, error in
            FileEdit.queue.async {
                EditLog.append(EditLog.Entry(
                    at: Date(), token: tokenKind, path: requested, bytes: bytes,
                    oldHash: nil, newHash: newHash, status: Int(status.code)
                ))
            }
            let payload: [String: Any] = ["ok": false, "error": error]
            let text = (try? JSONSerialization.data(withJSONObject: payload))
                .flatMap { String(data: $0, encoding: .utf8) }
                ?? #"{"ok":false,"error":"encoding failed"}"#
            self.writeJSON(status: status, body: text, context: context, version: head.version, keepAlive: false)
        }
        guard head.headers["x-kitterm-editor"].first?.trimmingCharacters(in: .whitespaces) == "1" else {
            refuse(.forbidden, "X-Kitterm-Editor: 1 is required")
            return
        }
        let scheme = cookiesMayBeSecure(head: head, context: context) ? "https" : "http"
        guard let host = head.headers["host"].first,
              let origin = head.headers["origin"].first,
              origin == "\(scheme)://\(host)"
        else {
            refuse(.forbidden, "Origin must equal the request's own \(scheme)://<host>")
            return
        }
        guard !bodyOverflow else {
            refuse(.payloadTooLarge, "body exceeds \(FileEdit.maxBytes) bytes")
            return
        }
        guard !requested.isEmpty else {
            refuse(.badRequest, "no path given")
            return
        }
        guard let ifMatch = head.headers["if-match"].first else {
            refuse(.preconditionRequired, "If-Match is required: the ETag the read gave")
            return
        }
        let sessionID = DaemonServer.queryValue("session", fromRequestURI: head.uri)
            .flatMap(UUID.init(uuidString:))

        let loop = context.eventLoop
        let boundContext = NIOLoopBound(context, eventLoop: loop)
        let projects = self.projects
        let promise = loop.makePromise(of: (String, Result<FileEdit.Saved, any Error>).self)
        promise.completeWithTask {
            let cwd: String? = sessionID == nil
                ? nil
                : await self.registry.session(sessionID!)?.liveCwd
            let path = FileEdit.resolve(requested, base: cwd)
            // The walk, the hash, the write and the audit line, one after
            // another on the one edit queue: never on the loop, and never
            // two saves at once.
            return await withCheckedContinuation { continuation in
                FileEdit.queue.async {
                    let result = Result {
                        let jail = try FileEdit.jail(for: path, projects: projects)
                        return try FileEdit.save(
                            root: jail.root, components: jail.components, ifMatch: ifMatch, data: body
                        )
                    }
                    let (status, _, _) = Self.saveAnswer(result)
                    let oldHash: String?
                    switch result {
                    case .success(let saved): oldHash = FileEdit.bare(saved.previousEtag)
                    case .failure(let error):
                        if case FileEdit.Failure.preconditionFailed(let current) = error {
                            oldHash = current.map(FileEdit.bare)
                        } else {
                            oldHash = nil
                        }
                    }
                    EditLog.append(EditLog.Entry(
                        at: Date(), token: tokenKind, path: path, bytes: bytes,
                        oldHash: oldHash, newHash: newHash, status: Int(status.code)
                    ))
                    continuation.resume(returning: (path, result))
                }
            }
        }
        promise.futureResult.whenComplete { outcome in
            let context = boundContext.value
            guard case .success((let path, let result)) = outcome else {
                self.writeJSON(
                    status: .internalServerError,
                    body: #"{"ok":false,"error":"save failed"}"#,
                    context: context, version: head.version, keepAlive: false
                )
                return
            }
            let (status, payload, etag) = Self.saveAnswer(result)
            var fields = payload
            fields["path"] = path
            var headers = HTTPHeaders()
            headers.add(name: "Content-Type", value: "application/json")
            headers.add(name: "Cache-Control", value: "no-store")
            if let etag { headers.add(name: "ETag", value: etag) }
            let text = (try? JSONSerialization.data(withJSONObject: fields))
                .flatMap { String(data: $0, encoding: .utf8) }
                ?? #"{"ok":false,"error":"encoding failed"}"#
            self.writeBytes(
                status: status, headers: headers, data: Data(text.utf8),
                context: context, version: head.version, keepAlive: status == .ok && head.isKeepAlive
            )
        }
    }

    /// The status, the JSON fields and the `ETag` header for a save's
    /// outcome: 200 with the new tag, 412 with the current one, and the
    /// refusals of `FileEdit.Failure` with their one sentence.
    private static func saveAnswer(
        _ result: Result<FileEdit.Saved, any Error>
    ) -> (HTTPResponseStatus, [String: Any], String?) {
        switch result {
        case .success(let saved):
            return (.ok, ["ok": true, "etag": saved.etag, "bytes": saved.bytes], saved.etag)
        case .failure(let error):
            guard let failure = error as? FileEdit.Failure else {
                return (.internalServerError, ["ok": false, "error": "\(error)"], nil)
            }
            switch failure {
            case .outsideProject:
                return (.forbidden, ["ok": false, "error": "outside every project"], nil)
            case .symlink:
                return (.forbidden, ["ok": false, "error": "a symlink in the path"], nil)
            case .gitDirectory:
                return (.forbidden, ["ok": false, "error": "under .git"], nil)
            case .notFound:
                return (.notFound, ["ok": false, "error": "no such file"], nil)
            case .notRegular:
                return (.conflict, ["ok": false, "error": "not a regular file"], nil)
            case .hardLinked:
                return (.conflict, ["ok": false, "error": "hard-linked file"], nil)
            case .preconditionFailed(let current):
                var fields: [String: Any] = ["ok": false, "error": "If-Match does not name the current content"]
                if let current { fields["etag"] = current }
                return (.preconditionFailed, fields, current)
            case .ioFailed(let text):
                return (.internalServerError, ["ok": false, "error": text], nil)
            }
        }
    }

    /// A JSON body: `writeBytes` with the JSON content type.
    private func writeJSON(
        status: HTTPResponseStatus,
        body: String,
        context: ChannelHandlerContext,
        version: HTTPVersion,
        keepAlive: Bool,
        flushed: (() -> Void)? = nil
    ) {
        var headers = HTTPHeaders()
        headers.add(name: "Content-Type", value: "application/json")
        writeBytes(status: status, headers: headers, data: Data(body.utf8),
                   context: context, version: version, keepAlive: keepAlive, flushed: flushed)
    }
}
