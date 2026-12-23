internal import CasePaths
internal import Encoding
internal import Foundation
internal import OrderedCollections

// --- [VALUES] --------------------------------------------------------------------------

nonisolated let readingSeparator: String = " · "

// --- [TYPES] ---------------------------------------------------------------------------

@CasePathable nonisolated enum RateLimitKind: Hashable, Codable, Sendable {
    fileprivate enum Bucket: Hashable {
        case account
        case model(String)
        case metered(String)
        case spendControl(String?)
    }

    case weekly
    case secondaryWeekly
    case interval(minutes: Int?)
    case secondaryInterval(id: String?)
    case model(String)
    case metered(id: String, minutes: Int?)
    case spendControl(id: String?)

    static let weeklyMinutes = 7 * 24 * 60

    var name: String {
        switch self {
        case .weekly: "Weekly"
        case .secondaryWeekly: "Secondary Weekly"
        case .interval(let minutes): Self.durationLabel(minutes) ?? "Usage"
        case .secondaryInterval(let id): id.map { "\($0) secondary usage" } ?? "Secondary usage"
        case .model(let name): name
        case .metered(let id, let minutes): [id, Self.durationLabel(minutes)].compactMap(\.self).joined(separator: " ")
        case .spendControl: "Spend limit"
        }
    }

    fileprivate var bucket: Bucket {
        switch self {
        case .weekly, .secondaryWeekly, .interval: .account
        case .secondaryInterval(let id): id.map(Bucket.metered) ?? .account
        case .model(let name): .model(name)
        case .metered(let id, _): .metered(id)
        case .spendControl(let id): .spendControl(id)
        }
    }

    fileprivate var weeklyOrLonger: Bool? {
        switch self {
        case .weekly, .secondaryWeekly: true
        case .interval(let minutes), .metered(_, let minutes): minutes.map { $0 >= Self.weeklyMinutes }
        case .secondaryInterval, .model, .spendControl: nil
        }
    }

    fileprivate static func durationLabel(_ minutes: Int?) -> String? {
        switch minutes {
        case let minutes? where minutes == weeklyMinutes: "Weekly"
        case let minutes? where minutes > 0: Duration.seconds(Double(minutes) * 60).formatted(.units(allowed: [.days, .hours, .minutes], width: .narrow))
        default: nil
        }
    }
}

nonisolated struct RateLimitWindow: Codable, Equatable, Sendable {
    static let validPercent: ClosedRange<Double> = 0...100

    let kind: RateLimitKind
    let percent: Double
    let resetsAt: Date?
    let bucketName: String?

    init(kind: RateLimitKind, percent: Double, resetsAt: Date?, bucketName: String? = nil) throws(AccountError) {
        switch percent {
        case Self.validPercent: (self.kind, self.percent, self.resetsAt, self.bucketName) = (kind, percent, resetsAt, bucketName)
        default: throw AccountError(.outOfRange(kind, percent: percent))
        }
    }

    init(from decoder: any Decoder) throws(DecodingError) {
        self = try DecodingError.converting(at: decoder.codingPath) {
            let fields = try decoder.container(keyedBy: CodingKeys.self)
            return try Self(
                kind: fields.decode(RateLimitKind.self, forKey: .kind), percent: fields.decode(Double.self, forKey: .percent), resetsAt: fields.decodeIfPresent(Date.self, forKey: .resetsAt),
                bucketName: fields.decodeIfPresent(String.self, forKey: .bucketName))
        }
    }

    var name: String {
        switch (kind, bucketName) {
        case (.metered(_, let minutes), let name?): [name, RateLimitKind.durationLabel(minutes)].compactMap(\.self).joined(separator: " ")
        case (.secondaryInterval, let name?): "\(name) secondary usage"
        case (.spendControl, let name?): "\(name) \(kind.name)"
        default: kind.name
        }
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

    func resetText(at now: Date, in locale: Locale, timeZone: TimeZone) -> String? {
        resetsAt.flatMap { reset in
            let remaining = reset.timeIntervalSince(now)
            let dates = Date.FormatStyle(locale: locale, calendar: locale.calendar, timeZone: timeZone)
            return switch remaining {
            case ...0: nil
            case ..<60: "<1m"
            case ..<86_400: Duration.seconds(remaining).formatted(.units(allowed: [.hours, .minutes], width: .narrow).locale(locale))
            case ..<TimeInterval(6 * 86_400): reset.formatted(dates.weekday(.abbreviated).hour().minute())
            default: reset.formatted(dates.month(.abbreviated).day())
            }
        }
    }

    func reading(at now: Date?, in locale: Locale, timeZone: TimeZone) -> String {
        let percentage: String =
            switch percent {
            case 0: fraction.formatted(.percent.locale(locale))
            case ..<1: "<1%"
            default: fraction.formatted(.percent.rounded(rule: .down).precision(.fractionLength(0)).locale(locale))
            }
        return switch now {
        case nil: percentage
        case let time? where hasReset(at: time): "Reset"
        case let time?: [percent == 0 && resetsAt != nil ? nil : percentage, resetText(at: time, in: locale, timeZone: timeZone)].compactMap(\.self).joined(separator: readingSeparator)
        }
    }
}

nonisolated struct AccountUsage: Codable, Equatable, Sendable {
    struct Reported<Value: Decodable & Sendable>: Decodable, Sendable {
        let value: Value?

        init(from decoder: any Decoder) {
            value =
                switch Result(catching: { try decoder.singleValueContainer().decode(Value.self) }) {
                case .success(let decoded): decoded
                case .failure: nil
                }
        }
    }

    enum Restriction: String, Codable, Sendable {
        case rateLimit
        case spendControl
        case includedUsage
        case workspaceCredits
        case workspaceUsage

        var label: String? {
            switch self {
            case .rateLimit: nil
            case .spendControl: "Spend limit reached"
            case .includedUsage: "Included usage blocked"
            case .workspaceCredits: "Workspace credits depleted"
            case .workspaceUsage: "Workspace usage limit reached"
            }
        }
    }

    enum SpendUnit: String, Codable, Sendable { case credit, usd }

    struct UnlimitedSpend: Codable, Equatable, Sendable {
        let amount: Decimal
        let unit: SpendUnit?

        var formattedAmount: String {
            switch unit {
            case .credit: "\(amount.formatted()) credits"
            case .usd: amount.formatted(.currency(code: "USD"))
            case nil: amount.formatted()
            }
        }

        var label: String { "Spent \(formattedAmount)" }
    }

    enum BalanceUnit: String, Codable, Sendable { case computeUnit }

    struct CreditBalance: Codable, Equatable, Sendable {
        let remaining: Double
        let unit: BalanceUnit
        let hourlyRate: Double?
        let activeAssignments: Int?

        var label: String {
            switch unit {
            case .computeUnit: "Compute units"
            }
        }

        func formattedRemaining(in locale: Locale) -> String {
            let amount = remaining.formatted(.number.precision(.fractionLength(0...1)).locale(locale))
            return switch unit {
            case .computeUnit: "\(amount) CU"
            }
        }

        func activityNote(in locale: Locale) -> String? {
            let rate = hourlyRate.flatMap { value in value.isFinite && value > 0 ? value : nil }
            let runway = rate.flatMap { hourly in
                let hours = remaining / hourly
                return hours.isFinite && hours > 0 ? Duration.seconds(hours * 3_600).formatted(.units(allowed: [.days, .hours], width: .narrow).locale(locale)) : nil
            }
            let parts = [
                rate.map { "\($0.formatted(.number.precision(.fractionLength(0...2)).locale(locale))) CU/hr" }, activeAssignments.flatMap { count in count > 0 ? "\(count) active" : nil },
                runway.map { "\($0) left" }
            ].compactMap(\.self)
            return parts.isEmpty ? nil : parts.joined(separator: readingSeparator)
        }
    }

    private enum CodingKeys: String, CodingKey {
        case windows, retainedWindows, ordinaryUsageAllowed, spendControlReached, restriction, retainedRestriction, unlimitedSpend, balance, observedAt, signInExpiresAt
    }

    let windows: OrderedDictionary<RateLimitKind, RateLimitWindow>
    let retainedWindows: Set<RateLimitKind>
    let ordinaryUsageAllowed: Bool?
    let spendControlReached: Bool?
    let restriction: Restriction?
    let retainedRestriction: Restriction?
    let unlimitedSpend: UnlimitedSpend?
    let balance: CreditBalance?
    let observedAt: Date
    fileprivate(set) var signInExpiresAt: Date?

    init(
        windows: some Sequence<RateLimitWindow>, ordinaryUsageAllowed: Bool?, observedAt: Date, signInExpiresAt: Date?, spendControlReached: Bool? = nil, restriction: Restriction? = nil,
        unlimitedSpend: UnlimitedSpend? = nil, balance: CreditBalance? = nil, retainedWindows: Set<RateLimitKind> = [], retainedRestriction: Restriction? = nil
    ) {
        self.windows = OrderedDictionary(windows.lazy.map { window in (window.kind, window) }) { lhs, rhs in RateLimitWindow.moreRestrictive(lhs, rhs, observedAt: observedAt) }
        self.retainedWindows = retainedWindows
        self.restriction = restriction
        self.retainedRestriction = retainedRestriction
        self.spendControlReached = spendControlReached
        self.unlimitedSpend = unlimitedSpend
        self.balance = balance
        (self.ordinaryUsageAllowed, self.observedAt, self.signInExpiresAt) = (ordinaryUsageAllowed, observedAt, signInExpiresAt)
    }

    init<Item>(
        windows source: some Sequence<Item>, ordinaryUsageAllowed: Bool?, observedAt: Date, signInExpiresAt: Date?, spendControlReached: Bool? = nil, restriction: Restriction? = nil,
        unlimitedSpend: UnlimitedSpend? = nil, balance: CreditBalance? = nil, _ window: (Item) throws(AccountError) -> RateLimitWindow
    ) throws(AccountError) {
        do throws(AggregateError<AccountError>) {
            let windows = try AggregateError.traverse(source) { item in AggregateError.lift(Result(catching: { () throws(AccountError) in try window(item) }), \.self) }.get()
            self.init(
                windows: windows, ordinaryUsageAllowed: ordinaryUsageAllowed, observedAt: observedAt, signInExpiresAt: signInExpiresAt, spendControlReached: spendControlReached,
                restriction: restriction, unlimitedSpend: unlimitedSpend, balance: balance)
        } catch { throw AccountError(.invalid(error)) }
    }

    init(from decoder: any Decoder) throws(DecodingError) {
        self = try DecodingError.converting(at: decoder.codingPath) {
            let fields = try decoder.container(keyedBy: CodingKeys.self)
            return try Self(
                windows: fields.decode([RateLimitWindow].self, forKey: .windows), ordinaryUsageAllowed: fields.decodeIfPresent(Bool.self, forKey: .ordinaryUsageAllowed),
                observedAt: fields.decode(Date.self, forKey: .observedAt), signInExpiresAt: fields.decodeIfPresent(Date.self, forKey: .signInExpiresAt),
                spendControlReached: fields.decodeIfPresent(Bool.self, forKey: .spendControlReached), restriction: fields.decodeIfPresent(Restriction.self, forKey: .restriction),
                unlimitedSpend: fields.decodeIfPresent(UnlimitedSpend.self, forKey: .unlimitedSpend), balance: fields.decodeIfPresent(CreditBalance.self, forKey: .balance),
                retainedWindows: fields.decodeIfPresent(Set<RateLimitKind>.self, forKey: .retainedWindows) ?? [],
                retainedRestriction: fields.decodeIfPresent(Restriction.self, forKey: .retainedRestriction))
        }
    }

    private var currentWindows: some Sequence<RateLimitWindow> { windows.values.lazy.filter { !retainedWindows.contains($0.kind) } }
    var nextReset: Date? { currentWindows.lazy.compactMap(\.resetsAt).filter { reset in reset > observedAt }.min() }
    var reportedRestriction: Restriction? { spendControlReached == true ? .spendControl : restriction ?? (ordinaryUsageAllowed == false ? .includedUsage : nil) }

    func displayedWindows(at now: Date) -> [RateLimitWindow] {
        let longBuckets = Dictionary(currentWindows.lazy.filter { $0.kind.weeklyOrLonger == true }.map { ($0.kind.bucket, !$0.hasReset(at: now)) }, uniquingKeysWith: { lhs, rhs in lhs || rhs })
        let shown = windows.values.lazy.filter { window in
            switch (window.kind.weeklyOrLonger, longBuckets[window.kind.bucket]) {
            case (false?, let active?): !retainedWindows.contains(window.kind) && (active ? window.blocks(at: now) : !window.hasReset(at: now))
            default: true
            }
        }
        return OrderedDictionary(shown.map { window in (window.kind.bucket, window) }) { lhs, rhs in
            switch (retainedWindows.contains(lhs.kind), retainedWindows.contains(rhs.kind)) {
            case (true, false): rhs
            case (false, true): lhs
            case (false, false), (true, true): RateLimitWindow.moreRestrictive(lhs, rhs, observedAt: now)
            }
        }.values.elements
    }

    func retainingWindows(from previous: Self?) -> Self {
        let retained = previous?.windows.values.filter { window in windows[window.kind] == nil && (unlimitedSpend == nil || window.kind != .spendControl(id: nil)) } ?? []
        let prior = previous?.reportedRestriction ?? previous?.retainedRestriction
        let retainedRestriction: Restriction? =
            switch (reportedRestriction, prior) {
            case (.some, _), (_, nil): nil
            case (nil, .spendControl): spendControlReached == false || unlimitedSpend != nil ? nil : prior
            case (nil, _): ordinaryUsageAllowed == true ? nil : prior
            }
        return Self(
            windows: Array(windows.values) + retained, ordinaryUsageAllowed: ordinaryUsageAllowed, observedAt: observedAt, signInExpiresAt: signInExpiresAt, spendControlReached: spendControlReached,
            restriction: restriction, unlimitedSpend: unlimitedSpend, balance: balance, retainedWindows: Set(retained.map(\.kind)), retainedRestriction: retainedRestriction)
    }

    func encode(to encoder: any Encoder) throws(EncodingError) {
        try EncodingError.converting(self, at: encoder.codingPath) {
            var fields = encoder.container(keyedBy: CodingKeys.self)
            try fields.encode(Array(windows.values), forKey: .windows)
            try fields.encodeIfPresent(ordinaryUsageAllowed, forKey: .ordinaryUsageAllowed)
            try fields.encodeIfPresent(spendControlReached, forKey: .spendControlReached)
            try fields.encodeIfPresent(restriction, forKey: .restriction)
            try fields.encodeIfPresent(retainedRestriction, forKey: .retainedRestriction)
            try fields.encodeIfPresent(retainedWindows.isEmpty ? nil : Array(windows.keys.filter { retainedWindows.contains($0) }), forKey: .retainedWindows)
            try fields.encodeIfPresent(unlimitedSpend, forKey: .unlimitedSpend)
            try fields.encodeIfPresent(balance, forKey: .balance)
            try fields.encode(observedAt, forKey: .observedAt)
            try fields.encodeIfPresent(signInExpiresAt, forKey: .signInExpiresAt)
        }
    }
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

    var stale: Self { usage.map(Self.stale) ?? .unavailable }

    var afterSignIn: Self {
        switch usage {
        case var reading?:
            reading.signInExpiresAt = nil
            return .stale(reading)
        case nil: return .unavailable
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

nonisolated extension FormatStyle where Self == Date.FormatStyle {
    static var monthDay: Self { .dateTime.month(.abbreviated).day() }
    static var detail: Self { .dateTime.weekday(.wide).month().day().hour().minute() }
}
