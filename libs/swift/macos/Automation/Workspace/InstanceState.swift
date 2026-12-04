import AppKit
@unsafe @preconcurrency import ApplicationServices
import AsyncAlgorithms
package import CasePaths
import CasePathsCore
import Diagnostics
package import Encoding
import Processes
import SPI.SkyLight
import Subprocess
import System

// --- [MODELS] --------------------------------------------------------------------------

@CasePathable
package enum InstanceState: CaseTagged, Equatable, Sendable {
    package struct Activity: Equatable, Sendable {
        @CasePathable
        enum Status: CaseTagged, Equatable, Sendable {
            case launching
            case responding
            case unresponsive(thread: ProcessStatus)

            var isIdle: Bool {
                switch self {
                    case .launching, .unresponsive(.running), .unresponsive(.runnable), .unresponsive(.throttled), .unresponsive(.uninterruptible): false
                    case .responding, .unresponsive(.sleeping), .unresponsive(.stopped), .unresponsive(.traced): true
                }
            }
        }

        let status: Status
        let active: Bool
        var windows: [Window]
        let usage: Result<ResourceUsage.Interval, Errno>?
        var statusItems: Result<Int, ApplicationFailure>?

        var prompting: [Window] { windows.filter(\.prompting) }
    }

    struct Window: Encodable, Equatable, Sendable {
        struct QueryOptions: OptionSet, Sendable {
            let rawValue: UInt8

            static let remote = Self(rawValue: 1 << 0)
        }

        private enum CodingKeys: CodingKey {
            case number, title, frame, onScreen, hidden, minimized, container, kind, document, prompting, presented
        }

        let owner: pid_t
        let number: CGWindowID
        let title: String?
        let frame: CGRect
        let layer: CGWindowLevel
        var parent: CGWindowID?
        var spaces: [UInt64] = []
        let onScreen: Bool
        var hidden: Bool = false
        var minimized: Bool = false
        let shared: Bool
        var remote: CGWindowID?
        var container: Int?
        var kind: Container.Kind?
        var document: URL?
        var prompting: Bool = false
        var presented: Bool
    }

    package struct Termination: Equatable, Sendable {
        let exit: ProcessExit
        let report: Result<DiagnosticReport, ProcessFailure>?
    }

    case running(Activity)
    case failed(failure: ApplicationFailure)
    case exited(termination: Termination)
}

extension InstanceState.Window {
    init?(row: [String: Any]) {
        guard let owner = row[kCGWindowOwnerPID as String] as? pid_t, let number = row[kCGWindowNumber as String] as? CGWindowID, let layer = row[kCGWindowLayer as String] as? CGWindowLevel,
            let bounds = row[kCGWindowBounds as String] as? [String: Any], let frame = CGRect(dictionaryRepresentation: bounds as CFDictionary)
        else { return nil }
        let named: String? = row[kCGWindowName as String] as? String
        let onScreen: Bool = row[kCGWindowIsOnscreen as String] as? Bool ?? false
        self.init(
            owner: owner,
            number: number,
            title: named?.isEmpty == false ? named : nil,
            frame: frame,
            layer: layer,
            onScreen: onScreen,
            shared: row[kCGWindowSharingState as String] as? UInt32 != CGWindowSharingType.none.rawValue,
            presented: onScreen,
        )
    }

    static func all(_ listed: CGWindowListOption, relativeTo window: CGWindowID = kCGNullWindowID, of owner: pid_t? = nil, options: QueryOptions = []) -> [Self] {
        let listing: [Self] = (CGWindowListCopyWindowInfo(listed, window) as? [[String: Any]] ?? []).compactMap(Self.init(row:)).filter { row in row.layer >= 0 && !row.frame.isEmpty }
        let rows: [Self] = listing.filter { row in owner.map { owner in row.owner == owner } ?? true }
        guard options.contains(.remote) else { return rows }
        let servers: [pid_t: pid_t] = Dictionary(
            uniqueKeysWithValues: Set(listing.map(\.owner)).compactMap { (server: pid_t) -> (pid_t, pid_t)? in
                Result(catching: { () throws(Errno) -> pid_t in try ProcessInstance.responsible(for: server) })[case: \.success].flatMap { (responsible: pid_t) -> (pid_t, pid_t)? in
                    responsible == server ? nil : (server, responsible)
                }
            }
        )
        let served: [CGRect: [Self]] = Dictionary(grouping: listing.filter { row in servers[row.owner] != nil }, by: \.frame)
        return rows.map { row in
            var twinned: Self = row
            twinned.remote = served[row.frame]?.first { twin in servers[twin.owner] == row.owner && twin.title == row.title }?.number
            return twinned
        }
    }

    static func querySpaces(of rows: [Self]) throws(ApplicationFailure) -> [Self] {
        guard !rows.isEmpty else { return rows }
        let current: Set<UInt64> = try Set(WindowServerConnection.managedDisplaySpaces().displays.map(\.currentSpace))
        guard let iterator = SLSWindowQueryWindows(SLSMainConnectionID(), rows.map(\.number) as CFArray, .spaces).flatMap(SLSWindowQueryResultCopyWindows) else {
            throw ApplicationFailure(subject: "Spaces of \(rows.count) windows", reason: .refused)
        }
        let placed: [CGWindowID: Int] = Dictionary(rows.indices.map { index in (rows[index].number, index) }) { first, _ in first }
        var queried: [Self] = rows
        while SLSWindowIteratorAdvance(iterator) {
            let number: CGWindowID = SLSWindowIteratorGetWindowID(iterator)
            guard let index = placed[number] else { continue }
            guard let spaces = SLSWindowIteratorCopySpaces(iterator) else { throw ApplicationFailure(subject: "Spaces of window \(number)", reason: .refused) }
            let parent: CGWindowID = SLSWindowIteratorGetParentID(iterator)
            queried[index].parent = parent == kCGNullWindowID ? nil : parent
            queried[index].spaces = Array(sequence(state: spaces) { (spaces: inout SLSSpaceIterator) -> UInt64? in SLSSpaceIteratorAdvance(spaces) ? SLSSpaceIteratorGetSpaceID(spaces) : nil })
            queried[index].minimized = SLSWindowIteratorGetTags(iterator).contains(.minimized)
            queried[index].hidden = !queried[index].onScreen && !current.isDisjoint(with: queried[index].spaces)
        }
        return queried
    }

    func described(by container: Container?, blocking: Bool) -> Self {
        var described = self
        described.container = container?.ref
        described.kind = container?.kind
        described.document = container?.document
        described.prompting = container?.prompting ?? blocking
        described.presented = container != nil || onScreen
        return described
    }
}

extension InstanceState.Activity {
    static func statusBars(in windows: [InstanceState.Window]) -> [InstanceState.Window] {
        windows.filter { (row: InstanceState.Window) -> Bool in row.layer == CGWindowLevelForKey(.mainMenuWindow) && NSRunningApplication(processIdentifier: row.owner) != nil }
    }

    static func statusItems(hostedIn windows: [InstanceState.Window]) throws(ApplicationFailure) -> [pid_t: Int] {
        let counts: [[pid_t: Int]] = try statusBars(in: windows).map { bar throws(ApplicationFailure) -> [pid_t: Int] in
            do throws(ApplicationFailure) {
                let shown: [AXUIElement] = try AXUIElementCreateApplication(bar.owner).elements(.windows).filter { window in window.window == bar.number }
                let items: [AXUIElement] = Array(try shown.map { window throws(ApplicationFailure) -> [AXUIElement] in try window.elements(.children) }.joined())
                let owners: [pid_t?] = try items.map { item throws(ApplicationFailure) -> pid_t? in try (item.elements(.children).first ?? item).process }
                return Dictionary(owners.compactMap(\.self).map { owner in (owner, 1) }, uniquingKeysWith: +)
            } catch  where error.reason.is(\.notOpen) {
                return [:]
            }
        }
        return counts.reduce(into: [:]) { merged, bar in merged.merge(bar, uniquingKeysWith: max) }
    }
}

extension InstanceState.Termination: Encodable {
    private enum CodingKeys: String, CodingKey {
        case tag = "_tag"
        case status, signal, unread, failure, detail, reportPending, report
    }

    package func encode(to encoder: any Encoder) throws {
        var fields = encoder.container(keyedBy: CodingKeys.self)
        let (tag, field, value, detail): (CodingKeys, CodingKeys, any Encodable, [ExitDetail]) =
            switch exit {
                case .exited(.exited(let status), let detail): (.status, .status, status, detail)
                case .exited(.signaled(let signal), let detail): (.signal, .signal, signal, detail)
                case .unobserved(.exited(let status)?): (.status, .status, status, [])
                case .unobserved(.signaled(let signal)?): (.signal, .signal, signal, [])
                case .statusWithheld(let detail): (.unread, .failure, ApplicationFailure(subject: "Exit status", reason: .system(.permissionDenied)), detail)
                case .unobserved(nil): (.unread, .failure, ApplicationFailure(subject: "Exit status", reason: .system(.noSuchProcess)), [])
            }
        try fields.encode(tag.stringValue, forKey: .tag)
        try fields.encode(value, forKey: field)
        if !detail.isEmpty { try fields.encode(detail, forKey: .detail) }
        if report == nil, exit.producesReport != false { try fields.encode(true, forKey: .reportPending) }
        let reported: EncodedResult<DiagnosticReport>? = report.map { read in EncodedResult(read) }
        try fields.encodeIfPresent(reported, forKey: .report)
    }
}

extension InstanceState.Activity: Encodable {
    private enum CodingKeys: CodingKey {
        case active, status, usage, windows, statusItems
    }

    package func encode(to encoder: any Encoder) throws {
        var fields = encoder.container(keyedBy: CodingKeys.self)
        try fields.encode(active, forKey: .active)
        try fields.encode(status, forKey: .status)
        let used: EncodedResult<ResourceUsage.Interval>? = usage.map { read in EncodedResult(read) }
        try fields.encodeIfPresent(used, forKey: .usage)
        try fields.encode(prompting + windows.filter { window in !window.prompting }, forKey: .windows)
        let items: EncodedResult<Int>? = statusItems.map { read in EncodedResult(read) }
        try fields.encodeIfPresent(items, forKey: .statusItems)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Instance {
    func lifetime(clock: some Clock<Duration> & Sendable) -> some AsyncSequence<InstanceState, Never> & Sendable {
        let (ended, ending) = AsyncStream<ProcessExit?>.makeStream()
        let (terminated, terminating) = AsyncStream<InstanceState?>.makeStream()
        let subject: String = "Exit events of \(application.name)"
        let cut = process.exits().map { (exit: Result<ProcessExit, Errno>) -> InstanceState? in
            guard case .failure(let error) = exit else {
                ending.yield(exit[case: \.success])
                ending.finish()
                return nil
            }
            let observation: NSKeyValueObservation = self.application.observe(\.isTerminated, options: [.initial]) {
                (application: NSRunningApplication, _: NSKeyValueObservedChange<Bool>) -> Void in
                guard application.isTerminated else { return }
                ending.yield(nil)
                ending.finish()
                terminating.yield(nil)
            }
            terminating.onTermination = { (_: AsyncStream<InstanceState?>.Continuation.Termination) -> Void in observation.invalidate() }
            return .failed(failure: ApplicationFailure(subject: subject, reason: .system(error)))
        }
        let lived = merge(cut, terminated).prefix { (state: InstanceState?) -> Bool in state != nil }.compactMap(\.self)
        let exits = ended.flatMap { (exit: ProcessExit?) -> AsyncStream<Result<ProcessExit, Errno>> in
            exit.map { (exit: ProcessExit) -> AsyncStream<Result<ProcessExit, Errno>> in
                AsyncStream { (continuation: AsyncStream<Result<ProcessExit, Errno>>.Continuation) -> Void in
                    continuation.yield(.success(exit))
                    continuation.finish()
                }
            } ?? self.process.exits()
        }
        let exited = exits.compactMap { (exit: Result<ProcessExit, Errno>) -> ProcessExit? in exit[case: \.success] }
        return chain(lived, exited.flatMap { (exit: ProcessExit) in self.terminations(after: exit, clock: clock) }).removeDuplicates()
    }

    private func terminations(after exit: ProcessExit, clock: some Clock<Duration> & Sendable) -> some AsyncSequence<InstanceState, Never> & Sendable {
        [false, true].async.compactMap { (reported: Bool) -> InstanceState? in
            switch (reported, exit.producesReport) {
                case (false, _): .exited(termination: InstanceState.Termination(exit: exit, report: nil))
                case (true, true), (true, nil):
                    .exited(
                        termination: InstanceState.Termination(
                            exit: exit,
                            report: await Result { () async throws(ProcessFailure) in
                                try await DiagnosticReport.first(writtenBy: self.process, since: self.application.launchDate ?? .distantPast, clock: clock)
                            },
                        )
                    )
                case (true, false): nil
            }
        }
    }
}
