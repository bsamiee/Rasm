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

    private static let signInLimit: Duration = .seconds(300)
    private static let daemonRestartLimit: Duration = .seconds(330)

    nonisolated let activeHome: URL
    private let locations: FileLocations
    private let environment: [Environment.Key: String]
    private let logger = Logger(label: String(reflecting: CodexClient.self))
    private var servers: [URL: (connection: Connection<CodexProtocol.Method, AccountError>, task: Task<Void, Never>, identity: AccountIdentity?)] = [:]
    private var loginStorage = LoginStorage.unchecked

    init(locations: FileLocations, environment: [Environment.Key: String]) {
        self.locations = locations
        self.environment = environment
        activeHome =
            environment["CODEX_HOME"].flatMap { value in value.isEmpty ? nil : URL(filePath: value, directoryHint: .isDirectory) }
            ?? locations.home.appending(path: ".codex", directoryHint: .isDirectory)
    }

    nonisolated var activeAuthFile: URL { CodexAuthFile.file(in: activeHome) }

    private nonisolated func home(of account: Account, in store: LoginStore) -> URL {
        switch store {
        case .active: activeHome
        case .saved: locations.codexHome(account.id)
        }
    }

    private nonisolated func identity(at home: URL, matching expected: AccountIdentity? = nil) throws(AccountError) -> AccountIdentity {
        switch try CodexAuthFile.read(in: home)?.identity {
        case let current? where expected.map({ current.isSameAccount(as: $0) }) ?? true: current
        case _ where home == activeHome: throw AccountError(.activeAccountChanged(.openAI))
        case .some: throw AccountError(.signInRequired(.openAI, .otherAccount))
        case nil: throw AccountError(.signInRequired(.openAI, .missing))
        }
    }

    // --- [ACTIVE_ACCOUNT]

    func activeIdentity(active _: Account?) throws(AccountError) -> AccountIdentity? { try CodexAuthFile.read(in: activeHome)?.identity }

    // --- [SWITCHES]

    func preconditions() async throws(AccountError) {
        loginStorage = .unchecked
        let response = try await connection(for: activeHome).request(.configRead, params: CodexProtocol.ConfigReadParams(includeLayers: false), returning: CodexProtocol.EffectiveConfig.self)
        let store = response.config.cliAuthCredentialsStore ?? .known(.file)
        switch (store, response.config.forcedChatgptWorkspaceId) {
        case (.known(.file), nil): loginStorage = .file
        case (.known(.file), let workspace?): throw AccountError(.forcedWorkspace(workspace))
        default: throw AccountError(.keyringStorage)
        }
    }

    private func replacingActiveLogin<Value>(_ work: (_ held: (data: Data, identity: AccountIdentity?)?) throws(AccountError) -> Value) async throws(AccountError) -> Value {
        switch loginStorage {
        case .file: break
        case .unchecked: try await preconditions()
        }
        let lock = activeHome.appending(path: "auth.lock")
        return try await AccountError.catching {
            try await OwnedFileDescriptor(FileDescriptor.open(lock.filePath, .readWrite, options: [.create, .closeOnExec], permissions: .ownerReadWrite)).closing(
                { descriptor async throws(AccountError) in
                    try await AccountError.catching { try await descriptor.lock(.exclusive) }
                    return try work(CodexAuthFile.read(in: activeHome))
                }, mapClose: { code in AccountError(.file(FileError(.system(code, at: lock.filePath)))) }, combine: { operation, release in operation.releasing(.failure(release)) })
        }
    }

    func activate(_ account: Account, outgoing: Account?) async throws(AccountError) -> AccountIdentity {
        let incoming = locations.codexHome(account.id)
        await withTaskCancellationShield { await stopServer(incoming) }
        return try await replacingActiveLogin { held throws(AccountError) in
            switch (held, held?.identity, outgoing) {
            case (_, let current?, _) where current.isSameAccount(as: account.identity): return current
            case (let held?, let current?, let outgoing?) where current.isSameAccount(as: outgoing.identity):
                try held.data.writeAtomically(to: CodexAuthFile.file(in: locations.codexHome(outgoing.id)), permissions: .ownerReadWrite)
            case (nil, _, _): break
            case (.some, nil, _): throw AccountError(.unmanagedActiveLogin)
            default: throw AccountError(.activeAccountChanged(.openAI))
            }
            let login = try savedLogin(in: incoming, for: account)
            try login.data.writeAtomically(to: activeAuthFile, permissions: .ownerReadWrite)
            logger.notice("installed account auth file in active CODEX_HOME", metadata: Provider.openAI.metadata(account.id, ["outgoingSaved": .stringConvertible(held != nil)]))
            return login.identity
        }
    }

    private nonisolated func savedLogin(in home: URL, for account: Account) throws(AccountError) -> (data: Data, identity: AccountIdentity) {
        switch try CodexAuthFile.read(in: home) {
        case (let data, let identity?)? where identity.isSameAccount(as: account.identity): (data, identity)
        case (_, .some)?: throw AccountError(.signInRequired(.openAI, .otherAccount))
        case (_, nil)?, nil: throw AccountError(.signInRequired(.openAI, .missing))
        }
    }

    func relaunchApplications(using _: Account) async throws(AccountError) -> [RunningApplication] {
        async let daemon = Result { () async throws(AccountError) in try await restartDaemon() }
        let desktop = await Result { () async throws(AccountError) in try await Provider.openAI.relaunchDesktop() }
        try await daemon.get()
        return try desktop.get()
    }

    private func restartDaemon() async throws(AccountError) {
        let executable = try await resolveExecutable()
        switch await Result(catching: { () async throws(AccountError) in try await daemon("version", executable: executable, within: .seconds(15)) }) {
        case .success: try await daemon("restart", executable: executable, within: Self.daemonRestartLimit)
        case .failure: break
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

    func signIn(id: UUID, as _: AccountIdentity?) async throws(AccountError) -> AccountIdentity {
        let home = locations.codexHome(id)
        let connection = try await connection(for: home)
        defer { await withTaskCancellationShield { await stopServer(home) } }
        return try await Task.withTimeout(Self.signInLimit, expired: AccountError(.timedOut(.openAI, Self.signInLimit))) { () async throws(AccountError) in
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
                case .some: return try self.identity(at: home)
                }
            } catch {
                let cancellation = await withTaskCancellationShield {
                    await Result { () async throws(AccountError) -> Void in _ = try await connection.request(.accountLoginCancel, params: CodexProtocol.LoginCancelParams(loginId: started.loginId)) }
                }
                throw error.releasing(cancellation)
            }
        }
    }

    func renew(_ account: Account, in store: LoginStore, from id: UUID) async throws(AccountError) {
        let login = try savedLogin(in: locations.codexHome(id), for: account)
        switch store {
        case .active:
            try await replacingActiveLogin { held throws(AccountError) in
                switch held?.identity {
                case let current? where current.isSameAccount(as: account.identity): try login.data.writeAtomically(to: activeAuthFile, permissions: .ownerReadWrite)
                default: throw AccountError(.activeAccountChanged(.openAI))
                }
            }
        case .saved:
            let home = locations.codexHome(account.id)
            await stopServer(home)
            try login.data.writeAtomically(to: CodexAuthFile.file(in: home), permissions: .ownerReadWrite)
        }
    }

    func signOut(_ account: Account, in store: LoginStore) async throws(AccountError) {
        let home = home(of: account, in: store)
        defer { await stopServer(home) }
        let server = try await connection(for: home)
        _ = try identity(at: home, matching: account.identity)
        try await server.request(.accountLogout)
    }

    func deletePrivateStore(id: UUID) async throws(AccountError) {
        let home = locations.codexHome(id)
        await stopServer(home)
        try home.remove()
    }

    // --- [USAGE]

    func usage(of account: Account, in store: LoginStore) async throws(AccountError) -> @Sendable () async throws(AccountError) -> (AccountIdentity, AccountUsage) {
        let home = home(of: account, in: store)
        _ = try identity(at: home, matching: account.identity)
        let connection = try await connection(for: home)
        return { () async throws(AccountError) in
            async let profile = Result { () async throws(AccountError) in
                try await connection.request(.accountRead, params: CodexProtocol.AccountReadParams(refreshToken: false), returning: CodexProtocol.AccountRead.self)
            }
            let report = try await connection.request(
                .accountRateLimitsRead, params: CodexProtocol.RateLimitsReadParams(excludeResetCreditDetails: true), returning: CodexProtocol.AccountRateLimits.self)
            let info = await profile[case: \.success]
            let current = try self.identity(at: home, matching: account.identity)
            return (info?.enrich(current) ?? current, try report.usage(identity: current, observedAt: Date()))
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
        let excluded: Set<Environment.Key> = ["OPENAI_API_KEY", "OPENAI_BASE_URL", "OPENAI_ORG_ID", "OPENAI_PROJECT_ID"]
        return Configuration(
            executable: .path(executable), arguments: arguments,
            environment: .custom(environment.filter { key, _ in !key.rawValue.hasPrefix("CODEX_") && !excluded.contains(key) }).updating(["CODEX_HOME": home.filePath.string]),
            platformOptions: .session(shutDownWithin: .seconds(2)))
    }

    private func connection(for home: URL) async throws(AccountError) -> Connection<CodexProtocol.Method, AccountError> {
        let identity = try CodexAuthFile.read(in: home)?.identity
        switch servers[home] {
        case let server? where server.identity == identity && !server.connection.isClosed: return server.connection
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
            servers[home] = (connection, task, identity)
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
