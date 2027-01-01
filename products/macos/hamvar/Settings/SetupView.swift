internal import Color
internal import Foundation
internal import Hosting
internal import IdentifiedCollections
internal import Interface
internal import Privacy
internal import PrivacyUI
internal import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

struct GrantRows: View {
    @Environment(Session.self) private var session
    let grants: [Access.Grant]

    var body: some View {
        let access = session.access
        ForEach(grants, id: \.self) { grant in
            let status = access.status(grant)
            let label = grant.label
            SettingRow(grant.title, symbol: label.symbol, attention: status != nil && status != .granted && needs(grant)) {
                PermissionControl(grant.title, status: status, isRequestable: access.canRequest(grant), run: access.runs[grant], settingsTitle: "Open Settings") { action in
                    try await access.perform(action, for: grant)
                } indicator: { reading, title in
                    switch reading {
                    case .granted: Glyph(.system(access.needsSetup ? "checkmark.circle.fill" : "checkmark"), label: title).foregroundStyle(.theme(access.needsSetup ? .success : .primary)).help(title)
                    case .restricted: Glyph(.system("lock.fill"), label: title).help(title)
                    case .unavailable: Glyph(.system("minus.circle"), label: title).help(title)
                    default: ProgressView().controlSize(.small)
                    }
                }
            }.help(Text(label.reason))
        }
    }

    private func needs(_ grant: Access.Grant) -> Bool {
        let indicators = session.store.preferences.indicators
        return switch grant {
        case .notifications: indicators.alert == .notification || indicators.charged || indicators.firmware
        case .network: session.devices.all.contains { $0.kind.isMobile }
        default: !session.access.needsSetup
        }
    }
}

struct GrantAdvisory: View {
    @Environment(Session.self) private var session

    var body: some View {
        let missing = session.access.missing
        missing.isEmpty ? nil : PanelSection { GrantRows(grants: missing) }
    }
}

struct SetupView: View {
    @Environment(Session.self) private var session
    @Environment(\.theme.spacing) private var spacing

    var body: some View {
        LazyVStack(spacing: spacing.section, pinnedViews: .sectionFooters) {
            Section {
                VStack(spacing: spacing.section) {
                    PanelSection("Needed") { GrantRows(grants: Access.required) }
                    otherApps
                    PanelSection("For some features") { GrantRows(grants: Access.optional) }
                    PanelSection { LoginRow() }
                }
            } footer: {
                Button("Done") {
                    do {
                        try session.access.complete()
                        session.navigation.dismiss()
                    } catch { session.report(error) }
                }.buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction).help("Missing grants wait in Settings").padding(.vertical, spacing.xs).frame(
                    maxWidth: .infinity, alignment: .trailing
                ).background(.regularMaterial)
            }
        }
    }

    @ContentBuilder private var otherApps: some View {
        let apps = session.access.otherApps
        let items = apps.items
        if !items.isEmpty {
            PanelSection("Other device apps") {
                ForEach(items, id: \.self) { app in
                    let name = app.identity.name
                    let running = apps.running(app)
                    SettingRow("\(name)", symbol: app.symbol, attention: running) {
                        if running {
                            AsyncActionButton("Quit") { await apps.quit(app, in: session) }.accessibilityLabel(Text("Quit \(name)"))
                        } else if apps.stopped(app) {
                            Glyph(.system("checkmark.circle.fill"), label: Text("Stopped")).foregroundStyle(.theme(.success)).help("Stopped")
                        } else {
                            Button("Login Items", action: LaunchdService.openSettings).accessibilityLabel(Text("Open Login Items for \(name)"))
                        }
                    }.help(app == .karabiner ? Text("Key bindings wait until this service releases the keyboard.") : Text("Quit this app and turn off its background item in Login Items."))
                }
            }
        }
    }
}

extension Access.Grant {
    fileprivate var label: (symbol: String, reason: LocalizedStringResource) {
        switch self {
        case .input: ("hand.raised", "Reads input from mice and keyboards")
        case .accessibility: ("accessibility", "Posts clicks and scrolls and moves windows")
        case .bluetooth: ("dot.radiowaves.left.and.right", "Reads batteries and connects devices")
        case .background: ("gearshape", "Runs keyboard mappings in the background. Allow the service in Login Items.")
        case .notifications: ("bell.badge", "Delivers battery alerts as notifications")
        case .network: ("network", "Reads battery levels from paired devices over Wi-Fi")
        }
    }
}
