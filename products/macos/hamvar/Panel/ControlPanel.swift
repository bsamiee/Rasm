internal import Containers
private import Files
internal import Foundation
private import IdentifiedCollections
private import InputMapping
private import Interface
internal import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

struct ControlPanel: View {
    let session: Session
    let floating: Bool

    @Environment(\.dismissPanel) private var dismiss
    @Environment(\.theme.spacing) private var spacing
    @Environment(\.theme.panels.menuWidth) private var width

    @State private var scroll = ScrollPosition()
    @State private var phase = ScrollPhase.idle

    var body: some View {
        @Bindable var navigation = session.navigation
        let page = navigation.page
        VStack(spacing: spacing.section) {
            PanelHeader(dismiss: floating ? { dismiss?() } : nil, draggable: floating) {
                TabRow("Section", navigation.tabs, selection: .init($navigation.tab)) { PickerOption(String(localized: $0.id.label.title)) }
            }
            navigation.previous.map { backline(to: $0, from: page) }
            page == .bindings ? BindingsHeader() : nil
            session.store.imported.flatMap { $0.global.additionalMenuItems && page != .settings ? $0 : nil }.map { MappingProfileMenu(profiles: $0) }
            ScrollView {
                VStack(spacing: spacing.section) {
                    session.issueRow
                    content(page)
                }
            }.scrollPosition($scroll).onScrollPhaseChange { _, current in phase = current }.scrollBounceBehavior(.basedOnSize).fittedScrollHeight().id(page).onChange(of: page) {
                (phase, scroll) = (.idle, ScrollPosition())
            }
            page == .settings
                ? nil
                : Button(Navigation.Page.settings.label.title, systemImage: Navigation.Page.settings.label.symbol) { navigation.show(.settings) }.buttonStyle(.bordered).buttonBorderShape(.capsule)
                    .controlSize(.small).keyboardShortcut(",")
        }.sessionPanel(session, width: width, padding: spacing.contentPadding)
    }

    private func backline(to parent: Navigation.Page, from page: Navigation.Page) -> some View {
        PanelHeader(back: { session.navigation.active.routes.step(.back) }) {
            title(of: page, editing: true)
        } previous: {
            title(of: parent)
        } actions: {
            page == .indicators ? Button("Preview") { session.indicators.preview() } : nil
        }.padding(.horizontal, spacing.sm)
    }

    @ViewBuilder private func title(of page: Navigation.Page, editing: Bool = false) -> some View {
        switch page {
        case .application(let id): ApplicationLabel(bundleID: id)
        case .profile(let id) where editing: ProfileTitle(id: id)
        case .profile(let id): session.store.profiles[id].map { Text(verbatim: $0.name) } ?? Text(page.label.title)
        default: Text(page.label.title)
        }
    }

    @ViewBuilder private func content(_ page: Navigation.Page) -> some View {
        @Bindable var store = session.store
        switch page {
        case .devices: DevicesView()
        case .indicators: VisualIndicatorsView()
        case .profiles: ProfilesView()
        case .profile(let id): ProfileView(id: id)
        case .windows: WindowOptions(store: store)
        case .audio: AudioRoutes(settings: $store.audio)
        case .applications: ApplicationsView()
        case .application(let bundleID): ApplicationOverrides(bundleID: bundleID)
        case .input: InputOptions()
        case .keyboards: KeyboardsView()
        case .pointer: PointerView()
        case .bindings: BindingsView(scroll: $scroll, phase: phase)
        case .timing: TimingView()
        case .macros: MacrosView()
        case .actions: ActionsView()
        case .presets: Presets()
        case .settings: SettingsView()
        }
    }
}

// --- [PRESENTATION] --------------------------------------------------------------------

extension Session { var issueRow: some View { issue.map { message in NoticeBanner(Notice("\(message)", severity: .warning)) { self.issue = nil }.textSelection(.enabled) } } }

extension View {
    func sessionPanel(_ session: Session, width: CGFloat, padding: CGFloat) -> some View {
        let language = session.store.imported?.global.language
        self.padding(padding).frame(width: width).panelStyle().environment(session).onActionFailure(perform: session.report).transformEnvironment(\.locale) { locale in
            locale = language.map { Locale(identifier: $0) } ?? locale
        }
    }
}
