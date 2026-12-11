internal import AppKit
internal import Appearance
internal import CasePathsCore
internal import DeveloperToolsSupport
internal import Errors
internal import Foundation
internal import Interaction
internal import Interface
internal import OrderedCollections
internal import Overlays
internal import Processes
internal import SwiftUI
internal import Windowing

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Provider {
    var symbol: ImageResource {
        switch self {
            case .claude: .claude
            case .openAI: .openAI
            case .antigravity: .antigravity
        }
    }
}

// --- [VIEWS] ---------------------------------------------------------------------------

private struct AddAccountMenu: View {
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
    let store: @MainActor () -> AccountStore?

    var body: some View {
        if let store = store() {
            AddAccountMenu(store: store)
            Divider()
        }
        Button("Quit Relay") { NSApplication.shared.terminate(nil) }
            .keyboardShortcut("q", modifiers: .command)
    }
}

private struct AccountMenuItems: View {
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
        Button("Remove Account", role: .destructive, action: remove)
            .disabled(!store.canRemove(model))
        Divider()
        RelayMenuItems(store: { store })
    }
}

struct MenuBarExtraContent: View {
    @Environment(\.theme) private var theme
    @Environment(OverlayController.self) private var overlays: OverlayController?

    let store: @MainActor () -> Result<AccountStore, DomainError<ProcessReason>>?

    var body: some View {
        let current = store()
        let activeStore = current?[case: \.success]
        let hasStatus = activeStore.map { active in active.authentication != nil || active.antigravityNotice != nil } == true
        ActivityTimelineView(.everyMinute) { context in
            ScrollHost(
                style: ScrollViewportStyle(
                    scrollerChrome: .overlayNoSlot,
                    elasticity: .clamped,
                    sizing: .fitted(maxHeight: 960),
                    edgeFadeStyle: .soft,
                    floatingAccessories: hasStatus ? .bottomFooter : [],
                )
            ) {
                accounts(current, at: context.date)
                    .environment(overlays)
                    .theme(theme)
                    .padding(.horizontal, theme.spacing.lg)
                    .frame(maxWidth: .infinity, alignment: .leading)
            } footer: {
                if hasStatus, let activeStore {
                    StatusRow(store: activeStore)
                        .theme(theme)
                        .padding(.horizontal, theme.spacing.lg)
                        .padding(.top, theme.spacing.item)
                }
            }
        }
        .padding(.vertical, theme.spacing.lg)
        .frame(width: 384)
        .contentShape(.interaction, .rect)
        .contextMenu { RelayMenuItems(store: { activeStore }) }
    }

    @ContentBuilder
    private func accounts(_ store: Result<AccountStore, DomainError<ProcessReason>>?, at now: Date) -> some View {
        switch store {
            case .success(let store):
                switch store.storageState {
                    case .available:
                        if store.accounts.isEmpty {
                            AddAccountMenu(store: store)
                                .fixedSize()
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, theme.spacing.item)
                        } else {
                            AccountCards(accounts: store.accounts, store: store, now: now)
                        }
                    case .loading:
                        loading
                    case .unavailable(let error):
                        ContentUnavailableView("Accounts Could Not Be Loaded", systemImage: "exclamationmark.triangle", description: Text(error.localizedDescription))
                }
            case .none:
                loading
            case .failure(let error):
                ContentUnavailableView("Relay Could Not Start", systemImage: "exclamationmark.triangle", description: Text(error.localizedDescription))
        }
    }

    private var loading: some View {
        ProgressView().controlSize(.small)
            .frame(maxWidth: .infinity)
            .padding(.vertical, theme.spacing.item)
    }
}

private struct StatusRow: View {
    @Environment(\.theme) private var theme

    let store: AccountStore

    var body: some View {
        Group {
            if let pending = store.authentication {
                HStack(spacing: theme.spacing.item) {
                    switch pending.phase {
                        case .pending, .cancelling: ProgressView().controlSize(.small)
                        case .refused: Image(systemName: "exclamationmark.circle").accessibilityHidden(true)
                    }
                    Text(description(of: pending))
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: theme.spacing.item)
                    let help: LocalizedStringKey =
                        switch pending.phase {
                            case .refused: "Dismiss"
                            case .pending, .cancelling: "Cancel sign-in"
                        }
                    Button {
                        switch pending.phase {
                            case .refused: store.dismissAuthentication()
                            case .pending, .cancelling: store.cancelAuthentication()
                        }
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
        .font(theme.typography.callout)
        .foregroundStyle(theme.colors.secondary)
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

struct AccountCards: View {
    @Environment(\.theme) private var theme
    @Environment(OverlayController.self) private var overlays: OverlayController?
    @State private var removalTask: Task<Void, Never>?

    let accounts: [AccountModel]
    let store: AccountStore
    let now: Date

    var body: some View {
        VStack(spacing: theme.spacing.xl) {
            ForEach(accounts, id: \.account.id) { model in
                AccountCard(model: model, store: store, now: now, remove: { confirmRemoval(of: model) })
            }
            .reorderable()
        }
        .reorderContainer(for: AccountModel.self, itemID: \.account.id, isEnabled: accounts.count > 1) { difference in
            guard let move = difference.move(in: accounts.map(\.account.id)) else { return }
            store.moveAccounts(from: move.from, to: move.to)
        }
        .onDisappear { removalTask?.cancel() }
    }

    private func confirmRemoval(of model: AccountModel) {
        guard removalTask == nil, store.canRemove(model), let overlays else { return }
        let email = model.account.identity.email
        let tool = model.account.provider.tool
        let wasActive = model.isActive
        let message: LocalizedStringResource =
            switch (model.account.provider, wasActive) {
                case (.antigravity, _): "Relay stops tracking \(email)."
                case (.claude, true), (.openAI, true): "Relay deletes the credential for \(email) and signs \(tool) out."
                case (.claude, false), (.openAI, false): "Relay deletes the credential for \(email)."
            }
        let configuration = OverlayConfirmConfiguration(
            "Remove Account",
            message: message,
            confirmLabel: "Remove Account",
            cancelLabel: "Cancel",
            isDestructive: true,
        )
        removalTask = Task(name: "Confirm Account Removal") {
            defer { removalTask = nil }
            guard
                case .success(true) = await Result(catching: { () async throws(CancellationError) in
                    try await overlays.confirm(configuration)
                }), !Task.isCancelled, store.accounts.contains(where: { $0 === model }), store.canRemove(model),
                model.account.identity.email == email,
                model.account.provider == .antigravity || model.isActive == wasActive
            else { return }
            store.remove(model.account.id)
        }
    }
}

struct AccountCard: View {
    @Environment(\.controlSize) private var controlSize
    @Environment(\.theme) private var theme

    let model: AccountModel
    let store: AccountStore
    let now: Date
    let remove: () -> Void

    private var glyphExtent: CGFloat {
        switch controlSize {
            case .mini: 20
            case .small: 24
            case .regular: 28
            case .large: 32
            case .extraLarge: 36
            @unknown default: 28
        }
    }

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
                    (reading.isBlocked(at: now) ? ["Blocked", reading.blockingReset(at: now)?.resetText(at: now)] : [])
                        + [model.usage.is(\.stale) ? "Updated \(reading.observedAt.formatted(.relative(presentation: .named)))" : nil]
            }
        let text = parts.compactMap(\.self)
        return text.isEmpty ? nil : text.joined(separator: readingSeparator)
    }

    var body: some View {
        let role = MeterProgressViewStyle.headerRole(for: controlSize)
        VStack(alignment: .leading, spacing: theme.spacing.item) {
            HStack(alignment: .firstTextBaseline) {
                Text("\(model.account.identity.email) \(Text(model.account.provider.name).foregroundStyle(theme.colors.secondary))")
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: theme.spacing.md)
                if let expiry = model.usage.usage?.signInExpiresAt, expiry > now {
                    let tooltip = "Sign-in expires \(expiry.formatted(.detail))"
                    Text(expiry, format: .monthDay)
                        .font(theme.typography.caption)
                        .monospacedDigit()
                        .foregroundStyle(theme.colors.secondary)
                        .help(tooltip)
                        .accessibilityLabel(tooltip)
                }
            }
            HStack(alignment: .firstTextMidline, spacing: theme.spacing.md) {
                providerGlyph
                VStack(alignment: .leading, spacing: theme.spacing.item) {
                    gauges
                    if let note {
                        Text(note)
                            .font(theme.typography.font(for: role))
                            .foregroundStyle(theme.colors.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .firstTextMidlineGuide(role: role)
            }
        }
        .contentShape(.interaction, .rect)
        .contextMenu { AccountMenuItems(store: store, model: model, remove: remove) }
    }

    private var providerGlyph: some View {
        let requiresSignIn = model.signIn != nil || expiredSignIn != nil
        return Group {
            switch (requiresSignIn, model.isActive) {
                case (true, _):
                    Button {
                        store.signIn(model.account.id)
                    } label: {
                        Image(systemName: "person.crop.circle").imageScale(.large)
                    }
                    .disabled(!store.canSignIn(model))
                    .accessibilityLabel("Sign in")
                    .help("Sign in")
                case (false, true):
                    Image(model.account.provider.symbol)
                        .accessibilityLabel(model.account.provider.name)
                        .accessibilityValue("Active account")
                        .help("Active account")
                case (false, false):
                    let help: LocalizedStringKey = "Switch account"
                    Button {
                        store.activate(model.account.id)
                    } label: {
                        Image(model.account.provider.symbol)
                    }
                    .disabled(!store.canActivate(model))
                    .accessibilityLabel(Text(help))
                    .help(Text(help))
            }
        }
        .buttonStyle(.accessoryBar)
        .foregroundStyle(theme.colors[model.isActive ? .accent : .secondary])
        .frame(width: glyphExtent, height: glyphExtent, alignment: .center)
        .overlay(alignment: .center) {
            if let kind = model.running?.kind, [.activate, .signIn].contains(kind) { ProgressView().controlSize(.mini) }
        }
    }

    @ContentBuilder
    private var gauges: some View {
        if let usage = model.usage.usage, !usage.windows.isEmpty {
            let isCurrent = model.usage.is(\.current)
            VStack(alignment: .leading, spacing: theme.spacing.item) {
                ForEach(usage.windows.values, id: \.kind) { window in
                    let hasReset = window.hasReset(at: now)
                    let activeReading = isCurrent && !hasReset
                    ProgressView(value: hasReset ? 0 : window.fraction) {
                        Text(window.kind.name)
                            .lineLimit(1)
                            .foregroundStyle(theme.colors[activeReading ? .primary : .secondary])
                    } currentValueLabel: {
                        Text(window.reading(at: now))
                            .lineLimit(1)
                            .foregroundStyle(theme.colors[activeReading ? .secondary : .muted])
                            .layoutPriority(1)
                    }
                    .progressViewStyle(.meter)
                    .saturation(activeReading ? 1 : 0)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .help(window.resetsAt.map { reset in reset.formatted(.detail) } ?? "No reset")
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}
