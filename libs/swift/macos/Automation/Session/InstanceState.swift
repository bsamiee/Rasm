internal import Algorithms
internal import AppKit
internal import Applications
@unsafe @preconcurrency internal import ApplicationServices.HIServices
internal import AsyncAlgorithms
public import CasePaths
public import CoreGraphics
internal import Hosting
public import Encoding
public import Foundation
internal import Host
public import Processes
internal import Subprocess
public import System
internal import WindowServer

// --- [MODELS] --------------------------------------------------------------------------

public struct Space: Encodable, Hashable, Sendable {
    public let id: UInt64
    public let type: UInt32
    public let shown: Bool
    public let display: UUID?

    init(_ record: SpaceRecord, display: UUID?) { (id, type, shown, self.display) = (record.id, record.rawType, record.isOrderedIn, display) }
}

@CasePathable @dynamicMemberLookup @TaggedEncodable public enum InstanceState: Equatable, Sendable {
    // --- [TYPES]

    public struct Activity: Equatable, Sendable {
        @CasePathable @TaggedEncodable public enum Status: Equatable, Sendable {
            case launching, responding
            case unresponsive(thread: MainThread.Status)
        }

        public let status: Status
        public let active: Bool
        public internal(set) var windows: [Window]
        public let usage: Result<ResourceUsage.Interval, Errno>?
        public internal(set) var statusItems: Result<Int, DomainError<AutomationReason>>?

        public var prompting: Bool { windows.contains(where: \.prompting) }
    }

    public struct Window: Encodable, Equatable, Sendable, CustomStringConvertible {
        private enum CodingKeys: CodingKey { case number, title, frame, onScreen, minimized, spaces, container, kind, document, prompting, presented }

        public let owner: pid_t
        public let number: CGWindowID
        public let frame: CGRect
        public let layer: CGWindowLevel
        public let onScreen: Bool
        public internal(set) var title: String?
        public internal(set) var parent: CGWindowID?
        public internal(set) var spaces: [Space] = []
        public internal(set) var minimized = false
        public internal(set) var shared = false
        public internal(set) var desktop = false
        public internal(set) var remote: CGWindowID?
        public internal(set) var container: Int?
        public internal(set) var kind: Container.Kind?
        public internal(set) var document: URL?
        public internal(set) var prompting = false
        public internal(set) var presented: Bool

        public var hidden: Bool { !onScreen && spaces.contains(where: \.shown) }

        public var description: String { title.map { title in "window \(AttributeValue.Scalar.text(title))" } ?? "window \(SIMD2(frame.minX, frame.minY).coordinates)" }
    }

    public struct Termination: Equatable, Sendable {
        public let exit: ProcessExit
        let report: Result<CrashReport, DomainError<DiagnosticReason>>?

        public var reportPending: Bool { report == nil && exit.producesReport != false }
    }

    // --- [CASES]

    case running(Activity)
    case failed(failure: DomainError<AutomationReason>)
    case exited(termination: Termination)
}

extension InstanceState {
    // --- [LIFETIME]

    static func lifetime(
        exits: some AsyncSequence<Result<ProcessExit, Errno>, Never> & Sendable, terminated: some AsyncSequence<Bool, Never> & Sendable, subject: String,
        reportLookup: @escaping @Sendable () -> Result<CrashReport, DomainError<DiagnosticReason>>?, clock: some Clock<Duration> & Sendable
    ) -> some AsyncSequence<Self, Never> & Sendable {
        let attempts = chain([()].async, [Duration.milliseconds(250), .milliseconds(500), .seconds(1)].async.compactMap { delay in try? await clock.sleep(for: delay) })
        let report = attempts.compactMap { _ in reportLookup() }.prefix(1)
        return merge(exits, terminated.filter(\.self).map { _ in Result<ProcessExit, Errno>.success(.unobserved(nil)) }).prefix(1).flatMap { outcome in
            let (state, exited): (Self, [ProcessExit]) =
                switch outcome {
                case .success(let exit): (.exited(termination: Termination(exit: exit, report: nil)), [exit])
                case .failure(let error): (.failed(failure: .init(subject: subject, reason: .system(error))), [])
                }
            return chain([state].async, exited.async.flatMap { exit in report.map { found in Self.exited(termination: Termination(exit: exit, report: found)) } })
        }
    }
}

extension InstanceState.Termination: Encodable {
    @TaggedEncodable fileprivate enum Status {
        case status(status: TerminationStatus.Code)
        case signal(signal: TerminationStatus.Code)
        case unread(failure: DomainError<AutomationReason>)
    }

    private enum CodingKeys: CodingKey { case detail, report, reportPending }

    public func encode(to encoder: any Encoder) throws {
        let (status, detail): (Status, [ProcessExit.Detail]) =
            switch exit {
            case .exited(.exited(let code), let detail): (.status(status: code), detail)
            case .exited(.signaled(let signal), let detail): (.signal(signal: signal), detail)
            case .statusWithheld(let detail): (.unread(failure: DomainError(subject: "exit status", reason: .refused)), detail)
            case .unobserved(.exited(let code)?): (.status(status: code), [])
            case .unobserved(.signaled(let signal)?): (.signal(signal: signal), [])
            case .unobserved(nil): (.unread(failure: DomainError(subject: "exit status", reason: .absent)), [])
            }
        try status.encode(to: encoder)
        var fields = encoder.container(keyedBy: CodingKeys.self)
        try fields.encodeIfPresent(detail.isEmpty ? nil : detail, forKey: .detail)
        try fields.encodeIfPresent(report.map(EncodedResult.init), forKey: .report)
        try fields.encodeIfPresent(reportPending ? true : nil, forKey: .reportPending)
    }
}

extension InstanceState.Activity: Encodable {
    private enum CodingKeys: CodingKey { case status, active, windows, usage, statusItems }

    public func encode(to encoder: any Encoder) throws {
        var fields = encoder.container(keyedBy: CodingKeys.self)
        try fields.encode(status, forKey: .status)
        try fields.encode(active, forKey: .active)
        try fields.encode(windows, forKey: .windows)
        try fields.encodeIfPresent(usage.map(EncodedResult.init), forKey: .usage)
        try fields.encodeIfPresent(statusItems.map(EncodedResult.init), forKey: .statusItems)
    }
}

extension InstanceState.Window {
    // --- [CATALOG]

    var statusBar: Bool { onScreen && layer == CGWindowLevelForKey(.mainMenuWindow) }

    static func described(_ number: CGWindowID, in connection: ServerConnection) -> Self? {
        projected(connection.window(id: number, reading: [.spaces, .title]).map { record in [record] } ?? [], in: connection).first
    }

    static func listed(in connection: ServerConnection, of owner: pid_t? = nil, where included: (Self) -> Bool = { _ in true }) -> [Self] {
        projected(connection.windows(reading: [.spaces, .title]), in: connection).filter { row in (owner.map { owner in row.owner == owner } ?? true) && included(row) }
    }

    static func listed(in connection: ServerConnection, responsibleFor owner: pid_t, where included: (Self) -> Bool = { _ in true }) throws(DomainError<AutomationReason>) -> [Self] {
        let (others, owned) = listed(in: connection, where: included).partitioned { row in row.owner == owner }
        let hosts = Dictionary(grouping: owned, by: \.frame)
        let candidates = others.filter { row in hosts[row.frame] != nil }
        let servers: [pid_t] = try candidates.map(\.owner).uniqued().filter { server throws(DomainError<AutomationReason>) -> Bool in
            switch Result(catching: { () throws(Errno) in try ProcessResponsibility.responsible(for: server) }) {
            case .success(let responsible): responsible == owner
            case .failure(.noSuchProcess): false
            case .failure(let error): throw DomainError<AutomationReason>(subject: "owner of process \(server)", reason: .system(error))
            }
        }
        let served = Dictionary(grouping: candidates.filter { row in servers.contains(row.owner) }, by: \.frame)
        return owned.map { row in
            var matched = row
            let compatible = served[row.frame]?.filter { candidate in row.title != nil && candidate.title == row.title } ?? []
            let sameTitle = hosts[row.frame]?.count(where: { candidate in candidate.title == row.title })
            matched.remote = compatible.count == 1 && sameTitle == 1 ? compatible.first?.number : nil
            return matched
        }
    }

    private static func projected(_ records: [WindowRecord], in connection: ServerConnection) -> [Self] {
        let placements: [(UInt64, (record: SpaceRecord, display: UUID?))] = connection.managedDisplays().flatMap { display in
            display.spaces.map { record in (record.id, (record: record, display: Optional(display.displayUUID))) }
        }
        let spaces: [UInt64: Space] = Dictionary(placements) { shared, next in (next.record, shared.display == next.display ? next.display : nil) }.mapValues { placed in
            Space(placed.record, display: placed.display)
        }
        return records.filter { record in record.level >= 0 && !record.bounds.isEmpty }.map { record in
            let placed = record.spaceIDs.compactMap { id in spaces[id] }
            let shown = record.isOrderedIn && (placed.isEmpty || placed.contains(where: \.shown)) && record.tags.isDisjoint(with: [.hidden, .minimized])
            return Self(
                owner: record.ownerPID, number: record.id, frame: record.bounds, layer: record.level, onScreen: shown, title: record.title.flatMap { title in title.isEmpty ? nil : title },
                parent: record.parentID, spaces: placed, minimized: record.tags.contains(.minimized), shared: !record.tags.contains(.avoidsCapture), desktop: record.tags.contains(.desktopPicture),
                presented: shown)
        }
    }

    // --- [CONTAINER]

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
}

extension InstanceState.Activity {
    static func statusItems(hostedIn windows: [InstanceState.Window]) throws(DomainError<AutomationReason>) -> [pid_t: Int] {
        try windows.filter(\.statusBar).map { bar throws(DomainError<AutomationReason>) -> [pid_t: Int] in
            switch Result(catching: { () throws(DomainError<AutomationReason>) -> [pid_t: Int] in
                let items: [AXUIElement] = try AXUIElementCreateApplication(bar.owner).elements(.windows).filter { window in window.drawingWindowID == bar.number }.map {
                    window throws(DomainError<AutomationReason>) -> [AXUIElement] in try window.elements(.children)
                }.flatMap(\.self)
                let owners: [pid_t?] = try items.map { item throws(DomainError<AutomationReason>) -> pid_t? in try (item.elements(.children).first ?? item).process }
                return Dictionary(grouping: owners.compactMap(\.self), by: \.self).mapValues(\.count)
            }) {
            case .success(let counts): counts
            case .failure(let error) where error.reason.is(\.notOpen): [:]
            case .failure(let error): throw error
            }
        }.reduce(into: [:]) { merged, counts in merged.merge(counts, uniquingKeysWith: max) }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension RunningApplication {
    // --- [SNAPSHOT]

    struct Snapshot: Encodable, Sendable {
        let instance: ProcessInstance
        let identifier: String
        let name: String?
        let url: URL
        let language: String?
        let launchDate: Date?
        let usage: EncodedResult<ResourceUsage>?
        let powerAssertions: EncodedResult<[String: [String]]>?
        let state: InstanceState
        let listeningPorts: EncodedResult<[in_port_t]>

        init(
            _ instance: RunningApplication, state: InstanceState, language: Locale.Language? = nil, usage: Result<ResourceUsage, Errno>? = nil,
            powerAssertions: Result<[String: [String]], DomainError<HostReason>>? = nil, listeningPorts: Result<[in_port_t], Errno>? = nil
        ) throws(DomainError<AutomationReason>) {
            (url, identifier) =
                switch (instance.bundlePathURL, instance.bundleIdentifier) {
                case let (url?, identifier?): (url, identifier)
                case (nil, _): throw .init(subject: "bundle path of process \(instance.process.pid)", reason: .absent)
                case (_, nil): throw .init(subject: "bundle identifier of process \(instance.process.pid)", reason: .absent)
                }
            self.instance = instance.process
            name = instance.localizedName
            self.language = language?.minimalIdentifier
            launchDate = instance.launchDate
            self.usage = usage.map(EncodedResult.init)
            self.powerAssertions = powerAssertions.map(EncodedResult.init)
            self.state = state
            self.listeningPorts = EncodedResult(listeningPorts ?? state.running.map { _ in Result { () throws(Errno) -> [in_port_t] in try instance.process.listeningPorts() } } ?? .success([]))
        }
    }

    var bundlePathURL: URL? { application.bundleURL.flatMap { bundle in bundle == application.executableURL ? nil : bundleURL } }

    // --- [LIFETIME]

    func lifetime(clock: some Clock<Duration> & Sendable) -> some AsyncSequence<InstanceState, Never> & Sendable {
        let (terminated, terminating) = AsyncStream<Bool>.makeStream()
        let workspace = NSWorkspace.shared
        let token = workspace.notificationCenter.addObserver(of: workspace, for: NSWorkspace.DidTerminateApplicationMessage.self) { [pid = process.pid] message in
            terminating.yield(message.application.processIdentifier == pid)
        }
        terminating.onTermination = { _ in NSWorkspace.shared.notificationCenter.removeObserver(token) }
        terminating.yield(application.isTerminated)
        return InstanceState.lifetime(
            exits: process.exits(), terminated: terminated, subject: "Exit events of \(application.displayName)",
            reportLookup: { [process] in
                let read = CrashReport.reports(limit: 1) { report in report.isWritten(by: process) }
                return read.failures.first.map(Result.failure) ?? read.reports.first.map(Result.success)
            }, clock: clock)
    }
}
