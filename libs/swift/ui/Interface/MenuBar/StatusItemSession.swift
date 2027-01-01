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
    func show(pressedAt point: CGPoint?, input: FocusInputEvent?) -> Bool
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

            var panel: (any StatusItemPanel)? {
                switch self {
                case .panel(let panel): panel
                case .action, .menu: nil
                }
            }
        }

        fileprivate let kind: Kind

        public static func panel(_ panel: SurfacePanel<some View>) -> Self { Self(kind: .panel(panel)) }
        public static func menu(_ menu: NSMenu) -> Self { Self(kind: .menu(menu)) }
        public static func action(_ perform: @escaping @MainActor () -> Void) -> Self { Self(kind: .action(perform)) }
    }

    private enum Availability {
        case removed
        case withdrawn(StatusItemInstallation)
        case available(StatusItemInstallation, Primary.Kind)
    }

    private var availability: Availability {
        switch installation {
        case nil: .removed
        case let source? where isEnabled && source.item.isVisible: .available(source, primary)
        case let source?: .withdrawn(source)
        }
    }

    public var isEnabled = true { didSet { applyEnabledState() } }

    public var opensContextMenu: @MainActor (NSEvent) -> Bool = { event in event.type != .leftMouseDown || (event.modifierFlags.contains(.control) && !event.modifierFlags.contains(.command)) }

    public var behavior: NSStatusItem.Behavior = [] { didSet { installation?.item.behavior = behavior } }
    public var renderingMode: Image.TemplateRenderingMode = .template {
        didSet {
            switch renderingMode {
            case oldValue: ()
            default: drawLabel()
            }
        }
    }
    public var contextMenu: NSMenu? {
        didSet {
            switch (oldValue, contextMenu) {
            case (let previous?, let next?) where previous === next: ()
            case (nil, nil): ()
            default:
                installation?.popup = nil
                let previous = trackingContext.take()
                updateAccessibilityActions()
                previous?.cancelTrackingWithoutAnimation()
            }
        }
    }

    public private(set) var placement = StatusItemPlacement.removed

    private var installation: StatusItemInstallation?
    private var itemIsVisible: Bool?
    private var trackingPrimary: NSMenu?
    private var trackingContext: NSMenu?
    private let autosaveName: String
    private let targetLength: CGFloat
    private let defaults: UserDefaults
    private let primary: Primary.Kind
    private var panel: (any StatusItemPanel)? { primary.panel }
    private let description: @MainActor () -> StatusItemDescription
    private let theme: @MainActor () -> Theme
    private let label: any StatusItemRendering

    @ObservationIgnored private var delivered: StatusItemPress?
    @ObservationIgnored private var showing: StatusItemShowing? { didSet { installation?.watchAnchor(for: showing) } }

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
        let attached = primary.kind.panel
        let currentTheme = { @MainActor in attached?.inheritedScope?.theme ?? attached?.theme ?? theme() }
        self.theme = currentTheme
        self.label = StatusItemLabelRenderer(scope: { attached?.inheritedScope }, { label().environment(\.theme, currentTheme()) })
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
            case .menu: trackingPrimary != nil
            case .action: false
            }
        }
        set {
            switch (primary, newValue) {
            case (.panel, false) where showing != nil || isPresented: dismiss(animated: true)
            case (.panel, true): present(NSWorkspace.shared.isVoiceOverEnabled ? .accessibilityFocus : .reset)
            case (.menu, true) where isEnabled && isVisible && !isPresented: installation?.button?.performClick(nil)
            case (.menu, false): trackingPrimary.take()?.cancelTrackingWithoutAnimation()
            case (.panel, false), (.menu, true), (.action, _): ()
            }
        }
    }

    public var isMenuTracking: Bool { trackingPrimary != nil || trackingContext != nil }

    // --- [INSTALLATION]

    public func install() {
        switch installation {
        case .some: ()
        case nil: mount(NSStatusBar.system.statusItem(withLength: targetLength))
        }
    }

    public func tearDownSession() {
        let retired = installation.take()
        delivered = nil
        let previous = showing.take()
        retired?.stop()
        label.stop()
        placement = .removed
        cancelMenus()
        previous?.endTracking()
        retired?.remove(named: autosaveName, defaults: defaults)
        switch (retired, panel, installation) {
        case (.some, let panel?, nil):
            panel.onPresentationChanged = nil
            panel.didChangePin = nil
            panel.ignoresOutsideClick = nil
            panel.dismiss(reason: .closed, animated: false)
            dismissOverlays(in: panel, from: previous)
        default: ()
        }
    }

    private func mount(_ item: NSStatusItem) {
        let next = StatusItemInstallation(item)
        next.session = self
        let current = { @MainActor [weak next] in next?.session }
        installation = next
        panel?.onPresentationChanged = { isShown in current()?.panelChanged(isShown: isShown) }
        panel?.didChangePin = { _ in current()?.followPanel() }
        panel?.ignoresOutsideClick = { event in current()?.installation?.contains(event) == true }
        item.autosaveName = autosaveName
        item.behavior = behavior
        item.isVisible = itemIsVisible ?? item.isVisible
        itemIsVisible = item.isVisible
        next.followVisibility { isVisible in
            current()?.itemIsVisible = isVisible
            current()?.applyEnabledState()
            current()?.moved()
        }
        next.followClicks { event in current()?.takesPress(event) == true ? nil : event }
        next.followMenus()
        switch primary {
        case .action, .panel: item.button?.addTarget(next, action: #selector(StatusItemInstallation.press), for: .primaryActionTriggered)
        case .menu: ()
        }
        next.followLabel(label.changes(), draw: { current()?.drawLabel() }, describing: description)
        applyEnabledState()
        current()?.followWindow()
        current()?.panel?.prepare { current()?.installation.flatMap { $0.item.isVisible ? $0.button : nil } }
        switch current()?.panel {
        case let panel? where panel.isPresented && showing == nil: panelChanged(isShown: true)
        default: ()
        }
    }

    // --- [APPEARANCE]

    public func setHighlight(_ highlighted: Bool) { installation?.button?.highlight(highlighted) }

    private func drawLabel() {
        switch (installation, installation?.dimensions) {
        case (let source?, let dimensions?) where source.item.isVisible:
            let mode = renderingMode
            let image = label.image(height: dimensions.height, renderingMode: mode, scales: dimensions.scales)
            let target = installation === source && source.dimensions == dimensions && mode == renderingMode && source.item.isVisible ? source.button : nil
            target?.image = image
        default: label.suspend()
        }
    }

    fileprivate func followWindow() {
        let screens = NSScreen.screens
        placement = StatusItemPlacement(isVisible: installation?.item.isVisible, frame: installation?.frame, menuBars: screens.map(PanelPlacementResolver.statusBand))
        installation?.watchAnchor(for: showing)
        installation?.followWindow(on: screens, draw: drawLabel)
    }

    fileprivate func moved() {
        followWindow()
        panel?.refit(pressedAt: nil)
    }

    fileprivate func anchorClosed(_ button: NSStatusBarButton?, for owner: StatusItemShowing?) {
        switch (installation, button) {
        case (let source?, let button?) where source.button === button && owner === showing:
            let window = unsafe button.window
            delivered = nil
            source.popup = nil
            placement = source.item.isVisible ? .unplaced : .removed
            cancelMenus()
            switch showing {
            case let current? where current === owner && source.button === button && (unsafe button.window) === window && source.item.isVisible && panel?.isPinned == false:
                dismiss(reason: .closed, animated: false)
            case .some, nil: ()
            }
        default: ()
        }
    }

    // --- [PRESS]

    private func takesPress(_ event: NSEvent) -> Bool {
        delivered =
            isEnabled && isVisible && event.type != .keyDown && installation?.contains(event) == true
            ? StatusItemPress(event: event, point: event.screenLocation, opensContextMenu: opensContextMenu(event)) : nil
        switch delivered {
        case let press? where press.opensContextMenu: return popUp(contextMenu, from: installation)
        case .some where showing?.interface != nil:
            delivered?.closedAt = panel?.eventUptime
            dismiss(animated: true)
            return false
        case .some, nil: return false
        }
    }

    fileprivate func activate() {
        switch availability {
        case .available(_, .action(let perform)): perform()
        case .available(let sender, .panel) where sender.item.expandedInterfaceSession == nil && NSApp.currentEvent.map({ [.leftMouseDown, .leftMouseUp].contains($0.type) }) != true:
            switch showing {
            case let owner? where !owner.isOpening: dismiss(animated: true)
            case .some: ()
            case nil: present(.accessibilityFocus)
            }
        case .removed, .withdrawn, .available: ()
        }
    }

    // --- [PANEL]

    private func present(_ input: FocusInputEvent, pressedAt point: CGPoint? = nil, expanding interface: NSStatusItemExpandedInterfaceSession? = nil) {
        switch (installation, panel, showing) {
        case (let source?, let panel?, nil) where isEnabled && !panel.isPresented:
            let owner = StatusItemShowing(item: source.item, interface: interface)
            showing = owner
            delivered = nil
            source.popup = nil
            owner.beginTracking(at: panel.eventUptime)
            let accepted = owner.isOpening && panel.show(pressedAt: point, input: input)
            retire(accepted ? nil : owner)
        default: interface?.cancel()
        }
    }

    fileprivate func begin(_ interface: NSStatusItemExpandedInterfaceSession, of item: NSStatusItem) {
        switch (availability, showing) {
        case _ where installation?.item !== item || item.expandedInterfaceSession !== interface: ()
        case (.available(_, .panel), let owner?) where owner.interface === interface: ()
        case (.available(_, .panel), let owner?) where owner.isOpening: owner.interface = interface
        case (.available(_, .panel), _): answer(interface)
        default: interface.cancel()
        }
    }

    private func answer(_ interface: NSStatusItemExpandedInterfaceSession) {
        let press = delivered.take().flatMap { $0.event === NSApp.currentEvent ? $0 : nil }
        let elapsed: Duration? = press?.closedAt.flatMap { closed in panel.map { .seconds($0.eventUptime - closed) } }
        let answer = SessionAnswer(
            isPresented: isPresented, sinceChange: elapsed, pressLength: .seconds(NSEvent.doubleClickInterval), opensContextMenu: contextMenu != nil && press?.opensContextMenu == true)
        switch answer {
        case .open:
            let input = press.map { _ in FocusInputEvent.pointerDown } ?? (NSWorkspace.shared.isVoiceOverEnabled ? .accessibilityFocus : .keyDown)
            present(input, pressedAt: press?.point, expanding: interface)
        case .close where press == nil && showing?.interface == nil && showing != nil && panel?.isPinned == false: showing?.interface = interface
        case .close:
            showing?.interface = interface
            dismiss(animated: true)
        case .contextMenu:
            popUp(contextMenu, from: installation)
            switch installation?.item.expandedInterfaceSession {
            case let active? where active === interface: active.cancel()
            default: ()
            }
        case .keep where isPresented && panel?.isPinned == false: showing?.interface = interface
        case .keep: interface.cancel()
        }
    }

    fileprivate func end(of item: NSStatusItem, animated: Bool) {
        switch showing {
        case let owner? where installation?.item === item && item.expandedInterfaceSession == nil && owner.interface != nil && panel?.isPinned == false:
            owner.interface = nil
            dismiss(animated: animated)
        default: ()
        }
    }

    private func dismiss(reason: DismissReason = .programmatic, animated: Bool) {
        let owner = showing
        panel?.dismiss(reason: reason, animated: animated)
        retire(owner)
    }

    private func retire(_ owner: StatusItemShowing?) {
        let outgoing = owner != nil && owner === showing && !isPresented ? showing.take() : nil
        outgoing?.endTracking()
    }

    private func panelChanged(isShown: Bool) {
        switch (installation, panel, isShown) {
        case (let source?, let panel?, true) where panel.isPresented:
            let owner = showing ?? StatusItemShowing(item: source.item)
            showing = owner
            followPanel()
        case (let source?, let panel?, false) where !panel.isPresented:
            let ended = showing.take()
            source.button?.highlight(false)
            ended?.endTracking()
            dismissOverlays(in: panel, from: ended)
        default: ()
        }
    }

    private func dismissOverlays(in panel: any StatusItemPanel, from previous: StatusItemShowing?) {
        let overlays = panel.overlays
        switch (showing, overlays.hostWindow) {
        case (nil, nil): overlays.dismiss(animated: false)
        case (nil, let host?) where host === previous?.window: overlays.dismiss(animated: false)
        default: ()
        }
    }

    private func followPanel() {
        switch (panel, showing) {
        case (let panel?, let current?) where panel.isPresented && panel.isPinned:
            setHighlight(false)
            current.pin(in: panel.panelWindow)
        case (let panel?, let current?) where panel.isPresented && current.interface != nil && current.interface !== installation?.item.expandedInterfaceSession: dismiss(animated: false)
        case (let panel?, let next?) where panel.isPresented:
            setHighlight(isVisible)
            next.follow(panel) { [weak self, weak next] event in
                switch self?.showing {
                case let current? where current === next: _ = self?.takesPress(event)
                case .some, nil: ()
                }
            } escape: { [weak self, weak next] window, event in
                let interface = next?.interface
                return window.handleMonitoredEscape(event) { next?.interface === interface && self?.consumesEscape(in: next) == true }
            }
        default: ()
        }
    }

    private func consumesEscape(in current: StatusItemShowing?) -> Bool {
        let isCurrent =
            current != nil && installation != nil && isEnabled && showing === current && installation?.item.expandedInterfaceSession === current?.interface && panel?.panelWindow === current?.window
        return isCurrent && panel?.isPresented == true && panel?.isPinned == false && panel?.profile.dismissal.consumesUnhandledEscape == true
    }

    // --- [BUTTON]

    private func applyEnabledState() {
        installation?.button?.isEnabled = isEnabled
        updateAccessibilityActions()
        switch availability {
        case .available(let source, .menu(let menu)): source.item.menu = menu
        case .available(let source, .panel): source.item.expandedInterfaceDelegate = source
        case .removed, .available(_, .action): ()
        case .withdrawn(let source):
            delivered = nil
            source.popup = nil
            source.item.expandedInterfaceDelegate = nil
            source.item.menu = nil
            cancelMenus()
            switch availability {
            case .withdrawn(let current) where current === source && (!isEnabled || panel?.isPinned == false): dismiss(animated: false)
            case .withdrawn, .removed, .available: ()
            }
        }
    }

    private func updateAccessibilityActions() {
        switch (availability, contextMenu) {
        case (.available(let installation, _), let menu?):
            installation.menuAction = NSAccessibilityCustomAction(name: installation.menuActionName) { [weak self, weak installation, weak menu] in
                MainActor.assumeIsolated { self?.popUp(menu, from: installation) == true }
            }
        default: installation?.menuAction = nil
        }
    }

    // --- [MENUS]

    fileprivate func beganTracking(_ menu: NSMenu) {
        switch availability {
        case .available(let source, _) where source.poppingMenu === menu: trackingContext = menu
        case .available(_, .menu(let primary)) where primary === menu: trackingPrimary = menu
        case .available, .withdrawn, .removed: ()
        }
    }

    fileprivate func endedTracking(_ menu: NSMenu) {
        trackingContext = trackingContext === menu ? nil : trackingContext
        trackingPrimary = trackingPrimary === menu ? nil : trackingPrimary
    }

    private func cancelMenus() {
        let primary = trackingPrimary.take()
        trackingContext.take()?.cancelTrackingWithoutAnimation()
        primary?.cancelTrackingWithoutAnimation()
    }

    @discardableResult private func popUp(_ menu: NSMenu?, from origin: StatusItemInstallation?) -> Bool {
        switch (origin, menu) {
        case (let origin?, let menu?) where origin === installation && menu === contextMenu && isEnabled && isVisible && (unsafe origin.button?.window) != nil:
            delivered = nil
            origin.schedule(menu, offset: theme().panels.contextMenuVerticalOffset)
            switch panel {
            case let panel? where !panel.isPinned: dismiss(animated: false)
            default: ()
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
    public var contextMenuAction: LocalizedStringResource? = nil
}

@MainActor private final class StatusItemShowing {
    private enum Phase {
        case opening
        case pinned
        case presented
        case retired
    }

    private let item: NSStatusItem
    private var phase = Phase.opening
    private var monitors: [EventMonitor] = []
    private(set) weak var window: SurfacePanelWindow?
    var interface: NSStatusItemExpandedInterfaceSession?

    init(item: NSStatusItem, interface: NSStatusItemExpandedInterfaceSession? = nil) { (self.item, self.interface) = (item, interface) }

    var isOpening: Bool { phase == .opening }

    func beginTracking(at timestamp: TimeInterval) {
        switch (item.isVisible, interface) {
        case (true, nil): (item as AnyObject).beginExpandedInterfaceSession?(eventTimestamp: timestamp)
        default: ()
        }
    }

    func follow(_ panel: any StatusItemPanel, clicks: @escaping @MainActor (NSEvent) -> Void, escape: @escaping @MainActor (SurfacePanelWindow, NSEvent) -> Bool) {
        let window = panel.panelWindow
        let opened = panel.eventUptime
        self.window = window
        let old = exchange(&phase, with: .presented)
        let keys = window.flatMap { window in
            EventMonitor.local(in: window, since: opened, matching: .keyDown) { [weak window] event in event.isUnmodifiedEscape && window.map { escape($0, event) } == true }
        }
        monitors = [EventMonitor.global(matching: .leftMouseDown, clicks), keys].compactMap(\.self)
        switch old {
        case .pinned: beginTracking(at: opened)
        case .opening, .presented, .retired: ()
        }
    }

    func pin(in window: SurfacePanelWindow?) {
        (self.window, phase) = (window, .pinned)
        detach()
    }

    func endTracking() {
        phase = .retired
        detach()
    }

    private func detach() {
        monitors = []
        switch interface.take() {
        case let active? where item.expandedInterfaceSession === active: active.cancel()
        default: ()
        }
    }
}

private struct StatusItemPress {
    let event: NSEvent
    let point: CGPoint
    let opensContextMenu: Bool
    var closedAt: TimeInterval?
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

@MainActor private final class StatusItemInstallation: NSObject, @MainActor NSStatusItemExpandedInterfaceDelegate {
    struct Dimensions: Equatable {
        let scales: [CGFloat]
        let height: CGFloat?
    }

    weak var session: StatusItemSession?
    let item: NSStatusItem
    private var visibility: NSKeyValueObservation?
    private var anchor: PanelAnchorWatch?
    private weak var anchorOwner: StatusItemShowing?
    private(set) var dimensions: Dimensions?
    private var awake = true
    private var clicks: EventMonitor?
    private var tokens: [NotificationCenter.ObservationToken] = []
    private var updates: (image: Task<Void, Never>, description: Task<Void, Never>)?
    var poppingMenu: NSMenu?
    var popup: Task<Void, any Error>? { didSet { oldValue?.cancel() } }
    private var described: StatusItemDescription?
    var menuAction: NSAccessibilityCustomAction? { didSet { button?.setAccessibilityCustomActions(menuAction.map { [$0] } ?? []) } }
    var menuActionName: String { String(localized: described?.contextMenuAction ?? .showMenu) }

    init(_ item: NSStatusItem) { self.item = item }

    isolated deinit { stop() }

    @objc func press() { session?.activate() }

    func statusItem(_ item: NSStatusItem, didBegin interface: NSStatusItemExpandedInterfaceSession) { session?.begin(interface, of: item) }

    func statusItemDidEndExpandedInterfaceSession(_ item: NSStatusItem, animated: Bool) { session?.end(of: item, animated: animated) }

    var button: NSStatusBarButton? { item.button }

    var frame: CGRect? { button.flatMap { button in (unsafe button.window).map { window in window.convertToScreen(button.convert(button.bounds, to: nil)) } } }

    func contains(_ event: NSEvent) -> Bool {
        let window = unsafe button?.window
        return event.window == nil ? frame?.contains(event.screenLocation) == true : event.window === window
    }

    func followVisibility(_ changed: @escaping @MainActor (Bool) -> Void) {
        visibility = item.observe(\.isVisible, options: [.new]) { [weak self] _, _ in MainActor.assumeIsolated { changed(self?.item.isVisible == true) } }
    }

    func watchAnchor(for owner: StatusItemShowing?) {
        let previous = anchorOwner === owner ? anchor : nil
        anchorOwner = owner
        anchor = button.map { button in
            PanelAnchorWatch(button, retaining: previous) { [weak self] in
                self?.session?.moved()
            } closed: { [weak self, weak button, weak owner] in
                self?.session?.anchorClosed(button, for: owner)
            }
        }
    }

    func followWindow(on screens: [NSScreen], draw: () -> Void) {
        let next = item.isVisible && awake ? drawingSize(on: screens) : nil
        switch dimensions {
        case next: ()
        default:
            dimensions = next
            draw()
        }
    }

    private func drawingSize(on screens: [NSScreen]) -> Dimensions {
        let scale = (unsafe button?.window)?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 1
        let scales = Set(screens.map(\.backingScaleFactor)).union([scale]).sorted()
        return Dimensions(scales: scales, height: item.statusBar?.thickness)
    }

    func followClicks(_ handle: @escaping @MainActor (NSEvent) -> NSEvent?) { clicks = .local(matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown, .keyDown], handle) }

    func followMenus() {
        let center = NotificationCenter.default
        tokens = [
            center.addObserver(for: NSMenu.DidBeginTrackingMessage.self) { [weak self] message in self?.session?.beganTracking(message.menu) },
            center.addObserver(for: NSMenu.DidEndTrackingMessage.self) { [weak self] message in self?.session?.endedTracking(message.menu) },
            center.addObserver(of: NSApplication.shared, for: NSApplication.WillTerminateMessage.self) { [weak self] _ in self?.session?.tearDownSession() }
        ]
    }

    func followLabel(_ redraws: AsyncStream<Void>, draw: @escaping @MainActor () -> Void, describing description: @escaping @MainActor () -> StatusItemDescription) {
        let workspace = NSWorkspace.shared
        tokens += [
            NotificationCenter.default.addObserver(of: Locale.self, for: .currentLocaleDidChange) { [weak self] _ in
                draw()
                self?.describe(description())
            }, workspace.notificationCenter.addObserver(of: workspace, for: .accessibilityDisplayOptionsDidChange) { _ in draw() },
            workspace.notificationCenter.addObserver(of: NSWorkspace.self, for: .screensDidSleep) { [weak self] _ in await self?.screensAwake(false) },
            workspace.notificationCenter.addObserver(of: NSWorkspace.self, for: .screensDidWake) { [weak self] _ in await self?.screensAwake(true) }
        ]
        let descriptions = Observations(description)
        updates = (
            Task { @MainActor in await redraws.prefix { _ in !Task.isCancelled }.forEach { _ in draw() } },
            Task { @MainActor [weak self] in await descriptions.removeDuplicates().prefix { _ in !Task.isCancelled }.forEach { description in self?.describe(description) } }
        )
    }

    private func screensAwake(_ value: Bool) {
        awake = value
        session?.followWindow()
    }

    private func describe(_ description: StatusItemDescription) {
        let previous = exchange(&described, with: description)
        let value = description.value.map { String(localized: $0) }
        button?.toolTip = description.help.map { String(localized: $0) }
        button?.setAccessibilityLabel(description.name.map { String(localized: $0) })
        button?.setAccessibilityValue(value)
        menuAction?.name = menuActionName
        switch (button, previous) {
        case (let button?, let previous?) where previous.value.map({ String(localized: $0) }) != value: NSAccessibility.post(element: button, notification: .valueChanged)
        case (_, _): ()
        }
    }

    func schedule(_ menu: NSMenu, offset: CGFloat) {
        popup = Task.queued { [weak self, weak menu] in
            switch (self, menu, self?.button) {
            case (let origin?, let menu?, let button?) where origin.session?.contextMenu === menu && origin.session?.isEnabled == true && origin.item.isVisible && (unsafe button.window) != nil:
                let previous = exchange(&origin.poppingMenu, with: menu)
                defer { origin.poppingMenu = previous }
                menu.popUp(positioning: nil, at: NSPoint(x: button.bounds.minX, y: button.bounds.maxY + offset), in: button)
            default: ()
            }
        }
    }

    func remove(named name: String, defaults: UserDefaults) {
        item.expandedInterfaceDelegate = nil
        button?.setAccessibilityCustomActions([])
        button?.removeTarget(self, action: #selector(press), for: .primaryActionTriggered)
        item.menu = nil
        defaults.withPreservedStatusItem(named: name) { NSStatusBar.system.removeStatusItem(item) }
    }

    func stop() {
        session = nil
        dimensions = nil
        let tasks = updates.take()
        tasks?.image.cancel()
        tasks?.description.cancel()
        (visibility, anchor, clicks, tokens, popup) = (nil, nil, nil, [], nil)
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
