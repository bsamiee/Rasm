internal import Algorithms
internal import AppKit
package import Applications
@unsafe @preconcurrency internal import ApplicationServices.HIServices
internal import AsyncAlgorithms
internal import CasePaths
internal import CasePathsCore
internal import CoreGraphics
package import Diagnostics
internal import Encoding
package import Errors
package import Foundation
package import Host
package import Processes
internal import Subprocess
package import System
internal import Trust
internal import WindowServer

// --- [MODELS] --------------------------------------------------------------------------

struct Space: Encodable, Hashable, Sendable {
    let id: UInt64
    let type: UInt32
    let shown: Bool
    let display: UUID?

    init(_ record: SpaceRecord, display: UUID?) { (id, type, shown, self.display) = (record.id, record.rawType, record.isOrderedIn, display) }
}

@CasePathable @dynamicMemberLookup @TaggedEncodable package enum InstanceState: Equatable, Sendable {
    // --- [TYPES]

    package struct Activity: Equatable, Sendable {
        @CasePathable @TaggedEncodable enum Status: Equatable, Sendable {
            case launching, responding
            case unresponsive(thread: MainThread.Status)
        }

        let status: Status
        let active: Bool
        var windows: [Window]
        let usage: Result<ResourceUsage.Interval, Errno>?
        var statusItems: Result<Int, DomainError<AutomationReason>>?

        var prompting: Bool { windows.contains(where: \.prompting) }
    }

    struct Window: Encodable, Equatable, Sendable, CustomStringConvertible {
        private enum CodingKeys: CodingKey { case number, title, frame, onScreen, minimized, spaces, container, kind, document, prompting, presented }

        let owner: pid_t
        let number: CGWindowID
        let frame: CGRect
        let layer: CGWindowLevel
        let onScreen: Bool
        var title: String?
        var parent: CGWindowID?
        var spaces: [Space] = []
        var minimized = false
        var shared = false
        var remote: CGWindowID?
        var container: Int?
        var kind: Container.Kind?
        var document: URL?
        var prompting = false
        var presented = true

        var hidden: Bool { !onScreen && spaces.contains(where: \.shown) }

        var description: String { title.map { title in "window \(AttributeValue.Scalar.text(title))" } ?? "window \(SIMD2(frame.minX, frame.minY).coordinates)" }
    }

    package struct Termination: Equatable, Sendable {
        let exit: ProcessExit
        let report: Result<CrashReport, DomainError<DiagnosticReason>>?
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

    package func encode(to encoder: any Encoder) throws {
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
        try fields.encodeIfPresent(report == nil && exit.producesReport != false ? true : nil, forKey: .reportPending)
    }
}

extension InstanceState.Activity: Encodable {
    private enum CodingKeys: CodingKey { case status, active, windows, usage, statusItems }

    package func encode(to encoder: any Encoder) throws {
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

    static func described(_ number: CGWindowID, in catalog: WindowCatalog) -> Self? {
        projected(catalog.window(id: number, options: [.spaces], fields: [.title]).map { record in [record] } ?? [], in: catalog).first
    }

    static func listed(in catalog: WindowCatalog, of owner: pid_t? = nil, where included: (Self) -> Bool = { _ in true }) -> [Self] {
        projected(catalog.allWindows(options: [.spaces], fields: [.title]), in: catalog).filter { row in (owner.map { owner in row.owner == owner } ?? true) && included(row) }
    }

    static func listed(in catalog: WindowCatalog, responsibleFor owner: pid_t) throws(DomainError<AutomationReason>) -> [Self] {
        let (others, owned) = listed(in: catalog).partitioned { row in row.owner == owner }
        let frames = Set(owned.map(\.frame))
        let candidates = others.filter { row in frames.contains(row.frame) }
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
            matched.remote = served[row.frame]?.first { candidate in candidate.title == row.title }?.number
            return matched
        }
    }

    private static func projected(_ records: [WindowRecord], in catalog: WindowCatalog) -> [Self] {
        let placements: [(UInt64, (record: SpaceRecord, display: UUID?))] = catalog.managedDisplays().flatMap { display in
            display.spaces.map { record in (record.id, (record: record, display: Optional(display.displayUUID))) }
        }
        let spaces: [UInt64: Space] = Dictionary(placements) { shared, next in (next.record, shared.display == next.display ? next.display : nil) }.mapValues { placed in
            Space(placed.record, display: placed.display)
        }
        return records.filter { record in record.level >= 0 && !record.bounds.isEmpty && !record.tags.contains(.desktopPicture) }.map { record in
            let placed = record.spaceIDs.compactMap { id in spaces[id] }
            let shown = record.isOrderedIn && (placed.isEmpty || placed.contains(where: \.shown)) && !record.tags.contains(.hidden) && !record.isMinimized
            return Self(
                owner: record.ownerPID, number: record.id, frame: record.bounds, layer: record.level, onScreen: shown, title: record.title.flatMap { title in title.isEmpty ? nil : title },
                parent: record.parentID, spaces: placed, minimized: record.isMinimized, shared: !record.tags.contains(.avoidsCapture), presented: shown)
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

    package struct Snapshot: Encodable, Sendable {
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

        package init(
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
