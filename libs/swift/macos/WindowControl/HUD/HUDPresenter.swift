internal import Algorithms
internal import AppKit
internal import AsyncAlgorithms
internal import CasePathsCore
internal import Color
internal import Concurrency
internal import Containers
internal import CoreGraphics
internal import Desktop
internal import Encoding
internal import Foundation
internal import Interface
internal import SwiftUI
internal import Tagged
internal import WindowServer
internal import os

// --- [TYPES] ---------------------------------------------------------------------------

class GlassVariantPanel: SurfacePanelWindow {
    @MainActor private struct Glass {
        let view: NSGlassEffectView
        let original: Int?

        func show(_ variant: Int?) {
            switch variant ?? original {
            case view.overlayVariant, nil: ()
            case let variant?: view.applyVariant(variant)
            }
            view.needsDisplay = true
        }
    }

    private let glassVariant: @MainActor () -> Int?
    private var glass: Glass?

    init(glassVariant: @escaping @MainActor () -> Int?) {
        self.glassVariant = glassVariant
        super.init(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
    }

    override func glassChanged(to view: NSGlassEffectView?) {
        switch glass {
        case let held? where held.view === view: ()
        case let former:
            former?.show(nil)
            glass = view.map { view in Glass(view: view, original: view.overlayVariant) }
        }
        refreshGlass()
    }

    func refreshGlass() {
        contentView?.needsDisplay = true
        glass?.show(glassVariant())
    }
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
    private struct Placed<Value: Equatable>: Equatable {
        let value: Value
        let display: Desktop.Display?
    }

    private struct Layers: Equatable {
        var panel: Placed<DesktopOverlays.Panel>?
        var preview: Placed<ZonePreviewSnapshot>?
        var border: Placed<WindowSnapshot>?
        var navigation: [UUID: WorkspaceNavigation] = [:]
    }

    private struct Update {
        let isChanged: Bool
        let display: Desktop.Display?
        let present: (PerceptualColor?) -> Void
    }

    private struct Notice {
        let content: FlashToast
        let chosen: Desktop.Display.ID?
        let displays: [Desktop.Display]
        let clearances: Result<[MenuBarClearance], WindowServerError>?
        let session: UInt64?
        var dismissal: Task<Void, any Error>?
    }

    private let clock: any Clock<Duration>
    private let send: @Sendable (DesktopEvent) -> Void
    private let appearance: OverlayAppearance
    private let requestingScreenCapture: Bool
    private let logger = Logger(subsystem: "WindowControl", category: "HUD")
    private var settings: WindowSettings.Overlays
    private var shown = Layers()
    private var request: UInt64 = 0
    private var style: (policy: DesktopPolicy, settings: WindowSettings.Overlays)?
    private var navigation: [UUID: WorkspaceNavigationController] = [:]
    private var latestSwitcherSession: UInt64?
    private var notice: Notice?
    private var menuSample: MenuBarClearance?
    private lazy var lockScreen = LockScreenPanels(clock: clock) { [weak self] in self?.placeNotice() }
    private lazy var radial = RadialMenuOverlayController(configuration: settings.radial, appearance: appearance, host: host) { [send] input in send(.input(.radial(input))) }
    private lazy var zonePreview = ZonePreviewOverlayController(configuration: settings.zones, appearance: appearance, host: host)
    private lazy var focusBorder = FocusBorderOverlayController(configuration: settings.focusBorder, appearance: appearance, host: host)
    private lazy var switcher: SurfacePanel<SwitcherPanelView> = panel(SwitcherPanelView.profile)
    private lazy var thumbnails = SwitcherThumbnails(clock: clock)
    private lazy var zoneEditor: SurfacePanel<EditorPanel<ZoneEditorModel, ZoneLayoutEditorView>> = panel(Self.editorProfile, cancelling: .interactionCancelled)
    private lazy var workspaceCapture: SurfacePanel<EditorPanel<DesktopCaptureEditorModel<WindowSnapshot.ID>, DesktopCaptureEditorView<WindowSnapshot.ID>>> = panel(
        Self.editorProfile, cancelling: .interactionCancelled)
    private lazy var toast: SurfacePanel<FlashToast> = panel(.hud)
    private lazy var notchToast: SurfacePanel<FlashToast> = {
        var profile = PanelProfile.notch
        (profile.keyFocus, profile.ignoresMouseEvents, profile.prefersMouseMovedEvents, profile.dismissal) = (.never, true, false, .manual)
        let behavior = NotchBehavior { [weak self] screen in
            self?.menuSample.flatMap { area in area.displayID == screen.displayID ? area : nil } ?? NotchBehavior.defaultMenuBarClearance(on: screen)
        }
        return SurfacePanel(profile: profile, notchBehavior: behavior, host: host)
    }()

    nonisolated init(
        clock: any Clock<Duration>, settings: WindowSettings.Overlays, appearance: OverlayAppearance = .standard, requestingScreenCapture: Bool = true,
        send: @escaping @Sendable (DesktopEvent) -> Void
    ) { (self.clock, self.settings, self.appearance, self.requestingScreenCapture, self.send) = (clock, settings, appearance, requestingScreenCapture, send) }

    private var host: PanelHost {
        var host = PanelHost.live
        let dismiss = host.dismiss
        host.makeWindow = { [weak self] _ in
            let variant: @MainActor () -> Int? = { [weak self] in self?.settings.glassVariant }
            let panel =
                ActiveGlassPanel.isSupported
                ? ActiveGlassPanel(glassVariant: variant, forcesActiveAppearance: { [weak self] in self?.settings.forcesActiveAppearance == true }) : GlassVariantPanel(glassVariant: variant)
            self?.lockScreen.manage(panel)
            return panel
        }
        host.bindSpace = { [weak self] window in self?.lockScreen.bind(window) }
        host.dismiss = { [weak self] window in
            self?.lockScreen.release(window)
            dismiss(window)
        }
        return host
    }

    private static var editorProfile: PanelProfile {
        var profile = PanelProfile.launcher
        profile.dismissal = PanelDismissalPolicy(dismissOnResignKey: false, dismissOnOutsideClick: false)
        return profile
    }

    private func panel<Content: View>(_ profile: PanelProfile, cancelling cancel: DesktopEvent? = nil) -> SurfacePanel<Content> {
        let panel = SurfacePanel<Content>(profile: profile, host: host)
        panel.onInteractiveDismissRequest = cancel.map { [send] event in { @MainActor _ in send(event) } }
        return panel
    }

    // --- [LIFECYCLE]

    func configure(_ next: WindowSettings.Overlays) async throws(WindowServerError) {
        try await lockScreen.adopt(next.lockScreenLevel)
        let previous = exchange(&settings, with: next)
        lockScreen.panels.forEach { panel in panel.refreshGlass() }
        (previous.radial == next.radial ? nil : radial)?.configure(next.radial)
        (previous.zones == next.zones ? nil : zonePreview)?.configuration = next.zones
        do throws(WindowServerError) { try (previous.focusBorder == next.focusBorder ? nil : focusBorder)?.configure(next.focusBorder) } catch {
            logger.error("\(String(describing: error), privacy: .public)")
        }
    }

    func menuExtents(in desktop: DesktopState) -> [Desktop.Display.ID: CGSize] { radial.extents(of: desktop.policy, on: desktop.displays) }

    func shutdown() {
        request &+= 1
        latestSwitcherSession = nil
        dismissNotice()
        let last = exchange(&shown, with: Layers())
        remove(last.panel?.value, unlessIn: nil)
        (last.preview == nil ? nil : zonePreview)?.dismiss()
        (last.border == nil ? nil : focusBorder)?.hide()
        exchange(&navigation, with: [:]).values.forEach { overlay in overlay.hide() }
        lockScreen.retire()
    }

    // --- [PRESENTATION]

    private func layers(of overlays: DesktopOverlays, in desktop: DesktopState) -> Layers {
        Layers(
            panel: overlays.panel.map { panel in
                let display =
                    switch panel {
                    case .radial(let menu): menu.display
                    case .switcher(let state): state.displayID.flatMap(desktop.display(id:)) ?? desktop.activeDisplay
                    case .zoneEditor(let edit): edit.display
                    case .capture: desktop.activeDisplay
                    }
                return Placed(value: panel, display: display)
            }, preview: overlays.preview.map { preview in Placed(value: preview, display: desktop.display(id: preview.displayID)) },
            border: overlays.border.map { window in Placed(value: window, display: desktop.display(for: window)) }, navigation: overlays.navigation)
    }

    func show(_ overlays: DesktopOverlays, in desktop: DesktopState, on connection: ServerConnection, accent: (Desktop.Display) async -> PerceptualColor?) async {
        request &+= 1
        let (turn, policy, next) = (request, desktop.policy, layers(of: overlays, in: desktop))
        switch notice {
        case .some where policy.flashDuration <= .zero: dismissNotice()
        case .some, nil: ()
        }
        let isRestyled = style.map { style in style != (policy, settings) } ?? false
        func updates(from previous: Layers) -> [Update] {
            let panels = [
                Update(isChanged: previous.panel != next.panel, display: next.panel?.display) { accent in
                    self.replace(previous.panel?.value, with: next.panel, in: desktop, on: connection, accent: accent)
                }, Update(isChanged: previous.preview != next.preview, display: next.preview?.display) { accent in self.replacePreview(with: next.preview?.value, accent: accent) },
                Update(isChanged: previous.border != next.border, display: next.border?.display) { accent in
                    self.replaceBorder(previous.border, with: next.border, isRestyled: isRestyled, on: connection, accent: accent)
                }
            ]
            let navigation = Set(previous.navigation.keys).union(next.navigation.keys).map { display in
                let shown = next.navigation[display]
                return Update(isChanged: previous.navigation[display] != shown, display: shown?.display) { accent in self.present(shown, on: display, accent: accent) }
            }
            return (panels + navigation).filter { update in isRestyled || update.isChanged }
        }
        switch await tints(on: updates(from: shown).compactMap(\.display), during: turn, by: accent) {
        case let tints?:
            let redrawn = updates(from: shown)
            shown = next
            style = (policy, settings)
            redrawn.forEach { update in update.present(update.display.flatMap { display in tints[display.uuid] }) }
        case nil: ()
        }
    }

    private func tints(on displays: [Desktop.Display], during turn: UInt64, by accent: (Desktop.Display) async -> PerceptualColor?) async -> [UUID: PerceptualColor]? {
        var tints: [UUID: PerceptualColor] = [:]
        await displays.uniqued(on: \.uuid).async.forEach { display in tints[display.uuid] = turn == request ? await accent(display) : nil }
        return turn == request && !displays.contains(where: \.isRetired) ? tints : nil
    }

    private func replacePreview(with next: ZonePreviewSnapshot?, accent: PerceptualColor?) {
        switch next {
        case let preview?: zonePreview.present(preview, cursor: preview.cursor, accent: accent.map(AdaptiveColor.init(uniform:)))
        case nil: zonePreview.dismiss()
        }
    }

    private func replaceBorder(_ previous: Placed<WindowSnapshot>?, with next: Placed<WindowSnapshot>?, isRestyled: Bool, on connection: ServerConnection, accent: PerceptualColor?) {
        let isMoved = previous.flatMap { old in next.map { new in !isRestyled && old.display == new.display && old.value.with { window in window.frame = new.value.frame } == new.value } } == true
        let isFollowing = isMoved && previous?.value.frame.size == next?.value.frame.size && next.map { next in focusBorder.follows(next.value) } == true
        switch next?.value {
        case _ where isFollowing: return
        case let window?:
            do throws(WindowServerError) { try focusBorder.show(window, on: connection, accent: accent) } catch {
                shown.border = nil
                focusBorder.hide()
                logger.error("Focus border unavailable: \(String(describing: error), privacy: .public)")
            }
        case nil: focusBorder.hide()
        }
    }

    private func replace(_ previous: DesktopOverlays.Panel?, with next: Placed<DesktopOverlays.Panel>?, in desktop: DesktopState, on connection: ServerConnection, accent: PerceptualColor?) {
        let accent = accent.map(AdaptiveColor.init(uniform:))
        remove(previous, unlessIn: next?.value)
        switch next?.value {
        case .radial(let menu)?: radial.show(menu, accent: accent)
        case .switcher(let state)?: present(state, on: next?.display, in: desktop, connection: connection, accent: accent)
        case .zoneEditor(let edit)?:
            let editor = EditorPanel(source: ZoneEditorModel(layout: edit.layout, referenceSize: edit.display.usableBounds.size), title: LocalizedStringResource("Apply", bundle: .module), accent: accent) {
                [send] edited in send(.zonesEdited(edit, draft: edited))
            } cancel: { [send] in
                send(.zonesEdited(edit, draft: nil))
            } editor: { model in
                ZoneLayoutEditorView(model: model)
            }
            zoneEditor.show(at: .screen(displayID: edit.display.id.rawValue)) { editor.opening(edit.id) }
        case .capture(let capture)?:
            let editor = EditorPanel(source: capture, title: LocalizedStringResource("Save", bundle: .module), accent: accent, canSave: \.canSave) { [send] edited in
                send(.captureEnded(capture.opening, layout: edited.snapshot))
            } cancel: { [send] in
                send(.captureEnded(capture.opening, layout: nil))
            } editor: { model in
                DesktopCaptureEditorView(model: model)
            }
            workspaceCapture.show(at: .screen()) { editor.opening(capture.opening) }
        case nil: ()
        }
    }

    private func remove(_ panel: DesktopOverlays.Panel?, unlessIn next: DesktopOverlays.Panel?) {
        switch (panel, next) {
        case (.radial, .radial), (.zoneEditor, .zoneEditor), (.capture, .capture), (nil, _): ()
        case (.radial, _): radial.hide()
        case (.zoneEditor, _): zoneEditor.dismiss(animated: false)
        case (.capture, _): workspaceCapture.dismiss(animated: false)
        case (.switcher(let prior), .switcher(let state)) where prior.id == state.id: ()
        case (.switcher(let prior), .switcher): thumbnails.reset(session: prior.id)
        case (.switcher(let prior), _):
            thumbnails.reset(session: prior.id)
            switcher.onInteractiveDismissRequest = nil
            switcher.dismiss(animated: false)
        }
    }

    private func present(_ state: SwitcherState, on display: Desktop.Display?, in desktop: DesktopState, connection: ServerConnection, accent: AdaptiveColor?) {
        latestSwitcherSession = state.id
        switch notice?.session {
        case state.id, nil: ()
        case .some: dismissNotice()
        }
        switcher.onInteractiveDismissRequest = { [send, id = state.id] _ in send(.input(.switcher(.acted(.cancel, from: .panel(id))))) }
        let size = SwitcherPanelView.preferredSize(in: display?.usableBounds.size ?? .zero, columns: desktop.policy.switcherColumns, configuration: settings.switcher)
        switcher.show(at: .screen(displayID: display?.id.rawValue), size: size, referenceScreen: display?.id.screen) {
            SwitcherPanelView(
                state: state, policy: desktop.policy, configuration: settings.switcher, accent: accent, displays: desktop.displays, thumbnails: thumbnails,
                capture: CaptureService(connection: connection), requestingScreenCapture: requestingScreenCapture, send: send)
        }
    }

    private func present(_ projection: WorkspaceNavigation?, on display: UUID, accent: PerceptualColor?) {
        switch projection {
        case let projection?:
            let overlay = navigation[display] ?? WorkspaceNavigationController(host: host, send: send)
            navigation[display] = overlay
            overlay.show(projection, configuration: settings.navigation, accent: accent.map(AdaptiveColor.init(uniform:)))
        case nil: navigation.removeValue(forKey: display)?.hide()
        }
    }

    // --- [MOTION]

    func proxy(
        _ moves: [WindowMove], mode: WindowProxyMode, rendering: WindowMotion.ProxyRendering, on connection: ServerConnection, displays: [Desktop.Display]
    ) async -> ProxyAnimatorOverlay? {
        let captures = rendering == .native ? [:] : await ProxyAnimatorOverlay.capture(moves, on: connection, displays: displays, pixelBudget: settings.proxyPixelBudget)
        let pictured = rendering == .native ? [] : mode == .edgePeek ? moves : moves.filter { move in captures[move.id] != nil }
        let ordered = captures.isEmpty ? pictured : backToFront(pictured)
        return ordered.isEmpty
            ? nil : ProxyAnimatorOverlay(ordered, mode: mode, rendering: rendering, style: settings.proxy, appearance: appearance, captures: captures, displays: displays, host: host)
    }

    private func backToFront(_ moves: [WindowMove]) -> [WindowMove] {
        let ranks = Dictionary(((try? ServerConnection.windowIDs()) ?? []).enumerated().map { rank, id in (id, rank) }) { first, _ in first }
        let (unlisted, listed) = moves.partitioned { move in ranks[move.id] != nil }
        return unlisted + listed.sorted { lhs, rhs in (ranks[lhs.id] ?? 0) > (ranks[rhs.id] ?? 0) }
    }

    func followBorder(of id: CGWindowID) {
        switch shown.border?.value {
        case let window? where window.id.rawValue == id: focusBorder.follows(window)
        case .some, nil: ()
        }
    }

    func commit(_ operations: [WindowTransactionOperation], moving windows: [WindowMove], at progress: Double, on connection: ServerConnection) throws(WindowServerError) {
        let moving = shown.border.flatMap { border in windows.first { move in move.window.matches(border.value) } }
        switch moving {
        case let move?: try focusBorder.place(move.travel(in: .zero).frame(at: progress), alongside: operations, on: connection)
        case nil: try connection.performTransaction(operations)
        }
    }

    func removeBorder(for departed: Set<CGWindowID>, in desktop: DesktopState) {
        switch shown.border?.value {
        case let window? where departed.contains(window.id.rawValue) && desktop.current(window) != nil:
            shown.border = nil
            focusBorder.hide(animated: false)
        case .some, nil: ()
        }
    }

    // --- [NOTICES]

    func presentSwitcherActivationFailure(_ failure: WindowControlError, from panel: SwitcherState, in desktop: DesktopState, clearances: Result<[MenuBarClearance], WindowServerError>?) {
        let detail: String
        switch (failure, failure[case: \.windowServer]) {
        case _ where latestSwitcherSession != panel.id: return
        case (.cancelled, _), (_, .cancelled): return
        case (.windowNotFound, _), (_, .absent), (_, .noSuchProcess): detail = String(localized: "The selected target is no longer available.", bundle: .module)
        default: detail = failure.localizedDescription
        }
        flash(title: String(localized: "Couldn’t switch", bundle: .module), subtitle: detail, on: panel.displayID, in: desktop, clearances: clearances, session: panel.id)
    }

    func flash(
        title: String, subtitle: String?, on chosen: Desktop.Display.ID?, in desktop: DesktopState, clearances: Result<[MenuBarClearance], WindowServerError>?, session: UInt64? = nil
    ) {
        dismissNotice()
        let content = FlashToast(title: title, subtitle: subtitle)
        announce(content.text)
        let duration = desktop.policy.flashDuration(reading: content.text)
        notice = duration > .zero ? Notice(content: content, chosen: chosen, displays: desktop.displays, clearances: clearances, session: session) : nil
        placeNotice()
        notice?.dismissal = Task { [weak self, clock] in
            try await clock.sleep(for: duration)
            self?.dismissNotice(animated: true)
        }
    }

    private func placeNotice() {
        switch notice {
        case let notice?:
            let (panel, placement) = placement(of: notice)
            var profile = panel.profile
            profile.staysAboveLockScreen = lockScreen.isActive
            [toast, notchToast].filter { other in other !== panel }.forEach { other in other.dismiss(animated: false) }
            panel.applyProfile(profile)
            panel.show(at: placement) { notice.content }
        case nil: ()
        }
    }

    private func placement(of notice: Notice) -> (panel: SurfacePanel<FlashToast>, placement: PanelPlacement) {
        let display = lockScreen.destination(chosen: notice.chosen, among: notice.displays) ?? notice.displays.first(where: \.isMain)
        let measured = notice.clearances?.success?.first { area in area.displayID == display?.id && area.displayBounds == display?.bounds }
        let isUnmeasured = notice.clearances != nil && measured == nil
        let frame = display?.appKitFrame
        let anchor = measured.flatMap { area in frame.flatMap { frame in display.flatMap { display in area.translated(to: frame, on: display.id) } } }.flatMap { area in
            area.clearSpan.map { span in CGRect(x: span.lowerBound, y: area.displayBounds.maxY - area.menuBarHeight, width: span.upperBound - span.lowerBound, height: area.menuBarHeight) }
        }
        let isNotched = settings.notchToasts && !isUnmeasured && display?.id.screen?.safeAreaInsets.top ?? 0 > 0
        let bar = isUnmeasured || measured != nil ? display.map { display in max(0, display.usableBounds.minY - display.bounds.minY) } ?? 0 : 0
        menuSample = measured
        return isNotched
            ? (notchToast, .notch(on: display.map { display in .id(display.uuid) } ?? .notched))
            : (
                toast,
                anchor.map { anchor in PanelPlacement.anchored(rect: anchor, edge: .bottom, flipIfOverflow: false) }
                    ?? .screen(.top, inset: CGSize(width: 0, height: bar + Theme.default.spacing.md), displayID: display?.id.rawValue)
            )
    }

    func announce(_ text: String) {
        NSAccessibility.post(element: NSApplication.shared, notification: .announcementRequested, userInfo: [.announcement: text, .priority: NSAccessibilityPriorityLevel.high.rawValue])
    }

    private func dismissNotice(animated: Bool = false) {
        switch notice.take() {
        case let previous?:
            previous.dismissal?.cancel()
            [toast, notchToast].forEach { panel in panel.dismiss(animated: animated) }
        case nil: ()
        }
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
    private var showing = UUID()

    init(
        source: Model, title: LocalizedStringResource, accent: AdaptiveColor?, canSave: @escaping (Model) -> Bool = { _ in true }, save: @escaping (Model) -> Void, cancel: @escaping () -> Void,
        editor: @escaping (Binding<Model>) -> Editor
    ) { (self.source, self.title, self.accent, self.canSave, self.save, self.cancel, self.editor) = (source, title, accent, canSave, save, cancel, editor) }

    func opening(_ id: UUID) -> Self {
        var panel = self
        panel.showing = id
        return panel
    }

    var body: some View { Editing(panel: self).environment(\.themeAccent, accent).id(showing) }

    private struct Editing: View {
        let panel: EditorPanel

        @State private var draft = Draft<Model>()

        var body: some View {
            let source = panel.source
            VStack {
                panel.editor(Binding(get: { draft[of: source] }, set: { edited in draft[of: source] = edited }))
                HStack {
                    Button(LocalizedStringResource("Cancel", bundle: .module), role: .cancel, action: panel.cancel)
                    Button(panel.title) { panel.save(draft[of: source]) }.disabled(!panel.canSave(draft[of: source])).keyboardShortcut(.defaultAction)
                }
            }
        }
    }
}
