internal import AppKit
internal import Containers
internal import Processes

// --- [TYPES] ---------------------------------------------------------------------------

struct RoleCache: Sendable {
    struct Key: Hashable, Sendable {
        let handle: AXElementHandle
        let owner: ProcessInstance?
    }

    private var roles: BoundedCache<Key, NSAccessibility.Role>
    private var reads: [Key: (count: Int, revisionFloor: UInt64)] = [:]
    private var bindings: [AXElementHandle: Set<Key>] = [:]
    private var revision: UInt64 = 0

    init(capacity: Int) { roles = BoundedCache(capacity: capacity) }

    mutating func begin(_ key: Key) -> (revision: UInt64, role: NSAccessibility.Role?) {
        revision &+= 1
        reads[key, default: (0, 0)].count += 1
        bindings[key.handle, default: []].insert(key)
        return (revision, roles[key])
    }

    mutating func settle(_ key: Key) {
        reads[key] = reads[key].flatMap { $0.count > 1 ? ($0.count - 1, $0.revisionFloor) : nil }
        prune(key)
    }

    mutating func publish(_ sampled: NSAccessibility.Role??, for key: Key, revision: UInt64) -> [(key: Key, value: NSAccessibility.Role)] {
        let role = reads[key].flatMap { revision > $0.revisionFloor ? sampled : nil }
        reads[key] = reads[key].map { ($0.count, role == nil ? $0.revisionFloor : revision) }
        switch role {
        case .some(let role?):
            let change = roles.insert(role, forKey: key)
            change.absent.forEach { prune($0.key) }
            return change.displaced
        case .some(nil): return roles.removeValue(forKey: key).map { [(key, $0)] } ?? []
        case nil: return []
        }
    }

    mutating func forget(_ handles: some Sequence<AXElementHandle>) {
        handles.flatMap { bindings[$0] ?? [] }.forEach { key in
            roles.removeValue(forKey: key)
            reads[key]?.revisionFloor = revision
            prune(key)
        }
    }

    mutating func removeAll() {
        roles.removeAll()
        bindings = Dictionary(grouping: reads.keys, by: \.handle).mapValues { Set($0) }
    }

    private mutating func prune(_ key: Key) {
        let isUsed = reads[key] != nil || roles.peek(key) != nil
        let remaining = isUsed ? bindings[key.handle] : bindings[key.handle]?.subtracting([key])
        bindings[key.handle] = remaining?.isEmpty == false ? remaining : nil
    }
}
