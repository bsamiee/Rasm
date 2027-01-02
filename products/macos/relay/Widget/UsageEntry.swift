public import Files
public import Foundation
internal import MemberwiseInit
public import WidgetKit

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct UsageEntry: Codable, Equatable, Sendable, TimelineEntry {
    @MemberwiseInit(.public) public struct Meter: Codable, Equatable, Identifiable, Sendable {
        enum State { case previous, reset, current }

        public let id: String
        public let name: String
        public let fraction: Double
        public let resetsAt: Date?
        public let isCurrent: Bool

        func state(at date: Date) -> State {
            switch resetsAt {
            case let reset? where reset <= date: .reset
            case .some, nil: isCurrent ? .current : .previous
            }
        }
    }

    @MemberwiseInit(.public) public struct Account: Codable, Equatable, Identifiable, Sendable {
        public let id: UUID
        public let service: String
        public let plan: String?
        public let needsSignIn: Bool
        public let balance: String?
        public let meters: [Meter]

        func highest(at date: Date) -> Meter? { needsSignIn ? nil : meters.lazy.filter { $0.state(at: date) == .current }.max { first, second in first.fraction < second.fraction } }
    }

    static let sample: Self = {
        let date = Date.now
        let accounts = [("Claude", "Max", 0.42, 2.0), ("OpenAI", "Pro", 0.17, 4.0)].map { service, plan, fraction, days in
            let weekly = Meter(id: "weekly", name: "Weekly", fraction: fraction, resetsAt: date.addingTimeInterval(days * 86_400), isCurrent: true)
            return Account(id: UUID(), service: service, plan: plan, needsSignIn: false, balance: nil, meters: [weekly])
        }
        return Self(date: date, accounts: accounts)
    }()

    public let date: Date
    public let accounts: [Account]

    var highest: (account: Account, meter: Meter)? {
        accounts.lazy.compactMap { account in account.highest(at: date).map { (account: account, meter: $0) } }.max { first, second in first.meter.fraction < second.meter.fraction }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Double {
    public func formattedUse(in locale: Locale) -> String {
        switch self {
        case 0: formatted(.percent.locale(locale))
        case ..<0.01: "<1%"
        default: formatted(.percent.rounded(rule: .down).precision(.fractionLength(0)).locale(locale))
        }
    }
}

extension [UsageEntry] {
    public static func location() throws(FileError) -> URL { try URL.applicationGroup().appending(component: "usage.json") }

    public func reloadWidgets() {
        WidgetCenter.shared.reloadTimelines(ofKind: UsageWidget.kind)
        ControlCenter.shared.reloadControls(ofKind: UsageControl.kind)
    }

    func current(at now: Date) -> UsageEntry { UsageEntry(date: now, accounts: last { $0.date <= now }?.accounts ?? []) }
    func timeline(at now: Date) -> Self { [current(at: now)] + filter { $0.date > now } }
}
