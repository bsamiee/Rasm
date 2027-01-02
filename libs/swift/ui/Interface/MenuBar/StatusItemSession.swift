public import AppKit
internal import AsyncAlgorithms
internal import CasePaths
internal import Concurrency
internal import CoreGraphics
public import Desktop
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

@MainActor public final class StatusItemPanels: NSObject, NSWindowDelegate {
    private let history: UndoManager?
    private let openings: (stream: AsyncStream<Void>, continuation: AsyncStream<Void>.Continuation)

    public init(undoManager: UndoManager? = nil, bufferingPolicy: AsyncStream<Void>.Continuation.BufferingPolicy = .bufferingNewest(1)) {
        (history, openings) = (undoManager, AsyncStream<Void>.makeStream(bufferingPolicy: bufferingPolicy))
    }

    public func windowWillReturnUndoManager(_: NSWindow) -> UndoManager? { history }

    public func detach() { openings.continuation.yield(()) }

    public func run<Editor: Equatable & Sendable, Content: View, Detail: View>(
        autosaveName: String, behavior: NSStatusItem.Behavior = [], isVisible: @escaping @MainActor () -> Bool? = { nil }, profile: PanelProfile = .popover, detachedProfile: PanelProfile? = nil,
        editorProfile: PanelProfile = .popover, detachedPlacement: PanelPlacement = .screen(), editorPlacement: PanelPlacement = .screen(), theme: Theme = .system, host: PanelHost = .live,
        presentation: @escaping @MainActor () -> Editor?, describing: @escaping @MainActor () -> StatusItemDescription = { .init() }, onPresented: @escaping @MainActor () -> Void = {},
        visibility: @escaping @MainActor (Bool) -> Void = { _ in }, onFailure: @escaping @MainActor (DesktopError) -> Void, @ContentBuilder label: @escaping () -> some View,
        @ContentBuilder content: @escaping @MainActor (Bool) -> Content, @ContentBuilder editor: @escaping @MainActor (Editor) -> Detail
    ) async {
        var windows = host
        windows.makeWindow = { [weak self] profile in
            let window = host.makeWindow(profile)
            window.delegate = self
            return window
        }
        let panel = SurfacePanel(profile: profile, theme: theme, host: windows) { content(false) }
        let detached = SurfacePanel<Content>(profile: detachedProfile ?? profile.pinned, theme: theme, host: windows)
        let floating = SurfacePanel<Detail>(profile: editorProfile, theme: theme, host: windows)
        let status = StatusItemSession(autosaveName: autosaveName, opening: .panel(panel), describing: describing, label: label)
        panel.onPresented = {
            detached.dismiss(animated: false)
            onPresented()
        }
        detached.onPresented = onPresented
        floating.onPresented = onPresented
        [panel, detached].forEach { $0.onMonitoringFailure = onFailure }
        floating.onMonitoringFailure = onFailure
        let followItem = status.configure(behavior: behavior, isVisible: isVisible)
        status.install()
        defer {
            floating.dismiss(animated: false)
            detached.dismiss(animated: false)
            status.tearDownSession()
            visibility(false)
        }
        let presentations = Observations { presentation() }.removeDuplicates()
        let visible = Observations { panel.isPresented || detached.isPresented || floating.isPresented }.removeDuplicates()
        await withDiscardingTaskGroup { group in
            group.addTask(operation: followItem)
            group.addTask { @MainActor in await visible.forEach { visibility($0) } }
            group.addTask { @MainActor [openings] in
                await openings.stream.forEach { _ in
                    NSApplication.shared.unhideWithoutActivation()
                    panel.dismiss(animated: false)
                    detached.show(at: detachedPlacement) { content(true) }
                    detached.panelWindow?.orderFrontRegardless()
                }
            }
            await presentations.forEach { request in
                switch request {
                case let value?: floating.show(at: editorPlacement) { editor(value) }
                case nil: floating.dismiss(animated: false)
                }
            }
            group.cancelAll()
        }
    }
}

@MainActor @Observable public final class StatusItemSession {
    @MainActor public struct Primary {
        @CasePathable @dynamicMemberLookup fileprivate enum Kind {
            case panel(any StatusItemPanel)
            case menu(NSMenu)
            case action(@MainActor () -> Void)
        }

        fileprivate let kind: Kind

        public static func panel(_ panel: SurfacePanel<some View>) -> Self { Self(kind: .panel(panel)) }
        public static func menu(_ menu: NSMenu) -> Self { Self(kind: .menu(menu)) }
        public static func action(_ perform: @escaping @MainActor () -> Void) -> Self { Self(kind: .action(perform)) }
    }

    private enum Event {
        case rendering(Image.TemplateRenderingMode)
        case menu(NSMenu?)
        case installed
        case presentation(Bool)
        case anchorClosed(StatusItemShowing?)
        case ended(NSStatusItem, animated: Bool)
        case withdrawn(StatusItemInstallation?)
        case contextMenu
        case retire(OverlayController?, SurfacePanelWindow?)
    }

    private func handle(_ event: Event) {
        switch (event, primary) {
        case (.rendering(let previous), _) where renderingMode != previous: drawLabel()
        case (.menu(let previous), _) where previous !== contextMenu:
            installation?.popup = nil
            let retired = trackingContext.take()
            updateAccessibilityActions()
            retired?.cancelTrackingWithoutAnimation()
        case (.installed, .panel(let panel)) where panel.isPresented && showing == nil: panelChanged(isShown: true)
        case (.presentation(true), .panel): present(NSWorkspace.shared.isVoiceOverEnabled ? .accessibilityFocus : .reset)
        case (.presentation(false), .panel) where showing != nil || isPresented: dismiss(animated: true)
        case (.presentation(true), .menu) where !isPresented: available?.button?.performClick(nil)
        case (.presentation(false), .menu): trackingPrimary.take()?.cancelTrackingWithoutAnimation()
        case (.anchorClosed(let owner?), .panel(let panel)) where showing === owner && !panel.isPinned: dismiss(reason: .closed, animated: false)
        case (.ended(let item, let animated), .panel(let panel)) where installation?.item === item && item.expandedInterfaceSession == nil && showing?.interface != nil && !panel.isPinned:
            showing?.interface = nil
            dismiss(animated: animated)
        case (.withdrawn(let source?), .panel(let panel)) where installation === source && available == nil && (!isEnabled || !panel.isPinned): dismiss(animated: false)
        case (.contextMenu, .panel(let panel)) where !panel.isPinned: dismiss(animated: false)
        case (.retire(let overlays?, let owner), _) where showing == nil && (overlays.hostWindow == nil || overlays.hostWindow === owner): overlays.dismiss(animated: false)
        default: return
        }
    }

    private var available: StatusItemInstallation? { installation.flatMap { isEnabled && $0.item.isVisible ? $0 : nil } }

    public var isEnabled = true { didSet { applyEnabledState() } }

    public var opensContextMenu: @MainActor (NSEvent) -> Bool = { event in event.type != .leftMouseDown || (event.modifierFlags.contains(.control) && !event.modifierFlags.contains(.command)) }

    public var behavior: NSStatusItem.Behavior = [] { didSet { installation?.item.behavior = behavior } }
    public var renderingMode: Image.TemplateRenderingMode = .template { didSet { handle(.rendering(oldValue)) } }
    public var contextMenu: NSMenu? { didSet { handle(.menu(oldValue)) } }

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
        (self.autosaveName, self.primary, self.contextMenu, targetLength) = (autosaveName, primary.kind, contextMenu, length)
        (self.renderingMode, self.defaults, self.description) = (renderingMode, defaults, description)
        let attached = primary.kind.panel
        let currentTheme: @MainActor () -> Theme = { attached?.inheritedScope?.theme ?? attached?.theme ?? theme() }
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
        get { panel?.isPresented ?? (trackingPrimary != nil) }
        set { handle(.presentation(newValue)) }
    }

    public var isMenuTracking: Bool { trackingPrimary != nil || trackingContext != nil }

    // --- [INSTALLATION]

    func configure(behavior: NSStatusItem.Behavior, isVisible: @escaping @MainActor () -> Bool?) -> @MainActor @Sendable () async -> Void {
        self.behavior = behavior
        let initial = isVisible()
        itemIsVisible = initial ?? itemIsVisible
        let changes = Observations(isVisible).removeDuplicates().drop(while: { $0 == initial }).compacted()
        return { await changes.forEach { self.isVisible = $0 } }
    }

    @discardableResult public func install() -> NSStatusItem { installation?.item ?? mount(NSStatusBar.system.statusItem(withLength: targetLength)) }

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
        let attached = retired != nil && installation == nil ? panel : nil
        attached?.onPresentationChanged = nil
        attached?.didChangePin = nil
        attached?.ignoresOutsideClick = nil
        attached?.dismiss(reason: .closed, animated: false)
        handle(.retire(attached?.overlays, previous?.window))
    }

    private func mount(_ item: NSStatusItem) -> NSStatusItem {
        let next = StatusItemInstallation(item)
        next.session = self
        let current = { @MainActor [weak next] in next?.session }
        installation = next
        panel?.onPresentationChanged = { isShown in current()?.panelChanged(isShown: isShown) }
        panel?.didChangePin = { _ in current()?.followPanel() }
        panel?.ignoresOutsideClick = { event in current()?.installation?.contains(event) == true }
        item.autosaveName = autosaveName
        item.behavior = behavior
        item.assign(itemIsVisible, to: \.isVisible)
        itemIsVisible = item.isVisible
        next.followVisibility { isVisible in
            current()?.itemIsVisible = isVisible
            current()?.applyEnabledState()
            current()?.moved()
        }
        next.followClicks { event in current()?.takesPress(event) == true ? nil : event }
        next.followMenus()
        let button = item.button.flatMap { primary.menu == nil ? $0 : nil }
        button?.addTarget(next, action: #selector(StatusItemInstallation.press), for: .primaryActionTriggered)
        next.followLabel(label.changes(), draw: { current()?.drawLabel() }, describing: description)
        applyEnabledState()
        current()?.followWindow()
        current()?.panel?.prepare { current()?.installation.flatMap { $0.item.isVisible ? $0.button : nil } }
        current()?.handle(.installed)
        return item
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

    @discardableResult fileprivate func anchorClosed(_ button: NSStatusBarButton?, for owner: StatusItemShowing?) -> Bool {
        switch (installation, button) {
        case (let source?, let button?) where source.button === button && owner === showing:
            let window = unsafe button.window
            delivered = nil
            source.popup = nil
            placement = source.item.isVisible ? .unplaced : .removed
            cancelMenus()
            let sameAnchor = source.button === button && (unsafe button.window) === window && source.item.isVisible
            handle(.anchorClosed(sameAnchor ? owner : nil))
            return true
        case (_, _): return false
        }
    }

    // --- [PRESS]

    @discardableResult private func takesPress(_ event: NSEvent) -> Bool {
        delivered = event.type != .keyDown && available?.contains(event) == true ? StatusItemPress(event: event, point: event.screenLocation, opensContextMenu: opensContextMenu(event)) : nil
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
        let type = NSApp.currentEvent?.type
        switch (available, primary, showing) {
        case (.some, .action(let perform), _): perform()
        case (let sender?, .panel, _) where sender.item.expandedInterfaceSession != nil || type == .leftMouseDown || type == .leftMouseUp: return
        case (.some, .panel, nil): present(.accessibilityFocus)
        case (.some, .panel, let owner?) where !owner.isOpening: dismiss(animated: true)
        default: return
        }
    }

    // --- [PANEL]

    private func present(_ input: FocusInputEvent, pressedAt point: CGPoint? = nil, expanding interface: NSStatusItemExpandedInterfaceSession? = nil) {
        switch (available, panel, showing) {
        case (let source?, let panel?, nil) where !panel.isPresented:
            let owner = StatusItemShowing(item: source.item, interface: interface)
            showing = owner
            delivered = nil
            source.popup = nil
            retire(panel.show(pressedAt: point, input: input) ? nil : owner)
        default: interface?.cancel()
        }
    }

    fileprivate func begin(_ interface: NSStatusItemExpandedInterfaceSession, of item: NSStatusItem) {
        let current = installation?.item === item && item.expandedInterfaceSession === interface
        switch (available, panel, showing) {
        case _ where !current: return
        case (nil, _, _), (_, nil, _): interface.cancel()
        case (_, _, let owner?) where owner.isOpening: owner.interface = interface
        case (_, _, let owner?) where owner.interface === interface: return
        case (_, _, _): answer(interface)
        }
    }

    private func answer(_ interface: NSStatusItemExpandedInterfaceSession) {
        let press = delivered.take().flatMap { $0.event === NSApp.currentEvent ? $0 : nil }
        let elapsed: Duration? = press?.closedAt.flatMap { closed in panel.map { .seconds($0.eventUptime - closed) } }
        let state: SessionAnswer.Presentation =
            switch (panel, showing) {
            case (let panel?, _) where panel.isPinned && panel.isPresented: .pinned
            case (let panel?, let owner?) where panel.isPresented && owner.interface == nil && press == nil: .unattached
            case (let panel?, _) where panel.isPresented: .attached
            case (_, _): .hidden
            }
        let answer = SessionAnswer(state, sinceChange: elapsed, pressLength: .seconds(NSEvent.doubleClickInterval), opensContextMenu: contextMenu != nil && press?.opensContextMenu == true)
        switch answer {
        case .open:
            let input = press.map { _ in FocusInputEvent.pointerDown } ?? (NSWorkspace.shared.isVoiceOverEnabled ? .accessibilityFocus : .keyDown)
            present(input, pressedAt: press?.point, expanding: interface)
        case .attach: showing?.interface = interface
        case .close:
            showing?.interface = interface
            dismiss(animated: true)
        case .contextMenu:
            popUp(contextMenu, from: installation)
            installation?.item.cancel(interface)
        case .cancel: interface.cancel()
        }
    }

    fileprivate func end(of item: NSStatusItem, animated: Bool) { handle(.ended(item, animated: animated)) }

    private func dismiss(reason: DismissReason = .programmatic, animated: Bool) {
        let owner = showing
        panel?.dismiss(reason: reason, animated: animated)
        retire(owner)
    }

    private func retire(_ owner: StatusItemShowing?) {
        let outgoing = owner != nil && owner === showing && !isPresented ? showing.take() : nil
        outgoing?.endTracking()
    }

    @discardableResult private func panelChanged(isShown: Bool) -> Bool {
        switch (installation, panel) {
        case (let source?, let panel?) where isShown && panel.isPresented:
            showing = showing ?? StatusItemShowing(item: source.item)
            followPanel()
        case (let source?, let panel?) where !isShown && !panel.isPresented:
            let ended = showing.take()
            source.button?.highlight(false)
            ended?.endTracking()
            handle(.retire(panel.overlays, ended?.window))
        case (_, _): return false
        }
        return true
    }

    @discardableResult private func followPanel() -> Bool {
        switch (panel, showing) {
        case (let panel?, let current?) where panel.isPresented && panel.isPinned:
            setHighlight(false)
            current.pin(in: panel.panelWindow)
        case (let panel?, let current?) where panel.isPresented && current.interface != nil && current.interface !== installation?.item.expandedInterfaceSession: dismiss(animated: false)
        case (let panel?, let next?) where panel.isPresented:
            setHighlight(isVisible)
            next.follow(panel) { [weak self, weak next] event in
                next.flatMap { owner in self?.showing === owner ? self : nil }?.takesPress(event)
            } escape: { [weak self, weak next] window, event in
                let interface = next?.interface
                return window.handleMonitoredEscape(event) { next?.interface === interface && self?.consumesEscape(in: next) == true }
            }
        case (_, _): return false
        }
        return true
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
        switch (available, primary) {
        case (let source?, .menu(let menu)): source.item.menu = menu
        case (let source?, .panel): source.item.expandedInterfaceDelegate = source
        case (.some, .action): return
        case (nil, _):
            let source = installation
            delivered = nil
            source?.popup = nil
            source?.item.expandedInterfaceDelegate = nil
            source?.item.menu = nil
            cancelMenus()
            handle(.withdrawn(source))
        }
    }

    private func updateAccessibilityActions() {
        switch (available, contextMenu) {
        case (let installation?, let menu?):
            installation.menuAction = NSAccessibilityCustomAction(name: installation.menuActionName) { [weak self, weak installation, weak menu] in
                MainActor.assumeIsolated { self?.popUp(menu, from: installation) == true }
            }
        default: installation?.menuAction = nil
        }
    }

    // --- [MENUS]

    fileprivate func beganTracking(_ menu: NSMenu) {
        switch (available, primary) {
        case (let source?, _) where source.poppingMenu === menu: trackingContext = menu
        case (.some, .menu(let primary)) where primary === menu: trackingPrimary = menu
        case (_, _): return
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
        case (let origin?, let menu?) where origin === available && menu === contextMenu && (unsafe origin.button?.window) != nil:
            delivered = nil
            origin.schedule(menu, offset: theme().panels.contextMenuVerticalOffset)
            handle(.contextMenu)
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
    public var locale: Locale = .autoupdatingCurrent
}

@MainActor private final class StatusItemShowing {
    private let item: NSStatusItem
    private var monitors: [EventMonitor] = []
    private(set) weak var window: SurfacePanelWindow?
    private(set) var isOpening = true
    var interface: NSStatusItemExpandedInterfaceSession?

    init(item: NSStatusItem, interface: NSStatusItemExpandedInterfaceSession? = nil) { (self.item, self.interface) = (item, interface) }

    func follow(_ panel: any StatusItemPanel, clicks: @escaping @MainActor (NSEvent) -> Void, escape: @escaping @MainActor (SurfacePanelWindow, NSEvent) -> Bool) {
        let window = panel.panelWindow
        let opened = panel.eventUptime
        (self.window, isOpening) = (window, false)
        let keys = window.flatMap { window in
            EventMonitor.local(in: window, since: opened, matching: .keyDown) { [weak window] event in event.isUnmodifiedEscape && window.map { escape($0, event) } == true }
        }
        monitors = [EventMonitor.global(matching: .leftMouseDown, clicks), keys].compactMap(\.self)
    }

    func pin(in window: SurfacePanelWindow?) {
        self.window = window
        endTracking()
    }

    func endTracking() {
        isOpening = false
        monitors = []
        item.cancel(interface.take())
    }
}

extension NSStatusItem { @MainActor fileprivate func cancel(_ session: NSStatusItemExpandedInterfaceSession?) { expandedInterfaceSession.flatMap { $0 === session ? $0 : nil }?.cancel() } }

private struct StatusItemPress {
    let event: NSEvent
    let point: CGPoint
    let opensContextMenu: Bool
    var closedAt: TimeInterval?
}

enum SessionAnswer: Equatable {
    enum Presentation: Sendable { case hidden, unattached, attached, pinned }

    case open, attach, close, contextMenu, cancel

    init(_ presentation: Presentation, sinceChange elapsed: Duration?, pressLength: Duration, opensContextMenu: Bool = false) {
        let repeated = elapsed.map { $0 < pressLength } == true
        self =
            switch presentation {
            case _ where opensContextMenu: .contextMenu
            case .hidden: repeated ? .cancel : .open
            case .pinned: repeated ? .cancel : .close
            case .unattached: .attach
            case .attached: repeated ? .attach : .close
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
    private var updates: [Task<Void, Never>] = []
    var poppingMenu: NSMenu?
    var popup: Task<Void, any Error>? { didSet { oldValue?.cancel() } }
    private var described: (value: String?, menu: String)?
    var menuAction: NSAccessibilityCustomAction? { didSet { button?.setAccessibilityCustomActions(menuAction.map { [$0] } ?? []) } }
    var menuActionName: String { described?.menu ?? String(localized: LocalizedStringResource.showMenu) }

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
        switch exchange(&dimensions, with: next) {
        case next: return
        case .some, nil: draw()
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
        updates = [
            Task { @MainActor in await redraws.prefix { _ in !Task.isCancelled }.forEach { _ in draw() } },
            Task { @MainActor [weak self] in await descriptions.removeDuplicates().prefix { _ in !Task.isCancelled }.forEach { description in self?.describe(description) } }
        ]
    }

    private func screensAwake(_ value: Bool) {
        awake = value
        session?.followWindow()
    }

    @discardableResult private func describe(_ description: StatusItemDescription) -> Bool {
        let value = description.value?.resolved(in: description.locale)
        let previous = exchange(&described, with: (value, (description.contextMenuAction ?? .showMenu).resolved(in: description.locale)))
        button?.toolTip = description.help?.resolved(in: description.locale)
        button?.setAccessibilityLabel(description.name?.resolved(in: description.locale))
        button?.setAccessibilityValue(value)
        menuAction?.name = menuActionName
        switch (button, previous) {
        case (let button?, let previous?) where previous.value != value:
            NSAccessibility.post(element: button, notification: .valueChanged)
            return true
        default: return false
        }
    }

    func schedule(_ menu: NSMenu, offset: CGFloat) {
        popup = Task.queued { [weak self, weak menu] in
            switch (self, menu, self?.button) {
            case (let origin?, let menu?, let button?) where origin.session?.contextMenu === menu && origin.session?.isEnabled == true && origin.item.isVisible && (unsafe button.window) != nil:
                let previous = exchange(&origin.poppingMenu, with: menu)
                defer { origin.poppingMenu = previous }
                menu.popUp(positioning: nil, at: NSPoint(x: button.bounds.minX, y: button.bounds.maxY + offset), in: button)
            case (_, _, _): return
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
        exchange(&updates, with: []).forEach { $0.cancel() }
        (visibility, anchor, clicks, tokens, popup) = (nil, nil, nil, [], nil)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension SurfacePanel: StatusItemPanel {}

extension UserDefaults {
    private enum StatusItemPreference: String, CaseIterable {
        case visibility = "Visible"
        case controlCenter = "VisibleCC"
        case position = "Preferred Position"

        func key(for name: String) -> String { "NSStatusItem \(rawValue) \(name)" }
    }

    func withPreservedStatusItem(named name: String, _ remove: () -> Void) {
        let keys = StatusItemPreference.allCases.map { $0.key(for: name) }
        let preferences = keys.compactMap { key in object(forKey: key).map { (key, $0) } }
        remove()
        preferences.forEach { key, value in set(value, forKey: key) }
    }
}
