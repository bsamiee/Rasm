internal import AppKit
internal import Interface
internal import CasePathsCore
internal import DeveloperToolsSupport
internal import Encoding
internal import Foundation
internal import IdentifiedCollections
internal import OrderedCollections
internal import Processes
internal import SwiftUI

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
        }.disabled(!store.canAddAccount)
    }
}

struct RelayMenuItems: View {
    let store: @MainActor () -> AccountStore?

    var body: some View {
        switch store() {
        case let store?:
            AddAccountMenu(store: store)
            Divider()
        case nil: EmptyView()
        }
        Button("Quit Relay") { NSApplication.shared.terminate(nil) }.keyboardShortcut("q", modifiers: .command)
    }
}

private struct AccountMenuItems: View {
    let store: AccountStore
    let model: AccountModel
    let remove: () -> Void

    var body: some View {
        switch store.accounts.index(id: model.id) {
        case let index?:
            Button("Move Up") { store.moveAccount(model, toward: .top) }.disabled(index == store.accounts.startIndex)
            Button("Move Down") { store.moveAccount(model, toward: .bottom) }.disabled(index == store.accounts.endIndex - 1)
        case nil: EmptyView()
        }
        Divider()
        Button("Remove Account", role: .destructive, action: remove).disabled(!store.canRemove(model))
        Divider()
        RelayMenuItems(store: { store })
    }
}

struct MenuBarExtraContent: View {
    @Environment(\.theme) private var theme
    @Environment(\.panelAvailableSize) private var available
    @ScaledMetric(relativeTo: .body) var preferredWidth: CGFloat = 384

    let store: @MainActor () -> Result<AccountStore, DomainError<ProcessReason>>?

    var body: some View {
        let current = store()
        let activeStore = current?[case: \.success]
        let hasStatus = activeStore.map { active in active.authentication != nil || active.antigravityNotice != nil } == true
        let limit = available.map { max(0, $0.height - 2 * theme.spacing.lg) }
        ActivityTimelineView(.everyMinute) { context in
            ScrollHost(
                style: ScrollViewportStyle(
                    scrollerChrome: .overlayNoSlot, elasticity: .clamped, sizing: .fitted(maxHeight: limit), edgeFadeStyle: .soft, floatingAccessories: hasStatus ? .bottomFooter : [])
            ) {
                accounts(current, at: context.date).padding(.horizontal, theme.spacing.lg).frame(maxWidth: .infinity, alignment: .leading)
            } footer: {
                switch activeStore {
                case let store? where hasStatus: StatusRow(store: store).padding(.horizontal, theme.spacing.lg).padding(.top, theme.spacing.item)
                default: EmptyView()
                }
            }
        }.padding(.vertical, theme.spacing.lg).frame(width: min(preferredWidth, available?.width ?? preferredWidth)).contentShape(.interaction, .rect).contextMenu { RelayMenuItems(store: { activeStore }) }
    }

    @ContentBuilder private func accounts(_ store: Result<AccountStore, DomainError<ProcessReason>>?, at now: Date) -> some View {
        switch store {
        case .success(let store):
            switch store.storageState {
            case .available where store.accounts.isEmpty: AddAccountMenu(store: store).fixedSize().frame(maxWidth: .infinity).padding(.vertical, theme.spacing.item)
            case .available: AccountCards(accounts: store.accounts, store: store, now: now)
            case .loading: loading
            case .unavailable(let error): ContentUnavailableView("Accounts Could Not Be Loaded", systemImage: "exclamationmark.triangle", description: Text(error.localizedDescription))
            }
        case .none: loading
        case .failure(let error): ContentUnavailableView("Relay Could Not Start", systemImage: "exclamationmark.triangle", description: Text(error.localizedDescription))
        }
    }

    private var loading: some View { ProgressView().controlSize(.small).frame(maxWidth: .infinity).padding(.vertical, theme.spacing.item) }
}

private struct StatusRow: View {
    @Environment(\.theme) private var theme

    let store: AccountStore

    var body: some View {
        Group {
            switch (store.authentication, store.antigravityNotice) {
            case (let pending?, _):
                HStack(spacing: theme.spacing.item) {
                    switch pending.phase {
                    case .pending, .cancelling: ProgressView().controlSize(.small)
                    case .refused: Image(systemName: "exclamationmark.circle").accessibilityHidden(true)
                    }
                    Text(description(of: pending)).fixedSize(horizontal: false, vertical: true)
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
                    }.buttonStyle(.accessoryBar).disabled(pending.phase.is(\.cancelling)).accessibilityLabel(Text(help)).help(Text(help))
                }
            case (nil, let notice?): Label(notice, systemImage: "exclamationmark.circle").fixedSize(horizontal: false, vertical: true).frame(maxWidth: .infinity, alignment: .leading)
            case (nil, nil): EmptyView()
            }
        }.font(theme.typography.callout).foregroundStyle(theme.colors.secondary)
    }

    private func description(of pending: AuthenticationPresentation) -> String {
        switch pending.phase {
        case .pending:
            store.accounts[id: pending.id].map { model in "Sign in as \(model.identity.email) in browser" }
                ?? "Sign in to \(pending.provider.name) in browser"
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

    let accounts: IdentifiedArrayOf<AccountModel>
    let store: AccountStore
    let now: Date

    var body: some View {
        VStack(spacing: theme.spacing.xl) { ForEach(accounts) { model in AccountCard(model: model, store: store, now: now, remove: { confirmRemoval(of: model) }) }.reorderable() }
            .reorderContainer(for: AccountModel.self, isEnabled: accounts.count > 1, move: store.moveAccounts)
            .onDisappear { removalTask?.cancel() }
    }

    private func confirmRemoval(of model: AccountModel) {
        let email = model.identity.email
        let tool = model.provider.tool
        let wasActive = model.isActive
        let message: LocalizedStringResource =
            switch (model.provider, wasActive) {
            case (.antigravity, _): "Relay stops tracking \(email)."
            case (.claude, true), (.openAI, true): "Relay deletes the credential for \(email) and signs \(tool) out."
            case (.claude, false), (.openAI, false): "Relay deletes the credential for \(email)."
            }
        let configuration = OverlayConfirmConfiguration("Remove Account", message: message, confirmLabel: "Remove Account", cancelLabel: "Cancel", isDestructive: true)
        switch (removalTask, overlays) {
        case (nil, let controller?) where store.canRemove(model):
            removalTask = Task(name: "Confirm Account Removal") {
                defer { removalTask = nil }
                switch await Result(catching: { () async throws(CancellationError) in try await controller.confirm(configuration) }) {
                case .success(true) where !Task.isCancelled && store.accounts[id: model.id] === model && store.canRemove(model) && model.identity.email == email
                    && (model.provider == .antigravity || model.isActive == wasActive):
                    store.remove(model.id)
                default: break
                }
            }
        default: break
        }
    }
}

struct AccountCard: View {
    @FocusState private var glyphFocused: Bool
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

    private var expiredSignIn: Date? { model.usage.usage?.signInExpiresAt.flatMap { expiry in expiry <= now ? expiry : nil } }

    private var note: String? {
        let parts: [String?] =
            switch (model.signIn, model.usage.usage, expiredSignIn) {
            case (_, _, .some(let expiry)), (.expired(let expiry), _, .none): ["Sign-in expired \(expiry.formatted(.monthDay))"]
            case (.missing, _, .none): ["Signed out"]
            case (.ended, _, .none): ["Signed out by \(model.provider.tool)"]
            case (.otherAccount, _, .none): ["Signed in to another account"]
            case (.none, _, .none) where model.failure?.operation == .activate: [model.failure?.cause.localizedDescription]
            case (.none, .none, .none): [model.running?.kind == .refresh ? "Checking usage…" : model.failure?.cause.localizedDescription ?? "Usage unavailable"]
            case (.none, .some(let reading), .none) where reading.windows.isEmpty: [reading.isBlocked(at: now) ? "Blocked" : "Usage unavailable"]
            case (.none, .some(let reading), .none):
                (reading.isBlocked(at: now) ? ["Blocked", reading.blockingReset(at: now)?.resetText(at: now)] : []) + [
                    model.usage.is(\.stale) ? "Updated \(reading.observedAt.formatted(.relative(presentation: .named)))" : nil
                ]
            }
        let text = parts.compactMap(\.self)
        return text.isEmpty ? nil : text.joined(separator: readingSeparator)
    }

    var body: some View {
        let role = MeterStyle.labelRole(for: controlSize)
        VStack(alignment: .leading, spacing: theme.spacing.item) {
            HStack(alignment: .firstTextBaseline) {
                Text("\(model.identity.email) \(Text(model.provider.name).foregroundStyle(theme.colors.secondary))").fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: theme.spacing.md)
                switch model.usage.usage?.signInExpiresAt {
                case let expiry? where expiry > now:
                    let tooltip = "Sign-in expires \(expiry.formatted(.detail))"
                    Text(expiry, format: .monthDay).font(theme.typography.caption).monospacedDigit().foregroundStyle(theme.colors.secondary).help(tooltip).accessibilityLabel(tooltip)
                default: EmptyView()
                }
            }
            HStack(alignment: .firstTextMidline, spacing: theme.spacing.md) {
                providerGlyph
                VStack(alignment: .leading, spacing: theme.spacing.item) {
                    gauges
                    note.map { Text($0).font(theme.typography.font(for: role)).foregroundStyle(theme.colors.secondary).fixedSize(horizontal: false, vertical: true) }
                }.frame(maxWidth: .infinity, alignment: .leading).firstTextMidlineGuide(role: role)
            }
        }.contentShape(.interaction, .rect).contextMenu { AccountMenuItems(store: store, model: model, remove: remove) }
    }

    @ContentBuilder private var providerGlyph: some View {
        let needsLogin = model.signIn != nil || expiredSignIn != nil
        ZStack {
            switch (needsLogin, model.isActive) {
            case (false, true):
                Image(model.provider.symbol).accessibilityLabel(model.provider.name).accessibilityValue("Active account").help("Active account")
            default:
                let title: LocalizedStringKey = needsLogin ? "Sign in" : "Switch account"
                Button {
                    needsLogin ? store.signIn(model.id) : store.activate(model.id)
                } label: {
                    switch needsLogin {
                    case true: Image(systemName: "person.crop.circle").imageScale(.large)
                    case false: Image(model.provider.symbol)
                    }
                }.buttonStyle(.plain).focused($glyphFocused).focusEffectDisabled()
                    .frame(width: glyphExtent, height: glyphExtent).contentShape(.interaction, Circle())
                    .focusVisibleRing(isFocused: glyphFocused, in: Circle()).interactiveControl(cursor: .link, in: Circle())
                    .disabled(needsLogin ? !store.canSignIn(model) : !store.canActivate(model))
                    .accessibilityLabel(Text(title)).accessibilityHint(Text(model.identity.email)).help(Text(title))
            }
            switch model.running?.kind {
            case .activate, .signIn: ProgressView().controlSize(.mini)
            case .refresh, .remove, nil: EmptyView()
            }
        }.foregroundStyle(theme.colors[model.isActive ? .accent : .secondary]).frame(width: glyphExtent, height: glyphExtent)
    }

    @ContentBuilder private var gauges: some View {
        switch model.usage.usage {
        case let usage? where !usage.windows.isEmpty:
            let isCurrent = model.usage.is(\.current)
            VStack(alignment: .leading, spacing: theme.spacing.item) {
                ForEach(usage.windows.values, id: \.kind) { window in
                    let hasReset = window.hasReset(at: now)
                    let activeReading = isCurrent && !hasReset
                    Gauge(value: hasReset ? 0 : window.fraction) {
                        Text(window.kind.name).lineLimit(1).foregroundStyle(theme.colors[activeReading ? .primary : .secondary])
                    } currentValueLabel: {
                        Text(window.reading(at: now)).lineLimit(1).foregroundStyle(theme.colors[activeReading ? .secondary : .muted]).layoutPriority(1)
                    }.gaugeStyle(.meter(tone: activeReading ? .accent : .muted)).frame(maxWidth: .infinity, alignment: .leading).help(
                        window.resetsAt.map { reset in reset.formatted(.detail) } ?? "No reset")
                }
            }.frame(maxWidth: .infinity, alignment: .leading)
        default: EmptyView()
        }
    }
}
