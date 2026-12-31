public import AppKit
internal import Observation
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

@objc private protocol StandardEditingActions {
    func undo(_ sender: Any?)
    func redo(_ sender: Any?)
}

@MainActor private protocol HostedMenuRow: AnyObject { func synchronize(highlighted: Bool?) }

@MainActor public final class InteractiveStatusMenu: NSMenu, nonisolated NSMenuDelegate {
    private struct Tracking { var replay: (() -> Void)? }

    public var onKeyEquivalent: (@MainActor (NSEvent) -> Bool)?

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
        let previous = exchange(&highlightedRow, with: next)
        next?.synchronize(highlighted: true)
        switch previous {
        case let previous? where previous !== next: previous.synchronize(highlighted: false)
        default: ()
        }
    }

    public func menuHasKeyEquivalent(_: NSMenu, for event: NSEvent, target: AutoreleasingUnsafeMutablePointer<AnyObject?>, action: UnsafeMutablePointer<Selector?>) -> Bool {
        unsafe target.pointee = nil
        unsafe action.pointee = nil
        return onKeyEquivalent?(event) == true
    }

    public func repostEvent(_ event: NSEvent, into window: NSWindow? = nil) {
        let replay = (window ?? event.window).map { target in
            { [weak target] in
                _ = Task { @MainActor in
                    switch target {
                    case let window? where window.isVisible: window.sendEvent(event)
                    case .some, nil: ()
                    }
                }
            }
        }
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
        view = HostedMenuCardRow(item: self, width: width, label: label(), accessory: accessory())
    }

    public func validateMenuItem(_: NSMenuItem) -> Bool { isAvailable() }

    @objc func run() {
        switch perform {
        case let perform? where isAvailable(): perform()
        default: ()
        }
    }
}

@MainActor public final class HostedScenes<Content: Scene> {
    public let representation: NSHostingSceneRepresentation<Content>
    private weak var host: NSApplication?

    public init(@SceneBuilder rootScene: () -> Content) { representation = NSHostingSceneRepresentation(rootScene: rootScene) }

    public var environment: EnvironmentValues { representation.environment }
    public var isInstalled: Bool { host != nil }

    public func install(into application: NSApplication = .shared) {
        switch host {
        case .some: ()
        case nil:
            host = application
            application.addSceneRepresentation(representation)
        }
    }
}

private final class HostedMenuCardRow<Label: View, Accessory: View>: NSHostingView<HostedMenuCardContent<Label, Accessory>>, HostedMenuRow {
    private weak var item: NSMenuItem?

    required init(rootView: HostedMenuCardContent<Label, Accessory>) {
        super.init(rootView: rootView)
        safeAreaRegions = []
        autoresizingMask = [.width]
        rootView.state.resize = { [weak self] height in self?.fitHeight(height) }
    }

    required init?(coder _: NSCoder) { nil }

    convenience init(item: NSMenuItem, width: CGFloat?, label: Label, accessory: Accessory) {
        self.init(rootView: HostedMenuCardContent(label: label, accessory: accessory, width: width?.positiveFinite))
        self.item = item
        synchronize(highlighted: item.isHighlighted)
        let fitting = fittingSize
        setFrameSize(NSSize(width: rootView.state.width ?? fitting.width, height: fitting.height))
    }

    // --- [MOUNTING]

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        switch (item, newSize.width.positiveFinite) {
        case (.some, let width?) where rootView.state.width != width: rootView.state.width = width
        default: ()
        }
    }

    private func fitHeight(_ height: CGFloat) {
        switch height.positiveFinite {
        case let height? where height != frame.height: setFrameSize(NSSize(width: frame.width, height: height))
        default: ()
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
            case (nil, let menu as InteractiveStatusMenu) where menu.delegate === menu: rootView.state.isHighlighted
            default: unsafe window != nil && item?.isHighlighted == true
            }
        let font = menu?.font ?? .menuFont(ofSize: 0)
        let isHighlighted = item?.isEnabled == true && requested
        let content = rootView.state
        let current = (content.title, content.font, content.isEnabled, content.isHighlighted, content.activate != nil)
        switch item {
        case let item? where current != (item.title, font, item.isEnabled, isHighlighted, item.action != nil):
            content.title = item.title
            content.font = font
            content.isEnabled = item.isEnabled
            content.isHighlighted = isHighlighted
            content.activate = item.action.map { _ in { [weak self] in self?.performItemAction() } }
        default: ()
        }
    }

    // --- [ACTIVATION]

    override func acceptsFirstMouse(for _: NSEvent?) -> Bool { true }

    private func performItemAction() {
        switch (item, item?.action, unsafe item?.menu) {
        case (let item?, _, _) where !item.isEnabled || item.isHiddenOrHasHiddenAncestor: ()
        case (let item?, .some, let menu?):
            menu.cancelTracking()
            perform(item, in: menu)
        case (let item?, let action?, nil): _ = NSApplication.shared.sendAction(action, to: item.target, from: item)
        case (nil, _, _), (_, nil, _): ()
        }
    }

    private func perform(_ item: NSMenuItem, in menu: NSMenu) {
        let isEligible = item.isEnabled && !item.isHiddenOrHasHiddenAncestor && item.action != nil && (item as? StatusMenuItem)?.validateMenuItem(item) != false
        switch menu.index(of: item) {
        case let index where index >= 0 && isEligible: menu.performActionForItem(at: index)
        default: ()
        }
    }
}

@available(*, unavailable) extension HostedMenuCardRow: Sendable {}

private struct HostedMenuCardContent<Label: View, Accessory: View>: View {
    @Environment(\.theme.radii.control) private var radius

    let label: Label
    let accessory: Accessory
    let state: State

    @MainActor @Observable final class State {
        var title = ""
        var font = NSFont.menuFont(ofSize: 0)
        var width: CGFloat?
        var isEnabled = true
        var isHighlighted = false
        var activate: (() -> Void)?
        var resize: ((CGFloat) -> Void)?
    }

    init(label: Label, accessory: Accessory, width: CGFloat?) {
        (self.label, self.accessory, state) = (label, accessory, State())
        state.width = width
    }

    var body: some View {
        HStack {
            switch state.activate {
            case let activate?:
                Button(action: activate) { label.frame(maxWidth: .infinity, alignment: .leading).contentShape(.rect) }.buttonStyle(.plain).disabled(!state.isEnabled).accessibilityLabel(
                    Text(state.title))
            case nil: label
            }
            accessory
        }.font(Font(state.font)).foregroundStyle(state.isHighlighted ? Color(nsColor: .selectedMenuItemTextColor) : .primary).frame(width: state.width, alignment: .leading).background {
            state.isHighlighted ? RoundedRectangle(cornerRadius: radius, style: .continuous).fill(.selection) : nil
        }.fixedSize(horizontal: false, vertical: true).onGeometryChange(for: CGFloat.self, of: \.size.height) { state.resize?($0) }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension NSApplication {
    @MainActor func installEditMenu() {
        let menu = mainMenu ?? NSMenu()
        menu.installEditMenu()
        switch mainMenu {
        case nil: mainMenu = menu
        case .some: ()
        }
    }
}

extension NSMenu {
    @MainActor func installEditMenu() {
        switch items.lazy.compactMap(\.submenu).flatMap(\.items).first(where: { $0.action == #selector(NSText.copy(_:)) }) {
        case .some: ()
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
