public import AppKit
internal import AsyncAlgorithms
internal import Concurrency
internal import CoreGraphics
internal import Observation
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

public enum StatusItemVisibility: Hashable, Sendable {
    case visible
    case displacedByManager
    case blockedBySystem
    case hiddenNoProxy
}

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

// --- [MODELS] --------------------------------------------------------------------------

package struct StatusLayerWindowSnapshot: Equatable, Sendable {
    public let ownerPID: pid_t
    let number: Int?
    public let bounds: CGRect
    public let alpha: Double
    public let zOrder: Int

    public init(ownerPID: pid_t, bounds: CGRect, alpha: Double, zOrder: Int, number: Int? = nil) {
        self.ownerPID = ownerPID
        self.number = number
        self.bounds = bounds
        self.alpha = alpha
        self.zOrder = zOrder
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

// --- [SERVICES] ------------------------------------------------------------------------

@MainActor @Observable public final class StatusItemSession<Content: View>: NSObject, @MainActor NSStatusItemExpandedInterfaceDelegate {
    // --- [SESSION]

    private enum PrimaryAction {
        case panel
        case menu(NSMenu)
        case action(@MainActor () -> Void)
    }

    private static var contextMenuVerticalOffset: CGFloat { 4 }

    public var isPresented: Bool { panel?.isPresented == true }
    public var isEnabled = true {
        didSet {
            switch isEnabled {
            case oldValue: break
            default: applyEnabledState()
            }
        }
    }

    public var contextMenu: NSMenu?

    private var statusItem: NSStatusItem?
    private let panel: SurfacePanel<Content>?
    private let overlays: OverlayController?
    private let autosaveName: String
    private let targetLength: CGFloat
    private let defaults: UserDefaults
    private let primaryAction: PrimaryAction
    private let glyph: (@MainActor () -> StatusItemGlyphSpec?)?
    private let renderer = StatusItemGlyphRenderer()
    private var statusAnchor: PanelPlacement.StatusAnchor?
    private var clickMonitor: EventMonitor?
    private var terminationObserver: NotificationCenter.ObservationToken?
    private var screensObserver: NotificationCenter.ObservationToken?
    private var glyphTask: Task<Void, Never>?
    private var expandedSession: NSStatusItemExpandedInterfaceSession?

    public init<MenuContent: View>(
        autosaveName: String, length: CGFloat = NSStatusItem.variableLength, profile: PanelProfile = .popover, theme: Theme = .default, overlays: OverlayController? = nil,
        defaults: UserDefaults = .standard, glyph: (@MainActor () -> StatusItemGlyphSpec?)? = nil, makePanel: @escaping @MainActor () -> SurfacePanelWindow = { SurfacePanelWindow() },
        spaceBinder: @escaping @MainActor @Sendable (NSWindow) -> Void = { _ in }, @ContentBuilder menu: () -> MenuContent = { EmptyView() }, @ContentBuilder content: () -> Content
    ) {
        self.autosaveName = autosaveName
        self.targetLength = length
        self.defaults = defaults
        let controller = overlays ?? OverlayController()
        let panelHost = SurfacePanel(profile: profile, theme: theme, makePanel: makePanel, spaceBinder: spaceBinder, content: content)
        panelHost.root = .independent(overlays: controller)
        self.panel = panelHost
        self.overlays = controller
        self.primaryAction = .panel
        self.glyph = glyph
        self.contextMenu = MenuContent.self == EmptyView.self ? nil : NSHostingMenu(rootView: menu())
        super.init()
        controller.setRenderActivity(.paused)
        panelHost.onPresentationChanged = { [weak self] showing in self?.panelPresentationChanged(showing) }
        panelHost.onFittingSizeChange = { [weak self] in self?.refitPanel() }
        panelHost.ignoresOutsideClick = { [weak self] event in
            self?.statusItem?.button.map { button in
                switch unsafe button.window {
                case let window? where event.window === window: button.bounds.contains(button.convert(event.locationInWindow, from: nil))
                default: false
                }
            } ?? false
        }
    }

    public init(autosaveName: String, menu: NSMenu, length: CGFloat = NSStatusItem.variableLength, defaults: UserDefaults = .standard, glyph: (@MainActor () -> StatusItemGlyphSpec?)? = nil)
    where Content == EmptyView {
        self.autosaveName = autosaveName
        self.targetLength = length
        self.defaults = defaults
        self.panel = nil
        self.overlays = nil
        self.primaryAction = .menu(menu)
        self.glyph = glyph
        super.init()
    }

    public init(
        autosaveName: String, length: CGFloat = NSStatusItem.variableLength, defaults: UserDefaults = .standard, glyph: (@MainActor () -> StatusItemGlyphSpec?)? = nil,
        action: @escaping @MainActor () -> Void
    ) where Content == EmptyView {
        self.autosaveName = autosaveName
        self.targetLength = length
        self.defaults = defaults
        self.panel = nil
        self.overlays = nil
        self.primaryAction = .action(action)
        self.glyph = glyph
        super.init()
    }

    isolated deinit { tearDownSession() }

    public func install(glyph image: NSImage? = nil, accessibilityTitle: LocalizedStringResource? = nil, installsEditMenu: Bool = true) {
        switch statusItem {
        case .some: break
        case nil:
            let preserved = StatusItemPreferenceKeys.preservedValues(for: autosaveName, in: defaults)
            let item = NSStatusBar.system.statusItem(withLength: 0)
            item.autosaveName = autosaveName
            StatusItemPreferenceKeys.restore(preserved, into: defaults)
            item.length = targetLength

            statusItem = item
            item.button.map { button in
                button.image = glyph?().map(renderer.image(for:)) ?? image
                button.setAccessibilityTitle(accessibilityTitle.map { String(localized: $0) })
                installAccessibilityAction(on: button)
            }
            switch (panel, installsEditMenu) {
            case (.some, _) where installsEditMenu: EditMenu.install()
            default: break
            }
            applyEnabledState()
            installMonitors()
            observeGlyph(initialImage: image)
        }
    }

    public func setVisible(_ visible: Bool) { statusItem?.isVisible = visible }

    public func updateGlyph(_ image: NSImage?, title: String? = nil) {
        statusItem?.button.map { button in
            button.image = image
            title.map { button.title = $0 }
            button.imagePosition = button.title.isEmpty ? .imageOnly : .imageLeading
        }
    }

    public func updateContent(_ content: Content) { panel?.updateContent(content) }

    public func setHighlight(_ highlighted: Bool) { statusItem?.button?.highlight(highlighted) }

    public func visibilityState() -> StatusItemVisibility {
        statusItem.map { item in
            let number = unsafe item.button?.window?.windowNumber
            return StatusItemVisibilityProbe.probe(isItemVisible: item.isVisible, windowNumber: number.flatMap { $0 > 0 ? $0 : nil })
        } ?? .hiddenNoProxy
    }

    public func dismissPanel(animated: Bool = true) {
        panel?.dismiss(reason: .programmatic, animated: animated)
        cancelExpandedSession()
    }

    public func tearDownSession() {
        glyphTask.take()?.cancel()
        clickMonitor.take()?.cancel()
        terminationObserver.take().map(NotificationCenter.default.removeObserver)
        screensObserver.take().map(NotificationCenter.default.removeObserver)
        panel?.dismiss(reason: .closed, animated: false)
        cancelExpandedSession()
        statusItem.take().map { item in
            item.expandedInterfaceDelegate = nil
            item.menu = nil
            item.button?.removeTarget(self, action: #selector(handlePrimaryAction), for: .primaryActionTriggered)
            NSStatusBar.system.removeStatusItem(item)
        }
    }

    // --- [EXPANDED_INTERFACE]

    public func statusItem(_ statusItem: NSStatusItem, didBegin session: NSStatusItemExpandedInterfaceSession) {
        switch self.statusItem {
        case let installed? where installed === statusItem && isEnabled:
            expandedSession = session
            presentAttachedPanel(relativeTo: statusItem.button, openingEvent: NSApp.currentEvent)
        default: session.cancel()
        }
    }

    public func statusItemDidEndExpandedInterfaceSession(_ statusItem: NSStatusItem, animated: Bool) {
        switch (statusItem.expandedInterfaceSession, expandedSession) {
        case (nil, .some) where self.statusItem === statusItem:
            expandedSession = nil
            panel?.dismiss(reason: .programmatic, animated: animated)
        default: break
        }
    }

    @objc private func handlePrimaryAction() {
        switch primaryAction {
        case .action(let handler) where isEnabled: handler()
        default: break
        }
    }

    private func presentAttachedPanel(relativeTo button: NSStatusBarButton?, openingEvent: NSEvent?) {
        let input: FocusInputEvent? = openingEvent.flatMap { event in
            switch event.type {
            case .keyDown, .keyUp: .keyDown
            case .leftMouseDown, .rightMouseDown, .otherMouseDown, .leftMouseUp, .rightMouseUp, .otherMouseUp: .pointerDown
            default: nil
            }
        }
        panel?.show(relativeToStatusAnchor: button, statusAnchor: &statusAnchor) { window in input.map { FocusModalityTracker.for(window).record($0) } }
    }

    private func refitPanel() {
        switch panel {
        case let panel? where panel.isPresented: panel.show(relativeToStatusAnchor: statusItem?.isVisible == true ? statusItem?.button : nil, statusAnchor: &statusAnchor)
        default: break
        }
    }

    private func panelPresentationChanged(_ showing: Bool) {
        setHighlight(showing)
        switch (expandedSession, overlays) {
        case _ where showing: break
        default:
            cancelExpandedSession()
            overlays?.dismissAll()
            overlays?.setRenderActivity(.paused)
        }
    }

    private func cancelExpandedSession() { expandedSession.take()?.cancel() }

    // --- [BUTTON]

    private func applyEnabledState() {
        statusItem.map { item in
            item.button?.appearsDisabled = !isEnabled
            item.button?.removeTarget(self, action: #selector(handlePrimaryAction), for: .primaryActionTriggered)

            switch primaryAction {
            case _ where !isEnabled:
                dismissPanel(animated: false)
                item.expandedInterfaceDelegate = nil
                item.menu = nil
            case .panel:
                item.menu = nil
                item.expandedInterfaceDelegate = self
            case .menu(let menu):
                item.expandedInterfaceDelegate = nil
                item.menu = menu
            case .action:
                item.expandedInterfaceDelegate = nil
                item.menu = nil
                item.button?.addTarget(self, action: #selector(handlePrimaryAction), for: .primaryActionTriggered)
            }
        }
    }

    private func installAccessibilityAction(on button: NSStatusBarButton) {
        let title = String(localized: "Show Menu", bundle: .module)
        let action = NSAccessibilityCustomAction(name: title) { [weak self] in MainActor.assumeIsolated { self?.triggerContextMenuOrPrimaryAction() ?? false } }
        button.setAccessibilityCustomActions([action])
    }

    private func triggerContextMenuOrPrimaryAction() -> Bool {
        switch (statusItem?.button, contextMenu, primaryAction) {
        case (let button?, let menu?, _) where isEnabled, (let button?, nil, .menu(let menu)) where isEnabled:
            menu.popUp(positioning: nil, at: NSPoint(x: 0, y: button.bounds.height), in: button)
            return true
        case (.some, nil, .action(let handler)) where isEnabled:
            handler()
            return true
        case (let button?, nil, .panel) where isEnabled:
            presentAttachedPanel(relativeTo: button, openingEvent: nil)
            return true
        default: return false
        }
    }

    private func installMonitors() {
        clickMonitor = EventMonitor.local(matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown]) { [weak self] event in
            let isSecondary = event.type != .leftMouseDown || event.modifierFlags.contains(.control)
            switch (self?.isEnabled, self?.contextMenu, self?.statusItem?.button) {
            case (let enabled?, let menu?, let button?) where enabled && isSecondary:
                switch unsafe button.window {
                case let window? where event.window === window && button.bounds.contains(button.convert(event.locationInWindow, from: nil)):
                    menu.popUp(positioning: nil, at: NSPoint(x: 0, y: button.bounds.height + Self.contextMenuVerticalOffset), in: button)
                    return nil
                default: return event
                }
            default: return event
            }
        }
        let center = NotificationCenter.default
        terminationObserver = center.addObserver(of: NSApplication.shared, for: NSApplication.WillTerminateMessage.self) { [weak self] _ in self?.tearDownSession() }
        screensObserver = center.addObserver(of: NSApplication.shared, for: NSApplication.DidChangeScreenParametersMessage.self) { [weak self] _ in self?.refitPanel() }
    }

    private func observeGlyph(initialImage: NSImage?) {
        glyphTask = glyph.map { glyph in
            let observed = Observations(glyph)
            return Task { @MainActor [weak self] in
                await observed.removeDuplicates().forEach { spec in
                    switch self {
                    case let owner? where !Task.isCancelled: owner.updateGlyph(spec.map(owner.renderer.image(for:)) ?? initialImage)
                    default: break
                    }
                }
            }
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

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
        let numberKey = kCGWindowNumber as String
        return windowList.enumerated().compactMap { index, entry in
            switch (entry[layerKey] as? Int, entry[pidKey] as? pid_t, entry[boundsKey] as? [String: Any]) {
            case (let layer?, let ownerPID?, let boundsMap?) where layer == targetLayer:
                CGRect(dictionaryRepresentation: boundsMap as CFDictionary).map { bounds in
                    StatusLayerWindowSnapshot(ownerPID: ownerPID, bounds: bounds, alpha: entry[alphaKey] as? Double ?? 1, zOrder: index, number: entry[numberKey] as? Int)
                }
            default: nil
            }
        }
    }

    @MainActor public static func probe(isItemVisible: Bool, windowNumber: Int? = nil, barHeight: CGFloat = NSStatusBar.system.thickness) -> StatusItemVisibility {
        isItemVisible
            ? classify(
                isItemVisible: true, ownerPID: ProcessInfo.processInfo.processIdentifier, statusWindows: liveStatusWindows(), menuBarStrips: activeMenuBarStrips(barHeight: barHeight),
                windowNumber: windowNumber) : .hiddenNoProxy
    }

    public static func classify(
        isItemVisible: Bool, ownerPID: pid_t, statusWindows: [StatusLayerWindowSnapshot], menuBarStrips: [DisplayMenuBarStrip], windowNumber: Int? = nil
    ) -> StatusItemVisibility {
        let ownWindows = statusWindows.filter { window in window.ownerPID == ownerPID && (windowNumber == nil || window.number == windowNumber) && window.alpha > 0 && !window.bounds.isEmpty }
        return switch ownWindows {
        case _ where !isItemVisible: .hiddenNoProxy
        case []: .blockedBySystem
        default:
            ownWindows.contains { own in
                let center = CGPoint(x: own.bounds.midX, y: own.bounds.midY)
                return menuBarStrips.contains { strip in strip.quartzRect.intersects(own.bounds) }
                    && !statusWindows.contains { foreign in
                        foreign.ownerPID != ownerPID && !systemStatusOwnerBlacklist.contains(foreign.ownerPID) && foreign.alpha > 0 && foreign.zOrder < own.zOrder && foreign.bounds.contains(center)
                    }
            } ? .visible : .displacedByManager
        }
    }

    @MainActor @discardableResult public static func openMenuBarSystemSettings() -> Bool { URL(string: controlCenterExtensionURLString).map { NSWorkspace.shared.open($0) } ?? false }
}
