internal import AccessibilityControl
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

struct LocatorTable: ~Copyable {
    let url: URL
    private(set) var locators: OrderedSet<Locator>
    private var saved: (count: Int, bytes: Int)
    private let file: Result<OwnedFileDescriptor, AutomationError>

    init(at url: URL) {
        let read = Result { () throws(AutomationError) -> Data in try AutomationError.catching { try url.ifPresent { try Data(contentsOf: url) } ?? Data() } }
        let data = read[case: \.success] ?? Data()
        let decoder = JSONDecoder()
        let lines = data.split(separator: UInt8(ascii: "\n"), omittingEmptySubsequences: false).dropLast()
        let decoded = lines.lazy.map { line -> (locator: Locator?, bytes: Int) in
            let steps = Result { try decoder.decode([Locator.Step].self, from: line) }[case: \.success]
            return (steps.map(Locator.init(steps:)), line.endIndex + 1 - data.startIndex)
        }
        let kept = Array(decoded.prefix { line in line.locator != nil })
        self.url = url
        locators = OrderedSet(kept.compactMap(\.locator))
        saved = (locators.count, kept.last?.bytes ?? 0)
        file = read.flatMap { _ in
            Result { () throws(AutomationError) -> OwnedFileDescriptor in
                try AutomationError.catching {
                    try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                    return OwnedFileDescriptor(try FileDescriptor.open(url.filePath, .writeOnly, options: [.append, .create, .closeOnExec], permissions: .ownerReadWrite))
                }
            }
        }
    }

    mutating func intern(_ locator: Locator) -> Int { locators.append(locator).index }

    mutating func save() throws(AutomationError) {
        switch locators[saved.count...].isEmpty {
        case true: ()
        case false:
            let encoder = JSONEncoder(outputFormatting: .withoutEscapingSlashes)
            let table =
                switch file {
                case .success(let owned): owned.descriptor
                case .failure(let refused): throw refused
                }
            let written = try AutomationError.catching {
                let lines = try locators[saved.count...].map { try encoder.encodeLine($0.steps) }
                try table.resize(to: Int64(saved.bytes))
                return try table.writeAll(lines.joined())
            }
            saved = (locators.count, saved.bytes + written)
        }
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
        switch slots[handle] {
        case let slot? where references[slot]?.owner == owner && references[slot]?.receiver == receiver: return slot
        case .some, nil:
            let slot = next
            (references[slot], next) = ((handle, owner, receiver), slot + 1)
            slots.insert(slot, forKey: handle).forEach { _, retired in references[retired] = nil }
            return slot
        }
    }

    mutating func remove(_ handle: Handle) {
        switch slots.removeValue(forKey: handle) {
        case let slot?: references[slot] = nil
        case nil: return
        }
    }
}

struct ElementID: RawRepresentable, Hashable, Sendable { let rawValue: Int }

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

        mutating func intern(_ locator: Locator) -> Int { table.intern(locator) }

        func binding(for raw: AXUIElement) throws(AccessibilityError) -> Element {
            switch identities[raw].flatMap({ bindings[$0] }) {
            case let held?: held
            case nil: try client.element(raw)
            }
        }

        mutating func intern(_ element: Element) -> ElementID {
            let raw = element.element
            switch identities[raw].flatMap({ bindings[$0] }) {
            case let held? where held != element: retire([raw])
            default: ()
            }
            let id = intern(raw)
            bindings[id] = element
            return id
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
            retiredAt = .now
            let ids = discard(elements)
            let removed = Set(located.filter { handles[$0.value] == nil }.keys)
            let owners = Set(removed.map { ref in controls[ref]?.container ?? optionOwners[ref]?.container ?? ref })
            release(removed)
            removed.forEach { located[$0] = nil }
            return (ids, removed, owners)
        }

        mutating func release(_ closed: Set<Int>) {
            switch closed.isEmpty {
            case true: return
            case false: scopes.subtract(closed)
            }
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
            case let bound?:
                switch Result(catching: { () throws(AccessibilityError) in try bound.receiver() }) {
                case .success: bound.element
                case .failure: nil
                }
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

        mutating func target(in slot: Int, ownedBy scope: ProcessInstance) -> SessionElement? {
            references.reference(in: slot).flatMap { held in
                let target = handles[held.handle].map { SessionElement(element: $0, owner: held.owner, receiver: held.receiver) }
                switch target {
                case let current? where current.isCurrent(in: scope): return current
                default:
                    references.remove(held.handle)
                    return nil
                }
            }
        }
    }
}
