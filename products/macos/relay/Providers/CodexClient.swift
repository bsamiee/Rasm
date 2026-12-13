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

// --- [MODELS] --------------------------------------------------------------------------

private nonisolated struct CodexPackage: Decodable { let entrypoint: String }

// --- [SERVICES] ------------------------------------------------------------------------

actor CodexClient {
    // --- [STATE]

    private static let signInLimit: Duration = .seconds(300)
    private static let desktopBundleIdentifier: String = "com.openai.codex"

    nonisolated let activeHome: URL
    private let locations: FileLocations
    private let environment: [Environment.Key: String]
    private let logger = Logger(label: String(reflecting: CodexClient.self))
    private var servers: [URL: (connection: Connection<CodexProtocol.Method, AccountError>, task: Task<Void, Never>, identity: AccountIdentity?)] = [:]

    init(locations: FileLocations, environment: [Environment.Key: String]) {
        self.locations = locations
        self.environment = environment
        activeHome =
            environment["CODEX_HOME"].flatMap { value in value.isEmpty ? nil : URL(filePath: value, directoryHint: .isDirectory) }
            ?? locations.home.appending(path: ".codex", directoryHint: .isDirectory)
    }

    nonisolated var activeAuthFile: URL { CodexAuthFile.file(in: activeHome) }

    private nonisolated func home(for account: Account, isActive: Bool) -> URL { isActive ? activeHome : locations.codexHome(account.id) }

    private nonisolated func identity(at home: URL, matching expected: AccountIdentity? = nil) throws(AccountError) -> AccountIdentity {
        switch try CodexAuthFile.read(in: home)?.identity {
        case let current? where expected.map({ current.isSameAccount(as: $0) }) ?? true: current
        case _ where home == activeHome: throw AccountError(.activeAccountChanged(.openAI))
        case .some: throw AccountError(.signInRequired(.openAI, .otherAccount))
        case nil: throw AccountError(.signInRequired(.openAI, .missing))
        }
    }

    nonisolated var driver: ProviderDriver {
        ProviderDriver(
            activeIdentity: { account async throws(AccountError) in try await self.activeIdentity(active: account) },
            activate: { account, outgoing, _ async throws(AccountError) in try await self.activate(account, outgoing: outgoing) },
            signOut: { account, isActive async throws(AccountError) in try await self.signOut(account, isActive: isActive) },
            deletePrivateStore: { id async throws(AccountError) in try await self.deletePrivateStore(id: id) },
            usage: .polling { account, isActive async throws(AccountError) in try await self.prepareUsage(for: account, isActive: isActive) })
    }

    // --- [ACTIVE_ACCOUNT]

    func activeIdentity(active _: Account?) throws(AccountError) -> AccountIdentity? { try CodexAuthFile.read(in: activeHome)?.identity }

    // --- [SWITCHES]

    func preconditions() async throws(AccountError) {
        let response = try await connection(for: activeHome).request(.configRead, params: CodexProtocol.ConfigReadParams(includeLayers: false), returning: CodexProtocol.EffectiveConfig.self)
        let store = response.config.cliAuthCredentialsStore ?? .known(.file)
        switch (store, response.config.forcedChatgptWorkspaceId) {
        case (.known(.file), nil): break
        case (.known(.file), let workspace?): throw AccountError(.forcedWorkspace(workspace))
        default: throw AccountError(.keyringStorage)
        }
    }

    private func prepareActiveWrite() async throws(AccountError) {
        switch NSRunningApplication.runningApplications(withBundleIdentifier: Self.desktopBundleIdentifier).first(where: { !$0.isTerminated }) {
        case .some: throw AccountError(.desktopRunning(.openAI))
        case nil: break
        }
        try await preconditions()
    }

    func activate(_ account: Account, outgoing: Account?) async throws(AccountError) -> AccountIdentity {
        try await prepareActiveWrite()
        let incoming = locations.codexHome(account.id)
        let homes = [activeHome, incoming, outgoing.map { locations.codexHome($0.id) }].compactMap(\.self)
        await withTaskCancellationShield { await homes.async.forEach { await stopServer($0) } }
        let (saved, identity): (Data, AccountIdentity) =
            switch try CodexAuthFile.read(in: incoming) {
            case let auth?:
                switch auth.identity {
                case let identity? where identity.isSameAccount(as: account.identity): (auth.data, identity)
                case .some: throw AccountError(.signInRequired(.openAI, .otherAccount))
                case nil: throw AccountError(.signInRequired(.openAI, .missing))
                }
            case nil: throw AccountError(.signInRequired(.openAI, .missing))
            }
        let active = try CodexAuthFile.read(in: activeHome)
        switch active?.identity {
        case let current? where current.isSameAccount(as: account.identity): return current
        default:
            switch (active?.data, active?.identity, outgoing) {
            case (let data?, let current?, let outgoing?) where current.isSameAccount(as: outgoing.identity): try await data.write(to: CodexAuthFile.file(in: locations.codexHome(outgoing.id)))
            case (nil, nil, nil): break
            case (.some, nil, _): throw AccountError(.unmanagedActiveLogin)
            default: throw AccountError(.activeAccountChanged(.openAI))
            }
            switch try activeAuthFile.contents() {
            case active?.data: try saved.writeAtomically(to: activeAuthFile, permissions: .ownerReadWrite)
            default: throw AccountError(.activeAccountChanged(.openAI))
            }
            logger.notice("installed account auth file in active CODEX_HOME", metadata: Provider.openAI.metadata(account.id, ["outgoingSaved": .stringConvertible(outgoing != nil && active != nil)]))
        }
        return identity
    }

    // --- [SIGN_IN]

    func signIn(id: UUID) async throws(AccountError) -> AccountIdentity {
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

    func renew(_ account: Account, isActive: Bool, from id: UUID) async throws(AccountError) {
        let destination = home(for: account, isActive: isActive)
        switch destination {
        case activeHome: try await prepareActiveWrite()
        default: break
        }
        await stopServer(destination)
        let login = try CodexAuthFile.read(in: locations.codexHome(id))
        switch (login?.data, login?.identity, Task.isCancelled) {
        case (_, _, true): throw AccountError(.cancelled)
        case (let data?, let identity?, false) where identity.isSameAccount(as: account.identity):
            switch destination {
            case activeHome: _ = try self.identity(at: destination, matching: account.identity)
            default: break
            }
            try data.writeAtomically(to: CodexAuthFile.file(in: destination), permissions: .ownerReadWrite)
        default: throw AccountError(.identityUnconfirmed)
        }
    }

    func signOut(_ account: Account, isActive: Bool) async throws(AccountError) {
        let home = home(for: account, isActive: isActive)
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

    private func prepareUsage(for account: Account, isActive: Bool) async throws(AccountError) -> ProviderDriver.UsageRead {
        let home = home(for: account, isActive: isActive)
        _ = try identity(at: home, matching: account.identity)
        let connection = try await connection(for: home)
        return .request { () async throws(AccountError) in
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
            let package = NSWorkspace.shared.urlForApplication(withBundleIdentifier: Self.desktopBundleIdentifier).flatMap(Bundle.init(url:))?.url(forResource: "codex-cli", withExtension: nil)
            switch (package, try package?.appending(path: "codex-package.json").contents()) {
            case (let package?, let data?): return package.appending(path: try AccountError.catching { try JSONDecoder().decode(CodexPackage.self, from: data).entrypoint }).filePath
            default: throw AccountError(.notInstalled(.openAI))
            }
        case .failure(let error): throw AccountError(.openAI, child: ProcessError(.subprocess(error)))
        }
    }

    private func connection(for home: URL) async throws(AccountError) -> Connection<CodexProtocol.Method, AccountError> {
        let identity = try CodexAuthFile.read(in: home)?.identity
        switch servers[home] {
        case let server? where server.identity == identity && !server.connection.isClosed: return server.connection
        default: await stopServer(home)
        }
        let executable = try await resolveExecutable()
        try home.createDirectory()
        let excluded: Set<Environment.Key> = ["OPENAI_API_KEY", "OPENAI_BASE_URL", "OPENAI_ORG_ID", "OPENAI_PROJECT_ID"]
        let invocation = Configuration(
            executable: .path(executable), arguments: ["app-server"],
            environment: .custom(environment.filter { key, _ in !key.rawValue.hasPrefix("CODEX_") && !excluded.contains(key) }).updating(["CODEX_HOME": home.filePath.string]),
            platformOptions: .session(shutDownWithin: .seconds(2)))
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
