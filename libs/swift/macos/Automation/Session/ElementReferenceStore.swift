internal import AccessibilityControl
internal import Algorithms
@unsafe @preconcurrency internal import ApplicationServices.HIServices
internal import CasePathsCore
internal import Containers
internal import CoreGraphics
internal import Encoding
internal import Files
internal import Foundation
internal import OrderedCollections
internal import Processes
internal import System

// --- [TYPES] ---------------------------------------------------------------------------

extension ApplicationSession {
    struct ElementReferenceStore: ~Copyable {
        var table: LocatorTable
        private(set) var identities: [AXUIElement: ElementID] = [:]
        private(set) var handles: [ElementID: AXUIElement] = [:]
        private(set) var retiredAt: ContinuousClock.Instant?
        private let client: AccessibilityClient
        private(set) var bindings: [ElementID: Element] = [:]
        private var next = 0
        private var references: ReferenceSlots<ElementID, ProcessInstance>
        private var inverse: [ElementID: Int]?
        private var scopes: Set<Int> = []
        private(set) var located: [Int: ElementID] = [:] { didSet { inverse = nil } }
        private(set) var drawn: [Int: (window: CGWindowID, frame: CGRect)] = [:]
        var controls: [Int: (control: Control, container: Int)] = [:] { didSet { inverse = nil } }
        private(set) var optionOwners: [Int: (control: Int, container: Int)] = [:]

        init(table url: URL, limit: Int, client: AccessibilityClient) {
            table = LocatorTable(at: url)
            references = ReferenceSlots(limit: limit)
            self.client = client
        }

        // --- [IDENTITIES]

        var locators: OrderedSet<Locator> { table.locators }

        func row(containing ref: Int) -> (index: Int, collection: Control)? {
            let controls = controls
            let path = Swift.sequence(first: ref) { controls[$0]?.control.collection.parent }.prefix(controls.count).compactMap { controls[$0]?.control }
            let row = path.prefix { $0.kind != .collection }.first { $0.kind == .row && $0.index != nil }
            return switch (row?.index, path.first { $0.kind == .collection }) {
            case (let index?, let collection?): (index, collection)
            case (nil, _), (_, nil): nil
            }
        }

        mutating func intern(_ element: AXUIElement) -> ElementID {
            switch identities[element] {
            case let known?: return known
            case nil:
                let id = ElementID(rawValue: next)
                (identities[element], handles[id], next) = (id, element, next + 1)
                return id
            }
        }

        mutating func intern(_ element: Element) -> ElementID {
            let id = intern(element.element)
            bindings[id] = element
            return id
        }

        func binding(for raw: AXUIElement) throws(AccessibilityError) -> Element {
            switch identities[raw].flatMap({ bindings[$0] }) {
            case let held?: held
            case nil: try client.element(raw)
            }
        }

        mutating func referencesByElement() -> [ElementID: Int] {
            let indexed =
                inverse
                ?? Dictionary(located.lazy.map { ref, id in (id, ref) }) { first, next in
                    switch (controls[first], controls[next]) {
                    case (.some, nil): first
                    case (nil, .some): next
                    case (.some, .some), (nil, nil): min(first, next)
                    }
                }
            inverse = indexed
            return indexed
        }

        @discardableResult mutating func discard(_ elements: some Sequence<AXUIElement>) -> [ElementID] {
            let ids = elements.compactMap { identities.removeValue(forKey: $0) }
            ids.forEach { id in (handles[id], bindings[id]) = (nil, nil) }
            references.remove(ids)
            return ids
        }

        mutating func retire(_ elements: some Collection<AXUIElement>) -> (ids: [ElementID], refs: Set<Int>, owners: Set<Int>) {
            retiredAt = client.currentInstant()
            let ids = discard(elements)
            let dead = Set(located.filter { handles[$0.value] == nil }.keys)
            let removed = dependents(of: dead.union(dead.compactMap { optionOwners[$0]?.control }))
            let owners = Set(removed.map { ref in controls[ref]?.container ?? optionOwners[ref]?.container ?? ref })
            release(removed)
            dead.forEach { located[$0] = nil }
            return (ids, removed, owners)
        }

        private func dependents(of detached: Set<Int>) -> Set<Int> {
            let parents = controls.compactMapValues(\.control.collection.parent)
            return detached.union(parents.keys.filter { ref in Swift.sequence(first: ref) { parents[$0] }.prefix(parents.count + 1).contains(where: detached.contains) })
        }

        mutating func reconcile(_ rows: [Control], in collection: Int, range: Range<Int>, total: Int?) -> (removed: Set<Int>, moved: [Int: Control]) {
            let received = rows.filter { $0.kind == .row && $0.parent == collection }.keyed(by: \.ref)
            let positions = Set(received.values.compactMap(\.collection.index))
            let displaced = controls.values.compactMap { held -> Int? in
                let row = held.control
                let isVacated = row.index.map { index in range.contains(index) && (positions.contains(index) || total.map { index >= $0 } == true) } == true
                return isVacated && row.kind == .row && row.parent == collection && received[row.ref] == nil ? row.ref : nil
            }
            let moved = received.filter { ref, row in row.index != nil && controls[ref].map { $0.control.index != row.index } == true }
            moved.forEach { ref, row in controls[ref]?.control = row }
            let removed = dependents(of: Set(displaced))
            release(removed)
            return (removed, moved)
        }

        mutating func release(_ closed: Set<Int>) {
            scopes.subtract(closed)
            let refs = closed.union(controls.filter { closed.contains($0.value.container) }.keys)
            let menus = refs.compactMap { controls[$0]?.control.interaction.opens }
            let options = optionOwners.filter { refs.contains($0.value.control) || refs.contains($0.value.container) }.keys
            refs.forEach { controls[$0] = nil }
            refs.union(options).forEach { optionOwners[$0] = nil }
            let remaining = scopes.union(controls.keys).union(optionOwners.keys).union(controls.values.compactMap(\.control.interaction.opens))
            refs.union(menus).union(options).subtracting(remaining).forEach { ref in (located[ref], drawn[ref]) = (nil, nil) }
        }

        func matches(_ ref: Int, in tree: InterfaceTree, admittingNew: Bool = false) -> Bool {
            let vacant = admittingNew && located[ref] == nil && drawn[ref] == nil
            return switch (tree.located[ref], tree.drawn[ref]) {
            case (let id?, _): located[ref] == id || (vacant && handles[id] != nil)
            case (nil, let placement?): vacant || drawn[ref].map { $0 == placement } == true
            case (nil, nil): false
            }
        }

        func matches(_ control: Control, in tree: InterfaceTree, container: Int, admittingNew: Bool = false) -> Bool {
            func accepts(_ ref: Int) -> Bool { matches(ref, in: tree, admittingNew: admittingNew) }
            let compatible = controls[control.ref].map { held in
                held.container == container && held.control.collection.parent == control.collection.parent && control.interaction.opens.map { held.control.interaction.opens == $0 } != false
            }
            let parent = control.collection.parent.map { ref in accepts(ref) && controls[ref].map { $0.container == container } != false }
            return (compatible ?? admittingNew) && accepts(control.ref) && parent != false && control.interaction.opens.map(accepts) != false
                && (control.interaction.options ?? []).allSatisfy { option in accepts(option.ref) && (optionOwners[option.ref].map { $0 == (control.ref, container) } ?? admittingNew) }
        }

        mutating func place(_ tree: InterfaceTree, replacing accepted: Set<Int>?) {
            let selected = tree.containers.filter { container in
                switch accepted {
                case let accepted?: accepted.contains(container.ref) && (!container.truncated || !scopes.contains(container.ref))
                case nil: scopes.contains(container.ref) && matches(container.ref, in: tree)
                }
            }
            let placed = Set(selected.map(\.ref))
            release(accepted.map { _ in placed.intersection(scopes) } ?? [])
            scopes.formUnion(placed)
            let incoming = selected.flatMap { container in
                container.controls.filter { accepted != nil || matches($0, in: tree, container: container.ref, admittingNew: true) }.map { (control: $0, container: container.ref) }
            }
            controls.merge(incoming.map { ($0.control.ref, $0) }) { held, _ in held }
            let options = incoming.flatMap { held in (held.control.interaction.options ?? []).map { ($0.ref, (control: held.control.ref, container: held.container)) } }
            optionOwners.merge(options) { held, _ in held }
            let refs = placed.union(incoming.map(\.control.ref)).union(options.map { $0.0 }).union(incoming.compactMap(\.control.interaction.opens))
            tree.located.filter { refs.contains($0.key) && handles[$0.value] != nil }.forEach { ref, id in (located[ref], drawn[ref]) = (id, nil) }
            tree.drawn.filter { refs.contains($0.key) }.forEach { ref, placement in (located[ref], drawn[ref]) = (nil, placement) }
        }

        func handle(_ id: ElementID) -> AXUIElement? {
            switch bindings[id] {
            case let bound?: Result { () throws(AccessibilityError) in try bound.handle(in: client) }.success?.element
            case nil: handles[id]
            }
        }

        func element(_ ref: Int) -> AXUIElement? { located[ref].flatMap { id in handle(id) } }

        func locator(_ ref: Int) -> Locator? { table.locators.indices.contains(ref) ? table.locators[ref] : nil }

        func liveReference(for locator: Locator) -> Int? {
            let exact = locators.firstIndex(of: locator)
            switch exact {
            case let ref? where located[ref] != nil || drawn[ref] != nil: return ref
            case _ where locator.steps.contains(where: \.hasDocument) && locator == locator.stored:
                let table = locators
                let matches = Array(chain(located.keys, drawn.keys).lazy.filter { table[$0].stored == locator }.prefix(2))
                return matches.count == 1 ? matches.first : nil
            case .some, nil: return nil
            }
        }

        // --- [REFERENCES]

        var liveHandleIDs: some Collection<ElementID> { references.live }

        mutating func bind(_ target: SessionElement, id: ElementID) -> Int { references.bind(id, owner: target.owner, receiver: target.receiver) }

        mutating func resolve(
            _ reference: ElementReference, session: UUID, matching expected: (id: ElementID, binding: Element)? = nil, binding bind: (AXUIElement) -> SessionElement?,
            current isCurrent: (SessionElement) -> Bool, nearest: (Locator) -> Container?
        ) throws(AutomationError) -> SessionElement {
            let held: (id: ElementID, target: SessionElement)? =
                switch reference {
                case .control(let ref):
                    located[ref].flatMap { id in
                        let target = bindings[id].map { binding in binding.client === client ? SessionElement(binding) : nil } ?? handles[id].flatMap(bind)
                        return target.flatMap { isCurrent($0) ? (id, $0) : nil }
                    }
                case .bound(let bound) where bound.session == session: target(in: bound.slot, current: isCurrent)
                case .bound: nil
                }
            let agreed = held.flatMap { held in expected.map { held.id == $0.id && held.target.bound(to: client) == $0.binding } ?? true ? held.target : nil }
            return try AutomationError.require(agreed, or: .notOpen(near: reference.control.flatMap { control in locator(control) }.flatMap { locator in nearest(locator) }))
        }

        private mutating func target(in slot: Int, current isCurrent: (SessionElement) -> Bool) -> (id: ElementID, target: SessionElement)? {
            let held = references.reference(in: slot)
            let live = held.flatMap { held in handles[held.handle].map { SessionElement(element: $0, owner: held.owner, receiver: held.receiver) } }.flatMap { isCurrent($0) ? $0 : nil }
            references.remove(live == nil ? [held?.handle].compactMap(\.self) : [])
            return held.flatMap { held in live.map { (held.handle, $0) } }
        }
    }
}

struct ElementID: RawRepresentable, Hashable, Sendable { let rawValue: Int }

struct SessionElement: Hashable, Sendable {
    let element: AXUIElement
    let owner: ProcessInstance
    let receiver: ProcessInstance
}

extension SessionElement {
    init?(_ element: Element) {
        switch element.process {
        case let receiver?: self.init(element: element.rawValue, owner: element.owner ?? receiver, receiver: receiver)
        case nil: return nil
        }
    }

    init?(_ element: AXUIElement, in scope: ProcessInstance) {
        let instance = { (pid: pid_t) in Result { () throws(Errno) in try ProcessInstance(of: pid) }.success }
        let owner = element.process.flatMap(instance).flatMap { Self.owns($0, in: scope) ? $0 : nil }
        let receiver = owner.flatMap { owner in
            switch element.actualProcess {
            case owner.pid, nil: owner
            case let pid?: instance(pid)
            }
        }
        switch (owner, receiver) {
        case (let owner?, let receiver?): self.init(element: element, owner: owner, receiver: receiver)
        case (nil, _), (_, nil): return nil
        }
    }

    static func scoped(_ elements: [AXUIElement], in scope: ProcessInstance) -> [AXUIElement: Self] {
        let peers = Dictionary(grouping: elements) { element in [element.process, element.actualProcess] }
        let targets: [Self] = peers.values.flatMap { peers in
            peers.first.flatMap { first in Self(first, in: scope) }.map { first in peers.map { element in Self(element: element, owner: first.owner, receiver: first.receiver) } } ?? []
        }
        return targets.keyed(by: \.element)
    }

    private static func owns(_ owner: ProcessInstance, in scope: ProcessInstance) -> Bool {
        switch owner.pid {
        case scope.pid: owner == scope && isLiving(scope)
        default: Result { () throws(Errno) in try ProcessInstance.responsible(for: owner.pid) }.success == scope.pid && isLiving(owner) && isLiving(scope)
        }
    }

    private static func isLiving(_ process: ProcessInstance) -> Bool { Result { () throws(Errno) in try process.presence() }.success == .running }

    func isCurrent(in scope: ProcessInstance) -> Bool {
        element.process == owner.pid && (element.actualProcess ?? owner.pid) == receiver.pid && Self.owns(owner, in: scope) && (receiver == owner || Self.isLiving(receiver))
    }

    func requireCurrent(in scope: ProcessInstance) throws(AccessibilityError) { try AccessibilityError.require(isCurrent(in: scope), .noSuchProcess) }

    func bound(to client: AccessibilityClient) -> Element { Element(element: element, client: client, process: receiver, owner: owner) }

    func read<Value: Sendable>(
        in scope: ProcessInstance, via client: AccessibilityClient, call: AccessibilityCall = .read, timeout: Duration? = nil,
        _ operation: @escaping @Sendable (AXUIElement) throws(AccessibilityError) -> Value
    ) async throws(AccessibilityError) -> Value {
        try await bound(to: client).access(call: call, timeout: timeout) { raw throws(AccessibilityError) in
            try requireCurrent(in: scope)
            let value = try operation(raw)
            try AccessibilityError.require(call == .action || isCurrent(in: scope), .noSuchProcess)
            return value
        }
    }
}

struct LocatorTable: ~Copyable {
    let url: URL
    private(set) var locators: OrderedSet<Locator>
    private var saved: (count: Int, bytes: Int64)
    private let file: Result<OwnedFileDescriptor, AutomationError>

    init(at url: URL) {
        var kept: (locators: OrderedSet<Locator>, count: Int, bytes: Int64) = ([], 0, 0)
        file = Result { () throws(AutomationError) -> OwnedFileDescriptor in
            let owned = try AutomationError.catching { () throws(any Error) -> OwnedFileDescriptor in
                try url.deletingLastPathComponent().createDirectory()
                return OwnedFileDescriptor(try FileDescriptor.open(url.localPath, .readWrite, options: [.append, .create, .closeOnExec], permissions: .ownerReadWrite))
            }
            kept = try owned.descriptor.withLock(.shared) { () throws(AutomationError) -> (locators: OrderedSet<Locator>, count: Int, bytes: Int64) in
                try Self.adopting(Self.suffix(of: owned.descriptor, at: url, from: 0, reading: Self.read), into: [], from: 0)
            }
            return owned
        }
        (self.url, locators, saved) = (url, kept.locators, (kept.locators.count, kept.bytes))
    }

    mutating func intern(_ locator: Locator) -> Int { locators.append(locator).index }

    mutating func save(reading read: (FileDescriptor, Int64, Int) throws(Errno) -> Data = LocatorTable.read) throws(AutomationError) {
        saved = try locators.count == saved.count ? saved : committed(reading: read)
    }

    private mutating func committed(reading read: (FileDescriptor, Int64, Int) throws(Errno) -> Data) throws(AutomationError) -> (count: Int, bytes: Int64) {
        let table =
            switch file {
            case .success(let owned): owned.descriptor
            case .failure(let refused): throw refused
            }
        let (known, offset) = (locators, saved)
        let (merged, bytes) = try table.withLock(.exclusive) { [url] () throws(AutomationError) -> (OrderedSet<Locator>, Int64) in
            let suffix = try Self.suffix(of: table, at: url, from: offset.bytes, reading: read)
            let agreed = try Self.adopting(suffix, into: known, from: offset.count)
            let encoder = JSONEncoder(outputFormatting: .withoutEscapingSlashes)
            let lines = try AutomationError.catching { try known.dropFirst(offset.count + agreed.count).map { try encoder.encodeLine($0.steps) } }
            let end = offset.bytes + agreed.bytes
            try Self.requireCurrent(table, at: url)
            let written =
                try lines.isEmpty
                ? 0
                : AutomationError.catching { () throws(any Error) -> Int in
                    try table.resize(to: end)
                    return try table.writeAll(lines.joined())
                }
            return (agreed.locators, end + Int64(written))
        }
        locators = merged
        return (merged.count, bytes)
    }

    @discardableResult private static func requireCurrent(_ descriptor: FileDescriptor, at url: URL) throws(AutomationError) -> Stat {
        let status = try AutomationError.catching(descriptor.stat(), as: AutomationError.system)
        try AutomationError.require(AutomationError.catching { try url.status()?.identity } == status.identity, .system(.staleNFSFileHandle))
        return status
    }

    private static func read(_ descriptor: FileDescriptor, _ offset: Int64, _ length: Int) throws(Errno) -> Data { try descriptor.readData(fromAbsoluteOffset: offset, length: length) }

    private static func suffix(of descriptor: FileDescriptor, at url: URL, from offset: Int64, reading read: (FileDescriptor, Int64, Int) throws(Errno) -> Data) throws(AutomationError) -> Data {
        let size = try requireCurrent(descriptor, at: url).size
        try AutomationError.require(size >= offset, .system(.staleNFSFileHandle))
        let length = try AutomationError.require(Int(exactly: size - offset), or: .system(.overflow))
        let data = try AutomationError.catching(read(descriptor, offset, length), as: AutomationError.system)
        try AutomationError.require(data.count == length, .system(.ioError))
        return data
    }

    private static func adopting(_ suffix: Data, into known: OrderedSet<Locator>, from start: Int) throws(AutomationError) -> (locators: OrderedSet<Locator>, count: Int, bytes: Int64) {
        let decoder = JSONDecoder()
        let lines = suffix.split(separator: UInt8(ascii: "\n"), omittingEmptySubsequences: false).dropLast()
        let decoded = lines.lazy.map { line in Result { try Locator(steps: decoder.decode([Locator.Step].self, from: line)) } }
        let records = try AutomationError.catching { try decoded.prefix { !($0.failure is DecodingError) }.map { try $0.get() } }
        let merged = known.union(records)
        try AutomationError.require(merged[start...].starts(with: records), .system(.resourceBusy))
        let consumed = lines.prefix(records.count).last.map { line in line.endIndex + 1 - suffix.startIndex } ?? 0
        return (merged, records.count, Int64(consumed))
    }
}

struct ReferenceSlots<Handle: Hashable & Sendable, Peer: Equatable & Sendable>: Sendable {
    private var slots: BoundedCache<Handle, Int>
    private var references: [Int: (handle: Handle, owner: Peer, receiver: Peer)] = [:]
    private var next = 0

    init(limit: Int) { slots = BoundedCache(capacity: limit) }

    var live: some Collection<Handle> { references.values.lazy.map(\.handle) }

    mutating func reference(in slot: Int) -> (handle: Handle, owner: Peer, receiver: Peer)? { references[slot].flatMap { held in slots[held.handle] == slot ? held : nil } }

    mutating func bind(_ handle: Handle, owner: Peer, receiver: Peer) -> Int {
        let held = slots[handle].flatMap { slot in references[slot].flatMap { peers in peers.owner == owner && peers.receiver == receiver ? slot : nil } }
        return held ?? allocate(handle, owner: owner, receiver: receiver)
    }

    private mutating func allocate(_ handle: Handle, owner: Peer, receiver: Peer) -> Int {
        let slot = next
        (references[slot], next) = ((handle, owner, receiver), slot + 1)
        slots.insert(slot, forKey: handle).displaced.forEach { _, retired in references[retired] = nil }
        return slot
    }

    mutating func remove(_ handles: some Sequence<Handle>) { handles.compactMap { slots.removeValue(forKey: $0) }.forEach { slot in references[slot] = nil } }
}
