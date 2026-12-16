internal import Applications
internal import CasePathsCore
internal import Encoding
internal import Foundation
internal import Hosting

// --- [MODELS] --------------------------------------------------------------------------

nonisolated enum CodexProtocol {
    // --- [JSON_RPC]

    enum Method: String, Sendable {
        case initialize
        case initialized
        case configRead = "config/read"
        case accountRead = "account/read"
        case accountRateLimitsRead = "account/rateLimits/read"
        case accountLoginStart = "account/login/start"
        case accountLoginCompleted = "account/login/completed"
        case accountLoginCancel = "account/login/cancel"
        case accountLogout = "account/logout"
    }

    // --- [PRESENTATION]

    static func planLabel(_ plan: String) -> String? {
        let value = plan.trimmingCharacters(in: .whitespacesAndNewlines)
        return switch value.lowercased() {
        case "": nil
        case "prolite": "Pro 100"
        case "pro": "Pro 200"
        case "promax": "Pro 500"
        case "self_serve_business_prolite": "Business Premium"
        case "team", "self_serve_business_usage_based": "Business"
        default: value.capitalized
        }
    }

    // --- [REQUESTS]

    static let authMode: String = "chatgpt"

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

    struct LoginStartParams: Encodable, Sendable { let type: String = authMode }

    struct LoginCancelParams: Encodable, Sendable { let loginId: String }

    // --- [MESSAGES]

    struct AccountRead: Decodable, Sendable {
        struct ProviderAccount: Decodable, Sendable {
            enum Kind: String, Sendable { case apiKey, chatgpt, amazonBedrock, gcp }

            let type: Lenient<Kind>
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

        func holds(_ identity: AccountIdentity) -> Bool {
            account?.type == .known(.chatgpt) && userId == identity.accountID && workspaceRouting?.chatgptAccountId == identity.organizationID
        }

        func enrich(_ identity: AccountIdentity) -> AccountIdentity {
            switch account {
            case let account? where holds(identity): identity.enrich(email: account.email, plan: account.planType == "unknown" ? nil : account.planType, workspaceName: account.workspaceName)
            case .some, nil: identity
            }
        }
    }

    struct RateLimitWindow: Decodable, Sendable {
        private enum CodingKeys: CodingKey { case usedPercent, windowDurationMins, resetsAt }

        let usedPercent: Int32
        let windowDurationMins: Int?
        let resetsAt: Int?

        init(from decoder: any Decoder) throws(DecodingError) {
            (usedPercent, windowDurationMins, resetsAt) = try DecodingError.converting(at: decoder.codingPath) {
                let fields = try decoder.container(keyedBy: CodingKeys.self)
                let duration: Int? =
                    switch Result(catching: { try fields.decodeIfPresent(Int.self, forKey: .windowDurationMins) }) {
                    case .success(let minutes?) where minutes > 0: minutes
                    default: nil
                    }
                let reset: Int? =
                    switch Result(catching: { try fields.decodeIfPresent(Int.self, forKey: .resetsAt) }) {
                    case .success(let timestamp): timestamp
                    case .failure: nil
                    }
                return (try fields.decode(Int32.self, forKey: .usedPercent), duration, reset)
            }
        }
    }

    struct RateLimitSnapshot: Decodable, Sendable {
        static let codexLimitID: String = "codex"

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
            let used: String
            let unit: Lenient<AccountUsage.SpendUnit>?
            let remainingPercent: Int
            let resetsAt: Int

            var available: Double? {
                switch limit {
                case "unlimited": nil
                default: Relay.RateLimitWindow.validPercent.contains(Double(remainingPercent)) ? Double(remainingPercent) : nil
                }
            }

            var unlimitedSpend: AccountUsage.UnlimitedSpend? {
                let resolvedUnit: AccountUsage.SpendUnit? =
                    switch unit {
                    case .known(let value): value
                    case .unknown: nil
                    case nil: .credit
                    }
                return switch (limit, Decimal(string: used, locale: Locale(identifier: "en_US_POSIX"))) {
                case ("unlimited", let amount?): .init(amount: amount, unit: resolvedUnit)
                default: nil
                }
            }
        }

        let limitId: String?
        let limitName: AccountUsage.Reported<String>?
        let normalModelSlug: String?
        let primary: AccountUsage.Reported<RateLimitWindow>?
        let secondary: AccountUsage.Reported<RateLimitWindow>?
        let individualLimit: AccountUsage.Reported<SpendControl>?
        let spendControlReached: Bool?
        let rateLimitReachedType: Lenient<Reached>?

        func windows(in bucketID: String?) -> [(kind: RateLimitKind, window: RateLimitWindow)] {
            [(primary?.value, false), (secondary?.value, true)].compactMap { reported, isSecondary in
                reported.flatMap { window in
                    let kind: RateLimitKind =
                        switch (bucketID, window.windowDurationMins, isSecondary) {
                        case (let id, nil, true): .secondaryInterval(id: id)
                        case (let id?, let minutes, _): .metered(id: id, minutes: minutes)
                        case (nil, let minutes?, _) where minutes == RateLimitKind.weeklyMinutes: .weekly
                        case (nil, let minutes, _): .interval(minutes: minutes)
                        }
                    return Relay.RateLimitWindow.validPercent.contains(Double(window.usedPercent)) ? (kind, window) : nil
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
            case let account? where account != identity.organizationID: throw AccountError(.usageWorkspaceMismatch(reported: account))
            default: return try usage(observedAt: observedAt)
            }
        }

        private func usage(observedAt: Date) throws(AccountError) -> AccountUsage {
            let codex = RateLimitSnapshot.codexLimitID
            let legacy = rateLimits?.value
            let legacyID = legacy?.limitId ?? codex
            let buckets = rateLimitsByLimitId?.value?.compactMapValues(\.value).filter { id, snapshot in (snapshot.limitId ?? id) == id } ?? [:]
            let ids = Set(buckets.keys).union(legacy == nil ? [] : [legacyID]).sorted { first, second in (first == codex ? 0 : 1, first) < (second == codex ? 0 : 1, second) }
            let account = [buckets[codex], legacyID == codex ? legacy : nil].compactMap(\.self)
            let spendReached = account.lazy.compactMap(\.spendControlReached).first
            let restriction: AccountUsage.Restriction? =
                switch account.lazy.compactMap(\.rateLimitReachedType).first {
                case .known(let kind): kind.restriction
                default: nil
                }
            let unlimited = account.lazy.compactMap { $0.individualLimit?.value }.first?.unlimitedSpend
            let reports = ids.map { id -> (id: String, sources: [RateLimitSnapshot], name: String?) in
                let sources = [buckets[id], id == legacyID ? legacy : nil].compactMap(\.self)
                let label = sources.lazy.flatMap { [$0.limitName?.value, $0.normalModelSlug].compactMap(\.self) }.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.first { !$0.isEmpty }
                return (id, sources, id == codex ? nil : label ?? id)
            }
            let repeatedNames = Set(Dictionary(grouping: reports.compactMap(\.name), by: \.self).filter { $0.value.count > 1 }.keys)
            let windows = reports.flatMap { id, sources, label -> [(kind: RateLimitKind, percent: Double, reset: Int?, bucketName: String?)] in
                let bucketID = id == codex ? nil : id
                let name = label.map { repeatedNames.contains($0) ? "\($0) (\(id))" : $0 }
                let byKind = Dictionary(sources.flatMap { source in Dictionary(grouping: source.windows(in: bucketID), by: \.kind) }, uniquingKeysWith: { preferred, _ in preferred })
                let spend = sources.lazy.compactMap { $0.individualLimit?.value }.first.flatMap { limit in
                    limit.available.map { available in (RateLimitKind.spendControl(id: bucketID), 100 - available, Optional(limit.resetsAt), name) }
                }
                let secondary = RateLimitKind.secondaryInterval(id: bucketID)
                let rolling = byKind.values.joined().sorted { lhs, rhs in
                    (lhs.window.windowDurationMins ?? 0, lhs.kind == secondary ? 1 : 0) < (rhs.window.windowDurationMins ?? 0, rhs.kind == secondary ? 1 : 0)
                }.map { entry in (entry.kind, Double(entry.window.usedPercent), entry.window.resetsAt, name) }
                return rolling + [spend].compactMap(\.self)
            }
            switch (windows.isEmpty, ordinaryUsageAllowed, spendReached, restriction, unlimited) {
            case (true, nil, nil, nil, nil): throw AccountError(.usageUnavailable(.openAI))
            default:
                return try AccountUsage(
                    windows: windows, ordinaryUsageAllowed: ordinaryUsageAllowed, observedAt: observedAt, signInExpiresAt: nil, spendControlReached: spendReached, restriction: restriction,
                    unlimitedSpend: unlimited
                ) { entry throws(AccountError) in
                    try Relay.RateLimitWindow(kind: entry.kind, percent: entry.percent, resetsAt: entry.reset.map { Date(timeIntervalSince1970: TimeInterval($0)) }, bucketName: entry.bucketName)
                }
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

    enum AuthCredentialsStore: String, Sendable { case file, keyring, auto, ephemeral }

    struct EffectiveConfig: Decodable, Sendable {
        struct Config: Decodable, Sendable {
            enum CodingKeys: String, CodingKey {
                case cliAuthCredentialsStore = "cli_auth_credentials_store"
                case forcedChatgptWorkspaceId = "forced_chatgpt_workspace_id"
            }

            let cliAuthCredentialsStore: Lenient<AuthCredentialsStore>?
            let forcedChatgptWorkspaceId: JSONValue?
        }

        let config: Config
    }
}

nonisolated struct CodexLogin: ProviderLogin {
    private struct Document: Decodable, Sendable {
        struct Tokens: Decodable, Sendable {
            let idToken: String?
            let accessToken: String?
            let accountId: String?
        }

        let authMode: String?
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
            case (let mode?, _, _) where mode != CodexProtocol.authMode: return .unidentified(AccountError(.unmanagedActiveLogin))
            case (_, nil, _): return .unidentified(AccountError(.unmanagedActiveLogin))
            case (_, _, nil): throw AccountError(.identityUnconfirmed)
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
                default: throw AccountError(.identityUnconfirmed)
                }
            }
        }
    }

    private static func decodeClaims<Value: Decodable>(_ token: String) throws(AccountError) -> Value {
        let segments = token.split(separator: ".")
        let encoded = segments.count == 3 ? String(segments[1]).replacing("-", with: "+").replacing("_", with: "/") : ""
        return switch Data(base64Encoded: encoded.padding(toLength: (encoded.count + 3) / 4 * 4, withPad: "=", startingAt: 0)) {
        case let payload? where !payload.isEmpty: try AccountError.catching { try decoder.decode(Value.self, from: payload) }
        default: throw AccountError(.idTokenMalformed)
        }
    }
}
