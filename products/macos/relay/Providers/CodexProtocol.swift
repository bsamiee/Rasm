internal import Algorithms
internal import CasePathsCore
internal import Encoding
internal import Foundation
internal import Hosting
internal import IdentifiedCollections
internal import JSONRPC
internal import OrderedCollections

// --- [TYPES] ---------------------------------------------------------------------------

nonisolated enum CodexProtocol {
    // --- [REQUESTS]

    struct InitializeParams: Encodable, Sendable {
        struct ClientInfo: Encodable, Sendable {
            let name: String = AppIdentity.current.identifier
            let title: String? = Bundle.main.object(forInfoDictionaryKey: kCFBundleNameKey as String) as? String
            let version: String? = AppIdentity.current.version
        }

        struct Capabilities: Encodable, Sendable { let experimentalApi: Bool = true }

        let clientInfo = ClientInfo()
        let capabilities = Capabilities()
    }

    struct ConfigReadParams: Encodable, Sendable { let includeLayers: Bool }

    struct AccountReadParams: Encodable, Sendable { let refreshToken: Bool }

    struct RateLimitsReadParams: Encodable, Sendable { let excludeResetCreditDetails: Bool }

    struct LoginStartParams: Encodable, Sendable { let type = AccountRead.ProviderAccount.Kind.chatgpt.rawValue }

    struct LoginCancelParams: Encodable, Sendable { let loginId: String }

    // --- [MESSAGES]

    enum AuthCredentialsStore: String, Sendable { case file, keyring, auto, ephemeral }

    struct EffectiveConfig: Decodable, Sendable {
        struct Config: Decodable, Sendable {
            enum CodingKeys: String, CodingKey {
                case cliAuthCredentialsStore = "cli_auth_credentials_store"
                case forcedChatgptWorkspaceId = "forced_chatgpt_workspace_id"
            }

            let cliAuthCredentialsStore: OpenEnum<AuthCredentialsStore>?
            let forcedChatgptWorkspaceId: JSONValue?
        }

        let config: Config
    }

    struct AccountRead: Decodable, Sendable {
        struct ProviderAccount: Decodable, Sendable {
            enum Kind: String, Sendable { case apiKey, chatgpt, amazonBedrock, gcp }

            let type: OpenEnum<Kind>
            let email: String?
            let planType: String?
            let workspaceName: String?
        }

        struct WorkspaceRouting: Decodable, Sendable { let chatgptAccountId: String }

        let account: ProviderAccount?
        let userId: String?
        let workspaceRouting: WorkspaceRouting?
        let requiresOpenaiAuth: Bool

        var signIn: SignInCause? { account == nil && requiresOpenaiAuth ? .ended : nil }

        private func holds(_ identity: AccountIdentity) -> Bool { account?.type == .known(.chatgpt) && userId == identity.accountID && workspaceRouting?.chatgptAccountId == identity.organizationID }

        func requireAccount(_ expected: AccountIdentity?) throws(AccountError) {
            switch expected {
            case let identity? where !holds(identity): throw AccountError.otherAccountActive(.openAI, held: account?.email)
            case .some, nil: break
            }
        }

        func enriching(_ identity: AccountIdentity) throws(AccountError) -> AccountIdentity {
            switch (userId, workspaceRouting, account) {
            case (_, let route?, _) where route.chatgptAccountId != identity.organizationID: throw AccountError.usageWorkspaceMismatch(reported: route.chatgptAccountId)
            case (let user?, _, _) where user != identity.accountID: throw AccountError.identityUnconfirmed
            case (_, _, let account?) where holds(identity): identity.enriched(email: account.email, plan: account.planType == "unknown" ? nil : account.planType, workspaceName: account.workspaceName)
            default: identity
            }
        }
    }

    struct RateLimitWindow: Decodable, Sendable {
        let usedPercent: Int32
        let windowDurationMins: AccountUsage.Reported<Int>?
        let resetsAt: AccountUsage.Reported<Int>?

        var minutes: Int? { windowDurationMins?.value.flatMap { minutes in minutes > 0 ? minutes : nil } }
    }

    struct RateLimitSnapshot: Decodable, Sendable {
        enum Reached: String, Sendable {
            case rateLimitReached = "rate_limit_reached"
            case workspaceOwnerCreditsDepleted = "workspace_owner_credits_depleted"
            case workspaceMemberCreditsDepleted = "workspace_member_credits_depleted"
            case workspaceOwnerUsageLimitReached = "workspace_owner_usage_limit_reached"
            case workspaceMemberUsageLimitReached = "workspace_member_usage_limit_reached"

            var restriction: AccountUsage.Restriction {
                switch self {
                case .rateLimitReached: .rateLimit
                case .workspaceOwnerCreditsDepleted, .workspaceMemberCreditsDepleted: .workspaceCredits
                case .workspaceOwnerUsageLimitReached, .workspaceMemberUsageLimitReached: .workspaceUsage
                }
            }
        }

        struct SpendControl: Decodable, Sendable {
            let limit: String
            let used: String?
            let unit: String?
            let remainingPercent: AccountUsage.Reported<Int>?
            let resetsAt: AccountUsage.Reported<Int>?

            private var isUnlimited: Bool { limit == "unlimited" }

            func window(in bucketID: String?, named name: String?, observedAt: Date) -> Relay.RateLimitWindow? {
                (isUnlimited ? nil : remainingPercent?.value).flatMap { remaining in
                    let percent = Relay.RateLimitWindow.validPercent.upperBound - Double(remaining)
                    return .init(reported: RateLimitKind(.spendControl(bucketID)), percent: percent, resetsAt: resetsAt?.value, observedAt: observedAt, bucketName: name)
                }
            }

            var unlimitedSpend: AccountUsage.UnlimitedSpend? {
                let amount = (isUnlimited ? used : nil).flatMap { Decimal(string: $0, locale: Locale(identifier: "en_US_POSIX")) }
                return amount.map { amount in .init(amount: amount, unit: unit.map(AccountUsage.SpendUnit.init(rawValue:)) ?? .credit) }
            }
        }

        let limitId: String?
        let limitName: AccountUsage.Reported<String>?
        let normalModelSlug: String?
        let primary: AccountUsage.Reported<RateLimitWindow>?
        let secondary: AccountUsage.Reported<RateLimitWindow>?
        let individualLimit: AccountUsage.Reported<SpendControl>?
        let spendControlReached: Bool?
        let rateLimitReachedType: OpenEnum<Reached>?

        var name: String? { limitName?.value?.filled ?? normalModelSlug?.filled }

        func windows(in bucketID: String?, named name: String?, observedAt: Date) -> [Relay.RateLimitWindow] {
            [(primary?.value, false), (secondary?.value, true)].compactMap { reported, isSecondary in
                reported.flatMap { window in
                    .init(
                        reported: RateLimitKind(bucketID.map(RateLimitKind.Scope.metered) ?? .account, minutes: window.minutes, isSecondary: isSecondary && window.minutes == nil),
                        percent: Double(window.usedPercent), resetsAt: window.resetsAt?.value, observedAt: observedAt, bucketName: name)
                }
            }
        }
    }

    struct AccountRateLimits: Decodable, Sendable {
        let accountId: String?
        let ordinaryUsageAllowed: Bool?
        let rateLimits: AccountUsage.Reported<RateLimitSnapshot>?
        let rateLimitsByLimitId: AccountUsage.Reported<[String: AccountUsage.Reported<RateLimitSnapshot>]>?

        func usage(identity: AccountIdentity, observedAt: Date) throws(AccountError) -> AccountUsage {
            switch accountId {
            case let account? where account != identity.organizationID: throw AccountError.usageWorkspaceMismatch(reported: account)
            default: return try usage(observedAt: observedAt)
            }
        }

        private func usage(observedAt: Date) throws(AccountError) -> AccountUsage {
            let codex = "codex"
            let reports = rateLimitsByLimitId?.value?.compactMapValues(\.value) ?? [:]
            let listed = reports.filter { id, report in (report.limitId ?? id) == id }.mapValues { [$0] }
            let legacy = (rateLimits?.value).map { snapshot in [snapshot.limitId ?? codex: [snapshot]] } ?? [:]
            let buckets = listed.merging(legacy) { stated, legacy in stated + legacy }
            let names = buckets.filter { id, _ in id != codex }.compactMapKeyedValues { id, sources in sources.firstNonNil(\.name) ?? id }
            let occurrences = names.values.lazy.map { ($0, 1) }
            let uses = [String: Int](occurrences, uniquingKeysWith: +)
            let windows = buckets.sorted { first, second in second.key != codex && (first.key == codex || first.key < second.key) }.flatMap { id, sources in
                let bucket = names[id].map { name in (id: id, name: uses[name] == 1 ? name : "\(name) (\(id))") }
                let rolling = OrderedDictionary(
                    sources.flatMap { source in OrderedDictionary(grouping: source.windows(in: bucket?.id, named: bucket?.name, observedAt: observedAt), by: \.kind) },
                    uniquingKeysWith: { stated, _ in stated })
                return rolling.values.joined().sorted { lhs, rhs in (lhs.kind.minutes ?? 0) < (rhs.kind.minutes ?? 0) }
                    + sources.lazy.compactMap { $0.individualLimit?.value }.prefix(1).compactMap { limit in limit.window(in: bucket?.id, named: bucket?.name, observedAt: observedAt) }
            }
            let account = buckets[codex] ?? []
            let reached = account.firstNonNil { source -> AccountUsage.Restriction? in
                switch source.rateLimitReachedType {
                case .known(let reason): reason.restriction
                case .unknown, nil: nil
                }
            }
            let stated: [AccountUsage.Restriction: Bool?] = [.spendControl: account.firstNonNil(\.spendControlReached), .includedUsage: ordinaryUsageAllowed.map(!)]
            let blocks = stated.compactMapValues(\.self).merging(reached.map { [$0: true] } ?? [:]) { _, reached in reached }
            let spend = account.firstNonNil(\.individualLimit?.value)?.unlimitedSpend
            return switch windows {
            case []: throw AccountError.usageUnavailable(.openAI, blocks: blocks, unlimitedSpend: spend)
            default: AccountUsage(windows: IdentifiedArray(tightest: windows), observedAt: observedAt, blocks: blocks, unlimitedSpend: spend)
            }
        }
    }

    struct LoginStarted: Decodable, Sendable {
        let loginId: String
        let authUrl: URL
    }

    struct LoginCompleted: Decodable, Sendable {
        let loginId: String?
        let success: Bool
        let error: String?
    }
}

nonisolated struct CodexLogin: ProviderLogin {
    private struct Document: Decodable, Sendable {
        struct Tokens: Decodable, Sendable {
            let idToken: String?
            let accessToken: String?
            let accountId: String?
        }

        let authMode: OpenEnum<CodexProtocol.AccountRead.ProviderAccount.Kind>?
        let tokens: Tokens?
        let lastRefresh: AccountUsage.Reported<Date>?
    }

    private struct Claims: Decodable, Sendable {
        enum CodingKeys: String, CodingKey {
            case email
            case profile = "https://api.openai.com/profile"
            case auth = "https://api.openai.com/auth"
        }

        struct Profile: Decodable, Sendable { let email: String? }

        struct Auth: Decodable, Sendable {
            let chatgptUserId: String?
            let userId: String?
            let chatgptPlanType: String?
        }

        let email: String?
        let profile: Profile?
        let auth: Auth?
    }

    private struct Expiry: Decodable, Sendable { let exp: TimeInterval? }

    private static let decoder = JSONDecoder(dateDecodingStrategy: .iso8601, keyDecodingStrategy: .convertFromSnakeCase)
    private static let renewal: (window: TimeInterval, interval: TimeInterval) = (5 * 60, 8 * 24 * 60 * 60)

    let data: Data
    let identity: AccountIdentity
    let renewed: Date?
    let renewsAt: Date?

    static func file(in home: URL) -> URL { home.appending(path: "auth.json") }

    static func stored(in home: URL) throws(AccountError) -> StoredLogin<Self> {
        switch try file(in: home).contents() {
        case nil: return .ended(.missing, of: nil)
        case let data?:
            let document = try AccountError.catching { try decoder.decode(Document.self, from: data) }
            switch (document.authMode, document.tokens, document.tokens?.idToken) {
            case (let mode?, _, _) where mode != .known(.chatgpt): return .unidentified(AccountError.unmanagedActiveLogin)
            case (_, nil, _): return .unidentified(AccountError.unmanagedActiveLogin)
            case (_, _, nil): throw AccountError.identityUnconfirmed
            case (_, let tokens?, let token?):
                let claims: Claims = try decodeClaims(token)
                let auth = claims.auth
                switch (auth?.chatgptUserId ?? auth?.userId, tokens.accountId) {
                case (let person?, let workspace?):
                    let identity = try AccountIdentity(accountID: person, organizationID: workspace, email: claims.email ?? claims.profile?.email, plan: auth?.chatgptPlanType)
                    let expiry = tokens.accessToken.flatMap { token in Result { () throws(AccountError) -> Expiry in try decodeClaims(token) }[case: \.success]?.exp }
                    let renewed = document.lastRefresh?.value
                    let renewsAt = expiry.map { seconds in Date(timeIntervalSince1970: seconds - renewal.window) } ?? renewed?.addingTimeInterval(renewal.interval)
                    return .held(Self(data: data, identity: identity, renewed: renewed, renewsAt: renewsAt))
                default: throw AccountError.identityUnconfirmed
                }
            }
        }
    }

    private static func decodeClaims<Value: Decodable>(_ token: String) throws(AccountError) -> Value {
        let segments = token.split(separator: ".")
        let encoded = segments.count == 3 ? String(segments[1]).replacing("-", with: "+").replacing("_", with: "/") : ""
        return switch Data(base64Encoded: encoded.padding(toLength: (encoded.count + 3) / 4 * 4, withPad: "=", startingAt: 0)) {
        case let payload? where !payload.isEmpty: try AccountError.catching { try decoder.decode(Value.self, from: payload) }
        default: throw AccountError.idTokenMalformed
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

nonisolated extension Account {
    var planLabel: String? {
        let plan = provider == .openAI ? identity.plan : nil
        return plan.map { plan in
            switch plan.lowercased() {
            case "prolite": "Pro 100"
            case "pro": "Pro 200"
            case "promax": "Pro 500"
            case "self_serve_business_prolite": "Business Premium"
            case "team", "self_serve_business_usage_based": "Business"
            default: plan.capitalized
            }
        }
    }
}

nonisolated extension RateLimitWindow {
    fileprivate init?(reported kind: RateLimitKind, percent: Double, resetsAt: Int?, observedAt: Date, bucketName: String?) {
        switch percent {
        case Self.validPercent:
            (self.kind, self.percent, self.resetsAt, self.observedAt, self.bucketName) = (kind, percent, resetsAt.map { Date(timeIntervalSince1970: TimeInterval($0)) }, observedAt, bucketName)
        default: return nil
        }
    }
}

nonisolated extension RemoteMethod<CodexProtocol.InitializeParams, JSONValue> { static var initialize: Self { "initialize" } }

nonisolated extension RemoteMethod<Never, Never> { static var initialized: Self { "initialized" } }

nonisolated extension RemoteMethod<CodexProtocol.ConfigReadParams, CodexProtocol.EffectiveConfig> { static var configRead: Self { "config/read" } }

nonisolated extension RemoteMethod<CodexProtocol.AccountReadParams, CodexProtocol.AccountRead> { static var accountRead: Self { "account/read" } }

nonisolated extension RemoteMethod<CodexProtocol.RateLimitsReadParams, CodexProtocol.AccountRateLimits> { static var accountRateLimitsRead: Self { "account/rateLimits/read" } }

nonisolated extension RemoteMethod<CodexProtocol.LoginStartParams, CodexProtocol.LoginStarted> { static var accountLoginStart: Self { "account/login/start" } }

nonisolated extension RemoteMethod<CodexProtocol.LoginCompleted, Never> { static var accountLoginCompleted: Self { "account/login/completed" } }

nonisolated extension RemoteMethod<CodexProtocol.LoginCancelParams, JSONValue> { static var accountLoginCancel: Self { "account/login/cancel" } }

nonisolated extension RemoteMethod<Never, JSONValue> { static var accountLogout: Self { "account/logout" } }
