public import AppKit
private import Containers
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

@objc private protocol StandardEditingActions {
    func undo(_ sender: Any?)
    func redo(_ sender: Any?)
}

// --- [MODELS] --------------------------------------------------------------------------

struct HostedMenuCardContent<Label: View, Accessory: View>: View {
    @Environment(\.theme) private var theme

    let label: Label
    let accessory: Accessory
    var title = ""
    var font = NSFont.menuFont(ofSize: 0)
    var width: CGFloat?
    var isEnabled = true
    var isHighlighted = false
    var activate: (() -> Void)?
    var resize: ((CGFloat) -> Void)?

    var body: some View {
        HStack {
            switch activate {
            case let activate?:
                Button(action: activate) { label.frame(maxWidth: .infinity, alignment: .leading).contentShape(.rect) }.buttonStyle(.plain).disabled(!isEnabled).accessibilityLabel(Text(title))
            case nil: label
            }
            accessory
        }.font(Font(font)).foregroundStyle(isHighlighted ? Color(nsColor: .selectedMenuItemTextColor) : .primary).frame(width: width, alignment: .leading).background {
            isHighlighted ? RoundedRectangle(cornerRadius: theme.radii.control, style: .continuous).fill(.selection) : nil
        }.fixedSize(horizontal: false, vertical: true).onGeometryChange(for: CGFloat.self, of: \.size.height) { resize?($0) }
    }
}

// --- [SERVICES] ------------------------------------------------------------------------

@MainActor enum HostedMenu {
    static func makeMenuItem(
        title: String, image: NSImage? = nil, preferredImageVisibility: NSMenuItem.ImageVisibility? = nil, badge: NSMenuItemBadge? = nil, keyEquivalent: String = "",
        modifierMask: NSEvent.ModifierFlags? = nil, action: Selector? = nil, target: AnyObject? = nil
    ) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: keyEquivalent)
        switch modifierMask {
        case let mask?: item.keyEquivalentModifierMask = mask
        case nil: break
        }
        switch preferredImageVisibility {
        case let visibility?: item.preferredImageVisibility = visibility
        case nil: break
        }
        item.target = target
        item.image = image
        item.badge = badge
        return item
    }
}

@MainActor final class MenuRowHeightCache<Layout: Hashable> {
    private struct Key: Hashable {
        let layout: Layout
        let width: CGFloat?
        let backingScale: CGFloat?
        let font: NSFont
        let appearance: NSAppearance.Name
        let direction: NSUserInterfaceLayoutDirection
    }

    static var maximumEntries: Int { 128 }

    private var storage = BoundedCache<Key, CGFloat>(capacity: maximumEntries)
    var count: Int { storage.count }

    func resolveHeight(for layout: Layout, in view: NSView, font: NSFont, width: CGFloat?, measure: () -> CGFloat) -> CGFloat {
        let key = Key(
            layout: layout, width: width, backingScale: unsafe view.window?.backingScaleFactor, font: font, appearance: view.effectiveAppearance.name, direction: view.userInterfaceLayoutDirection)
        return storage.touch(key)
            ?? {
                let measured = measure()
                storage[key] = measured.isFinite && measured > 0 ? measured : nil
                return measured
            }()
    }

    func invalidateAll() { storage.removeAll() }
}

@MainActor private protocol HostedMenuRow: AnyObject { func updateHighlight(_ highlighted: Bool) }

@MainActor final class HostedMenuCardRow<Label: View, Accessory: View>: NSHostingView<HostedMenuCardContent<Label, Accessory>>, HostedMenuRow {
    // --- [MOUNTING]

    private weak var item: NSMenuItem?
    var isRowHighlighted: Bool { rootView.isHighlighted }

    required init(rootView: HostedMenuCardContent<Label, Accessory>) {
        super.init(rootView: rootView)
        safeAreaRegions = []
        autoresizingMask = [.width]
        self.rootView.resize = { [weak self] height in self?.fitHeight(height) }
    }

    required init?(coder _: NSCoder) { nil }

    func replant(into item: NSMenuItem, width: CGFloat? = nil, resolveHeight: (NSFont, CGFloat?, () -> CGFloat) -> CGFloat = { _, _, measure in measure() }) {
        switch self.item {
        case let previous? where previous !== item && previous.view === self: previous.view = nil
        default: break
        }

        self.item = item
        synchronize(with: item, highlighted: item.isHighlighted)
        let requestedWidth = width.flatMap { $0.isFinite && $0 > 0 ? $0 : nil }
        rootView.width = requestedWidth
        let measuredHeight = resolveHeight(rootView.font, requestedWidth) { fittingSize.height }
        let size = NSSize(width: requestedWidth ?? fittingSize.width, height: measuredHeight)
        setFrameSize(size)
        switch item.view {
        case let view? where view === self: break
        default: item.view = self
        }
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        switch (item, newSize.width) {
        case (_?, let width) where width > 0 && width.isFinite && rootView.width != width: rootView.width = width
        default: break
        }
    }

    private func fitHeight(_ height: CGFloat) {
        switch height {
        case let height where height.isFinite && height > 0 && frame.height != height: setFrameSize(NSSize(width: frame.width, height: height))
        default: break
        }
    }

    // --- [PRESENTATION]

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        let isMounted = unsafe window != nil
        switch item {
        case let item?: synchronize(with: item, highlighted: isMounted && item.isHighlighted)
        case nil: break
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        switch item {
        case let item?:
            let isHighlighted =
                switch unsafe item.menu {
                case let menu as InteractiveStatusMenu where menu.delegate === menu: isRowHighlighted
                default: unsafe window != nil && item.isHighlighted
                }
            synchronize(with: item, highlighted: isHighlighted)
        case nil: break
        }
        super.draw(dirtyRect)
    }

    func updateHighlight(_ highlighted: Bool) {
        switch item {
        case let item?: synchronize(with: item, highlighted: highlighted)
        case nil: break
        }
    }

    private func synchronize(with item: NSMenuItem, highlighted: Bool) {
        let font = unsafe item.menu?.font ?? .menuFont(ofSize: 0)
        let isHighlighted = item.isEnabled && highlighted
        let hasAction = item.action != nil
        switch (rootView.title, rootView.font, rootView.isEnabled, rootView.isHighlighted, rootView.activate != nil) {
        case (item.title, font, item.isEnabled, isHighlighted, hasAction): break
        default:
            var content = rootView
            content.title = item.title
            content.font = font
            content.isEnabled = item.isEnabled
            content.isHighlighted = isHighlighted
            content.activate = hasAction ? { [weak self] in self?.performItemAction() } : nil
            rootView = content
        }
    }

    // --- [ACTIVATION]

    override func acceptsFirstMouse(for _: NSEvent?) -> Bool { true }

    private func performItemAction() {
        switch item {
        case let item? where item.isEnabled && !item.isHiddenOrHasHiddenAncestor && item.action != nil:
            switch unsafe item.menu {
            case let menu?:
                menu.cancelTracking()
                let index = menu.index(of: item)
                switch index {
                case 0...: menu.performActionForItem(at: index)
                default: break
                }
            case nil:
                switch item.action {
                case let action?: _ = NSApplication.shared.sendAction(action, to: item.target, from: item)
                case nil: break
                }
            }
        default: break
        }
    }
}

@available(*, unavailable) extension HostedMenuCardRow: Sendable {}

@MainActor public final class InteractiveStatusMenu: NSMenu, nonisolated NSMenuDelegate {
    // --- [TRACKING]

    private struct Tracking { var replay: (() -> Void)? }

    private var tracking: Tracking?
    private weak var highlightedRow: (any HostedMenuRow)?

    public override init(title: String) {
        super.init(title: title)
        delegate = self
    }

    public required init(coder: NSCoder) {
        super.init(coder: coder)
        delegate = self
    }

    public func menuWillOpen(_: NSMenu) { tracking = Tracking() }

    public func menu(_: NSMenu, willHighlight item: NSMenuItem?) {
        let next = item?.view as? any HostedMenuRow
        switch (highlightedRow, next) {
        case (let previous?, let next?) where previous === next: next.updateHighlight(true)
        default:
            highlightedRow?.updateHighlight(false)
            highlightedRow = next
            next?.updateHighlight(true)
        }
    }

    public func menuDidClose(_: NSMenu) {
        highlightedRow?.updateHighlight(false)
        highlightedRow = nil
        let replay = tracking?.replay
        tracking = nil
        replay?()
    }

    // --- [KEY_EQUIVALENTS]

    public var onKeyEquivalent: (@MainActor (NSEvent) -> Bool)?

    public func menuHasKeyEquivalent(_: NSMenu, for event: NSEvent, target: AutoreleasingUnsafeMutablePointer<AnyObject?>, action: UnsafeMutablePointer<Selector?>) -> Bool {
        unsafe target.pointee = nil
        unsafe action.pointee = nil
        return onKeyEquivalent?(event) == true
    }

    public func repostEvent(_ event: NSEvent, into window: NSWindow? = nil) {
        let replay = window.map { window in { [weak window] in _ = Task { @MainActor in window?.sendEvent(event) } } }
        switch tracking {
        case .some: tracking?.replay = replay
        case nil: replay?()
        }
        cancelTracking()
    }
}

@MainActor package final class HostedScenes<Content: Scene> {
    public let representation: NSHostingSceneRepresentation<Content>
    public private(set) var isInstalled = false

    public var environment: EnvironmentValues { representation.environment }

    public init(@SceneBuilder rootScene: () -> Content) { self.representation = NSHostingSceneRepresentation(rootScene: rootScene) }

    public func install(into application: NSApplication = .shared) {
        switch representation {
        case _ where isInstalled: break
        default:
            application.addSceneRepresentation(representation)
            isInstalled = true
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension NSMenu {
    @MainActor func installEditMenu() {
        switch items.lazy.compactMap(\.submenu).first(where: { $0.items.contains { $0.action == #selector(NSText.copy(_:)) } }) {
        case .some: break
        case nil:
            let title = String(localized: "Edit", bundle: .module)
            let menu = NSMenu(title: title)
            menu.items = [
                NSMenuItem(title: String(localized: "Undo", bundle: .module), action: #selector((any StandardEditingActions).undo(_:)), keyEquivalent: "z"),
                NSMenuItem(title: String(localized: "Redo", bundle: .module), action: #selector((any StandardEditingActions).redo(_:)), keyEquivalent: "Z"), .separator(),
                NSMenuItem(title: String(localized: "Cut", bundle: .module), action: #selector(NSText.cut(_:)), keyEquivalent: "x"),
                NSMenuItem(title: String(localized: "Copy", bundle: .module), action: #selector(NSText.copy(_:)), keyEquivalent: "c"),
                NSMenuItem(title: String(localized: "Paste", bundle: .module), action: #selector(NSText.paste(_:)), keyEquivalent: "v"),
                NSMenuItem(title: String(localized: "Delete", bundle: .module), action: #selector(NSText.delete(_:)), keyEquivalent: ""),
                NSMenuItem(title: String(localized: "Select All", bundle: .module), action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
            ]
            addItem(withTitle: title, action: nil, keyEquivalent: "").submenu = menu
        }
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

extension NSMenuItem {
    @MainActor public convenience init<Label: View, Accessory: View>(
        statusCard title: LocalizedStringResource, width: CGFloat? = nil, action: Selector? = nil, target: AnyObject? = nil, keyEquivalent: String = "", @ViewBuilder label: () -> Label,
        @ViewBuilder accessory: () -> Accessory = { EmptyView() }
    ) {
        self.init(title: String(localized: title), action: action, keyEquivalent: keyEquivalent)
        self.target = target
        let row = HostedMenuCardRow(rootView: HostedMenuCardContent(label: label(), accessory: accessory()))
        row.replant(into: self, width: width)
    }
}
