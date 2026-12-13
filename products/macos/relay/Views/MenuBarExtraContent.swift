internal import AppKit
internal import CasePathsCore
internal import DeveloperToolsSupport
internal import Encoding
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

    init(preferredWidth: CGFloat = 384) {
        self.preferredWidth = preferredWidth.isFinite && preferredWidth > 0 ? preferredWidth : 384
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension EnvironmentValues {
    @Entry var relayPopoverMetrics: RelayPopoverMetrics = .standard
}

extension Provider {
    var symbol: ImageResource {
        switch self {
        case .claude: .claude
        case .openAI: .openAI
        case .antigravity: .antigravity
        }
    }
}

extension AccountError {
    var presentation: String { [cause.errorDescription, recoverySuggestion].compactMap(\.self).joined(separator: ". ") }
}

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
        switch store.accounts.index(id: model.id) {
        case let index?:
            Button("Move Up") { store.moveAccount(model, toward: .top) }.disabled(!store.canReorderAccounts || index == store.accounts.startIndex)
            Button("Move Down") { store.moveAccount(model, toward: .bottom) }.disabled(!store.canReorderAccounts || index == store.accounts.endIndex - 1)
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
    @Environment(\.relayPopoverMetrics) private var popoverMetrics
    @ScaledMetric(relativeTo: .body) private var textScale: CGFloat = 1
    @State private var scrollPosition = ScrollPosition(edge: .top)

    let store: @MainActor () -> Result<AccountStore, ProcessError>?
    var isPresented: @MainActor () -> Bool = { true }
    var signInObservedAt: @MainActor () -> Date = { .now }

    var body: some View {
        let current = store()
        let activeStore = current?[case: \.success]
        let hasFooter = activeStore.map { active in !active.accounts.isEmpty || active.authentication != nil || active.antigravityNotice != nil } == true
        let limit = available.map { max(0, $0.height) }
        let preferredWidth = popoverMetrics.preferredWidth * textScale
        let observedAt = signInObservedAt()
        let presented = isPresented()
        ActivityTimelineView(.everyMinute) { context in
            let scroll = ScrollView(.vertical) {
                accounts(current, at: context.date, signInObservedAt: observedAt).padding(.horizontal, theme.spacing.lg).padding(.top, theme.spacing.lg).padding(
                    .bottom, hasFooter ? theme.spacing.xs : theme.spacing.lg
                ).frame(maxWidth: .infinity, alignment: .leading)
            }.scrollPosition($scrollPosition).scrollBounceBehavior(.basedOnSize).scrollEdgeEffectStyle(.soft, for: .all).concentricScrollIndicators(edges: hasFooter ? .top : .vertical)

            Group {
                switch activeStore {
                case let store? where hasFooter:
                    scroll.safeAreaBar(edge: .bottom, spacing: 0) {
                        StatusRow(store: store).padding(.horizontal, theme.spacing.lg).padding(.top, theme.spacing.item).padding(.bottom, theme.spacing.lg)
                    }
                default: scroll
                }
            }.fittedScrollHeight(maxHeight: limit)
        }.frame(width: min(preferredWidth, available?.width ?? preferredWidth)).contentShape(.interaction, .rect).contextMenu {
            RelayMenuItems(store: { activeStore })
        }.onChange(of: presented) { _, visible in
            let closed: Void? = visible ? nil : ()
            switch closed {
            case .some: scrollPosition.scrollTo(edge: .top)
            case nil: break
            }
        }
    }

    @ContentBuilder private func accounts(_ store: Result<AccountStore, ProcessError>?, at now: Date, signInObservedAt: Date) -> some View {
        switch store {
        case .success(let store):
            switch store.storageState {
            case .available where store.accounts.isEmpty: AddAccountMenu(store: store).fixedSize().frame(maxWidth: .infinity).padding(.vertical, theme.spacing.item)
            case .available: AccountCards(accounts: store.accounts, store: store, now: now, signInObservedAt: signInObservedAt)
            case .loading: loading
            case .unavailable(let error): ContentUnavailableView("Accounts Could Not Be Loaded", systemImage: "exclamationmark.triangle", description: Text(error.presentation))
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
                    case .pending, .cancelling: ProgressView().controlSize(.small).accessibilityHidden(true)
                    case .refused: Image(systemName: "exclamationmark.circle").accessibilityHidden(true)
                    case .connected: Image(systemName: "checkmark.circle").accessibilityHidden(true)
                    }
                    Text(description(of: pending)).fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: theme.spacing.item)
                    let help: LocalizedStringKey =
                        switch pending.phase {
                        case .refused, .connected: "Dismiss"
                        case .pending, .cancelling: "Cancel sign-in"
                        }
                    Button {
                        switch pending.phase {
                        case .refused, .connected: store.dismissAuthentication()
                        case .pending, .cancelling: store.cancelAuthentication()
                        }
                    } label: {
                        Image(systemName: "xmark").accessibilityHidden(true)
                    }.buttonStyle(.surface).actionPresentation(.init(prominence: .subtle, shape: .circle)).disabled(pending.phase.is(\.cancelling)).accessibilityLabel(Text(help)).help(Text(help))
                }
            case (nil, let notice?): Label(notice.presentation, systemImage: "exclamationmark.circle").fixedSize(horizontal: false, vertical: true).frame(maxWidth: .infinity, alignment: .leading)
            case (nil, nil):
                AddAccountMenu(store: store).menuStyle(.button).buttonStyle(.surface).actionPresentation(.init(prominence: .subtle, shape: .capsule)).fixedSize().frame(
                    maxWidth: .infinity, alignment: .trailing)
            }
        }.font(theme.typography.callout).foregroundStyle(theme.colors.secondary)
    }

    private func description(of pending: AuthenticationPresentation) -> String {
        switch pending.phase {
        case .pending: store.accounts[id: pending.id].map { model in "Sign in to \(model.account.identifyingName) in your browser" } ?? "Sign in to \(pending.provider.name) in your browser"
        case .cancelling: "Canceling sign-in"
        case .connected: "Connected \(store.accounts[id: pending.id]?.account.identifyingName ?? pending.provider.name)"
        case .refused(.differentAccount(let email, .none)): "Choose \(email) when signing in"
        case .refused(.differentAccount(let email, let actual?)): "Signed in to \(actual). Choose \(email) when signing in."
        case .refused(.alreadyConnected(let email)): "\(email) is already connected"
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
        let message: LocalizedStringResource =
            switch (model.provider, wasActive) {
            case (.antigravity, _): "Relay stops tracking \(name)."
            case (.claude, true), (.openAI, true): "Relay deletes the credential for \(name) and signs \(tool) out."
            case (.claude, false), (.openAI, false): "Relay deletes the credential for \(name)."
            }
        let configuration = OverlayConfirmConfiguration("Remove Account", message: message, confirmLabel: "Remove Account", cancelLabel: "Cancel", isDestructive: true)
        switch (removalTask, overlays) {
        case (nil, let controller?) where store.canRemove(model):
            removalTask = Task(name: "Confirm Account Removal") {
                defer { removalTask = nil }
                switch await Result(catching: { () async throws(CancellationError) in try await controller.confirm(configuration) }) {
                case .success(true)
                where !Task.isCancelled && store.accounts[id: model.id] === model && store.canRemove(model) && model.identity.isSameAccount(as: account.identity)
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
    @Environment(\.buttonMetrics) private var metrics
    @Environment(\.controlSize) private var controlSize
    @Environment(\.theme) private var theme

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
            stale ? reading.unlimitedSpend.map { "Last reported spend \($0.formattedAmount)" } : reading.unlimitedSpend?.label,
            unavailable && reported == nil && reading.unlimitedSpend == nil ? "Usage unavailable" : nil, reading.retainedWindows.isEmpty ? nil : "Previous meters shown",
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
                }.menuStyle(.button).menuIndicator(.hidden).buttonStyle(.surface).actionPresentation(.init(prominence: .subtle, shape: .circle)).controlSize(.small).fixedSize().accessibilityLabel(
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
                }.buttonStyle(.surface).actionPresentation(.init(prominence: .subtle, shape: .circle)).pointerStyle(enabled ? .link : nil).disabled(!enabled).accessibilityLabel(
                    Text("\(Text(title)) for \(account)")
                ).accessibilityValue(operationStatus ?? Text(""), isEnabled: operationStatus != nil).help(Text(title))
            }
            operationStatus.map { _ in ProgressView().controlSize(.mini).allowsHitTesting(false).accessibilityHidden(true) }
        }.frame(width: extent, height: extent)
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
                    Text(window.reading(at: fresh ? now : nil)).foregroundStyle(theme.colors[activeReading ? .secondary : .muted]).fixedSize(horizontal: false, vertical: true).layoutPriority(1)
                }.gaugeStyle(.meter(tone: activeReading ? .accent : .muted)).frame(maxWidth: .infinity, alignment: .leading).help(reset).accessibilityHint(reset)
            }
        }.frame(maxWidth: .infinity, alignment: .leading)
    }
}
