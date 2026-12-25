public import AppKit
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

@objc private protocol StandardEditingActions {
    func undo(_ sender: Any?)
    func redo(_ sender: Any?)
}

@MainActor private protocol HostedMenuRow: AnyObject { func updateHighlight(_ highlighted: Bool) }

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

final class HostedMenuCardRow<Label: View, Accessory: View>: NSHostingView<HostedMenuCardContent<Label, Accessory>>, HostedMenuRow {
    private weak var item: NSMenuItem?

    required init(rootView: HostedMenuCardContent<Label, Accessory>) {
        super.init(rootView: rootView)
        safeAreaRegions = []
        autoresizingMask = [.width]
        self.rootView.resize = { [weak self] height in self?.fitHeight(height) }
    }

    required init?(coder _: NSCoder) { nil }

    var isRowHighlighted: Bool { rootView.isHighlighted }

    // --- [MOUNTING]

    func replant(into item: NSMenuItem, width: CGFloat? = nil) {
        switch self.item {
        case let previous? where previous !== item && previous.view === self: previous.view = nil
        default: break
        }

        self.item = item
        synchronize(with: item, highlighted: item.isHighlighted)
        let requestedWidth = width.flatMap { $0.isFinite && $0 > 0 ? $0 : nil }
        rootView.width = requestedWidth
        setFrameSize(NSSize(width: requestedWidth ?? fittingSize.width, height: fittingSize.height))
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
        synchronizeFromItem()
    }

    override func layout() {
        synchronizeFromItem()
        super.layout()
    }

    func updateHighlight(_ highlighted: Bool) {
        switch item {
        case let item?: synchronize(with: item, highlighted: highlighted)
        case nil: break
        }
    }

    private func synchronizeFromItem() {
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
    private struct Tracking { var replay: (() -> Void)? }

    private var tracking: Tracking?
    private weak var highlightedRow: (any HostedMenuRow)?

    public var onKeyEquivalent: (@MainActor (NSEvent) -> Bool)?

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

    public func menuDidClose(_: NSMenu) {
        highlightedRow?.updateHighlight(false)
        highlightedRow = nil
        let replay = tracking?.replay
        tracking = nil
        replay?()
    }
}

@MainActor public final class StatusMenuItem: NSMenuItem, nonisolated NSMenuItemValidation {
    private var perform: (@MainActor () -> Void)?
    private var isAvailable: @MainActor () -> Bool = { true }

    public convenience init<Label: View, Accessory: View>(
        _ title: LocalizedStringResource, width: CGFloat? = nil, keyEquivalent: String = "", isAvailable: @escaping @MainActor () -> Bool = { true }, perform: (@MainActor () -> Void)? = nil,
        @ContentBuilder label: () -> Label, @ContentBuilder accessory: () -> Accessory = { EmptyView() }
    ) {
        self.init(title: String(localized: title), action: perform == nil ? nil : #selector(StatusMenuItem.run), keyEquivalent: keyEquivalent)
        self.perform = perform
        self.isAvailable = isAvailable
        target = self
        HostedMenuCardRow(rootView: HostedMenuCardContent(label: label(), accessory: accessory())).replant(into: self, width: width)
    }

    public func validateMenuItem(_: NSMenuItem) -> Bool { isAvailable() }

    @objc func run() { perform?() }
}

@MainActor public final class HostedScenes<Content: Scene> {
    public let representation: NSHostingSceneRepresentation<Content>
    public private(set) var isInstalled = false

    public init(@SceneBuilder rootScene: () -> Content) { self.representation = NSHostingSceneRepresentation(rootScene: rootScene) }

    public var environment: EnvironmentValues { representation.environment }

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
            let title = String(localized: LocalizedStringResource.edit)
            let menu = NSMenu(title: title)
            menu.items = [
                NSMenuItem(title: String(localized: LocalizedStringResource.undo), action: #selector((any StandardEditingActions).undo(_:)), keyEquivalent: "z"),
                NSMenuItem(title: String(localized: LocalizedStringResource.redo), action: #selector((any StandardEditingActions).redo(_:)), keyEquivalent: "Z"), .separator(),
                NSMenuItem(title: String(localized: LocalizedStringResource.cut), action: #selector(NSText.cut(_:)), keyEquivalent: "x"),
                NSMenuItem(title: String(localized: LocalizedStringResource.copy), action: #selector(NSText.copy(_:)), keyEquivalent: "c"),
                NSMenuItem(title: String(localized: LocalizedStringResource.paste), action: #selector(NSText.paste(_:)), keyEquivalent: "v"),
                NSMenuItem(title: String(localized: LocalizedStringResource.delete), action: #selector(NSText.delete(_:)), keyEquivalent: ""),
                NSMenuItem(title: String(localized: LocalizedStringResource.selectAll), action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
            ]
            addItem(withTitle: title, action: nil, keyEquivalent: "").submenu = menu
        }
    }
}

extension NSApplication {
    @MainActor func installEditMenu() {
        switch mainMenu {
        case let menu?: menu.installEditMenu()
        case nil:
            let menu = NSMenu()
            menu.installEditMenu()
            mainMenu = menu
        }
    }
}
