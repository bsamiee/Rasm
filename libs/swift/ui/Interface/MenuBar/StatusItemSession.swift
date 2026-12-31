internal import Algorithms
public import AppKit
internal import CoreGraphics
internal import MemberwiseInit
internal import Observation
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

@MainActor protocol StatusItemPanel: AnyObject {
    var profile: PanelProfile { get }
    var isPresented: Bool { get }
    var isPinned: Bool { get }
    var theme: Theme { get }
    var overlays: OverlayController { get }
    var panelWindow: SurfacePanelWindow? { get }
    var onPresentationChanged: (@MainActor (Bool) -> Void)? { get set }
    var didChangePin: (@MainActor (Bool) -> Void)? { get set }
    var ignoresOutsideClick: (@MainActor (NSEvent) -> Bool)? { get set }

    func prepare(below control: @escaping @MainActor () -> NSControl?)
    func show(pressedAt point: CGPoint?, input: FocusInputEvent?)
    @discardableResult func refit(pressedAt point: CGPoint?) -> CGRect?
    func dismiss(reason: DismissReason, animated: Bool)
}

@objc private protocol ExpandedInterfaceSessionBeginning { @objc(_beginExpandedInterfaceSession:) optional func beginExpandedInterfaceSession(eventTimestamp: TimeInterval) }

@MainActor @Observable public final class StatusItemSession {
    @MainActor public struct Primary {
        fileprivate enum Kind {
            case panel(any StatusItemPanel)
            case menu(NSMenu)
            case action(@MainActor () -> Void)
        }

        fileprivate let kind: Kind

        public static func panel(_ panel: SurfacePanel<some View>) -> Self { Self(kind: .panel(panel)) }
        public static func menu(_ menu: NSMenu) -> Self { Self(kind: .menu(menu)) }
        public static func action(_ perform: @escaping @MainActor () -> Void) -> Self { Self(kind: .action(perform)) }
    }

    private struct TrackedMenu {
        enum Role { case primary, context }

        let menu: NSMenu
        let role: Role
    }

    public var isEnabled = true {
        didSet {
            switch isEnabled {
            case oldValue: ()
            default: applyEnabledState()
            }
        }
    }

    public var behavior: NSStatusItem.Behavior = [] { didSet { installation?.item.behavior = behavior } }
    public var renderingMode: Image.TemplateRenderingMode = .template { didSet { drawLabel() } }
    public var contextMenu: NSMenu? { didSet { updateAccessibilityActions() } }

    private var installation: StatusItemInstallation?
    private var itemIsVisible: Bool?
    private var tracked: [TrackedMenu] = []
    private let autosaveName: String
    private let targetLength: CGFloat
    private let defaults: UserDefaults
    private let primary: Primary.Kind
    private let description: @MainActor () -> StatusItemDescription
    private let label: (image: @MainActor (_ height: CGFloat?, Image.TemplateRenderingMode) -> NSImage?, changes: @MainActor () -> AsyncStream<Void>)
    private let responder = StatusItemResponder()

    @ObservationIgnored private var delivered: StatusItemPress?
    @ObservationIgnored private var requestedInput: FocusInputEvent?
    @ObservationIgnored private var expanding: NSStatusItemExpandedInterfaceSession?
    @ObservationIgnored private var showing: StatusItemShowing?
    @ObservationIgnored private var closedAt: ContinuousClock.Instant?
    @ObservationIgnored private var poppingMenu: NSMenu?

    public init(
        autosaveName: String, opening primary: Primary, contextMenu: NSMenu? = nil, length: CGFloat = NSStatusItem.variableLength, renderingMode: Image.TemplateRenderingMode = .template,
        defaults: UserDefaults = .standard, describing description: @escaping @MainActor () -> StatusItemDescription = { StatusItemDescription() }, @ContentBuilder label: @escaping () -> some View
    ) {
        self.autosaveName = autosaveName
        self.primary = primary.kind
        self.contextMenu = contextMenu
        targetLength = length
        self.renderingMode = renderingMode
        self.defaults = defaults
        self.description = description
        let renderer = StatusItemLabelRenderer(label)
        self.label = ({ height, mode in renderer.image(height: height, renderingMode: mode) }, { renderer.changes() })
        responder.session = self
        panel?.onPresentationChanged = { [weak self] isShown in self?.panelChanged(isShown: isShown) }
        panel?.didChangePin = { [weak self] isPinned in self?.panelChanged(isPinned: isPinned) }
        panel?.ignoresOutsideClick = { [weak self] event in self?.installation?.contains(event) == true }
    }

    isolated deinit { tearDownSession() }

    public var isVisible: Bool {
        get { itemIsVisible ?? true }
        set {
            itemIsVisible = newValue
            installation?.item.isVisible = newValue
        }
    }

    public var isPresented: Bool {
        get {
            switch primary {
            case .panel(let panel): panel.isPresented
            case .menu: tracked.contains { $0.role == .primary }
            case .action: false
            }
        }
        set {
            switch (primary, newValue) {
            case (_, isPresented), (.action, _): ()
            case (.panel, true): openSession(NSWorkspace.shared.isVoiceOverEnabled ? .accessibilityFocus : .reset)
            case (.panel(let panel), false): panel.dismiss(reason: .programmatic, animated: true)
            case (.menu, true): installation?.button?.performClick(nil)
            case (.menu, false): cancelMenus { $0.role == .primary }
            }
        }
    }

    public var isMenuTracking: Bool { !tracked.isEmpty }

    public var placement: StatusItemPlacement {
        StatusItemPlacement(isVisible: installation?.item.isVisible, frame: installation?.frame, menuBars: NSScreen.screens.map(PanelPlacementResolver.statusBand))
    }

    private var panel: (any StatusItemPanel)? {
        switch primary {
        case .panel(let panel): panel
        case .menu, .action: nil
        }
    }

    // --- [INSTALLATION]

    public func install() {
        switch installation {
        case .some: ()
        case nil: mount(NSStatusBar.system.statusItem(withLength: targetLength))
        }
    }

    public func tearDownSession() {
        let retired = installation.take()
        (delivered, requestedInput, closedAt) = (nil, nil, nil)
        retired?.stop()
        cancelMenus { _ in true }
        panel?.dismiss(reason: .closed, animated: false)
        showing.take()?.endTracking()
        switch retired?.item {
        case let item?:
            item.expandedInterfaceSession?.cancel()
            item.expandedInterfaceDelegate = nil
            item.menu = nil
            item.button?.removeTarget(responder, action: #selector(StatusItemResponder.press), for: .primaryActionTriggered)
            defaults.withPreservedStatusItem(named: autosaveName) { NSStatusBar.system.removeStatusItem(item) }
        case nil: ()
        }
    }

    private func mount(_ item: NSStatusItem) {
        let next = StatusItemInstallation(item)
        installation = next
        item.autosaveName = autosaveName
        item.behavior = behavior
        item.isVisible = itemIsVisible ?? item.isVisible
        itemIsVisible = item.isVisible
        next.followVisibility { [weak self] isVisible in self?.itemIsVisible = isVisible }
        next.followClicks { [weak self] event in self?.takesPress(event) == true ? nil : event }
        next.followMenus(
            began: { [weak self] menu in self?.track(menu) }, ended: { [weak self] menu in self?.tracked.removeAll { $0.menu === menu } }, terminating: { [weak self] in self?.tearDownSession() })
        switch primary {
        case .panel, .action: item.button?.addTarget(responder, action: #selector(StatusItemResponder.press), for: .primaryActionTriggered)
        case .menu: ()
        }
        applyEnabledState()
        drawLabel()
        next.followLabel(label.changes(), draw: { [weak self] in self?.drawLabel() }, describing: description)
        followWindow()
        panel?.prepare { [weak self] in self?.installation.flatMap { $0.item.isVisible ? $0.button : nil } }
    }

    // --- [APPEARANCE]

    public func setHighlight(_ highlighted: Bool) { installation?.button?.highlight(highlighted) }

    private func drawLabel() {
        let button = installation?.button
        button?.image = label.image(installation?.item.statusBar?.thickness, renderingMode) ?? button?.image
    }

    private func followWindow() {
        installation?.followWindow { [weak self] in
            self?.followWindow()
            self?.drawLabel()
            self?.panel?.refit(pressedAt: nil)
        }
    }

    // --- [PRESS]

    private func takesPress(_ event: NSEvent) -> Bool {
        delivered = installation?.contains(event) == true ? StatusItemPress(event) : nil
        switch delivered?.kind {
        case .context? where popUp(contextMenu, from: installation): return true
        case .context?, .primary?, nil:
            closePanel(for: event)
            return false
        }
    }

    private func closePanel(for event: NSEvent) {
        switch StatusItemPress(event)?.kind {
        case .primary? where showing?.interface != nil && installation?.contains(event) == true:
            closedAt = .now
            panel?.dismiss(reason: .programmatic, animated: true)
        case .primary?, .context?, nil: ()
        }
    }

    private func takePress() -> StatusItemPress? { delivered.take() ?? StatusItemPress(NSApp.currentEvent) }

    fileprivate func activate() {
        let isPointed = NSApp.currentEvent.map { event in [.leftMouseDown, .leftMouseUp].contains(event.type) } == true
        switch primary {
        case .action(let perform) where isEnabled: perform()
        case .panel(let panel) where !isPointed && panel.isPresented: panel.dismiss(reason: .programmatic, animated: true)
        case .panel where !isPointed: openSession(.accessibilityFocus)
        case .action, .menu, .panel: ()
        }
    }

    // --- [PANEL]

    private func openSession(_ input: FocusInputEvent) {
        let item = panel != nil && isEnabled && !isPresented ? installation?.item : nil
        requestedInput = item == nil ? nil : input
        (item as AnyObject?)?.beginExpandedInterfaceSession?(eventTimestamp: .greatestFiniteMagnitude)
        switch requestedInput.take() {
        case let pending?: present(pending)
        case nil: ()
        }
    }

    private func present(_ input: FocusInputEvent, pressedAt point: CGPoint? = nil, expanding interface: NSStatusItemExpandedInterfaceSession? = nil) {
        switch panel {
        case let panel? where installation != nil && isEnabled && !isPresented:
            followWindow()
            expanding = interface
            panel.show(pressedAt: point, input: input)
            expanding.take()?.cancel()
        case .some, nil: interface?.cancel()
        }
    }

    fileprivate func begin(_ interface: NSStatusItemExpandedInterfaceSession, of item: NSStatusItem) {
        let requested = requestedInput.take()
        let press = requested == nil ? takePress() : nil
        let answer = SessionAnswer(
            isPresented: isPresented, sinceChange: closedAt.take().map { $0.duration(to: .now) }, pressLength: .seconds(NSEvent.doubleClickInterval),
            opensContextMenu: contextMenu != nil && press?.kind == .context)
        switch answer {
        case _ where installation?.item !== item || !isEnabled || item.expandedInterfaceSession !== interface: interface.cancel()
        case .open:
            let input = requested ?? press.map { _ in .pointerDown } ?? (NSWorkspace.shared.isVoiceOverEnabled ? .accessibilityFocus : .keyDown)
            present(input, pressedAt: press?.point, expanding: interface)
        case .close where press == nil && showing?.interface == nil && panel?.isPinned == false: showing?.adopt(interface)
        case .close:
            panel?.dismiss(reason: .programmatic, animated: true)
            interface.cancel()
        case .contextMenu:
            interface.cancel()
            installation?.popUpLater { [weak self, weak installation, weak menu = contextMenu] in self?.popUp(menu, from: installation) }
        case .keep where isPresented: ()
        case .keep: interface.cancel()
        }
    }

    fileprivate func end(of item: NSStatusItem, animated: Bool) {
        switch (showing?.interface, panel) {
        case (.some, let panel?) where installation?.item === item && item.expandedInterfaceSession == nil && !panel.isPinned: panel.dismiss(reason: .programmatic, animated: animated)
        case (_, _): ()
        }
    }

    private func dismissUnpinnedPanel() {
        switch panel {
        case let panel? where !panel.isPinned: panel.dismiss(reason: .programmatic, animated: false)
        case .some, nil: ()
        }
    }

    private func panelChanged(isShown: Bool) {
        let ended = showing.take()
        ended?.endTracking()
        setHighlight(isShown)
        switch (isShown, panel?.overlays) {
        case (true, _):
            let next = StatusItemShowing(in: panel?.panelWindow, expanding: expanding.take())
            showing = next
            next.follow { [weak self] event in
                self?.closePanel(for: event)
            } escape: { [weak self, weak next] window, event in
                window.handleMonitoredEscape(event) { self?.consumesEscape(in: next) == true }
            }
        case (false, let controller?) where controller.hostWindow == nil || controller.hostWindow === ended?.window: controller.dismiss(animated: false)
        case (false, _): ()
        }
    }

    private func consumesEscape(in current: StatusItemShowing?) -> Bool {
        let isCurrent = current != nil && showing === current && installation?.item.expandedInterfaceSession === current?.interface && panel?.panelWindow === current?.window
        return isCurrent && panel?.isPresented == true && panel?.isPinned == false && panel?.profile.dismissal.consumesUnhandledEscape == true
    }

    private func panelChanged(isPinned: Bool) {
        setHighlight(isPresented && !isPinned)
        switch showing {
        case let showing? where isPinned: showing.endTracking()
        case .some, nil: ()
        }
    }

    // --- [BUTTON]

    private func applyEnabledState() {
        let item = installation?.item
        let (isPanel, menu): (Bool, NSMenu?) =
            switch primary {
            case .panel: (true, nil)
            case .menu(let menu): (false, menu)
            case .action: (false, nil)
            }
        item?.expandedInterfaceDelegate = isEnabled && isPanel ? responder : nil
        item?.menu = isEnabled ? menu : nil
        item?.button?.isEnabled = isEnabled
        updateAccessibilityActions()
        switch item {
        case .some where !isEnabled: withdraw()
        case .some, nil: ()
        }
    }

    private func withdraw() {
        delivered = nil
        cancelMenus { _ in true }
        panel?.dismiss(reason: .programmatic, animated: false)
    }

    private func updateAccessibilityActions() {
        let title = String(localized: LocalizedStringResource.showMenu)
        let action = NSAccessibilityCustomAction(name: title) { [weak self] in MainActor.assumeIsolated { self?.popUp(self?.contextMenu, from: self?.installation) == true } }
        installation?.button?.setAccessibilityCustomActions(isEnabled && contextMenu != nil ? [action] : [])
    }

    // --- [MENUS]

    private func track(_ menu: NSMenu) {
        let role: TrackedMenu.Role? = menu === poppingMenu ? .context : menu === installation?.item.menu ? .primary : nil
        tracked += role.map { [TrackedMenu(menu: menu, role: $0)] } ?? []
    }

    private func cancelMenus(where matches: (TrackedMenu) -> Bool) {
        let (kept, ended) = tracked.partitioned(by: matches)
        tracked = kept
        ended.forEach { $0.menu.cancelTracking() }
    }

    @discardableResult private func popUp(_ menu: NSMenu?, from origin: StatusItemInstallation?) -> Bool {
        switch (origin?.button, menu) {
        case (let button?, let menu?) where origin === installation && menu === contextMenu && isEnabled && (unsafe button.window) != nil:
            let offset = panel?.theme.panels.contextMenuVerticalOffset ?? PanelMetrics().contextMenuVerticalOffset
            let previous = exchange(&poppingMenu, with: menu)
            delivered = nil
            dismissUnpinnedPanel()
            defer { poppingMenu = previous }
            menu.popUp(positioning: nil, at: NSPoint(x: 0, y: button.bounds.height + offset), in: button)
            return true
        case (_, _): return false
        }
    }
}

public enum StatusItemPlacement: Hashable, Sendable {
    case removed
    case unplaced
    case placed

    init(isVisible: Bool?, frame: CGRect?, menuBars: [CGRect]) {
        self =
            switch (isVisible, frame) {
            case (nil, _), (false?, _): .removed
            case (true?, let frame?) where !frame.isEmpty && menuBars.contains { $0.intersects(frame) }: .placed
            case (true?, _): .unplaced
            }
    }
}

@MemberwiseInit(.public) public struct StatusItemDescription: Equatable, Sendable {
    public var name: LocalizedStringResource? = nil
    public var value: LocalizedStringResource? = nil
    public var help: LocalizedStringResource? = nil
}

@MainActor private final class StatusItemResponder: NSObject, @MainActor NSStatusItemExpandedInterfaceDelegate {
    weak var session: StatusItemSession?

    @objc func press() { session?.activate() }

    func statusItem(_ item: NSStatusItem, didBegin interface: NSStatusItemExpandedInterfaceSession) { session?.begin(interface, of: item) }

    func statusItemDidEndExpandedInterfaceSession(_ item: NSStatusItem, animated: Bool) { session?.end(of: item, animated: animated) }
}

@MainActor private final class StatusItemShowing {
    let window: SurfacePanelWindow?
    private(set) var interface: NSStatusItemExpandedInterfaceSession?
    private var monitors: [EventMonitor] = []

    init(in window: SurfacePanelWindow?, expanding interface: NSStatusItemExpandedInterfaceSession?) { (self.window, self.interface) = (window, interface) }

    func adopt(_ late: NSStatusItemExpandedInterfaceSession) { interface = interface ?? late }

    func follow(clicks: @escaping @MainActor (NSEvent) -> Void, escape: @escaping @MainActor (SurfacePanelWindow, NSEvent) -> Bool) {
        let opened = ProcessInfo.processInfo.systemUptime
        let keys = EventMonitor.local(matching: .keyDown) { [weak window] event in
            window.map { window in EventMonitor.isEscape(event, in: window, since: opened) && escape(window, event) } == true ? nil : event
        }
        monitors = [.global(matching: .leftMouseDown, clicks), keys]
    }

    func endTracking() {
        monitors = []
        interface.take()?.cancel()
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension SurfacePanel: StatusItemPanel {}

extension UserDefaults {
    func withPreservedStatusItem(named name: String, _ remove: () -> Void) {
        let keys = ["Visible", "VisibleCC", "Preferred Position"].map { "NSStatusItem \($0) \(name)" }
        let preferences = keys.compactMap { key in object(forKey: key).map { (key, $0) } }
        remove()
        preferences.forEach { key, value in set(value, forKey: key) }
    }
}
