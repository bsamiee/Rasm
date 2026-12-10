internal import CasePaths
internal import Errors
internal import Foundation
internal import OrderedCollections

// --- [CONSTANTS] -----------------------------------------------------------------------

nonisolated let readingSeparator: String = " · "

// --- [MODELS] --------------------------------------------------------------------------

@CasePathable
nonisolated enum RateLimitKind: Hashable, Codable, Sendable {
    case weekly
    case secondaryWeekly
    case model(String)

    var name: String {
        switch self {
            case .weekly: "Weekly"
            case .secondaryWeekly: "Secondary Weekly"
            case .model(let name): name
        }
    }
}

nonisolated struct RateLimitWindow: Codable, Equatable, Sendable {
    let kind: RateLimitKind
    let percent: Double
    let resetsAt: Date?

    init(kind: RateLimitKind, percent: Double, resetsAt: Date?) throws(AccountError) {
        guard (0...100).contains(percent) else { throw AccountError(subject: "\(kind.name) usage \(percent)%", reason: .outOfRange) }
        (self.kind, self.percent, self.resetsAt) = (kind, percent, resetsAt)
    }

    init(from decoder: any Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(
            kind: fields.decode(RateLimitKind.self, forKey: .kind),
            percent: fields.decode(Double.self, forKey: .percent),
            resetsAt: fields.decodeIfPresent(Date.self, forKey: .resetsAt),
        )
    }

    var fraction: Double { percent / 100 }
    func hasReset(at now: Date) -> Bool { resetsAt.map { reset in reset <= now } ?? false }
    func blocks(at now: Date) -> Bool { !hasReset(at: now) && percent >= 100 }

    static func moreRestrictive(_ lhs: Self, _ rhs: Self) -> Self {
        (lhs.percent, lhs.resetsAt ?? .distantPast) >= (rhs.percent, rhs.resetsAt ?? .distantPast) ? lhs : rhs
    }

    func resetText(at now: Date) -> String? {
        guard !hasReset(at: now), let resetsAt else { return nil }
        let remaining = resetsAt.timeIntervalSince(now)
        return switch remaining {
            case ..<60: "<1m"
            case ..<86_400: Duration.seconds(remaining).formatted(Duration.UnitsFormatStyle(allowedUnits: [.hours, .minutes], width: .narrow))
            case ..<TimeInterval(6 * 86_400): resetsAt.formatted(.dateTime.weekday(.abbreviated).hour().minute())
            default: resetsAt.formatted(.monthDay)
        }
    }

    func reading(at now: Date) -> String {
        let percentage: String? =
            switch percent {
                case 0: resetsAt == nil ? fraction.formatted(.percent) : nil
                case ..<1: "<1%"
                default: fraction.formatted(.percent.rounded(rule: .down).precision(.fractionLength(0)))
            }
        return hasReset(at: now) ? "Reset" : [percentage, resetText(at: now)].compactMap(\.self).joined(separator: readingSeparator)
    }
}

nonisolated struct AccountUsage: Codable, Equatable, Sendable {
    private enum CodingKeys: String, CodingKey {
        case windows, ordinaryUsageAllowed, observedAt, signInExpiresAt
    }

    let windows: OrderedDictionary<RateLimitKind, RateLimitWindow>
    let ordinaryUsageAllowed: Bool?
    let observedAt: Date
    let signInExpiresAt: Date?

    init(
        windows: some Sequence<RateLimitWindow>,
        ordinaryUsageAllowed: Bool?,
        observedAt: Date,
        signInExpiresAt: Date?,
    ) {
        self.windows = OrderedDictionary(windows.map { window in (window.kind, window) }, uniquingKeysWith: RateLimitWindow.moreRestrictive)
        (self.ordinaryUsageAllowed, self.observedAt, self.signInExpiresAt) = (ordinaryUsageAllowed, observedAt, signInExpiresAt)
    }

    init<Item>(
        windows source: some Sequence<Item>,
        subject: String,
        ordinaryUsageAllowed: Bool?,
        observedAt: Date,
        signInExpiresAt: Date?,
        _ window: (Item) throws(AccountError) -> RateLimitWindow,
    ) throws(AccountError) {
        do throws(AggregateError<AccountError>) {
            let windows = try AggregateError.traverse(source) { item in
                AggregateError.lift(Result(catching: { () throws(AccountError) in try window(item) }), \.self)
            }.get()
            self.init(windows: windows, ordinaryUsageAllowed: ordinaryUsageAllowed, observedAt: observedAt, signInExpiresAt: signInExpiresAt)
        } catch {
            throw AccountError(subject: subject, reason: .invalid(error))
        }
    }

    init(from decoder: any Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        let decodedWindows = try fields.decode([RateLimitWindow].self, forKey: .windows)
        let ordinaryUsageAllowed = try fields.decodeIfPresent(Bool.self, forKey: .ordinaryUsageAllowed)
        let observedAt = try fields.decode(Date.self, forKey: .observedAt)
        let signInExpiresAt = try fields.decodeIfPresent(Date.self, forKey: .signInExpiresAt)
        self.init(
            windows: decodedWindows,
            ordinaryUsageAllowed: ordinaryUsageAllowed,
            observedAt: observedAt,
            signInExpiresAt: signInExpiresAt,
        )
    }

    func encode(to encoder: any Encoder) throws {
        var fields = encoder.container(keyedBy: CodingKeys.self)
        try fields.encode(Array(windows.values), forKey: .windows)
        try fields.encodeIfPresent(ordinaryUsageAllowed, forKey: .ordinaryUsageAllowed)
        try fields.encode(observedAt, forKey: .observedAt)
        try fields.encodeIfPresent(signInExpiresAt, forKey: .signInExpiresAt)
    }

    var weekly: RateLimitWindow? { windows[.weekly] }
    var nextReset: Date? { windows.values.compactMap(\.resetsAt).filter { reset in reset > observedAt }.min() }
    func isBlocked(at now: Date) -> Bool { windows[.weekly]?.blocks(at: now) == true || windows[.secondaryWeekly]?.blocks(at: now) == true || ordinaryUsageAllowed == false }
    func blockingReset(at now: Date) -> RateLimitWindow? {
        let blocking = [windows[.weekly], windows[.secondaryWeekly]]
            .compactMap(\.self)
            .filter { window in window.blocks(at: now) }
        return blocking.max { lhs, rhs in (lhs.resetsAt ?? .distantPast) < (rhs.resetsAt ?? .distantPast) } ?? weekly
    }
}

@CasePathable
enum UsageState: Sendable {
    case unavailable
    case current(AccountUsage)
    case stale(AccountUsage)

    var usage: AccountUsage? {
        switch self {
            case .unavailable: nil
            case .current(let usage), .stale(let usage): usage
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

nonisolated extension FormatStyle where Self == Date.FormatStyle {
    static var monthDay: Self { .dateTime.month(.abbreviated).day() }
    static var detail: Self { .dateTime.weekday(.wide).month().day().hour().minute() }
}
