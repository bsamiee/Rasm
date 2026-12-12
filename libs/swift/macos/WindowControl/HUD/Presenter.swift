internal import Algorithms
internal import Concurrency
internal import AppKit
internal import Interface
internal import Color
internal import CoreGraphics
internal import Desktop
internal import Encoding
internal import SwiftUI
internal import Tagged
internal import WindowServer

// --- [SERVICES] ------------------------------------------------------------------------

final class ActiveGlassPanel: SurfacePanelWindow {
    private let glassVariant: @MainActor () -> Int?

    override var contentView: NSView? {
        didSet {
            let glass: NSGlassEffectView? = contentView.flatMap { view in Self.glass(in: view) }
            _ = glassVariant().map { variant in glass?.applyVariant(variant) }
        }
    }

    @objc(_hasActiveAppearanceIgnoringKeyFocus) private var activeAppearanceIgnoringKeyFocus: Bool { true }

    init(glassVariant: @escaping @MainActor () -> Int?) {
        self.glassVariant = glassVariant
        super.init(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
    }

    private static func glass(in root: NSView) -> NSGlassEffectView? { root as? NSGlassEffectView ?? root.subviews.firstNonNil(glass(in:)) }
}

@MainActor final class HUDPresenter {
    // --- [SURFACES]

    private let clock: any Clock<Duration>
    private let send: @Sendable (DesktopEvent) -> Void
    private var settings: WindowSettings.Overlays
    private var lockScreen: LockScreenSpace?
    private lazy var radial = RadialMenuOverlayController(configuration: settings.radial, makePanel: makePanel, spaceBinder: bindSpace, onTap: { [send] in send(.radialCycleAdvance) })
    private lazy var zonePreview = ZonePreviewOverlayController(configuration: settings.zones, makePanel: makePanel, spaceBinder: bindSpace)
    private lazy var focusBorder = FocusBorderOverlayController(configuration: settings.focusBorder, makePanel: makePanel, spaceBinder: bindSpace)
    private var navigation: [UUID: WorkspaceNavigationController] = [:]
    private lazy var switcher: SurfacePanel<SwitcherPanelView?> = panel(SwitcherPanelView.profile)
    private var switcherID: UInt64?
    private lazy var zoneEditor: SurfacePanel<ZoneEditorPanel?> = panel(.launcher, cancelling: .zoneEditCancel)
    private lazy var workspaceCapture: SurfacePanel<DesktopCapturePanel?> = panel(.launcher, cancelling: .workspaceCaptureCancel)
    private lazy var toast: SurfacePanel<FlashToast?> = panel(.hud)
    private var menuSample: MenuBarClearance?
    private lazy var notchBehavior = NotchBehavior { [weak self] screen in self?.menuSample.flatMap { $0.displayID == screen.cgDirectDisplayID ? $0 : nil } ?? NotchBehavior.defaultMenuBarClearance(on: screen) }
    private lazy var notchToast: SurfacePanel<FlashToast?> = {
        var profile = PanelProfile.notch
        profile.allowsKeyWindow = false
        profile.ignoresMouseEvents = true
        profile.prefersMouseMovedEvents = false
        profile.dismissal = .manual
        return SurfacePanel(profile: profile, notchBehavior: notchBehavior, makePanel: makePanel, spaceBinder: bindSpace) { FlashToast?.none }
    }()
    private var toastDismissal: Task<Void, any Error>?

    private var makePanel: @MainActor () -> SurfacePanelWindow {
        { [weak self] in self?.settings.glassVariant == nil ? SurfacePanelWindow() : ActiveGlassPanel(glassVariant: { [weak self] in self?.settings.glassVariant }) }
    }

    private var bindSpace: @MainActor @Sendable (NSWindow) -> Void { { [weak self] window in _ = self?.lockScreen?.bind(window) } }

    nonisolated init(clock: any Clock<Duration>, settings: WindowSettings.Overlays, send: @escaping @Sendable (DesktopEvent) -> Void) {
        self.clock = clock
        self.send = send
        self.settings = settings
    }

    // --- [PRESENTATION]

    func animateProxy(
        _ items: [ProxyAnimationItem], policy: FrameMotionPolicy, rendering: WindowMotion.ProxyRendering, on connection: ServerConnection,
        apply: @Sendable () async -> [CGWindowID: FrameWriteOutcome]
    ) async -> (writes: [CGWindowID: FrameWriteOutcome], failures: [DomainError<WindowServerReason>]) {
        let canvas = items.reduce(CGRect.null) { bounds, item in bounds.union(item.proxy.bounds).union(item.proxy.targetBounds) }
        let strategy: ProxyAnimatorStrategy =
            switch rendering {
            case .native: .windowServerTransform(connection)
            case .shader: .metalProxyShader
            case .combined: .hybrid(connection)
            }
        let animation = ProxyAnimatorController(strategy: strategy, makePanel: makePanel, spaceBinder: bindSpace)
        let results = await Result { () async throws(DomainError<WindowServerReason>) in
            try await DomainError<WindowServerReason>.catching {
                try await policy.progress(clock: clock).prefix(items.isEmpty ? 0 : .max).forEach { fraction in
                    let presented = items.map { item in
                        var next = item
                        next.proxy.progress = Float(fraction)
                        return next
                    }
                    try animation.update(presented, on: canvas)
                }
            }
        }
        defer { animation.dismiss() }
        let written = await apply()
        let restoration = Result { () throws(DomainError<WindowServerReason>) in try animation.restore(items) }
        return (written, [results, restoration].compactMap { result in
            switch result {
            case .success: nil
            case .failure(let error): error
            }
        })
    }

    func configure(_ next: WindowSettings.Overlays) throws(DomainError<WindowServerReason>) {
        switch next.lockScreenLevel {
        case let level? where settings.lockScreenLevel != level || lockScreen == nil: lockScreen = try LockScreenSpace(level: level)
        case _?: break
        case nil: lockScreen = nil
        }
        let previous = exchange(&settings, with: next)
        _ = (previous.radial == next.radial ? nil : next.radial).map(radial.configure)
        _ = (previous.zones == next.zones ? nil : next.zones).map { configuration in zonePreview.configuration = configuration }
        _ = (previous.focusBorder == next.focusBorder ? nil : next.focusBorder).map(focusBorder.configure)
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
        toastDismissal.take()?.cancel()
        toast.dismiss(animated: false)
        notchToast.dismiss(animated: false)
        lockScreen = nil
    }

    func perform(
        _ effect: DesktopEffect, policy: DesktopPolicy, connection: ServerConnection, accent: PerceptualColor? = nil, clearance: MenuBarClearance? = nil
    ) throws(DomainError<WindowServerReason>) {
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
            let view = SwitcherPanelView(state: state, policy: policy, capture: CaptureService(connection: connection), send: send)
            switcher.updateContent(view)
            switch switcherID {
            case state.id: break
            default:
                switcherID = state.id
                switcher.onInteractiveDismissRequest = { [send, id = state.id] _ in send(.switcherInteraction(session: id, action: .cancel)) }
                let screen = NSScreen.screens.first { $0.cgDirectDisplayID == state.displayID?.rawValue } ?? NSScreen.main
                let size = SwitcherPanelView.preferredSize(in: screen?.visibleFrame.size ?? .zero, columns: policy.switcherColumns)
                switcher.show(at: .center(displayID: state.displayID?.rawValue), size: size, referenceScreen: screen)
            }
        case .hideSwitcher:
            switcherID = nil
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
        case .animateStrip, .refreshWorkspaceNavigation, .writeFrames, .focusWindow, .activateApplication, .hideApplication, .quitApplication, .warpCursor, .setWindowAlpha, .performSystemCommand, .parkWindow, .unparkWindow, .switchNativeSpace,
            .launchTarget, .persistWorkspaceLayout, .deleteWorkspaceLayout, .syncWindowNotifications, .reconcileHotKeys, .scheduleStashReveal, .cancelStashReveal:
            ()
        }
    }

    private func flash(_ content: FlashToast, on displayID: DisplayFrame.ID?, for duration: Duration, clearance: MenuBarClearance?) {
        menuSample = clearance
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

    private func show<Content: View>(_ panel: SurfacePanel<Content?>, _ content: Content, at placement: PanelPlacement, size: CGSize? = nil) {
        panel.updateContent(content)
        panel.show(at: placement, size: size)
    }

    private func hide<Content: View>(_ panel: SurfacePanel<Content?>) {
        panel.dismiss(animated: false)
        panel.updateContent(nil)
    }

    private func panel<Content: View>(_ profile: PanelProfile, cancelling cancel: DesktopEvent? = nil) -> SurfacePanel<Content?> {
        let panel = SurfacePanel(profile: profile, makePanel: makePanel, spaceBinder: bindSpace) { Content?.none }
        panel.onInteractiveDismissRequest = cancel.map { [send] event in { (_: PanelDismissReason) in send(event) } }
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
        VStack {
            DesktopCaptureEditorView(model: $draft)
            HStack {
                Button("Cancel", role: .cancel) { send(.workspaceCaptureCancel) }
                Button("Save") { send(.execute(command: .workspace(action: .save(layout: draft.snapshot)))) }.disabled(draft.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    .keyboardShortcut(.defaultAction)
            }
        }
    }
}
