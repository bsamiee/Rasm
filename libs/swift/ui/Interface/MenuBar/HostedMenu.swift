public import AppKit
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

@objc private protocol StandardEditingActions {
    func undo(_ sender: Any?)
    func redo(_ sender: Any?)
}

@MainActor private protocol HostedMenuRow: AnyObject { func synchronize(highlighted: Bool?) }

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

    // --- [MOUNTING]

    func replant(into item: NSMenuItem, width: CGFloat? = nil) {
        switch self.item {
        case let previous? where previous !== item && previous.view === self: previous.view = nil
        default: break
        }

        self.item = item
        synchronize(highlighted: item.isHighlighted)
        let requestedWidth = width?.positiveFinite
        rootView.width = requestedWidth
        setFrameSize(NSSize(width: requestedWidth ?? fittingSize.width, height: fittingSize.height))
        switch item.view {
        case let view? where view === self: break
        default: item.view = self
        }
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        switch (item, newSize.width.positiveFinite) {
        case (.some, let width?) where rootView.width != width: rootView.width = width
        default: break
        }
    }

    private func fitHeight(_ height: CGFloat) {
        switch height.positiveFinite {
        case let height? where height != frame.height: setFrameSize(NSSize(width: frame.width, height: height))
        default: break
        }
    }

    // --- [PRESENTATION]

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        synchronize()
    }

    override func layout() {
        synchronize()
        super.layout()
    }

    func synchronize(highlighted: Bool? = nil) {
        let menu = unsafe item?.menu
        let requested =
            switch (highlighted, menu) {
            case (let highlighted?, _): highlighted
            case (nil, let menu as InteractiveStatusMenu) where menu.delegate === menu: rootView.isHighlighted
            default: unsafe window != nil && item?.isHighlighted == true
            }
        let font = menu?.font ?? .menuFont(ofSize: 0)
        let isHighlighted = item?.isEnabled == true && requested
        let current = (rootView.title, rootView.font, rootView.isEnabled, rootView.isHighlighted, rootView.activate != nil)
        switch item {
        case let item? where current != (item.title, font, item.isEnabled, isHighlighted, item.action != nil):
            var content = rootView
            content.title = item.title
            content.font = font
            content.isEnabled = item.isEnabled
            content.isHighlighted = isHighlighted
            content.activate = item.action.map { _ in { [weak self] in self?.performItemAction() } }
            rootView = content
        default: break
        }
    }

    // --- [ACTIVATION]

    override func acceptsFirstMouse(for _: NSEvent?) -> Bool { true }

    private func performItemAction() {
        switch (item, item?.action, unsafe item?.menu) {
        case (let item?, _, _) where !item.isEnabled || item.isHiddenOrHasHiddenAncestor: break
        case (let item?, .some, let menu?):
            menu.cancelTracking()
            switch menu.index(of: item) {
            case let index where index >= 0: menu.performActionForItem(at: index)
            default: break
            }
        case (let item?, let action?, nil): _ = NSApplication.shared.sendAction(action, to: item.target, from: item)
        case (nil, _, _), (_, nil, _): break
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
        let previous = exchange(&highlightedRow, with: next)
        next?.synchronize(highlighted: true)
        switch previous {
        case let previous? where previous !== next: previous.synchronize(highlighted: false)
        default: break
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
        let replay = tracking.take()?.replay
        highlightedRow.take()?.synchronize(highlighted: false)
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

    @objc func run() {
        switch perform {
        case let perform? where isAvailable(): perform()
        default: break
        }
    }
}

@MainActor public final class HostedScenes<Content: Scene> {
    public let representation: NSHostingSceneRepresentation<Content>
    private var installation: (@MainActor (NSApplication) -> Void)?

    public init(@SceneBuilder rootScene: () -> Content) {
        let representation = NSHostingSceneRepresentation(rootScene: rootScene)
        self.representation = representation
        installation = { $0.addSceneRepresentation(representation) }
    }

    public var isInstalled: Bool { installation == nil }

    public var environment: EnvironmentValues { representation.environment }

    public func install(into application: NSApplication = .shared) { installation.take()?(application) }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension NSMenu {
    @MainActor func installEditMenu() {
        switch items.lazy.compactMap(\.submenu).flatMap(\.items).first(where: { $0.action == #selector(NSText.copy(_:)) }) {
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
