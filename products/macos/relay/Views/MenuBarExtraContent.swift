internal import AppKit
internal import CasePathsCore
internal import Color
internal import DeveloperToolsSupport
internal import Foundation
internal import IdentifiedCollections
internal import Interface
internal import RelayWidget
internal import ServiceManagement
internal import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

private struct AddAccountMenu: View {
    let store: AccountStore

    var body: some View {
        Menu("Add Account", systemImage: "person.badge.plus") { ForEach(Provider.allCases, id: \.self) { provider in Button(provider.name, image: provider.symbol) { store.addAccount(provider) } } }
            .disabled(!store.canAddAccount)
    }
}

struct RelayMenuItems: View {
    let menuBar: MenuBar

    var body: some View {
        AddAccountMenu(store: menuBar.store)
        Divider()
        Button("Check All Usage Now") { menuBar.store.checkUsage() }.keyboardShortcut("r", modifiers: .command).disabled(!menuBar.store.canCheckUsage)
        switch menuBar.loginStatus {
        case .requiresApproval: Button("Allow Relay to Open at Login…") { Task { await menuBar.openAtLogin(true) } }
        default: Toggle("Open at Login", isOn: Binding(get: { menuBar.opensAtLogin }, set: { isOn in Task { await menuBar.openAtLogin(isOn) } }))
        }
        Button("Quit Relay") { NSApplication.shared.terminate(nil) }.keyboardShortcut("q", modifiers: .command)
    }
}

private struct AccountMenuItems: View {
    let menuBar: MenuBar
    let model: AccountModel
    let remove: () -> Void

    var body: some View {
        let store = menuBar.store
        let connected = model.isConnected(at: store.signInsCheckedAt)
        switch connected {
        case true: Toggle(model.isActive ? "Active Account" : "Switch to This Account", isOn: Binding(get: { model.isActive }, set: { _ in store.activate(model) })).disabled(!store.canActivate(model))
        case false: EmptyView()
        }
        Button(connected ? "Sign In Again" : "Sign In") { store.signIn(model) }.disabled(!store.canSignIn(model))
        Button("Check Usage Now") { store.checkUsage(model) }.disabled(!store.canCheckUsage(model))
        Divider()
        Button("Move Up") { store.moveAccount(model, toward: .top) }.disabled(store.neighbor(of: model, toward: .top) == nil)
        Button("Move Down") { store.moveAccount(model, toward: .bottom) }.disabled(store.neighbor(of: model, toward: .bottom) == nil)
        Divider()
        Button("Remove Account", role: .destructive, action: remove).disabled(!store.canRemove(model))
        Divider()
        RelayMenuItems(menuBar: menuBar)
    }
}

struct MenuBarExtraContent: View {
    @Environment(\.theme) private var theme
    @Environment(\.panelAvailableSize) private var available
    @Environment(\.panelPresentation) private var presentation
    @ScaledMetric(relativeTo: .body) private var width: CGFloat = 384
    @AppStorage(MenuBar.defaultsKeys.provider) private var provider = Provider.claude
    @State private var scrollPosition = ScrollPosition(edge: .top)

    let menuBar: MenuBar

    var body: some View {
        let store = menuBar.store
        ActivityTimelineView(.everyMinute) { context in
            ScrollView(.vertical) {
                accounts(at: context.date).padding(.horizontal, theme.spacing.lg).padding(.top, theme.spacing.lg).padding(.bottom, theme.spacing.xs).frame(maxWidth: .infinity, alignment: .leading)
            }.scrollPosition($scrollPosition).refreshable { await store.checkUsage(of: provider) }.scrollIndicatorsFlash(trigger: presentation?.wrappedValue).scrollEdgeEffectStyle(.soft, for: .all)
                .safeAreaBar(edge: .top, spacing: 0) { ProviderTabs(provider: $provider).padding([.horizontal, .top], theme.spacing.sm) }.safeAreaBar(edge: .bottom, spacing: 0) {
                    StatusRow(provider: provider, store: store).padding(.horizontal, theme.spacing.lg).padding(.top, theme.spacing.item).padding(.bottom, theme.spacing.lg)
                }.fittedScrollHeight(maxHeight: available.map { size in max(0, size.height) })
        }.frame(width: min(width, available?.width ?? width)).contentShape(.interaction, .rect).contextMenu { RelayMenuItems(menuBar: menuBar) }.onChange(of: provider) {
            scrollPosition.scrollTo(edge: .top)
        }.onChange(of: presentation?.wrappedValue) { scrollPosition.scrollTo(edge: .top) }.actionPresentation(.init(prominence: .subtle))
    }

    @ContentBuilder private func accounts(at now: Date) -> some View {
        let store = menuBar.store
        let shown = store.accounts.filter { model in model.provider == provider }
        switch store.phase {
        case .unavailable(let error): ContentUnavailableView("Relay Could Not Start", systemImage: "exclamationmark.triangle", description: Text(error.presentation))
        case .restored, .connecting, .ready, .stopping:
            switch shown.count {
            case 0:
                ContentUnavailableView {
                    Label("No \(provider.name) Accounts", image: provider.symbol)
                } description: {
                    Text("Add an account to switch between sign-ins and see what is left of each limit.")
                } actions: {
                    Button("Add Account") { store.addAccount(provider) }.disabled(!store.canAddAccount)
                }
            default: AccountCards(accounts: shown, menuBar: menuBar, now: now).id(provider)
            }
        }
    }
}

private struct ProviderTabs: View {
    @Environment(\.theme) private var theme
    @Binding var provider: Provider

    var body: some View {
        TabRow("Providers", Provider.allCases, selection: $provider) { provider in PickerOption(provider.name, icon: provider.icon) }.labelStyle(.iconOnly).tabRowStyle(
            TabRowStyle(glyphSize: theme.spacing.lg + theme.spacing.xxs, height: theme.spacing.xxl + theme.spacing.xs))
    }
}

private struct StatusRow: View {
    @Environment(\.locale) private var locale
    @Environment(\.theme) private var theme

    let provider: Provider
    let store: AccountStore

    private var balanceTotal: AccountUsage.CreditBalance? {
        let accounts = store.accounts.filter { model in model.provider == provider }
        let now = store.signInsCheckedAt
        let balances = accounts.compactMap { model in model.currentUsage(at: now)?.balance }
        return !balances.isEmpty && balances.count == accounts.count ? .init(remaining: balances.reduce(0) { total, balance in total + balance.remaining }) : nil
    }

    var body: some View {
        HStack(spacing: theme.spacing.item) {
            switch store.signIn {
            case let attempt?: status(of: attempt)
            case nil: balanceTotal.map { total in Text("\(total.formattedRemaining(in: locale)) total").monospacedDigit() }
            }
            Spacer(minLength: 0)
            (store.signIn?.isRunning == true ? nil : provider).map { provider in
                Button("Add Account", systemImage: "person.badge.plus") { store.addAccount(provider) }.buttonStyle(.surface).fixedSize().disabled(!store.canAddAccount)
            }
        }.font(theme.typography.callout).foregroundStyle(theme.colors.secondary)
    }

    @ContentBuilder private func status(of attempt: SignInAttempt) -> some View {
        let (help, close): (LocalizedStringKey, () -> Void) = attempt.isRunning ? ("Cancel sign-in", store.cancelSignIn) : ("Dismiss", store.dismissSignIn)
        switch attempt.phase {
        case .pending, .cancelling: ProgressView().controlSize(.small).accessibilityHidden(true)
        case .refused: Image(systemName: "exclamationmark.circle").accessibilityHidden(true)
        case .connected: Image(systemName: "checkmark.circle").accessibilityHidden(true)
        }
        Text(description(of: attempt)).fixedSize(horizontal: false, vertical: true)
        Button(action: close) { Image(systemName: "xmark").accessibilityHidden(true) }.buttonStyle(.surface).disabled(attempt.phase.is(\.cancelling)).accessibilityLabel(Text(help)).help(Text(help))
    }

    private func description(of attempt: SignInAttempt) -> String {
        let name = store.accounts[id: attempt.id]?.account.identifyingName
        return switch (attempt.phase, name) {
        case (.pending, _): "Sign in to \(name ?? attempt.provider.name) in your browser"
        case (.cancelling, _): "Canceling sign-in"
        case (.connected, _): "Connected \(name ?? attempt.provider.name)"
        case (.refused(.signedInToOtherAccount(let actual)), let expected?): "Signed in to \(actual). Choose \(expected) when signing in."
        case (.refused(let error), _): error.presentation
        }
    }
}

struct AccountCards: View {
    @Environment(\.theme) private var theme
    @Environment(OverlayController.self) private var overlays: OverlayController?
    @State private var removing: (model: AccountModel, store: LoginStore)?

    let accounts: IdentifiedArrayOf<AccountModel>
    let menuBar: MenuBar
    let now: Date

    var body: some View {
        VStack(spacing: theme.spacing.xl) { ForEach(accounts) { model in AccountCard(model: model, menuBar: menuBar, now: now, remove: { removing = (model, model.loginStore) }) }.reorderable() }
            .accessibilityElement(children: .contain).reorderContainer(for: AccountModel.self, isEnabled: menuBar.store.canReorderAccounts, move: menuBar.store.moveAccounts).task(
                id: removing?.model.id
            ) { await confirmRemoval() }
    }

    private func confirmRemoval() async {
        switch removing {
        case (let model, let store)?:
            let name = model.account.identifyingName
            let message: LocalizedStringResource = store == .active ? "Relay deletes the credential for \(name) and signs \(model.provider.tool) out." : "Relay deletes the credential for \(name)."
            switch await overlays?.confirm("Remove Account", message: message, action: "Remove Account", role: .destructive) {
            case _ where removing?.model !== model || removing?.store != store: return
            case true? where !Task.isCancelled: menuBar.store.remove(model, from: store)
            case true?, false?, nil: ()
            }
            removing = nil
        case nil: ()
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
    let menuBar: MenuBar
    let now: Date
    let remove: () -> Void

    var body: some View {
        let role = MeterStyle.labelRole(for: controlSize)
        let signIn = model.signInPresentation(at: now)
        VStack(alignment: .leading, spacing: theme.spacing.item) {
            header(signIn)
            HStack(alignment: .firstTextMidline, spacing: theme.spacing.md) {
                providerGlyph(signIn.cause)
                VStack(alignment: .leading, spacing: theme.spacing.item) {
                    let notes = notes(for: signIn.cause)
                    let status = (notes.isEmpty ? nil : JoinedText(notes.map { note in Text(verbatim: note) })).map { status in
                        status.font(theme.typography.font(for: role)).foregroundStyle(theme.colors.secondary).fixedSize(horizontal: false, vertical: true)
                    }
                    switch model.usage {
                    case let usage? where !usage.windows.isEmpty:
                        gauges(usage).firstTextMidlineGuide(role: role)
                        status
                    case .some(let usage):
                        usage.balance.map { balance in balanceRow(balance, role: role).firstTextMidlineGuide(role: role) }
                        status
                    case nil: status?.firstTextMidlineGuide(role: role)
                    }
                }.frame(maxWidth: .infinity, alignment: .leading)
            }
        }.contentShape(.interaction, .rect).contextMenu { AccountMenuItems(menuBar: menuBar, model: model, remove: remove) }.accessibilityElement(children: .contain)
    }

    private var accountLabel: Text { Text([model.account.identifyingName, model.provider.name, model.account.planLabel].compactMap(\.self).joined(separator: readingSeparator)) }

    private var operationStatus: Text? {
        switch model.running?.kind {
        case .activate: Text("Switching accounts…")
        case .signIn: Text("Signing in…")
        case .refresh, .remove, nil: nil
        }
    }

    private func header(_ signIn: (cause: SignInCause?, expiresAt: Date?)) -> some View {
        HStack(spacing: theme.spacing.xs) {
            HStack(alignment: .firstTextBaseline, spacing: theme.spacing.xs) {
                HStack(alignment: .firstTextBaseline, spacing: theme.spacing.sm) {
                    Text(model.account.personLabel).textRole(.headline).truncationMode(.middle)
                    Text([model.provider.name, model.account.planLabel].compactMap(\.self).joined(separator: readingSeparator)).font(theme.typography.callout).foregroundStyle(theme.colors.secondary)
                        .layoutPriority(1)
                }.lineLimit(1).allowsTightening(true).accessibilityElement(children: .ignore).accessibilityLabel(accountLabel).accessibilityAddTraits(.isHeader).help(accountLabel)
                Spacer(minLength: 0)
                signIn.expiresAt.map { expiry in
                    let tooltip = Text("Sign-in expires \(expiry, format: .detail)")
                    return Text(expiry, format: .monthDay).font(theme.typography.caption).monospacedDigit().foregroundStyle(theme.colors.secondary).help(tooltip).accessibilityLabel(tooltip)
                }
            }
            Menu {
                AccountMenuItems(menuBar: menuBar, model: model, remove: remove)
            } label: {
                Image(systemName: "ellipsis").accessibilityHidden(true)
            }.menuStyle(.button).menuIndicator(.hidden).buttonStyle(.surface).controlSize(.small).fixedSize().accessibilityLabel(Text("Actions for \(accountLabel)")).help("Account actions")
        }
    }

    private func notes(for signIn: SignInCause?) -> [String] {
        let parts: [String?] =
            switch (signIn, model.usage) {
            case (.expired(let expiry), _): ["Sign-in expired \(expiry.formatted(.monthDay))"]
            case (.missing, _) where model.provider == .openAI && !model.isActive: ["Sign in here to refresh this account"]
            case (.missing, _): ["Signed out"]
            case (.ended, _): ["Signed out by \(model.provider.tool)"]
            case (.otherAccount, _): ["Signed in to another account"]
            case (nil, _) where model.failure?.operation == .activate: [model.failure?.cause.presentation]
            case (nil, nil): refreshNotes
            case (nil, let reading?) where model.usageIsStale: staleNotes(reading) + refreshNotes
            case (nil, let reading?): currentNotes(reading) + (model.lastFailure?.operation == .refresh ? refreshNotes : [])
            }
        return parts.compactMap(\.self)
    }

    private var refreshNotes: [String?] {
        switch (model.running?.kind, model.lastFailure) {
        case (.refresh, _): return ["Checking usage…"]
        case (_, let failure?) where failure.operation == .refresh:
            let reason = failure.cause.is(\.usageUnavailable) ? "No new data" : failure.cause.presentation
            let retry = model.pendingUsage.retry.flatMap { date in date > now ? "Retry at \(date.formatted(Date.FormatStyle(locale: locale, timeZone: timeZone).hour().minute()))" : nil }
            return [reason, retry]
        default: return [model.usage == nil ? model.failure?.cause.presentation ?? "Usage unavailable" : nil]
        }
    }

    private func currentNotes(_ reading: AccountUsage) -> [String?] {
        let hasReading = reading.windows.contains(where: reading.isCurrent) || reading.reportedRestriction?.label != nil || reading.unlimitedSpend != nil || reading.balance != nil
        let blocks = [reading.reportedRestriction?.label, reading.retainedRestriction?.label.map { label in "Last report showed \(label.lowercased())" }]
        return blocks + [reading.unlimitedSpend.map { "Spent \($0.formattedAmount)" }] + activity(of: reading) + [
            hasReading ? nil : "Usage unavailable", reading.windows.allSatisfy(reading.isCurrent) ? nil : "Previous meters shown"
        ]
    }

    private func staleNotes(_ reading: AccountUsage) -> [String?] {
        let block = (reading.reportedRestriction?.label ?? reading.retainedRestriction?.label).map { label in "Last report showed \(label.lowercased())" }
        return [block, reading.unlimitedSpend.map { "Last reported spend \($0.formattedAmount)" }] + activity(of: reading) + [
            reading.windows.allSatisfy(reading.isCurrent) ? nil : "Previous meters shown",
            "Last read \(reading.observedAt.formatted(.relative(presentation: .numeric, unitsStyle: .abbreviated).locale(locale)))"
        ]
    }

    private func activity(of reading: AccountUsage) -> [String?] { reading.balance?.activityNotes(in: locale) ?? [] }

    private func providerGlyph(_ signIn: SignInCause?) -> some View {
        let store = menuBar.store
        let extent = metrics.minimumDimension
        let size = max(0, extent - 2 * metrics.padding.height)
        return ZStack {
            switch (signIn, model.isActive) {
            case (nil, true):
                let title = Text("Active account")
                Glyph(model.provider.icon, size: size, label: title).foregroundStyle(theme.colors.accent).frame(width: extent, height: extent).help(title)
            case (nil, false), (.some, _):
                let (icon, title, isEnabled, act): (SymbolSource, Text, Bool, (AccountModel) -> Void) =
                    switch signIn {
                    case .some: (.system("person.crop.circle"), Text("Sign in"), store.canSignIn(model), store.signIn)
                    case nil: (model.provider.icon, Text("Switch account"), store.canActivate(model), { store.activate($0) })
                    }
                Button(action: { act(model) }) { Glyph(icon, size: size) }.buttonStyle(.surface).pointerStyle(isEnabled ? .link : nil).disabled(!isEnabled).accessibilityLabel(
                    Text("\(title) for \(accountLabel)")
                ).accessibilityValue(operationStatus ?? Text(""), isEnabled: operationStatus != nil).help(title)
            }
            operationStatus.map { _ in ProgressView().controlSize(.mini).allowsHitTesting(false).accessibilityHidden(true) }
        }.frame(width: extent, height: extent)
    }

    private func balanceRow(_ balance: AccountUsage.CreditBalance, role: Typography.Role) -> some View {
        let (label, value): (SolvedColorScheme.Role, SolvedColorScheme.Role) = model.currentUsage(at: now) == nil ? (.secondary, .muted) : (.primary, .secondary)
        return HStack(alignment: .firstTextBaseline, spacing: theme.spacing.sm) {
            Text("Compute units").foregroundStyle(theme.colors[label])
            Spacer(minLength: 0)
            Text(balance.formattedRemaining(in: locale)).monospacedDigit().foregroundStyle(theme.colors[value]).layoutPriority(1)
        }.font(theme.typography.font(for: role)).lineLimit(1)
    }

    private func gauges(_ usage: AccountUsage) -> some View {
        let current = model.currentUsage(at: now)
        return VStack(alignment: .leading, spacing: theme.spacing.item) {
            ForEach(usage.displayedWindows(at: current == nil ? usage.observedAt : now)) { window in gauge(window, isFresh: current?.isCurrent(window) == true) }
        }.frame(maxWidth: .infinity, alignment: .leading)
    }

    private func gauge(_ window: RateLimitWindow, isFresh: Bool) -> some View {
        let (hasReset, readAt) = isFresh ? (window.hasReset(at: now), now) : (false, nil)
        let isCurrent = isFresh && !hasReset
        let tint = isCurrent ? UsageEntry.Meter.tint(for: window.fraction, accent: theme.colors.accent.swiftUIColor) : theme.colors.muted.swiftUIColor
        let reset: Text =
            switch (isFresh, window.resetsAt) {
            case (false, _): Text("Read \(window.observedAt, format: .relative(presentation: .named))")
            case (true, nil): Text("No reset scheduled")
            case (true, let time?): Text("\(Text(hasReset ? "Reset" : "Resets")) \(time, format: .detail)")
            }
        return Gauge(value: hasReset ? 0 : window.fraction) {
            Text(window.name).foregroundStyle(isCurrent ? theme.colors.primary : theme.colors.secondary).fixedSize(horizontal: false, vertical: true)
        } currentValueLabel: {
            Text(window.reading(at: readAt, in: locale, timeZone: timeZone)).foregroundStyle(isCurrent ? theme.colors.secondary : theme.colors.muted).fixedSize(horizontal: false, vertical: true)
                .layoutPriority(1)
        }.gaugeStyle(.meter(.init(tint: tint))).frame(maxWidth: .infinity, alignment: .leading).help(reset).accessibilityHint(reset)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Provider {
    var icon: SymbolSource { .image(Image(symbol)) }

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
