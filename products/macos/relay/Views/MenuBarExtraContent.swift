internal import AppKit
internal import CasePathsCore
internal import DeveloperToolsSupport
internal import Foundation
internal import IdentifiedCollections
internal import Interface
internal import OrderedCollections
internal import Processes
internal import SwiftUI

// --- [MODELS] --------------------------------------------------------------------------

struct RelayPopoverMetrics: Equatable, Sendable {
    static let standard = Self()

    var preferredWidth: CGFloat

    init(preferredWidth: CGFloat = 384) { self.preferredWidth = preferredWidth.isFinite && preferredWidth > 0 ? preferredWidth : 384 }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension EnvironmentValues { @Entry var relayPopoverMetrics: RelayPopoverMetrics = .standard }

extension Provider {
    var symbol: ImageResource {
        switch self {
        case .claude: .claude
        case .openAI: .openAI
        case .antigravity: .antigravity
        case .colab: .colab
        }
    }
}

extension AccountError { var presentation: String { [cause.errorDescription, recoverySuggestion].compactMap(\.self).joined(separator: ". ") } }

// --- [VIEWS] ---------------------------------------------------------------------------

private struct AddAccountMenu: View {
    let store: AccountStore

    var body: some View {
        Menu("Add Account", systemImage: "person.badge.plus") {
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
        Button("Move Up") { store.moveAccount(model, toward: .top) }.disabled(store.neighbor(of: model, toward: .top) == nil)
        Button("Move Down") { store.moveAccount(model, toward: .bottom) }.disabled(store.neighbor(of: model, toward: .bottom) == nil)
        Divider()
        Button("Remove Account", role: .destructive, action: remove).disabled(!store.canRemove(model))
        Divider()
        RelayMenuItems(store: { store })
    }
}

struct MenuBarExtraContent: View {
    @Environment(\.theme) private var theme
    @Environment(\.panelAvailableSize) private var available
    @Environment(\.relayPopoverMetrics) private var popoverMetrics
    @ScaledMetric(relativeTo: .body) private var textScale: CGFloat = 1
    @AppStorage("provider") private var provider = Provider.claude
    @State private var scrollPosition = ScrollPosition(edge: .top)

    let store: @MainActor () -> Result<AccountStore, ProcessError>?
    var isPresented: @MainActor () -> Bool = { true }
    var signInObservedAt: @MainActor () -> Date = { .now }

    var body: some View {
        let current = store()
        let activeStore = current?[case: \.success]
        let limit = available.map { max(0, $0.height) }
        let preferredWidth = popoverMetrics.preferredWidth * textScale
        let observedAt = signInObservedAt()
        let presented = isPresented()
        ActivityTimelineView(.everyMinute) { context in
            let scroll = ScrollView(.vertical) {
                accounts(current, at: context.date, signInObservedAt: observedAt).padding(.horizontal, theme.spacing.lg).padding(.top, theme.spacing.lg).padding(.bottom, theme.spacing.xs).frame(
                    maxWidth: .infinity, alignment: .leading)
            }.scrollPosition($scrollPosition).scrollBounceBehavior(.basedOnSize).scrollEdgeEffectStyle(.soft, for: .all)

            Group {
                switch activeStore.map({ store in (store, store.storageState) }) {
                case (let store, .available)?:
                    scroll.safeAreaBar(edge: .top, spacing: 0) { ProviderTabs(provider: $provider).padding([.horizontal, .top], theme.spacing.sm) }.safeAreaBar(edge: .bottom, spacing: 0) {
                        StatusRow(provider: provider, store: store).padding(.horizontal, theme.spacing.lg).padding(.top, theme.spacing.item).padding(.bottom, theme.spacing.lg)
                    }
                default: scroll.concentricScrollIndicators(edges: .vertical)
                }
            }.fittedScrollHeight(maxHeight: limit)
        }.frame(width: min(preferredWidth, available?.width ?? preferredWidth)).contentShape(.interaction, .rect).contextMenu { RelayMenuItems(store: { activeStore }) }.onChange(of: provider) {
            scrollPosition.scrollTo(edge: .top)
        }.onChange(of: presented) { wasVisible, visible in
            switch (wasVisible, visible) {
            case (true, false): scrollPosition.scrollTo(edge: .top)
            default: break
            }
        }
    }

    @ContentBuilder private func accounts(_ store: Result<AccountStore, ProcessError>?, at now: Date, signInObservedAt: Date) -> some View {
        switch store {
        case .success(let store):
            switch store.storageState {
            case .available: AccountCards(accounts: store.accounts.filter { $0.provider == provider }, store: store, now: now, signInObservedAt: signInObservedAt).id(provider)
            case .loading: loading
            case .unavailable(let error): ContentUnavailableView("Accounts Could Not Be Loaded", systemImage: "exclamationmark.triangle", description: Text(error.presentation))
            }
        case .none: loading
        case .failure(let error): ContentUnavailableView("Relay Could Not Start", systemImage: "exclamationmark.triangle", description: Text(error.localizedDescription))
        }
    }

    private var loading: some View { ProgressView().controlSize(.small).frame(maxWidth: .infinity).padding(.vertical, theme.spacing.item) }
}

private struct ProviderTabs: View {
    @Environment(\.theme) private var theme
    @Binding var provider: Provider

    var body: some View {
        TabRow("Providers", items: Provider.allCases.map { OptionItem(id: $0, title: "\($0.name)", icon: .resource($0.symbol)) }, selection: .single($provider)).labelStyle(.iconOnly).tabRowStyle(
            TabRowStyle(glyphSize: theme.spacing.lg + theme.spacing.xxs, height: theme.spacing.xxl + theme.spacing.xs))
    }
}

private struct StatusRow: View {
    @Environment(\.locale) private var locale
    @Environment(\.theme) private var theme

    let provider: Provider
    let store: AccountStore

    private var balanceTotal: String? {
        let balances = store.accounts.filter { $0.provider == provider }.compactMap(\.usage.usage?.balance)
        return balances.first.map { first in
            let sum = AccountUsage.CreditBalance(remaining: balances.reduce(0) { total, item in total + item.remaining }, unit: first.unit, hourlyRate: nil, activeAssignments: nil)
            return "\(sum.formattedRemaining(in: locale)) total"
        }
    }

    var body: some View {
        HStack(spacing: theme.spacing.item) {
            switch (store.authentication, balanceTotal) {
            case (let pending?, _): status(of: pending)
            case (nil, let total?): Text(total).monospacedDigit()
            case (nil, nil): EmptyView()
            }
            Spacer(minLength: 0)
            switch store.authentication?.phase {
            case .pending?, .cancelling?: EmptyView()
            case .refused?, .connected?, nil:
                Button("Add Account", systemImage: "person.badge.plus") { store.addAccount(provider) }.buttonStyle(.surface).actionPresentation(.init(prominence: .subtle, shape: .rounded)).fixedSize()
                    .disabled(!store.canAddAccount)
            }
        }.font(theme.typography.callout).foregroundStyle(theme.colors.secondary)
    }

    @ContentBuilder private func status(of pending: AuthenticationPresentation) -> some View {
        let isRunning = pending.phase.is(\.pending) || pending.phase.is(\.cancelling)
        let help: LocalizedStringKey = isRunning ? "Cancel sign-in" : "Dismiss"
        switch pending.phase {
        case .pending, .cancelling: ProgressView().controlSize(.small).accessibilityHidden(true)
        case .refused: Image(systemName: "exclamationmark.circle").accessibilityHidden(true)
        case .connected: Image(systemName: "checkmark.circle").accessibilityHidden(true)
        }
        Text(description(of: pending)).fixedSize(horizontal: false, vertical: true)
        Button {
            isRunning ? store.cancelAuthentication() : store.dismissAuthentication()
        } label: {
            Image(systemName: "xmark").accessibilityHidden(true)
        }.buttonStyle(.surface).actionPresentation(.init(prominence: .subtle, shape: .rounded)).disabled(pending.phase.is(\.cancelling)).accessibilityLabel(Text(help)).help(Text(help))
    }

    private func description(of pending: AuthenticationPresentation) -> String {
        switch pending.phase {
        case .pending: store.accounts[id: pending.id].map { model in "Sign in to \(model.account.identifyingName) in your browser" } ?? "Sign in to \(pending.provider.name) in your browser"
        case .cancelling: "Canceling sign-in"
        case .connected: "Connected \(store.accounts[id: pending.id]?.account.identifyingName ?? pending.provider.name)"
        case .refused(.differentAccount(let email, .none)): "Choose \(email) when signing in"
        case .refused(.differentAccount(let email, let actual?)): "Signed in to \(actual). Choose \(email) when signing in."
        case .refused(.failure(let error)): error.presentation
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
    var signInObservedAt: Date?

    var body: some View {
        VStack(spacing: theme.spacing.xl) {
            ForEach(accounts) { model in AccountCard(model: model, store: store, now: now, signInObservedAt: signInObservedAt, remove: { confirmRemoval(of: model) }) }.reorderable()
        }.reorderContainer(for: AccountModel.self, isEnabled: store.canReorderAccounts, move: store.moveAccounts).onDisappear { removalTask?.cancel() }
    }

    private func confirmRemoval(of model: AccountModel) {
        let account = model.account
        let name = account.identifyingName
        let tool = model.provider.tool
        let wasActive = model.isActive
        let message: LocalizedStringResource = wasActive ? "Relay deletes the credential for \(name) and signs \(tool) out." : "Relay deletes the credential for \(name)."
        let configuration = OverlayConfirmConfiguration("Remove Account", message: message, confirmLabel: "Remove Account", cancelLabel: "Cancel", isDestructive: true)
        switch (removalTask, overlays) {
        case (nil, let controller?) where store.canRemove(model):
            removalTask = Task(name: "Confirm Account Removal") {
                defer { removalTask = nil }
                switch await Result(catching: { () async throws(CancellationError) in try await controller.confirm(configuration) }) {
                case .success(true)
                where !Task.isCancelled && store.accounts[id: model.id] === model && store.canRemove(model) && model.identity.isSameAccount(as: account.identity) && model.isActive == wasActive:
                    store.remove(model.id)
                default: break
                }
            }
        default: break
        }
    }
}

struct AccountCard: View {
    @Environment(\.buttonMetrics) private var metrics
    @Environment(\.controlSize) private var controlSize
    @Environment(\.locale) private var locale
    @Environment(\.theme) private var theme
    @Environment(\.timeZone) private var timeZone

    let model: AccountModel
    let store: AccountStore
    let now: Date
    var signInObservedAt: Date?
    let remove: () -> Void

    private func note(for signIn: SignInCause?) -> String? {
        let parts: [String?] =
            switch (signIn, model.usage.usage) {
            case (.expired(let expiry), _): ["Sign-in expired \(expiry.formatted(.monthDay))"]
            case (.missing, _) where model.provider == .openAI && !model.isActive: ["Sign in here to refresh this account"]
            case (.missing, _): ["Signed out"]
            case (.ended, _): ["Signed out by \(model.provider.tool)"]
            case (.otherAccount, _): ["Signed in to another account"]
            case (nil, _) where model.failure?.operation == .activate: [model.failure?.cause.presentation]
            case (nil, nil): [model.running?.kind == .refresh ? "Checking usage…" : model.failure?.cause.presentation ?? "Usage unavailable"]
            case (nil, let reading?): usageNotes(reading)
            }
        let text = parts.compactMap(\.self)
        return text.isEmpty ? nil : text.joined(separator: readingSeparator)
    }

    private func usageNotes(_ reading: AccountUsage) -> [String?] {
        let stale = model.usage.is(\.stale)
        let reported = reading.reportedRestriction?.label
        let prior = (stale ? reported : nil) ?? reading.retainedRestriction?.label
        let unavailable = reading.windows.keys.allSatisfy { reading.retainedWindows.contains($0) }
        return [
            stale ? nil : reported, prior.map { "Last report showed \($0.lowercased())" },
            stale ? reading.unlimitedSpend.map { "Last reported spend \($0.formattedAmount)" } : reading.unlimitedSpend?.label, reading.balance?.activityNote(in: locale),
            unavailable && reported == nil && reading.unlimitedSpend == nil && reading.balance == nil ? "Usage unavailable" : nil, reading.retainedWindows.isEmpty ? nil : "Previous meters shown",
            stale ? "Updated \(reading.observedAt.formatted(.relative(presentation: .named)))" : nil
        ]
    }

    var body: some View {
        let role = MeterStyle.labelRole(for: controlSize)
        let account = model.account
        let plan = model.provider == .openAI ? model.identity.plan.flatMap(CodexProtocol.planLabel) : nil
        let detail = [model.provider.name, plan].compactMap(\.self).joined(separator: readingSeparator)
        let accountLabel = Text([account.identifyingName, model.provider.name, plan].compactMap(\.self).joined(separator: readingSeparator))
        let signIn = model.signInPresentation(at: signInObservedAt ?? now)
        let needsLogin = signIn.cause != nil
        let operationStatus: Text? =
            switch model.running?.kind {
            case .activate: Text("Switching accounts…")
            case .signIn: Text("Signing in…")
            case .refresh, .remove, nil: nil
            }
        VStack(alignment: .leading, spacing: theme.spacing.item) {
            HStack(spacing: theme.spacing.xs) {
                HStack(alignment: .firstTextBaseline, spacing: theme.spacing.xs) {
                    HStack(alignment: .firstTextBaseline, spacing: theme.spacing.sm) {
                        Text(account.personLabel).font(theme.typography.headline).truncationMode(.middle)
                        Text(detail).font(theme.typography.callout).foregroundStyle(theme.colors.secondary).layoutPriority(1)
                    }.lineLimit(1).allowsTightening(true).accessibilityElement(children: .ignore).accessibilityLabel(accountLabel).accessibilityValue(
                        operationStatus ?? Text("Active account"), isEnabled: model.isActive && !needsLogin
                    ).accessibilityAddTraits(.isHeader).help(accountLabel)
                    Spacer(minLength: 0)
                    switch signIn.expiresAt {
                    case let expiry?:
                        let tooltip = Text("Sign-in expires \(expiry, format: .detail)")
                        Text(expiry, format: .monthDay).font(theme.typography.caption).monospacedDigit().foregroundStyle(theme.colors.secondary).help(tooltip).accessibilityLabel(tooltip)
                    default: EmptyView()
                    }
                }
                Menu {
                    AccountMenuItems(store: store, model: model, remove: remove)
                } label: {
                    Image(systemName: "ellipsis").accessibilityHidden(true)
                }.menuStyle(.button).menuIndicator(.hidden).buttonStyle(.surface).actionPresentation(.init(prominence: .subtle, shape: .rounded)).controlSize(.small).fixedSize().accessibilityLabel(
                    Text("Actions for \(accountLabel)")
                ).help("Account actions")
            }
            HStack(alignment: .firstTextMidline, spacing: theme.spacing.md) {
                providerGlyph(for: accountLabel, needsLogin: needsLogin, operationStatus: operationStatus)
                VStack(alignment: .leading, spacing: theme.spacing.item) {
                    let status = note(for: signIn.cause).map { Text($0).font(theme.typography.font(for: role)).foregroundStyle(theme.colors.secondary).fixedSize(horizontal: false, vertical: true) }
                    switch model.usage.usage {
                    case let usage? where !usage.windows.isEmpty:
                        gauges(usage).firstTextMidlineGuide(role: role)
                        status
                    case let usage? where usage.balance != nil:
                        usage.balance.map { balance in balanceRow(balance, isCurrent: model.usage.is(\.current), role: role).firstTextMidlineGuide(role: role) }
                        status
                    default: status?.firstTextMidlineGuide(role: role)
                    }
                }.frame(maxWidth: .infinity, alignment: .leading)
            }
        }.contentShape(.interaction, .rect).contextMenu { AccountMenuItems(store: store, model: model, remove: remove) }.accessibilityElement(children: .contain)
    }

    private func providerGlyph(for account: Text, needsLogin: Bool, operationStatus: Text?) -> some View {
        let extent = metrics.minimumDimension
        let size = max(0, extent - 2 * metrics.padding.height)
        let mark = (needsLogin ? Image(systemName: "person.crop.circle") : Image(model.provider.symbol)).resizable().scaledToFit().accessibilityHidden(true).frame(width: size, height: size)
        return ZStack {
            switch (needsLogin, model.isActive) {
            case (false, true): mark.foregroundStyle(theme.colors.accent).help("Active account")
            default:
                let title: LocalizedStringKey = needsLogin ? "Sign in" : "Switch account"
                let enabled = needsLogin ? store.canSignIn(model) : store.canActivate(model)
                Button {
                    needsLogin ? store.signIn(model.id) : store.activate(model.id)
                } label: {
                    mark
                }.buttonStyle(.surface).actionPresentation(.init(prominence: .subtle, shape: .rounded)).pointerStyle(enabled ? .link : nil).disabled(!enabled).accessibilityLabel(
                    Text("\(Text(title)) for \(account)")
                ).accessibilityValue(operationStatus ?? Text(""), isEnabled: operationStatus != nil).help(Text(title))
            }
            operationStatus.map { _ in ProgressView().controlSize(.mini).allowsHitTesting(false).accessibilityHidden(true) }
        }.frame(width: extent, height: extent)
    }

    private func balanceRow(_ balance: AccountUsage.CreditBalance, isCurrent: Bool, role: Typography.Role) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: theme.spacing.sm) {
            Text(balance.label).foregroundStyle(theme.colors[isCurrent ? .primary : .secondary])
            Spacer(minLength: 0)
            Text(balance.formattedRemaining(in: locale)).monospacedDigit().foregroundStyle(theme.colors[isCurrent ? .secondary : .muted]).layoutPriority(1)
        }.font(theme.typography.font(for: role)).lineLimit(1)
    }

    private func gauges(_ usage: AccountUsage) -> some View {
        let isCurrent = model.usage.is(\.current)
        return VStack(alignment: .leading, spacing: theme.spacing.item) {
            ForEach(usage.displayedWindows(at: isCurrent ? now : usage.observedAt), id: \.kind) { window in
                let fresh = isCurrent && !usage.retainedWindows.contains(window.kind)
                let hasReset = fresh && window.hasReset(at: now)
                let activeReading = fresh && !hasReset
                let reset: Text =
                    switch (fresh, window.resetsAt) {
                    case (false, _): Text("Previous reading")
                    case (true, let time?) where hasReset: Text("Reset \(time, format: .detail)")
                    case (true, let time?): Text("Resets \(time, format: .detail)")
                    case (true, nil): Text("No reset scheduled")
                    }
                Gauge(value: hasReset ? 0 : window.fraction) {
                    Text(window.name).foregroundStyle(theme.colors[activeReading ? .primary : .secondary]).fixedSize(horizontal: false, vertical: true)
                } currentValueLabel: {
                    Text(window.reading(at: fresh ? now : nil, in: locale, timeZone: timeZone)).foregroundStyle(theme.colors[activeReading ? .secondary : .muted]).fixedSize(
                        horizontal: false, vertical: true
                    ).layoutPriority(1)
                }.gaugeStyle(.meter(tone: activeReading ? .accent : .muted)).frame(maxWidth: .infinity, alignment: .leading).help(reset).accessibilityHint(reset)
            }
        }.frame(maxWidth: .infinity, alignment: .leading)
    }
}
