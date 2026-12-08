import AppKit
import CasePathsCore
import Interface
import Processes
import SwiftUI

// --- [VIEWS] ---------------------------------------------------------------------------

struct AccountRemovalAlert: ViewModifier {
    static let title: LocalizedStringKey = "Remove Account"

    let store: AccountStore
    @Binding var model: AccountModel?

    static func canRemove(_ model: AccountModel?, store: AccountStore) -> Bool {
        guard let model, !model.isBusy else { return false }
        return model.account.provider != .antigravity || !store.isManagingAntigravity
    }

    func body(content: Content) -> some View {
        content.alert(Self.title, item: $model) { model in
            Button("Cancel", role: .cancel) {}
                .keyboardShortcut(.defaultAction)
            Button(Self.title, role: .destructive) { store.remove(model.account.id) }
        } message: { model in
            let email = model.account.identity.email
            let tool = model.account.provider.tool
            if model.account.provider == .antigravity {
                Text("Relay stops tracking \(email).")
            } else if model.isActive {
                Text("Relay deletes the credential for \(email) and signs \(tool) out.")
            } else {
                Text("Relay deletes the credential for \(email).")
            }
        }
    }
}

struct AddAccountMenu: View {
    let store: AccountStore

    var body: some View {
        Menu("Add Account") {
            ForEach(Provider.allCases, id: \.self) { provider in
                Button {
                    store.addAccount(provider)
                } label: {
                    Label(provider.name, image: provider.symbol)
                }
            }
        }
        .disabled(!store.canAddAccount)
    }
}

struct RelayMenuItems: View {
    let store: AccountStore?

    var body: some View {
        if let store {
            AddAccountMenu(store: store)
            Divider()
        }
        Button("Quit Relay") { NSApplication.shared.terminate(nil) }
            .keyboardShortcut("q", modifiers: .command)
    }
}

struct AccountMenuItems: View {
    let store: AccountStore
    let model: AccountModel
    let remove: () -> Void

    var body: some View {
        if let index = store.accounts.firstIndex(where: { stored in stored === model }) {
            Button("Move Up") { store.moveAccount(model, toward: .top) }
                .disabled(index == store.accounts.startIndex)
            Button("Move Down") { store.moveAccount(model, toward: .bottom) }
                .disabled(index == store.accounts.endIndex - 1)
        }
        Divider()
        Button(AccountRemovalAlert.title, role: .destructive, action: remove)
            .disabled(!AccountRemovalAlert.canRemove(model, store: store))
        Divider()
        RelayMenuItems(store: store)
    }
}

struct MenuBarExtraContent: View {
    let store: Result<AccountStore, ProcessFailure>?

    @State private var accountToRemove: AccountModel?

    var body: some View {
        PanelContent(maximumHeight: 960, spacing: 8) {
            TimelineView(.everyMinute) { context in accounts(at: context.date) }
        } footer: {
            if let store = store?[case: \.success] { StatusRow(store: store) }
        }
        .fixedSize(horizontal: false, vertical: true)
        .contentMargins(.horizontal, 16, for: .scrollContent)
        .padding(.vertical, 16)
        .frame(width: 384)
        .contentShape(.interaction, .rect)
        .contextMenu { RelayMenuItems(store: store?[case: \.success]) }
        .background { MenuBarExtraToolTips() }
    }

    private func accounts(at now: Date) -> some View {
        Group {
            switch store {
                case .success(let store) where store.storageState != .loading:
                    VStack {
                        if store.accounts.isEmpty {
                            AddAccountMenu(store: store)
                                .fixedSize()
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 8)
                        } else {
                            AccountCards(store: store, now: now, accountToRemove: $accountToRemove)
                        }
                    }
                    .onAppear { store.setMenuBarExtraVisible(true) }
                    .onDisappear { store.setMenuBarExtraVisible(false) }
                    .modifier(AccountRemovalAlert(store: store, model: $accountToRemove))
                case .success, .none:
                    ProgressView().controlSize(.small)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 8)
                case .failure(let error): ContentUnavailableView("Relay Could Not Start", systemImage: "exclamationmark.triangle", description: Text(error.localizedDescription))
            }
        }
    }
}

private struct StatusRow: View {
    let store: AccountStore

    var body: some View {
        Group {
            if let pending = store.authentication {
                HStack(spacing: 8) {
                    switch pending.phase {
                        case .pending, .cancelling: ProgressView().controlSize(.small)
                        case .refused: Image(systemName: "exclamationmark.circle").accessibilityHidden(true)
                    }
                    Text(description(of: pending))
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 8)
                    let refused = pending.phase.is(\.refused)
                    let help: LocalizedStringKey = refused ? "Dismiss" : "Cancel sign-in"
                    Button {
                        if refused { store.dismissAuthentication() } else { store.cancelAuthentication() }
                    } label: {
                        Image(systemName: "xmark")
                    }
                    .buttonStyle(.accessoryBar)
                    .disabled(pending.phase.is(\.cancelling))
                    .accessibilityLabel(Text(help))
                    .help(Text(help))
                }
            } else if let notice = store.antigravityNotice {
                Label(notice, systemImage: "exclamationmark.circle")
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .font(.callout)
        .foregroundStyle(.secondary)
    }

    private func description(of pending: AuthenticationPresentation) -> String {
        switch pending.phase {
            case .pending:
                store.accounts.first { model in model.account.id == pending.id }
                    .map { model in "Sign in as \(model.account.identity.email) in browser" } ?? "Sign in to \(pending.provider.name) in browser"
            case .cancelling: "Canceling sign-in"
            case .refused(.differentAccount(let email, .none)): "Signed-in account is not \(email)"
            case .refused(.differentAccount(let email, let actual?)): "Signed in as \(actual), not \(email)"
            case .refused(.alreadyConnected(let email)): "\(email) is already connected"
            case .refused(.failure(let error)): error.localizedDescription
        }
    }
}

private struct AccountCards: View {
    let store: AccountStore
    let now: Date
    @Binding var accountToRemove: AccountModel?

    var body: some View {
        VStack(spacing: 24) {
            ForEach(store.accounts, id: \.account.id) { model in
                AccountCard(model: model, store: store, now: now, remove: { accountToRemove = model })
            }
            .reorderable()
        }
        .reorderContainer(for: AccountModel.self, itemID: \.account.id, isEnabled: store.accounts.count > 1) { difference in
            guard let move = difference.move(in: store.accounts.map(\.account.id)) else { return }
            store.moveAccounts(from: move.from, to: move.to)
        }
    }
}

private struct AccountCard: View {
    let model: AccountModel
    let store: AccountStore
    let now: Date
    let remove: () -> Void

    private var expiredSignIn: Date? {
        model.usage.usage?.signInExpiresAt.flatMap { expiry in expiry <= now ? expiry : nil }
    }

    private var note: String? {
        let parts: [String?] =
            switch (model.signIn, model.usage.usage, expiredSignIn) {
                case (_, _, .some(let expiry)), (.expired(let expiry), _, .none): ["Sign-in expired \(expiry.formatted(.monthDay))"]
                case (.missing, _, .none): ["Signed out"]
                case (.ended, _, .none): ["Signed out by \(model.account.provider.tool)"]
                case (.otherAccount, _, .none): ["Signed in to another account"]
                case (.none, .none, .none): []
                case (.none, .some(let reading), .none):
                    (reading.isBlocked(at: now) ? ["Blocked", reading.weekly?.resetText(at: now)] : [])
                        + [model.usage.is(\.stale) ? "Updated \(reading.observedAt.formatted(.relative(presentation: .named)))" : nil]
            }
        let text = parts.compactMap(\.self)
        return text.isEmpty ? nil : text.joined(separator: readingSeparator)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline) {
                Text("\(model.account.identity.email) \(Text(model.account.provider.name).foregroundStyle(.secondary))")
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 12)
                if let expiry = model.usage.usage?.signInExpiresAt, expiry > now {
                    let tooltip = "Sign-in expires \(expiry.formatted(.detail))"
                    Text(expiry, format: .monthDay)
                        .font(.caption)
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                        .help(tooltip)
                        .accessibilityLabel(tooltip)
                }
            }
            HStack(alignment: .glyphRow, spacing: 12) {
                providerGlyph
                VStack(alignment: .leading, spacing: 8) {
                    gauges
                    if let note {
                        Text(note)
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
        }
        .contentShape(.interaction, .rect)
        .contextMenu { AccountMenuItems(store: store, model: model, remove: remove) }
    }

    private var providerGlyph: some View {
        let requiresSignIn = model.signIn != nil || expiredSignIn != nil
        return Group {
            if requiresSignIn {
                Button(action: signIn) { Image(systemName: "person.crop.circle").imageScale(.large) }
                    .disabled(!store.canSignIn(model))
                    .accessibilityLabel("Sign in")
                    .help("Sign in")
            } else if model.isActive {
                Image(model.account.provider.symbol)
                    .accessibilityLabel(model.account.provider.name)
                    .accessibilityValue("Active account")
                    .help("Active account")
            } else {
                let help: LocalizedStringKey = "Switch account"
                Button(action: activate) { Image(model.account.provider.symbol) }
                    .disabled(!store.canActivate(model))
                    .accessibilityLabel(Text(help))
                    .help(Text(help))
            }
        }
        .buttonStyle(.accessoryBar)
        .foregroundStyle(model.isActive ? AnyShapeStyle(Color.accentColor) : AnyShapeStyle(.secondary))
        .frame(width: 40)
        .overlay(alignment: .center) {
            if let kind = model.running?.kind, [.activate, .signIn].contains(kind) { ProgressView().controlSize(.mini) }
        }
    }

    private func activate() {
        store.activate(model.account.id)
    }

    private func signIn() {
        store.signIn(model.account.id)
    }

    @ViewBuilder
    private var gauges: some View {
        if let usage = model.usage.usage {
            let isCurrent = model.usage.is(\.current)
            ForEach(usage.windows.enumerated(), id: \.offset) { offset, window in
                UsageGauge(window: window, isCurrent: isCurrent, now: now, leadsGlyphRow: offset == 0)
            }
        }
    }
}

private struct MenuBarExtraToolTips: NSViewRepresentable {
    final class View: NSView {
        override func viewWillMove(toWindow newWindow: NSWindow?) {
            super.viewWillMove(toWindow: newWindow)
            newWindow?.allowsToolTipsWhenApplicationIsInactive = true
        }
    }

    func makeNSView(context _: Context) -> View { View() }

    func updateNSView(_: View, context _: Context) {}
}
