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
        private(set) var table: LocatorTable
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
            default: nil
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
            let raw = element.element
            switch identities[raw].flatMap({ bindings[$0] }) {
            case let held? where held != element: retire([raw])
            case .some, nil: ()
            }
            let id = intern(raw)
            bindings[id] = element
            return id
        }

        mutating func intern(_ locator: Locator) -> Int { table.intern(locator) }

        func binding(for raw: AXUIElement) throws(AccessibilityError) -> Element {
            switch identities[raw].flatMap({ bindings[$0] }) {
            case let held?: held
            case nil: try client.element(raw)
            }
        }

        mutating func save() throws(AutomationError) { try table.save() }

        mutating func referencesByElement() -> [ElementID: Int] {
            let indexed =
                inverse
                ?? Dictionary(located.lazy.map { ref, id in (id, ref) }) { first, next in
                    switch (controls[first], controls[next]) {
                    case (.some, nil): first
                    case (nil, .some): next
                    default: min(first, next)
                    }
                }
            inverse = indexed
            return indexed
        }

        @discardableResult mutating func discard(_ elements: some Sequence<AXUIElement>) -> [ElementID] {
            let ids = elements.compactMap { identities.removeValue(forKey: $0) }
            ids.forEach { id in
                handles[id] = nil
                bindings[id] = nil
                references.remove(id)
            }
            return ids
        }

        @discardableResult mutating func retire(_ elements: some Sequence<AXUIElement>) -> (ids: [ElementID], refs: Set<Int>, owners: Set<Int>) {
            let targets = Array(elements)
            retiredAt = targets.isEmpty ? retiredAt : client.currentInstant()
            let ids = discard(targets)
            let removed = Set(located.filter { handles[$0.value] == nil }.keys)
            let owners = Set(removed.map { ref in controls[ref]?.container ?? optionOwners[ref]?.container ?? ref })
            release(removed)
            removed.forEach { located[$0] = nil }
            return (ids, removed, owners)
        }

        mutating func release(_ closed: Set<Int>) {
            scopes.subtract(closed)
            let refs = closed.union(controls.filter { closed.contains($0.value.container) }.keys)
            let menus = refs.compactMap { controls[$0]?.control.interaction.opens }
            let options = optionOwners.filter { refs.contains($0.value.control) }.keys
            refs.forEach { controls[$0] = nil }
            optionOwners = optionOwners.filter { !refs.contains($0.key) && !refs.contains($0.value.control) }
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

        func matches(_ control: Control, in tree: InterfaceTree, admittingNew: Bool = false) -> Bool {
            func accepts(_ ref: Int) -> Bool { matches(ref, in: tree, admittingNew: admittingNew) }
            let compatible = controls[control.ref].map { held in
                held.control.collection.parent == control.collection.parent && control.interaction.opens.map { held.control.interaction.opens == $0 } != false
            }
            return compatible != false && accepts(control.ref) && control.collection.parent.map(accepts) != false && control.interaction.opens.map(accepts) != false
                && (control.interaction.options ?? []).allSatisfy { option in accepts(option.ref) && optionOwners[option.ref].map { $0.control == control.ref } != false }
        }

        mutating func place(_ tree: InterfaceTree, replacing accepted: Set<Int>?) {
            release(accepted?.intersection(scopes) ?? [])
            let selected = tree.containers.filter { accepted?.contains($0.ref) ?? matches($0.ref, in: tree) }
            let placed = Set(selected.map(\.ref))
            scopes.formUnion(placed)
            let incoming = selected.flatMap { container in container.controls.filter { accepted != nil || matches($0, in: tree, admittingNew: true) }.map { (control: $0, container: container.ref) } }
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

        func locator(_ ref: Int) -> Locator? {
            switch ref {
            case table.locators.indices: table.locators[ref]
            default: nil
            }
        }

        // --- [REFERENCES]

        var liveHandleIDs: some Collection<ElementID> { references.live }

        mutating func bind(_ target: SessionElement) -> Int {
            let handle = intern(target.bound(to: client))
            return references.bind(handle, owner: target.owner, receiver: target.receiver)
        }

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
            switch (held, live) {
            case (let held?, let live?): return (held.handle, live)
            case (let held?, nil): references.remove(held.handle)
            case (nil, _): ()
            }
            return nil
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

    private static func isLiving(_ process: ProcessInstance) -> Bool { Result { () throws(Errno) in try process.presence() }.success == .living }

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
                try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                return OwnedFileDescriptor(try FileDescriptor.open(url.localPath, .readWrite, options: [.append, .create, .closeOnExec], permissions: .ownerReadWrite))
            }
            kept = try owned.descriptor.withLock(.shared) { () throws(AutomationError) -> (locators: OrderedSet<Locator>, count: Int, bytes: Int64) in
                try Self.adopting(Self.suffix(of: owned.descriptor, at: url, from: 0), into: [], from: 0)
            }
            return owned
        }
        (self.url, locators, saved) = (url, kept.locators, (kept.locators.count, kept.bytes))
    }

    mutating func intern(_ locator: Locator) -> Int { locators.append(locator).index }

    mutating func save() throws(AutomationError) { saved = try locators.count == saved.count ? saved : committed() }

    private mutating func committed() throws(AutomationError) -> (count: Int, bytes: Int64) {
        let table =
            switch file {
            case .success(let owned): owned.descriptor
            case .failure(let refused): throw refused
            }
        let (known, offset) = (locators, saved)
        let (merged, bytes) = try table.withLock(.exclusive) { [url] () throws(AutomationError) -> (OrderedSet<Locator>, Int64) in
            let suffix = try Self.suffix(of: table, at: url, from: offset.bytes)
            let agreed = try Self.adopting(suffix, into: known, from: offset.count)
            let encoder = JSONEncoder(outputFormatting: .withoutEscapingSlashes)
            let lines = try AutomationError.catching { try known.dropFirst(offset.count + agreed.count).map { try encoder.encodeLine($0.steps) } }
            let (end, limit) = (offset.bytes + agreed.bytes, offset.bytes + Int64(suffix.count))
            let written = try AutomationError.catching {
                try Self.requireCurrent(table, at: url)
                try lines.isEmpty || end == limit ? nil : table.resize(to: end)
                return try lines.isEmpty ? 0 : table.writeAll(lines.joined())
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

    private static func suffix(of descriptor: FileDescriptor, at url: URL, from offset: Int64) throws(AutomationError) -> Data {
        let size = try requireCurrent(descriptor, at: url).size
        try AutomationError.require(size >= offset, .system(.staleNFSFileHandle))
        let length = try AutomationError.require(Int(exactly: size - offset), or: .system(.overflow))
        let data = try AutomationError.catching(descriptor.readData(fromAbsoluteOffset: offset, length: length), as: AutomationError.system)
        try AutomationError.require(data.count == length, .system(.ioError))
        return data
    }

    private static func adopting(_ suffix: Data, into known: OrderedSet<Locator>, from start: Int) throws(AutomationError) -> (locators: OrderedSet<Locator>, count: Int, bytes: Int64) {
        let decoder = JSONDecoder()
        let lines = suffix.split(separator: UInt8(ascii: "\n"), omittingEmptySubsequences: false).dropLast()
        let decoded = lines.map { line in Result { try decoder.decode([Locator.Step].self, from: line) }.success }.prefix { $0 != nil }
        let records = decoded.compactMap { $0.map(Locator.init(steps:)) }
        let merged = known.union(records)
        let agrees = merged[start...].starts(with: records)
        try AutomationError.require(agrees, .system(.resourceBusy))
        return (merged, records.count, Int64(lines.prefix(records.count).last.map { $0.endIndex + 1 - suffix.startIndex } ?? 0))
    }
}

struct ReferenceSlots<Handle: Hashable & Sendable, Peer: Equatable & Sendable>: Sendable {
    private var slots: BoundedCache<Handle, Int>
    private var references: [Int: (handle: Handle, owner: Peer, receiver: Peer)] = [:]
    private var next = 0

    init(limit: Int) { slots = BoundedCache(capacity: limit) }

    var live: some Collection<Handle> { references.values.lazy.map(\.handle) }

    func reference(in slot: Int) -> (handle: Handle, owner: Peer, receiver: Peer)? { references[slot] }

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

    mutating func remove(_ handle: Handle) {
        switch slots.removeValue(forKey: handle) {
        case let slot?: references[slot] = nil
        case nil: ()
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension FileDescriptor {
    func withLock<Value>(_ kind: LockKind, _ body: () throws(AutomationError) -> Value) throws(AutomationError) -> Value {
        try AutomationError.require(AutomationError.catching(tryLock(kind), as: AutomationError.system), .system(.wouldBlock))
        return try AutomationError.withCleanup(body) { () throws(AutomationError) in try AutomationError.catching(unlock(), as: AutomationError.system) }
    }
}
