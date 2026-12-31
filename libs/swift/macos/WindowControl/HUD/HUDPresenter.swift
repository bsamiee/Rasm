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

@MainActor final class HUDPresenter {
    private struct Placed<Value: Equatable>: Equatable {
        let value: Value
        let display: Desktop.Display

        init?(_ value: Value, on display: Desktop.Display?) {
            switch display {
            case let display? where display.canPresent: (self.value, self.display) = (value, display)
            default: return nil
            }
        }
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
        var displays: [Desktop.Display]
        var clearances: Result<[MenuBarClearance], WindowServerError>?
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
    private var menuSample: (display: Desktop.Display, area: MenuBarClearance)?
    private var borderDisplays: [Desktop.Display] = []

    private lazy var lockScreen = LockScreenPanels(clock: clock) { [weak self] in self?.placeNotice() }
    private lazy var radial = RadialMenuOverlayController(configuration: settings.radial, appearance: appearance, host: host) { [send] input in send(.input(.radial(input))) }
    private lazy var zonePreview = ZonePreviewOverlayController(configuration: settings.zones, appearance: appearance, host: host)
    private lazy var focusBorder = FocusBorderOverlayController(configuration: settings.focusBorder, appearance: appearance, host: host) { [weak self] in self?.shown.border = nil }
    private lazy var switcher: SurfacePanel<SwitcherPanelView> = panel(SwitcherPanelView.profile)
    private lazy var thumbnails = SwitcherThumbnails(clock: clock)
    private lazy var zoneEditor: SurfacePanel<EditorPanel<ZoneEditorModel, ZoneLayoutEditorView>> = panel(Self.editorProfile)
    private lazy var workspaceCapture: SurfacePanel<EditorPanel<DesktopCaptureEditorModel<WindowSnapshot.ID>, DesktopCaptureEditorView<WindowSnapshot.ID>>> = panel(Self.editorProfile)

    private lazy var toast: SurfacePanel<FlashToast> = panel(.hud)

    private lazy var notchToast: SurfacePanel<FlashToast> = {
        var profile = PanelProfile.notch
        (profile.keyFocus, profile.ignoresMouseEvents, profile.prefersMouseMovedEvents, profile.dismissal) = (.never, true, false, .manual)
        let behavior = NotchBehavior(
            clock: clock,
            clearanceProvider: { [weak self] screen in
                switch self?.menuSample {
                case (let display, let area)?: display.configuration.isCurrentAttachment && display.appKitFrame == screen.frame && area.displayID == screen.displayID ? area : nil
                case nil: NotchBehavior.defaultMenuBarClearance(on: screen)
                }
            })
        return SurfacePanel(profile: profile, theme: appearance.theme ?? .system, notchBehavior: behavior, host: host)
    }()

    nonisolated init(
        clock: any Clock<Duration>, settings: WindowSettings.Overlays, appearance: OverlayAppearance = .standard, requestingScreenCapture: Bool = true, send: @escaping @Sendable (DesktopEvent) -> Void
    ) { (self.clock, self.settings, self.appearance, self.requestingScreenCapture, self.send) = (clock, settings, appearance, requestingScreenCapture, send) }

    private static var editorProfile: PanelProfile {
        var profile = PanelProfile.launcher
        profile.dismissal = PanelDismissalPolicy(dismissOnResignKey: false, dismissOnOutsideClick: false)
        return profile
    }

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

    private func panel<Content: View>(_ profile: PanelProfile) -> SurfacePanel<Content> { SurfacePanel(profile: profile, theme: appearance.theme ?? .system, host: host) }

    // --- [LIFECYCLE]

    func configure(_ next: WindowSettings.Overlays, settlingWithin timeout: Duration) async throws(WindowServerError) {
        try await lockScreen.adopt(next.lockScreenLevel, settlingWithin: timeout) { () throws(WindowServerError) in
            switch next.focusBorder {
            case settings.focusBorder: ()
            default: try focusBorder.configure(next.focusBorder)
            }
        }
        request &+= 1
        let previous = exchange(&settings, with: next)
        switch (next.glassVariant, next.forcesActiveAppearance) {
        case (previous.glassVariant, previous.forcesActiveAppearance): ()
        default: lockScreen.panels.forEach { panel in panel.refreshGlass() }
        }
        switch next.radial {
        case previous.radial: ()
        default: radial.configure(next.radial)
        }
        switch next.zones {
        case previous.zones: ()
        default: zonePreview.configuration = next.zones
        }
    }

    func shutdown() async {
        request &+= 1
        latestSwitcherSession = nil
        borderDisplays = []
        style = nil
        dismissNotice()
        let last = exchange(&shown, with: Layers())
        remove(last.panel?.value, unlessIn: nil)
        switch last.preview {
        case .some: zonePreview.dismiss()
        case nil: ()
        }
        switch last.border {
        case .some: focusBorder.hide()
        case nil: ()
        }
        exchange(&navigation, with: [:]).values.forEach { overlay in overlay.hide() }
        await lockScreen.shutdown()
    }

    // --- [PRESENTATION]

    func menuExtents(in desktop: DesktopState) -> [Desktop.Display.ID: CGSize] { radial.extents(of: desktop.policy, on: desktop.displays) }

    func show(_ overlays: DesktopOverlays, in desktop: DesktopState, on connection: ServerConnection, accent: (Desktop.Display) async -> PerceptualColor?) async {
        request &+= 1
        let (turn, policy) = (request, desktop.policy)
        let isRestyled = style.map { style in style != (policy, settings) } ?? false
        switch notice {
        case .some where policy.flashDuration <= .zero: dismissNotice()
        case let prior? where prior.displays != desktop.displays || isRestyled:
            notice?.displays = desktop.displays
            notice?.clearances = prior.displays == desktop.displays && prior.displays.allSatisfy(\.configuration.isCurrentAttachment) ? prior.clearances : nil
            placeNotice()
        case .some, nil: ()
        }
        func updates(to next: Layers, displays: [Desktop.Display]) -> [Update] {
            let previous = shown
            let redrawBorder = isRestyled || borderDisplays != displays || displays.contains { !$0.configuration.isCurrentAttachment }
            let panels = [
                Update(isChanged: previous.panel != next.panel || desktop.displays != borderDisplays && next.panel?.value.switcher != nil, display: next.panel?.display) { accent in
                    self.replace(previous.panel?.value, with: next.panel, in: desktop, on: connection, accent: accent)
                }, Update(isChanged: previous.preview != next.preview, display: next.preview?.display) { accent in self.replacePreview(with: next.preview?.value, accent: accent) },
                Update(isChanged: previous.border != next.border || redrawBorder && next.border != nil, display: next.border?.display) { accent in
                    self.replaceBorder(previous.border, with: next.border, isRestyled: redrawBorder, on: connection, displays: displays, accent: accent)
                }
            ]
            let navigation = Set(previous.navigation.keys).union(next.navigation.keys).map { display in
                let shown = next.navigation[display]
                return Update(isChanged: previous.navigation[display] != shown, display: shown?.display) { accent in self.present(shown, on: display, accent: accent) }
            }
            return (panels + navigation).filter { update in update.isChanged || update.display.map { display in isRestyled || !display.configuration.isCurrentAttachment } == true }
        }
        let opening = shown
        let desired = layers(of: overlays, in: desktop)
        let changes = updates(to: desired, displays: desktop.displays)
        switch await tints(on: changes.compactMap(\.display), during: turn, by: accent) {
        case let tints?:
            let displays = desktop.displays.filter(\.canPresent)
            let isUnchanged = displays.count == desktop.displays.count && opening == shown
            let next = isUnchanged ? desired : layers(of: overlays, in: desktop)
            let redrawn = isUnchanged ? changes : updates(to: next, displays: displays)
            shown = next
            borderDisplays = displays
            style = (policy, settings)
            redrawn.forEach { update in update.present(update.display.flatMap { display in tints[display.uuid] }) }
        case nil: ()
        }
    }

    private func layers(of overlays: DesktopOverlays, in desktop: DesktopState) -> Layers {
        Layers(
            panel: overlays.panel.flatMap { panel in
                let display =
                    switch panel {
                    case .radial(let menu): desktop.displays.contains(menu.display) ? menu.display : nil
                    case .switcher(let state): state.displayID.flatMap(desktop.display(id:)) ?? desktop.activeDisplay
                    case .zoneEditor(let edit): desktop.displays.contains(edit.display) ? edit.display : nil
                    case .capture: desktop.activeDisplay
                    }
                return Placed(panel, on: display)
            }, preview: overlays.preview.flatMap { preview in Placed(preview, on: desktop.display(id: preview.displayID)) },
            border: overlays.border.flatMap { window in Placed(window, on: desktop.display(id: window.displayID)) },
            navigation: overlays.navigation.filter { _, item in item.display.canPresent && item.display.quartzToAppKit != nil })
    }

    private func tints(on displays: [Desktop.Display], during turn: UInt64, by accent: (Desktop.Display) async -> PerceptualColor?) async -> [UUID: PerceptualColor]? {
        var tints: [UUID: PerceptualColor] = [:]
        await displays.uniqued(on: \.uuid).async.forEach { display in tints[display.uuid] = turn == request && !display.isRetired ? await accent(display) : nil }
        return turn == request && !Task.isCancelled ? tints : nil
    }

    private func replacePreview(with next: ZonePreviewSnapshot?, accent: PerceptualColor?) {
        switch next {
        case let preview?: zonePreview.present(preview, cursor: preview.cursor, accent: accent.map(AdaptiveColor.init(uniform:)))
        case nil: zonePreview.dismiss()
        }
    }

    private func replaceBorder(
        _ previous: Placed<WindowSnapshot>?, with next: Placed<WindowSnapshot>?, isRestyled: Bool, on connection: ServerConnection, displays: [Desktop.Display], accent: PerceptualColor?
    ) {
        let isMoved = previous.flatMap { old in next.map { new in !isRestyled && old.display == new.display && old.value.with { window in window.frame = new.value.frame } == new.value } } == true
        let isFollowing = isMoved && previous?.value.frame.size == next?.value.frame.size && next.map { next in focusBorder.follows(next.value) } == true
        switch next?.value {
        case _ where isFollowing: ()
        case let window?:
            do throws(WindowServerError) { try focusBorder.show(window, on: connection, displays: displays, accent: accent) } catch {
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
            let editor = EditorPanel(
                source: ZoneEditorModel(layout: edit.layout, referenceSize: edit.display.usableBounds.size, metrics: appearance.zoneEditor), title: LocalizedStringResource("Apply", bundle: .module),
                accent: accent, showing: edit.id
            ) { [send] edited in
                send(.zonesEdited(edit, draft: edited))
            } cancel: { [send] in
                send(.zonesEdited(edit, draft: nil))
            } editor: { model in
                ZoneLayoutEditorView(model: model)
            }
            zoneEditor.onInteractiveDismissRequest = { [cancel = editor.cancel] _ in cancel() }
            zoneEditor.show(at: .screen(displayID: edit.display.id.rawValue), referenceScreen: edit.display.id.screen) { editor }
        case .capture(let capture)?:
            let editor = EditorPanel(source: capture, title: LocalizedStringResource("Save", bundle: .module), accent: accent, showing: capture.opening, canSave: \.canSave) { [send] edited in
                send(.captureEnded(capture.opening, layout: edited.snapshot))
            } cancel: { [send] in
                send(.captureEnded(capture.opening, layout: nil))
            } editor: { [metrics = appearance.captureEditor] model in
                DesktopCaptureEditorView(model: model, metrics: metrics)
            }
            workspaceCapture.onInteractiveDismissRequest = { [cancel = editor.cancel] _ in cancel() }
            workspaceCapture.show(at: .screen(displayID: next?.display.id.rawValue), referenceScreen: next?.display.id.screen) { editor }
        case nil: ()
        }
    }

    private func remove(_ panel: DesktopOverlays.Panel?, unlessIn next: DesktopOverlays.Panel?) {
        switch (panel, next) {
        case (.radial, .radial), (.zoneEditor, .zoneEditor), (.capture, .capture), (nil, _): ()
        case (.radial, _): radial.hide()
        case (.zoneEditor, _):
            zoneEditor.onInteractiveDismissRequest = nil
            zoneEditor.dismiss(animated: false)
        case (.capture, _):
            workspaceCapture.onInteractiveDismissRequest = nil
            workspaceCapture.dismiss(animated: false)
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
        let size = SwitcherPanelView.preferredSize(
            in: display?.usableBounds.size ?? .zero, columns: desktop.policy.switcherColumns, configuration: settings.switcher, environment: appearance.environment(scale: display?.drawingScale ?? 1))
        let visible = switcher.show(at: .screen(displayID: display?.id.rawValue), size: size, referenceScreen: display?.id.screen) {
            SwitcherPanelView(
                state: state, policy: desktop.policy, configuration: settings.switcher, accent: accent, displays: desktop.displays, destination: display, thumbnails: thumbnails,
                capture: CaptureService(connection: connection), requestingScreenCapture: requestingScreenCapture, send: send)
        }
        switch display {
        case let display? where visible && switcher.isPresented && !display.isRetired: ()
        case .some, nil:
            remove(shown.panel?.value, unlessIn: nil)
            shown.panel = nil
            send(.input(.switcher(.acted(.cancel, from: .panel(state.id)))))
        }
    }

    private func present(_ projection: WorkspaceNavigation?, on display: UUID, accent: PerceptualColor?) {
        switch projection {
        case let projection?:
            let overlay = navigation[display] ?? WorkspaceNavigationController(host: host, appearance: appearance, send: send)
            navigation[display] = overlay
            overlay.show(projection, configuration: settings.navigation, accent: accent.map(AdaptiveColor.init(uniform:)))
        case nil: navigation.removeValue(forKey: display)?.hide()
        }
    }

    // --- [MOTION]

    func proxy(_ moves: [WindowMove], mode: WindowProxyMode, rendering: WindowMotion.ProxyRendering, on connection: ServerConnection, displays: [Desktop.Display]) async -> ProxyAnimatorOverlay? {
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
        let detail: String? =
            switch (failure, failure[case: \.windowServer]) {
            case _ where latestSwitcherSession != panel.id: nil
            case (.cancelled, _), (_, .cancelled): nil
            case (.windowNotFound, _), (_, .absent), (_, .noSuchProcess): String(localized: "The selected target is no longer available.", bundle: .module)
            default: failure.localizedDescription
            }
        switch detail {
        case let detail?: flash(title: String(localized: "Couldn’t switch", bundle: .module), subtitle: detail, on: panel.displayID, in: desktop, clearances: clearances, session: panel.id)
        case nil: ()
        }
    }

    func flash(title: String, subtitle: String?, on chosen: Desktop.Display.ID?, in desktop: DesktopState, clearances: Result<[MenuBarClearance], WindowServerError>?, session: UInt64? = nil) {
        dismissNotice()
        let content = FlashToast(title: title, subtitle: subtitle)
        announce(content.text)
        let duration = desktop.policy.flashDuration(reading: content.text)
        notice = duration > .zero ? Notice(content: content, chosen: chosen, displays: desktop.displays, clearances: clearances, session: session) : nil
        placeNotice(fresh: true)
        notice?.dismissal = Task { [weak self, clock] in
            try await clock.sleep(for: duration)
            try Task.checkCancellation()
            self?.dismissNotice(animated: true)
        }
    }

    func announce(_ text: String) {
        NSAccessibility.post(element: NSApplication.shared, notification: .announcementRequested, userInfo: [.announcement: text, .priority: NSAccessibilityPriorityLevel.high.rawValue])
    }

    private func placeNotice(fresh: Bool = false) {
        switch notice {
        case let notice?:
            let available = notice.displays.filter(\.canPresent)
            let display = lockScreen.destination(chosen: notice.chosen, among: available) ?? available.first(where: \.isMain) ?? available.first
            switch display {
            case nil: dismissNotice()
            case let display?:
                let measured =
                    settings.avoidsOccupiedMenuBar && (display.configuration.isCurrentAttachment || fresh && !display.configuration.hasAttachment)
                    ? notice.clearances?.success?.first { area in area.displayID == display.id && area.displayBounds == display.bounds } : nil
                let (panel, placement) = placement(on: display, measured: measured)
                var profile = panel.profile
                profile.staysAboveLockScreen = lockScreen.isActive
                [toast, notchToast].filter { other in other !== panel }.forEach { other in other.dismiss(animated: false) }
                panel.applyProfile(profile)
                let presented = panel.show(at: placement, referenceScreen: display.id.screen) { notice.content }
                switch placement {
                case .anchored(let span, _, _, _, _) where presented && (panel.frame?.width ?? .infinity) > span.width:
                    panel.updateFrame(at: belowMenu(on: display), referenceScreen: display.id.screen)
                default: ()
                }
            }
        case nil: ()
        }
    }

    private func placement(on display: Desktop.Display, measured: MenuBarClearance?) -> (panel: SurfacePanel<FlashToast>, placement: PanelPlacement) {
        let anchor = measured.flatMap { area in display.appKitFrame.flatMap { frame in area.translated(to: frame, on: display.id) } }.flatMap { area in
            area.clearSpan.map { span in CGRect(x: span.lowerBound, y: area.displayBounds.maxY - area.menuBarHeight, width: span.upperBound - span.lowerBound, height: area.menuBarHeight) }
        }
        let isNotched =
            settings.notchToasts && display.safeAreaInsets.top > 0 && (!settings.avoidsOccupiedMenuBar || measured?.notch != nil && anchor != nil && display.configuration.isCurrentAttachment)
        menuSample = isNotched ? measured.map { area in (display, area) } : nil
        return isNotched
            ? (notchToast, .notch(on: .id(display.uuid))) : (toast, anchor.map { anchor in PanelPlacement.anchored(rect: anchor, edge: .bottom, flipIfOverflow: false) } ?? belowMenu(on: display))
    }

    private func belowMenu(on display: Desktop.Display) -> PanelPlacement {
        let bar = settings.avoidsOccupiedMenuBar ? max(0, display.usableBounds.minY - display.bounds.minY) : 0
        return .screen(.top, inset: CGSize(width: 0, height: bar + toast.theme.spacing.md), displayID: display.id.rawValue)
    }

    private func dismissNotice(animated: Bool = false) {
        switch notice.take() {
        case let previous?:
            previous.dismissal?.cancel()
            menuSample = nil
            [toast, notchToast].forEach { panel in panel.dismiss(animated: animated) }
        case nil: ()
        }
    }
}

class GlassVariantPanel: SurfacePanelWindow {
    private let glassVariant: @MainActor () -> Int?
    private let originals = NSMapTable<NSGlassEffectView, NSNumber>.weakToStrongObjects()
    private weak var glass: NSGlassEffectView?

    init(glassVariant: @escaping @MainActor () -> Int?) {
        self.glassVariant = glassVariant
        super.init(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
    }

    override func glassChanged(to view: NSGlassEffectView?) {
        glass = view
        refreshGlass()
    }

    func refreshGlass() {
        contentView?.needsDisplay = true
        let variant = glassVariant()
        let selected = variant == nil ? nil : glass
        originals.keyEnumerator().allObjects.compactMap { $0 as? NSGlassEffectView }.filter { $0 !== selected }.forEach { view in
            switch originals.object(forKey: view)?.intValue {
            case let original? where view.overlayVariant == original || view.applyVariant(original): originals.removeObject(forKey: view)
            default: ()
            }
        }
        switch (selected, selected?.overlayVariant, variant) {
        case (let view?, let previous?, let variant?) where previous != variant:
            originals.setObject(originals.object(forKey: view) ?? NSNumber(value: previous), forKey: view)
            view.applyVariant(variant)
        default: ()
        }
        glass?.needsDisplay = true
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

    let source: Model
    let title: LocalizedStringResource
    let accent: AdaptiveColor?
    let showing: UUID
    var canSave: (Model) -> Bool = { _ in true }
    let save: (Model) -> Void
    let cancel: () -> Void
    let editor: (Binding<Model>) -> Editor

    var body: some View { Editing(panel: self).environment(\.themeAccent, accent).id(showing) }
}
