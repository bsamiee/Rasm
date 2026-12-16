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

// --- [MODELS] --------------------------------------------------------------------------

private nonisolated struct CodexPackage: Decodable { let entrypoint: String }

// --- [SERVICES] ------------------------------------------------------------------------

actor CodexClient: ProviderClient {
    private enum LoginStorage { case unchecked, file }

    // --- [STATE]

    nonisolated static let provider: Provider = .openAI
    private static let signInLimit: Duration = .seconds(300)
    private static let daemonLimit: Duration = .seconds(330)

    var remembered: CodexLogin?
    private nonisolated let activeHome: URL
    private let locations: FileLocations
    private let environment: [Environment.Key: String]
    private let logger = Logger(label: String(reflecting: CodexClient.self))
    private var servers: [URL: (connection: Connection<CodexProtocol.Method, AccountError>, task: Task<Void, Never>, login: Data?)] = [:]
    private var loginStorage = LoginStorage.unchecked

    init(locations: FileLocations, environment: [Environment.Key: String]) {
        self.locations = locations
        self.environment = environment
        activeHome =
            environment["CODEX_HOME"].flatMap { value in value.isEmpty ? nil : URL(filePath: value, directoryHint: .isDirectory) }
            ?? locations.home.appending(path: ".codex", directoryHint: .isDirectory)
    }

    private nonisolated func home(of store: LoginStore) -> URL {
        switch store {
        case .active: activeHome
        case .saved(let id): locations.codexHome(id)
        }
    }

    // --- [STORES]

    func read(_ store: LoginStore) throws(AccountError) -> StoredLogin<CodexLogin> {
        switch (store, try CodexAuthFile.read(in: home(of: store))) {
        case (.saved, .unidentified): .ended(.missing, of: nil)
        case (_, let stored): stored
        }
    }

    func write(_ login: CodexLogin, to store: LoginStore) throws(AccountError) { try login.data.writeAtomically(to: CodexAuthFile.file(in: home(of: store)), permissions: .ownerReadWrite) }

    func locking<Value: Sendable>(_ stores: [LoginStore], _ work: @escaping @Sendable () async throws(AccountError) -> Value) async throws(AccountError) -> Value {
        await withTaskCancellationShield { _ = await stores.filter { store in store != .active }.concurrentMap { store in await self.stopServer(self.home(of: store)) } }
        switch (stores.contains(.active), loginStorage) {
        case (false, _): return try await work()
        case (true, .unchecked): try await checkSwitch()
        case (true, .file): break
        }
        let locks = [activeHome.appending(path: "auth.lock"), CodexAuthFile.file(in: activeHome).resolvingSymlinksInPath().appendingPathExtension("lock")]
        return try await locks.reversed().reduce(work) { held, lock in
            { @Sendable () async throws(AccountError) -> Value in
                try await AccountError.catching {
                    try await OwnedFileDescriptor(FileDescriptor.open(lock.filePath, .readWrite, options: [.create, .closeOnExec], permissions: .ownerReadWrite)).closing(
                        { descriptor async throws(AccountError) in
                            try await AccountError.catching { try await descriptor.lock(.exclusive) }
                            return try await held()
                        }, mapClose: { code in AccountError(.file(FileError(.system(code, at: lock.filePath)))) }, combine: { operation, release in operation.releasing(.failure(release)) })
                }
            }
        }()
    }

    func releaseStore(id: UUID) async throws(AccountError) { await stopServer(locations.codexHome(id)) }

    func activeLoginChanges() -> [any AsyncSequence<Void, any Error> & Sendable] { [FileEvent.contentChanges(of: CodexAuthFile.file(in: activeHome))] }

    // --- [SWITCHES]

    func checkSwitch() async throws(AccountError) {
        loginStorage = .unchecked
        let response = try await connection(for: activeHome).request(.configRead, params: CodexProtocol.ConfigReadParams(includeLayers: false), returning: CodexProtocol.EffectiveConfig.self)
        let store = response.config.cliAuthCredentialsStore ?? .known(.file)
        switch (store, response.config.forcedChatgptWorkspaceId) {
        case (.known(.file), nil): loginStorage = .file
        case (.known(.file), let workspace?): throw AccountError(.forcedWorkspace(workspace))
        default: throw AccountError(.keyringStorage)
        }
    }

    func switchConditionChanges() -> [any AsyncSequence<Void, any Error> & Sendable] { [FileEvent.contentChanges(of: activeHome.appending(path: "config.toml"))] }

    func pausingServices<Value: Sendable>(_ work: @escaping @Sendable () async throws(AccountError) -> Value) async throws(AccountError) -> Value {
        let executable = try await resolveExecutable()
        switch await Result(catching: { () async throws(AccountError) in try await daemon("version", executable: executable, within: .seconds(15)) }) {
        case .success:
            try await daemon("stop", executable: executable, within: Self.daemonLimit)
            let outcome = await Result { () async throws(AccountError) in try await work() }
            let started = await withTaskCancellationShield { await Result { () async throws(AccountError) in try await self.daemon("start", executable: executable, within: Self.daemonLimit) } }
            return switch outcome {
            case .success(let value): try started.map { _ in value }.get()
            case .failure(let error): throw error.releasing(started)
            }
        case .failure: return try await work()
        }
    }

    private func daemon(_ command: String, executable: FilePath, within limit: Duration) async throws(AccountError) {
        do throws(ProcessError) {
            _ = try await invocation(["app-server", "daemon", command], executable: executable, home: activeHome).run(
                input: .none, output: .discarded, error: .string(limit: Configuration.outputByteLimit), within: limit
            ) { _ in }
        } catch { throw AccountError(.openAI, child: error) }
    }

    // --- [SIGN_IN]

    func authenticate(id: UUID, as _: AccountIdentity?) async throws(AccountError) {
        let home = locations.codexHome(id)
        let connection = try await connection(for: home)
        defer { await withTaskCancellationShield { await stopServer(home) } }
        try await Task.withTimeout(Self.signInLimit, expired: AccountError(.timedOut(.openAI, Self.signInLimit))) { () async throws(AccountError) in
            let completions = connection.subscribe(.accountLoginCompleted, to: CodexProtocol.LoginCompleted.self)
            let started = try await connection.request(.accountLoginStart, params: CodexProtocol.LoginStartParams(), returning: CodexProtocol.LoginStarted.self)
            do throws(AccountError) {
                let page: URL =
                    switch started.authUrl {
                    case let url where url.scheme == "https" && url.host(percentEncoded: false) != nil: url
                    default: throw AccountError(.signInPageInvalid(started.authUrl))
                    }
                do { _ = try await NSWorkspace.shared.open(page, configuration: .init()) } catch { throw AccountError(.signInPageUnopened(page)) }
                let completion = await completions.first { received in received[case: \.success].map { completed in completed.loginId == started.loginId } ?? true }
                switch try completion?.get() {
                case nil: throw AccountError(.cancelled)
                case let completed? where !completed.success: throw AccountError(.signInRefused(reason: completed.error))
                case .some: break
                }
            } catch {
                let cancellation = await withTaskCancellationShield {
                    await Result { () async throws(AccountError) -> Void in _ = try await connection.request(.accountLoginCancel, params: CodexProtocol.LoginCancelParams(loginId: started.loginId)) }
                }
                throw error.releasing(cancellation)
            }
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
            await Result { () async throws(AccountError) in
                try await connection.request(.accountRead, params: CodexProtocol.AccountReadParams(refreshToken: refreshToken), returning: CodexProtocol.AccountRead.self)
            }[case: \.success]
        }
        return { () async throws(AccountError) in
            async let profile = state(false)
            let report =
                switch await Result(catching: { () async throws(AccountError) in
                    try await connection.request(.accountRateLimitsRead, params: CodexProtocol.RateLimitsReadParams(excludeResetCreditDetails: true), returning: CodexProtocol.AccountRateLimits.self)
                }) {
                case .success(let report): report
                case .failure(let error) where error.isInternalRefusal: throw await state(true)?.signIn.map { cause in AccountError(.signInRequired(.openAI, cause)) } ?? error
                case .failure(let error): throw error
                }
            let current = try await self.read(store).login(of: account, in: store).identity
            return (await profile?.enrich(current) ?? current, try report.usage(identity: current, observedAt: Date()))
        }
    }

    // --- [SERVERS]

    func shutdown() async { await withTaskCancellationShield { await Array(servers.keys).async.forEach { await stopServer($0) } } }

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
            default: throw AccountError(.notInstalled(.openAI))
            }
        case .failure(let error): throw AccountError(.openAI, child: ProcessError(.subprocess(error)))
        }
    }

    private nonisolated func invocation(_ arguments: Arguments, executable: FilePath, home: URL) -> Configuration {
        Configuration(
            executable: .path(executable), arguments: arguments,
            environment: .custom(environment.filter { key, _ in !["CODEX_", "OPENAI_"].contains(where: key.rawValue.hasPrefix) }).updating(["CODEX_HOME": home.filePath.string]),
            platformOptions: .session(shutDownWithin: .seconds(2)))
    }

    private func connection(for home: URL) async throws(AccountError) -> Connection<CodexProtocol.Method, AccountError> {
        let login = try CodexAuthFile.read(in: home).login?.data
        switch servers[home] {
        case let server? where server.login == login && !server.connection.isClosed: return server.connection
        default: await stopServer(home)
        }
        let executable = try await resolveExecutable()
        try home.createDirectory()
        let invocation = invocation(["app-server"], executable: executable, home: home)
        let ready = Deferred<Result<Connection<CodexProtocol.Method, AccountError>, AccountError>>()
        let task = Task(name: "codex app-server \(home.lastPathComponent)") { [logger] in
            let fields: Logger.Metadata = ["home": "\(home.path(percentEncoded: false), privacy: .private)", "executable": "\(executable.string, privacy: .private)"]
            do throws(ProcessError) {
                let status = try await invocation.run(input: .inputWriter, output: .sequence, error: .sequence, accepting: { _ in true }) { execution async throws(ProcessError) in
                    logger.info("started codex app-server", metadata: fields.merging(["pid": "\(execution.processIdentifier, privacy: .public)"]) { _, stated in stated })
                    async let standardError: Void = {
                        do {
                            try await execution.standardError.strings(separatedBy: .unicodeScalarSequence(["\n"]), bufferingPolicy: .unbounded).forEach { line in
                                logger.debug("codex app-server wrote standard error", metadata: ["line": "\(line, privacy: .private)"])
                            }
                        } catch { logger.error("codex app-server standard error read failed", error: error) }
                    }()
                    await Connection<CodexProtocol.Method, AccountError>.run(
                        reading: execution.standardOutput.strings(separatedBy: .unicodeScalarSequence(["\n"]), bufferingPolicy: .unbounded).map { line in Data(line.utf8) },
                        writing: { line in _ = try await execution.standardInputWriter.write(line) }, timeout: .seconds(60),
                        handler: { _, _ throws(JSONRPCError) in throw JSONRPCError(.refused(.init(code: -32601, message: "Relay provides no agent tools"))) },
                        failure: { failure in AccountError(AccountError.reason(classifying: failure)) },
                        { connection in
                            ready.resolve(
                                await Result { () async throws(AccountError) in
                                    try await connection.request(.initialize, params: CodexProtocol.InitializeParams())
                                    try await connection.notify(.initialized)
                                    return connection
                                })
                            _ = await connection.waitUntilClosed()
                        })
                    try await ProcessError.catching { try await execution.standardInputWriter.finish() }
                    await standardError
                }.terminationStatus
                ready.resolve(.failure(AccountError(.openAI, child: ProcessError(.exit(invocation.executable, status, standardError: "")))))
                logger.log(
                    level: Task.isCancelled ? .info : .notice, "codex app-server ended",
                    metadata: fields.merging(["status": "\(status, privacy: .public)", "stoppedByRelay": .stringConvertible(Task.isCancelled)]) { _, stated in stated })
            } catch { ready.resolve(.failure(AccountError(.openAI, child: error))) }
        }
        let outcome = await Result { () async throws(AccountError) in
            try await AccountError.catching(as: { (_: CancellationError) in .cancelled }, { () async throws(CancellationError) in try await ready.wait() }).get()
        }
        switch outcome {
        case .success(let connection):
            servers[home] = (connection, task, login)
            return connection
        case .failure(let error):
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
}
