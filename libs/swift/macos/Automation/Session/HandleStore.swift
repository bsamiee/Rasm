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
internal import Tagged
internal import WindowServer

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
        let ends = data.indices.filter { index in data[index] == UInt8(ascii: "\n") }
        let lines = zip([data.startIndex] + ends.map { end in end + 1 }, ends)
        let decoded = lines.lazy.map { (start: Int, end: Int) -> (locator: Locator?, bytes: Int) in
            let steps = Result { try decoder.decode([Locator.Step].self, from: data[start..<end]) }[case: \.success]
            return (steps.map(Locator.init(steps:)), end + 1 - data.startIndex)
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
        let encoder = JSONEncoder(outputFormatting: .withoutEscapingSlashes)
        let lines = try locators[saved.count...].map { locator throws(AutomationError) in try AutomationError.catching { try encoder.encodeLine(locator.steps) } }
        switch lines.isEmpty {
        case true: ()
        case false:
            let table = try descriptor()
            let written = try AutomationError.catching {
                try table.resize(to: Int64(saved.bytes))
                return try table.writeAll(lines.joined())
            }
            saved = (locators.count, saved.bytes + written)
        }
    }

    private func descriptor() throws(AutomationError) -> FileDescriptor {
        switch file {
        case .success(let owned): return owned.descriptor
        case .failure(let refused): throw refused
        }
    }
}

struct ReferenceSlots<Handle: Hashable & Sendable, Peer: Equatable & Sendable>: Sendable {
    private var held: BoundedCache<Handle, (slot: Int, owner: Peer, receiver: Peer)>
    private var handles: [Int: Handle] = [:]
    private var next = 0

    init(limit: Int) { held = BoundedCache(capacity: limit) }

    var live: some Collection<Handle> { handles.values }

    func reference(in slot: Int) -> (handle: Handle, owner: Peer, receiver: Peer)? {
        handles[slot].flatMap { handle in held.peek(handle).map { reference in (handle, reference.owner, reference.receiver) } }
    }

    mutating func bind(_ handle: Handle, owner: Peer, receiver: Peer) -> Int {
        switch held[handle] {
        case let known? where known.owner == owner && known.receiver == receiver: return known.slot
        case let replaced:
            let slot = next
            next += 1
            replaced.map { reference in handles[reference.slot] = nil }
            handles[slot] = handle
            held.insert((slot, owner, receiver), forKey: handle).forEach { _, retired in handles[retired.slot] = nil }
            return slot
        }
    }

    mutating func remove(_ handle: Handle) { held.removeValue(forKey: handle).map { reference in handles[reference.slot] = nil } }
}

extension ApplicationSession {
    struct HandleStore: ~Copyable {
        private(set) var table: LocatorTable
        private(set) var identities: [AXUIElement: AccessibilityElement.ID] = [:]
        private(set) var handles: [AccessibilityElement.ID: AXUIElement] = [:]
        private var next = 0
        private var references: ReferenceSlots<AccessibilityElement.ID, ProcessInstance>
        var located: [Int: AccessibilityElement.ID] = [:]
        var drawn: [Int: (window: CGWindowID, frame: CGRect)] = [:]
        var owners: [AccessibilityElement.ID: Int] = [:]
        var controls: [Int: (control: Control, container: Int)] = [:]
        var optionOwners: [Int: (control: Int, container: Int)] = [:]
        var lists: [Int: Int] = [:]

        init(table url: URL, limit: Int) {
            table = LocatorTable(at: url)
            references = ReferenceSlots(limit: limit)
        }

        // --- [INTERNING]

        var locators: OrderedSet<Locator> { table.locators }

        mutating func intern(_ element: AXUIElement) -> AccessibilityElement.ID {
            switch identities[element] {
            case let known?: return known
            case nil:
                let id = AccessibilityElement.ID(rawValue: next)
                (identities[element], handles[id], next) = (id, element, next + 1)
                return id
            }
        }

        mutating func intern(_ locator: Locator) -> Int { table.intern(locator) }

        mutating func save() throws(AutomationError) { try table.save() }

        mutating func forget(_ element: AXUIElement) {
            switch identities.removeValue(forKey: element) {
            case let id?:
                (handles[id], owners[id]) = (nil, nil)
                references.remove(id)
            case nil: ()
            }
        }

        func element(_ ref: Int) -> AXUIElement? { located[ref].flatMap { id in handles[id] } }

        func locator(_ ref: Int) -> Locator? { table.locators.indices.contains(ref) ? table.locators[ref] : nil }

        // --- [REFERENCES]

        var liveHandleIDs: some Collection<AccessibilityElement.ID> { references.live }

        mutating func bind(_ target: ScopedQueryElement) -> Int { references.bind(intern(target.element), owner: target.owner, receiver: target.receiver) }

        func target(in slot: Int, ownedBy scope: ProcessInstance) -> ScopedQueryElement? {
            references.reference(in: slot).flatMap { held in
                switch handles[held.handle].flatMap({ element in ScopedQueryElement(element, in: scope) }) {
                case let target? where target.owner == held.owner && target.receiver == held.receiver: target
                case .some, nil: nil
                }
            }
        }
    }
}
