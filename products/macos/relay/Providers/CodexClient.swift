internal import AppKit
internal import Applications
internal import AsyncAlgorithms
internal import CasePathsCore
internal import Concurrency
internal import Encoding
internal import Files
internal import Foundation
internal import Hosting
internal import JSONRPC
internal import Logging
internal import Processes
internal import Subprocess
internal import System

// --- [TYPES] ---------------------------------------------------------------------------

private nonisolated struct CodexPackage: Decodable { let entrypoint: String }
private nonisolated struct DaemonSettings: Decodable { let featureOverrides: [String: Bool]? }

nonisolated struct CodexProcess: CustomStringConvertible, Equatable, Sendable {
    let pid: pid_t
    let terminal: String?

    var description: String { terminal.map { terminal in "codex \(pid) on \(terminal)" } ?? "codex \(pid)" }
}

actor CodexClient: ProviderClient {
    nonisolated static let provider: Provider = .openAI
    private static let signInLimit: Duration = .seconds(300)
    private static let daemonLimit: Duration = .seconds(330)

    var remembered: CodexLogin?
    private nonisolated let activeHome: URL
    private let locations: FileLocations
    private let tool: ProviderTool
    private let clients: @Sendable (URL) throws(AccountError) -> [CodexProcess]
    private let open: @Sendable (URL) async throws(any Error) -> Void
    private let logger = Logger(label: String(reflecting: CodexClient.self))
    private let serverTurns = AsyncLock(keyedBy: URL.self)
    private var servers: [URL: (connection: Connection<AccountError>, task: Task<Void, Never>, login: Data?, executable: Inode, readers: Set<UUID>)] = [:]
    private var storesLoginInFile = false

    init(
        locations: FileLocations, environment: [Environment.Key: String], clients: @escaping @Sendable (URL) throws(AccountError) -> [CodexProcess] = CodexClient.runningClients,
        opening open: @escaping @Sendable (URL) async throws(any Error) -> Void = { page in _ = try await NSWorkspace.shared.open(page, configuration: .init()) }
    ) {
        (self.locations, self.clients, self.open) = (locations, clients, open)
        tool = ProviderTool(.openAI, .name("codex"), environment: environment, withholding: ["CODEX_", "OPENAI_"])
        activeHome = environment.directory("CODEX_HOME") ?? locations.home.appending(path: ".codex", directoryHint: .isDirectory)
    }

    private nonisolated func home(of store: LoginStore) -> URL {
        switch store {
        case .active: activeHome
        case .saved(let id): locations.codexHome(id)
        }
    }

    // --- [STORES]

    func read(_ store: LoginStore) throws(AccountError) -> StoredLogin<CodexLogin> {
        switch (store, try CodexLogin.stored(in: home(of: store))) {
        case (.saved, .unidentified): .unidentified(.signInRequired(Self.provider, .missing))
        case (_, let stored): stored
        }
    }

    func write(_ login: CodexLogin, to store: LoginStore) async throws(AccountError) {
        let isDue = store != .active && login.renewsAt.map { renewal in renewal <= .now } == true
        let active = isDue ? try read(.active).held : nil
        switch active?.data == login.data ? try clients(activeHome) : [] {
        case []: try await CodexLogin.file(in: home(of: store)).write(login.data)
        case let holders: throw AccountError.loginRenewing(holders)
        }
    }

    func locking<Value: Sendable>(_ stores: [LoginStore], _ work: @escaping @Sendable () async throws(AccountError) -> Value) async throws(AccountError) -> Value {
        switch (stores.contains(.active), storesLoginInFile) {
        case (true, false): try await checkSwitch()
        case (true, true), (false, _): break
        }
        await withDiscardingTaskGroup { group in stores.forEach { store in group.addTask { await self.stopServer(self.home(of: store)) } } }
        let locks = [CodexLogin.file(in: activeHome).resolvingSymlinksInPath().appendingPathExtension("lock"), activeHome.appending(path: "auth.lock")]
        return try await (stores.contains(.active) ? locks : []).reduce(work) { held, lock in
            { @Sendable () async throws(AccountError) -> Value in
                try await AccountError.catching {
                    let file = try await OwnedFileDescriptor.openLocked(at: lock.localPath)
                    defer { extendLifetime(file) }
                    try AccountError.checkCancellation()
                    return try await held()
                }
            }
        }()
    }

    func releaseStore(id: UUID) async throws(AccountError) { await stopServer(locations.codexHome(id)) }
    func activeLoginChanges() -> [any AsyncSequence<Void, any Error> & Sendable] { [FileEvent.contentChanges(of: CodexLogin.file(in: activeHome))] }

    // --- [SWITCHES]

    func checkSwitch() async throws(AccountError) {
        storesLoginInFile = false
        let response = try await connection(for: activeHome).request(.configRead, .init(includeLayers: false))
        let store = response.config.cliAuthCredentialsStore ?? .known(.file)
        switch (store, response.config.forcedChatgptWorkspaceId) {
        case (.known(.file), nil): storesLoginInFile = true
        case (.known(.file), let workspace?): throw AccountError.forcedWorkspace(workspace)
        default: throw AccountError.keyringStorage
        }
    }

    func switchConditionChanges() -> [any AsyncSequence<Void, any Error> & Sendable] { [FileEvent.contentChanges(of: activeHome.appending(path: "config.toml"))] }

    func pausingServices<Value: Sendable>(_ work: @escaping @Sendable () async throws(AccountError) -> Value) async throws(AccountError) -> Value {
        let value = try await pausingDaemon(work)
        try await connection(for: activeHome).request(.accountRead, .init(refreshToken: false)).requireAccount(remembered?.identity)
        return value
    }

    private func pausingDaemon<Value: Sendable>(_ work: @escaping @Sendable () async throws(AccountError) -> Value) async throws(AccountError) -> Value {
        let executable = try await resolveExecutable()
        let admitted = { () async throws(AccountError) -> Value in
            try AccountError.checkCancellation()
            return try await work()
        }
        do throws(AccountError) { try await daemon("version", executable: executable, within: .seconds(15)) } catch where !error.isCancellation { return try await admitted() }
        let (overrides, sessions) = (try daemonOverrides(), try clients(activeHome).filter { client in client.terminal != nil })
        try AccountError.checkCancellation()
        switch sessions {
        case []:
            let stopped = Task.immediate { await Result { () async throws(AccountError) in try await self.daemon("stop", executable: executable, within: Self.daemonLimit) } }
            try await stopped.value.get()
        case let sessions: throw AccountError.sessionsOnDaemon(sessions)
        }
        return try await AccountError.withCleanup(admitted) { () async throws(AccountError) in try await daemon("start", executable: executable, within: Self.daemonLimit, overrides: overrides) }
    }

    private nonisolated func daemonOverrides() throws(AccountError) -> [String] {
        let file = activeHome.appending(components: "app-server-daemon", "settings.json", directoryHint: .notDirectory)
        let settings = try AccountError.catching { try file.contents().map { data in try JSONDecoder().decode(DaemonSettings.self, from: data) } }
        return (settings?.featureOverrides ?? [:]).sorted { first, second in first.key < second.key }.flatMap { feature in ["-c", "features.\(feature.key)=\(feature.value)"] }
    }

    private static func runningClients(in activeHome: URL) throws(AccountError) -> [CodexProcess] {
        let home = FilePath(activeHome.resolvingSymlinksInPath())
        return try AccountError.catching(
            ProcessInstance.all(in: .user()) { path in path.lastComponent?.string == "codex" }.map { instance throws(Errno) -> CodexProcess? in
                do throws(Errno) {
                    let variables = try instance.invocation().environment ?? [:]
                    let stated = variables.directory("CODEX_HOME") ?? variables.directory("HOME")?.appending(path: ".codex", directoryHint: .isDirectory)
                    return try stated.flatMap { directory in FilePath(directory.resolvingSymlinksInPath()) } == home ? CodexProcess(pid: instance.pid, terminal: instance.controllingTerminal()) : nil
                } catch where [.noSuchProcess, .noSuchFileOrDirectory].contains(error) { return nil }
            }.compactMap(\.self)
        ) { code in .process(.system(code)) }
    }

    private func daemon(_ command: String, executable: FilePath, within limit: Duration, overrides: [String] = []) async throws(AccountError) {
        let home = try AccountError.catching { try activeHome.localPath.string }
        try await tool(at: executable).run(Arguments(overrides + ["app-server", "daemon", command]), ["CODEX_HOME": home], within: limit, output: .discarded)
    }

    // --- [SIGN_IN]

    func authenticate(id: UUID, as _: AccountIdentity?) async throws(AccountError) {
        let home = locations.codexHome(id)
        let reader = UUID()
        let connection = try await connection(for: home, readers: [reader])
        defer { await release(reader, at: home) }
        let login = Deferred<String, Never>()
        do throws(AccountError) {
            let signedIn: Void? = try await Task.withDeadline(in: Self.signInLimit) { [open] () async throws(AccountError) in
                let completions = connection.subscribe(to: .accountLoginCompleted)
                let started = try await connection.request(.accountLoginStart, .init())
                login.resolve(started.loginId)
                let page: URL =
                    switch started.authUrl {
                    case let url where url.scheme == "https" && url.host(percentEncoded: false) != nil: url
                    default: throw AccountError.signInPageInvalid(started.authUrl)
                    }
                do { try await open(page) } catch { throw AccountError.signInPageUnopened(page) }
                let completion = try await AccountError.catching {
                    try await completions.first { received in received[case: \.success].map { completed in completed.loginId == started.loginId } ?? true }
                }
                switch try completion?.get() {
                case nil: throw AccountError.cancelled
                case let completed? where !completed.success: throw AccountError.signInRefused(reason: completed.error)
                case .some: break
                }
            }
            switch signedIn {
            case .some: try AccountError.checkCancellation()
            case nil: throw AccountError.timedOut(.openAI, Self.signInLimit)
            }
        } catch {
            switch login.result {
            case .success(let id)?:
                let canceled = await withTaskCancellationShield { await Result { () async throws(AccountError) in try await connection.request(.accountLoginCancel, .init(loginId: id)) } }
                throw error.adding([canceled[case: \.failure]])
            case nil: throw error
            }
        }
    }

    func endLogin(of account: Account, in store: LoginStore) async throws(AccountError) {
        let (home, reader) = (home(of: store), UUID())
        let server = try await connection(for: home, readers: [reader])
        defer { await release(reader, at: home) }
        try await server.request(.accountRead, .init(refreshToken: false)).requireAccount(account.identity)
        _ = try read(store).login(of: account, in: store)
        try await server.request(.accountLogout)
    }

    // --- [USAGE]

    func usage(of account: Account, in store: LoginStore) async throws(AccountError) -> @Sendable () async throws(AccountError) -> (AccountIdentity, AccountUsage) {
        _ = try read(store).login(of: account, in: store)
        let home = home(of: store)
        let reader = UUID()
        let connection = try await connection(for: home, readers: [reader])
        let state: @Sendable (Bool) async -> CodexProtocol.AccountRead? = { refreshToken in
            do throws(AccountError) { return try await connection.request(.accountRead, .init(refreshToken: refreshToken)) } catch { return nil }
        }
        return { () async throws(AccountError) in
            defer { await self.release(reader, at: home) }
            try AccountError.checkCancellation()
            async let profile = state(false)
            let report =
                switch await Result(catching: { () async throws(AccountError) in try await connection.request(.accountRateLimitsRead, .init(excludeResetCreditDetails: true)) }) {
                case .success(let report): report
                case .failure(let error) where error.isInternalRefusal: throw await state(true)?.signIn.map { cause in error.replacingCause(with: .signInRequired(.openAI, cause)) } ?? error
                case .failure(let error): throw error
                }
            let details = await profile
            try AccountError.checkCancellation()
            let current = try await self.read(store).login(of: account, in: store).identity
            return (try details?.enriching(current) ?? current, try report.usage(identity: current, observedAt: Date()))
        }
    }

    // --- [SERVERS]

    private func resolveExecutable() async throws(AccountError) -> FilePath {
        do throws(AccountError) { return try await tool.resolvedExecutable() } catch where error.is(\.notInstalled) {
            let desktop = try AccountError.catching { try Provider.openAI.desktopBundleIdentifier.flatMap(Installation.init(bundleIdentifier:)) }
            let package = desktop.flatMap { Bundle(url: $0.url) }?.url(forResource: "codex-cli", withExtension: nil)
            switch (package, try AccountError.catching { try package?.appending(path: "codex-package.json").contents() }) {
            case (let package?, let data?): return try AccountError.catching { try package.appending(path: JSONDecoder().decode(CodexPackage.self, from: data).entrypoint).localPath }
            default: throw error
            }
        }
    }

    private func tool(at executable: FilePath) -> ProviderTool {
        var found = tool
        found.executable = .path(executable)
        return found
    }

    private func connection(for home: URL, readers: Set<UUID> = []) async throws(AccountError) -> Connection<AccountError> {
        try await serverTurns.withLock(for: home) { () async throws(AccountError) in
            let connection = try await connect(to: home)
            servers[home]?.readers.formUnion(readers)
            return connection
        }
    }

    private func connect(to home: URL) async throws(AccountError) -> Connection<AccountError> {
        let executable = try await resolveExecutable()
        let login = try AccountError.catching { try CodexLogin.file(in: home).contents() }
        let inode = try AccountError.catching(executable.stat().inode) { (code: Errno) in .file(FileError.system(code, at: executable)) }
        switch servers[home] {
        case let server? where server.login == login && server.executable == inode && !server.connection.isClosed: return server.connection
        default: await disconnect(home)
        }
        let directory = try AccountError.catching {
            try home.createDirectory()
            return try home.localPath.string
        }
        let fields: Logger.Metadata = ["home": "\(home.path(percentEncoded: false), privacy: .private)", "executable": "\(executable.string, privacy: .private)"]
        let connection = tool(at: executable).connection(["-c", "model_provider=\"openai\"", "app-server"], ["CODEX_HOME": directory], dialect: .init(version: nil, allowsBatches: false)) {
            [logger] line in logger.debug("codex app-server wrote standard error", metadata: ["line": "\(line, privacy: .private)"])
        }
        let task = Task(name: "codex app-server \(home.lastPathComponent)") { [logger] in
            let ended = await Result { () async throws(AccountError) in try await connection.run() }
            logger.log(
                level: Task.isCancelled ? .info : .notice, "codex app-server ended",
                metadata: fields.merging(["ending": "\(ended, privacy: .public)", "stoppedByRelay": .stringConvertible(Task.isCancelled)]) { _, stated in stated })
        }
        do throws(AccountError) {
            let pid = try await connection.processIdentifier
            logger.info("started codex app-server", metadata: fields.merging(["pid": "\(pid.map(String.init(describing:)) ?? "", privacy: .public)"]) { _, stated in stated })
            try await connection.request(.initialize, .init())
            try await connection.notify(.initialized)
            servers[home] = (connection, task, login, inode, [])
            return connection
        } catch {
            task.cancel()
            await task.value
            throw error
        }
    }

    private func stopServer(_ home: URL) async { await withTaskCancellationShield { _ = try? await serverTurns.withLock(for: home) { await disconnect(home) } } }

    private func release(_ reader: UUID, at home: URL) async {
        await withTaskCancellationShield {
            _ = try? await serverTurns.withLock(for: home) {
                switch servers[home]?.readers.remove(reader) {
                case .some where home != activeHome && servers[home]?.readers.isEmpty == true: await disconnect(home)
                case .some, nil: break
                }
            }
        }
    }

    private func disconnect(_ home: URL) async {
        let server = servers.removeValue(forKey: home)
        server?.task.cancel()
        await server?.task.value
    }

    func shutdown() async { await Array(servers.keys).async.forEach { await stopServer($0) } }
}
