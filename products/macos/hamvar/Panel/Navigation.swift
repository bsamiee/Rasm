internal import AppKit
private import AsyncAlgorithms
private import Concurrency
internal import Foundation
private import Hosting
internal import InputMapping
internal import Interface
internal import Observation
private import SwiftUI
internal import Tagged

// --- [TYPES] ---------------------------------------------------------------------------

@MainActor @Observable final class Navigation: NSObject, NSWindowDelegate {
    nonisolated enum Page: Hashable, Sendable {
        case devices, pointer, bindings, macros
        case indicators, profiles, windows, audio, applications, input, keyboards
        case profile(Profile.ID)
        case application(String)
        case timing, actions, presets, settings

        var title: LocalizedStringResource { label.title }
        var symbol: String { label.symbol }

        private var label: (title: LocalizedStringResource, symbol: String) {
            switch self {
            case .devices: ("Devices", "desktopcomputer")
            case .pointer: ("Pointer", "cursorarrow")
            case .bindings: ("Bindings", "command")
            case .macros: ("Macros", "square.stack.3d.up")
            case .indicators: ("Visual Indicators", "rectangle.on.rectangle")
            case .profiles, .profile: ("Profiles", "person.crop.rectangle.stack")
            case .windows: ("Windows", "macwindow.on.rectangle")
            case .audio: ("Audio", "speaker.wave.2")
            case .applications, .application: ("Applications", "app.dashed")
            case .input: ("Input", "dot.radiowaves.left.and.right")
            case .keyboards: ("Keyboards", "keyboard")
            case .timing: ("Timing", "timer")
            case .actions: ("Actions", "slider.horizontal.3")
            case .presets: ("Presets", "books.vertical")
            case .settings: ("Settings", "gearshape")
            }
        }
    }

    nonisolated enum Editor: Hashable, Sendable {
        case setup, events, ring
        case binding(UUID, phase: InputPhase? = nil)
        case macro(UUID)
    }

    struct Tab: Identifiable {
        let id: Page
        let routes = NavigationRoutes<Page>(presents: { $0 == .settings })
    }

    let tabs: [Tab]
    private let undoManager: UndoManager
    private var active: Tab
    private let editors = NavigationRoutes<Editor>()
    private let openings = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))

    init(undoManager: UndoManager) {
        self.undoManager = undoManager
        let devices = Tab(id: .devices)
        tabs = [devices, Tab(id: .pointer), Tab(id: .bindings), Tab(id: .macros)]
        active = devices
    }

    private var plan: NavigationPlan<Page> { active.routes.plan }
    var page: Page { plan.presentation ?? plan.path.last ?? active.id }
    var previous: Page? {
        switch plan.presentation {
        case .some: plan.path.last ?? active.id
        case nil: plan.path.last.map { _ in plan.path.dropLast().last ?? active.id }
        }
    }

    var tab: Page? {
        get { plan.presentation == nil ? active.id : nil }
        set { select(tabs.first { $0.id == newValue } ?? active) }
    }

    private func select(_ tab: Tab) {
        active.routes.open(.init(path: plan.path))
        active = tab
    }

    func show(_ destination: Page) {
        switch tabs.first(where: { $0.id == destination }) {
        case let root?:
            select(root)
            root.routes.open(.init())
        case nil where destination != page: active.routes.show(destination)
        case nil: break
        }
    }

    func back() { active.routes.step(.back) }
    func open() { openings.continuation.yield(()) }
    func dismiss() { editors.step(.back) }

    func present(_ editor: Editor) {
        switch editor {
        case .setup: editors.present(editor)
        default: editors.open(.init(path: [editor], presentation: editors.plan.presentation))
        }
    }

    // --- [PRESENTATION]

    func windowWillReturnUndoManager(_: NSWindow) -> UndoManager? { undoManager }

    func run(in session: Session) async {
        var host = PanelHost.live
        host.makeWindow = { [weak self] profile in
            let window = PanelHost.live.makeWindow(profile)
            window.delegate = self
            return window
        }
        var dismissal = PanelDismissalPolicy.manual
        dismissal.consumesUnhandledEscape = true
        let profile = PanelProfile(keyFocus: .whenNeeded, chrome: .init(cornerPolicy: .themed(.panel)), transition: .instant, dismissal: dismissal)
        let panel = SurfacePanel(profile: profile, theme: .panel, host: host) { ControlPanel(session: session, floating: false) }
        let detached = SurfacePanel<ControlPanel>(profile: profile.pinned, theme: .panel, host: host)
        let floating = SurfacePanel<EditorPanel>(profile: .init(level: .floating, chrome: .init(cornerPolicy: .themed(.card)), transition: .instant, dismissal: dismissal), theme: .panel, host: host)
        let status = StatusItemSession(
            autosaveName: AppIdentity.current.identifier, opening: .panel(panel), describing: { [indicators = session.indicators] in indicators.description },
            label: { MenuLabel().environment(session) })
        panel.onPresented = { [access = session.access] in
            detached.dismiss(animated: false)
            access.refreshPermissions()
        }
        detached.onPresented = session.access.refreshPermissions
        floating.onPresented = session.access.refreshPermissions
        [panel, detached].forEach { $0.onMonitoringFailure = session.report }
        floating.onMonitoringFailure = session.report
        status.install()
        defer {
            floating.dismiss(animated: false)
            detached.dismiss(animated: false)
            status.tearDownSession()
            session.updates.panelVisible = false
        }
        editors.open(.init(path: editors.plan.path, presentation: session.access.needsSetup ? .setup : editors.plan.presentation))
        let presentations = Observations { [editors] in editors.plan.presentation ?? editors.plan.path.last }.removeDuplicates()
        let visibility = Observations { session.access.needsSetup || panel.isPresented || detached.isPresented || floating.isPresented }.removeDuplicates()
        await withDiscardingTaskGroup { group in
            group.addTask { @MainActor in await visibility.forEach { session.updates.panelVisible = $0 } }
            group.addTask { @MainActor [openings] in
                await openings.stream.forEach { _ in
                    NSApplication.shared.unhideWithoutActivation()
                    panel.dismiss(animated: false)
                    detached.show(at: .screen()) { ControlPanel(session: session, floating: true) }
                    detached.panelWindow?.orderFrontRegardless()
                }
            }
            await presentations.forEach { request in
                switch request {
                case let editor?: floating.show(at: .screen()) { EditorPanel(editor: editor, session: session) }
                case nil: floating.dismiss(animated: false)
                }
            }
            group.cancelAll()
        }
    }
}
