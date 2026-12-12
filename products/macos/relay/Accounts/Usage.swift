internal import CasePaths
internal import Encoding
internal import Foundation
internal import OrderedCollections

// --- [CONSTANTS] -----------------------------------------------------------------------

nonisolated let readingSeparator: String = " · "

// --- [MODELS] --------------------------------------------------------------------------

@CasePathable nonisolated enum RateLimitKind: Hashable, Codable, Sendable {
    case weekly
    case secondaryWeekly
    case interval(minutes: Int?)
    case model(String)

    var name: String {
        switch self {
        case .weekly: "Weekly"
        case .secondaryWeekly: "Secondary Weekly"
        case .interval(let minutes?) where minutes > 0: Duration.seconds(Double(minutes) * 60).formatted(.units(allowed: [.days, .hours, .minutes], width: .narrow))
        case .interval: "Usage"
        case .model(let name): name
        }
    }
}

nonisolated struct RateLimitWindow: Codable, Equatable, Sendable {
    static let validPercent: ClosedRange<Double> = 0...100

    let kind: RateLimitKind
    let percent: Double
    let resetsAt: Date?

    init(kind: RateLimitKind, percent: Double, resetsAt: Date?) throws(DomainError<AccountReason>) {
        switch percent {
        case Self.validPercent: (self.kind, self.percent, self.resetsAt) = (kind, percent, resetsAt)
        default: throw .init(subject: "\(kind.name) usage \(percent)%", reason: .outOfRange)
        }
    }

    init(from decoder: any Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(kind: fields.decode(RateLimitKind.self, forKey: .kind), percent: fields.decode(Double.self, forKey: .percent), resetsAt: fields.decodeIfPresent(Date.self, forKey: .resetsAt))
    }

    var fraction: Double { percent / 100 }
    func hasReset(at now: Date) -> Bool { resetsAt.map { reset in reset <= now } ?? false }
    func blocks(at now: Date) -> Bool { !hasReset(at: now) && percent >= 100 }

    fileprivate static func moreRestrictive(_ lhs: Self, _ rhs: Self, observedAt: Date) -> Self {
        switch (lhs.hasReset(at: observedAt), rhs.hasReset(at: observedAt)) {
        case (true, false): rhs
        case (false, true): lhs
        case (false, false), (true, true): (lhs.percent, lhs.resetsAt ?? .distantPast) >= (rhs.percent, rhs.resetsAt ?? .distantPast) ? lhs : rhs
        }
    }

    func resetText(at now: Date) -> String? {
        resetsAt.flatMap { reset in
            let remaining = reset.timeIntervalSince(now)
            return switch remaining {
            case ...0: nil
            case ..<60: "<1m"
            case ..<86_400: Duration.seconds(remaining).formatted(.units(allowed: [.hours, .minutes], width: .narrow))
            case ..<TimeInterval(6 * 86_400): reset.formatted(.dateTime.weekday(.abbreviated).hour().minute())
            default: reset.formatted(.monthDay)
            }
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
    struct Reported<Value: Decodable & Sendable>: Decodable, Sendable {
        let value: Value?

        init(from decoder: any Decoder) { value = try? decoder.singleValueContainer().decode(Value.self) }
    }

    private enum CodingKeys: String, CodingKey { case windows, ordinaryUsageAllowed, observedAt, signInExpiresAt }

    let windows: OrderedDictionary<RateLimitKind, RateLimitWindow>
    let ordinaryUsageAllowed: Bool?
    let observedAt: Date
    let signInExpiresAt: Date?

    init(windows: some Sequence<RateLimitWindow>, ordinaryUsageAllowed: Bool?, observedAt: Date, signInExpiresAt: Date?) {
        self.windows = OrderedDictionary(windows.lazy.map { window in (window.kind, window) }) { lhs, rhs in RateLimitWindow.moreRestrictive(lhs, rhs, observedAt: observedAt) }
        (self.ordinaryUsageAllowed, self.observedAt, self.signInExpiresAt) = (ordinaryUsageAllowed, observedAt, signInExpiresAt)
    }

    init<Item>(
        windows source: some Sequence<Item>, subject: String, ordinaryUsageAllowed: Bool?, observedAt: Date, signInExpiresAt: Date?,
        _ window: (Item) throws(DomainError<AccountReason>) -> RateLimitWindow
    ) throws(DomainError<AccountReason>) {
        do throws(AggregateError<DomainError<AccountReason>>) {
            let windows = try AggregateError.traverse(source) { item in AggregateError.lift(Result(catching: { () throws(DomainError<AccountReason>) in try window(item) }), \.self) }.get()
            self.init(windows: windows, ordinaryUsageAllowed: ordinaryUsageAllowed, observedAt: observedAt, signInExpiresAt: signInExpiresAt)
        } catch { throw .init(subject: subject, reason: .invalid(error)) }
    }

    init(from decoder: any Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        let decodedWindows = try fields.decode([RateLimitWindow].self, forKey: .windows)
        let ordinaryUsageAllowed = try fields.decodeIfPresent(Bool.self, forKey: .ordinaryUsageAllowed)
        let observedAt = try fields.decode(Date.self, forKey: .observedAt)
        let signInExpiresAt = try fields.decodeIfPresent(Date.self, forKey: .signInExpiresAt)
        self.init(windows: decodedWindows, ordinaryUsageAllowed: ordinaryUsageAllowed, observedAt: observedAt, signInExpiresAt: signInExpiresAt)
    }

    func encode(to encoder: any Encoder) throws {
        var fields = encoder.container(keyedBy: CodingKeys.self)
        try fields.encode(Array(windows.values), forKey: .windows)
        try fields.encodeIfPresent(ordinaryUsageAllowed, forKey: .ordinaryUsageAllowed)
        try fields.encode(observedAt, forKey: .observedAt)
        try fields.encodeIfPresent(signInExpiresAt, forKey: .signInExpiresAt)
    }

    var weekly: RateLimitWindow? { windows[.weekly] }
    var nextReset: Date? { windows.values.lazy.compactMap(\.resetsAt).filter { reset in reset > observedAt }.min() }
    private var accountLimits: some Sequence<RateLimitWindow> { windows.values.lazy.filter { !$0.kind.is(\.model) } }
    func isBlocked(at now: Date) -> Bool { ordinaryUsageAllowed == false || accountLimits.contains { $0.blocks(at: now) } }

    func blockingReset(at now: Date) -> RateLimitWindow? { accountLimits.filter { $0.blocks(at: now) }.max { ($0.resetsAt ?? .distantPast) < ($1.resetsAt ?? .distantPast) } ?? weekly }
}

@CasePathable enum UsageState: Sendable {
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
