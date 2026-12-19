internal import Algorithms
internal import AppKit
internal import CasePathsCore
internal import Color
internal import Concurrency
internal import CoreGraphics
internal import Desktop
internal import Encoding
internal import Interface
internal import OverlayLayout
internal import SwiftUI
internal import Tagged
internal import WindowServer
internal import os

// --- [SERVICES] ------------------------------------------------------------------------

class GlassVariantPanel: SurfacePanelWindow {
    private let glassVariant: @MainActor () -> Int?
    private let originalVariants = NSMapTable<NSGlassEffectView, NSNumber>.weakToStrongObjects()

    override var contentView: NSView? { didSet { refreshGlass() } }

    init(glassVariant: @escaping @MainActor () -> Int?) {
        self.glassVariant = glassVariant
        super.init(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
    }

    func refreshGlass() {
        contentView?.needsDisplay = true
        switch contentView.flatMap(Self.glass(in:)) {
        case let glass?:
            switch (glassVariant(), originalVariants.object(forKey: glass), glass.overlayVariant) {
            case (let variant?, let stored, let original?):
                originalVariants.setObject(stored ?? NSNumber(value: original), forKey: glass)
                _ = glass.applyVariant(variant)
            case (nil, let original?, _):
                _ = glass.applyVariant(original.intValue)
                originalVariants.removeObject(forKey: glass)
            default: ()
            }
            glass.needsDisplay = true
        case nil: ()
        }
    }

    private static func glass(in root: NSView) -> NSGlassEffectView? { root as? NSGlassEffectView ?? root.subviews.firstNonNil(glass(in:)) }
}

final class ActiveGlassPanel: GlassVariantPanel {
    static var isSupported: Bool { NSPanel.instancesRespond(to: #selector(getter: Self.activeAppearanceIgnoringKeyFocus)) }

    private let forcesActiveAppearance: @MainActor () -> Bool

    @objc(_hasActiveAppearanceIgnoringKeyFocus) private var activeAppearanceIgnoringKeyFocus: Bool { forcesActiveAppearance() }

    init(glassVariant: @escaping @MainActor () -> Int?, forcesActiveAppearance: @escaping @MainActor () -> Bool = { false }) {
        self.forcesActiveAppearance = forcesActiveAppearance
        super.init(glassVariant: glassVariant)
    }
}

@MainActor final class HUDPresenter {
    // --- [SURFACES]

    private let clock: any Clock<Duration>
    private let send: @Sendable (DesktopEvent) -> Void
    private let logger = Logger(subsystem: "WindowControl", category: "HUD")
    private var settings: WindowSettings.Overlays
    private var lockScreen: LockScreenSpace?
    private lazy var managedPanels = NSHashTable<GlassVariantPanel>.weakObjects()
    private lazy var radial = RadialMenuOverlayController(configuration: settings.radial, makePanel: makePanel, spaceBinder: bindSpace, onTap: { [send] in send(.input(.radialCycleAdvance)) })
    private lazy var zonePreview = ZonePreviewOverlayController(configuration: settings.zones, makePanel: makePanel, spaceBinder: bindSpace)
    private lazy var focusBorder = FocusBorderOverlayController(configuration: settings.focusBorder, makePanel: makePanel, spaceBinder: bindSpace)
    private var navigation: [UUID: WorkspaceNavigationController] = [:]
    private lazy var switcher: SurfacePanel<SwitcherPanelView?> = panel(SwitcherPanelView.profile)
    private var switcherPresentation: (session: UInt64, columns: Int, display: DisplayFrame.ID?)?
    private var latestSwitcherSession: UInt64?
    private lazy var zoneEditor: SurfacePanel<ZoneEditorPanel?> = panel(Self.editorProfile, cancelling: .zoneEditCancel)
    private lazy var workspaceCapture: SurfacePanel<DesktopCapturePanel?> = panel(Self.editorProfile, cancelling: .workspaceCaptureCancel)
    private lazy var toast: SurfacePanel<FlashToast?> = panel(.hud)
    private var menuSample: MenuBarClearance?
    private lazy var notchBehavior = NotchBehavior { [weak self] screen in
        self?.menuSample.flatMap { $0.displayID == screen.cgDirectDisplayID ? $0 : nil } ?? NotchBehavior.defaultMenuBarClearance(on: screen)
    }
    private lazy var notchToast: SurfacePanel<FlashToast?> = {
        var profile = PanelProfile.notch
        profile.allowsKeyWindow = false
        profile.ignoresMouseEvents = true
        profile.prefersMouseMovedEvents = false
        profile.dismissal = .manual
        return SurfacePanel(profile: profile, notchBehavior: notchBehavior, makePanel: makePanel, spaceBinder: bindSpace) { FlashToast?.none }
    }()
    private var toastDismissal: Task<Void, any Error>?
    private var toastSwitcherSession: UInt64?

    private var makePanel: @MainActor () -> SurfacePanelWindow {
        { [weak self] in
            let variant: @MainActor () -> Int? = { [weak self] in self?.settings.glassVariant }
            let panel =
                ActiveGlassPanel.isSupported
                ? ActiveGlassPanel(glassVariant: variant, forcesActiveAppearance: { [weak self] in self?.settings.forcesActiveAppearance ?? false }) : GlassVariantPanel(glassVariant: variant)
            self?.managedPanels.add(panel)
            return panel
        }
    }

    private var bindSpace: @MainActor @Sendable (NSWindow) -> Void {
        { [weak self] window in
            switch self?.bindingFailure(for: window) {
            case let error?: self?.logger.error("\(String(describing: error), privacy: .public)")
            case nil: ()
            }
        }
    }

    nonisolated init(clock: any Clock<Duration>, settings: WindowSettings.Overlays, send: @escaping @Sendable (DesktopEvent) -> Void) {
        self.clock = clock
        self.send = send
        self.settings = settings
    }

    // --- [PRESENTATION]

    func animateProxy(
        _ items: [ProxyAnimationItem], policy: FrameMotionPolicy, rendering: WindowMotion.ProxyRendering, on connection: ServerConnection,
        apply: @Sendable () async -> (writes: [CGWindowID: FrameWriteOutcome], failures: [WindowServerError])
    ) async -> (writes: [CGWindowID: FrameWriteOutcome], failures: [WindowServerError]) {
        let captures = rendering == .native ? [:] : await ProxyAnimatorController.capture(items, on: connection, pixelBudget: settings.proxyPixelBudget)
        let strategy: ProxyAnimatorStrategy =
            switch (rendering, captures.isEmpty) {
            case (.native, _), (_, true): .windowServerTransform(connection)
            case (.shader, false): .sampledProxy(connection)
            case (.combined, false): .hybrid(connection)
            }
        let items = captures.isEmpty ? items : proxyPaintOrder(items, on: connection)
        let style = settings.proxy
        let bleed = 2 / (NSScreen.screens.map(\.backingScaleFactor).min() ?? 1)
        let shadowExtent = CGFloat(max(style.shadowFeather, 0.5)) * CGFloat(overlay_standard_falloff_extent) + bleed
        let canvas = items.reduce(CGRect.null) { bounds, item in
            let frame = item.proxy.bounds.union(item.proxy.targetBounds)
            let pad = CGFloat(item.proxy.shadowPad) + bleed
            let shadow = style.shadowColor.w > 0 ? frame.insetBy(dx: -shadowExtent, dy: -shadowExtent).offsetBy(dx: CGFloat(style.shadowOffset.x), dy: -CGFloat(style.shadowOffset.y)) : .null
            return bounds.union(frame.insetBy(dx: -pad, dy: -pad)).union(shadow)
        }
        let animation = ProxyAnimatorController(strategy: strategy, style: style, captures: captures, makePanel: makePanel, spaceBinder: bindSpace)
        let animationResult = await Result { () async throws(WindowServerError) in
            try await WindowServerError.catching {
                try await policy.timings(clock: self.clock).prefix(while: { !items.isEmpty && !$0.isFinal }).forEach { timing in
                    let presented = items.map { item in
                        var next = item
                        next.proxy.progress = Float(timing.easedProgress)
                        return next
                    }
                    try animation.update(presented, on: canvas)
                }
            }
        }
        defer { animation.dismiss() }
        let written = await apply()
        let restoration = Result { () throws(WindowServerError) in try animation.restore(items) }
        let animationFailure: WindowServerError? =
            switch animationResult {
            case .success: nil
            case .failure(let error): error
            }
        let restorationFailure: WindowServerError? =
            switch restoration {
            case .success: nil
            case .failure(let error): error
            }
        let failures = [animationFailure].compactMap(\.self) + written.failures + [restorationFailure].compactMap(\.self)
        return (written.writes, failures)
    }

    func configure(_ next: WindowSettings.Overlays) throws(WindowServerError) {
        let supportedLevel = next.lockScreenLevel.flatMap { LockScreenSpace.isAvailable() ? $0 : nil }
        switch supportedLevel {
        case let level? where settings.lockScreenLevel != level || lockScreen == nil:
            let replacement = try LockScreenSpace(level: level)
            let windows = managedPanels.allObjects.filter(\.isVisible)
            let ids = windows.compactMap { window in CGWindowID(exactly: window.windowNumber) }.filter { $0 != kCGNullWindowID }
            let rejected: WindowServerError? = ids.isEmpty || replacement.bind(ids) ? nil : .init(.refused)
            switch rejected {
            case let error?:
                let rollback: WindowServerError? = lockScreen?.bind(ids) == false ? .init(.refused) : nil
                throw rollback.map { failure in WindowServerError(.attempts([error, failure])) } ?? error
            case nil: ()
            }
            lockScreen = consume replacement
        case _?: ()
        case nil: lockScreen = nil
        }
        let previous = exchange(&settings, with: next)
        switch (previous.glassVariant != next.glassVariant, previous.forcesActiveAppearance != next.forcesActiveAppearance) {
        case (false, false): ()
        default: managedPanels.allObjects.forEach { $0.refreshGlass() }
        }
        switch previous.radial {
        case let prior where prior == next.radial: ()
        default: radial.configure(next.radial)
        }
        switch previous.zones {
        case let prior where prior == next.zones: ()
        default: zonePreview.configuration = next.zones
        }
        switch previous.focusBorder {
        case let prior where prior == next.focusBorder: ()
        default: do throws(WindowServerError) { try focusBorder.configure(next.focusBorder) } catch { logger.error("\(String(describing: error), privacy: .public)") }
        }
    }

    private func proxyPaintOrder(_ items: [ProxyAnimationItem], on connection: ServerConnection) -> [ProxyAnimationItem] {
        let byID = Dictionary(items.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let ordered = connection.windows(reading: [.onscreen]).reversed().compactMap { byID[$0.id] }
        let orderedIDs = Set(ordered.map(\.id))
        return items.filter { !orderedIDs.contains($0.id) } + ordered
    }

    private func bindingFailure(for window: NSWindow) -> WindowServerError? {
        switch (lockScreen?.spaceID, window.windowNumber) {
        case (.some, 1...) where lockScreen?.bind(window) == false: .init(.refused)
        default: nil
        }
    }

    func refreshNavigation(_ projection: WorkspaceNavigation?, on display: UUID, accent: PerceptualColor?) {
        switch projection {
        case let projection?:
            let overlay = navigation[display] ?? WorkspaceNavigationController(makePanel: makePanel, spaceBinder: bindSpace, send: send)
            navigation[display] = overlay
            overlay.show(projection, configuration: settings.navigation, accent: accent.map(AdaptiveColor.init(uniform:)))
        case nil: navigation.removeValue(forKey: display)?.hide()
        }
    }

    func shutdown() {
        latestSwitcherSession = nil
        dismissToast()
        lockScreen = nil
    }

    func presentSwitcherActivationFailure(_ failure: WindowControlError, session: UInt64, on displayID: DisplayFrame.ID?, for duration: Duration, clearance: MenuBarClearance?) {
        let detail: String? =
            switch (failure.reason, failure.reason[case: \.windowServer]?.reason) {
            case _ where latestSwitcherSession != session: nil
            case (.cancelled, _), (_, .cancelled): nil
            case (.windowNotFound, _), (_, .absent), (_, .noSuchProcess): String(localized: "The selected target is no longer available.")
            default: failure.localizedDescription
            }
        switch detail {
        case let subtitle?: flash(FlashToast(title: String(localized: "Couldn’t switch"), subtitle: subtitle), on: displayID, for: duration, clearance: clearance, switcherSession: session)
        case nil: ()
        }
    }

    func perform(_ effect: DesktopEffect, policy: DesktopPolicy, connection: ServerConnection, accent: PerceptualColor? = nil, clearance: MenuBarClearance? = nil) throws(WindowServerError) {
        switch effect {
        case .presentRadialMenu(let state, let selection, let canAdvance):
            radial.show(state, selection: selection, metrics: policy.radialMetrics, canAdvance: canAdvance, accent: accent.map(AdaptiveColor.init(uniform:)))
        case .hideRadialMenu: radial.hide()
        case .presentZonePreview(let snapshot, let cursor): zonePreview.present(snapshot, cursor: cursor, accent: accent.map(AdaptiveColor.init(uniform:)))
        case .hideZonePreview: zonePreview.dismiss()
        case .presentFocusBorder(let window): try focusBorder.show(window, on: connection, accent: accent)
        case .hideFocusBorder: focusBorder.hide()
        case .hideWorkspaceNavigation: exchange(&navigation, with: [:]).values.forEach { $0.hide() }
        case .presentSwitcher(let state):
            latestSwitcherSession = state.id
            switch toastSwitcherSession {
            case let session? where session != state.id: dismissToast()
            default: ()
            }
            let view = SwitcherPanelView(state: state, policy: policy, configuration: settings.switcher, capture: CaptureService(connection: connection), send: send)
            switcher.updateContent(view)
            switch switcherPresentation {
            case let current? where current == (state.id, policy.switcherColumns, state.displayID): ()
            default:
                switcherPresentation = (state.id, policy.switcherColumns, state.displayID)
                switcher.onInteractiveDismissRequest = { [send, id = state.id] _ in send(.switcherInteraction(session: id, action: .cancel)) }
                let screen = NSScreen.screens.first { $0.cgDirectDisplayID == state.displayID?.rawValue } ?? NSScreen.main
                let size = SwitcherPanelView.preferredSize(in: screen?.visibleFrame.size ?? .zero, columns: policy.switcherColumns, configuration: settings.switcher)
                switcher.show(at: .center(displayID: state.displayID?.rawValue), size: size, referenceScreen: screen)
            }
        case .hideSwitcher:
            switcherPresentation = nil
            switcher.onInteractiveDismissRequest = nil
            hide(switcher)
        case .presentZoneEditor(let edit):
            show(
                zoneEditor, ZoneEditorPanel(model: ZoneEditorModel(layout: edit.layout, referenceSize: edit.displayBounds.size, selection: edit.selectedZoneIndices), send: send),
                at: .center(displayID: edit.displayID.rawValue))
        case .hideZoneEditor: hide(zoneEditor)
        case .presentWorkspaceCapture(let capture): show(workspaceCapture, DesktopCapturePanel(draft: capture, send: send), at: .center())
        case .hideWorkspaceCapture: hide(workspaceCapture)
        case .flashToast(let title, let subtitle, let displayID): flash(FlashToast(title: title, subtitle: subtitle), on: displayID, for: policy.flashDuration, clearance: clearance)
        case .animateStrip, .refreshWorkspaceNavigation, .writeFrames, .focusWindow, .activateApplication, .hideApplication, .quitApplication, .warpCursor, .setWindowAlpha, .performSystemCommand,
            .parkWindow, .unparkWindow, .switchNativeSpace, .launchTarget, .persistWorkspaceLayout, .deleteWorkspaceLayout, .syncWindowNotifications, .reconcileHotKeys, .scheduleStashReveal,
            .cancelStashReveal, .scheduleWorkspacePlacementExpiry:
            ()
        }
    }

    private func flash(_ content: FlashToast, on displayID: DisplayFrame.ID?, for duration: Duration, clearance: MenuBarClearance?, switcherSession: UInt64? = nil) {
        menuSample = clearance
        toastSwitcherSession = switcherSession
        let clearAnchor = clearance.flatMap { clearance in
            clearance.clearSpan.map { span in
                let display = CGDisplayBounds(clearance.displayID)
                return CGRect(x: span.lowerBound, y: display.minY, width: span.upperBound - span.lowerBound, height: clearance.menuBarHeight).applying(.quartzToAppKit)
            }
        }
        let screen = settings.notchToasts ? NSScreen.screens.first { screen in screen.cgDirectDisplayID == displayID?.rawValue } ?? NSScreen.main : nil
        let (toast, placement, obsolete): (SurfacePanel<FlashToast?>, PanelPlacement, SurfacePanel<FlashToast?>) =
            switch screen {
            case let screen? where screen.safeAreaInsets.top > 0: (notchToast, .notch(geometry: NotchGeometry.resolve(for: screen, clearance: clearance)), self.toast)
            case .some, nil:
                (
                    self.toast, clearAnchor.map { anchor in PanelPlacement.anchored(rect: anchor, edge: .bottom, flipIfOverflow: false) } ?? .screenEdge(edge: .top, displayID: displayID?.rawValue),
                    notchToast
                )
            }
        obsolete.dismiss(animated: false)
        show(toast, content, at: placement)
        exchange(
            &toastDismissal,
            with: duration > .zero
                ? Task { [toast, clock] in
                    try await clock.sleep(for: duration)
                    toast.dismiss()
                } : nil)?.cancel()
    }

    private func dismissToast() {
        toastDismissal.take()?.cancel()
        toastSwitcherSession = nil
        toast.dismiss(animated: false)
        notchToast.dismiss(animated: false)
    }

    private func show<Content: View>(_ panel: SurfacePanel<Content?>, _ content: Content, at placement: PanelPlacement, size: CGSize? = nil) {
        panel.updateContent(content)
        panel.show(at: placement, size: size)
    }

    private func hide<Content: View>(_ panel: SurfacePanel<Content?>) {
        panel.dismiss(animated: false)
        panel.updateContent(nil)
    }

    private static var editorProfile: PanelProfile {
        var profile = PanelProfile.launcher
        profile.dismissal = PanelDismissalPolicy(dismissOnResignKey: false, dismissOnOutsideClick: false)
        return profile
    }

    private func panel<Content: View>(_ profile: PanelProfile, cancelling cancel: DesktopEvent? = nil) -> SurfacePanel<Content?> {
        let panel = SurfacePanel(profile: profile, makePanel: makePanel, spaceBinder: bindSpace) { Content?.none }
        panel.onInteractiveDismissRequest = cancel.map { [send] event in { @MainActor _ in send(event) } }
        return panel
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

private struct FlashToast: View {
    @Environment(\.theme) private var theme

    let title: String
    let subtitle: String?

    var body: some View {
        VStack(spacing: theme.spacing.xxs) {
            Text(title).font(theme.typography.headline)
            subtitle.map { line in Text(line).font(theme.typography.caption).foregroundStyle(.secondary) }
        }.padding(.horizontal, theme.spacing.lg).padding(.vertical, theme.spacing.sm)
    }
}

private struct ZoneEditorPanel: View {
    let model: ZoneEditorModel
    let send: @Sendable (DesktopEvent) -> Void

    @State private var draft: ZoneEditorModel?

    var body: some View {
        VStack {
            ZoneLayoutEditorView(model: Binding(get: { draft ?? model }, set: { edited in draft = edited }))
            HStack {
                Button("Cancel", role: .cancel) { send(.zoneEditCancel) }
                Button("Apply") {
                    let edited = draft ?? model
                    send(.zoneEditUpdate(layout: edited.layout, selectedIndices: edited.selection))
                    send(.zoneEditCommit)
                }.keyboardShortcut(.defaultAction)
            }
        }.onChange(of: model) { draft = nil }
    }
}

private struct DesktopCapturePanel: View {
    @State private var draft: DesktopCaptureEditorModel<WindowSnapshot.ID>
    let send: @Sendable (DesktopEvent) -> Void

    init(draft: DesktopCaptureEditorModel<WindowSnapshot.ID>, send: @escaping @Sendable (DesktopEvent) -> Void) {
        _draft = State(initialValue: draft)
        self.send = send
    }

    var body: some View {
        let canSave = draft.hasValidLaunchTargets && !draft.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        VStack {
            DesktopCaptureEditorView(model: $draft)
            HStack {
                Button("Cancel", role: .cancel) { send(.workspaceCaptureCancel) }
                Button("Save") { send(.execute(command: .workspace(action: .save(layout: draft.snapshot)))) }.disabled(!canSave).keyboardShortcut(.defaultAction)
            }
        }
    }
}
