internal import Algorithms
public import AppKit
internal import AsyncAlgorithms
internal import Concurrency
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
    var inheritedScope: WindowScope? { get }
    var eventUptime: TimeInterval { get }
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
    public var contextMenu: NSMenu? {
        didSet {
            switch contextMenu {
            case _ where contextMenu === oldValue: ()
            default:
                installation?.cancelPopup()
                updateAccessibilityActions()
            }
        }
    }

    public private(set) var placement = StatusItemPlacement.removed

    private var installation: StatusItemInstallation?
    private var itemIsVisible: Bool?
    private var tracked: [TrackedMenu] = []
    private let autosaveName: String
    private let targetLength: CGFloat
    private let defaults: UserDefaults
    private let primary: Primary.Kind
    private let panel: (any StatusItemPanel)?
    private let description: @MainActor () -> StatusItemDescription
    private let theme: @MainActor () -> Theme
    private let label: (image: @MainActor (_ height: CGFloat?, Image.TemplateRenderingMode, CGFloat?) -> NSImage?, changes: @MainActor () -> AsyncStream<Void>, stop: @MainActor () -> Void)
    private let responder = StatusItemResponder()

    @ObservationIgnored private var delivered: StatusItemPress?
    @ObservationIgnored private var requestedInput: FocusInputEvent?
    @ObservationIgnored private var expanding: NSStatusItemExpandedInterfaceSession?
    @ObservationIgnored private var showing: StatusItemShowing?
    @ObservationIgnored private var poppingMenu: NSMenu?

    public init(
        autosaveName: String, opening primary: Primary, contextMenu: NSMenu? = nil, length: CGFloat = NSStatusItem.variableLength, renderingMode: Image.TemplateRenderingMode = .template,
        defaults: UserDefaults = .standard, theme: @escaping @MainActor () -> Theme = { .system },
        describing description: @escaping @MainActor () -> StatusItemDescription = { StatusItemDescription() }, @ContentBuilder label: @escaping () -> some View
    ) {
        self.autosaveName = autosaveName
        self.primary = primary.kind
        self.contextMenu = contextMenu
        targetLength = length
        self.renderingMode = renderingMode
        self.defaults = defaults
        self.description = description
        let attached: (any StatusItemPanel)? =
            switch primary.kind {
            case .panel(let panel): panel
            case .action, .menu: nil
            }
        panel = attached
        let currentTheme = { @MainActor in attached?.inheritedScope?.theme ?? attached?.theme ?? theme() }
        self.theme = currentTheme
        let renderer = StatusItemLabelRenderer(scope: { attached?.inheritedScope }, { label().environment(\.theme, currentTheme()) })
        self.label = ({ height, mode, scale in renderer.image(height: height, renderingMode: mode, scale: scale) }, renderer.changes, renderer.stop)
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

    // --- [INSTALLATION]

    public func install() {
        switch installation {
        case .some: ()
        case nil: mount(NSStatusBar.system.statusItem(withLength: targetLength))
        }
    }

    public func tearDownSession() {
        let retired = installation.take()
        (delivered, requestedInput, placement) = (nil, nil, .removed)
        retired?.stop()
        label.stop()
        cancelMenus { _ in true }
        expanding.take()?.cancel()
        panel?.dismiss(reason: .closed, animated: false)
        showing.take()?.endTracking()
        switch retired?.item {
        case let item?:
            item.expandedInterfaceSession?.cancel()
            item.expandedInterfaceDelegate = nil
            item.menu = nil
            item.button?.setAccessibilityCustomActions([])
            item.button?.removeTarget(responder, action: #selector(StatusItemResponder.press), for: .primaryActionTriggered)
            defaults.withPreservedStatusItem(named: autosaveName) { NSStatusBar.system.removeStatusItem(item) }
        case nil: ()
        }
    }

    private func mount(_ item: NSStatusItem) {
        let next = StatusItemInstallation(item)
        let current = { @MainActor [weak self, weak next] in next != nil && self?.installation === next ? self : nil }
        installation = next
        item.autosaveName = autosaveName
        item.behavior = behavior
        item.isVisible = itemIsVisible ?? item.isVisible
        itemIsVisible = item.isVisible
        next.followVisibility { isVisible in
            current()?.itemIsVisible = isVisible
            current()?.followWindow()
            current()?.panel?.refit(pressedAt: nil)
        }
        next.followClicks { event in current()?.takesPress(event) == true ? nil : event }
        next.followMenus(began: { menu in current()?.track(menu) }, ended: { menu in current()?.tracked.removeAll { $0.menu === menu } }, terminating: { current()?.tearDownSession() })
        switch primary {
        case .panel, .action: item.button?.addTarget(responder, action: #selector(StatusItemResponder.press), for: .primaryActionTriggered)
        case .menu: ()
        }
        applyEnabledState()
        next.followLabel(label.changes(), draw: { current()?.drawLabel() }, describing: description)
        followWindow()
        panel?.prepare { current()?.installation.flatMap { $0.item.isVisible ? $0.button : nil } }
    }

    // --- [APPEARANCE]

    public func setHighlight(_ highlighted: Bool) { installation?.button?.highlight(highlighted) }

    private func drawLabel() {
        switch installation {
        case let source?:
            let image = label.image(source.item.statusBar?.thickness, renderingMode, source.scale)
            switch image {
            case let image? where source === installation: source.button?.image = image
            case .some, nil: ()
            }
        case nil: ()
        }
    }

    private func followWindow() {
        placement = StatusItemPlacement(isVisible: installation?.item.isVisible, frame: installation?.frame, menuBars: NSScreen.screens.map(PanelPlacementResolver.statusBand))
        installation?.followWindow(draw: drawLabel) { [weak self] in
            self?.followWindow()
            self?.panel?.refit(pressedAt: nil)
        }
    }

    // --- [PRESS]

    private func takesPress(_ event: NSEvent) -> Bool {
        delivered = isEnabled && event.type != .keyDown && installation?.contains(event) == true ? StatusItemPress(event) : nil
        switch delivered?.kind {
        case .context? where popUp(contextMenu, from: installation): return true
        case .primary? where showing?.interface != nil:
            delivered?.closedAt = panel?.eventUptime
            panel?.dismiss(reason: .programmatic, animated: true)
            return false
        case .context?, .primary?, nil: return false
        }
    }

    fileprivate func activate() {
        let isPointed = NSApp.currentEvent.map { event in [.leftMouseDown, .leftMouseUp].contains(event.type) } == true
        switch primary {
        case _ where !isEnabled || installation == nil: ()
        case .action(let perform): perform()
        case .panel where installation?.item.expandedInterfaceSession != nil: ()
        case .panel(let panel) where !isPointed && panel.isPresented: panel.dismiss(reason: .programmatic, animated: true)
        case .panel where !isPointed: openSession(.accessibilityFocus)
        case .menu, .panel: ()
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
        switch installation?.item {
        case let active? where active !== item || !isEnabled || item.expandedInterfaceSession !== interface: interface.cancel()
        case .some where showing?.interface === interface: ()
        case .some: answer(interface)
        case nil: interface.cancel()
        }
    }

    private func answer(_ interface: NSStatusItemExpandedInterfaceSession) {
        let requested = requestedInput.take()
        let press = delivered.take().flatMap { requested == nil && $0.event === NSApp.currentEvent ? $0 : nil }
        let elapsed: Duration? = press?.closedAt.flatMap { closed in panel.map { .seconds($0.eventUptime - closed) } }
        let answer = SessionAnswer(isPresented: isPresented, sinceChange: elapsed, pressLength: .seconds(NSEvent.doubleClickInterval), opensContextMenu: contextMenu != nil && press?.kind == .context)
        switch answer {
        case .open:
            let input = requested ?? press.map { _ in .pointerDown } ?? (NSWorkspace.shared.isVoiceOverEnabled ? .accessibilityFocus : .keyDown)
            present(input, pressedAt: press?.point, expanding: interface)
        case .close where press == nil && showing?.interface == nil && panel?.isPinned == false: showing?.adopt(interface)
        case .close:
            panel?.dismiss(reason: .programmatic, animated: true)
            interface.cancel()
        case .contextMenu:
            interface.cancel()
            popUp(contextMenu, from: installation)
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
        case (true, _) where installation != nil:
            let next = StatusItemShowing(in: panel?.panelWindow, expanding: expanding.take())
            showing = next
            next.follow(since: panel?.eventUptime ?? 0) { [weak self, weak next] event in
                switch self?.showing {
                case let current? where current === next: _ = self?.takesPress(event)
                case .some, nil: ()
                }
            } escape: { [weak self, weak next] window, event in
                let interface = next?.interface
                return window.handleMonitoredEscape(event) { next?.interface === interface && self?.consumesEscape(in: next) == true }
            }
        case (false, let controller?) where controller.hostWindow == nil || controller.hostWindow === ended?.window: controller.dismiss(animated: false)
        case (true, _), (false, _): ()
        }
    }

    private func consumesEscape(in current: StatusItemShowing?) -> Bool {
        let isCurrent =
            current != nil && installation != nil && isEnabled && showing === current && installation?.item.expandedInterfaceSession === current?.interface && panel?.panelWindow === current?.window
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
        item?.expandedInterfaceDelegate = isEnabled && panel != nil ? responder : nil
        item?.menu =
            switch primary {
            case .menu(let menu) where isEnabled: menu
            case .panel, .menu, .action: nil
            }
        item?.button?.isEnabled = isEnabled
        updateAccessibilityActions()
        switch item {
        case .some where !isEnabled: withdraw()
        case .some, nil: ()
        }
    }

    private func withdraw() {
        (delivered, requestedInput) = (nil, nil)
        installation?.cancelPopup()
        cancelMenus { _ in true }
        panel?.dismiss(reason: .programmatic, animated: false)
        installation?.item.expandedInterfaceSession?.cancel()
    }

    private func updateAccessibilityActions() {
        let title = String(localized: LocalizedStringResource.showMenu)
        let action = NSAccessibilityCustomAction(name: title) { [weak self, weak installation, weak menu = contextMenu] in MainActor.assumeIsolated { self?.popUp(menu, from: installation) == true } }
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
        switch (origin, menu) {
        case (let origin?, let menu?) where origin === installation && menu === contextMenu && isEnabled && (unsafe origin.button?.window) != nil:
            delivered = nil
            dismissUnpinnedPanel()
            origin.popUpLater { [weak self, weak origin, weak menu] in
                switch (self, origin?.button, menu) {
                case (let session?, let button?, let menu?) where session.installation === origin && session.isEnabled && menu === session.contextMenu && (unsafe button.window) != nil:
                    let previous = exchange(&session.poppingMenu, with: menu)
                    defer { session.poppingMenu = previous }
                    menu.popUp(positioning: nil, at: NSPoint(x: button.bounds.minX, y: button.bounds.maxY + session.theme().panels.contextMenuVerticalOffset), in: button)
                default: ()
                }
            }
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

    func follow(since opened: TimeInterval, clicks: @escaping @MainActor (NSEvent) -> Void, escape: @escaping @MainActor (SurfacePanelWindow, NSEvent) -> Bool) {
        monitors =
            [.global(matching: .leftMouseDown, clicks)]
            + (window.map { window in [EventMonitor.escape(in: window, since: opened) { [weak window] event in window.map { escape($0, event) } == true }] } ?? [])
    }

    func endTracking() {
        monitors = []
        interface.take()?.cancel()
    }
}

private struct StatusItemPress {
    enum Kind { case primary, context }

    let event: NSEvent
    let kind: Kind
    let point: CGPoint
    var closedAt: TimeInterval?

    @MainActor init?(_ event: NSEvent) {
        switch event.type {
        case .leftMouseDown, .rightMouseDown, .otherMouseDown:
            let isPrimary = event.type == .leftMouseDown && (!event.modifierFlags.contains(.control) || event.modifierFlags.contains(.command))
            (self.event, kind, point) = (event, isPrimary ? .primary : .context, event.screenLocation)
        default: return nil
        }
    }
}

enum SessionAnswer: Equatable {
    case open
    case close
    case contextMenu
    case keep

    init(isPresented: Bool, sinceChange elapsed: Duration?, pressLength: Duration, opensContextMenu: Bool = false) {
        self =
            switch (opensContextMenu, isPresented, elapsed) {
            case (true, _, _): .contextMenu
            case (false, _, let elapsed?) where elapsed < pressLength: .keep
            case (false, true, _): .close
            case (false, false, _): .open
            }
    }
}

@MainActor private final class StatusItemInstallation {
    let item: NSStatusItem
    private var visibility: NSKeyValueObservation?
    private var window: WindowObservation?
    private var frameChange: NotificationCenter.ObservationToken?
    private var scaleAndThickness: (CGFloat, CGFloat)?
    var scale: CGFloat? { (unsafe button?.window)?.backingScaleFactor }
    private var clicks: EventMonitor?
    private var tokens: [NotificationCenter.ObservationToken] = []
    private var updates: [Task<Void, Never>] = []
    private var popup: Task<Void, any Error>? { didSet { oldValue?.cancel() } }
    private var described: StatusItemDescription?

    init(_ item: NSStatusItem) { self.item = item }

    isolated deinit { stop() }

    var button: NSStatusBarButton? { item.button }

    var frame: CGRect? { button.flatMap { button in (unsafe button.window).map { window in window.convertToScreen(button.convert(button.bounds, to: nil)) } } }

    func contains(_ event: NSEvent) -> Bool {
        let window = unsafe button?.window
        return event.window == nil ? frame?.contains(event.screenLocation) == true : event.window === window
    }

    func followVisibility(_ changed: @escaping @MainActor (Bool) -> Void) {
        visibility = item.observe(\.isVisible, options: [.new]) { [weak self] _, _ in MainActor.assumeIsolated { changed(self?.item.isVisible == true) } }
    }

    func followWindow(draw: () -> Void, _ moved: @escaping @MainActor () -> Void) {
        let current = unsafe button?.window
        let dimensions = (scale ?? 0, item.statusBar?.thickness ?? 0)
        switch scaleAndThickness {
        case let current? where current == dimensions: ()
        default:
            scaleAndThickness = dimensions
            draw()
        }
        frameChange =
            frameChange
            ?? button.map { button in
                button.postsFrameChangedNotifications = true
                return NotificationCenter.default.addObserver(of: button as NSView, for: NSView.FrameDidChangeMessage.self) { _ in moved() }
            }
        window =
            window?.observer.window === current
            ? window
            : current.map { window in
                WindowObservation(for: window) { event, _ in
                    switch event {
                    case .moved, .resized, .changedScreen, .changedBackingProperties, .screenParametersChanged: moved()
                    default: ()
                    }
                }
            }
    }

    func followClicks(_ handle: @escaping @MainActor (NSEvent) -> NSEvent?) { clicks = .local(matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown, .keyDown], handle) }

    func followMenus(began: @escaping @MainActor (NSMenu) -> Void, ended: @escaping @MainActor (NSMenu) -> Void, terminating: @escaping @MainActor () -> Void) {
        let center = NotificationCenter.default
        tokens = [
            center.addObserver(for: NSMenu.DidBeginTrackingMessage.self) { message in began(message.menu) },
            center.addObserver(for: NSMenu.DidEndTrackingMessage.self) { message in ended(message.menu) },
            center.addObserver(of: NSApplication.shared, for: NSApplication.WillTerminateMessage.self) { _ in terminating() }
        ]
    }

    func followLabel(_ redraws: AsyncStream<Void>, draw: @escaping @MainActor () -> Void, describing description: @escaping @MainActor () -> StatusItemDescription) {
        let workspace = NSWorkspace.shared
        tokens += [
            NotificationCenter.default.addObserver(of: Locale.self, for: .currentLocaleDidChange) { [weak self] _ in
                draw()
                switch self?.described {
                case let description?: self?.describe(description)
                case nil: ()
                }
            }, workspace.notificationCenter.addObserver(of: workspace, for: .accessibilityDisplayOptionsDidChange) { _ in draw() }
        ]
        let descriptions = Observations(description)
        updates = [
            Task { @MainActor in await redraws.prefix { _ in !Task.isCancelled }.forEach { _ in draw() } },
            Task { @MainActor [weak self] in await descriptions.removeDuplicates().prefix { _ in !Task.isCancelled }.forEach { description in self?.describe(description) } }
        ]
    }

    func cancelPopup() { popup = nil }

    func popUpLater(_ perform: @escaping @MainActor () -> Void) {
        popup = Task { @MainActor in
            try Task.checkCancellation()
            perform()
        }
    }

    private func describe(_ description: StatusItemDescription) {
        let previous = exchange(&described, with: description)
        let value = description.value.map { String(localized: $0) }
        button?.toolTip = description.help.map { String(localized: $0) }
        button?.setAccessibilityLabel(description.name.map { String(localized: $0) })
        button?.setAccessibilityValue(value)
        switch (button, previous) {
        case (let button?, let previous?) where previous.value.map({ String(localized: $0) }) != value: NSAccessibility.post(element: button, notification: .valueChanged)
        case (_, _): ()
        }
    }

    func stop() {
        exchange(&updates, with: []).forEach { $0.cancel() }
        (visibility, window, frameChange, clicks, tokens, popup) = (nil, nil, nil, nil, [], nil)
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
