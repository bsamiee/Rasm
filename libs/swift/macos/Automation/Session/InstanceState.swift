internal import AccessibilityControl
internal import Algorithms
internal import AsyncAlgorithms
public import CasePaths
internal import Concurrency
public import CoreGraphics
internal import Encoding
public import Foundation
internal import IdentifiedCollections
public import Processes
internal import Subprocess
public import System
internal import Tagged
public import WindowServer

// --- [TYPES] ---------------------------------------------------------------------------

@CasePathable @dynamicMemberLookup @TaggedEncodable public enum InstanceState: Equatable, Sendable {
    public struct Activity: Equatable, Sendable {
        @CasePathable @dynamicMemberLookup @TaggedEncodable public enum Status: Equatable, Sendable {
            public enum StallSource: String, Encodable, Sendable {
                case windowServer
                case accessibility
            }

            case launching
            case responding
            case unresponsive(thread: MainThread.Status?, source: StallSource, threadFailure: AutomationError? = nil)

            init(ready: Bool) { self = ready ? .responding : .launching }

            init(stall source: StallSource, thread: Result<MainThread.Status, Errno>) {
                self =
                    switch thread {
                    case .success(let state): .unresponsive(thread: state, source: source)
                    case .failure(let cause): .unresponsive(thread: nil, source: source, threadFailure: AutomationError.system(cause))
                    }
            }
        }

        public let status: Status
        public let active: Bool
        public internal(set) var windows: [Window]
        public let usage: Result<ResourceUsage.Interval, Errno>?
        public internal(set) var statusItems: Result<Int, AutomationError>?
        public internal(set) var statusItemFailure: AutomationError? = nil
        public internal(set) var windowFailure: AutomationError? = nil
        public internal(set) var inputFailure: AutomationError? = nil

        public var prompting: Bool { windows.contains(where: \.prompting) }
    }

    public struct Window: Encodable, Equatable, Sendable, CustomStringConvertible {
        private enum CodingKeys: CodingKey {
            case number
            case title
            case frame
            case onScreen
            case minimized
            case spaces
            case container
            case kind
            case document
            case prompting
            case presented
        }

        public let owner: pid_t
        public let number: CGWindowID
        public internal(set) var frame: CGRect
        public let layer: CGWindowLevel
        public let onScreen: Bool
        public internal(set) var title: String?
        public internal(set) var parent: CGWindowID?
        public internal(set) var spaces: [SpaceSnapshot] = []
        public internal(set) var minimized = false
        public internal(set) var shared = false
        public internal(set) var desktop = false
        var isTransientSurface = false
        public internal(set) var remote: CGWindowID?
        public internal(set) var container: Int?
        public internal(set) var kind: Container.Kind?
        public internal(set) var document: URL?
        public internal(set) var prompting = false
        public internal(set) var presented: Bool

        public var hidden: Bool { !onScreen && spaces.contains(where: \.shown) }

        public var description: String { title.map { title in "window \(AttributeScalar.text(title))" } ?? "window \(SIMD2(frame.minX, frame.minY).coordinates)" }
    }

    public struct Termination: Equatable, Sendable {
        public enum Report: Equatable, Sendable {
            case pending
            case completed(CrashReport?)
        }

        public let exit: ProcessExit
        public let report: Report

        public var reportPending: Bool { report == .pending }
    }

    case running(Activity)
    case failed(failure: AutomationError)
    case exited(termination: Termination)
}

extension InstanceState {
    public static let defaultReportBackoff: [Duration] = [.milliseconds(250), .milliseconds(500), .seconds(1)]

    static func lifetime(
        exits: some AsyncSequence<Result<ProcessExit, Errno>, Never> & Sendable, terminated: some AsyncSequence<Bool, Never> & Sendable, reportLookup: @escaping @Sendable () -> CrashReport?,
        clock: some Clock<Duration> & Sendable, reportBackoff: [Duration] = defaultReportBackoff
    ) -> some AsyncSequence<Self, Never> & Sendable {
        let delayed = reportBackoff.async.prefix { delay in (try? await clock.sleep(for: delay)) != nil }
        let attempts = chain([Duration.zero].async, delayed)
        let fallback = terminated.filter(\.self).prefix(1).compactMap { _ async -> Result<ProcessExit, Errno>? in
            do { try await clock.sleep(for: reportBackoff.first ?? .zero) } catch { return nil }
            return .success(.unobserved(nil))
        }
        return merge(exits, fallback).prefix(1).flatMap { outcome in
            let (state, pending): (Self, ProcessExit?) =
                switch outcome {
                case .success(let exit) where exit.producesReport != false: (.exited(termination: Termination(exit: exit, report: .pending)), exit)
                case .success(let exit): (.exited(termination: Termination(exit: exit, report: .completed(nil))), nil)
                case .failure(let error): (.failed(failure: .system(error)), nil)
                }
            return chain(
                [state].async,
                [pending].compactMap(\.self).async.flatMap { exit in
                    let matched = attempts.compactMap { _ in reportLookup() }.map(Optional.some)
                    return chain(matched, [nil].async).prefix(1).map { found in Self.exited(termination: Termination(exit: exit, report: .completed(found))) }
                })
        }
    }
}

extension InstanceState.Activity: Encodable {
    private enum CodingKeys: CodingKey {
        case status
        case active
        case windows
        case usage
        case statusItems
        case statusItemFailure
        case windowFailure
        case inputFailure
    }

    public func encode(to encoder: any Encoder) throws(any Error) {
        var fields = encoder.container(keyedBy: CodingKeys.self)
        try fields.encode(status, forKey: .status)
        try fields.encode(active, forKey: .active)
        try fields.encode(windows, forKey: .windows)
        try fields.encodeIfPresent(usage, forKey: .usage)
        try fields.encodeIfPresent(statusItems, forKey: .statusItems)
        try fields.encodeIfPresent(statusItemFailure, forKey: .statusItemFailure)
        try fields.encodeIfPresent(windowFailure, forKey: .windowFailure)
        try fields.encodeIfPresent(inputFailure, forKey: .inputFailure)
    }
}

extension InstanceState.Activity {
    static func statusItemCounts(
        _ items: [pid_t: ServerConnection.StatusItems],
        firstChild: @escaping @Sendable (Element) async throws(AccessibilityError) -> Element? = { item async throws(AccessibilityError) in try await item.children(range: 0..<1, priority: .low).first
        }
    ) async -> (observed: [ProcessInstance: Int], failure: AutomationError?) {
        let hosts = await items.values.concurrentMap { host async -> (counts: [ProcessInstance: Int], failures: [AutomationError]) in
            let owners = await host.elements.concurrentMap { item async -> Result<ProcessInstance, AutomationError> in
                let child = await Result { () async throws(AccessibilityError) in try await firstChild(item) }
                return child.flatMapError { error in error.isAbsent && error.cause != .missing && error.cause != .null ? .success(nil) : .failure(error) }.mapError(AutomationError.init).flatMap {
                    child in (child ?? item).applicationProcess.map(Result.success) ?? .failure(.unanswered)
                }
            }
            let counts = Dictionary(owners.lazy.compactMap { $0.success }.map { ($0, 1) }, uniquingKeysWith: +)
            let failures = owners.compactMap { $0.failure }
            return (counts, failures + [host.failure.map(AutomationError.init)].compactMap(\.self))
        }
        let counts = Dictionary(hosts.lazy.flatMap(\.counts).map { ($0.key, $0.value) }, uniquingKeysWith: max)
        return (counts, AutomationError(hosts.flatMap(\.failures)))
    }
}

extension InstanceState.Window {
    var statusBar: Bool { onScreen && layer == CGWindowLevelForKey(.mainMenuWindow) }

    static func front(among rows: [Self]) -> CGWindowID? { rows.first { $0.onScreen && $0.kind != .menu && !$0.isTransientSurface }?.number }

    static func described(_ number: CGWindowID, in connection: ServerConnection) -> Self? {
        projected((try? connection.window(id: number, reading: [.spaces, .title])).map { record in [record] } ?? [], in: connection).first
    }

    static func listed(
        in connection: ServerConnection, among known: IdentifiedArrayOf<WindowRecord>? = nil, of owner: pid_t? = nil, reading fields: WindowRecord.Fields = [.title],
        where included: (Self) -> Bool = { _ in true }
    ) throws(AutomationError) -> [Self] {
        let records: IdentifiedArrayOf<WindowRecord> =
            switch known {
            case let known?: known
            case nil: try AutomationError.catching { try connection.windows(reading: fields.union(.spaces)) }
            }
        return projected(owner.map { owner in records.filter { record in record.ownerPID == owner } } ?? records, in: connection).filter(included)
    }

    static func listed(among rows: [Self], responsibleFor owner: pid_t, in connection: ServerConnection) throws(AutomationError) -> [Self] {
        func titled(_ windows: [Self]) throws(AutomationError) -> IdentifiedArrayOf<WindowRecord> {
            let requested = windows.keyed(by: \.number)
            let records = try AutomationError.catching { try connection.windows(.ids(Array(requested.keys)), reading: [.title]) }
            return records.filter { record in record.title?.isEmpty == false && requested[record.id]?.owner == record.ownerPID && requested[record.id]?.frame == record.bounds }
        }
        let (others, owned) = rows.partitioned { row in row.owner == owner }
        let named = try titled(owned)
        let frames = Set(named.lazy.map(\.bounds))
        let candidates = others.filter { frames.contains($0.frame) }
        let serving = try servers(among: candidates, for: owner)
        let remote = try titled(candidates.filter { serving.contains($0.owner) })
        let groups = Dictionary(grouping: chain(named, remote), by: \.bounds)
        return owned.map { row in
            var matched = row
            matched.title = named[id: row.number]?.title
            let peers = groups[row.frame, default: []].filter { $0.title == matched.title }
            matched.remote =
                switch peers.count {
                case 2: peers.first { $0.ownerPID != owner }?.id
                default: nil
                }
            return matched
        }
    }

    static func servers(among rows: [Self], for owner: pid_t) throws(AutomationError) -> Set<pid_t> {
        try Set(rows.lazy.map(\.owner)).filter { server throws(AutomationError) in
            switch server {
            case owner: return true
            default: do throws(Errno) { return try ProcessInstance.responsible(for: server) == owner } catch .noSuchProcess, .notPermitted { return false } catch { throw .system(error) }
            }
        }
    }

    consuming func described(by held: [Container], blocked: Bool) -> Self {
        let container = held.first { container in container.parent == nil } ?? held.first
        minimized = container?.minimized ?? minimized
        self.container = container?.ref
        kind = container?.kind
        document = container?.document
        prompting = held.contains(where: \.prompting)
        presented = onScreen && !(blocked && layer == CGWindowLevelForKey(.modalPanelWindow))
        return self
    }

    private static func projected(_ records: IdentifiedArrayOf<WindowRecord>, in connection: ServerConnection) -> [Self] {
        let normal = CGWindowLevelForKey(.normalWindow)
        let windows = records.filter { record in record.level >= normal && !record.bounds.isEmpty }
        let displays = windows.contains { $0.spaceIDs?.isEmpty == false } ? connection.managedDisplays() : []
        let placements: [(SpaceRecord.ID, (record: SpaceRecord, display: UUID?))] = displays.flatMap { display in
            display.spaces.map { record in (record.id, (record: record, display: display.displayUUID)) }
        }
        let spaces = Dictionary(placements) { shared, next in (next.record, shared.display == next.display ? next.display : nil) }.mapValues { placed in
            SpaceSnapshot(placed.record, display: placed.display)
        }
        return windows.map { record in
            let placed = (record.spaceIDs ?? []).compactMap { id in spaces[id] }
            let shown = record.isOrderedIn && record.alpha > 0 && (placed.isEmpty || placed.contains(where: \.shown)) && record.tags.isDisjoint(with: [.hidden, .minimized])
            return Self(
                owner: record.ownerPID, number: record.id, frame: record.bounds, layer: record.level, onScreen: shown, title: record.title.flatMap { title in title.isEmpty ? nil : title },
                parent: record.parentID, spaces: placed, minimized: record.tags.contains(.minimized), shared: !record.tags.contains(.avoidsCapture), desktop: record.tags.contains(.desktopPicture),
                isTransientSurface: record.isTransientSurface, presented: shown)
        }
    }
}

extension InstanceState.Termination: Encodable {
    @TaggedEncodable fileprivate enum Status {
        case status(status: TerminationStatus.Code)
        case signal(signal: TerminationStatus.Code)
        case unread(failure: AutomationError)
    }

    private enum CodingKeys: CodingKey {
        case detail
        case report
        case reportPending
    }

    public func encode(to encoder: any Encoder) throws(any Error) {
        let (status, detail): (Status, [ProcessExit.Detail]) =
            switch exit {
            case .exited(.exited(let code), let detail): (.status(status: code), detail)
            case .exited(.signaled(let signal), let detail): (.signal(signal: signal), detail)
            case .statusWithheld(let detail): (.unread(failure: AutomationError.refused), detail)
            case .unobserved(.exited(let code)?): (.status(status: code), [])
            case .unobserved(.signaled(let signal)?): (.signal(signal: signal), [])
            case .unobserved(nil): (.unread(failure: AutomationError.absent), [])
            }
        try status.encode(to: encoder)
        var fields = encoder.container(keyedBy: CodingKeys.self)
        try fields.encodeIfPresent(detail.isEmpty ? nil : detail, forKey: .detail)
        switch report {
        case .pending: try fields.encode(true, forKey: .reportPending)
        case .completed(let found): try fields.encodeIfPresent(found, forKey: .report)
        }
    }
}

public struct SpaceSnapshot: Encodable, Hashable, Sendable {
    private enum CodingKeys: CodingKey {
        case id
        case type
        case shown
        case display
    }

    public let id: UInt64
    public let type: SpaceRecord.TypeCode?
    public let shown: Bool
    public let display: UUID?

    init(_ record: SpaceRecord, display: UUID?) { (id, type, shown, self.display) = (record.id.rawValue, record.type, record.isOrderedIn, display) }

    public func encode(to encoder: any Encoder) throws(any Error) {
        var fields = encoder.container(keyedBy: CodingKeys.self)
        try fields.encode(AttributeInteger(id), forKey: .id)
        try fields.encodeIfPresent(type, forKey: .type)
        try fields.encode(shown, forKey: .shown)
        try fields.encodeIfPresent(display, forKey: .display)
    }
}
