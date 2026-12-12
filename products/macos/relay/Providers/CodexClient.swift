internal import AppKit
internal import CasePathsCore
internal import Concurrency
internal import Encoding
internal import Errors
internal import Files
internal import Foundation
internal import Logging
internal import Processes
internal import RPC
internal import Subprocess
internal import System
internal import Telemetry

// --- [MODELS] --------------------------------------------------------------------------

private nonisolated struct CodexPackage: Decodable { let entrypoint: String }

// --- [SERVICES] ------------------------------------------------------------------------

actor CodexClient {
    // --- [STATE]

    private static let desktopBundleIdentifier: String = "com.openai.codex"

    nonisolated let activeHome: URL
    private let locations: FileLocations
    private let environment: [Environment.Key: String]
    private let logger = Logger(label: String(reflecting: CodexClient.self))
    private var servers: [URL: (connection: RPCConnection<CodexProtocol.Method, DomainError<AccountReason>>, task: Task<Void, Never>, identity: AccountIdentity?)] = [:]

    init(locations: FileLocations, environment: [Environment.Key: String]) {
        self.locations = locations
        self.environment = environment
        activeHome =
            environment["CODEX_HOME"].flatMap { value in value.isEmpty ? nil : URL(filePath: value, directoryHint: .isDirectory) }
            ?? locations.home.appending(path: ".codex", directoryHint: .isDirectory)
    }

    nonisolated var activeAuthFile: URL { CodexAuthFile.file(in: activeHome) }

    private nonisolated func home(for account: Account, isActive: Bool) -> URL { isActive ? activeHome : locations.codexHome(account.id) }

    private func identity(at home: URL) throws(DomainError<AccountReason>) -> AccountIdentity {
        guard let identity = try CodexAuthFile.read(in: home)?.identity else { throw .init(subject: CodexAuthFile.file(in: home).lastPathComponent, reason: .signInRequired(.missing)) }
        return identity
    }

    nonisolated var driver: ProviderDriver {
        ProviderDriver(
            activeIdentity: { account async throws(DomainError<AccountReason>) in try await self.activeIdentity(active: account) },
            activate: { account, outgoing, _ async throws(DomainError<AccountReason>) in try await self.activate(account, outgoing: outgoing) },
            signIn: { target async throws(DomainError<AccountReason>) in .identity(try await self.signIn(target)) },
            signOut: { account, isActive async throws(DomainError<AccountReason>) in try await self.signOut(account, isActive: isActive) },
            deletePrivateStore: { id async throws(DomainError<AccountReason>) in try await self.deletePrivateStore(id: id) },
            usage: .polling { account, isActive async throws(DomainError<AccountReason>) in try await self.prepareUsage(for: account, isActive: isActive) })
    }

    // --- [ACTIVE_ACCOUNT]

    func activeIdentity(active _: Account?) throws(DomainError<AccountReason>) -> AccountIdentity? { try CodexAuthFile.read(in: activeHome)?.identity }

    // --- [SWITCHES]

    func preconditions() async throws(DomainError<AccountReason>) {
        let response = try await connection(for: activeHome).request(.configRead, params: CodexProtocol.ConfigReadParams(includeLayers: false), returning: CodexProtocol.EffectiveConfig.self)
        let store = response.config.cliAuthCredentialsStore ?? .known(.file)
        guard store == .known(.file) else { throw .init(.openAI, .keyringStorage) }
        guard response.config.forcedChatgptWorkspaceId == nil else { throw .init(.openAI, .forcedWorkspace) }
    }

    func activate(_ account: Account, outgoing: Account?) async throws(DomainError<AccountReason>) -> AccountIdentity {
        let incoming = locations.codexHome(account.id)
        guard NSRunningApplication.runningApplications(withBundleIdentifier: Self.desktopBundleIdentifier).allSatisfy(\.isTerminated) else {
            throw .init(subject: Provider.openAI.tool, reason: .desktopRunning)
        }
        try await preconditions()
        for home in [activeHome, incoming] + [outgoing.map { outgoing in locations.codexHome(outgoing.id) }].compactMap(\.self) { await stopServer(home) }
        guard let saved = try CodexAuthFile.read(in: incoming), let identity = saved.identity else { throw .init(.openAI, .signInRequired(.missing)) }
        guard identity.isSameAccount(as: account.identity) else { throw .init(.openAI, .signInRequired(.otherAccount)) }
        let active = try CodexAuthFile.read(in: activeHome)
        if active?.identity?.isSameAccount(as: account.identity) != true {
            guard active?.identity.map({ identity in outgoing?.identity.isSameAccount(as: identity) == true }) ?? (outgoing == nil) else { throw .init(.openAI, .activeAccountChanged) }
            if let outgoing, let active { try await active.data.write(to: CodexAuthFile.file(in: locations.codexHome(outgoing.id))) }
            try await saved.data.write(to: activeAuthFile)
            logger.notice("installed account auth file in active CODEX_HOME", metadata: Provider.openAI.metadata(account.id, ["outgoingSaved": .stringConvertible(outgoing != nil && active != nil)]))
        }
        try CodexAuthFile.file(in: incoming).remove()
        return identity
    }

    // --- [SIGN_IN]

    func signIn(_ target: SignInTarget) async throws(DomainError<AccountReason>) -> AccountIdentity {
        let (home, expected): (URL, AccountIdentity?) =
            switch target {
            case .newAccount(let id): (locations.codexHome(id), nil)
            case .account(let account, let isActive): (home(for: account, isActive: isActive), account.identity)
            }
        let connection = try await connection(for: home)
        try await Task.withTimeout(.seconds(300), expired: DomainError<AccountReason>(subject: "OpenAI sign-in", reason: .timedOut(.seconds(300)))) { () async throws(DomainError<AccountReason>) in
            let completions = connection.subscribe(.accountLoginCompleted, to: CodexProtocol.LoginCompleted.self)
            let started = try await connection.request(.accountLoginStart, params: CodexProtocol.LoginStartParams(), returning: CodexProtocol.LoginStarted.self)
            guard started.authUrl.scheme == "https", started.authUrl.host(percentEncoded: false) != nil else { throw .init(subject: "OpenAI sign-in page", reason: .missing) }
            guard NSWorkspace.shared.open(started.authUrl) else { throw .init(.openAI, .signInPageUnopened) }
            self.logger.info("opened OpenAI sign-in page", metadata: ["home": "\(home.path(percentEncoded: false), privacy: .private)"])
            let completion = await completions.first { received in received[case: \.success].map { completed in completed.loginId == started.loginId } ?? true }
            guard let completed = try completion?.get() else { throw .init(subject: "OpenAI sign-in", reason: .cancelled) }
            guard completed.success else { throw .init(.openAI, .signInRefused(reason: completed.error)) }
        }
        let identity = try identity(at: home)
        guard expected.map(identity.isSameAccount(as:)) ?? true else {
            throw .init(.openAI, .signInRequired(.otherAccount)).releasing(await Result { () async throws(DomainError<AccountReason>) in try await signOut(home: home) })
        }
        return identity
    }

    func signOut(_ account: Account, isActive: Bool) async throws(DomainError<AccountReason>) { try await signOut(home: home(for: account, isActive: isActive)) }

    func deletePrivateStore(id: UUID) async throws(DomainError<AccountReason>) {
        let home = locations.codexHome(id)
        await stopServer(home)
        try home.remove()
    }

    private func signOut(home: URL) async throws(DomainError<AccountReason>) {
        defer { await stopServer(home) }
        try await connection(for: home).request(.accountLogout)
    }

    // --- [USAGE]

    private func prepareUsage(for account: Account, isActive: Bool) async throws(DomainError<AccountReason>) -> ProviderDriver.UsageRead {
        let home = home(for: account, isActive: isActive)
        let identity = try identity(at: home)
        guard identity.isSameAccount(as: account.identity) else { throw .init(.openAI, isActive ? .activeAccountChanged : .signInRequired(.otherAccount)) }
        let connection = try await connection(for: home)
        return .request { () async throws(DomainError<AccountReason>) in
            let report = try await connection.request(
                .accountRateLimitsRead, params: CodexProtocol.RateLimitsReadParams(excludeResetCreditDetails: true), returning: CodexProtocol.AccountRateLimits.self)
            guard try CodexAuthFile.read(in: home)?.identity.map(identity.isSameAccount(as:)) == true else { throw .init(.openAI, isActive ? .activeAccountChanged : .signInRequired(.otherAccount)) }
            return try report.usage(identity: identity, observedAt: Date())
        }
    }

    // --- [SERVERS]

    func shutdown() async { for home in Array(servers.keys) { await stopServer(home) } }

    private func connection(for home: URL) async throws(DomainError<AccountReason>) -> RPCConnection<CodexProtocol.Method, DomainError<AccountReason>> {
        let identity = try CodexAuthFile.read(in: home)?.identity
        if let server = servers[home], server.identity == identity, !server.connection.isClosed { return server.connection }
        await stopServer(home)
        let executable: FilePath
        do throws(SubprocessError) { executable = try await Executable.name("codex").resolveExecutablePath(in: .custom(environment)) } catch  where error.code == .executableNotFound {
            guard let package = NSWorkspace.shared.urlForApplication(withBundleIdentifier: Self.desktopBundleIdentifier).flatMap(Bundle.init(url:))?.url(forResource: "codex-cli", withExtension: nil),
                let manifest = try package.appending(path: "codex-package.json").contents()
            else { throw .init(subject: Provider.openAI.tool, reason: .notInstalled) }
            let entrypoint = try DomainError<AccountReason>.catching(subject: "codex-package.json") { try JSONDecoder().decode(CodexPackage.self, from: manifest).entrypoint }
            executable = package.appending(path: entrypoint).filePath
        } catch { throw .init(subject: Provider.openAI.tool, reason: .process(DomainError<ProcessReason>(subject: "codex", error))) }
        try home.createDirectory()
        let excluded: Set<Environment.Key> = ["OPENAI_API_KEY", "OPENAI_BASE_URL", "OPENAI_ORG_ID", "OPENAI_PROJECT_ID"]
        let invocation = Configuration(
            executable: .path(executable), arguments: ["app-server"],
            environment: .custom(environment.filter { key, _ in !key.rawValue.hasPrefix("CODEX_") && !excluded.contains(key) }).updating(["CODEX_HOME": home.filePath.string]),
            platformOptions: .session(shutDownWithin: .seconds(2)))
        let subject = "Codex app server"
        let ready = Deferred<Result<RPCConnection<CodexProtocol.Method, DomainError<AccountReason>>, DomainError<AccountReason>>>()
        let task = Task(name: "codex app-server \(home.lastPathComponent)") { [logger] in
            let fields: Logger.Metadata = ["home": "\(home.path(percentEncoded: false), privacy: .private)", "executable": "\(executable.string, privacy: .private)"]
            do throws(DomainError<ProcessReason>) {
                let status = try await invocation.run(input: .inputWriter, output: .sequence, error: .sequence, subject: invocation.executable.description, accepting: { _ in true }) { execution in
                    logger.info("started codex app-server", metadata: fields.merging(["pid": "\(execution.processIdentifier, privacy: .public)"]) { _, stated in stated })
                    async let standardError: Void = {
                        do {
                            for try await line in execution.standardError.strings(separatedBy: .unicodeScalarSequence(["\n"]), bufferingPolicy: .unbounded) {
                                logger.debug("codex app-server wrote standard error", metadata: ["line": "\(line, privacy: .private)"])
                            }
                        } catch { logger.error("codex app-server standard error read failed", error: error) }
                    }()
                    await RPCConnection<CodexProtocol.Method, DomainError<AccountReason>>.run(
                        reading: execution.standardOutput.strings(separatedBy: .unicodeScalarSequence(["\n"]), bufferingPolicy: .unbounded).map { line in Data(line.utf8) },
                        writing: { line in _ = try await execution.standardInputWriter.write(line) }, timeout: .seconds(60),
                        handler: { _, _ throws(JSONRPCError) in throw JSONRPCError(code: -32601, message: "Relay provides no agent tools") },
                        failure: { failure in DomainError<AccountReason>(subject: subject, reason: failure.reason.is(\.cancelled) ? .cancelled : .rpc(failure)) }
                    ) { connection in
                        ready.resolve(
                            await Result { () async throws(DomainError<AccountReason>) in
                                try await connection.request(.initialize, params: CodexProtocol.InitializeParams())
                                try await connection.notify(.initialized)
                                return connection
                            })
                        _ = await connection.waitUntilClosed()
                    }
                    try await execution.standardInputWriter.finish()
                    await standardError
                }.terminationStatus
                ready.resolve(.failure(DomainError<AccountReason>(.openAI, child: DomainError<ProcessReason>(subject: invocation.executable.description, reason: .exit(status, standardError: "")))))
                logger.log(
                    level: Task.isCancelled ? .info : .notice, "codex app-server ended",
                    metadata: fields.merging(["status": "\(status, privacy: .public)", "stoppedByRelay": .stringConvertible(Task.isCancelled)]) { _, stated in stated })
            } catch { ready.resolve(.failure(DomainError<AccountReason>(.openAI, child: error))) }
        }
        do {
            let connection = try await ready.wait().get()
            servers[home] = (connection, task, identity)
            return connection
        } catch {
            task.cancel()
            await task.value
            throw .init(subject: subject, error)
        }
    }

    private func stopServer(_ home: URL) async {
        guard let server = servers.removeValue(forKey: home) else { return }
        logger.info("stopping codex app-server", metadata: ["home": "\(home.path(percentEncoded: false), privacy: .private)"])
        server.task.cancel()
        await server.task.value
    }
}
