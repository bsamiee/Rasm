public import AccessibilityControl
internal import Algorithms
public import AppKit
@unsafe @preconcurrency internal import ApplicationServices.HIServices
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
    }

    private var bars: (listed: Set<CGWindowID>, read: [CGWindowID: Bar]) = ([], [:])
    private var members: BoundedCache<Element, Set<CGWindowID>>

    init(capacity: Int) { members = BoundedCache(capacity: capacity) }

    func bars(of listed: Set<CGWindowID>) -> [CGWindowID: Bar] {
        switch bars.listed {
        case listed: bars.read
        default: [:]
        }
    }

    mutating func settle(_ read: [CGWindowID: Bar], of listed: Set<CGWindowID>) -> [Set<CGWindowID>] {
        let previous = bars(of: listed)
        let changed = Set(read.filter { previous[$0.key] != $0.value }.keys)
        bars = (listed, read)
        let shown = read.compactMap { id, bar -> (Element, CGWindowID)? in
            switch bar {
            case .shown(let group): (group, id)
            case .absent: nil
            }
        }
        let showing = Dictionary(grouping: shown, by: \.0).mapValues { Set($0.map(\.1)) }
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
    private struct Entry {
        let element: AXUIElement
        let observation: AXObserverSession
        let lookup: UUID

        func retire(through worker: ProcessRequests) {
            observation.invalidate()
            worker.forget([element])
        }
    }

    private struct State {
        var windows: BoundedCache<CGWindowID, Entry>
        var ids: [AXUIElement: CGWindowID] = [:]
        var tabs: TabGroups<AXElementHandle>
        var hidden: HiddenWindows
        var lookups: [UUID: Set<CGWindowID>] = [:]

        init(capacity: Int) { (windows, tabs, hidden) = (BoundedCache(capacity: capacity), TabGroups(capacity: capacity), HiddenWindows(capacity: capacity)) }

        mutating func associate(_ entry: Entry, with id: CGWindowID) -> [Entry] {
            let replaced = Set([ids[entry.element], windows.peek(id).map { _ in id }].compactMap(\.self)).compactMap { remove($0) }
            ids[entry.element] = id
            let evicted = windows.insert(entry, forKey: id).map { pair in
                ids[pair.value.element] = nil
                return pair.value
            }
            return replaced + evicted
        }

        mutating func remove(_ id: CGWindowID) -> Entry? {
            windows.removeValue(forKey: id).map { entry in
                ids[entry.element] = nil
                return entry
            }
        }

        mutating func invalidate(_ id: CGWindowID) -> Entry? {
            lookups.filter { $0.value.contains(id) }.keys.forEach { lookups[$0]?.remove(id) }
            hidden.forget(id)
            tabs.forget(id)
            return remove(id)
        }
    }

    private let process: ProcessInstance
    private let worker: ProcessRequests
    private let policy: ServerConnection.WindowPolicy
    private let state: Mutex<State?>

    init(process: ProcessInstance, worker: ProcessRequests, policy: ServerConnection.WindowPolicy) {
        (self.process, self.worker, self.policy) = (process, worker, policy)
        state = Mutex(State(capacity: policy.windowCacheCapacity))
    }

    deinit { invalidate() }

    // --- [INVALIDATION]

    func invalidate(throwing reason: AccessibilityError = .cancelled) {
        let retired = state.withLock { $0.take() }
        retired?.ids.keys.forEach { worker.forget([$0]) }
        retired?.windows.keys.forEach { retired?.windows.peek($0)?.observation.invalidate(throwing: reason) }
    }

    func invalidate(_ id: CGWindowID) { state.withLock { $0?.invalidate(id) }?.retire(through: worker) }

    private func destroyed(_ id: CGWindowID, element: AXUIElement, during lookup: UUID) {
        state.withLock { held -> Entry? in
            switch (held?.windows.peek(id), held?.lookups[lookup]?.contains(id)) {
            case (let current?, true?) where current.element != element:
                held?.lookups[lookup]?.remove(id)
                return nil
            case (let current?, _) where current.lookup == lookup: return held?.invalidate(id)
            case (_, true?): return held?.invalidate(id)
            default: return nil
            }
        }?.retire(through: worker)
    }

    // --- [WINDOW_REFERENCES]

    private func resolving<Value>(_ ids: Set<CGWindowID>, _ operation: (UUID) throws(AccessibilityError) -> Value) throws(AccessibilityError) -> Value {
        let lookup = UUID()
        try state.withLock { held throws(AccessibilityError) in
            switch held {
            case .some: held?.lookups[lookup] = ids
            case nil: throw .cancelled
            }
        }
        defer { state.withLock { $0?.lookups[lookup] = nil } }
        return try operation(lookup)
    }

    private func associate(_ element: AXUIElement, with id: CGWindowID, during lookup: UUID) {
        switch (policy.windowCacheCapacity, state.withLock({ $0?.ids[element] })) {
        case (...0, _), (_, id?): return
        default: break
        }
        let watcher = try? AXObserverSession(process: process) { [weak self] notice in self?.destroyed(id, element: notice.target.element, during: lookup) }
        switch watcher {
        case let watcher? where watcher.addNotification(.uiElementDestroyed, for: element).isRegistrationAccepted:
            let removed = state.withLock { held -> [Entry] in
                switch held?.lookups[lookup]?.contains(id) {
                case true? where held?.ids[element] != id: held?.associate(Entry(element: element, observation: watcher, lookup: lookup), with: id) ?? []
                default: []
                }
            }
            removed.forEach { $0.retire(through: worker) }
        default: ()
        }
    }

    private func listed() throws(AccessibilityError) -> [AXUIElement] { try worker.application.windows().filter { ($0.actualProcess ?? $0.process) == process.pid } }

    private func element(_ id: CGWindowID, during lookup: UUID) throws(AccessibilityError) -> AXUIElement? {
        switch state.withLock({ $0?.windows[id] }) {
        case let cached?:
            do throws(AccessibilityError) {
                switch try cached.element.associatedWindow(for: process.pid) {
                case id?: return cached.element
                default: break
                }
            } catch where error.cause == .notOpen {}
            state.withLock { held -> Entry? in
                switch held?.windows.peek(id)?.lookup {
                case cached.lookup?: held?.remove(id)
                default: nil
                }
            }?.retire(through: worker)
        case nil: break
        }
        let candidate = try listed().lazy.map { window in Result { () throws(AccessibilityError) in (window, try window.associatedWindow()) } }.first { reply in
            switch reply {
            case .success((_, let window)): window == id
            case .failure(let error): error.cause != .notOpen
            }
        }
        let found: AXUIElement? =
            switch candidate {
            case let result?: try result.get().0
            case nil: try hidden(id, during: lookup)
            }
        return found.map { element in
            associate(element, with: id, during: lookup)
            return element
        }
    }

    func read<Value>(_ id: CGWindowID, _ operation: (AXUIElement) throws(AccessibilityError) -> Value) throws(AccessibilityError) -> Value? {
        try resolving([id]) { lookup throws(AccessibilityError) in
            let target = try element(id, during: lookup)
            try state.withLock { held throws(AccessibilityError) in
                switch held?.lookups[lookup]?.contains(id) {
                case true?: ()
                case false?: throw .notOpen
                case nil: throw .cancelled
                }
            }
            return try target.map { element throws(AccessibilityError) in
                do throws(AccessibilityError) { return try operation(element) } catch where error.cause == .notOpen {
                    destroyed(id, element: element, during: lookup)
                    throw error
                }
            }
        }
    }

    // --- [HIDDEN_WINDOWS]

    private func hidden(_ id: CGWindowID, during lookup: UUID) throws(AccessibilityError) -> AXUIElement? {
        let (search, started) = (policy.hiddenWindowSearch, worker.currentInstant())
        let deadline = started.advanced(by: search.duration)
        func allowance() throws(AccessibilityError) -> Duration {
            let remaining = worker.currentInstant().duration(to: deadline)
            switch remaining {
            case ...Duration.zero: throw .unanswered
            default: return remaining
            }
        }
        func probe(_ number: UInt64, _ found: [CGWindowID: UInt64]) throws(AccessibilityError) -> HiddenWindows.Answer {
            try AccessibilityError.checkCancellation()
            _ = try allowance()
            switch remote(number) {
            case let element? where (element.actualProcess ?? element.process) == process.pid:
                switch try worker.timed(element, timeout: allowance()).drawingWindow {
                case (.cannotComplete, _): throw .unanswered
                case (.success, let id?) where found[id] == nil:
                    do throws(AccessibilityError) {
                        let role = try worker.timed(element, timeout: allowance()).value(.role)?.text
                        switch role {
                        case NSAccessibility.Role.window.rawValue?: return .window(id, AXElementHandle(element))
                        default: return .part
                        }
                    } catch where error.cause == .notOpen { return .nothing }
                case (_, .some): return .part
                case (_, nil): return .nothing
                }
            case .some: return .nothing
            case nil: return .silence
            }
        }
        let first: UInt64
        switch state.withLock({ $0?.hidden.lookup(id, at: started) }) {
        case .known(let number)?:
            switch try probe(number, [:]) {
            case .window(id, let match): return match?.element
            case .silence: throw .unanswered
            default:
                first = try state.withLock { held throws(AccessibilityError) in
                    switch held?.lookups[lookup]?.contains(id) {
                    case true?:
                        held?.hidden.forget(id)
                        return held?.hidden.firstUncached ?? 0
                    case false?: throw .notOpen
                    case nil: throw .cancelled
                    }
                }
            }
        case .unknown(let start)?: first = start
        case .resting?, nil: return nil
        }
        let walked = HiddenWindows.walk(for: id, from: first, limit: search.limit, asking: probe)
        let retry = worker.currentInstant().advanced(by: search.rest)
        state.withLock { held in
            switch held?.lookups[lookup]?.contains(id) {
            case true?: held?.hidden.record(walked, for: id, retryingAt: retry)
            default: ()
            }
        }
        return try walked.match.get()?.element
    }

    private func remote(_ number: UInt64) -> AXUIElement? {
        let fields: [UInt8] = [process.pid, 0, 0x636F_636F].flatMap { field in unsafe withUnsafeBytes(of: field, Array.init) }
        let identifier: [UInt8] = unsafe withUnsafeBytes(of: number, Array.init)
        return unsafe _AXUIElementCreateWithRemoteToken?(Data(fields + identifier) as CFData)?.takeRetainedValue()
    }

    fileprivate func inspect(_ desired: Set<CGWindowID>) throws(AccessibilityError) -> WindowReads {
        try resolving(desired) { lookup throws(AccessibilityError) in try inspect(desired, during: lookup) }
    }

    private func inspect(_ desired: Set<CGWindowID>, during lookup: UUID) throws(AccessibilityError) -> WindowReads {
        let associations = try listed().map { window in Result { () throws(AccessibilityError) in try window.associatedWindow().map { ($0, AXElementHandle(window)) } } }
        let linked = associations.compactMap { association -> (CGWindowID, AXElementHandle)? in
            switch association {
            case .success(let window): window
            case .failure: nil
            }
        }
        let windows = OrderedDictionary(linked) { first, _ in first }
        let targets = windows.filter { desired.contains($0.key) }
        let reads = targets.map { id, handle in
            let attributes = handle.element.attributes([.role, .subrole, .document, .title])
            let failure = attributes.ordered.firstNonNil { pair in Result { () throws(AccessibilityError) in try attributes.value(pair.name) }[case: \.failure] }
            let bar = Result { () throws(AccessibilityError) in try tabBar(of: handle.element) }
            return (id: id, attributes: attributes, failure: failure ?? bar[case: \.failure], bar: bar[case: \.success])
        }
        try AccessibilityError.checkCancellation()
        let failure =
            associations.firstNonNil { association -> AccessibilityError? in
                switch association {
                case .failure(let error): error
                case .success: nil
                }
            } ?? reads.lazy.compactMap(\.failure).first
        let bars = Dictionary(uniqueKeysWithValues: reads.compactMap { read in read.bar.map { (read.id, $0) } })
        let (groups, invalidated) = try state.withLock { held throws(AccessibilityError) in
            switch held?.lookups[lookup] {
            case let active?:
                let invalidated = desired.subtracting(active)
                let visible = bars.filter { active.contains($0.key) }
                return (held?.tabs.settle(visible, of: Set(windows.keys).subtracting(invalidated)) ?? [], invalidated)
            case nil: throw .cancelled
            }
        }
        return WindowReads(
            attributes: Dictionary(uniqueKeysWithValues: reads.map { ($0.id, $0.attributes) }), shown: groups, separate: Set(bars.filter { $0.value == .absent }.keys), invalidated: invalidated,
            failure: failure.map(WindowServerError.init))
    }

    private func tabBar(of window: AXUIElement) throws(AccessibilityError) -> TabGroups<AXElementHandle>.Bar {
        let children = try worker.visit(window.elements(.children)) { child throws(AccessibilityError) in (AXElementHandle(child), try child.value(.role)?.text) }
        return switch children.first(where: { $0.1 == NSAccessibility.Role.tabGroup.rawValue }) {
        case let child?: .shown(child.0)
        case nil where children.allSatisfy({ $0.1 != nil }): .absent
        case nil: throw .missing
        }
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
        let owner = Result { () throws(Errno) in try ProcessInstance(of: pid) }
        let prior = previous.filter { _, window in window.process.map { owner == .success($0) } == true }
        let desired: Set<CGWindowID> = observed.union(prior.keys)
        let outcome: Result<WindowReads, WindowServerError> = await Result { () async throws(WindowServerError) in
            try await WindowServerError.catching {
                let worker = try accessibility.worker(for: owner.get())
                return try await worker.perform { () throws(AccessibilityError) in try self.windowAccess.processes?.windows(through: worker).inspect(desired) ?? WindowReads() }
            }
        }
        let (reads, failure) =
            switch outcome {
            case .success(let reads): (reads, reads.failure)
            case .failure(let error): (WindowReads(), Optional(error))
            }
        let live = desired.subtracting(reads.invalidated)
        let tabs = TabGroups<AXElementHandle>.keys(of: reads.shown, apart: reads.separate, in: live, retaining: prior.compactMapValues(\.tabGroupID))
        let process: ProcessInstance? =
            switch owner {
            case .success(let process): process
            case .failure: nil
            }
        let identities: [(CGWindowID, WindowIdentity)] = live.map { (id: CGWindowID) -> (CGWindowID, WindowIdentity) in
            let attributes = reads.attributes[id]
            func field<Value>(_ name: NSAccessibility.Attribute, _ fallback: Value?, _ decode: (AttributeValue<AXElementHandle>) -> Value?) -> Value? {
                switch attributes?.observations[name] {
                case .value(let value): decode(value)
                case nil, .unanswered, .refused(.cannotComplete): fallback
                default: nil
                }
            }
            let title = field(.title, prior[id]?.title, \.text)
            let role = field(.role, prior[id]?.role) { $0.text.map(NSAccessibility.Role.init(rawValue:)) }
            let subrole = field(.subrole, prior[id]?.subrole) { $0.text.map(NSAccessibility.Subrole.init(rawValue:)) }
            let document = field(.document, prior[id]?.documentURL) { value in
                switch value {
                case .url(let url): url
                default:
                    value.text.flatMap { text in
                        switch (text.hasPrefix("/"), URL(string: text)) {
                        case (true, _): URL(filePath: text)
                        case (false, let url?) where url.scheme != nil: url
                        default: nil
                        }
                    }
                }
            }
            return (id, WindowIdentity(ownerPID: pid, process: process, title: title, role: role, subrole: subrole, tabGroupID: tabs[id], documentURL: document))
        }
        return (Dictionary(uniqueKeysWithValues: identities), failure)
    }
}

// --- [ACCESSIBILITY_REFERENCES]

extension ServerConnection {
    public func window(for element: Element, reading fields: WindowRecord.Fields = .standard) async throws(WindowServerError) -> WindowRecord? {
        try await projectedWindow(for: element, reading: fields, priority: .medium)
    }

    func projectedWindow(for element: Element, reading fields: WindowRecord.Fields, priority: AccessibilityClient.Priority, timeout: Duration? = nil) async throws(WindowServerError) -> WindowRecord? {
        let started = ContinuousClock.now
        func allowance() throws(AccessibilityError) -> Duration? {
            switch timeout {
            case nil, .zero?: return timeout
            case let budget?:
                let remaining = budget - started.duration(to: .now)
                switch remaining {
                case ...Duration.zero: throw .unanswered
                default: return remaining
                }
            }
        }
        let (source, number) = try await WindowServerError.catching {
            let direct = try await element.access(priority: priority, timeout: allowance()) { raw throws(AccessibilityError) in try raw.associatedWindow() }
            switch direct {
            case .some: return (element, direct)
            case nil:
                do throws(AccessibilityError) {
                    let linked = try await element.window(priority: priority, timeout: allowance())
                    let number = try await linked.access(priority: priority, timeout: allowance()) { raw throws(AccessibilityError) in try raw.associatedWindow() }
                    return (linked, number)
                } catch where error.isAbsent { return (element, CGWindowID?.none) }
            }
        }
        switch (number, source.process) {
        case (let id?, let receiver?):
            let rows =
                switch source.owner {
                case nil: try windows(.ids([id]), reading: fields)
                case .some: try windows(.all, reading: fields.union(.title))
                }
            _ = try WindowServerError.catching { try source.receiver() }
            var record = rows.projected(id, receiver: receiver.pid, owner: source.owner?.pid ?? receiver.pid)
            let title = fields.read(.title, record?.title)
            record?.title = title
            return record
        default: return nil
        }
    }
}

// --- [DRAWING_WINDOWS]

extension IdentifiedArray where ID == CGWindowID, Element == WindowRecord {
    package func projected(_ id: CGWindowID, receiver: pid_t, owner: pid_t) -> WindowRecord? {
        switch self[id: id] {
        case let drawing? where drawing.ownerPID == owner: return drawing
        case let drawing? where drawing.ownerPID == receiver && drawing.title?.isEmpty == false && (try? ProcessInstance.responsible(for: receiver)) == owner:
            let matching = filter { ($0.ownerPID == receiver || $0.ownerPID == owner) && $0.bounds == drawing.bounds && $0.title == drawing.title }
            switch matching.count {
            case 2: return matching.first { $0.ownerPID == owner }
            default: return nil
            }
        default: return nil
        }
    }
}

extension AXUIElement {
    func associatedWindow(for receiver: pid_t? = nil) throws(AccessibilityError) -> CGWindowID? {
        let pid = actualProcess ?? process
        switch receiver {
        case let expected? where expected != pid: return nil
        default:
            let (answer, window) = drawingWindow
            return switch answer {
            case .success: window
            default: try answer.answered(window, process: pid)
            }
        }
    }

    package func drawingWindow(using rows: IdentifiedArrayOf<WindowRecord>) -> CGWindowID? {
        switch (drawingWindowID, process, actualProcess) {
        case (let id?, let owner?, let receiver): rows.projected(id, receiver: receiver ?? owner, owner: owner)?.id
        default: nil
        }
    }
}
