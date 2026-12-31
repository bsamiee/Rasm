@unsafe @preconcurrency internal import CoreFoundation

// --- [TYPES] ---------------------------------------------------------------------------

package final class AttributeDecoding {
    private static let defaults = AccessibilityClient.Policy()
    package let arrayLimit: Int
    private let depthLimit: Int
    private let itemLimit: Int
    private var remaining: Int
    private var ancestry: Set<ObjectIdentifier> = []
    private(set) var hasCutField = false
    package private(set) var truncated = false

    package init(arrayLimit: Int = .max, depthLimit: Int? = nil, itemLimit: Int? = nil) {
        let policy = ProcessRequests.currentWorker?.policy ?? Self.defaults
        let items = max(0, itemLimit ?? (arrayLimit == .max ? .max : policy.boundedValueItems))
        (self.arrayLimit, self.depthLimit, self.itemLimit, remaining) = (max(0, arrayLimit), max(0, depthLimit ?? policy.valueDepth), items, items)
    }

    func beginField() { (remaining, hasCutField) = (itemLimit, false) }

    func admitsPage() -> Bool {
        cut(depthLimit == 0)
        return depthLimit > 0
    }

    func descend(into container: CFTypeRef, _ read: () -> AttributeValue<AXElementHandle>?) -> AttributeValue<AXElementHandle>? {
        let identity = ObjectIdentifier(container)
        switch (ancestry.contains(identity), ancestry.count < depthLimit) {
        case (true, _): return nil
        case (false, false):
            cut(true)
            return .truncated
        case (false, true):
            ancestry.insert(identity)
            defer { ancestry.remove(identity) }
            return read()
        }
    }

    func take(_ count: Int, upTo limit: Int = .max, minimum: Int = 0) -> Int {
        let available = min(remaining, limit, count)
        let admitted = available < minimum ? 0 : available
        remaining -= admitted
        cut(admitted < count)
        return admitted
    }

    private func cut(_ isCut: Bool) { (hasCutField, truncated) = (hasCutField || isCut, truncated || isCut) }
}
