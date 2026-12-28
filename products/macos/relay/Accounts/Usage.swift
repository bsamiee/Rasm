internal import CasePathsCore
internal import Foundation
internal import IdentifiedCollections
internal import OrderedCollections
internal import RelayWidget

// --- [VALUES] --------------------------------------------------------------------------

nonisolated let readingSeparator: String = " · "

// --- [TYPES] ---------------------------------------------------------------------------

nonisolated struct RateLimitKind: Codable, CustomStringConvertible, Hashable, Sendable {
    enum Scope: Codable, Hashable, Sendable {
        case account
        case model(String)
        case metered(String)
        case spendControl(String?)
    }

    static let weeklyMinutes = 7 * 24 * 60
    static let weekly = Self(minutes: weeklyMinutes)

    let scope: Scope
    let minutes: Int?
    let isSecondary: Bool

    init(_ scope: Scope = .account, minutes: Int? = nil, isSecondary: Bool = false) { (self.scope, self.minutes, self.isSecondary) = (scope, minutes, isSecondary) }

    var description: String { name() }

    var identifier: String {
        let bucket =
            switch scope {
            case .account: "account"
            case .model(let name): "model.\(name)"
            case .metered(let id): "metered.\(id)"
            case .spendControl(let id): ["spendControl", id].compactMap(\.self).joined(separator: ".")
            }
        return "\(bucket).\(minutes.map(String.init) ?? "").\(isSecondary)"
    }

    func name(of named: String? = nil) -> String {
        let subject: String? =
            switch scope {
            case .model(let name), .metered(let name): named ?? name
            case .account, .spendControl: named
            }
        let measure: String? =
            switch (scope, isSecondary) {
            case (.spendControl, _): "Spend limit"
            case (_, true): subject == nil ? "Secondary usage" : "secondary usage"
            case (.account, false): durationLabel ?? "Usage"
            case (.model, false), (.metered, false): durationLabel
            }
        return [subject, measure].compactMap(\.self).joined(separator: " ")
    }

    fileprivate var isWeeklyOrLonger: Bool? { minutes.map { minutes in minutes >= Self.weeklyMinutes } }

    private var durationLabel: String? {
        switch minutes {
        case Self.weeklyMinutes?: "Weekly"
        case let minutes? where minutes > 0: Duration.seconds(Double(minutes) * 60).formatted(.units(allowed: [.days, .hours, .minutes], width: .narrow))
        case .some, nil: nil
        }
    }
}

nonisolated struct RateLimitWindow: Codable, Equatable, Identifiable, Sendable {
    static let validPercent: ClosedRange<Double> = 0...100

    let kind: RateLimitKind
    let percent: Double
    let resetsAt: Date?
    let observedAt: Date
    let bucketName: String?

    init(kind: RateLimitKind, percent: Double, resetsAt: Date?, observedAt: Date, bucketName: String? = nil) throws(AccountError) {
        switch percent {
        case Self.validPercent: (self.kind, self.percent, self.resetsAt, self.observedAt, self.bucketName) = (kind, percent, resetsAt, observedAt, bucketName)
        default: throw AccountError.outOfRange(kind, percent: percent)
        }
    }

    init(from decoder: any Decoder) throws(any Error) {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        self = try Self(
            kind: fields.decode(RateLimitKind.self, forKey: .kind), percent: fields.decode(Double.self, forKey: .percent), resetsAt: fields.decodeIfPresent(Date.self, forKey: .resetsAt),
            observedAt: fields.decode(Date.self, forKey: .observedAt), bucketName: fields.decodeIfPresent(String.self, forKey: .bucketName))
    }

    var name: String { kind.name(of: bucketName) }
    var id: RateLimitKind { kind }
    var fraction: Double { percent / Self.validPercent.upperBound }
    func hasReset(at now: Date) -> Bool { resetsAt.map { reset in reset <= now } ?? false }
    func blocks(at now: Date) -> Bool { !hasReset(at: now) && percent >= Self.validPercent.upperBound }

    fileprivate static func moreRestrictive(_ lhs: Self, _ rhs: Self, at now: Date) -> Self {
        switch (lhs.hasReset(at: now), rhs.hasReset(at: now)) {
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
            case ..<86_400: Duration.seconds(remaining).formatted(.units(allowed: [.hours, .minutes], width: .narrow, fractionalPart: .hide(rounded: .down)).locale(locale))
            case ..<TimeInterval(6 * 86_400): reset.formatted(dates.weekday(.abbreviated).hour().minute())
            default: reset.formatted(dates.month(.abbreviated).day())
            }
        }
    }

    func reading(at now: Date?, in locale: Locale, timeZone: TimeZone) -> String {
        let percentage = fraction.formattedUse(in: locale)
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

        init(from decoder: any Decoder) { value = Result { try decoder.singleValueContainer().decode(Value.self) }[case: \.success] }
    }

    enum Restriction: String, CaseIterable, Codable, CodingKeyRepresentable, Sendable {
        case spendControl
        case rateLimit
        case workspaceCredits
        case workspaceUsage
        case includedUsage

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
    }

    struct CreditBalance: Codable, Equatable, Sendable {
        let remaining: Double
        var hourlyRate: Double?
        var activeAssignments: Int?

        func formattedRemaining(in locale: Locale) -> String { "\(remaining.formatted(.number.precision(.fractionLength(0...1)).locale(locale))) CU" }

        func activityNotes(in locale: Locale) -> [String] {
            let rate = hourlyRate.flatMap { value in value.isFinite && value > 0 ? value : nil }
            let runway = rate.flatMap { hourly in
                let hours = remaining / hourly
                return hours.isFinite && hours > 0 ? Duration.seconds(hours * 3_600).formatted(.units(allowed: [.days, .hours], width: .narrow).locale(locale)) : nil
            }
            return [
                rate.map { "\($0.formatted(.number.precision(.fractionLength(0...2)).locale(locale))) CU/hr" }, activeAssignments.flatMap { count in count > 0 ? "\(count) active" : nil },
                runway.map { "\($0) left" }
            ].compactMap(\.self)
        }
    }

    private(set) var windows: IdentifiedArray<RateLimitKind, RateLimitWindow> = []
    let observedAt: Date
    var signInExpiresAt: Date?
    var blocks: [Restriction: Bool] = [:]
    var unlimitedSpend: UnlimitedSpend?
    var balance: CreditBalance?
    private(set) var retainedRestriction: Restriction?
    private(set) var reportedWindowCount: Int?

    var reportedRestriction: Restriction? { Restriction.allCases.first { restriction in blocks[restriction] == true } }

    func nextReset(after attempt: Date?) -> Date? {
        let read = max(observedAt, attempt ?? observedAt)
        return windows.lazy.filter(isCurrent).compactMap(\.resetsAt).filter { reset in reset > read }.min()
    }

    func isCurrent(_ window: RateLimitWindow) -> Bool { window.observedAt == observedAt && (windows.index(id: window.kind) ?? windows.count) < (reportedWindowCount ?? windows.count) }

    func isCurrent(_ window: RateLimitWindow, at now: Date) -> Bool { isCurrent(window) && !window.hasReset(at: now) }

    func currentWindows(at now: Date) -> [RateLimitWindow] { displayedWindows(at: now).filter { window in isCurrent(window, at: now) } }

    func usedFraction(at now: Date) -> Double? { currentWindows(at: now).lazy.map(\.fraction).max() }

    func displayedWindows(at now: Date) -> [RateLimitWindow] {
        let long = windows.lazy.filter { window in isCurrent(window) && window.kind.isWeeklyOrLonger == true }.map { window in (window.kind.scope, !window.hasReset(at: now)) }
        let longScopes = Dictionary(long, uniquingKeysWith: { lhs, rhs in lhs || rhs })
        let shown = windows.lazy.filter { window in
            switch (window.kind.isWeeklyOrLonger, longScopes[window.kind.scope]) {
            case (false?, let isActive?): isCurrent(window) && (isActive ? window.blocks(at: now) : !window.hasReset(at: now))
            default: true
            }
        }
        return OrderedDictionary(shown.map { window in (window.kind.scope, window) }) { lhs, rhs in
            switch (isCurrent(lhs), isCurrent(rhs)) {
            case (false, true): rhs
            case (true, false): lhs
            case (false, false), (true, true): RateLimitWindow.moreRestrictive(lhs, rhs, at: now)
            }
        }.values.elements
    }

    func retainingWindows(from previous: Self?) -> Self {
        var retaining = self
        retaining.windows.append(contentsOf: previous?.windows.filter { window in windows[id: window.kind] == nil && (unlimitedSpend == nil || window.kind.scope != .spendControl(nil)) } ?? [])
        retaining.reportedWindowCount = retaining.windows.count == windows.count ? reportedWindowCount : reportedWindowCount ?? windows.count
        retaining.retainedRestriction =
            switch previous?.reportedRestriction ?? previous?.retainedRestriction {
            case let earlier? where reportedRestriction == nil && !lifts(earlier): earlier
            default: nil
            }
        return retaining
    }

    func updating(blocks: [Restriction: Bool], unlimitedSpend: UnlimitedSpend?) -> Self {
        let spend = unlimitedSpend ?? (blocks[.spendControl] == true ? nil : self.unlimitedSpend)
        let reported = windows.filter { window in isCurrent(window) && (spend == nil || window.kind.scope != .spendControl(nil)) }
        return Self(windows: reported, observedAt: observedAt, signInExpiresAt: signInExpiresAt, blocks: blocks, unlimitedSpend: spend, balance: balance).retainingWindows(from: self)
    }

    private func lifts(_ earlier: Restriction) -> Bool {
        switch earlier {
        case .spendControl: blocks[.spendControl] == false || unlimitedSpend != nil
        case .rateLimit, .workspaceCredits, .workspaceUsage, .includedUsage: blocks[.includedUsage] == false
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

nonisolated extension FormatStyle where Self == Date.FormatStyle {
    static var monthDay: Self { .dateTime.month(.abbreviated).day() }
    static var detail: Self { .dateTime.weekday(.wide).month().day().hour().minute() }
}

nonisolated extension IdentifiedArray where Element == RateLimitWindow, ID == RateLimitKind {
    init(tightest reported: some Sequence<RateLimitWindow>) { self.init(reported) { lhs, rhs in .moreRestrictive(lhs, rhs, at: lhs.observedAt) } }
}
