public import AccessibilityControl
internal import Algorithms
public import AppKit
@unsafe @preconcurrency internal import ApplicationServices.HIServices
internal import AsyncAlgorithms
internal import CasePathsCore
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

private struct WindowReads: Sendable {
    var attributes: [CGWindowID: AXUIElement.Attributes] = [:]
    var shown: [Set<CGWindowID>] = []
    var separate: Set<CGWindowID> = []
    var invalidated: Set<CGWindowID> = []
    var failure: WindowServerError?
}

struct TabGroups<Element: Hashable & Sendable>: Sendable {
    enum Bar: Equatable, Sendable {
        case absent
        case shown(Element)

        fileprivate var group: Element? {
            switch self {
            case .absent: nil
            case .shown(let group): group
            }
        }
    }

    private var bars: (listed: Set<CGWindowID>, read: [CGWindowID: Bar]) = ([], [:])
    private var members: BoundedCache<Element, Set<CGWindowID>>

    init(capacity: Int) { members = BoundedCache(capacity: capacity) }

    func bars(of listed: Set<CGWindowID>) -> [CGWindowID: Bar] { bars.listed == listed ? bars.read : [:] }

    mutating func settle(_ read: [CGWindowID: Bar], of listed: Set<CGWindowID>) -> [Set<CGWindowID>] {
        let previous = bars(of: listed)
        let changed = Set(read.filter { previous[$0.key] != $0.value }.keys)
        bars = (listed, read)
        let showing = Dictionary(grouping: read.compactMap { id, bar in bar.group.map { (group: $0, id: id) } }, by: \.group).mapValues { Set($0.map(\.id)) }
        let left = members.removeAll { group, held in showing[group] != nil || !held.isDisjoint(with: changed) }.map { group, held in (group, held.subtracting(read.keys)) }
        let settled = Dictionary(uniqueKeysWithValues: left).merging(showing) { held, shown in held.union(shown) }.filter { _, held in !held.isEmpty }
        settled.forEach { group, held in members.insert(held, forKey: group) }
        return showing.keys.compactMap { group in settled[group] }
    }

    mutating func forget(_ id: CGWindowID) {
        bars.read[id] = nil
        bars.listed.remove(id)
        let affected = members.removeAll { _, held in held.contains(id) }
        affected.map { group, held in (group, held.subtracting(CollectionOfOne(id))) }.filter { !$0.1.isEmpty }.forEach { group, remaining in members[group] = remaining }
    }

    static func keys(of shown: [Set<CGWindowID>], apart separate: Set<CGWindowID>, in desired: Set<CGWindowID>, retaining prior: [CGWindowID: String]) -> [CGWindowID: String] {
        let prior = prior.filter { desired.contains($0.key) }
        let shown = shown.map { group in group.intersection(desired) }.filter { group in !group.isEmpty }
        let placed: Set<CGWindowID> = shown.reduce(separate) { known, group in known.union(group) }
        let remembered: [(holders: [Set<CGWindowID>], free: Set<CGWindowID>)] = [String: [(key: CGWindowID, value: String)]](grouping: prior, by: \.value).values.map { entries in
            let members = Set(entries.map(\.key))
            return (shown.filter { group in !group.isDisjoint(with: members) }, members.subtracting(placed))
        }
        let joined = shown.map { group in remembered.filter { $0.holders == [group] }.map(\.free).reduce(group) { members, free in members.union(free) } }
        let hidden = remembered.filter { entry in entry.holders.count != 1 && !entry.free.isEmpty }.map(\.free)
        let ordered: [[CGWindowID]] = (joined + hidden).map { members in members.sorted() }.sorted { (lhs: [CGWindowID], rhs: [CGWindowID]) -> Bool in
            lhs.count > rhs.count || (lhs.count == rhs.count && lhs.lexicographicallyPrecedes(rhs))
        }
        let reserved = Set(prior.values)
        return ordered.reduce((used: Set<String>(), keys: [CGWindowID: String]())) { settled, members in
            let claims = members.compactMap { prior[$0] }.filter { !settled.used.contains($0) }
            let counts = Dictionary(grouping: claims, by: \.self).mapValues(\.count)
            let winner = counts.min { lhs, rhs in (rhs.value, lhs.key) < (lhs.value, rhs.key) }?.key
            let fresh = members.map { String($0) }.joined(separator: "-")
            let key = winner ?? sequence(first: fresh) { $0 + "'" }.first { !reserved.contains($0) && !settled.used.contains($0) } ?? fresh
            return (settled.used.union([key]), settled.keys.merging(members.map { ($0, key) }) { _, assigned in assigned })
        }.keys
    }
}

final class ProcessWindows: Sendable {
    private struct Entry: Sendable {
        let handle: AXElementHandle
        let lookup: UUID
        var observer: AXObserverSession?
    }

    private struct State {
        var windows: BoundedCache<CGWindowID, Entry>
        var observations: [UUID: Task<Void, Never>] = [:]
        var tabs: TabGroups<AXElementHandle>
        var hidden: HiddenWindows
        var lookups: [UUID: Set<CGWindowID>] = [:]

        init(capacity: Int) { (windows, tabs, hidden) = (BoundedCache(capacity: capacity), TabGroups(capacity: capacity), HiddenWindows(capacity: capacity)) }

        mutating func reserve(_ entry: Entry, for id: CGWindowID, observing: () -> Task<Void, Never>) -> [Task<Void, Never>] {
            let isNew = windows.peek(id)?.handle != entry.handle
            observations[entry.lookup] = isNew ? observing() : observations[entry.lookup]
            let displaced = isNew ? windows.insert(entry, forKey: id).displaced : []
            return displaced.compactMap { observations[$0.value.lookup] }
        }

        mutating func publish(_ observer: AXObserverSession, for id: CGWindowID, during lookup: UUID) throws(AccessibilityError) {
            var entry = try windows.peek(id).required(or: .notOpen)
            try AccessibilityError.require(entry.lookup == lookup && observer.receives(.uiElementDestroyed), .notOpen)
            entry.observer = observer
            windows[id] = entry
        }

        mutating func invalidate(_ id: CGWindowID) -> Task<Void, Never>? {
            lookups = lookups.mapValues { $0.subtracting([id]) }
            hidden.forget(id)
            tabs.forget(id)
            return windows.removeValue(forKey: id).flatMap { observations[$0.lookup] }
        }

        mutating func invalidate(_ id: CGWindowID, heldBy lookup: UUID) -> Task<Void, Never>? { windows.peek(id)?.lookup == lookup ? invalidate(id) : nil }

        func requireLookup(_ lookup: UUID, of id: CGWindowID) throws(AccessibilityError) {
            try AccessibilityError.require(lookups[lookup].required(or: .cancelled).contains(id), .notOpen)
        }
    }

    let retired = Deferred<Void, Never>()
    private let process: ProcessInstance
    private let worker: ProcessRequests
    private let policy: ServerConnection.WindowPolicy
    private let state: Mutex<State?>

    init(process: ProcessInstance, worker: ProcessRequests, policy: ServerConnection.WindowPolicy) {
        (self.process, self.worker, self.policy) = (process, worker, policy)
        state = Mutex(State(capacity: policy.windowCacheCapacity))
    }

    // --- [OBSERVATION]

    func invalidate(_ id: CGWindowID) { state.withLock { $0?.invalidate(id) }?.cancel() }

    func retire() {
        let observations = Array((state.withLock { $0.take() }?.observations ?? [:]).values)
        observations.forEach { $0.cancel() }
        Task.detached { [retired] in
            await observations.async.forEach { await $0.value }
            retired.resolve()
        }
    }

    private func associate(_ handle: AXElementHandle, with id: CGWindowID, during lookup: UUID) -> AXUIElement {
        let displaced = state.withLock { held in
            held?.reserve(Entry(handle: handle, lookup: lookup), for: id) { Task.detached { [self] in await observe(handle, as: id, during: lookup) } }
        }
        displaced?.forEach { $0.cancel() }
        return handle.element
    }

    private func observe(_ handle: AXElementHandle, as id: CGWindowID, during lookup: UUID) async {
        let started = worker.currentInstant()
        let drop: @Sendable () -> Void = { [weak self] in self?.state.withLock { $0?.invalidate(id, heldBy: lookup) }?.cancel() }
        let observer = try? await worker.observe(on: handle.element, startingAt: started, ending: { _ in drop() }, handler: { _ in drop() })
        do throws(any Error) {
            let observer = try observer.required(or: .notOpen)
            let reply = await observer.changeNotifications(adding: [.uiElementDestroyed], startingAt: started)[.uiElementDestroyed]
            try AccessibilityError.require(try reply.required(or: .missing).get().isRegistrationAccepted, .unsupported)
            let window = try await worker.access(handle.element) { [process] raw throws(AccessibilityError) -> CGWindowID? in
                try AccessibilityError.require(observer.receives(.uiElementDestroyed), .notOpen)
                return try raw.associatedWindow(for: process.pid)
            }
            try AccessibilityError.require(window == id, .notOpen)
            try state.withLock { held throws(AccessibilityError) in try held?.publish(observer, for: id, during: lookup) }
            try await Task.waitForCancellation()
        } catch { drop() }
        await withTaskCancellationShield {
            observer?.invalidate()
            await observer?.retirement()
        }
        worker.forget([handle.element])
        state.withLock { $0?.observations[lookup] = nil }
    }

    // --- [WINDOW_REFERENCES]

    private func resolving<Value>(_ ids: Set<CGWindowID>, _ operation: (UUID) throws(AccessibilityError) -> Value) throws(AccessibilityError) -> Value {
        let lookup = UUID()
        try state.withLock { held throws(AccessibilityError) in
            try AccessibilityError.require(held != nil, .cancelled)
            held?.lookups[lookup] = ids
        }
        defer { state.withLock { $0?.lookups[lookup] = nil } }
        return try operation(lookup)
    }

    private func isCurrent(_ entry: Entry, for id: CGWindowID) throws(AccessibilityError) -> Bool {
        do throws(AccessibilityError) {
            try AccessibilityError.require(entry.observer?.receives(.uiElementDestroyed) == true, .notOpen)
            let window = try entry.handle.element.associatedWindow(for: process.pid)
            return window == id && entry.observer?.receives(.uiElementDestroyed) == true
        } catch where error.cause == .notOpen { return false }
    }

    private func element(_ id: CGWindowID, during lookup: UUID) throws(AccessibilityError) -> AXUIElement? {
        let cached = state.withLock { $0?.windows[id] }
        let current = try cached.flatMap { entry throws(AccessibilityError) in try isCurrent(entry, for: id) ? entry.handle.element : nil }
        switch current {
        case let element?: return element
        case nil:
            let stale = cached.flatMap { entry in entry.observer.map { _ in entry.lookup } }
            state.withLock { held in stale.flatMap { held?.invalidate(id, heldBy: $0) } }?.cancel()
            let (candidates, failures) = try worker.application.windows().windowCandidates
            var unresolved = failures.first
            let listed = candidates.firstNonNil { handle -> Result<AXElementHandle, AccessibilityError>? in
                do throws(AccessibilityError) { return try handle.element.associatedWindow(for: process.pid) == id ? .success(handle) : nil } catch {
                    unresolved = unresolved ?? error
                    return error.endsSearch ? .failure(error) : nil
                }
            }
            let found =
                switch listed {
                case let result?: try result.get()
                case nil: try hidden(id, during: lookup)
                }
            let failure: AccessibilityError? = found == nil ? unresolved : nil
            try failure?.raise()
            return found.map { handle in associate(handle, with: id, during: lookup) }
        }
    }

    func read<Value>(_ id: CGWindowID, _ operation: (AXUIElement) throws(AccessibilityError) -> Value) throws(AccessibilityError) -> Value? {
        try resolving([id]) { lookup throws(AccessibilityError) in
            let target = try element(id, during: lookup)
            try state.withLock { held throws(AccessibilityError) in try held.required(or: .cancelled).requireLookup(lookup, of: id) }
            do throws(AccessibilityError) { return try target.map(operation) } catch where error.cause == .notOpen {
                state.withLock { held in held?.windows.peek(id).flatMap { $0.handle.element == target ? held?.invalidate(id) : nil } }?.cancel()
                throw error
            }
        }
    }

    // --- [HIDDEN_WINDOWS]

    private func hidden(_ id: CGWindowID, during lookup: UUID) throws(AccessibilityError) -> AXElementHandle? {
        let create = try unsafe _AXUIElementCreateWithRemoteToken.required(or: .absent)
        let creator: [UInt8] = [process.pid, 0, 0x636F_636F].flatMap { field in unsafe withUnsafeBytes(of: field, Array.init) }
        let (search, started) = (policy.hiddenWindowSearch, worker.currentInstant())
        let deadline = started.advanced(by: search.duration)
        func probe(_ number: UInt64, _ found: [CGWindowID: UInt64]) throws(AccessibilityError) -> HiddenWindows.Answer {
            try AccessibilityError.checkCancellation()
            let token = unsafe Data(creator + withUnsafeBytes(of: number, Array.init))
            let created = unsafe create(token as CFData)?.takeRetainedValue()
            let element = try created.required(or: .unanswered)
            do throws(AccessibilityError) {
                let probed = try worker.timed(element, until: deadline)
                let window = try (probed.actualProcess ?? probed.process) == process.pid ? probed.associatedWindow() : nil
                let isNew = window.map { found[$0] == nil } == true
                let role = try isNew ? probed.value(.role)?.text : nil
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
            let associations = candidates.map { handle in (handle: handle, window: Result { () throws(AccessibilityError) in try handle.element.associatedWindow(for: process.pid) }) }
            let windows = OrderedDictionary(associations.compactMap { entry in entry.window[case: \.success].flatMap(\.self).map { ($0, entry.handle) } }) { first, _ in first }
            let reads = windows.filter { desired.contains($0.key) }.map { id, handle in
                (id: id, attributes: handle.element.attributes([.role, .subrole, .document, .title]), bar: Result { () throws(AccessibilityError) in try tabBar(of: handle.element) })
            }
            try AccessibilityError.checkCancellation()
            let unread = reads.flatMap { read in
                read.attributes.fields.map { field in AccessibilityError.failure { () throws(AccessibilityError) in _ = try read.attributes.value(field.name) } } + [read.bar[case: \.failure]]
            }
            let failure = (listing + associations.map { $0.window[case: \.failure] } + unread).firstNonNil(\.self)
            let bars = Dictionary(uniqueKeysWithValues: reads.compactMap { read in read.bar[case: \.success].map { (read.id, $0) } })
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

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [IDENTITY_LOOKUP]

extension ServerConnection {
    public func identities(
        of windows: IdentifiedArrayOf<WindowRecord>, retaining previous: [CGWindowID: WindowIdentity] = [:]
    ) async -> (identities: [CGWindowID: WindowIdentity], failures: [pid_t: WindowServerError]) {
        let retained = previous.filter { id, known in windows[id: id].map { $0.ownerPID == known.ownerPID } ?? true }
        let prior = Dictionary(grouping: retained, by: \.value.ownerPID).mapValues { records in Dictionary(uniqueKeysWithValues: records.map { ($0.key, $0.value) }) }
        let batches: [(pid_t, [CGWindowID: WindowIdentity], WindowServerError?)] = await Dictionary(grouping: windows, by: \.ownerPID).concurrentMap { [self] entry in
            let (pid, owned) = (entry.key, entry.value)
            let (identities, failure) = await identities(in: Set(owned.map(\.id)), owner: pid, retaining: prior[pid] ?? [:])
            return (pid, identities, failure)
        }
        return (Dictionary(batches.flatMap { $0.1 }) { first, _ in first }, Dictionary(uniqueKeysWithValues: batches.compactMap { pid, _, failure in failure.map { failure in (pid, failure) } }))
    }

    private func identities(
        in observed: Set<CGWindowID>, owner pid: pid_t, retaining previous: [CGWindowID: WindowIdentity]
    ) async -> (identities: [CGWindowID: WindowIdentity], failure: WindowServerError?) {
        let owner = Result { () throws(WindowServerError) in try transport.processInstance(pid) }
        let process = owner[case: \.success]
        let prior = previous.filter { process != nil && $0.value.process == process }
        let desired = observed.union(prior.keys)
        let outcome = await Result { () async throws(WindowServerError) -> WindowReads? in
            let worker = try WindowServerError.catching { try accessibility.worker(for: owner.get()) }
            return try await WindowServerError.catching {
                try await worker.perform { [windowAccess] () throws(AccessibilityError) in try windowAccess.processes?.windows(through: worker).inspect(desired) }
            }
        }
        let reads = outcome[case: \.success].flatMap(\.self) ?? WindowReads(failure: outcome[case: \.failure])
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
}

// --- [ACCESSIBILITY_REFERENCES]

extension ServerConnection {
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

// --- [DRAWING_WINDOWS]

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

extension AccessibilityError {
    fileprivate var endsSearch: Bool {
        switch cause {
        case .cancelled, .system(.timedOut), .circuitOpen, .unanswered, .unresponsive: true
        default: false
        }
    }
}

extension AXUIElement {
    func associatedWindow(for receiver: pid_t? = nil) throws(AccessibilityError) -> CGWindowID? {
        try AccessibilityError.require(receiver == nil || receiver == (actualProcess ?? process), .incomplete(.unavailable))
        do throws(AccessibilityError) { return try drawingWindow() } catch where error.isAbsent && error.cause != .accessibility(AccessibilityStatus(.notImplemented)) { return nil }
    }

    package func drawingWindow(using rows: IdentifiedArrayOf<WindowRecord>) throws(AccessibilityError) -> CGWindowID? {
        try associatedWindow().flatMap { id in process.flatMap { owner in rows.projected(id, receiver: actualProcess ?? owner, owner: owner)?.id } }
    }
}
