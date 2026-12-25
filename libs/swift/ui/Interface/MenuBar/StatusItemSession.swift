public import AppKit
internal import AsyncAlgorithms
internal import Concurrency
internal import CoreGraphics
internal import Desktop
internal import Observation
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

public enum StatusItemVisibility: Hashable, Sendable {
    case visible
    case displacedByManager
    case blockedBySystem
    case hiddenNoProxy
    case obscured
    case unknown
}

public struct StatusItemPresentation: Equatable, Sendable {
    public enum Artwork: Equatable, Sendable {
        case image(NSImage)
        case glyph(StatusItemGlyphSpec)
    }

    public var artwork: Artwork?
    public var title: LocalizedStringResource?
    public var accessibilityValue: LocalizedStringResource?

    public init(artwork: Artwork? = nil, title: LocalizedStringResource? = nil, accessibilityValue: LocalizedStringResource? = nil) {
        self.artwork = artwork
        self.title = title
        self.accessibilityValue = accessibilityValue
    }
}

package struct StatusLayerWindowSnapshot: Equatable, Sendable {
    public let ownerPID: pid_t
    public let bounds: CGRect
    public let alpha: Double

    public init(ownerPID: pid_t, bounds: CGRect, alpha: Double) {
        self.ownerPID = ownerPID
        self.bounds = bounds
        self.alpha = alpha
    }
}

package struct DisplayMenuBarStrip: Equatable, Sendable {
    public let displayID: CGDirectDisplayID
    public let quartzRect: CGRect

    public init(displayID: CGDirectDisplayID, quartzRect: CGRect) {
        self.displayID = displayID
        self.quartzRect = quartzRect
    }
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
            switch isEnabled == oldValue ? nil : isEnabled {
            case .some: applyEnabledState()
            case nil: break
            }
        }
    }

    public var contextMenu: NSMenu? { didSet { statusItem?.button.map(updateAccessibilityActions) } }

    private var statusItem: NSStatusItem?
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

    public var isPresented: Bool { panel?.isPresented == true }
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

    public func install(_ initialPresentation: StatusItemPresentation = .init(), accessibilityLabel: LocalizedStringResource? = nil, installsEditMenu: Bool = true) {
        switch statusItem {
        case .some: break
        case nil:
            let item = NSStatusBar.system.statusItem(withLength: targetLength)
            item.autosaveName = autosaveName

            statusItem = item
            item.button?.setAccessibilityLabel(accessibilityLabel.map { String(localized: $0) })
            applyEnabledState()
            updatePresentation(presentation?() ?? initialPresentation)
            installMonitors()
            observePresentation()
            switch primaryAction {
            case .panel, .action: item.button?.addTarget(self, action: #selector(handlePrimaryAction), for: .primaryActionTriggered)
            case .menu: break
            }
            switch panel {
            case .some where installsEditMenu:
                let application = NSApplication.shared
                let menu = application.mainMenu ?? NSMenu()
                menu.installEditMenu()
                switch application.mainMenu {
                case nil: application.mainMenu = menu
                case .some: break
                }
            default: break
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

    public func setVisible(_ visible: Bool) { statusItem?.isVisible = visible }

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

    public func visibilityState() -> StatusItemVisibility {
        statusItem.map { item in
            let statusWindow = unsafe item.button?.window
            let occluded = statusWindow.map { window in !window.occlusionState.contains(.visible) } ?? false
            return StatusItemVisibilityProbe.probeObserved(
                isItemVisible: item.isVisible, itemFrame: itemFrame, isWindowOccluded: occluded, barHeight: item.statusBar?.thickness ?? NSStatusBar.system.thickness)
        } ?? .hiddenNoProxy
    }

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

    public func showPanel() { openSession(NSWorkspace.shared.isVoiceOverEnabled ? .accessibilityFocus : .reset) }

    public func togglePanel() { isPresented ? dismissPanel() : showPanel() }

    public func dismissPanel(animated: Bool = true) { panel?.dismiss(reason: .programmatic, animated: animated) }

    public func updateContent(_ content: Content) { panel?.updateContent(content) }

    private func openSession(_ input: FocusInputEvent) {
        requestedInput = input
        defer { requestedInput = nil }
        (statusItem as AnyObject?)?.beginExpandedInterfaceSession?(eventTimestamp: .greatestFiniteMagnitude)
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
        case .panel where isPresented: dismissPanel()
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
        case .close: dismissPanel()
        case .contextMenu:
            session.cancel()
            Task { [weak self] in _ = self?.showContextMenu() }
        case .keep: break
        }
        (isPresented ? nil : session)?.cancel()
    }

    public func statusItemDidEndExpandedInterfaceSession(_ statusItem: NSStatusItem, animated: Bool) {
        switch self.statusItem {
        case let installed? where installed === statusItem && statusItem.expandedInterfaceSession == nil && isPresented && !isPinned: dismissPanel(animated: animated)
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
        case .some where Self.isPrimaryClick(event) && itemContains(event): dismissPanel()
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

package enum StatusItemVisibilityProbe: Sendable {
    public static let defaultMenuBarHeight: CGFloat = 24
    private static let minimumStripHeight: CGFloat = 1
    private static let controlCenterExtensionURLString = "x-apple.systempreferences:com.apple.ControlCenter-Settings.extension"
    private static let systemStatusOwnerBlacklist: Set<pid_t> = [0]

    public static func activeMenuBarStrips(barHeight: CGFloat = defaultMenuBarHeight) -> [DisplayMenuBarStrip] {
        var displayCount: UInt32 = 0
        let countResult = unsafe CGGetActiveDisplayList(0, nil, &displayCount)
        return switch (countResult, displayCount) {
        case (.success, 1...):
            {
                var displays = [CGDirectDisplayID](repeating: 0, count: Int(displayCount))
                return switch unsafe CGGetActiveDisplayList(displayCount, &displays, &displayCount) {
                case .success:
                    displays.prefix(Int(displayCount)).map { displayID in
                        let bounds = CGDisplayBounds(displayID)
                        let strip = CGRect(x: bounds.minX, y: bounds.minY, width: bounds.width, height: max(Self.minimumStripHeight, barHeight))
                        return DisplayMenuBarStrip(displayID: displayID, quartzRect: strip)
                    }
                default: []
                }
            }()
        default: []
        }
    }

    public static func liveStatusWindows() -> [StatusLayerWindowSnapshot] {
        let targetLayer = Int(CGWindowLevelForKey(.statusWindow))
        let windowList = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]] ?? []
        let layerKey = kCGWindowLayer as String
        let pidKey = kCGWindowOwnerPID as String
        let boundsKey = kCGWindowBounds as String
        let alphaKey = kCGWindowAlpha as String
        return windowList.compactMap { entry in
            switch (entry[layerKey] as? Int, entry[pidKey] as? pid_t, entry[boundsKey] as? [String: Any]) {
            case (let layer?, let ownerPID?, let boundsMap?) where layer == targetLayer:
                CGRect(dictionaryRepresentation: boundsMap as CFDictionary).map { bounds in StatusLayerWindowSnapshot(ownerPID: ownerPID, bounds: bounds, alpha: entry[alphaKey] as? Double ?? 1) }
            default: nil
            }
        }
    }

    @MainActor public static func probeObserved(isItemVisible: Bool, itemFrame: CGRect?, isWindowOccluded: Bool, barHeight: CGFloat = NSStatusBar.system.thickness) -> StatusItemVisibility {
        let quartzBounds = itemFrame.flatMap { frame in frame.isEmpty ? nil : frame.flippedTopLeft(in: CGDisplayBounds(CGMainDisplayID())) }
        return classifyObserved(isItemVisible: isItemVisible, itemBounds: quartzBounds, isWindowOccluded: isWindowOccluded, menuBarStrips: activeMenuBarStrips(barHeight: barHeight))
    }

    public static func classifyObserved(isItemVisible: Bool, itemBounds: CGRect?, isWindowOccluded: Bool, menuBarStrips: [DisplayMenuBarStrip]) -> StatusItemVisibility {
        switch (isItemVisible, itemBounds) {
        case (false, _): .hiddenNoProxy
        case (true, nil): .unknown
        case (true, let bounds?) where bounds.isEmpty: .unknown
        case (true, let bounds?) where !menuBarStrips.contains { strip in strip.quartzRect.intersects(bounds) }: .displacedByManager
        case (true, _) where isWindowOccluded: .obscured
        case (true, _): .visible
        }
    }

    @MainActor public static func probe(isItemVisible: Bool, isAllowedInMenuBar: Bool, itemFrame: CGRect, barHeight: CGFloat = NSStatusBar.system.thickness) -> StatusItemVisibility {
        classify(
            isItemVisible: isItemVisible, isAllowedInMenuBar: isAllowedInMenuBar, itemBounds: itemFrame.flippedTopLeft(in: CGDisplayBounds(CGMainDisplayID())),
            ownerPID: ProcessInfo.processInfo.processIdentifier, statusWindows: liveStatusWindows(), menuBarStrips: activeMenuBarStrips(barHeight: barHeight))
    }

    public static func classify(
        isItemVisible: Bool, isAllowedInMenuBar: Bool, itemBounds: CGRect, ownerPID: pid_t, statusWindows: [StatusLayerWindowSnapshot], menuBarStrips: [DisplayMenuBarStrip]
    ) -> StatusItemVisibility {
        let center = CGPoint(x: itemBounds.midX, y: itemBounds.midY)
        let isCovered = statusWindows.contains { window in window.ownerPID != ownerPID && !systemStatusOwnerBlacklist.contains(window.ownerPID) && window.alpha > 0 && window.bounds.contains(center) }
        return switch (isAllowedInMenuBar, isItemVisible) {
        case (false, _): .blockedBySystem
        case (true, false): .hiddenNoProxy
        case (true, true): !itemBounds.isEmpty && !isCovered && menuBarStrips.contains { strip in strip.quartzRect.intersects(itemBounds) } ? .visible : .displacedByManager
        }
    }

    @MainActor @discardableResult public static func openMenuBarSystemSettings() -> Bool { URL(string: controlCenterExtensionURLString).map { NSWorkspace.shared.open($0) } ?? false }
}
