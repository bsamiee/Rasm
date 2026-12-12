internal import Applications
internal import Encoding
internal import Foundation
import Hosting

// --- [MODELS] --------------------------------------------------------------------------

nonisolated enum CodexProtocol {
    // --- [JSON_RPC]

    enum Method: String, Sendable {
        case initialize
        case initialized
        case configRead = "config/read"
        case accountRateLimitsRead = "account/rateLimits/read"
        case accountLoginStart = "account/login/start"
        case accountLoginCompleted = "account/login/completed"
        case accountLogout = "account/logout"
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

    struct RateLimitsReadParams: Encodable, Sendable { let excludeResetCreditDetails: Bool }

    struct LoginStartParams: Encodable, Sendable { let type: String = authMode }

    // --- [MESSAGES]

    struct RateLimitWindow: Decodable, Sendable {
        let usedPercent: Double
        let windowDurationMins: Int?
        let resetsAt: Int?
    }

    struct RateLimitSnapshot: Decodable, Sendable {
        static let codexLimitID: String = "codex"

        let limitId: String?
        let limitName: String?
        let primary: RateLimitWindow?
        let secondary: RateLimitWindow?

        var windows: [(kind: RateLimitKind, window: RateLimitWindow)] {
            let available = [primary, secondary].compactMap(\.self)
            let weekly = available.filter { ($0.windowDurationMins ?? 0) >= 7 * 24 * 60 }
            return switch weekly.first {
            case let first?: weekly.map { ($0.windowDurationMins == first.windowDurationMins ? .weekly : .secondaryWeekly, $0) }
            case nil: available.map { (.interval(minutes: $0.windowDurationMins), $0) }
            }
        }
    }

    struct AccountRateLimits: Decodable, Sendable {
        let accountId: String?
        let ordinaryUsageAllowed: Bool?
        let rateLimits: RateLimitSnapshot?
        let rateLimitsByLimitId: [String: RateLimitSnapshot]?

        func usage(identity: AccountIdentity, observedAt: Date) throws(DomainError<AccountReason>) -> AccountUsage {
            let codex = RateLimitSnapshot.codexLimitID
            let buckets = rateLimitsByLimitId ?? [:]
            let windows = [buckets[codex], rateLimits].lazy.compactMap(\.self).filter { $0.limitId == nil || $0.limitId == codex }
                .map(\.windows).first { !$0.isEmpty } ?? buckets.sorted { $0.key < $1.key }.flatMap { id, limits in
                    limits.windows.map { (RateLimitKind.model([limits.limitName ?? id, $0.kind.name].joined(separator: " ")), $0.window) }
                }
            return switch accountId {
            case let account? where account != identity.organizationID: throw .init(.openAI, .signInRequired(.otherAccount))
            case _ where windows.isEmpty: throw .init(.openAI, .usageUnavailable)
            default:
                try AccountUsage(windows: windows, subject: "Codex usage", ordinaryUsageAllowed: ordinaryUsageAllowed, observedAt: observedAt, signInExpiresAt: nil) {
                    entry throws(DomainError<AccountReason>) in
                    try Relay.RateLimitWindow(kind: entry.kind, percent: entry.window.usedPercent, resetsAt: entry.window.resetsAt.map { Date(timeIntervalSince1970: TimeInterval($0)) })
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

nonisolated enum CodexAuthFile {
    private static let decoder = JSONDecoder(dateDecodingStrategy: .iso8601, keyDecodingStrategy: .convertFromSnakeCase)

    private struct Document: Decodable, Sendable {
        struct Tokens: Decodable, Sendable {
            let idToken: String?
            let accountId: String?
        }

        let authMode: String?
        let tokens: Tokens?
    }

    private struct Claims: Decodable, Sendable {
        enum CodingKeys: String, CodingKey {
            case email
            case auth = "https://api.openai.com/auth"
        }

        struct Auth: Decodable, Sendable {
            let chatgptAccountId: String?
            let chatgptUserId: String?
            let userId: String?
            let chatgptPlanType: String?
        }

        let email: String?
        let auth: Auth?
    }

    static func file(in home: URL) -> URL { home.appending(path: "auth.json") }

    static func read(in home: URL) throws(DomainError<AccountReason>) -> (data: Data, identity: AccountIdentity?)? {
        let url = file(in: home)
        guard let data = try url.contents() else { return nil }
        let subject = "Codex \(url.lastPathComponent)"
        let document = try DomainError<AccountReason>.catching(subject: subject) { try decoder.decode(Document.self, from: data) }
        if let mode = document.authMode, mode != CodexProtocol.authMode { throw .init(subject: "ChatGPT", reason: .signInRequired(.missing)) }
        guard let tokens = document.tokens, let idToken = tokens.idToken else { return (data, nil) }
        let segments = idToken.split(separator: ".")
        let encoded: String = segments.count == 3 ? String(segments[1]).replacing("-", with: "+").replacing("_", with: "/") : ""
        let padded: String = encoded.padding(toLength: (encoded.count + 3) / 4 * 4, withPad: "=", startingAt: 0)
        guard let payload = Data(base64Encoded: padded), !payload.isEmpty else { throw .init(subject: "\(subject) id token payload", reason: .missing) }
        let claims = try DomainError<AccountReason>.catching(subject: "\(subject) id token") { try decoder.decode(Claims.self, from: payload) }
        guard let workspace = claims.auth?.chatgptAccountId ?? tokens.accountId else { throw .init(subject: "OpenAI workspace", reason: .missing) }
        return (data, try AccountIdentity(accountID: claims.auth?.chatgptUserId ?? claims.auth?.userId, organizationID: workspace, email: claims.email, plan: claims.auth?.chatgptPlanType))
    }
}
