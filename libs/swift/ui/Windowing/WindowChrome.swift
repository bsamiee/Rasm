public import AppKit
import Foundation

// --- [SERVICES] ------------------------------------------------------------------------

@MainActor
public final class WindowChrome {
    // --- [OWNERSHIP]

    private var overrides: WindowOverrides?

    public init(window: NSWindow) {
        overrides = WindowOverrides.attached(to: window)
    }

    isolated deinit {
        detach()
    }

    public func detach() {
        let overrides = self.overrides
        self.overrides = nil
        overrides?.submit(from: ObjectIdentifier(self), toolbarStyle: nil, titlebarAppearsTransparent: nil, fullSizeContentView: nil)
    }

    // --- [STYLING]

    public func setOverrides(
        toolbarStyle: NSWindow.ToolbarStyle? = nil,
        titlebarAppearsTransparent: Bool? = nil,
        fullSizeContentView: Bool? = nil,
    ) {
        overrides?.submit(
            from: ObjectIdentifier(self),
            toolbarStyle: toolbarStyle,
            titlebarAppearsTransparent: titlebarAppearsTransparent,
            fullSizeContentView: fullSizeContentView,
        )
    }

    // --- [WINDOW_OVERRIDES]

    @MainActor private final class WindowOverrides {
        // --- [ATTACHMENT]

        private static let registry = NSMapTable<NSWindow, WindowOverrides>(
            keyOptions: [.weakMemory, .objectPointerPersonality],
            valueOptions: .weakMemory,
            capacity: 0,
        )
        private weak var window: NSWindow?

        private init(window: NSWindow) {
            self.window = window
        }

        static func attached(to window: NSWindow) -> WindowOverrides {
            if let existing = registry.object(forKey: window) { return existing }

            let overrides = WindowOverrides(window: window)
            registry.setObject(overrides, forKey: window)
            return overrides
        }

        // --- [MUTATIONS]

        private var applying = false
        private var needsAnotherPass = false
        private var style = Property<NSWindow.ToolbarStyle>()
        private var titlebar = Property<Bool>()
        private var fullSize = Property<Bool>()

        func submit(
            from owner: ObjectIdentifier,
            toolbarStyle: NSWindow.ToolbarStyle?,
            titlebarAppearsTransparent: Bool?,
            fullSizeContentView: Bool?,
        ) {
            guard let window else { return }
            fullSize.pending.append((owner, fullSizeContentView))
            titlebar.pending.append((owner, titlebarAppearsTransparent))
            style.pending.append((owner, toolbarStyle))
            guard !applying else {
                needsAnotherPass = true
                return
            }
            applying = true
            defer { applying = false }
            repeat {
                needsAnotherPass = false
                let mask = window.styleMask
                if let value = fullSize.resolve(current: mask.contains(.fullSizeContentView)) {
                    window.styleMask = value ? mask.union(.fullSizeContentView) : mask.subtracting(.fullSizeContentView)
                }
                guard !needsAnotherPass else { continue }

                let transparency = window.titlebarAppearsTransparent
                if let value = titlebar.resolve(current: transparency) {
                    window.titlebarAppearsTransparent = value
                }
                guard !needsAnotherPass else { continue }

                let toolbarStyle = window.toolbarStyle
                if let value = style.resolve(current: toolbarStyle) {
                    window.toolbarStyle = value
                }
            } while needsAnotherPass
        }
    }

    // --- [RESTORATION]

    private struct Property<Value: Equatable> {
        var pending: [(owner: ObjectIdentifier, value: Value?)] = []
        private var requests: [(owner: ObjectIdentifier, value: Value)] = []
        private var change: (baseline: Value, applied: Value)?

        mutating func resolve(current: Value) -> Value? {
            guard !pending.isEmpty else { return nil }
            if let change, current != change.applied {
                requests.removeAll()
                self.change = nil
            }
            let baseline = change?.baseline ?? current
            for (owner, value) in pending {
                if let index = requests.firstIndex(where: { request in request.owner == owner }) {
                    guard requests[index].value != value else { continue }
                    requests.remove(at: index)
                }
                if let value { requests.append((owner, value)) }
            }
            pending.removeAll(keepingCapacity: true)
            let requested = requests.last?.value
            let next = requested ?? baseline
            change = requested.map { (baseline, $0) }
            return next == current ? nil : next
        }
    }
}
