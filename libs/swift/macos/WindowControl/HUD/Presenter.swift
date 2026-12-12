internal import Algorithms
internal import AppKit
internal import Appearance
internal import CoreGraphics
internal import Errors
internal import SwiftUI
internal import Tagged
internal import Windowing
internal import WindowLayout
internal import WindowServer

// --- [SERVICES] ------------------------------------------------------------------------

final class ActiveGlassPanel: SurfacePanelWindow {
    private let glassVariant: Int?

    override var contentView: NSView? { didSet { _ = glassVariant.flatMap { variant in contentView.flatMap(Self.glass(in:)).map { glass in glass.applyVariant(variant) } } } }

    @objc(_hasActiveAppearanceIgnoringKeyFocus) private var activeAppearanceIgnoringKeyFocus: Bool { true }

    init(glassVariant: Int?) {
        self.glassVariant = glassVariant
        super.init(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
    }

    private static func glass(in root: NSView) -> NSGlassEffectView? { root as? NSGlassEffectView ?? root.subviews.firstNonNil(glass(in:)) }
}

@MainActor final class HUDPresenter {
    // --- [SURFACES]

    private let clock: any Clock<Duration>
    private let send: @Sendable (DesktopEvent) -> Void
    private let focusBorderConfiguration: FocusBorderConfiguration
    private let glassVariant: Int?
    private let lockScreen: LockScreenSpace?
    private lazy var radial = RadialMenuOverlayController(makePanel: makePanel, spaceBinder: bindSpace, onTap: { [send] in send(.radialCycleAdvance) })
    private lazy var zonePreview = ZonePreviewOverlayController(makePanel: makePanel, spaceBinder: bindSpace)
    private lazy var focusBorder = FocusBorderOverlayController(configuration: focusBorderConfiguration, makePanel: makePanel, spaceBinder: bindSpace)
    private lazy var stripPeeks = StripEdgePeekOverlayController(makePanel: makePanel, spaceBinder: bindSpace, onCenter: { [send] column in send(.stripCentered(columnID: column)) })
    private lazy var switcher: SurfacePanel<SwitcherPanelView?> = panel(.popover, profile: SwitcherPanelView.profile, cancelling: .switcherCancel)
    private lazy var zoneEditor: SurfacePanel<ZoneEditorPanel?> = panel(.launcher, cancelling: .zoneEditCancel)
    private lazy var toast: SurfacePanel<FlashToast?> = panel(.hud)
    private var toastDismissal: Task<Void, any Error>?

    private var makePanel: @MainActor () -> SurfacePanelWindow { { [glassVariant] in ActiveGlassPanel(glassVariant: glassVariant) } }

    private var bindSpace: @MainActor @Sendable (NSWindow) -> Void { { [weak self] window in _ = self?.lockScreen?.bind(window) } }

    nonisolated init(
        clock: any Clock<Duration>, focusBorder: FocusBorderConfiguration = FocusBorderConfiguration(), glassVariant: Int? = nil, lockScreenLevel: Int32? = nil,
        send: @escaping @Sendable (DesktopEvent) -> Void
    ) {
        self.clock = clock
        self.send = send
        self.focusBorderConfiguration = focusBorder
        self.glassVariant = glassVariant
        self.lockScreen =
            switch lockScreenLevel {
            case let level?: try? LockScreenSpace(level: level)
            case nil: nil
            }
    }

    // --- [PRESENTATION]

    func perform(_ effect: DesktopEffect, policy: DesktopPolicy, connection: ServerConnection) throws(DomainError<WindowServerReason>) {
        switch effect {
        case .presentRadialMenu(let state, let selection): radial.show(state, selection: selection, metrics: policy.radialMetrics)
        case .hideRadialMenu: radial.hide()
        case .presentZonePreview(let snapshot, let cursor): zonePreview.present(snapshot, cursor: cursor)
        case .hideZonePreview: zonePreview.dismiss()
        case .presentFocusBorder(let window): try focusBorder.show(window, on: connection)
        case .hideFocusBorder: focusBorder.hide()
        case .presentStripEdgePeeks(let peeks, let displayBounds): stripPeeks.show(peeks, on: displayBounds)
        case .hideStripEdgePeeks: stripPeeks.hide()
        case .presentSwitcher(let state):
            show(switcher, SwitcherPanelView(state: state, policy: policy, capture: CaptureService(connection: connection), send: send), at: .center(), size: SwitcherPanelView.size)
        case .hideSwitcher: hide(switcher)
        case .presentZoneEditor(let edit):
            show(
                zoneEditor, ZoneEditorPanel(model: ZoneEditorModel(layout: edit.layout, referenceSize: edit.displayBounds.size, selection: edit.selectedZoneIndices), send: send),
                at: .center(displayID: edit.displayID.rawValue))
        case .hideZoneEditor: hide(zoneEditor)
        case .flashToast(let title, let subtitle, let displayID): flash(FlashToast(title: title, subtitle: subtitle), on: displayID, for: policy.flashDuration)
        case .writeFrames, .focusWindow, .warpCursor, .setWindowAlpha, .setWindowTransform, .performSystemCommand, .parkWindow, .unparkWindow, .switchNativeSpace, .launchTarget,
            .persistWorkspaceLayout, .deleteWorkspaceLayout, .syncWindowNotifications, .scheduleStashReveal, .cancelStashReveal:
            ()
        }
    }

    private func flash(_ content: FlashToast, on displayID: DisplayFrame.ID?, for duration: Duration) {
        show(toast, content, at: .screenEdge(edge: .top, displayID: displayID?.rawValue))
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

    private func panel<Content: View>(_ archetype: PanelArchetype, profile: PanelProfile? = nil, cancelling cancel: DesktopEvent? = nil) -> SurfacePanel<Content?> {
        let panel = SurfacePanel(archetype: archetype, profileOverride: profile, makePanel: makePanel, spaceBinder: bindSpace) { Content?.none }
        panel.onDismiss = { [send] reason in _ = (reason == .programmatic ? nil : cancel).map(send) }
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
