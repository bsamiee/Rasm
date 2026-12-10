import AppKit
package import Applications
import AsyncAlgorithms
import CasePaths
@unsafe @preconcurrency import CoreFoundation
import CoreGraphics
package import Diagnostics
import Encoding
package import Foundation
package import Host
import OrderedCollections
package import Processes
package import System
import Trust
import WindowServer

// --- [TYPES] ---------------------------------------------------------------------------

package typealias Instance = RunningApplication

// --- [MODELS] --------------------------------------------------------------------------

struct Space: Encodable, Hashable, Sendable {
    let id: UInt64
    let type: UInt32
    let shown: Bool
    let display: UUID?

    init(id: UInt64, type: UInt32, shown: Bool, display: UUID?) {
        self.id = id
        self.type = type
        self.shown = shown
        self.display = display
    }

    init(_ record: SpaceRecord, display: UUID?) {
        id = record.id
        type = record.rawType
        shown = record.isOrderedIn
        self.display = display
    }
}

@CasePathable
@TaggedEncodable
package enum InstanceState: Equatable, Sendable {
    // --- [TYPES]

    package struct Activity: Equatable, Sendable {
        @CasePathable
        @TaggedEncodable
        enum Status: Equatable, Sendable {
            case launching
            case responding
            case unresponsive(thread: MainThread.Status)

            var isIdle: Bool {
                switch self {
                    case .launching: false
                    case .responding, .unresponsive: true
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

    struct Window: Encodable, Equatable, Sendable, CustomStringConvertible {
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

        var description: String {
            title.map { title in "window \(AttributeValue.Scalar.text(title))" }
                ?? "window \(SIMD2(frame.minX, frame.minY).coordinates)"
        }

        init(
            owner: pid_t,
            number: CGWindowID,
            frame: CGRect,
            layer: CGWindowLevel,
            onScreen: Bool,
            title: String? = nil,
            parent: CGWindowID? = nil,
            spaces: [Space] = [],
            minimized: Bool = false,
            shared: Bool = false,
            remote: CGWindowID? = nil,
            container: Int? = nil,
            kind: Container.Kind? = nil,
            document: URL? = nil,
            prompting: Bool = false,
            presented: Bool? = nil,
        ) {
            self.owner = owner
            self.number = number
            self.title = title
            self.frame = frame
            self.layer = layer
            self.parent = parent
            self.spaces = spaces
            self.onScreen = onScreen
            self.minimized = minimized
            self.shared = shared
            self.remote = remote
            self.container = container
            self.kind = kind
            self.document = document
            self.prompting = prompting
            self.presented = presented ?? onScreen
        }
    }

    package struct Termination: Equatable, Sendable {
        let exit: ProcessExit
        let report: Result<CrashReport, DiagnosticError>?
    }

    // --- [CASES]

    case running(Activity)
    case failed(failure: AutomationError)
    case exited(termination: Termination)
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension RunningApplication {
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
            _ instance: RunningApplication,
            state: InstanceState,
            language: Locale.Language? = nil,
            usage: Result<ResourceUsage, Errno>? = nil,
            powerAssertions: Result<[String: [String]], HostError>? = nil,
            listeningPorts: Result<[in_port_t], Errno>? = nil,
        ) throws(AutomationError) {
            let subject = "process \(instance.process.pid)"
            guard let bundle = instance.application.bundleURL, bundle != instance.executableURL, let url = instance.bundleURL else {
                throw AutomationError(subject: "bundle path of \(subject)", reason: .absent)
            }
            guard let identifier = instance.bundleIdentifier else {
                throw AutomationError(subject: "bundle identifier of \(subject)", reason: .absent)
            }
            let ports: Result<[in_port_t], Errno> =
                listeningPorts
                ?? (state.is(\.running)
                    ? Result { () throws(Errno) -> [in_port_t] in try instance.process.listeningPorts() }
                    : .success([]))
            self.instance = instance.process
            self.identifier = identifier
            name = instance.localizedName
            self.url = url
            self.language = language?.minimalIdentifier
            launchDate = instance.launchDate
            self.usage = usage.map(EncodedResult.init)
            self.powerAssertions = powerAssertions.map(EncodedResult.init)
            self.state = state
            self.listeningPorts = EncodedResult(ports)
        }
    }

    var bundlePathURL: URL? {
        guard let bundle = application.bundleURL, bundle != executableURL else { return nil }
        return bundleURL
    }

    func lifetime<C: Clock<Duration> & Sendable>(clock: C) -> some AsyncSequence<InstanceState, Never> & Sendable {
        let (terminated, terminating) = AsyncStream<Bool>.makeStream()
        let observation = application.observe(\.isTerminated, options: [.initial]) { app, _ in
            if app.isTerminated {
                terminating.yield(true)
                terminating.finish()
            }
        }
        terminating.onTermination = { _ in observation.invalidate() }
        let reportLookup: @Sendable () -> Result<CrashReport, DiagnosticError>? = { [process] in
            let read = CrashReport.reports(limit: 1) { report in report.isWritten(by: process) }
            if let failure = read.failures.first { return .failure(failure) }
            return read.reports.first.map(Result.success)
        }
        return InstanceState.lifetime(
            exits: process.exits(),
            terminated: terminated,
            subject: "Exit events of \(displayName)",
            reportLookup: reportLookup,
            clock: clock,
        )
    }
}

extension InstanceState.Window {
    init?(row: [String: Any]) {
        guard let owner = row[kCGWindowOwnerPID as String] as? pid_t,
            let number = row[kCGWindowNumber as String] as? CGWindowID,
            let layer = row[kCGWindowLayer as String] as? CGWindowLevel,
            let bounds = row[kCGWindowBounds as String] as? [String: Any],
            let frame = CGRect(dictionaryRepresentation: bounds as CFDictionary)
        else { return nil }
        let named: String? = row[kCGWindowName as String] as? String
        let onScreen: Bool = row[kCGWindowIsOnscreen as String] as? Bool ?? false
        let rawSharing = row[kCGWindowSharingState as String] as? CGWindowSharingType.RawValue
        let shared = rawSharing.flatMap(CGWindowSharingType.init(rawValue:)) != CGWindowSharingType.none
        self.init(
            owner: owner,
            number: number,
            frame: frame,
            layer: layer,
            onScreen: onScreen,
            title: named.flatMap { text in text.isEmpty ? nil : text },
            shared: shared,
            presented: onScreen,
        )
    }

    static func listed(_ option: CGWindowListOption, relativeTo window: CGWindowID = kCGNullWindowID) throws(AutomationError) -> [Self] {
        guard let listed = CGWindowListCopyWindowInfo(option, window) as? [[String: Any]] else {
            throw AutomationError(subject: "window list", reason: .absent)
        }
        return listed.compactMap(Self.init(row:))
    }

    static func described(_ number: CGWindowID, catalog: WindowCatalog? = nil) throws(AutomationError) -> Self? {
        guard let row = try all(.optionIncludingWindow, relativeTo: number, catalog: catalog).first else { return nil }
        return if let catalog { try querySpaces(of: [row], catalog: catalog).first } else { row }
    }

    static func all(
        _ option: CGWindowListOption,
        relativeTo window: CGWindowID = kCGNullWindowID,
        of owner: pid_t? = nil,
        remote: Bool = false,
        catalog: WindowCatalog? = nil,
    ) throws(AutomationError) -> [Self] {
        let listing: [Self] = try listed(option, relativeTo: window).filter { row in row.layer >= 0 && !row.frame.isEmpty }
        let rows: [Self] = listing.filter { row in owner.map { owner in row.owner == owner } ?? true }
        let ownedFrames: Set<CGRect> = Set(rows.map(\.frame))
        let byFrame: [CGRect: [Self]] = remote && owner != nil ? Dictionary(grouping: listing, by: \.frame) : [:]
        let candidates: [Self] =
            byFrame
            .filter { frame, group in ownedFrames.contains(frame) && group.count > 1 }
            .values
            .flatMap { group in group.filter { row in row.owner != owner } }
        let pairs: [(pid_t, pid_t)?] = try Set(candidates.map(\.owner)).map { server throws(AutomationError) -> (pid_t, pid_t)? in
            do throws(Errno) {
                let served = try ProcessResponsibility.responsible(for: server)
                return served == owner ? (server, served) : nil
            } catch {
                throw AutomationError(subject: "owner of process \(server)", reason: .system(error))
            }
        }
        let servers: [pid_t: pid_t] = Dictionary(uniqueKeysWithValues: pairs.compactMap(\.self))
        let served: [CGRect: [Self]] = Dictionary(grouping: candidates.filter { row in servers[row.owner] != nil }, by: \.frame)
        let remapped: [Self] = rows.map { row in
            guard let twin = served[row.frame]?.first(where: { candidate in candidate.title == row.title }) else { return row }
            return Self(
                owner: row.owner,
                number: row.number,
                frame: row.frame,
                layer: row.layer,
                onScreen: row.onScreen,
                title: row.title,
                parent: row.parent,
                spaces: row.spaces,
                minimized: row.minimized,
                shared: row.shared,
                remote: twin.number,
                container: row.container,
                kind: row.kind,
                document: row.document,
                prompting: row.prompting,
                presented: row.presented,
            )
        }
        return if let catalog { try querySpaces(of: remapped, catalog: catalog) } else { remapped }
    }

    static func querySpaces(of rows: [Self], catalog: WindowCatalog) throws(AutomationError) -> [Self] {
        guard !rows.isEmpty else { return rows }
        let displays = catalog.managedDisplays()
        let displayPairs: [(UInt64, UUID)] = displays.flatMap { entry in
            entry.spaces.map { space in (space.id, entry.displayUUID) }
        }
        let spaceDisplays: [UInt64: Set<UUID>] = Dictionary(grouping: displayPairs, by: \.0)
            .mapValues { pairs in Set(pairs.map(\.1)) }
        let spaceByID: [UInt64: Space] = Dictionary(
            displays.flatMap(\.spaces).map { record in
                let assigned = spaceDisplays[record.id, default: []]
                return (record.id, Space(record, display: assigned.count == 1 ? assigned.first : nil))
            }
        ) { _, latest in latest }
        let records = Dictionary(
            catalog.allWindows(options: [.spaces]).map { record in (record.id, record) }
        ) { first, _ in first }
        return rows.map { row in
            guard let record = records[row.number] else { return row }
            return Self(
                owner: row.owner,
                number: row.number,
                frame: row.frame,
                layer: row.layer,
                onScreen: row.onScreen,
                title: row.title,
                parent: record.parentID ?? row.parent,
                spaces: record.spaceIDs.compactMap { id in spaceByID[id] },
                minimized: record.isMinimized,
                shared: row.shared,
                remote: row.remote,
                container: row.container,
                kind: row.kind,
                document: row.document,
                prompting: row.prompting,
                presented: row.presented,
            )
        }
    }

    func described(by container: Container?, blocking: Bool) -> Self {
        Self(
            owner: owner,
            number: number,
            frame: frame,
            layer: layer,
            onScreen: onScreen,
            title: title,
            parent: parent,
            spaces: spaces,
            minimized: container?.minimized ?? minimized,
            shared: shared,
            remote: remote,
            container: container?.ref,
            kind: container?.kind,
            document: container?.document,
            prompting: container?.prompting ?? false,
            presented: onScreen && !blocking && !hidden,
        )
    }
}

extension InstanceState.Activity {
    static func statusBars(in windows: [InstanceState.Window]) -> [InstanceState.Window] {
        let menuLevel: CGWindowLevel = CGWindowLevelForKey(.mainMenuWindow)
        return windows.filter { window in window.onScreen && window.layer == menuLevel }
    }

    static func statusItems(hostedIn windows: [InstanceState.Window]) throws(AutomationError) -> [pid_t: Int] {
        let counts: [[pid_t: Int]] = try statusBars(in: windows).map { bar throws(AutomationError) -> [pid_t: Int] in
            do throws(AutomationError) {
                let shown: [AXUIElement] = try AXUIElement.application(for: bar.owner).elements(.windows).filter { window throws(AutomationError) -> Bool in
                    window.drawingWindowID == bar.number
                }
                let items: [AXUIElement] = Array(try shown.map { window throws(AutomationError) -> [AXUIElement] in try window.elements(.children) }.joined())
                let owners: [pid_t?] = try items.map { item throws(AutomationError) -> pid_t? in try (item.elements(.children).first ?? item).process }
                return Dictionary(owners.compactMap(\.self).map { owner in (owner, 1) }, uniquingKeysWith: +)
            } catch  where error.reason.is(\.notOpen) {
                return [:]
            }
        }
        return Dictionary(counts.joined().map { entry in (entry.key, entry.value) }, uniquingKeysWith: max)
    }
}

extension InstanceState.Termination: Encodable {
    private enum CodingKeys: String, CodingKey {
        case tag = "_tag"
        case status, signal, unread, failure, detail, reportPending, report
    }

    package func encode(to encoder: any Encoder) throws {
        var fields = encoder.container(keyedBy: CodingKeys.self)
        let decodeStatus: (String, [ProcessExit.Detail]) -> (CodingKeys, CodingKeys, any Encodable, [ProcessExit.Detail]) = { text, detail in
            let matched: (CodingKeys, Int32)? =
                switch true {
                    case text.hasPrefix("exited(") && text.hasSuffix(")"): Int32(text.dropFirst(7).dropLast()).map { code in (.status, code) }
                    case text.hasPrefix("signaled(") && text.hasSuffix(")"): Int32(text.dropFirst(9).dropLast()).map { signal in (.signal, signal) }
                    default: nil
                }
            return matched.map { key, code in (key, key, code as any Encodable, detail) }
                ?? (.unread, .failure, EncodedError(error: AutomationError(subject: "exit status", reason: .absent)), detail)
        }
        let (tag, field, value, detail): (CodingKeys, CodingKeys, any Encodable, [ProcessExit.Detail]) =
            switch exit {
                case .exited(let status, let detail): decodeStatus(String(describing: status), detail)
                case .unobserved(let status?): decodeStatus(String(describing: status), [])
                case .statusWithheld(let detail): (.unread, .failure, EncodedError(error: AutomationError(subject: "exit status", reason: .refused)), detail)
                case .unobserved(nil): (.unread, .failure, EncodedError(error: AutomationError(subject: "exit status", reason: .absent)), [])
            }
        try fields.encode(tag.rawValue, forKey: .tag)
        try fields.encode(value, forKey: field)
        if !detail.isEmpty { try fields.encode(detail, forKey: .detail) }
        if let report {
            try fields.encode(EncodedResult(report), forKey: .report)
        } else if exit.producesReport != false {
            try fields.encode(true, forKey: .reportPending)
        }
    }
}

extension InstanceState.Activity: Encodable {
    private enum CodingKeys: CodingKey {
        case status, active, windows, usage, statusItems
    }

    package func encode(to encoder: any Encoder) throws {
        var fields = encoder.container(keyedBy: CodingKeys.self)
        try fields.encode(status, forKey: .status)
        try fields.encode(active, forKey: .active)
        try fields.encode(windows, forKey: .windows)
        let encodedUsage: EncodedResult<ResourceUsage.Interval>? = usage.map { result in EncodedResult(result) }
        let encodedStatusItems: EncodedResult<Int>? = statusItems.map { result in EncodedResult(result) }
        try fields.encodeIfPresent(encodedUsage, forKey: .usage)
        try fields.encodeIfPresent(encodedStatusItems, forKey: .statusItems)
    }
}

extension InstanceState {
    static func lifetime<E: AsyncSequence<Result<ProcessExit, Errno>, Never> & Sendable, T: AsyncSequence<Bool, Never> & Sendable, C: Clock<Duration> & Sendable>(
        exits: E,
        terminated: T,
        subject: String,
        reportLookup: @escaping @Sendable () -> Result<CrashReport, DiagnosticError>?,
        clock: C,
    ) -> AsyncStream<InstanceState> {
        let (ended, ending) = AsyncStream<ProcessExit?>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let cut = exits.map { (result: Result<ProcessExit, Errno>) -> InstanceState? in
            switch result {
                case .success(let exit):
                    ending.yield(exit)
                    ending.finish()
                    return nil
                case .failure(let error):
                    ending.yield(nil)
                    ending.finish()
                    return .failed(failure: AutomationError(subject: subject, reason: .system(error)))
            }
        }
        let observed = terminated.filter(\.self).map { _ -> InstanceState? in
            ending.yield(nil)
            ending.finish()
            return nil
        }
        let (stream, continuation) = AsyncStream<InstanceState>.makeStream()
        let task = Task {
            let merged = merge(cut, observed)
            let terminal =
                await merged
                .prefix { state in state != nil }
                .compactMap(\.self)
                .first { _ in true }
            if let terminal {
                continuation.yield(terminal)
                continuation.finish()
                return
            }
            let capturedExit: ProcessExit? = await ended.first { _ in true }.flatMap(\.self)
            let resolvedExit: ProcessExit = capturedExit ?? .unobserved(nil)
            let reportWindow = Array(
                sequence(state: 0) { attempt -> Duration? in
                    guard attempt < 4 else { return nil }
                    let delay: Duration = attempt == 0 ? .zero : .milliseconds(250 * (1 << (attempt - 1)))
                    attempt += 1
                    return delay
                }
            )
            for (index, delay) in reportWindow.enumerated() {
                if delay > .zero {
                    do { try await clock.sleep(for: delay) } catch { break }
                }
                if index == 0 {
                    continuation.yield(.exited(termination: Termination(exit: resolvedExit, report: nil)))
                }
                if let found = reportLookup() {
                    continuation.yield(.exited(termination: Termination(exit: resolvedExit, report: found)))
                    continuation.finish()
                    return
                }
            }
            continuation.yield(.exited(termination: Termination(exit: resolvedExit, report: nil)))
            continuation.finish()
        }
        continuation.onTermination = { _ in task.cancel() }
        return stream
    }
}
