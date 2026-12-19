internal import Encoding
internal import Files
internal import Foundation
internal import Processes
internal import Subprocess
internal import System

// --- [MODELS] --------------------------------------------------------------------------

nonisolated struct ColabLogin: ProviderLogin {
    private struct Document: Decodable {
        let type: String?
        let account: String?
        let refreshToken: String?
    }

    private static let decoder = JSONDecoder(dateDecodingStrategy: .iso8601, keyDecodingStrategy: .convertFromSnakeCase)

    let data: Data
    let identity: AccountIdentity
    let renewed: Date?

    init?(_ data: Data) throws(AccountError) {
        let document = try AccountError.catching { try Self.decoder.decode(Document.self, from: data) }
        switch (document.type, document.refreshToken) {
        case ("authorized_user", let token?) where !token.isEmpty:
            identity = try AccountIdentity(accountID: document.account?.lowercased(), organizationID: nil, email: document.account, plan: nil)
            (self.data, renewed) = (data, nil)
        default: return nil
        }
    }
}

nonisolated struct ColabUsageReport: Sendable {
    let balance: Double
    let hourlyRate: Double
    let activeAssignments: Int

    static func parse(_ output: String) throws(AccountError) -> Self {
        let balance = output.firstMatch(of: #/Current balance:\s+([0-9]+(?:\.[0-9]+)?)/#).flatMap { match in Double(match.output.1) }
        let rate = output.firstMatch(of: #/Usage rate:\s+([0-9]+(?:\.[0-9]+)?)/#).flatMap { match in Double(match.output.1) }
        let active = output.firstMatch(of: #/Active assignments:\s+([0-9]+)/#).flatMap { match in Int(match.output.1) }
        return switch (balance, rate, active) {
        case (let balance?, let rate?, let active?) where balance.isFinite && rate.isFinite: Self(balance: balance, hourlyRate: rate, activeAssignments: active)
        default: throw AccountError(.usageUnavailable(.colab))
        }
    }

    func usage(observedAt: Date) -> AccountUsage {
        AccountUsage(
            windows: [], ordinaryUsageAllowed: nil, observedAt: observedAt, signInExpiresAt: nil,
            balance: .init(remaining: balance, unit: .computeUnit, hourlyRate: hourlyRate, activeAssignments: activeAssignments))
    }
}

// --- [SERVICES] ------------------------------------------------------------------------

actor ColabClient: ProviderClient {
    // --- [STATE]

    nonisolated static let provider: Provider = .colab
    private static let usageLimit: Duration = .seconds(30)
    private static let signInLimit: Duration = .seconds(300)
    private static let scopes = ["openid", "https://www.googleapis.com/auth/cloud-platform", "https://www.googleapis.com/auth/userinfo.email", "https://www.googleapis.com/auth/colaboratory"].joined(
        separator: ",")

    var remembered: ColabLogin?
    private let locations: FileLocations
    private let environment: [Subprocess.Environment.Key: String]

    init(locations: FileLocations, environment: [Subprocess.Environment.Key: String]) { (self.locations, self.environment) = (locations, environment) }

    private func file(of store: LoginStore) -> URL {
        switch store {
        case .active: locations.colabActiveFile
        case .saved(let id): locations.colabFile(id)
        }
    }

    // --- [STORES]

    func read(_ store: LoginStore) throws(AccountError) -> StoredLogin<ColabLogin> { try file(of: store).contents().flatMap(ColabLogin.init).map(StoredLogin.held) ?? .ended(.missing, of: nil) }

    func write(_ login: ColabLogin, to store: LoginStore) async throws(AccountError) {
        let target = file(of: store)
        try target.deletingLastPathComponent().createDirectory(permissions: .ownerReadWriteExecute)
        try await login.data.write(to: target)
    }

    func activeLoginChanges() -> [any AsyncSequence<Void, any Error> & Sendable] { [FileEvent.contentChanges(of: locations.colabActiveFile)] }

    // --- [SIGN_IN]

    func authenticate(id: UUID, as expected: AccountIdentity?) async throws(AccountError) {
        let target = locations.colabFile(id)
        let staging = target.deletingLastPathComponent().appending(path: "gcloud-\(UUID().uuidString)", directoryHint: .isDirectory)
        try staging.createDirectory(permissions: .ownerReadWriteExecute)
        let account: [String] = expected?.email.map { [$0] } ?? []
        let invocation = Configuration(
            executable: .name("gcloud"), arguments: Arguments(["auth", "application-default", "login"] + account + ["--scopes=\(Self.scopes)"]),
            environment: .custom(environment.filter { key, _ in !key.rawValue.hasPrefix("CLOUDSDK_") && key != "GOOGLE_APPLICATION_CREDENTIALS" }).updating(["CLOUDSDK_CONFIG": staging.filePath.string]
            ), workingDirectory: staging.filePath, platformOptions: .session(shutDownWithin: .seconds(2)))
        let outcome = await Result { () async throws(AccountError) in
            do throws(ProcessError) {
                _ = try await invocation.run(input: .none, output: .discarded, error: .string(limit: Configuration.outputByteLimit), within: Self.signInLimit, clock: SuspendingClock()) { _ in }
            } catch { throw AccountError(.colab, child: error) }
            switch try staging.appending(path: "application_default_credentials.json").contents() {
            case let data?: try await data.write(to: target)
            case nil: throw AccountError(.signInRequired(.colab, .missing))
            }
        }
        let cleanup = Result { () throws(AccountError) in try staging.remove() }
        switch outcome {
        case .success: try cleanup.get()
        case .failure(let error): throw error.releasing(cleanup)
        }
    }

    func endLogin(of _: Account, in store: LoginStore) throws(AccountError) {
        switch store {
        case .active: try locations.colabActiveFile.remove()
        case .saved: break
        }
    }

    // --- [USAGE]

    func usage(of account: Account, in store: LoginStore) throws(AccountError) -> @Sendable () async throws(AccountError) -> (AccountIdentity, AccountUsage) {
        _ = try read(store).login(of: account, in: store)
        let credentials = file(of: store)
        return { () async throws(AccountError) in (account.identity, try await self.report(for: credentials)) }
    }

    private func report(for credentials: URL) async throws(AccountError) -> AccountUsage {
        let invocation = Configuration(
            executable: .name("colab"), arguments: ["--auth", "adc", "usage"],
            environment: .custom(environment).updating(["GOOGLE_APPLICATION_CREDENTIALS": credentials.filePath.string, "COLAB_CLI_PUBLIC_API": "true"]), workingDirectory: locations.home.filePath,
            platformOptions: .session(shutDownWithin: .seconds(1)))
        let output = try await text(of: invocation, within: Self.usageLimit)
        return try ColabUsageReport.parse(output).usage(observedAt: Date())
    }

    private func text(of invocation: Configuration, within limit: Duration) async throws(AccountError) -> String {
        do throws(ProcessError) {
            return try await invocation.run(
                input: .none, output: .string(limit: Configuration.outputByteLimit), error: .string(limit: Configuration.outputByteLimit), within: limit, clock: SuspendingClock()
            ) { _ in }.standardOutput
        } catch {
            let revoked =
                switch error.reason {
                case .exit(_, _, let standardError): standardError.contains("invalid_grant") || standardError.contains("RefreshError")
                default: false
                }
            throw revoked ? AccountError(.signInRequired(.colab, .ended)) : AccountError(.colab, child: error)
        }
    }
}
