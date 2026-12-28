internal import Algorithms
internal import AppKit
internal import AsyncAlgorithms
internal import CasePathsCore
internal import Color
internal import Concurrency
internal import CoreGraphics
internal import Desktop
internal import Encoding
internal import IdentifiedCollections
internal import Interface
internal import SwiftUI
internal import Tagged
internal import WindowServer
internal import os

// --- [TYPES] ---------------------------------------------------------------------------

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
    private let forcesActiveAppearance: @MainActor () -> Bool

    init(glassVariant: @escaping @MainActor () -> Int?, forcesActiveAppearance: @escaping @MainActor () -> Bool = { false }) {
        self.forcesActiveAppearance = forcesActiveAppearance
        super.init(glassVariant: glassVariant)
    }

    static var isSupported: Bool { NSPanel.instancesRespond(to: #selector(getter: Self.activeAppearanceIgnoringKeyFocus)) }

    @objc(_hasActiveAppearanceIgnoringKeyFocus) private var activeAppearanceIgnoringKeyFocus: Bool { forcesActiveAppearance() }
}

@MainActor final class HUDPresenter {
    private let clock: any Clock<Duration>
    private let send: @Sendable (DesktopEvent) -> Void
    private let logger = Logger(subsystem: "WindowControl", category: "HUD")
    private var settings: WindowSettings.Overlays
    private var shown = DesktopOverlays()
    private var request: UInt64 = 0
    private var style: (policy: DesktopPolicy, settings: WindowSettings.Overlays)?
    private var lockScreen: LockScreenSpace?
    private var screenSaver: Task<Void, Never>?
    private lazy var managedPanels = NSHashTable<GlassVariantPanel>.weakObjects()
    private lazy var radial = RadialMenuOverlayController(configuration: settings.radial, host: host, onTap: { [send] in send(.input(.radialCycleAdvance)) })
    private lazy var zonePreview = ZonePreviewOverlayController(configuration: settings.zones, host: host)
    private lazy var focusBorder = FocusBorderOverlayController(configuration: settings.focusBorder, host: host)
    private var navigation: [UUID: WorkspaceNavigationController] = [:]
    private lazy var switcher: SurfacePanel<SwitcherPanelView> = panel(SwitcherPanelView.profile)
    private lazy var thumbnails = SwitcherThumbnails(clock: clock)
    private var latestSwitcherSession: UInt64?
    private lazy var zoneEditor: SurfacePanel<EditorPanel<ZoneEditorModel, ZoneLayoutEditorView>> = panel(Self.editorProfile, cancelling: .interactionCancelled)
    private lazy var workspaceCapture: SurfacePanel<EditorPanel<DesktopCaptureEditorModel<WindowSnapshot.ID>, DesktopCaptureEditorView<WindowSnapshot.ID>>> = panel(
        Self.editorProfile, cancelling: .interactionCancelled)
    private lazy var toast: SurfacePanel<FlashToast> = panel(.hud)
    private var menuSample: MenuBarClearance?
    private lazy var notchBehavior = NotchBehavior { [weak self] screen in
        self?.menuSample.flatMap { $0.displayID.rawValue == screen.cgDirectDisplayID ? $0 : nil } ?? NotchBehavior.defaultMenuBarClearance(on: screen)
    }
    private lazy var notchToast: SurfacePanel<FlashToast> = {
        var profile = PanelProfile.notch
        profile.keyFocus = .never
        profile.ignoresMouseEvents = true
        profile.prefersMouseMovedEvents = false
        profile.dismissal = .manual
        return SurfacePanel(profile: profile, notchBehavior: notchBehavior, host: host)
    }()
    private var toastDismissal: Task<Void, any Error>?
    private var toastSwitcherSession: UInt64?

    nonisolated init(clock: any Clock<Duration>, settings: WindowSettings.Overlays, send: @escaping @Sendable (DesktopEvent) -> Void) {
        self.clock = clock
        self.send = send
        self.settings = settings
    }

    private var host: PanelHost {
        var host = PanelHost.live
        host.makeWindow = { [weak self] _ in
            let variant: @MainActor () -> Int? = { [weak self] in self?.settings.glassVariant }
            let panel =
                ActiveGlassPanel.isSupported
                ? ActiveGlassPanel(glassVariant: variant, forcesActiveAppearance: { [weak self] in self?.settings.forcesActiveAppearance == true }) : GlassVariantPanel(glassVariant: variant)
            self?.managedPanels.add(panel)
            return panel
        }
        host.bindSpace = { [weak self] window in do throws(WindowServerError) { try self?.lockScreen?.bind(window) } catch { self?.logger.error("\(String(describing: error), privacy: .public)") } }
        return host
    }

    private static var editorProfile: PanelProfile {
        var profile = PanelProfile.launcher
        profile.dismissal = PanelDismissalPolicy(dismissOnResignKey: false, dismissOnOutsideClick: false)
        return profile
    }

    // --- [LIFECYCLE]

    func configure(_ next: WindowSettings.Overlays) throws(WindowServerError) {
        let supportedLevel = next.lockScreenLevel.flatMap { LockScreenSpace.isAvailable ? $0 : nil }
        switch supportedLevel {
        case let level? where settings.lockScreenLevel != level || lockScreen == nil:
            let replacement = try LockScreenSpace(level: level)
            let windows = managedPanels.allObjects.filter(\.isVisible)
            let ids = windows.compactMap { window in CGWindowID(exactly: window.windowNumber) }
            do throws(WindowServerError) { try replacement.bind(ids) } catch {
                do throws(WindowServerError) { try lockScreen?.bind(ids) } catch let rollback { throw error.adding([rollback]) }
                throw error
            }
            lockScreen = consume replacement
            screenSaver = screenSaver ?? followScreenSaver()
        case _?: ()
        case nil: removeLockScreen()
        }
        let previous = exchange(&settings, with: next)
        switch (previous.glassVariant != next.glassVariant, previous.forcesActiveAppearance != next.forcesActiveAppearance) {
        case (false, false): ()
        default: managedPanels.allObjects.forEach { $0.refreshGlass() }
        }
        HUDPipelineRegistry.shared.prepare(next.shaders)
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

    func shutdown() {
        request &+= 1
        latestSwitcherSession = nil
        dismissToast()
        let last = exchange(&shown, with: DesktopOverlays())
        remove(last.panel, unlessIn: nil)
        (last.preview == nil ? nil : zonePreview)?.dismiss()
        (last.border == nil ? nil : focusBorder)?.hide()
        exchange(&navigation, with: [:]).values.forEach { overlay in overlay.hide() }
        removeLockScreen()
    }

    private func removeLockScreen() {
        lockScreen = nil
        exchange(&screenSaver, with: nil)?.cancel()
    }

    private func followScreenSaver() -> Task<Void, Never> {
        Task { [weak self] in
            await LoginSession.screenSaverChanges().forEach { isActive in
                do throws(WindowServerError) { try self?.lockScreen?.setVisible(!isActive) } catch { self?.logger.error("\(String(describing: error), privacy: .public)") }
            }
        }
    }

    // --- [PRESENTATION]

    func show(_ next: DesktopOverlays, in desktop: DesktopState, on connection: ServerConnection, accent: (Display) async -> PerceptualColor?) async {
        request &+= 1
        let turn = request
        let policy = desktop.policy
        switch policy.flashDuration {
        case ...Duration.zero where toastDismissal != nil: dismissToast()
        default: ()
        }
        let isRestyled = style.map { style in style != (policy, settings) } ?? false
        let panelChanged = isRestyled || next.panel != shown.panel
        let panelDisplay: Display? =
            switch next.panel {
            case _ where !panelChanged: nil
            case .radial(let radial, _, _): desktop.display(containing: radial.origin)
            case .switcher(let state): state.displayID.flatMap(desktop.display(id:)) ?? desktop.activeDisplay
            case .zoneEditor(let edit): desktop.display(id: edit.displayID)
            case .capture: desktop.activeDisplay
            case nil: nil
            }
        let previewDisplay = next.preview.flatMap { preview in desktop.display(id: preview.displayID) }
        let borderDisplay = next.border.flatMap(desktop.display(for:))
        let displays = Set(shown.navigation.keys).union(next.navigation.keys).filter { display in isRestyled || next.navigation[display] != shown.navigation[display] }
        let layers = [(panelChanged, panelDisplay), (next.preview != shown.preview, previewDisplay), (next.border != shown.border, borderDisplay)]
        let destinations = layers.filter { changed, _ in isRestyled || changed }.compactMap(\.1) + displays.compactMap { next.navigation[$0]?.display }
        var tints: [UUID: PerceptualColor] = [:]
        await destinations.uniqued(on: \.uuid).async.forEach { display in tints[display.uuid] = await accent(display) }
        func tint(_ display: Display?) -> PerceptualColor? { display.flatMap { tints[$0.uuid] } }
        switch turn {
        case request: ()
        default: return
        }
        let previous = exchange(&shown, with: next)
        style = (policy, settings)
        switch panelChanged {
        case true:
            remove(previous.panel, unlessIn: next.panel)
            present(next.panel, policy: policy, on: connection, accent: tint(panelDisplay).map(AdaptiveColor.init(uniform:)))
        case false: ()
        }
        switch (previous.preview, next.preview) {
        case (nil, nil): ()
        case (let old, let new) where old == new && !isRestyled: ()
        case (_, let preview?): zonePreview.present(preview, cursor: preview.cursor, accent: tint(previewDisplay).map(AdaptiveColor.init(uniform:)))
        case (.some, nil): zonePreview.dismiss()
        }
        switch (previous.border, next.border) {
        case (nil, nil): ()
        case (let old, let new) where old == new && !isRestyled: ()
        case (_, let window?):
            do throws(WindowServerError) { try focusBorder.show(window, on: connection, accent: tint(borderDisplay)) } catch {
                shown.border = nil
                focusBorder.hide()
                logger.error("Focus border unavailable: \(String(describing: error), privacy: .public)")
            }
        case (.some, nil): focusBorder.hide()
        }
        displays.forEach { display in present(next.navigation[display], on: display, accent: tints[display].map(AdaptiveColor.init(uniform:))) }
    }

    private func remove(_ panel: DesktopOverlays.Panel?, unlessIn next: DesktopOverlays.Panel?) {
        switch panel {
        case .switcher(let prior) where prior.id != next?.switcher?.id: thumbnails.reset(session: prior.id)
        default: ()
        }
        switch (panel, next) {
        case (.radial, .radial), (.switcher, .switcher), (.zoneEditor, .zoneEditor), (.capture, .capture), (nil, _): ()
        case (.radial, _): radial.hide()
        case (.zoneEditor, _): zoneEditor.dismiss(animated: false)
        case (.capture, _): workspaceCapture.dismiss(animated: false)
        case (.switcher, _):
            switcher.onInteractiveDismissRequest = nil
            switcher.dismiss(animated: false)
        }
    }

    private func present(_ panel: DesktopOverlays.Panel?, policy: DesktopPolicy, on connection: ServerConnection, accent: AdaptiveColor?) {
        switch panel {
        case .radial(let state, let selection, let canAdvance):
            radial.show(state, selection: selection, metrics: policy.radialMetrics, canAdvance: canAdvance, accent: accent, commands: policy.radialSlotCommands)
        case .switcher(let state): present(state, policy: policy, on: connection, accent: accent)
        case .zoneEditor(let edit):
            let editor = edit.layout.map { layout in
                EditorPanel(source: ZoneEditorModel(layout: layout, referenceSize: edit.displayBounds.size), title: LocalizedStringResource("Apply", bundle: .module), accent: accent) { [send] edited in
                    send(.execute(command: .zones(.assign(layout: edited.layout, surface: edit.surface))))
                } cancel: { [send] in
                    send(.interactionCancelled)
                } editor: { model in
                    ZoneLayoutEditorView(model: model)
                }
            }
            switch editor {
            case let content?: zoneEditor.show(at: .screen(displayID: edit.displayID.rawValue)) { content }
            case nil: ()
            }
        case .capture(let capture):
            let editor = EditorPanel(source: capture, title: LocalizedStringResource("Save", bundle: .module), accent: accent, canSave: \.canSave) { [send] edited in
                send(.execute(command: .workspace(.save(layout: edited.snapshot))))
            } cancel: { [send] in
                send(.interactionCancelled)
            } editor: { model in
                DesktopCaptureEditorView(model: model)
            }
            workspaceCapture.show(at: .screen()) { editor }
        case nil: ()
        }
    }

    private func present(_ state: SwitcherState, policy: DesktopPolicy, on connection: ServerConnection, accent: AdaptiveColor?) {
        latestSwitcherSession = state.id
        switch toastSwitcherSession {
        case let session? where session != state.id: dismissToast()
        default: ()
        }
        switcher.onInteractiveDismissRequest = { [send, id = state.id] _ in send(.input(.switcher(.acted(.cancel, from: .panel(id))))) }
        let screen = NSScreen.screens.first { screen in screen.cgDirectDisplayID == state.displayID?.rawValue } ?? NSScreen.main
        let size = SwitcherPanelView.preferredSize(in: screen?.visibleFrame.size ?? .zero, columns: policy.switcherColumns, configuration: settings.switcher)
        switcher.show(at: .screen(displayID: state.displayID?.rawValue), size: size, referenceScreen: screen) {
            SwitcherPanelView(state: state, policy: policy, configuration: settings.switcher, accent: accent, thumbnails: thumbnails, capture: CaptureService(connection: connection), send: send)
        }
    }

    private func present(_ projection: WorkspaceNavigation?, on display: UUID, accent: AdaptiveColor?) {
        switch projection {
        case let projection?:
            let overlay = navigation[display] ?? WorkspaceNavigationController(host: host, send: send)
            navigation[display] = overlay
            overlay.show(projection, configuration: settings.navigation, accent: accent)
        case nil: navigation.removeValue(forKey: display)?.hide()
        }
    }

    func animate(
        _ moves: [WindowMove], owners: [CGWindowID: pid_t], motion: FrameMotion, mode: WindowProxyMode, rendering: WindowMotion.ProxyRendering, on connection: ServerConnection,
        present: @MainActor (_ progress: Double, _ pictured: Set<CGWindowID>) throws(WindowServerError) -> Set<CGWindowID>,
        apply: @MainActor (_ retire: @MainActor (_ settled: Set<CGWindowID>, _ gone: Set<CGWindowID>) -> Void) async -> (report: FrameWriteReport, failures: [WindowServerError])
    ) async -> (report: FrameWriteReport, failures: [WindowServerError]) {
        let border = shown.border
        let captures = rendering == .native ? [:] : await ProxyAnimatorOverlay.capture(moves, owners: owners, on: connection, pixelBudget: settings.proxyPixelBudget)
        let ordered = captures.isEmpty ? moves : backToFront(moves)
        var live = Set(moves.map(\.id))
        var pictures: ProxyAnimatorOverlay?
        defer { pictures?.dismiss() }

        func removeBorder(for gone: Set<CGWindowID>) {
            guard let border, shown.border == border, gone.contains(border.id.rawValue) else { return }
            shown.border = nil
            focusBorder.hide(animated: false)
        }
        func step(_ progress: Double) throws(WindowServerError) {
            let remaining = try present(progress, pictures?.presented ?? [])
            removeBorder(for: live.subtracting(remaining))
            live = remaining
            pictures?.advance(to: progress, keeping: live)
        }

        let motionFailure = await WindowServerError.failure { () async throws(WindowServerError) in
            try WindowServerError.checkCancellation()
            try step(0)
            guard !live.isEmpty else { return }
            pictures = ProxyAnimatorOverlay(ordered.filter { live.contains($0.id) }, mode: mode, rendering: rendering, style: settings.proxy, captures: captures, host: host)
            _ = try await WindowServerError.catching {
                try await motion.steps(clock: self.clock).first { progress in
                    try WindowServerError.checkCancellation()
                    try step(progress)
                    return live.isEmpty
                }
            }
            try WindowServerError.checkCancellation()
        }
        return await withTaskCancellationShield {
            let lastFailure = WindowServerError.failure { () throws(WindowServerError) in
                guard !live.isEmpty else { return }
                try step(1)
            }
            let written = await apply { settled, gone in
                removeBorder(for: gone)
                live.subtract(settled)
                pictures?.advance(to: 1, keeping: live)
            }
            return (written.report, [motionFailure, lastFailure].compactMap(\.self) + written.failures)
        }
    }

    private func backToFront(_ items: [WindowMove]) -> [WindowMove] {
        let byID = Dictionary(items.lazy.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let ordered = ((try? ServerConnection.windowIDs()) ?? []).reversed().compactMap { byID[$0] }
        let orderedIDs = Set(ordered.map(\.id))
        return items.filter { !orderedIDs.contains($0.id) } + ordered
    }

    // --- [TOASTS]

    func presentSwitcherActivationFailure(_ failure: WindowControlError, session: UInt64, on displayID: Display.ID?, under policy: DesktopPolicy, clearance: MenuBarClearance?) {
        let detail: String? =
            switch (failure, failure[case: \.windowServer]) {
            case _ where latestSwitcherSession != session: nil
            case (.cancelled, _), (_, .cancelled): nil
            case (.windowNotFound, _), (_, .absent), (_, .noSuchProcess): String(localized: "The selected target is no longer available.", bundle: .module)
            default: failure.localizedDescription
            }
        switch detail {
        case let subtitle?:
            flash(FlashToast(title: String(localized: "Couldn’t switch", bundle: .module), subtitle: subtitle), on: displayID, under: policy, clearance: clearance, switcherSession: session)
        case nil: ()
        }
    }

    func flash(title: String, subtitle: String?, on displayID: Display.ID?, under policy: DesktopPolicy, clearance: MenuBarClearance?) {
        flash(FlashToast(title: title, subtitle: subtitle), on: displayID, under: policy, clearance: clearance)
    }

    private func flash(_ content: FlashToast, on chosen: Display.ID?, under policy: DesktopPolicy, clearance area: MenuBarClearance?, switcherSession: UInt64? = nil) {
        let message = content.text
        let duration = policy.flashDuration(reading: message)
        announce(message)
        let destination: (panel: SurfacePanel<FlashToast>, placement: PanelPlacement)? =
            switch duration {
            case ...Duration.zero: nil
            default: toastDestination(on: chosen, clearance: area)
            }
        dismissToast(except: destination?.panel)
        toastDismissal = destination.map { panel, placement in
            toastSwitcherSession = switcherSession
            var profile = panel.profile
            profile.staysAboveLockScreen = lockScreen != nil
            panel.applyProfile(profile)
            panel.show(at: placement) { content }
            return Task { [clock] in
                try await clock.sleep(for: duration)
                try Task.checkCancellation()
                panel.dismiss()
            }
        }
    }

    private func toastDestination(on chosen: Display.ID?, clearance area: MenuBarClearance?) -> (panel: SurfacePanel<FlashToast>, placement: PanelPlacement) {
        let displayID = lockScreen == nil ? chosen : Display.screens().display(chosen: chosen, during: .current())?.id ?? chosen
        let clearance = area.flatMap { area in displayID == nil || area.displayID == displayID ? area : nil }
        menuSample = clearance
        let clearAnchor = clearance.flatMap { clearance in
            clearance.clearSpan.map { span in
                let display = CGDisplayBounds(clearance.displayID.rawValue)
                return CGRect(x: span.lowerBound, y: display.minY, width: span.upperBound - span.lowerBound, height: clearance.menuBarHeight).applying(.quartzToAppKit)
            }
        }
        let screen = settings.notchToasts ? NSScreen.screens.first { screen in screen.cgDirectDisplayID == displayID?.rawValue } ?? NSScreen.main : nil
        return switch screen {
        case let screen? where screen.safeAreaInsets.top > 0: (notchToast, .notch(on: screen.display().map { .id($0.uuid) } ?? .housing))
        case .some, nil:
            (
                toast,
                clearAnchor.map { anchor in PanelPlacement.anchored(rect: anchor, edge: .bottom, flipIfOverflow: false) }
                    ?? .screen(.top, inset: CGSize(width: 0, height: Theme.default.spacing.md), displayID: displayID?.rawValue)
            )
        }
    }

    func announce(_ text: String) {
        NSAccessibility.post(element: NSApplication.shared, notification: .announcementRequested, userInfo: [.announcement: text, .priority: NSAccessibilityPriorityLevel.high.rawValue])
    }

    private func dismissToast(except current: SurfacePanel<FlashToast>? = nil) {
        toastDismissal.take()?.cancel()
        toastSwitcherSession = nil
        [toast, notchToast].filter { $0 !== current }.forEach { $0.dismiss(animated: false) }
    }

    // --- [PANELS]

    private func panel<Content: View>(_ profile: PanelProfile, cancelling cancel: DesktopEvent? = nil) -> SurfacePanel<Content> {
        let panel = SurfacePanel<Content>(profile: profile, host: host)
        panel.onInteractiveDismissRequest = cancel.map { [send] event in { @MainActor _ in send(event) } }
        return panel
    }
}

private struct FlashToast: View {
    @Environment(\.theme) private var theme

    let title: String
    let subtitle: String?

    var text: String { [title, subtitle].compactMap(\.self).joined(separator: ", ") }

    var body: some View {
        VStack(spacing: theme.spacing.xxs) {
            Text(title).textRole(.headline)
            subtitle.map { line in Text(line).font(theme.typography.caption).foregroundStyle(.secondary) }
        }.padding(.horizontal, theme.spacing.lg).padding(.vertical, theme.spacing.sm)
    }
}

struct Draft<Model: Equatable> {
    private var edit: (source: Model, model: Model)?

    subscript(of source: Model) -> Model {
        get { edit.flatMap { edit in edit.source == source ? edit.model : nil } ?? source }
        set { edit = (source, newValue) }
    }
}

private struct EditorPanel<Model: Equatable, Editor: View>: View {
    let source: Model
    let title: LocalizedStringResource
    let accent: AdaptiveColor?
    var canSave: (Model) -> Bool = { _ in true }
    let save: (Model) -> Void
    let cancel: () -> Void
    let editor: (Binding<Model>) -> Editor

    @Environment(\.undoManager) private var undoManager
    @State private var draft = Draft<Model>()

    var body: some View {
        VStack {
            editor(Binding(get: { draft[of: source] }, set: { edited in draft[of: source] = edited }))
            HStack {
                Button(LocalizedStringResource("Cancel", bundle: .module), role: .cancel, action: cancel)
                Button(title) { save(draft[of: source]) }.disabled(!canSave(draft[of: source])).keyboardShortcut(.defaultAction)
            }
        }.environment(\.themeAccent, accent).onChange(of: source) { undoManager?.removeAllActions() }.onDisappear { undoManager?.removeAllActions() }
    }
}
