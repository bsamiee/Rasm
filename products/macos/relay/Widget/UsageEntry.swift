public import Foundation
internal import MemberwiseInit
internal import Security
public import WidgetKit

// --- [VALUES] --------------------------------------------------------------------------

public enum UsageLevel: Double, CaseIterable, Sendable {
    case warning = 0.8
    case critical = 0.95

    init?(_ fraction: Double) {
        switch Self.allCases.last(where: { level in fraction >= level.rawValue }) {
        case let level?: self = level
        case nil: return nil
        }
    }
}

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct UsageEntry: Codable, Equatable, Sendable, TimelineEntry {
    @MemberwiseInit(.public) public struct Meter: Codable, Equatable, Identifiable, Sendable {
        public let id: String
        public let name: String
        public let fraction: Double
        public let resetsAt: Date?
        public let isCurrent: Bool
    }

    @MemberwiseInit(.public) public struct Account: Codable, Equatable, Identifiable, Sendable {
        public let id: UUID
        public let service: String
        public let plan: String?
        public let needsSignIn: Bool
        public let balance: String?
        public let meters: [Meter]

        fileprivate var highest: Meter? { meters.lazy.filter(\.isCurrent).max { lhs, rhs in lhs.fraction < rhs.fraction } }
    }

    static let sample = Self(
        date: .now,
        accounts: [
            Account(
                id: UUID(), service: "Claude", plan: "Max", needsSignIn: false, balance: nil,
                meters: [Meter(id: "weekly", name: "Weekly", fraction: 0.42, resetsAt: .now.addingTimeInterval(2 * 86_400), isCurrent: true)]),
            Account(
                id: UUID(), service: "OpenAI", plan: "Pro", needsSignIn: false, balance: nil,
                meters: [Meter(id: "weekly", name: "Weekly", fraction: 0.17, resetsAt: .now.addingTimeInterval(4 * 86_400), isCurrent: true)])
        ])

    public let date: Date
    public let accounts: [Account]

    var highest: (account: Account, meter: Meter)? {
        let peaks: [(account: Account, meter: Meter)] = accounts.compactMap { account in account.highest.map { meter in (account: account, meter: meter) } }
        return peaks.max { lhs, rhs in lhs.meter.fraction < rhs.meter.fraction }
    }

    func dated(_ date: Date) -> Self { Self(date: date, accounts: accounts) }
}

public struct UsageFile: Sendable {
    private let url: URL

    public init(_ url: URL) { self.url = url }

    public static var shared: Self? {
        let groups = SecTaskCreateFromSelf(nil).flatMap { task in SecTaskCopyValueForEntitlement(task, "com.apple.security.application-groups" as CFString, nil) } as? [String]
        return groups?.first.flatMap { group in FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: group) }.map { container in
            Self(container.appending(path: "usage.json", directoryHint: .notDirectory))
        }
    }

    public func entries() throws(any Error) -> [UsageEntry] { try JSONDecoder().decode([UsageEntry].self, from: Data(contentsOf: url)) }

    public func publish(_ entries: [UsageEntry]) throws(any Error) {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode(entries).write(to: url, options: .atomic)
        WidgetCenter.shared.reloadTimelines(ofKind: UsageWidget.kind)
        ControlCenter.shared.reloadControls(ofKind: UsageControl.kind)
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
    func timeline(at now: Date) -> Self { [(last { entry in entry.date <= now } ?? UsageEntry(date: now, accounts: [])).dated(now)] + filter { entry in entry.date > now } }
}
