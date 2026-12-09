import AppKit
@unsafe @preconcurrency import ApplicationServices
import AsyncAlgorithms
package import CasePaths
import CasePathsCore
import Diagnostics
import Encoding
import Processes
import Subprocess
import System

// --- [MODELS] --------------------------------------------------------------------------

@CasePathable
package enum InstanceState: Encodable, Equatable, Sendable {
    package struct Activity: Equatable, Sendable {
        @CasePathable
        enum Status: Encodable, Equatable, Sendable {
            private enum CodingKeys: CodingKey {
                case thread
            }

            case launching
            case responding
            case unresponsive(thread: MainThread.Status)

            var isIdle: Bool {
                switch self {
                    case .launching, .unresponsive(.running), .unresponsive(.runnable), .unresponsive(.throttled), .unresponsive(.uninterruptible): false
                    case .responding, .unresponsive(.sleeping), .unresponsive(.stopped), .unresponsive(.traced): true
                }
            }

            func encode(to encoder: any Encoder) throws {
                switch self {
                    case .launching:
                        try encoder.encodeTag("launching")
                    case .responding:
                        try encoder.encodeTag("responding")
                    case .unresponsive(let thread):
                        var fields = try encoder.encodeTag("unresponsive", keyedBy: CodingKeys.self)
                        try fields.encode(thread, forKey: .thread)
                }
            }
        }

        let status: Status
        let active: Bool
        var windows: [Window]
        let usage: Result<ResourceUsage.Interval, Errno>?
        var statusItems: Result<Int, AutomationError>?

        var prompting: [Window] { windows.filter(\.prompting) }

        package var isLaunching: Bool { status == .launching }
    }

    struct Window: Encodable, Equatable, Sendable {
        private enum CodingKeys: CodingKey {
            case number, title, frame, onScreen, minimized, spaces, container, kind, document, prompting, presented
        }

        let owner: pid_t
        let number: CGWindowID
        let title: String?
        let frame: CGRect
        let layer: CGWindowLevel
        var parent: CGWindowID?
        var spaces: [Space] = []
        let onScreen: Bool
        var minimized: Bool = false
        let shared: Bool
        var remote: CGWindowID?
        var container: Int?
        var kind: Container.Kind?
        var document: URL?
        var prompting: Bool = false
        var presented: Bool

        var hidden: Bool { !onScreen && spaces.contains(where: \.shown) }
    }

    package struct Termination: Equatable, Sendable {
        let exit: ProcessExit
        let report: Result<DiagnosticReport, DiagnosticFailure>?
    }

    private enum CodingKeys: CodingKey {
        case failure, termination
    }

    case running(Activity)
    case failed(failure: AutomationError)
    case exited(termination: Termination)

    package func encode(to encoder: any Encoder) throws {
        switch self {
            case .running(let activity):
                try encoder.encodeTag("running")
                try activity.encode(to: encoder)
            case .failed(let failure):
                var fields = try encoder.encodeTag("failed", keyedBy: CodingKeys.self)
                try fields.encode(failure, forKey: .failure)
            case .exited(let termination):
                var fields = try encoder.encodeTag("exited", keyedBy: CodingKeys.self)
                try fields.encode(termination, forKey: .termination)
        }
    }
}

extension InstanceState.Window {
    init?(row: [String: Any]) {
        guard let owner = row[kCGWindowOwnerPID as String] as? pid_t, let number = row[kCGWindowNumber as String] as? CGWindowID, number != kCGNullWindowID,
            let layer = row[kCGWindowLayer as String] as? CGWindowLevel,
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

    static func listed(_ option: CGWindowListOption, relativeTo window: CGWindowID = kCGNullWindowID) throws(AutomationError) -> [Self] {
        if option == .optionIncludingWindow, window == kCGNullWindowID { return [] }
        guard let rows = CGWindowListCopyWindowInfo(option, window) as? [[String: Any]] else { throw AutomationError(.invalidConnection, subject: "window list") }
        return rows.compactMap(Self.init(row:))
    }

    static func described(_ number: CGWindowID) throws(AutomationError) -> Self? {
        try all(.optionAll).first { row in row.number == number }
    }

    static func all(_ option: CGWindowListOption, relativeTo window: CGWindowID = kCGNullWindowID, of owner: pid_t? = nil, remote: Bool = false) throws(AutomationError) -> [Self] {
        let listing: [Self] = try listed(option, relativeTo: window).filter { row in row.layer >= 0 && !row.frame.isEmpty }
        let rows: [Self] = listing.filter { row in owner.map { owner in row.owner == owner } ?? true }
        guard remote, !rows.isEmpty else { return rows }
        let ownedFrames: Set<CGRect> = Set(rows.map(\.frame))
        let candidates: [Self]
        if let owner {
            candidates = listing.filter { row in row.owner != owner && ownedFrames.contains(row.frame) }
        } else {
            let byFrame: [CGRect: [Self]] = Dictionary(grouping: listing, by: \.frame)
            candidates = byFrame.values.filter { group in Set(group.map(\.owner)).count > 1 }.flatMap(\.self)
        }
        guard !candidates.isEmpty else { return rows }
        let pairs: [(pid_t, pid_t)?] = try Set(candidates.map(\.owner)).map { (server: pid_t) throws(AutomationError) -> (pid_t, pid_t)? in
            try responsibleProcess(of: server).flatMap { (responsible: pid_t) -> (pid_t, pid_t)? in responsible == server ? nil : (server, responsible) }
        }
        let servers: [pid_t: pid_t] = Dictionary(uniqueKeysWithValues: pairs.compactMap(\.self))
        guard !servers.isEmpty else { return rows }
        let served: [CGRect: [Self]] = Dictionary(grouping: candidates.filter { row in servers[row.owner] != nil }, by: \.frame)
        return rows.map { row in
            var twinned: Self = row
            twinned.remote = served[row.frame]?.first { twin in servers[twin.owner] == row.owner && twin.title == row.title }?.number
            return twinned
        }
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
        let menuLevel: CGWindowLevel = CGWindowLevelForKey(.mainMenuWindow)
        return windows.filter { row in row.layer == menuLevel && NSRunningApplication(processIdentifier: row.owner) != nil }
    }

    static func statusItems(hostedIn windows: [InstanceState.Window]) throws(AutomationError) -> [pid_t: Int] {
        let counts: [[pid_t: Int]] = try statusBars(in: windows).map { bar throws(AutomationError) -> [pid_t: Int] in
            do throws(AutomationError) {
                let shown: [AXUIElement] = try AXUIElementCreateApplication(bar.owner).elements(.windows).filter { (window: AXUIElement) throws(AutomationError) -> Bool in
                    try window.window == bar.number
                }
                let items: [AXUIElement] = Array(try shown.map { window throws(AutomationError) -> [AXUIElement] in try window.elements(.children) }.joined())
                let owners: [pid_t?] = try items.map { item throws(AutomationError) -> pid_t? in try (item.elements(.children).first ?? item).process }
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
        let (tag, field, value, detail): (CodingKeys, CodingKeys, any Encodable, [ProcessExit.Detail]) =
            switch exit {
                case .exited(.exited(let status), let detail): (.status, .status, status, detail)
                case .exited(.signaled(let signal), let detail): (.signal, .signal, signal, detail)
                case .unobserved(.exited(let status)?): (.status, .status, status, [])
                case .unobserved(.signaled(let signal)?): (.signal, .signal, signal, [])
                case .statusWithheld(let detail): (.unread, .failure, AutomationError(subject: "Exit status", reason: .system(.permissionDenied)), detail)
                case .unobserved(nil): (.unread, .failure, AutomationError(subject: "Exit status", reason: .system(.noSuchProcess)), [])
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
            return .failed(failure: AutomationError(subject: subject, reason: .system(error)))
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
                            report: await Result { () async throws(DiagnosticFailure) in
                                try await DiagnosticReport.first(writtenBy: self.process, since: self.application.launchDate ?? .distantPast, clock: clock)
                            },
                        )
                    )
                case (true, false): nil
            }
        }
    }
}
