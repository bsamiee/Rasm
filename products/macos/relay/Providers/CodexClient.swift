internal import AppKit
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
    private let environment: [Environment.Key: String]
    private let logger = Logger(label: String(reflecting: CodexClient.self))
    private var servers: [URL: (connection: Connection<AccountError>, task: Task<Void, Never>, login: Data?, executable: Inode)] = [:]
    private var storesLoginInFile = false

    init(locations: FileLocations, environment: [Environment.Key: String]) {
        self.locations = locations
        self.environment = environment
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
        case (.saved, .unidentified): .ended(.missing, of: nil)
        case (_, let stored): stored
        }
    }

    func write(_ login: CodexLogin, to store: LoginStore) async throws(AccountError) {
        let isDue = store != .active && login.renewsAt.map { renewal in renewal <= .now } == true
        let active = isDue ? try read(.active).login : nil
        switch active?.data == login.data ? try clients() : [] {
        case []: try await CodexLogin.file(in: home(of: store)).write(login.data)
        case let holders: throw AccountError.loginRenewing(holders)
        }
    }

    func locking<Value: Sendable>(_ stores: [LoginStore], _ work: @escaping @Sendable () async throws(AccountError) -> Value) async throws(AccountError) -> Value {
        switch (stores.contains(.active), storesLoginInFile) {
        case (true, false): try await checkSwitch()
        case (true, true), (false, _): ()
        }
        await withTaskCancellationShield { _ = await stores.concurrentMap { store in await self.stopServer(self.home(of: store)) } }
        return switch stores.contains(.active) {
        case false: try await work()
        case true:
            try await [activeHome.appending(path: "auth.lock"), CodexLogin.file(in: activeHome).resolvingSymlinksInPath().appendingPathExtension("lock")].reversed().reduce(work) { held, lock in
                { @Sendable () async throws(AccountError) -> Value in
                    try await AccountError.catching {
                        let file = OwnedFileDescriptor(try FileDescriptor.open(lock.filePath, .readWrite, options: [.create, .closeOnExec], permissions: .ownerReadWrite))
                        try await file.descriptor.lock(.exclusive)
                        return try await held()
                    }
                }
            }()
        }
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
        let executable = try await resolveExecutable()
        let running = await Result { () async throws(AccountError) in try await daemon("version", executable: executable, within: .seconds(15)) }
        let value: Value
        switch running {
        case .failure: value = try await work()
        case .success:
            let overrides = try daemonOverrides()
            switch try clients().filter({ client in client.terminal != nil }) {
            case []: ()
            case let sessions: throw AccountError.sessionsOnDaemon(sessions)
            }
            try await daemon("stop", executable: executable, within: Self.daemonLimit)
            value = try await AccountError.withCleanup(work) { () async throws(AccountError) in try await daemon("start", executable: executable, within: Self.daemonLimit, overrides: overrides) }
        }
        let expected = try read(.active).login?.identity
        let held = try await connection(for: activeHome).request(.accountRead, .init(refreshToken: false))
        return switch expected.map(held.holds) {
        case false?: throw AccountError.otherAccountActive(Self.provider, held: held.account?.email)
        case true?, nil: value
        }
    }

    private nonisolated func daemonOverrides() throws(AccountError) -> [String] {
        let settings = try activeHome.appending(components: "app-server-daemon", "settings.json", directoryHint: .notDirectory).contents().map { data throws(AccountError) in
            try AccountError.catching { try JSONDecoder().decode(DaemonSettings.self, from: data) }
        }
        return (settings?.featureOverrides ?? [:]).sorted { first, second in first.key < second.key }.flatMap { feature in ["-c", "features.\(feature.key)=\(feature.value)"] }
    }

    private nonisolated func clients() throws(AccountError) -> [CodexProcess] {
        let home = activeHome.resolvingSymlinksInPath().filePath
        return try AccountError.catching(
            ProcessInstance.all(in: .user()) { path in path.lastComponent?.string == "codex" }.map { instance throws(Errno) -> CodexProcess? in
                do throws(Errno) {
                    let variables = try instance.invocation().environment ?? [:]
                    let stated = variables.directory("CODEX_HOME") ?? variables.directory("HOME")?.appending(path: ".codex", directoryHint: .isDirectory)
                    return try stated?.resolvingSymlinksInPath().filePath == home ? CodexProcess(pid: instance.pid, terminal: instance.controllingTerminal()) : nil
                } catch where [.noSuchProcess, .noSuchFileOrDirectory].contains(error) { return nil }
            }.compactMap(\.self)
        ) { code in .process(.system(code)) }
    }

    private func daemon(_ command: String, executable: FilePath, within limit: Duration, overrides: [String] = []) async throws(AccountError) {
        do throws(ProcessError) { try await invocation(Arguments(overrides + ["app-server", "daemon", command]), executable: executable, home: activeHome).output(.discarded, within: limit) } catch {
            throw AccountError(.openAI, child: error)
        }
    }

    // --- [SIGN_IN]

    func authenticate(id: UUID, as _: AccountIdentity?) async throws(AccountError) {
        let home = locations.codexHome(id)
        let connection = try await connection(for: home)
        defer { await withTaskCancellationShield { await stopServer(home) } }
        let signedIn: Void? = try await Task.withDeadline(in: Self.signInLimit) { () async throws(AccountError) in
            let completions = connection.subscribe(to: .accountLoginCompleted)
            let started = try await connection.request(.accountLoginStart, .init())
            do throws(AccountError) {
                let page: URL =
                    switch started.authUrl {
                    case let url where url.scheme == "https" && url.host(percentEncoded: false) != nil: url
                    default: throw AccountError.signInPageInvalid(started.authUrl)
                    }
                do { _ = try await NSWorkspace.shared.open(page, configuration: .init()) } catch { throw AccountError.signInPageUnopened(page) }
                let completion = try await AccountError.catching {
                    try await completions.first { received in received[case: \.success].map { completed in completed.loginId == started.loginId } ?? true }
                }
                switch try completion?.get() {
                case nil: throw AccountError.cancelled
                case let completed? where !completed.success: throw AccountError.signInRefused(reason: completed.error)
                case .some: break
                }
            } catch {
                let refusal = await withTaskCancellationShield { () async -> AccountError? in
                    do throws(AccountError) {
                        _ = try await connection.request(.accountLoginCancel, .init(loginId: started.loginId))
                        return nil
                    } catch { return error }
                }
                throw error.adding([refusal])
            }
        }
        switch signedIn {
        case .some: break
        case nil: throw AccountError.timedOut(.openAI, Self.signInLimit)
        }
    }

    func endLogin(of account: Account, in store: LoginStore) async throws(AccountError) {
        let home = home(of: store)
        defer { await stopServer(home) }
        let server = try await connection(for: home)
        _ = try read(store).login(of: account, in: store)
        try await server.request(.accountLogout)
    }

    // --- [USAGE]

    func usage(of account: Account, in store: LoginStore) async throws(AccountError) -> @Sendable () async throws(AccountError) -> (AccountIdentity, AccountUsage) {
        _ = try read(store).login(of: account, in: store)
        let connection = try await connection(for: home(of: store))
        let state: @Sendable (Bool) async -> CodexProtocol.AccountRead? = { refreshToken in
            await Result { () async throws(AccountError) in try await connection.request(.accountRead, .init(refreshToken: refreshToken)) }[case: \.success]
        }
        return { () async throws(AccountError) in
            async let profile = state(false)
            let report =
                switch await Result(catching: { () async throws(AccountError) in try await connection.request(.accountRateLimitsRead, .init(excludeResetCreditDetails: true)) }) {
                case .success(let report): report
                case .failure(let error) where error.isInternalRefusal: throw await state(true)?.signIn.map { cause in AccountError.signInRequired(.openAI, cause) } ?? error
                case .failure(let error): throw error
                }
            let current = try await self.read(store).login(of: account, in: store).identity
            await self.releaseServer(of: store)
            return (await profile?.enriching(current) ?? current, try report.usage(identity: current, observedAt: Date()))
        }
    }

    // --- [SERVERS]

    private func resolveExecutable() async throws(AccountError) -> FilePath {
        let resolved: Result<FilePath, SubprocessError> = await Result(catching: { () async throws(SubprocessError) in
            try await Executable.name("codex").resolveExecutablePath(in: .custom(environment))
        })
        switch resolved {
        case .success(let path): return path
        case .failure(let error) where error.code == .executableNotFound:
            let package = Provider.openAI.desktopBundleIdentifier.flatMap(NSWorkspace.shared.urlForApplication(withBundleIdentifier:)).flatMap(Bundle.init(url:))?.url(
                forResource: "codex-cli", withExtension: nil)
            switch (package, try package?.appending(path: "codex-package.json").contents()) {
            case (let package?, let data?): return package.appending(path: try AccountError.catching { try JSONDecoder().decode(CodexPackage.self, from: data).entrypoint }).filePath
            default: throw AccountError.notInstalled(.openAI)
            }
        case .failure(let error): throw AccountError(.openAI, child: ProcessError.subprocess(error))
        }
    }

    private nonisolated func invocation(_ arguments: Arguments, executable: FilePath, home: URL) -> Configuration {
        Configuration(
            executable: .path(executable), arguments: arguments,
            environment: .custom(environment.filter { key, _ in !["CODEX_", "OPENAI_"].contains(where: key.rawValue.hasPrefix) }).updating(["CODEX_HOME": home.filePath.string]),
            platformOptions: .session(shutDownWithin: .seconds(2)))
    }

    private func connection(for home: URL) async throws(AccountError) -> Connection<AccountError> {
        let login = try CodexLogin.file(in: home).contents()
        let executable = try await resolveExecutable()
        let inode = try AccountError.catching(executable.stat().inode) { (code: Errno) in .file(FileError.system(code, at: executable)) }
        switch servers[home] {
        case let server? where server.login == login && server.executable == inode && !server.connection.isClosed: return server.connection
        default: await stopServer(home)
        }
        try home.createDirectory()
        let invocation = invocation(["-c", "model_provider=\"openai\"", "app-server"], executable: executable, home: home)
        let fields: Logger.Metadata = ["home": "\(home.path(percentEncoded: false), privacy: .private)", "executable": "\(executable.string, privacy: .private)"]
        let transport = Transport.process(invocation) { [logger] line in logger.debug("codex app-server wrote standard error", metadata: ["line": "\(line, privacy: .private)"]) }
        let connection = Connection(to: transport, dialect: .standard) { failure in AccountError(.openAI, connectedTo: invocation.executable, failure) }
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
            servers[home] = (connection, task, login, inode)
            return connection
        } catch {
            task.cancel()
            await task.value
            throw error
        }
    }

    private func stopServer(_ home: URL) async {
        switch servers.removeValue(forKey: home) {
        case let server?:
            logger.info("stopping codex app-server", metadata: ["home": "\(home.path(percentEncoded: false), privacy: .private)"])
            server.task.cancel()
            await server.task.value
        case nil: break
        }
    }

    private func releaseServer(of store: LoginStore) async {
        switch store {
        case .active: ()
        case .saved: await stopServer(home(of: store))
        }
    }

    func shutdown() async { await withTaskCancellationShield { await Array(servers.keys).async.forEach { await stopServer($0) } } }
}
