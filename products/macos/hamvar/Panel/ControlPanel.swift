private import Color
internal import Foundation
private import IdentifiedCollections
private import Interface
internal import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

struct ControlPanel: View {
    static let width: CGFloat = 420
    let session: Session
    let floating: Bool
    @Environment(\.dismissPanel) private var dismiss
    @Environment(\.theme.spacing) private var spacing

    @State private var phase = ScrollPhase.idle

    var body: some View {
        @Bindable var navigation = session.navigation
        let page = navigation.page
        VStack(spacing: spacing.section) {
            HStack {
                TabRow("Section", navigation.tabs, selection: $navigation.tab) { PickerOption(String(localized: $0.id.title)) }
                if floating { Button("Close", systemImage: "xmark.circle.fill") { dismiss?() }.labelStyle(.iconOnly).keyboardShortcut("w") }
            }.contentShape(.rect).gesture(WindowDragGesture(), isEnabled: floating)
            navigation.previous.map { backline(to: $0, from: page) }
            ScrollViewReader { scroll in
                ScrollView {
                    VStack(spacing: spacing.section) {
                        session.issueRow
                        content(page, scroll: scroll)
                    }
                }.onScrollPhaseChange { _, current in phase = current }.scrollBounceBehavior(.basedOnSize).fittedScrollHeight()
            }.id(page).onChange(of: page) { phase = .idle }
            if page != .settings {
                let settings = Navigation.Page.settings
                Button {
                    navigation.show(settings)
                } label: {
                    Label(settings.title, systemImage: settings.symbol)
                }.buttonStyle(.bordered).buttonBorderShape(.capsule).controlSize(.small).keyboardShortcut(",")
            }
        }.sessionPanel(session, width: Self.width, padding: spacing.contentPadding)
    }

    private func backline(to parent: Navigation.Page, from page: Navigation.Page) -> some View {
        HStack(spacing: spacing.md) {
            Button(action: session.navigation.back) {
                Label {
                    switch parent {
                    case .profile(let id): Text(session.store.preferences.profiles.named[id: id]?.name ?? String(localized: parent.title))
                    case .application(let bundleID): ApplicationLabel(bundleID: bundleID)
                    default: Text(parent.title)
                    }
                } icon: {
                    Image(systemName: "chevron.backward")
                }
            }.foregroundStyle(.theme(.secondary)).lineLimit(1)
            Spacer()
            switch page {
            case .profile(let id): ProfileTitle(id: id)
            case .application(let bundleID): ApplicationLabel(bundleID: bundleID)
            default: Text(page.title).fontWeight(.semibold).accessibilityHeading(.h1)
            }
            Spacer()
            if page == .indicators { Button("Preview") { session.indicators.preview() } }
        }.buttonStyle(.plain).padding(.horizontal, spacing.sm)
    }

    @ViewBuilder private func content(_ page: Navigation.Page, scroll: ScrollViewProxy) -> some View {
        switch page {
        case .devices, .profiles, .profile, .applications, .application, .windows, .audio, .input, .indicators, .keyboards: DevicesView(page: page)
        case .pointer: PointerView()
        case .bindings: BindingsView(scroll: scroll, phase: phase)
        case .timing: TimingView()
        case .macros, .actions, .presets: MacrosView(page: page)
        case .settings: SettingsView()
        }
    }
}

// --- [PRESENTATION] --------------------------------------------------------------------

extension Session {
    var issueRow: some View {
        issue.map { message in
            HStack {
                Label {
                    Text(verbatim: message).textSelection(.enabled)
                } icon: {
                    Glyph(.system("exclamationmark.triangle")).foregroundStyle(.theme(.info))
                }
                Spacer()
                Button("Dismiss", systemImage: "xmark.circle.fill") { self.issue = nil }.labelStyle(.iconOnly)
            }.panelRow(.detail)
        }
    }
}

extension View {
    func sessionPanel(_ session: Session, width: CGFloat, padding: CGFloat) -> some View {
        self.padding(padding).frame(width: width).frame(maxHeight: 880).panelStyle().environment(session).onActionFailure(perform: session.report)
    }
}
