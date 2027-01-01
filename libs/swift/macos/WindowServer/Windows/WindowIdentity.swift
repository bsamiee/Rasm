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
        let shown = read.lazy.compactMap { id, bar in bar[case: \.shown].map { (id: id, group: $0) } }
        let showing = Dictionary(grouping: shown, by: \.group).mapValues { Set($0.lazy.map(\.id)) }
        let displaced = members.removeAll { group, held in showing[group] != nil || !held.isDisjoint(with: changed) }
        let remaining = displaced.lazy.map { group, held in (group, held.subtracting(read.keys)) }
        let settled = showing.merging(remaining) { visible, hidden in visible.union(hidden) }
        settled.lazy.filter { !$0.value.isEmpty }.forEach { group, held in members.insert(held, forKey: group) }
        return showing.keys.compactMap { group in settled[group] }
    }

    mutating func forget(_ id: CGWindowID) {
        bars.read[id] = nil
        bars.listed.remove(id)
        switch members.elements.first(where: { $0.value.contains(id) }) {
        case (let group, let held)?: members[group] = held.count == 1 ? nil : held.subtracting(CollectionOfOne(id))
        case nil: break
        }
    }

    static func keys(of shown: [Set<CGWindowID>], apart separate: Set<CGWindowID>, in desired: Set<CGWindowID>, retaining prior: [CGWindowID: String]) -> [CGWindowID: String] {
        let listed = shown.compactMap { group -> Set<CGWindowID>? in group.isDisjoint(with: desired) ? nil : group.intersection(desired) }
        let visible = Dictionary(listed.enumerated().lazy.flatMap { index, group in group.lazy.map { ($0, index) } }) { first, _ in first }
        let remembered = Dictionary(grouping: prior.lazy.filter { desired.contains($0.key) }, by: \.value)
        let free = remembered.values.lazy.compactMap { entries -> (group: Int?, members: [CGWindowID])? in
            let members = entries.compactMap { visible[$0.key] == nil && !separate.contains($0.key) ? $0.key : nil }
            let holders: (min: Int, max: Int)? = members.isEmpty ? nil : entries.lazy.compactMap { visible[$0.key] }.minAndMax()
            let holder = holders?.min == holders?.max ? holders?.min : nil
            return members.isEmpty ? nil : (holder, members)
        }
        let additions = Dictionary(grouping: free, by: \.group)
        let joined = listed.enumerated().lazy.map { index, group -> [CGWindowID] in
            let extra = (additions[index] ?? []).lazy.flatMap(\.members)
            return Algorithms.chain(group, extra).sorted()
        }
        let hidden = (additions[nil] ?? []).lazy.map { $0.members.sorted() }
        let groups = Algorithms.chain(joined, hidden)
        let ordered = groups.sorted { (lhs: [CGWindowID], rhs: [CGWindowID]) -> Bool in lhs.count == rhs.count ? lhs.lexicographicallyPrecedes(rhs) : lhs.count > rhs.count }
        let assigned = sequence(state: (groups: ordered.makeIterator(), used: Set<String>())) { state -> ([CGWindowID], String)? in
            state.groups.next().map { members in
                let claims = members.lazy.compactMap { prior[$0] }.filter { [used = state.used] in !used.contains($0) }
                let votes: [String: Int] = Dictionary(claims.map { ($0, 1) }, uniquingKeysWith: +)
                let winner = votes.min { lhs, rhs in lhs.value == rhs.value ? lhs.key < rhs.key : lhs.value > rhs.value }?.key
                func fresh() -> String {
                    let base = members.lazy.map { String($0) }.joined(separator: "-")
                    return sequence(first: base) { $0 + "'" }.first { remembered[$0] == nil && !state.used.contains($0) } ?? base
                }
                let key = winner ?? fresh()
                state.used.insert(key)
                return (members, key)
            }
        }
        let memberships = assigned.lazy.flatMap { members, key in members.lazy.map { ($0, key) } }
        return Dictionary(memberships) { _, assigned in assigned }
    }
}

final class ProcessWindows: Sendable {
    private struct State {
        let capacity: Int
        lazy var windows = BoundedCache<CGWindowID, UUID>(capacity: capacity)
        var tabs: TabGroups<AXElementHandle>?
        var hidden: HiddenWindows?
        var observations: [UUID: (task: Task<Void, Never>, handle: AXElementHandle, observer: AXObserverSession?)] = [:]
        var lookups: [UUID: Set<CGWindowID>] = [:]

        mutating func reserve(_ handle: AXElementHandle, for id: CGWindowID, during lookup: UUID, observing: () -> Task<Void, Never>) -> Task<Void, Never>? {
            switch windows.peek(id) {
            case let existing? where observations[existing]?.handle == handle: return nil
            case _ where lookups[lookup]?.contains(id) != true: return nil
            case _ where observations.count >= capacity && observations.values.count(where: { $0.observer == nil }) >= capacity:
                return windows.removeValue(forKey: id).flatMap { observations[$0]?.task }
            default:
                observations[lookup] = (observing(), handle, nil)
                let displaced = windows.insert(lookup, forKey: id).displaced.first
                return displaced.flatMap { observations[$0.value]?.task }
            }
        }

        mutating func invalidate(_ id: CGWindowID, heldBy lookup: UUID? = nil) -> Task<Void, Never>? {
            switch lookup {
            case let key? where windows.peek(id) != key: return nil
            default:
                lookups = lookups.mapValues { $0.subtracting(CollectionOfOne(id)) }
                hidden?.forget(id)
                tabs?.forget(id)
                return observations.isEmpty ? nil : windows.removeValue(forKey: id).flatMap { observations[$0]?.task }
            }
        }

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
                    try AccessibilityError.require(held?.windows.peek(id) == lookup && observer.receives(.uiElementDestroyed), .notOpen)
                    held?.observations[lookup]?.observer = observer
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
                let key = held?.windows.peek(id)
                return key.flatMap { key in held?.observations[key]?.handle.element == target ? key : nil }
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
            return found.map { handle in
                state.withLock { held in held?.reserve(handle, for: id, during: lookup) { Task.detached { [self] in await observe(handle, as: id, during: lookup) } } }?.cancel()
                return handle.element
            }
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
        var header = MutableRawSpan(bytesOf: &token)
        header.storeBytes(of: worker.pid, toByteOffset: 0, as: pid_t.self)
        header.storeBytes(of: 0x636F_636F, toByteOffset: 8, as: UInt32.self)
        let (search, started) = (policy.hiddenWindowSearch, worker.currentInstant())
        let end = started.advanced(by: search.duration)
        let deadline = ProcessRequests.deadline.map { min($0, end) } ?? end
        func probe(_ number: UInt64, _ found: [CGWindowID: UInt64]) throws(AccessibilityError) -> HiddenWindows.Answer {
            try AccessibilityError.checkCancellation()
            try AccessibilityError.require(worker.currentInstant() < deadline, .system(.timedOut))
            var bytes = MutableRawSpan(bytesOf: &token)
            bytes.storeBytes(of: number, toByteOffset: 12, as: UInt64.self)
            let data: CFData? = token.span.withUnsafeBufferPointer { bytes in unsafe CFDataCreate(nil, bytes.baseAddress, bytes.count) }
            let element = try data.flatMap { token in unsafe create(token)?.takeRetainedValue() }.required(or: .unanswered)
            do throws(AccessibilityError) {
                let probed = try worker.timed(element, until: deadline)
                let matches = (probed.actualProcess ?? probed.process) == worker.pid
                try AccessibilityError.require(worker.currentInstant() < deadline, .system(.timedOut))
                let window = try matches ? probed.associatedWindow(until: deadline) : nil
                let isNew = window.map { found[$0] == nil } == true
                let role = try isNew ? worker.timed(probed, until: deadline).value(.role)?.text.map(NSAccessibility.Role.init(rawValue:)) : nil
                try AccessibilityError.require(worker.currentInstant() < deadline, .system(.timedOut))
                return window.map { window -> HiddenWindows.Answer in role == .window ? .window(window, AXElementHandle(element)) : .part } ?? .nothing
            } catch where error.cause == .notOpen { return .nothing }
        }
        let cached = state.withLock { held in
            switch held?.hidden {
            case nil: held?.hidden = HiddenWindows(capacity: policy.windowCacheCapacity)
            case .some: break
            }
            return held?.hidden?.lookup(id, at: started)
        }
        let first: UInt64
        switch cached {
        case .known(let number)?:
            switch try probe(number, [:]) {
            case .window(id, let match?): return match
            default:
                first = state.withLock { held in
                    held?.hidden?.forget(id)
                    return held?.hidden?.firstUncached ?? 0
                }
            }
        case .unknown(let number)?: first = number
        case .resting?, nil: return nil
        }
        let walked = HiddenWindows.walk(for: id, from: first, limit: search.limit, asking: probe)
        let retry = worker.currentInstant().advanced(by: search.rest)
        try state.withLock { held throws(AccessibilityError) in
            try held?.requireLookup(lookup, of: id)
            held?.hidden?.record(walked, for: id, retryingAt: retry)
        }
        return try walked.match.get()
    }

    // --- [TABS]

    fileprivate func inspect(_ desired: Set<CGWindowID>) throws(AccessibilityError) -> WindowReads {
        try resolving(desired) { lookup throws(AccessibilityError) in
            let (candidates, listing) = try worker.application.windows().windowCandidates
            var unresolved = listing.first
            let associations = candidates.lazy.compactMap { [self] handle -> (CGWindowID, AXElementHandle)? in
                do throws(AccessibilityError) { return try association(handle.element, worker.pid).map { ($0, handle) } } catch {
                    unresolved = unresolved ?? error
                    return nil
                }
            }
            let windows = OrderedDictionary(associations) { first, _ in first }
            let reads = windows.compactMap { id, handle in
                desired.contains(id)
                    ? (id: id, attributes: handle.element.attributes([.role, .subrole, .document, .title]), bar: Result { () throws(AccessibilityError) in try tabBar(of: handle.element) }) : nil
            }
            try AccessibilityError.checkCancellation()
            let failure =
                unresolved
                ?? reads.firstNonNil { read in
                    read.attributes.fields.firstNonNil { field in AccessibilityError.failure { () throws(AccessibilityError) in _ = try read.attributes.value(field.name) } } ?? read.bar.failure
                }
            let bars = Dictionary(uniqueKeysWithValues: reads.lazy.compactMap { read in read.bar.success.map { (read.id, $0) } })
            let listed = Set(windows.keys)
            let (groups, invalidated) = try state.withLock { held throws(AccessibilityError) in
                let live = try (held?.lookups[lookup]).required(or: .cancelled)
                let invalidated = desired.subtracting(live)
                let visible = invalidated.isEmpty ? bars : bars.filter { live.contains($0.key) }
                var tabs = held?.tabs.take() ?? TabGroups<AXElementHandle>(capacity: policy.windowCacheCapacity)
                defer { held?.tabs = tabs }
                return (tabs.settle(visible, of: listed.subtracting(invalidated)), invalidated)
            }
            return WindowReads(
                attributes: Dictionary(uniqueKeysWithValues: reads.lazy.map { ($0.id, $0.attributes) }), shown: groups, separate: Set(bars.lazy.compactMap { $0.value == .absent ? $0.key : nil }),
                invalidated: invalidated, failure: failure.map(WindowServerError.init))
        }
    }

    private func tabBar(of window: AXUIElement) throws(AccessibilityError) -> TabGroups<AXElementHandle>.Bar {
        let initial: TabGroups<AXElementHandle>.Bar? = .absent
        let bar = try window.elements(.children).folded(from: initial) { found, child throws(AccessibilityError) in
            let role = try worker.timed(child).value(.role)?.text.map(NSAccessibility.Role.init(rawValue:))
            return switch (found, role) {
            case (.shown?, _): found
            case (_, nil): nil
            case (_, .tabGroup?): .shown(AXElementHandle(child))
            default: found
            }
        }
        return try bar.required(or: .missing)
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
        let owners = Dictionary(grouping: windows.lazy.map { (pid: $0.ownerPID, id: $0.id) }, by: \.pid)
        let batches: [(pid_t, [CGWindowID: WindowIdentity], WindowServerError?)] = await owners.concurrentMap { [self] entry in
            let (pid, owned) = (entry.key, entry.value)
            let (identities, failure) = await identities(in: Set(owned.lazy.map(\.id)), owner: pid, retaining: prior[pid] ?? [])
            return (pid, identities, failure)
        }
        let identities = Dictionary(batches.lazy.flatMap { batch in batch.1.lazy.map { ($0.key, $0.value) } }) { first, _ in first }
        return (identities, Dictionary(uniqueKeysWithValues: batches.lazy.compactMap { pid, _, failure in failure.map { failure in (pid, failure) } }))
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
        let identities = live.lazy.map { id -> (CGWindowID, WindowIdentity) in
            let attributes = reads.attributes[id]
            let held = prior[id]
            func field<Value>(_ name: NSAccessibility.Attribute, _ previous: Value?, _ decode: (AttributeValue<AXElementHandle>) -> Value?) -> Value? {
                switch attributes?[name]?.observation {
                case .value(let value): decode(value)
                case nil, .unanswered, .refused(.cannotComplete): previous
                default: nil
                }
            }
            let title = field(.title, held?.title) { $0.text }
            let role = field(.role, held?.role) { $0.text.map(NSAccessibility.Role.init(rawValue:)) }
            let subrole = field(.subrole, held?.subrole) { $0.text.map(NSAccessibility.Subrole.init(rawValue:)) }
            let document = field(.document, held?.documentURL) { value in value.documentURL.flatMap { url in url.scheme == nil ? nil : url } }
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
        let (linked, number) = try await WindowServerError.catching { () async throws(any Error) -> (Element?, CGWindowID?) in
            _ = try element.handle(in: accessibility)
            let (direct, link, deadline) = try await element.access(priority: priority, timeout: timeout, startingAt: start) {
                raw throws(AccessibilityError) -> (CGWindowID?, AXElementHandle?, ContinuousClock.Instant?) in
                let direct = try raw.associatedWindow()
                return (direct, try direct == nil ? raw.element(.window).map(AXElementHandle.init) : nil, ProcessRequests.deadline)
            }
            switch link {
            case nil: return (nil, direct)
            case let link?:
                let linked = try accessibility.element(link.element)
                let limit = deadline.map { start.duration(to: $0) } ?? .zero
                return (linked, try await linked.access(priority: priority, timeout: limit, startingAt: start) { raw throws(AccessibilityError) in try raw.associatedWindow() })
            }
        }
        let source = linked ?? element
        var record: WindowRecord? =
            switch (number, source.process, source.owner) {
            case (let id?, let process?, nil): try window(id: id, reading: fields).flatMap { $0.ownerPID == process.pid ? $0 : nil }
            case (let id?, let receiver?, let owner?): try windows(.all, reading: fields.union(.title)).projected(id, receiver: receiver.pid, owner: owner.pid)
            default: nil
            }
        try WindowServerError.catching {
            try element.receiver()
            try linked?.receiver()
        }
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
            var matching = lazy.filter { $0.id != id && ($0.ownerPID == receiver || $0.ownerPID == owner) && $0.bounds == drawing.bounds && $0.title == drawing.title }.makeIterator()
            let candidate = matching.next()
            return candidate?.ownerPID == owner && matching.next() == nil ? candidate : nil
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
