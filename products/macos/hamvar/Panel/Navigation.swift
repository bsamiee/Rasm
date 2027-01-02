private import AppKit
internal import CasePaths
internal import Containers
internal import Foundation
private import Hosting
internal import InputMapping
internal import Interface
internal import Observation
private import PrivacyUI
internal import SwiftUI
internal import Tagged

// --- [TYPES] ---------------------------------------------------------------------------

@MainActor @Observable final class Navigation {
    @CasePathable nonisolated enum Page: Hashable, Sendable {
        case devices, pointer, bindings, macros
        case indicators, profiles, windows, audio, applications, input, keyboards
        case profile(Profile.ID)
        case application(String)
        case timing, actions, presets, settings

        var label: (title: LocalizedStringResource, symbol: String) {
            switch self {
            case .devices: ("Devices", "desktopcomputer")
            case .pointer: ("Pointer", "cursorarrow")
            case .bindings: ("Bindings", Theme.panel.symbols.commands.name)
            case .macros: ("Macros", Theme.panel.symbols.layers.name)
            case .indicators: ("Visual Indicators", "rectangle.on.rectangle")
            case .profiles, .profile: ("Profiles", "person.crop.rectangle.stack")
            case .windows: ("Windows", "macwindow.on.rectangle")
            case .audio: ("Audio", "speaker.wave.2")
            case .applications, .application: ("Applications", "app.dashed")
            case .input: ("Input", "dot.radiowaves.left.and.right")
            case .keyboards: ("Keyboards", Theme.panel.symbols.shortcuts.name)
            case .timing: ("Timing", "timer")
            case .actions: ("Actions", "slider.horizontal.3")
            case .presets: ("Presets", "books.vertical")
            case .settings: ("Settings", "gearshape")
            }
        }
    }

    nonisolated enum Editor: Hashable, Sendable {
        case setup, events, radialMenu
        case mapping(URL)
        case binding(UUID, phase: BindingPhase? = nil)
        case macro(UUID)
    }

    struct Tab: Identifiable {
        let id: Page
        let routes = NavigationRoutes<Page>(presents: { $0 == .settings })
    }

    let tabs: [Tab]
    let panels: StatusItemPanels
    private(set) var active: Tab
    let editors = NavigationRoutes<Editor>()

    init(undoManager: UndoManager) {
        panels = StatusItemPanels(undoManager: undoManager)
        let devices = Tab(id: .devices)
        tabs = [devices, Tab(id: .pointer), Tab(id: .bindings), Tab(id: .macros)]
        active = devices
    }

    private var plan: NavigationPlan<Page> { active.routes.plan }
    private var trail: [Page] { [active.id] + plan.path + [plan.presentation].compactMap(\.self) }
    var page: Page { trail.last ?? active.id }
    var previous: Page? { trail.dropLast().last }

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
        case nil where plan.path.last == destination: active.routes.open(.init(path: plan.path))
        case nil: active.routes.show(destination)
        }
    }

    func retain(where isValid: (Page) -> Bool) { active.routes.open(.init(path: plan.path.filter(isValid), presentation: plan.presentation)) }

    func present(_ editor: Editor) {
        switch editor {
        case .setup: editors.present(editor)
        case .binding, .events, .macro, .radialMenu, .mapping: editors.open(.init(path: [editor], presentation: editors.plan.presentation))
        }
    }

    // --- [PRESENTATION]

    func run(in session: Session) async {
        var dismissal = PanelDismissalPolicy.manual
        dismissal.consumesUnhandledEscape = true
        let profile = PanelProfile(keyFocus: .whenNeeded, chrome: .init(cornerPolicy: .themed(.panel)), transition: .instant, dismissal: dismissal)
        let editor = PanelProfile(level: .floating, chrome: .init(cornerPolicy: .themed(.card)), transition: .instant, dismissal: dismissal)
        editors.open(.init(path: editors.plan.path, presentation: session.access.permissions.isSetupFinished ? editors.plan.presentation : .setup))
        await panels.run(
            autosaveName: AppIdentity.current.identifier, behavior: .removalAllowed, isVisible: { session.store.imported?.global.showsMenu }, profile: profile, editorProfile: editor, theme: .panel,
            presentation: { [editors] in editors.plan.presentation ?? editors.plan.path.last }, describing: { session.menuDescription }, onPresented: session.access.permissions.refresh,
            onFailure: session.report, label: { MenuLabel().environment(session) }, content: { ControlPanel(session: session, floating: $0) }, editor: { EditorPanel(editor: $0, session: session) })
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Navigation.Page {
    @MainActor func link(in session: Session) -> some View {
        Button {
            session.navigation.show(self)
        } label: {
            OutlineRow {
                HStack(spacing: Theme.panel.spacing.md) {
                    Glyph(.system(label.symbol)).alignedColumn(0, alignment: .center)
                    Text(label.title).alignedColumn(1, width: .filling)
                }
            }
        }.buttonStyle(.menuRow(dismissesPanel: false, opensPage: true))
    }
}
