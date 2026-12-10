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
        private enum CodingKeys: CodingKey {
            case instance, identifier, name, url, language, launchDate, usage, powerAssertions, state, listeningPorts
        }

        let instance: RunningApplication
        let identifier: String
        let url: URL
        let language: Locale.Language?
        let usage: Result<ResourceUsage, Errno>?
        let powerAssertions: Result<[String: [String]], HostError>?
        let state: InstanceState
        let listeningPorts: Result<[in_port_t], Errno>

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
            self.instance = instance
            self.identifier = identifier
            self.url = url
            self.language = language
            self.usage = usage
            self.powerAssertions = powerAssertions
            self.state = state
            self.listeningPorts =
                listeningPorts
                ?? (state.is(\.running)
                    ? Result { () throws(Errno) -> [in_port_t] in try instance.process.listeningPorts() }
                    : .success([]))
        }

        package func encode(to encoder: any Encoder) throws {
            var fields = encoder.container(keyedBy: CodingKeys.self)
            try fields.encode(instance.process, forKey: .instance)
            try fields.encode(identifier, forKey: .identifier)
            try fields.encodeIfPresent(instance.localizedName, forKey: .name)
            try fields.encode(url, forKey: .url)
            let minimal: String? = language?.minimalIdentifier
            try fields.encodeIfPresent(minimal, forKey: .language)
            try fields.encodeIfPresent(instance.launchDate, forKey: .launchDate)
            let used: EncodedResult<ResourceUsage>? = usage.map { read in EncodedResult(read) }
            try fields.encodeIfPresent(used, forKey: .usage)
            let asserted: EncodedResult<[String: [String]]>? = powerAssertions.map { read in EncodedResult(read) }
            try fields.encodeIfPresent(asserted, forKey: .powerAssertions)
            try fields.encode(state, forKey: .state)
            try fields.encode(EncodedResult(listeningPorts), forKey: .listeningPorts)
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
            do throws(DiagnosticError) {
                return try CrashReport.newest(for: process.pid, executable: process.executable).map(Result.success)
            } catch {
                return .failure(error)
            }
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
        let shared = (row[kCGWindowSharingState as String] as? CGWindowSharingType.RawValue).flatMap(CGWindowSharingType.init(rawValue:)) != .none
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
        return try catalog.map { resolvedCatalog in try querySpaces(of: [row], catalog: resolvedCatalog).first } ?? row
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
        let candidates: [Self] =
            if remote, owner != nil {
                Dictionary(grouping: listing, by: \.frame)
                    .filter { frame, group in ownedFrames.contains(frame) && group.count > 1 }
                    .values
                    .flatMap { group in group.filter { row in row.owner != owner } }
            } else {
                []
            }
        let pairs: [(pid_t, pid_t)?] = try Set(candidates.map(\.owner)).map { server throws(AutomationError) -> (pid_t, pid_t)? in
            let served = try Result { () throws(Errno) in try ProcessInstance.responsible(for: server) }
                .mapError { error in AutomationError(subject: "owner of process \(server)", reason: .system(error)) }
                .get()
            return served == owner ? (server, served) : nil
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
        return try catalog.map { activeCatalog in try querySpaces(of: remapped, catalog: activeCatalog) } ?? remapped
    }

    static func querySpaces(of rows: [Self], catalog: WindowCatalog) throws(AutomationError) -> [Self] {
        guard !rows.isEmpty else { return rows }
        let displays = catalog.managedDisplays()
        let spaceDisplays: [UInt64: Set<UUID>] = displays.reduce(into: [:]) { map, entry in
            for space in entry.spaces {
                map[space.id, default: []].insert(entry.displayUUID)
            }
        }
        let spaceByID: [UInt64: Space] =
            displays
            .flatMap(\.spaces)
            .reduce(into: [:]) { map, record in
                let assigned = spaceDisplays[record.id, default: []]
                map[record.id] = Space(record, display: assigned.count == 1 ? assigned.first : nil)
            }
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
        return counts.reduce(into: [:]) { merged, bar in
            merged.merge(bar, uniquingKeysWith: max)
        }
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
                case .exited(.exited(let status), let detail):
                    (.status, .status, status, detail)
                case .exited(.signaled(let signal), let detail):
                    (.signal, .signal, signal, detail)
                case .unobserved(.exited(let status)?):
                    (.status, .status, status, [])
                case .unobserved(.signaled(let signal)?):
                    (.signal, .signal, signal, [])
                case .statusWithheld(let detail):
                    (.unread, .failure, EncodedError(AutomationError(subject: "exit status", reason: .refused)), detail)
                case .unobserved(nil):
                    (.unread, .failure, EncodedError(AutomationError(subject: "exit status", reason: .absent)), [])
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
        let used: EncodedResult<ResourceUsage.Interval>? = usage.map { read in EncodedResult(read) }
        try fields.encodeIfPresent(used, forKey: .usage)
        let items: EncodedResult<Int>? = statusItems.map { read in EncodedResult(read) }
        try fields.encodeIfPresent(items, forKey: .statusItems)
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
        let observed = terminated.compactMap { isDone -> InstanceState? in
            guard isDone else { return nil }
            ending.yield(nil)
            ending.finish()
            return nil
        }
        let (stream, continuation) = AsyncStream<InstanceState>.makeStream()
        let task = Task {
            let terminal = await merge(cut, observed)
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
