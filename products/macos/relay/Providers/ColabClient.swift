internal import Encoding
internal import Files
internal import Foundation
internal import MemberwiseInit
internal import Processes
internal import Subprocess
internal import System

// --- [TYPES] ---------------------------------------------------------------------------

nonisolated struct ColabLogin: ProviderLogin {
    private struct Document: Decodable {
        let type: String?
        let account: String?
        let refreshToken: String?
    }

    let data: Data
    let identity: AccountIdentity
    let renewed: Date?

    init?(_ data: Data) throws(AccountError) {
        let document = try AccountError.catching { try JSONDecoder.snakeCase.decode(Document.self, from: data) }
        switch (document.type, document.refreshToken) {
        case ("authorized_user", let token?) where !token.isEmpty:
            identity = try AccountIdentity(accountID: document.account?.lowercased(), organizationID: nil, email: document.account, plan: nil)
            (self.data, renewed) = (data, nil)
        default: return nil
        }
    }
}

@MemberwiseInit actor ColabClient: ProviderClient {
    nonisolated static let provider: Provider = .colab
    private static let scopes = ["openid", "https://www.googleapis.com/auth/cloud-platform", "https://www.googleapis.com/auth/userinfo.email", "https://www.googleapis.com/auth/colaboratory"].joined(
        separator: ",")

    @Init(.ignore) var remembered: ColabLogin? = nil
    let locations: FileLocations
    let environment: [Subprocess.Environment.Key: String]

    private func file(of store: LoginStore) -> URL { store.resolve(active: locations.colabActiveFile, saved: locations.colabFile) }

    // --- [STORES]

    func read(_ store: LoginStore) throws(AccountError) -> StoredLogin<ColabLogin> {
        try AccountError.catching { try file(of: store).contents() }.flatMap(ColabLogin.init).map(StoredLogin.held) ?? .ended(.missing, of: nil)
    }

    func write(_ login: ColabLogin, to store: LoginStore) async throws(AccountError) {
        let target = file(of: store)
        try AccountError.catching { try target.deletingLastPathComponent().createDirectory(permissions: .ownerReadWriteExecute) }
        try await target.write(login.data)
    }

    func activeLoginChanges() -> [any AsyncSequence<Void, any Error> & Sendable] { [FileEvent.contentChanges(of: locations.colabActiveFile)] }

    // --- [SIGN_IN]

    func authenticate(id: UUID, as expected: AccountIdentity?) async throws(AccountError) {
        let target = locations.colabFile(id)
        let folder = target.deletingLastPathComponent()
        try AccountError.catching { try folder.createDirectory(permissions: .ownerReadWriteExecute) }
        let account: [String] = expected?.email.map { [$0] } ?? []
        let gcloud = ProviderTool(.colab, .name("gcloud"), environment: environment, withholding: ["CLOUDSDK_", "GOOGLE_APPLICATION_CREDENTIALS"])
        try await folder.withTemporaryDirectory(prefix: "gcloud") { staging async throws(AccountError) in
            let configuration = try AccountError.catching { try staging.localPath.string }
            try await gcloud.run(
                Arguments(["auth", "application-default", "login"] + account + ["--scopes=\(Self.scopes)"]), ["CLOUDSDK_CONFIG": configuration], in: staging, within: ProviderTool.signInLimit,
                output: .discarded)
            let credentials = try AccountError.catching { try staging.appending(path: "application_default_credentials.json").contents() }
            try await target.write(AccountError.require(credentials, or: .signInRequired(.colab, .missing)))
        }
    }

    func endLogin(of _: Account, in store: LoginStore) throws(AccountError) { _ = try AccountError.catching { try file(of: store).remove() } }

    // --- [USAGE]

    func usage(of account: Account, in store: LoginStore) throws(AccountError) -> @Sendable () async throws(AccountError) -> (AccountIdentity, AccountUsage) {
        _ = try read(store).login(of: account, in: store)
        let login = try AccountError.catching { try file(of: store).localPath.string }
        let colab = ProviderTool(.colab, .name("colab"), environment: environment)
        return { [home = locations.home] () async throws(AccountError) in
            do throws(AccountError) {
                let printed = try await colab.run(
                    ["--auth", "adc", "usage"], ["GOOGLE_APPLICATION_CREDENTIALS": login, "COLAB_CLI_PUBLIC_API": "true"], in: home, output: .string(limit: Configuration.outputByteLimit))
                return (account.identity, try AccountUsage(observedAt: .now, balance: .init(colab: printed)))
            } catch .process(.exit(_, _, let standardError)) where !Task.isCancelled && (standardError.contains("invalid_grant") || standardError.contains("RefreshError")) {
                throw AccountError.signInRequired(.colab, .ended)
            }
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

nonisolated extension AccountUsage.CreditBalance {
    fileprivate init(colab output: String) throws(AccountError) {
        let balance = output.firstMatch(of: #/Current balance:\s+([0-9]+(?:\.[0-9]+)?)/#).flatMap { Double($0.1) }
        let rate = output.firstMatch(of: #/Usage rate:\s+([0-9]+(?:\.[0-9]+)?)/#).flatMap { Double($0.1) }
        let active = output.firstMatch(of: #/Active assignments:\s+([0-9]+)/#).flatMap { Int($0.1) }
        switch (balance, rate, active) {
        case (let balance?, let rate?, let active?) where balance.isFinite && rate.isFinite: self.init(remaining: balance, hourlyRate: rate, activeAssignments: active)
        default: throw AccountError.usageUnavailable(.colab)
        }
    }
}
