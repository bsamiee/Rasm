public import AppKit
internal import AsyncAlgorithms
internal import Concurrency
internal import CoreGraphics
internal import MemberwiseInit
internal import Observation
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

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

@MemberwiseInit(.public) public struct StatusItemPresentation: Equatable, Sendable {
    public enum Artwork: Equatable, Sendable {
        case image(NSImage)
        case glyph(StatusItemGlyphSpec)
    }

    public var artwork: Artwork? = nil
    public var title: LocalizedStringResource? = nil
    public var label: LocalizedStringResource? = nil
    public var help: LocalizedStringResource? = nil
    public var accessibilityValue: LocalizedStringResource? = nil
}

@objc private protocol ExpandedInterfaceSessionBeginning { @objc(_beginExpandedInterfaceSession:) optional func beginExpandedInterfaceSession(eventTimestamp: TimeInterval) }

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

@MainActor @Observable public final class StatusItemSession<Content: View>: NSObject, @MainActor NSStatusItemExpandedInterfaceDelegate {
    private enum PrimaryAction {
        case panel(SurfacePanel<Content>)
        case menu(NSMenu)
        case action(@MainActor () -> Void)
    }

    public var isEnabled = true {
        didSet {
            switch isEnabled == oldValue {
            case false: applyEnabledState()
            case true: ()
            }
        }
    }

    public var isVisible: Bool {
        get { itemIsVisible ?? true }
        set {
            itemIsVisible = newValue
            statusItem?.isVisible = newValue
        }
    }

    public var behavior: NSStatusItem.Behavior = [] { didSet { statusItem?.behavior = behavior } }

    public var contextMenu: NSMenu? { didSet { statusItem?.button.map(updateAccessibilityActions) } }

    private var statusItem: NSStatusItem?
    private var itemIsVisible: Bool?
    @ObservationIgnored private var visibilityObservation: NSKeyValueObservation?
    private let autosaveName: String
    private let targetLength: CGFloat
    private let defaults: UserDefaults
    private let primaryAction: PrimaryAction
    private let presentation: (@MainActor () -> StatusItemPresentation)?
    private let renderer = StatusItemGlyphRenderer()
    @ObservationIgnored private weak var observedStatusWindow: NSWindow?
    @ObservationIgnored private var statusWindowObservation: WindowObservation?
    @ObservationIgnored private var clickMonitor: EventMonitor?
    @ObservationIgnored private var closingClickMonitor: EventMonitor?
    @ObservationIgnored private var observers: [NotificationCenter.ObservationToken] = []
    @ObservationIgnored private var activeContextMenu: NSMenu?
    @ObservationIgnored private var changedAt: ContinuousClock.Instant?
    @ObservationIgnored private var requestedInput: FocusInputEvent?
    private var trackingMenus: Set<NSMenu> = []
    @ObservationIgnored private var presentationTask: Task<Void, Never>?

    private init(autosaveName: String, length: CGFloat, defaults: UserDefaults, presentation: (@MainActor () -> StatusItemPresentation)?, primaryAction: PrimaryAction, contextMenu: NSMenu? = nil) {
        self.autosaveName = autosaveName
        self.targetLength = length
        self.defaults = defaults
        self.presentation = presentation
        self.contextMenu = contextMenu
        self.primaryAction = primaryAction
        super.init()
    }

    public convenience init<MenuContent: View>(
        autosaveName: String, length: CGFloat = NSStatusItem.variableLength, profile: PanelProfile = .menuBar, transition: SurfaceTransitionConfiguration? = .instant, theme: Theme = .system,
        overlays: OverlayController? = nil, defaults: UserDefaults = .standard, presentation: (@MainActor () -> StatusItemPresentation)? = nil,
        makePanel: @escaping @MainActor () -> SurfacePanelWindow = { SurfacePanelWindow() }, spaceBinder: @escaping @MainActor @Sendable (NSWindow) -> Void = { _ in },
        @ContentBuilder menu: () -> MenuContent = { EmptyView() }, @ContentBuilder content: () -> Content
    ) {
        let panel = SurfacePanel(profile: profile, theme: theme, transitionConfiguration: transition, overlays: overlays, makePanel: makePanel, spaceBinder: spaceBinder, content: content)
        self.init(
            autosaveName: autosaveName, length: length, defaults: defaults, presentation: presentation, primaryAction: .panel(panel),
            contextMenu: MenuContent.self == EmptyView.self ? nil : NSHostingMenu(rootView: menu()))
        panel.onPresentationChanged = { [weak self] showing in self?.panelPresentationChanged(showing) }
        panel.onPinChanged = { [weak self] pinned in self?.panelPinChanged(pinned) }
        panel.ignoresOutsideClick = { [weak self] event in self?.itemContains(event) == true }
    }

    public convenience init(
        autosaveName: String, menu: NSMenu, length: CGFloat = NSStatusItem.variableLength, defaults: UserDefaults = .standard, presentation: (@MainActor () -> StatusItemPresentation)? = nil
    ) where Content == EmptyView { self.init(autosaveName: autosaveName, length: length, defaults: defaults, presentation: presentation, primaryAction: .menu(menu)) }

    public convenience init(
        autosaveName: String, length: CGFloat = NSStatusItem.variableLength, defaults: UserDefaults = .standard, presentation: (@MainActor () -> StatusItemPresentation)? = nil,
        action: @escaping @MainActor () -> Void
    ) where Content == EmptyView { self.init(autosaveName: autosaveName, length: length, defaults: defaults, presentation: presentation, primaryAction: .action(action)) }

    isolated deinit { tearDownSession() }

    public var isPresented: Bool {
        get {
            switch primaryAction {
            case .panel(let panel): panel.isPresented
            case .menu(let menu): trackingMenus.contains(menu)
            case .action: false
            }
        }
        set {
            switch (primaryAction, newValue) {
            case (_, isPresented): break
            case (.panel, true): openSession(NSWorkspace.shared.isVoiceOverEnabled ? .accessibilityFocus : .reset)
            case (.panel(let panel), false): panel.dismiss()
            case (.menu, true): statusItem?.button?.performClick(nil)
            case (.menu(let menu), false): menu.cancelTracking()
            case (.action, _): break
            }
        }
    }

    public var isPinned: Bool {
        get { panel?.isPinned == true }
        set { panel?.isPinned = newValue }
    }

    public var isMenuTracking: Bool { !trackingMenus.isEmpty }

    private var panel: SurfacePanel<Content>? {
        switch primaryAction {
        case .panel(let panel): panel
        case .menu, .action: nil
        }
    }

    private var contextMenuVerticalOffset: CGFloat { panel?.theme.panels.contextMenuVerticalOffset ?? PanelMetrics().contextMenuVerticalOffset }

    private var itemFrame: CGRect? { statusItem?.button.flatMap { button in (unsafe button.window).map { window in window.convertToScreen(button.convert(button.bounds, to: nil)) } } }

    // --- [LIFECYCLE]

    public func install(_ initialPresentation: StatusItemPresentation = .init()) {
        switch statusItem {
        case .some: break
        case nil:
            let item = NSStatusBar.system.statusItem(withLength: targetLength)
            item.autosaveName = autosaveName
            item.behavior = behavior
            item.isVisible = itemIsVisible ?? item.isVisible

            statusItem = item
            itemIsVisible = item.isVisible
            visibilityObservation = item.observe(\.isVisible, options: [.new]) { [weak self] _, _ in MainActor.assumeIsolated { self?.followVisibility() } }
            applyEnabledState()
            updatePresentation(presentation?() ?? initialPresentation)
            installMonitors()
            observePresentation()
            switch primaryAction {
            case .panel, .action: item.button?.addTarget(self, action: #selector(handlePrimaryAction), for: .primaryActionTriggered)
            case .menu: break
            }
            observeStatusWindow()
            panel?.prepare { [weak self] in self?.statusItem.flatMap { item in item.isVisible ? item.button : nil } }
        }
    }

    private func installMonitors() {
        clickMonitor = .local(matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown]) { [weak self] event in
            switch self {
            case let session? where session.itemContains(event) && !Self.isPrimaryClick(event): return session.showContextMenu() ? nil : event
            case let session?:
                session.closePanel(for: event)
                return event
            case nil: return event
            }
        }
        let center = NotificationCenter.default
        observers = [
            center.addObserver(of: NSApplication.shared, for: NSApplication.WillTerminateMessage.self) { [weak self] _ in self?.tearDownSession() },
            center.addObserver(for: NSMenu.DidBeginTrackingMessage.self) { [weak self] message in
                switch self {
                case let owner? where owner.isEnabled && (message.menu === owner.statusItem?.menu || message.menu === owner.activeContextMenu): owner.trackingMenus.insert(message.menu)
                default: break
                }
            },
            center.addObserver(for: NSMenu.DidEndTrackingMessage.self) { [weak self] message in
                switch self {
                case let owner? where owner.trackingMenus.contains(message.menu): owner.trackingMenus.remove(message.menu)
                default: break
                }
            }
        ]
    }

    public func tearDownSession() {
        let item = statusItem.take()
        presentationTask.take()?.cancel()
        visibilityObservation = nil
        statusWindowObservation = nil
        observedStatusWindow = nil
        clickMonitor.take()?.cancel()
        closingClickMonitor.take()?.cancel()
        trackingMenus.forEach { $0.cancelTracking() }
        observers.forEach(NotificationCenter.default.removeObserver)
        observers.removeAll()
        trackingMenus.removeAll()
        panel?.dismiss(reason: .closed, animated: false)
        item.map { item in
            item.expandedInterfaceSession?.cancel()
            item.expandedInterfaceDelegate = nil
            item.menu = nil
            item.button?.removeTarget(self, action: #selector(handlePrimaryAction), for: .primaryActionTriggered)
            let preferences = StatusItemPreferenceKeys.preservedValues(for: autosaveName, in: defaults)
            NSStatusBar.system.removeStatusItem(item)
            StatusItemPreferenceKeys.restore(preferences, into: defaults)
        }
    }

    // --- [APPEARANCE]

    public var placement: StatusItemPlacement { StatusItemPlacement(isVisible: statusItem?.isVisible, frame: itemFrame, menuBars: NSScreen.screens.map(PanelPlacementResolver.statusBand)) }

    private func followVisibility() { itemIsVisible = statusItem?.isVisible ?? itemIsVisible }

    public func updatePresentation(_ presentation: StatusItemPresentation) {
        statusItem?.button.map { button in
            let image: NSImage? =
                switch presentation.artwork {
                case .image(let image): image
                case .glyph(let glyph): renderer.image(for: glyph, barHeight: statusItem?.statusBar?.thickness)
                case nil: nil
                }
            let title = presentation.title.map { String(localized: $0) } ?? ""
            let value = presentation.accessibilityValue.map { String(localized: $0) }
            let previousValue = button.accessibilityValue() as? String
            button.image = image
            button.title = title
            button.toolTip = presentation.help.map { String(localized: $0) }
            button.setAccessibilityLabel(presentation.label.map { String(localized: $0) })
            button.imagePosition = title.isEmpty ? .imageOnly : (image == nil ? .noImage : .imageLeading)
            button.setAccessibilityValue(value)
            switch value {
            case previousValue: break
            default: NSAccessibility.post(element: button, notification: .valueChanged)
            }
        }
    }

    public func updateTheme(_ theme: Theme) { panel?.theme = theme }

    public func setHighlight(_ highlighted: Bool) { statusItem?.button?.highlight(highlighted) }

    private func observePresentation() {
        presentationTask = presentation.map { presentation in
            let observed = Observations(presentation)
            return Task { @MainActor [weak self] in
                await observed.removeDuplicates().forEach { presentation in
                    switch self {
                    case let owner? where !Task.isCancelled: owner.updatePresentation(presentation)
                    default: break
                    }
                }
            }
        }
    }

    // --- [PANEL]

    public func updateContent(_ content: Content) { panel?.updateContent(content) }

    private func openSession(_ input: FocusInputEvent) {
        let item = panel != nil && isEnabled && !isPresented ? statusItem : nil
        requestedInput = input
        defer { requestedInput = nil }
        (item as AnyObject?)?.beginExpandedInterfaceSession?(eventTimestamp: .greatestFiniteMagnitude)
        present(input)
    }

    private func present(_ input: FocusInputEvent, pressedAt point: CGPoint? = nil) {
        switch panel {
        case let panel? where statusItem != nil && isEnabled && !isPresented:
            observeStatusWindow()
            panel.show(pressedAt: point, input: input)
        default: break
        }
    }

    @objc private func handlePrimaryAction() {
        switch primaryAction {
        case .panel where isPresented: panel?.dismiss()
        case .panel: openSession(.accessibilityFocus)
        case .action(let handler) where isEnabled: handler()
        case .action, .menu: break
        }
    }

    public func statusItem(_ statusItem: NSStatusItem, didBegin session: NSStatusItemExpandedInterfaceSession) {
        let elapsed = requestedInput == nil ? changedAt.map { $0.duration(to: .now) } : nil
        let answer = SessionAnswer(
            isPresented: isPresented, sinceChange: elapsed, pressLength: .seconds(NSEvent.doubleClickInterval),
            opensContextMenu: requestedInput == nil && contextMenu != nil && NSEvent.modifierFlags.contains(.control))
        switch self.statusItem === statusItem ? answer : .keep {
        case .open:
            let point = requestedInput == nil && PanelPlacementResolver.statusScreen(at: NSEvent.mouseLocation) != nil ? NSEvent.mouseLocation : nil
            present(requestedInput ?? (point != nil ? .pointerDown : NSWorkspace.shared.isVoiceOverEnabled ? .accessibilityFocus : .keyDown), pressedAt: point)
        case .close: panel?.dismiss()
        case .contextMenu:
            session.cancel()
            Task { [weak self] in _ = self?.showContextMenu() }
        case .keep: break
        }
        (isPresented ? nil : session)?.cancel()
    }

    public func statusItemDidEndExpandedInterfaceSession(_ statusItem: NSStatusItem, animated: Bool) {
        switch self.statusItem {
        case let installed? where installed === statusItem && statusItem.expandedInterfaceSession == nil && isPresented && !isPinned: panel?.dismiss(animated: animated)
        default: break
        }
    }

    private func panelPresentationChanged(_ showing: Bool) {
        changedAt = .now
        setHighlight(showing)
        closingClickMonitor.take()?.cancel()
        closingClickMonitor = showing ? .global(matching: .leftMouseDown) { [weak self] event in self?.closePanel(for: event) } : nil
        switch showing ? nil : panel?.overlays {
        case let controller?:
            statusItem?.expandedInterfaceSession?.cancel()
            (controller.hostWindow == nil || controller.hostWindow === panel?.panelWindow ? controller : nil)?.dismiss(animated: false)
        case nil: break
        }
    }

    private func panelPinChanged(_ pinned: Bool) {
        setHighlight(isPresented && !pinned)
        (pinned ? statusItem?.expandedInterfaceSession : nil)?.cancel()
    }

    private func closePanel(for event: NSEvent) {
        switch statusItem?.expandedInterfaceSession {
        case .some where Self.isPrimaryClick(event) && itemContains(event): panel?.dismiss()
        default: break
        }
    }

    private func observeStatusWindow() {
        let window = unsafe statusItem?.button?.window
        switch observedStatusWindow {
        case let current? where current === window: break
        default:
            observedStatusWindow = window
            statusWindowObservation = window.map { window in
                WindowObservation(for: window) { [weak self] event, _ in
                    switch event {
                    case .moved, .resized, .changedScreen, .changedBackingProperties, .screenParametersChanged: self?.refitPanel()
                    default: break
                    }
                }
            }
        }
    }

    private func refitPanel() {
        observeStatusWindow()
        panel?.refit()
    }

    // --- [BUTTON]

    private func applyEnabledState() {
        statusItem.map { item in
            let menu: NSMenu? =
                switch primaryAction {
                case .menu(let menu) where isEnabled: menu
                case .menu, .panel, .action: nil
                }
            item.expandedInterfaceDelegate = isEnabled && panel != nil ? self : nil
            item.menu = menu
            (isEnabled ? nil : panel)?.dismiss(animated: false)
            (isEnabled ? [] : trackingMenus).forEach { $0.cancelTracking() }
            item.button.map { button in
                button.isEnabled = isEnabled
                updateAccessibilityActions(on: button)
            }
        }
    }

    private func updateAccessibilityActions(on button: NSStatusBarButton) {
        let title = String(localized: "Show Menu", bundle: .module)
        let actions: [NSAccessibilityCustomAction] =
            isEnabled && contextMenu != nil ? [NSAccessibilityCustomAction(name: title) { [weak self] in MainActor.assumeIsolated { self?.showContextMenu() == true } }] : []
        button.setAccessibilityCustomActions(actions)
    }

    private func showContextMenu() -> Bool {
        switch (statusItem?.button, contextMenu) {
        case (let button?, let menu?) where isEnabled && (unsafe button.window) != nil:
            let previous = activeContextMenu
            activeContextMenu = menu
            defer { activeContextMenu = previous }
            menu.popUp(positioning: nil, at: NSPoint(x: 0, y: button.bounds.height + contextMenuVerticalOffset), in: button)
            return true
        default: return false
        }
    }

    private static func isPrimaryClick(_ event: NSEvent) -> Bool { event.type == .leftMouseDown && (!event.modifierFlags.contains(.control) || event.modifierFlags.contains(.command)) }

    private func itemContains(_ event: NSEvent) -> Bool {
        (event.window == nil || event.window === (unsafe statusItem?.button?.window))
            && itemFrame?.contains(event.window?.convertPoint(toScreen: event.locationInWindow) ?? event.locationInWindow) == true
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

package enum StatusItemPreferenceKeys: Sendable {
    public static func visibleKey(autosaveName: String) -> String { "NSStatusItem Visible \(autosaveName)" }

    public static func visibleCCKey(autosaveName: String) -> String { "NSStatusItem VisibleCC \(autosaveName)" }

    public static func preferredPositionKey(autosaveName: String) -> String { "NSStatusItem Preferred Position \(autosaveName)" }

    public static func preservedValues(for autosaveName: String, in defaults: UserDefaults = .standard) -> [String: Any] {
        Dictionary(
            uniqueKeysWithValues: [visibleKey(autosaveName: autosaveName), visibleCCKey(autosaveName: autosaveName), preferredPositionKey(autosaveName: autosaveName)].compactMap { key in
                defaults.object(forKey: key).map { value in (key, value) }
            })
    }

    static func restore(_ values: [String: Any], into defaults: UserDefaults = .standard) { values.forEach { key, value in defaults.set(value, forKey: key) } }
}
