internal import Algorithms
internal import AppKit
@unsafe @preconcurrency internal import ApplicationServices.HIServices
internal import Applications
internal import AsyncAlgorithms
public import CasePaths
internal import Concurrency
public import CoreGraphics
public import Encoding
public import Foundation
internal import Host
internal import Hosting
public import Processes
internal import Subprocess
public import System
internal import WindowServer

// --- [MODELS] --------------------------------------------------------------------------

public struct SpaceSnapshot: Encodable, Hashable, Sendable {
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
                    case .failure(let cause): .unresponsive(thread: nil, source: source, threadFailure: AutomationError(.system(cause)))
                    }
            }
        }

        public let status: Status
        public let active: Bool
        public internal(set) var windows: [Window]
        public let usage: Result<ResourceUsage.Interval, Errno>?
        public internal(set) var statusItems: Result<Int, AutomationError>?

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
        public let frame: CGRect
        public let layer: CGWindowLevel
        public let onScreen: Bool
        public internal(set) var title: String?
        public internal(set) var parent: CGWindowID?
        public internal(set) var spaces: [SpaceSnapshot] = []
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
        enum Report: Sendable {
            case pending
            case completed(Result<CrashReport, HostingError>?)
        }

        public let exit: ProcessExit
        let report: Report

        public var reportPending: Bool {
            switch report {
            case .pending: true
            case .completed: false
            }
        }

        public static func == (lhs: Self, rhs: Self) -> Bool {
            switch (lhs.exit == rhs.exit, lhs.report, rhs.report) {
            case (true, .completed(.success(let first)?), .completed(.success(let second)?)): first == second
            case (true, .completed(.failure(let first)?), .completed(.failure(let second)?)): first.reason.wireCase == second.reason.wireCase
            case (true, .pending, .pending), (true, .completed(nil), .completed(nil)): true
            default: false
            }
        }
    }

    // --- [CASES]

    case running(Activity)
    case failed(failure: AutomationError)
    case exited(termination: Termination)
}

extension InstanceState {
    // --- [LIFETIME]

    public static let defaultReportBackoff: [Duration] = [.milliseconds(250), .milliseconds(500), .seconds(1)]

    static func lifetime(
        exits: some AsyncSequence<Result<ProcessExit, Errno>, Never> & Sendable, terminated: some AsyncSequence<Bool, Never> & Sendable,
        reportLookup: @escaping @Sendable () -> Result<CrashReport, HostingError>?, clock: some Clock<Duration> & Sendable, reportBackoff: [Duration] = defaultReportBackoff
    ) -> some AsyncSequence<Self, Never> & Sendable {
        let delayed = reportBackoff.async.map { delay async -> Bool in
            switch await Result(catching: { try await clock.sleep(for: delay) }) {
            case .success: true
            case .failure: false
            }
        }.prefix(while: \.self).map { _ in () }
        let attempts = chain([()].async, delayed)
        return merge(exits, terminated.filter(\.self).map { _ in Result<ProcessExit, Errno>.success(.unobserved(nil)) }).prefix(1).flatMap { outcome in
            let (state, pending): (Self, ProcessExit?) =
                switch outcome {
                case .success(let exit) where exit.producesReport != false: (.exited(termination: Termination(exit: exit, report: .pending)), exit)
                case .success(let exit): (.exited(termination: Termination(exit: exit, report: .completed(nil))), nil)
                case .failure(let error): (.failed(failure: .init(.system(error))), nil)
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

    public func encode(to encoder: any Encoder) throws(EncodingError) {
        try EncodingError.converting(self, at: encoder.codingPath) {
            let (status, detail): (Status, [ProcessExit.Detail]) =
                switch exit {
                case .exited(.exited(let code), let detail): (.status(status: code), detail)
                case .exited(.signaled(let signal), let detail): (.signal(signal: signal), detail)
                case .statusWithheld(let detail): (.unread(failure: AutomationError(.refused)), detail)
                case .unobserved(.exited(let code)?): (.status(status: code), [])
                case .unobserved(.signaled(let signal)?): (.signal(signal: signal), [])
                case .unobserved(nil): (.unread(failure: AutomationError(.absent)), [])
                }
            try status.encode(to: encoder)
            var fields = encoder.container(keyedBy: CodingKeys.self)
            try fields.encodeIfPresent(detail.isEmpty ? nil : detail, forKey: .detail)
            switch report {
            case .pending: ()
            case .completed(let read): try fields.encodeIfPresent(read.map(EncodedResult.init), forKey: .report)
            }
            try fields.encodeIfPresent(reportPending ? true : nil, forKey: .reportPending)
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
    }

    public func encode(to encoder: any Encoder) throws(EncodingError) {
        try EncodingError.converting(self, at: encoder.codingPath) {
            var fields = encoder.container(keyedBy: CodingKeys.self)
            try fields.encode(status, forKey: .status)
            try fields.encode(active, forKey: .active)
            try fields.encode(windows, forKey: .windows)
            try fields.encodeIfPresent(usage.map(EncodedResult.init), forKey: .usage)
            try fields.encodeIfPresent(statusItems.map(EncodedResult.init), forKey: .statusItems)
        }
    }
}

extension InstanceState.Window {
    // --- [CATALOG]

    var statusBar: Bool { onScreen && layer == CGWindowLevelForKey(.mainMenuWindow) }

    static func front(among rows: [Self], in connection: ServerConnection) -> CGWindowID? {
        rows.first { row in row.onScreen && row.kind != .menu && connection.window(id: row.number, reading: [])?.isTransientSurface != true }?.number
    }

    static func described(_ number: CGWindowID, in connection: ServerConnection) -> Self? {
        projected(connection.window(id: number, reading: [.spaces, .title]).map { record in [record] } ?? [], in: connection).first
    }

    static func listed(in connection: ServerConnection, of owner: pid_t? = nil, reading fields: WindowRecord.Fields = [.title], where included: (Self) -> Bool = { _ in true }) -> [Self] {
        let records = connection.windows(reading: fields.union(.spaces))
        return projected(owner.map { owner in records.filter { record in record.ownerPID == owner } } ?? records, in: connection).filter(included)
    }

    static func listed(in connection: ServerConnection, responsibleFor owner: pid_t, where included: (Self) -> Bool = { _ in true }) throws(AutomationError) -> [Self] {
        let (others, owned) = listed(in: connection, where: included).partitioned { row in row.owner == owner }
        let hosts = Dictionary(grouping: owned, by: \.frame)
        let candidates = others.filter { row in hosts[row.frame] != nil }
        let serving = try servers(among: candidates, for: owner)
        let served = Dictionary(grouping: candidates.filter { row in serving.contains(row.owner) }, by: \.frame)
        return owned.map { row in
            var matched = row
            let compatible = served[row.frame]?.filter { candidate in row.title != nil && candidate.title == row.title } ?? []
            let sameTitle = hosts[row.frame]?.count(where: { candidate in candidate.title == row.title })
            matched.remote = compatible.count == 1 && sameTitle == 1 ? compatible.first?.number : nil
            return matched
        }
    }

    static func servers(among rows: [Self], for owner: pid_t) throws(AutomationError) -> Set<pid_t> {
        try Set(
            rows.map(\.owner).uniqued().filter { server throws(AutomationError) -> Bool in
                switch server == owner ? Result<pid_t, Errno>.success(owner) : Result(catching: { () throws(Errno) in try ProcessResponsibility.responsible(for: server) }) {
                case .success(let responsible): responsible == owner
                case .failure(.noSuchProcess): false
                case .failure(let error): throw AutomationError(.system(error))
                }
            })
    }

    private static func projected(_ records: [WindowRecord], in connection: ServerConnection) -> [Self] {
        let placements: [(UInt64, (record: SpaceRecord, display: UUID?))] = connection.managedDisplays().flatMap { display in
            display.spaces.map { record in (record.id, (record: record, display: Optional(display.displayUUID))) }
        }
        let spaces: [UInt64: SpaceSnapshot] = Dictionary(placements) { shared, next in (next.record, shared.display == next.display ? next.display : nil) }.mapValues { placed in
            SpaceSnapshot(placed.record, display: placed.display)
        }
        return records.filter { record in record.level >= 0 && !record.bounds.isEmpty }.map { record in
            let placed = record.spaceIDs.compactMap { id in spaces[id] }
            let shown = record.isOrderedIn && record.alpha > 0 && (placed.isEmpty || placed.contains(where: \.shown)) && record.tags.isDisjoint(with: [.hidden, .minimized])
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
    static func statusItems(using workers: ProcessAXWorkerPool) async throws(AutomationError) -> [pid_t: Int] {
        let hosts = Array(await workers.statusItems())
        let perHost: [[pid_t: Int]] = try await hosts.concurrentMap { entry async throws(AutomationError) -> [pid_t: Int] in
            let counted = await Result { () async throws(WindowServerError) -> [pid_t: Int] in
                let worker = try workers.worker(for: entry.key)
                let items = try entry.value.get()
                let owners: [pid_t?] = try await worker.accessBatch(of: items.map(\.element)) { target throws(WindowServerError) in
                    let page = target.elementPage(.children, limit: 1)
                    return (try page.answer.answered(page.elements, process: entry.key)?.first ?? target).process
                }.map { outcome throws(WindowServerError) in try outcome.get() }
                return Dictionary(grouping: owners.compactMap(\.self), by: \.self).mapValues(\.count)
            }
            return switch counted {
            case .success(let counts): counts
            case .failure(let failure) where failure.reason == .notOpen || failure.reason == .noSuchProcess: [:]
            case .failure(let failure): throw AutomationError(failure)
            }
        }
        return Dictionary(perHost.joined().map { owner, count in (owner, count) }, uniquingKeysWith: max)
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
            powerAssertions: Result<[String: [String]], HostError>? = nil, listeningPorts: Result<[in_port_t], Errno>? = nil
        ) throws(AutomationError) {
            (url, identifier) =
                switch (instance.bundleURL, instance.bundleIdentifier) {
                case (let url?, let identifier?): (url, identifier)
                case (nil, _), (_, nil): throw .init(.absent)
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

    // --- [LIFETIME]

    func lifetime(clock: some Clock<Duration> & Sendable, reportBackoff: [Duration] = InstanceState.defaultReportBackoff) -> some AsyncSequence<InstanceState, Never> & Sendable {
        let (terminated, terminating) = AsyncStream<Bool>.makeStream()
        let workspace = NSWorkspace.shared
        let token = workspace.notificationCenter.addObserver(of: workspace, for: NSWorkspace.DidTerminateApplicationMessage.self) { [pid = process.pid] message in
            terminating.yield(message.application.processIdentifier == pid)
        }
        terminating.onTermination = { _ in NSWorkspace.shared.notificationCenter.removeObserver(token) }
        terminating.yield(application.isTerminated)
        return InstanceState.lifetime(
            exits: process.exits(), terminated: terminated,
            reportLookup: { [process] in
                CrashReport.reports(since: Date(timeIntervalSince1970: TimeInterval(process.started / USEC_PER_SEC)), limit: 1) { report in report.kind == .crash && report.isWritten(by: process) }
                    .reports.first.map(Result.success)
            }, clock: clock, reportBackoff: reportBackoff)
    }
}
