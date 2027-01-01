public import AccessibilityControl
internal import Algorithms
public import AppKit
@unsafe @preconcurrency internal import ApplicationServices.HIServices
internal import AsyncAlgorithms
internal import CasePaths
internal import Concurrency
internal import Containers
@unsafe @preconcurrency internal import CoreFoundation
public import CoreGraphics
internal import Encoding
public import Foundation
public import IdentifiedCollections
internal import MacOSSPI
internal import MemberwiseInit
internal import OrderedCollections
public import Processes
internal import Synchronization
internal import System

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct WindowIdentity: Equatable, Sendable {
    public let ownerPID: pid_t
    public let process: ProcessInstance?
    public let title: String?
    public let role: NSAccessibility.Role?
    public let subrole: NSAccessibility.Subrole?
    public let tabGroupID: String?
    public let documentURL: URL?
}

struct TabGroups<Element: Hashable & Sendable>: Sendable {
    @CasePathable enum Bar: Equatable, Sendable {
        case absent
        case shown(Element)
    }

    private var bars: (listed: Set<CGWindowID>, read: [CGWindowID: Bar]) = ([], [:])
    private var members: BoundedCache<Element, Set<CGWindowID>>

    init(capacity: Int) { members = BoundedCache(capacity: capacity) }

    func bars(of listed: Set<CGWindowID>) -> [CGWindowID: Bar] { bars.listed == listed ? bars.read : [:] }

    mutating func settle(_ read: [CGWindowID: Bar], of listed: Set<CGWindowID>) -> [Set<CGWindowID>] {
        let previous = bars(of: listed)
        let changed = Set(read.lazy.compactMap { previous[$0.key] != $0.value ? $0.key : nil })
        bars = (listed, read)
        let showing = Dictionary(grouping: read.compactMapValues { $0[case: \.shown] }, by: \.value).mapValues { Set($0.lazy.map(\.key)) }
        let left = members.removeAll { group, held in showing[group] != nil || !held.isDisjoint(with: changed) }.map { group, held in (group, held.subtracting(read.keys)) }
        let settled = Dictionary(uniqueKeysWithValues: left).merging(showing) { held, shown in held.union(shown) }.filter { _, held in !held.isEmpty }
        settled.forEach { group, held in members.insert(held, forKey: group) }
        return showing.keys.compactMap { group in settled[group] }
    }

    mutating func forget(_ id: CGWindowID) {
        bars.read[id] = nil
        bars.listed.remove(id)
        let affected = members.removeAll { _, held in held.contains(id) }
        affected.lazy.filter { $0.value.count > 1 }.forEach { group, held in members[group] = held.subtracting(CollectionOfOne(id)) }
    }

    static func keys(of shown: [Set<CGWindowID>], apart separate: Set<CGWindowID>, in desired: Set<CGWindowID>, retaining prior: [CGWindowID: String]) -> [CGWindowID: String] {
        let prior = prior.filter { desired.contains($0.key) }
        let shown = shown.map { group in group.intersection(desired) }.filter { group in !group.isEmpty }
        let visible = Dictionary(shown.enumerated().lazy.flatMap { index, group in group.lazy.map { ($0, index) } }) { first, _ in first }
        let free = Dictionary(grouping: prior, by: \.value).values.compactMap { entries -> (group: Int?, members: Set<CGWindowID>)? in
            let members = Set(entries.lazy.map(\.key).filter { visible[$0] == nil && !separate.contains($0) })
            let holders = Set(entries.compactMap { visible[$0.key] })
            return members.isEmpty ? nil : (holders.count == 1 ? holders.first : nil, members)
        }
        let additions = Dictionary(grouping: free, by: \.group)
        let joined = shown.enumerated().map { index, group in group.union((additions[index] ?? []).lazy.flatMap(\.members)) }
        let hidden = additions[nil]?.map(\.members) ?? []
        let ordered: [[CGWindowID]] = (joined + hidden).map { members in members.sorted() }.sorted { (lhs: [CGWindowID], rhs: [CGWindowID]) -> Bool in
            lhs.count > rhs.count || (lhs.count == rhs.count && lhs.lexicographicallyPrecedes(rhs))
        }
        let reserved = Set(prior.values)
        let assigned = sequence(state: (groups: ordered.makeIterator(), used: Set<String>())) { state -> [(CGWindowID, String)]? in
            state.groups.next().map { members in
                let claims = Dictionary(members.lazy.compactMap { prior[$0].map { ($0, 1) } }, uniquingKeysWith: +)
                let winner = claims.filter { !state.used.contains($0.key) }.min { lhs, rhs in (rhs.value, lhs.key) < (lhs.value, rhs.key) }?.key
                func fresh() -> String {
                    let base = members.map { String($0) }.joined(separator: "-")
                    return sequence(first: base) { $0 + "'" }.first { !reserved.contains($0) && !state.used.contains($0) } ?? base
                }
                let key = winner ?? fresh()
                state.used.insert(key)
                return members.map { ($0, key) }
            }
        }
        return Dictionary(assigned.joined()) { _, assigned in assigned }
    }
}

final class ProcessWindows: Sendable {
    private struct State {
        var windows: BoundedCache<CGWindowID, UUID>
        var observations: [UUID: (task: Task<Void, Never>, handle: AXElementHandle, observer: AXObserverSession?)] = [:]
        var tabs: TabGroups<AXElementHandle>
        var hidden: HiddenWindows
        var lookups: [UUID: Set<CGWindowID>] = [:]

        init(capacity: Int) { (windows, tabs, hidden) = (BoundedCache(capacity: capacity), TabGroups(capacity: capacity), HiddenWindows(capacity: capacity)) }

        mutating func reserve(_ handle: AXElementHandle, for id: CGWindowID, during lookup: UUID, observing: () -> Task<Void, Never>) -> [Task<Void, Never>] {
            switch windows.peek(id) {
            case let existing? where observations[existing]?.handle == handle: return []
            case _ where lookups[lookup]?.contains(id) != true: return []
            case _ where windows.capacity.map({ limit in observations.count >= limit && observations.values.count(where: { $0.observer == nil }) >= limit }) == true:
                return windows.removeValue(forKey: id).flatMap { observations[$0]?.task }.map { [$0] } ?? []
            default:
                observations[lookup] = (observing(), handle, nil)
                return windows.insert(lookup, forKey: id).displaced.compactMap { observations[$0.value]?.task }
            }
        }

        mutating func publish(_ observer: AXObserverSession, for id: CGWindowID, during lookup: UUID) throws(AccessibilityError) {
            try AccessibilityError.require(windows.peek(id) == lookup && observer.receives(.uiElementDestroyed), .notOpen)
            observations[lookup]?.observer = observer
        }

        mutating func invalidate(_ id: CGWindowID) -> Task<Void, Never>? {
            lookups = lookups.mapValues { $0.subtracting(CollectionOfOne(id)) }
            hidden.forget(id)
            tabs.forget(id)
            return windows.removeValue(forKey: id).flatMap { observations[$0]?.task }
        }

        mutating func invalidate(_ id: CGWindowID, heldBy lookup: UUID) -> Task<Void, Never>? { windows.peek(id) == lookup ? invalidate(id) : nil }

        mutating func unwatch(_ id: CGWindowID, heldBy lookup: UUID) -> Task<Void, Never>? { windows.peek(id) == lookup ? windows.removeValue(forKey: id).flatMap { observations[$0]?.task } : nil }

        func requireLookup(_ lookup: UUID, of id: CGWindowID) throws(AccessibilityError) { try AccessibilityError.require(lookups[lookup].required(or: .cancelled).contains(id), .notOpen) }
    }

    let retired = Deferred<Void, Never>()
    private let worker: ProcessRequests
    private let policy: ServerConnection.WindowPolicy
    private let association: @Sendable (AXUIElement, pid_t) throws(AccessibilityError) -> CGWindowID?
    private let state: Mutex<State?>

    init(
        worker: ProcessRequests, policy: ServerConnection.WindowPolicy,
        association: @escaping @Sendable (AXUIElement, pid_t) throws(AccessibilityError) -> CGWindowID? = { element, pid throws(AccessibilityError) in try element.associatedWindow(for: pid) }
    ) {
        (self.worker, self.policy, self.association) = (worker, policy, association)
        state = Mutex(State(capacity: policy.windowCacheCapacity))
    }

    // --- [OBSERVATION]

    func invalidate(_ id: CGWindowID) { state.withLock { $0?.invalidate(id) }?.cancel() }

    func retire() {
        switch state.withLock({ $0.take() })?.observations.values.map(\.task) {
        case nil: ()
        case let tasks?:
            tasks.forEach { $0.cancel() }
            Task.detached { [retired] in
                await tasks.async.forEach { await $0.value }
                retired.resolve()
            }
        }
    }

    private func associate(_ handle: AXElementHandle, with id: CGWindowID, during lookup: UUID) -> AXUIElement {
        let displaced = state.withLock { held in held?.reserve(handle, for: id, during: lookup) { Task.detached { [self] in await observe(handle, as: id, during: lookup) } } }
        displaced?.forEach { $0.cancel() }
        return handle.element
    }

    private func observe(_ handle: AXElementHandle, as id: CGWindowID, during lookup: UUID) async {
        let started = worker.currentInstant()
        var watching: AXObserverSession?
        do throws(any Error) {
            let observer = try await worker.observe(
                on: handle.element, startingAt: started, ending: { [weak self] _ in self?.state.withLock { $0?.observations[lookup]?.task }?.cancel() },
                handler: { [weak self] _ in self?.state.withLock { $0?.invalidate(id, heldBy: lookup) }?.cancel() })
            watching = observer
            let reply = await observer.changeNotifications(adding: [.uiElementDestroyed], startingAt: started)[.uiElementDestroyed]
            try AccessibilityError.require(try reply.required(or: .missing).get().isRegistrationAccepted, .unsupported)
            try await worker.access(handle.element) { [self] raw throws(AccessibilityError) in
                try AccessibilityError.require(state.withLock { $0?.windows.peek(id) == lookup } && observer.receives(.uiElementDestroyed), .notOpen)
                try AccessibilityError.require(association(raw, worker.pid) == id, .notOpen)
                try state.withLock { held throws(AccessibilityError) in
                    try AccessibilityError.require(held != nil, .cancelled)
                    try held?.publish(observer, for: id, during: lookup)
                }
            }
            try await Task.waitForCancellation()
        } catch { _ = state.withLock { $0?.unwatch(id, heldBy: lookup) } }
        await withTaskCancellationShield { [watching] in
            watching?.invalidate()
            await watching?.retirement()
        }
        worker.forget(CollectionOfOne(handle.element))
        state.withLock { $0?.observations[lookup] = nil }
    }

    // --- [WINDOW_REFERENCES]

    func read<Value>(_ id: CGWindowID, _ operation: (AXUIElement) throws(AccessibilityError) -> Value) throws(AccessibilityError) -> Value? {
        try resolving([id]) { lookup throws(AccessibilityError) in
            let target = try element(id, during: lookup)
            let reservation = try state.withLock { held throws(AccessibilityError) -> UUID? in
                try held.required(or: .cancelled).requireLookup(lookup, of: id)
                return held?.windows.peek(id).flatMap { key in held?.observations[key]?.handle.element == target ? key : nil }
            }
            do throws(AccessibilityError) { return try target.map(operation) } catch where error.cause == .notOpen {
                reservation.flatMap { key in state.withLock { $0?.invalidate(id, heldBy: key) } }?.cancel()
                throw error
            }
        }
    }

    func observation(for id: CGWindowID) -> (key: UUID, handle: AXElementHandle, observer: AXObserverSession)? {
        state.withLock { held in
            let key = held?.windows[id]
            return key.flatMap { key in held?.observations[key].flatMap { watch in watch.observer.map { (key, watch.handle, $0) } } }
        }
    }

    private func element(_ id: CGWindowID, during lookup: UUID) throws(AccessibilityError) -> AXUIElement? {
        let cached = observation(for: id)
        let current = try cached.flatMap { watch throws(AccessibilityError) -> AXUIElement? in
            do throws(AccessibilityError) {
                try AccessibilityError.require(watch.observer.receives(.uiElementDestroyed), .notOpen)
                let window = try association(watch.handle.element, worker.pid)
                return window == id && watch.observer.receives(.uiElementDestroyed) ? watch.handle.element : nil
            } catch where error.cause == .notOpen { return nil }
        }
        switch current {
        case let element?: return element
        case nil:
            cached.flatMap { stale in state.withLock { $0?.unwatch(id, heldBy: stale.key) } }?.cancel()
            let (candidates, failures) = try worker.application.windows().windowCandidates
            var unresolved = failures.first
            let listed = candidates.firstNonNil { handle -> Result<AXElementHandle, AccessibilityError>? in
                do throws(AccessibilityError) { return try association(handle.element, worker.pid) == id ? .success(handle) : nil } catch {
                    unresolved = unresolved ?? error
                    return error.endsSearch ? .failure(error) : nil
                }
            }
            let found: AXElementHandle? =
                switch listed {
                case let result?: try result.get()
                case nil where policy.hiddenWindowSearch.limit > 0: try hidden(id, during: lookup)
                case nil: nil
                }
            let failure: AccessibilityError? = found == nil ? unresolved : nil
            try failure?.raise()
            return found.map { handle in associate(handle, with: id, during: lookup) }
        }
    }

    private func resolving<Value>(_ ids: Set<CGWindowID>, _ operation: (UUID) throws(AccessibilityError) -> Value) throws(AccessibilityError) -> Value {
        let lookup = UUID()
        try state.withLock { held throws(AccessibilityError) in
            try AccessibilityError.require(held != nil, .cancelled)
            held?.lookups[lookup] = ids
        }
        defer { state.withLock { $0?.lookups[lookup] = nil } }
        return try operation(lookup)
    }

    // --- [HIDDEN_WINDOWS]

    private func hidden(_ id: CGWindowID, during lookup: UUID) throws(AccessibilityError) -> AXElementHandle? {
        let create = try unsafe _AXUIElementCreateWithRemoteToken.required(or: .absent)
        var token = InlineArray<20, UInt8>(repeating: 0)
        token.store(worker.pid, at: 0)
        token.store(UInt32(0x636F_636F), at: 8)
        let (search, started) = (policy.hiddenWindowSearch, worker.currentInstant())
        let end = started.advanced(by: search.duration)
        let deadline = ProcessRequests.deadline.map { min($0, end) } ?? end
        func probe(_ number: UInt64, _ found: [CGWindowID: UInt64]) throws(AccessibilityError) -> HiddenWindows.Answer {
            try AccessibilityError.checkCancellation()
            try AccessibilityError.require(worker.currentInstant() < deadline, .system(.timedOut))
            token.store(number, at: 12)
            let created = withUnsafeBytes(of: token) { bytes in unsafe create(Data(bytes) as CFData)?.takeRetainedValue() }
            let element = try created.required(or: .unanswered)
            do throws(AccessibilityError) {
                let probed = try worker.timed(element, until: deadline)
                let matches = (probed.actualProcess ?? probed.process) == worker.pid
                try AccessibilityError.require(worker.currentInstant() < deadline, .system(.timedOut))
                let window = try matches ? probed.associatedWindow(until: deadline) : nil
                let isNew = window.map { found[$0] == nil } == true
                let role = try isNew ? worker.timed(probed, until: deadline).value(.role)?.text : nil
                try AccessibilityError.require(worker.currentInstant() < deadline, .system(.timedOut))
                return window.map { window -> HiddenWindows.Answer in role == NSAccessibility.Role.window.rawValue ? .window(window, AXElementHandle(element)) : .part } ?? .nothing
            } catch where error.cause == .notOpen { return .nothing }
        }
        func walk(from first: UInt64, limit: Int) throws(AccessibilityError) -> AXElementHandle? {
            let walked = HiddenWindows.walk(for: id, from: first, limit: limit, asking: probe)
            let retry = worker.currentInstant().advanced(by: search.rest)
            try state.withLock { held throws(AccessibilityError) in
                try held?.requireLookup(lookup, of: id)
                held?.hidden.record(walked, for: id, retryingAt: retry)
            }
            return try walked.match.get()
        }
        switch state.withLock({ $0?.hidden.lookup(id, at: started) }) {
        case .known(let number)?:
            switch try HiddenWindows.walk(for: id, from: number, limit: 1, asking: probe).match.get() {
            case let match?: return match
            case nil:
                let first = state.withLock { held in
                    held?.hidden.forget(id)
                    return held?.hidden.firstUncached ?? 0
                }
                return try walk(from: first, limit: search.limit)
            }
        case .unknown(let first)?: return try walk(from: first, limit: search.limit)
        case .resting?, nil: return nil
        }
    }

    // --- [TABS]

    fileprivate func inspect(_ desired: Set<CGWindowID>) throws(AccessibilityError) -> WindowReads {
        try resolving(desired) { lookup throws(AccessibilityError) in
            let (candidates, listing) = try worker.application.windows().windowCandidates
            let associations = candidates.map { handle in (handle: handle, window: Result { () throws(AccessibilityError) in try association(handle.element, worker.pid) }) }
            let windows = OrderedDictionary(associations.lazy.compactMap { entry in entry.window.success.flatMap(\.self).map { ($0, entry.handle) } }) { first, _ in first }
            let reads = windows.compactMap { id, handle in
                desired.contains(id)
                    ? (id: id, attributes: handle.element.attributes([.role, .subrole, .document, .title]), bar: Result { () throws(AccessibilityError) in try tabBar(of: handle.element) }) : nil
            }
            try AccessibilityError.checkCancellation()
            let failure =
                listing.first ?? associations.firstNonNil { $0.window.failure }
                ?? reads.firstNonNil { read in
                    read.attributes.fields.firstNonNil { field in AccessibilityError.failure { () throws(AccessibilityError) in _ = try read.attributes.value(field.name) } } ?? read.bar.failure
                }
            let bars = Dictionary(uniqueKeysWithValues: reads.compactMap { read in read.bar.success.map { (read.id, $0) } })
            let (groups, live) = try state.withLock { held throws(AccessibilityError) in
                let live = try (held?.lookups[lookup]).required(or: .cancelled)
                return (held?.tabs.settle(bars.filter { live.contains($0.key) }, of: Set(windows.keys).subtracting(desired.subtracting(live))) ?? [], live)
            }
            return WindowReads(
                attributes: Dictionary(uniqueKeysWithValues: reads.map { ($0.id, $0.attributes) }), shown: groups, separate: Set(bars.filter { $0.value == .absent }.keys),
                invalidated: desired.subtracting(live), failure: failure.map(WindowServerError.init))
        }
    }

    private func tabBar(of window: AXUIElement) throws(AccessibilityError) -> TabGroups<AXElementHandle>.Bar {
        let children = try worker.visit(window.elements(.children)) { child throws(AccessibilityError) in (AXElementHandle(child), try child.value(.role)?.text) }
        let group = children.first { $0.1 == NSAccessibility.Role.tabGroup.rawValue }
        try AccessibilityError.require(group != nil || children.allSatisfy { $0.1 != nil }, .missing)
        return group.map { .shown($0.0) } ?? .absent
    }
}

private struct WindowReads: Sendable {
    var attributes: [CGWindowID: AXUIElement.Attributes] = [:]
    var shown: [Set<CGWindowID>] = []
    var separate: Set<CGWindowID> = []
    var invalidated: Set<CGWindowID> = []
    var failure: WindowServerError?
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension ServerConnection {
    public func identities(
        of windows: IdentifiedArrayOf<WindowRecord>, retaining previous: [CGWindowID: WindowIdentity] = [:]
    ) async -> (identities: [CGWindowID: WindowIdentity], failures: [pid_t: WindowServerError]) {
        let retained = previous.lazy.filter { id, known in windows[id: id].map { $0.ownerPID == known.ownerPID } ?? true }
        let prior = Dictionary(grouping: retained, by: \.value.ownerPID)
        let batches: [(pid_t, [CGWindowID: WindowIdentity], WindowServerError?)] = await Dictionary(grouping: windows, by: \.ownerPID).concurrentMap { [self] entry in
            let (pid, owned) = (entry.key, entry.value)
            let (identities, failure) = await identities(in: Set(owned.lazy.map(\.id)), owner: pid, retaining: prior[pid] ?? [])
            return (pid, identities, failure)
        }
        return (Dictionary(batches.flatMap { $0.1 }) { first, _ in first }, Dictionary(uniqueKeysWithValues: batches.compactMap { pid, _, failure in failure.map { failure in (pid, failure) } }))
    }

    private func identities(
        in observed: Set<CGWindowID>, owner pid: pid_t, retaining previous: [(key: CGWindowID, value: WindowIdentity)]
    ) async -> (identities: [CGWindowID: WindowIdentity], failure: WindowServerError?) {
        let owner = Result { () throws(WindowServerError) in try transport.processInstance(pid) }
        let process = owner.success
        let prior = Dictionary(uniqueKeysWithValues: previous.lazy.filter { process != nil && $0.value.process == process }.map { ($0.key, $0.value) })
        let desired = observed.union(prior.keys)
        let outcome = await Result { () async throws(WindowServerError) -> WindowReads? in
            let worker = try WindowServerError.catching { try accessibility.worker(for: owner.get()) }
            return try await WindowServerError.catching {
                try await worker.perform { [windowAccess] () throws(AccessibilityError) in try windowAccess.processes?.windows(through: worker).inspect(desired) }
            }
        }
        let reads = outcome.success.flatMap(\.self) ?? WindowReads(failure: outcome.failure)
        let live = desired.subtracting(reads.invalidated)
        let tabs = TabGroups<AXElementHandle>.keys(of: reads.shown, apart: reads.separate, in: live, retaining: prior.compactMapValues(\.tabGroupID))
        let identities = live.map { id -> (CGWindowID, WindowIdentity) in
            func field<Value>(_ name: NSAccessibility.Attribute, _ held: KeyPath<WindowIdentity, Value?>, _ decode: (AttributeValue<AXElementHandle>) -> Value?) -> Value? {
                switch reads.attributes[id]?[name]?.observation {
                case .value(let value): decode(value)
                case nil, .unanswered, .refused(.cannotComplete): prior[id]?[keyPath: held]
                default: nil
                }
            }
            let title = field(.title, \.title) { $0.text }
            let role = field(.role, \.role) { $0.text.map(NSAccessibility.Role.init(rawValue:)) }
            let subrole = field(.subrole, \.subrole) { $0.text.map(NSAccessibility.Subrole.init(rawValue:)) }
            let document = field(.document, \.documentURL) { value in value.documentURL.flatMap { url in url.scheme == nil ? nil : url } }
            return (id, WindowIdentity(ownerPID: pid, process: process, title: title, role: role, subrole: subrole, tabGroupID: tabs[id], documentURL: document))
        }
        return (Dictionary(uniqueKeysWithValues: identities), reads.failure)
    }

    public func window(for element: Element, reading fields: WindowRecord.Fields = .standard) async throws(WindowServerError) -> WindowRecord? {
        try await projectedWindow(for: element, reading: fields, priority: .medium)
    }

    func projectedWindow(
        for element: Element, reading fields: WindowRecord.Fields, priority: AccessibilityClient.Priority, timeout: Duration? = nil, startingAt start: ContinuousClock.Instant? = nil
    ) async throws(WindowServerError) -> WindowRecord? {
        let start = start ?? accessibility.currentInstant()
        try requireOpen()
        let (source, number) = try await WindowServerError.catching { () async throws(any Error) -> (Element, CGWindowID?) in
            _ = try element.handle(in: accessibility)
            let (direct, link, deadline) = try await element.access(priority: priority, timeout: timeout, startingAt: start) {
                raw throws(AccessibilityError) -> (CGWindowID?, AXElementHandle?, ContinuousClock.Instant?) in
                let direct = try raw.associatedWindow()
                return (direct, try direct == nil ? raw.element(.window).map(AXElementHandle.init) : nil, ProcessRequests.deadline)
            }
            switch link {
            case nil: return (element, direct)
            case let link?:
                let linked = try accessibility.element(link.element)
                let limit = deadline.map { start.duration(to: $0) } ?? .zero
                return (linked, try await linked.access(priority: priority, timeout: limit, startingAt: start) { raw throws(AccessibilityError) in try raw.associatedWindow() })
            }
        }
        let reported = number.flatMap { id in source.process.map { process in (id: id, receiver: process.pid, owner: (source.applicationProcess ?? process).pid) } }
        let isDirect = source.owner == nil
        let rows = try reported.map { window throws(WindowServerError) -> IdentifiedArrayOf<WindowRecord> in
            let selection: WindowSelection = isDirect ? .ids([window.id]) : .all
            return try windows(selection, reading: isDirect ? fields : fields.union(.title))
        }
        try WindowServerError.catching {
            try element.receiver()
            try source.receiver()
        }
        var record = reported.flatMap { window in rows?.projected(window.id, receiver: window.receiver, owner: window.owner) }
        let title = fields.read(.title, record?.title)
        record?.title = title
        return record
    }
}

extension IdentifiedArray where ID == CGWindowID, Element == WindowRecord {
    package func projected(_ id: CGWindowID, receiver: pid_t, owner: pid_t) -> WindowRecord? {
        switch self[id: id] {
        case let drawing? where drawing.ownerPID == owner: return drawing
        case let drawing? where drawing.ownerPID == receiver && drawing.title?.isEmpty == false && (try? ProcessInstance.responsible(for: receiver)) == owner:
            let matching = filter { [receiver, owner].contains($0.ownerPID) && $0.bounds == drawing.bounds && $0.title == drawing.title }
            return matching.count == 2 ? matching.first { $0.ownerPID == owner } : nil
        default: return nil
        }
    }
}

extension AXUIElement {
    package func drawingWindow(using rows: IdentifiedArrayOf<WindowRecord>) throws(AccessibilityError) -> CGWindowID? {
        try associatedWindow().flatMap { id throws(AccessibilityError) in
            let owner = try process.required(or: .incomplete(.unavailable))
            return rows.projected(id, receiver: actualProcess ?? owner, owner: owner)?.id
        }
    }

    package func associatedWindow(for receiver: pid_t? = nil, until deadline: ContinuousClock.Instant? = nil) throws(AccessibilityError) -> CGWindowID? {
        try AccessibilityError.require(receiver == nil || receiver == (actualProcess ?? process), .incomplete(.unavailable))
        do throws(AccessibilityError) { return try drawingWindow(until: deadline) } catch where error.isAbsent && error.cause != .accessibility(AccessibilityStatus(.notImplemented)) { return nil }
    }
}

extension AccessibilityError {
    fileprivate var endsSearch: Bool {
        switch cause {
        case .cancelled, .system(.timedOut), .circuitOpen, .unanswered, .unresponsive: true
        default: false
        }
    }
}
