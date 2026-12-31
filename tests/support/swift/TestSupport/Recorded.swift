internal import Synchronization

// --- [TYPES] ---------------------------------------------------------------------------

package final class Recorded<Element: Sendable>: Sendable {
    private let held = Mutex<[Element]>([])

    package init() {}

    package var elements: [Element] { held.withLock(\.self) }

    package func append(_ element: Element) { held.withLock { elements in elements.append(element) } }
}
