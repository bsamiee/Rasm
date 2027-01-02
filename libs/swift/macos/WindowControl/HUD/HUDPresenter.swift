internal import Accessibility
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
internal import MacOSSPI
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
            case .some, nil: return nil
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

    @MainActor private struct PlacedNotice {
        let content: NoticeContent
        let chosen: Desktop.Display.ID?
        let session: UInt64?
        var displays: [Desktop.Display]
        var clearances: Result<[MenuBarClearance], WindowServerError>?
        var panel: SurfacePanel<NoticeContent>?
        var dismissal: Task<Void, any Error>?

        func present(in presenter: HUDPresenter, policy: DesktopPolicy) {
            let duration = policy.noticeDuration(reading: content.text)
            presenter.dismissNotice()
            presenter.announce(content.text)
            presenter.notice = duration > .zero ? self : nil
            presenter.placeNotice(fresh: true)
            presenter.notice?.dismissal = Task { [weak presenter, clock = presenter.clock] in
                try await clock.sleep(for: duration)
                try Task.checkCancellation()
                presenter?.dismissNotice(animated: true)
            }
        }

        func dismiss(animated: Bool) {
            dismissal?.cancel()
            panel?.dismiss(animated: animated)
        }
    }

    private let clock: any Clock<Duration>
    private let send: @Sendable (DesktopEvent) -> Void
    private let appearance: OverlayAppearance
    private let requestingScreenCapture: Bool
    private let logger = Logger(subsystem: String(reflecting: WindowController.self), category: "HUD")

    private var settings: WindowSettings.Overlays
    private var shown = Layers()
    private var request: UInt64 = 0
    private var style: (policy: DesktopPolicy, settings: WindowSettings.Overlays)?
    private var navigation: [UUID: WorkspaceNavigationController] = [:]
    private var latestSwitcherSession: UInt64?
    private var notice: PlacedNotice?
    private var menuSample: (display: Desktop.Display, area: MenuBarClearance)?
    private var borderDisplays: [Desktop.Display] = []

    private lazy var lockScreen = LockScreenPanels(clock: clock) { [weak self] in self?.placeNotice() }
    private lazy var radial = WindowMenuPanel(configuration: settings.radial, appearance: appearance, host: host) { [send] input in send(.input(.radial(input))) }
    private lazy var zonePreview = ZonePreviewOverlayController(configuration: settings.zones, appearance: appearance, host: host)
    private lazy var focusBorder = FocusBorderOverlayController(configuration: settings.focusBorder, appearance: appearance, host: host) { [weak self] in self?.shown.border = nil }
    private lazy var switcher: SurfacePanel<SwitcherPanelView> = panel(SwitcherPanelView.profile)
    private lazy var thumbnails = SwitcherThumbnails(clock: clock)
    private lazy var zoneEditor: SurfacePanel<EditorContent<ZoneEditorModel, ZoneLayoutEditorView>> = panel(Self.editorProfile)
    private lazy var workspaceCapture: SurfacePanel<EditorContent<DesktopCaptureEditorModel<WindowSnapshot.ID>, DesktopCaptureEditorView<WindowSnapshot.ID>>> = panel(Self.editorProfile)
    private lazy var screenNotice: SurfacePanel<NoticeContent> = panel(.hud)

    private lazy var notchNotice: SurfacePanel<NoticeContent> = {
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
            let panel = GlassPanel(variant: { [weak self] in self?.settings.glassVariant }, forcesActiveAppearance: { [weak self] in self?.settings.forcesActiveAppearance == true })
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
        try await lockScreen.adopt(next.lockScreenLevel, settlingWithin: timeout) { () throws(WindowServerError) in try focusBorder.configure(next.focusBorder) }
        request &+= 1
        settings = next
        lockScreen.panels.forEach { panel in panel.refreshGlass() }
        radial.configure(next.radial)
        zonePreview.configuration = next.zones
    }

    func shutdown() async {
        request &+= 1
        latestSwitcherSession = nil
        borderDisplays = []
        style = nil
        dismissNotice()
        remove(exchange(&shown, with: Layers()).panel?.value, unlessIn: nil)
        zonePreview.dismiss()
        focusBorder.hide()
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
        case .some where policy.noticeDuration <= .zero: dismissNotice()
        case let prior? where prior.displays != desktop.displays || isRestyled:
            notice?.displays = desktop.displays
            notice?.clearances = prior.displays == desktop.displays && prior.displays.allSatisfy(\.configuration.isCurrentAttachment) ? prior.clearances : nil
            placeNotice()
        case .some, nil: break
        }
        func updates(to next: Layers, displays: [Desktop.Display]) -> [Update] {
            let previous = shown
            let redrawBorder = isRestyled || borderDisplays != displays || displays.contains { !$0.configuration.isCurrentAttachment }
            let panels = [
                Update(isChanged: previous.panel != next.panel || desktop.displays != borderDisplays && next.panel?.value.switcher != nil, display: next.panel?.display) { accent in
                    self.replace(previous.panel?.value, with: next.panel, in: desktop, on: connection, accent: accent)
                },
                Update(isChanged: previous.preview != next.preview, display: next.preview?.display) { accent in
                    self.zonePreview.present(next.preview?.value, accent: accent.map(AdaptiveColor.init(uniform:)))
                },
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
            let displays = desktop.displays.filter(\.configuration.canPresent)
            let isUnchanged = displays.count == desktop.displays.count && opening == shown
            let next = isUnchanged ? desired : layers(of: overlays, in: desktop)
            let redrawn = isUnchanged ? changes : updates(to: next, displays: displays)
            shown = next
            borderDisplays = displays
            style = (policy, settings)
            redrawn.forEach { update in update.present(update.display.flatMap { display in tints[display.uuid] }) }
        case nil: return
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

    private func replaceBorder(
        _ previous: Placed<WindowSnapshot>?, with next: Placed<WindowSnapshot>?, isRestyled: Bool, on connection: ServerConnection, displays: [Desktop.Display], accent: PerceptualColor?
    ) {
        switch (previous, next) {
        case (let old?, let new?)
        where !isRestyled && old.display == new.display && old.value.frame.size == new.value.frame.size && old.value.with({ $0.frame = new.value.frame }) == new.value && focusBorder.follows(new.value):
            break
        case (_, let next?):
            let window = next.value
            do throws(WindowServerError) { try focusBorder.show(window, on: connection, displays: displays, accent: accent) } catch {
                shown.border = nil
                focusBorder.hide()
                logger.error("Focus border unavailable: \(String(describing: error), privacy: .public)")
            }
        case (_, nil): focusBorder.hide()
        }
    }

    private func replace(_ previous: DesktopOverlays.Panel?, with next: Placed<DesktopOverlays.Panel>?, in desktop: DesktopState, on connection: ServerConnection, accent: PerceptualColor?) {
        remove(previous, unlessIn: next?.value)
        let accent = accent.map(AdaptiveColor.init(uniform:))
        switch (next?.value, next?.display) {
        case (.radial(let menu)?, _): radial.show(menu, accent: accent)
        case (.switcher(let state)?, let display?): present(state, on: display, in: desktop, connection: connection, accent: accent)
        case (.zoneEditor(let edit)?, let display?):
            let finish: (ZoneEditorModel?) -> Void = { [send] draft in send(.zonesEdited(edit, draft: draft)) }
            let model = ZoneEditorModel(layout: edit.layout, referenceSize: display.usableBounds.size, metrics: appearance.zoneEditor)
            let editor = DraftEditor(LocalizedStringResource("Apply", bundle: .module), editing: model, onFinish: finish) { model in ZoneLayoutEditorView(model: model) }
            present(EditorContent(id: edit.id, accent: accent, editor: editor), in: zoneEditor, on: display) { finish(nil) }
        case (.capture(let capture)?, let display?):
            let finish: (DesktopCaptureEditorModel<WindowSnapshot.ID>?) -> Void = { [send, id = capture.opening] draft in send(.captureEnded(id, layout: draft?.snapshot)) }
            let editor = DraftEditor(LocalizedStringResource("Save", bundle: .module), editing: capture, canCommit: \.canSave, onFinish: finish) { [metrics = appearance.captureEditor] model in
                DesktopCaptureEditorView(model: model, metrics: metrics)
            }
            present(EditorContent(id: capture.opening, accent: accent, editor: editor), in: workspaceCapture, on: display) { finish(nil) }
        case (.switcher?, nil), (.zoneEditor?, nil), (.capture?, nil), (nil, _): break
        }
    }

    private func remove(_ panel: DesktopOverlays.Panel?, unlessIn next: DesktopOverlays.Panel?) {
        switch panel {
        case .radial where next?.radial == nil: radial.hide()
        case .zoneEditor where next?.zoneEditor == nil: zoneEditor.closeSession()
        case .capture where next?.capture == nil: workspaceCapture.closeSession()
        case .switcher(let prior) where next?.switcher == nil:
            thumbnails.reset(session: prior.id)
            switcher.closeSession()
        case .switcher(let prior) where prior.id != next?.switcher?.id: thumbnails.reset(session: prior.id)
        case .radial, .zoneEditor, .capture, .switcher, nil: break
        }
    }

    private func present(_ state: SwitcherState, on display: Desktop.Display, in desktop: DesktopState, connection: ServerConnection, accent: AdaptiveColor?) {
        latestSwitcherSession = state.id
        dismissNotice(supersededBy: state.id)
        let dispatch: @MainActor (SwitcherEvent.Action) -> Void = { [send, id = state.id] action in send(.input(.switcher(.acted(action, from: .panel(id))))) }
        let size = SwitcherPanelView.preferredSize(
            in: display.usableBounds.size, columns: desktop.policy.switcherColumns, configuration: settings.switcher, environment: appearance.environment(scale: display.effectiveScale))
        let content = SwitcherPanelView(
            state: state, policy: desktop.policy, configuration: settings.switcher, accent: accent, displays: desktop.displays, destination: display, thumbnails: thumbnails,
            capture: CaptureService(connection: connection), requestingScreenCapture: requestingScreenCapture, dispatch: dispatch)
        present(content, in: switcher, on: display, size: size) { dispatch(.cancel) }
    }

    private func present<Content: View>(_ content: Content, in panel: SurfacePanel<Content>, on display: Desktop.Display, size: CGSize? = nil, cancel: @escaping @MainActor () -> Void) {
        let turn = request
        panel.onInteractiveDismissRequest = { _ in cancel() }
        switch panel.place(on: display, at: .screen(displayID: display.id.rawValue), size: size, content: { content }) {
        case nil where request == turn:
            remove(shown.panel.take()?.value, unlessIn: nil)
            cancel()
        case .some, nil: return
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

    func proxy(_ moves: [WindowMove], mode: WindowProxyMode, rendering: WindowMotion.ProxyRendering, on connection: ServerConnection, displays: [Desktop.Display]) async -> WindowTransitionOverlay? {
        switch rendering {
        case .native: return nil
        case .shader, .combined:
            let style = settings.proxy
            let captures = await WindowTransitionOverlay.capture(moves, on: connection, displays: displays, pixelBudget: settings.proxyPixelBudget, maxConcurrent: style.maximumConcurrentCaptures)
            let pictured = mode == .edgeMargin ? moves : moves.filter { captures[$0.id] != nil }
            let ordered = captures.isEmpty ? pictured : backToFront(pictured)
            return ordered.isEmpty ? nil : WindowTransitionOverlay(ordered, mode: mode, rendering: rendering, style: style, appearance: appearance, captures: captures, displays: displays, host: host)
        }
    }

    private func backToFront(_ moves: [WindowMove]) -> [WindowMove] {
        let ranks = Dictionary(((try? ServerConnection.windowIDs()) ?? []).enumerated().map { rank, id in (id, rank) }) { first, _ in first }
        let (unlisted, listed) = moves.partitioned { move in ranks[move.id] != nil }
        return unlisted + listed.sorted { lhs, rhs in (ranks[lhs.id] ?? 0) > (ranks[rhs.id] ?? 0) }
    }

    func followBorder(of id: CGWindowID) { focusBorder.follow(id) }

    func commit(_ operations: [WindowTransactionOperation], moving windows: [WindowMove], at progress: Double, on connection: ServerConnection) throws(WindowServerError) {
        let moving = shown.border.flatMap { border in windows.first { move in move.window.matches(border.value) } }
        switch moving {
        case let move?: try focusBorder.place(move.travel(in: .zero).frame(at: progress), alongside: operations, on: connection)
        case nil: try connection.performTransaction(operations)
        }
    }

    func removeBorder(for departed: Set<CGWindowID>) { focusBorder.remove(departed) }

    // --- [NOTICES]

    func presentSwitcherActivationFailure(_ failure: WindowControlError?, from panel: SwitcherState?, in desktop: DesktopState, clearances: Result<[MenuBarClearance], WindowServerError>?) {
        let detail = latestSwitcherSession == panel?.id ? failure?.activationDetail : nil
        let content = detail.map { detail in NoticeContent(title: String(localized: "Couldn’t switch", bundle: .module), subtitle: detail) }
        show(content, on: panel?.displayID, in: desktop, clearances: clearances, session: panel?.id)
    }

    func showNotice(title: String, subtitle: String?, on chosen: Desktop.Display.ID?, in desktop: DesktopState, clearances: Result<[MenuBarClearance], WindowServerError>?) {
        show(NoticeContent(title: title, subtitle: subtitle), on: chosen, in: desktop, clearances: clearances, session: nil)
    }

    private func show(_ content: NoticeContent?, on chosen: Desktop.Display.ID?, in desktop: DesktopState, clearances: Result<[MenuBarClearance], WindowServerError>?, session: UInt64?) {
        let next = content.map { PlacedNotice(content: $0, chosen: chosen, session: session, displays: desktop.displays, clearances: clearances) }
        next?.present(in: self, policy: desktop.policy)
    }

    func announce(_ text: String?) {
        text.map { message in
            var announcement = AttributedString(message)
            announcement.accessibilitySpeechAnnouncementPriority = .high
            return AccessibilityNotification.Announcement(announcement)
        }?.post()
    }

    private func placeNotice(fresh: Bool = false) {
        let available = notice?.displays.filter(\.configuration.canPresent) ?? []
        let display = lockScreen.destination(chosen: notice?.chosen, among: available) ?? available.first(where: \.isMain) ?? available.first
        switch (notice, display) {
        case (let held?, let display?):
            let attached = display.configuration.isCurrentAttachment || fresh && !display.configuration.hasAttachment
            let clearances = settings.avoidsOccupiedMenuBar && attached ? held.clearances?.success : nil
            let measured = clearances?.first { area in area.displayID == display.id && area.displayBounds == display.bounds }
            let (panel, placement, room) = placement(on: display, measured: measured)
            let replaced = held.panel === panel ? nil : held.panel
            replaced?.dismiss(animated: false)
            var profile = panel.profile
            profile.staysAboveLockScreen = lockScreen.isActive
            panel.applyProfile(profile)
            notice?.panel = panel
            let shown = panel.place(on: display, at: placement) { held.content }
            let fits = (shown?.frame?.width ?? CGFloat.infinity) <= room
            shown?.updateFrame(at: fits ? placement : screenPlacement(on: display), referenceScreen: display.id.screen)
        case (nil, _), (_, nil): dismissNotice()
        }
    }

    private func placement(on display: Desktop.Display, measured: MenuBarClearance?) -> (panel: SurfacePanel<NoticeContent>, placement: PanelPlacement, room: CGFloat) {
        let anchor = measured.flatMap { area in display.appKitFrame.flatMap { frame in area.translated(to: frame, on: display.id) } }.flatMap { area in
            area.clearSpan.map { span in CGRect(x: span.lowerBound, y: area.displayBounds.maxY - area.menuBarHeight, width: span.upperBound - span.lowerBound, height: area.menuBarHeight) }
        }
        let isNotched =
            settings.noticeAlignment == nil && settings.showsNoticesInNotch && display.safeAreaInsets.top > 0
            && (!settings.avoidsOccupiedMenuBar || measured?.notch != nil && anchor != nil && display.configuration.isCurrentAttachment)
        menuSample = isNotched ? measured.map { area in (display, area) } : nil
        let placed = settings.noticeAlignment == nil ? anchor : nil
        let below = placed.map { anchor in PanelPlacement.anchored(rect: anchor, edge: .bottom, flipIfOverflow: false) } ?? screenPlacement(on: display)
        return isNotched ? (notchNotice, .notch(on: .id(display.uuid)), .infinity) : (screenNotice, below, placed?.width ?? .infinity)
    }

    private func screenPlacement(on display: Desktop.Display) -> PanelPlacement {
        let alignment = settings.noticeAlignment.map { point in UnitPoint(x: point.x, y: point.y) } ?? .top
        let bar = settings.avoidsOccupiedMenuBar && alignment.y == 0 ? max(0, display.usableBounds.minY - display.bounds.minY) : 0
        let margin = screenNotice.theme.spacing.md
        return .screen(alignment, inset: CGSize(width: margin, height: bar + margin), displayID: display.id.rawValue)
    }

    private func dismissNotice(animated: Bool = false, supersededBy session: UInt64? = nil) {
        let isSuperseded = session == nil || notice?.session.map { held in held != session } == true
        let ended = isSuperseded ? notice.take() : nil
        menuSample = notice == nil ? nil : menuSample
        ended?.dismiss(animated: animated)
    }
}

final class GlassPanel: SurfacePanelWindow {
    private let variant: @MainActor () -> Int?
    private let forcesActiveAppearance: @MainActor () -> Bool
    private let originals = NSMapTable<NSGlassEffectView, NSNumber>.weakToStrongObjects()
    private weak var glass: NSGlassEffectView?

    init(variant: @escaping @MainActor () -> Int? = { nil }, forcesActiveAppearance: @escaping @MainActor () -> Bool = { false }) {
        (self.variant, self.forcesActiveAppearance) = (variant, forcesActiveAppearance)
        super.init(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
    }

    override var hasActiveAppearanceIgnoringKeyFocus: Bool { forcesActiveAppearance() }

    override func glassChanged(to view: NSGlassEffectView?) {
        glass = view
        refreshGlass()
    }

    func refreshGlass() {
        contentView?.needsDisplay = true
        let chosen = variant()
        let styled = chosen == nil ? nil : glass
        let released = originals.keyEnumerator().allObjects.compactMap { entry in entry as? NSGlassEffectView }.filter { view in view !== styled }
        let restored = released.filter { view in originals.object(forKey: view).map { original in view.variant == original || view.setVariant(original.intValue) } == true }
        restored.forEach { view in originals.removeObject(forKey: view) }
        switch (styled, styled?.variant, chosen) {
        case (nil, _, _), (_, nil, _), (_, _, nil): break
        case (_, let current?, let chosen?) where current.intValue == chosen: break
        case (let view?, let current?, let chosen?):
            originals.setObject(originals.object(forKey: view) ?? current, forKey: view)
            _ = view.setVariant(chosen)
        }
        glass?.needsDisplay = true
    }
}

private struct NoticeContent: View {
    @Environment(\.theme) private var theme

    let title: String
    let subtitle: String?

    var text: String { [title, subtitle].compactMap(\.self).formatted(.list(type: .and, width: .narrow)) }

    var body: some View {
        VStack(spacing: theme.spacing.xxs) {
            Text(title).textRole(.headline)
            subtitle.map { line in Text(line).font(theme.typography.caption).foregroundStyle(.secondary) }
        }.padding(.horizontal, theme.spacing.lg).padding(.vertical, theme.spacing.sm)
    }
}

private struct EditorContent<Model: Equatable, Editor: View>: View {
    let id: UUID
    let accent: AdaptiveColor?
    let editor: DraftEditor<Model, Editor>

    var body: some View { editor.environment(\.themeAccent, accent).id(id) }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension SurfacePanel {
    fileprivate func closeSession() {
        onInteractiveDismissRequest = nil
        dismiss(animated: false)
    }
}

extension WindowControlError {
    fileprivate var activationDetail: String? {
        let isMissing = [.windowNotFound, .windowServer(.absent), .windowServer(.noSuchProcess)].contains(self)
        return [.cancelled, .windowServer(.cancelled)].contains(self) ? nil : isMissing ? String(localized: "The selected target is no longer available.", bundle: .module) : localizedDescription
    }
}
