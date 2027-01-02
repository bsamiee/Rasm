internal import AppKit
internal import CasePathsCore
internal import Color
internal import DeveloperToolsSupport
internal import Foundation
internal import Hosting
internal import IdentifiedCollections
internal import Interface
internal import PrivacyUI
internal import RelayWidget
private import Sparkle
internal import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

struct RelayMenuItems: View {
    let menuBar: MenuBar

    var body: some View {
        let store = menuBar.store
        Menu("Add Account", systemImage: "person.badge.plus") { ForEach(Provider.allCases) { provider in Button(provider.name, image: provider.symbol) { store.addAccount(provider) } } }.disabled(
            !store.canAddAccount)
        Divider()
        Button("Check All Usage Now") { store.checkUsage() }.keyboardShortcut("r", modifiers: .command).disabled(!store.canCheckUsage)
        LoginItemControls(menuBar.login, title: "Open at Login")
        let updates = menuBar.updates
        switch updates.phase {
        case .replaced(let reopen): Button("Reopen to Use the New Version", action: reopen)
        case .unconfigured: Text("This build has no update feed.")
        case .failed(let failure, _): Text(failure.advice)
        case .idle, .checking, .available, .downloading, .extracting, .permission, .installing, .installed, .notFound: EmptyView()
        }
        Button("Check for Updates…") { updates.updater?.checkForUpdates() }.disabled(updates.updater?.canCheckForUpdates != true)
        Button("Quit Relay") { NSApplication.shared.terminate(nil) }.keyboardShortcut("q", modifiers: .command)
    }
}

struct MenuBarExtraContent: View {
    @Environment(\.theme) private var theme
    @Environment(\.panelAvailableSize) private var available
    @Environment(\.panelPresentation) private var presentation
    @ScaledMetric(relativeTo: .body) private var width: CGFloat = 384
    @State private var scrollPosition = ScrollPosition(edge: .top)

    @Bindable var menuBar: MenuBar

    var body: some View {
        let (store, provider) = (menuBar.store, menuBar.provider)
        let shown = store.accounts.filter { $0.provider == provider }
        ScrollView(.vertical) {
            DisclosureGroup("Account Alerts", isExpanded: $menuBar.showsAlerts) { PermissionList(menuBar.permissions) }.padding(.horizontal, theme.spacing.lg)
            accounts(shown).padding(.horizontal, theme.spacing.lg).padding(.top, theme.spacing.lg).padding(.bottom, theme.spacing.xs).frame(maxWidth: .infinity, alignment: .leading)
        }.scrollPosition($scrollPosition).refreshable { await store.checkUsage(of: provider) }.scrollIndicatorsFlash(trigger: presentation?.wrappedValue).scrollEdgeEffectStyle(.soft, for: .all)
            .safeAreaBar(edge: .top, spacing: 0) {
                TabRow("Providers", Provider.allCases, selection: .init($menuBar.provider)) { provider in PickerOption(provider.name, icon: provider.icon) }.labelStyle(.iconOnly).padding(
                    [.horizontal, .top], theme.spacing.sm)
            }.safeAreaBar(edge: .bottom, spacing: 0) {
                StatusRow(provider: provider, accounts: shown, store: store).padding(.horizontal, theme.spacing.lg).padding(.top, theme.spacing.item).padding(.bottom, theme.spacing.lg)
            }.fittedScrollHeight(maxHeight: available?.height).frame(width: min(width, available?.width ?? width)).contentShape(.interaction, .rect).contextMenu { RelayMenuItems(menuBar: menuBar) }
            .onChange(of: provider) { scrollPosition.scrollTo(edge: .top) }.onChange(of: presentation?.wrappedValue) { scrollPosition.scrollTo(edge: .top) }.actionPresentation(
                .init(prominence: .subtle))
    }

    @ContentBuilder private func accounts(_ shown: IdentifiedArrayOf<AccountModel>) -> some View {
        let (store, provider) = (menuBar.store, menuBar.provider)
        switch (store.phase, shown.isEmpty) {
        case (.unavailable(let error), _): ContentUnavailableView("Relay Could Not Start", systemImage: "exclamationmark.triangle", description: Text(error.presentation))
        case (_, true):
            ContentUnavailableView {
                Label("No \(provider.name) Accounts", image: provider.symbol)
            } description: {
                Text("Add an account to switch between sign-ins and see what is left of each limit.")
            } actions: {
                Button("Add Account") { store.addAccount(provider) }.disabled(!store.canAddAccount)
            }
        case (_, false):
            ActivityTimelineView(.everyMinute) { context in AccountCards(accounts: shown, menuBar: menuBar, now: context.date) }.reorders(
                shown, id: \.id, isEnabled: store.phase.is(\.ready) && shown.count > 1
            ) { ids, destination in store.moveAccounts(menuBar.provider == provider ? ids : [], to: destination, in: provider) }.id(provider)
        }
    }
}

private struct StatusRow: View {
    @Environment(\.locale) private var locale
    @Environment(\.theme) private var theme

    let provider: Provider
    let accounts: IdentifiedArrayOf<AccountModel>
    let store: AccountStore

    private var balanceTotal: AccountUsage.CreditBalance? {
        let now = store.signInsCheckedAt
        let balances = accounts.compactMap { $0.currentUsage(at: now)?.balance?.remaining }
        return !balances.isEmpty && balances.count == accounts.count ? .init(remaining: balances.reduce(0, +)) : nil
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
        let help: LocalizedStringKey = attempt.isRunning ? "Cancel sign-in" : "Dismiss"
        switch attempt.phase {
        case .pending, .cancelling: ProgressView().controlSize(.small).accessibilityHidden(true)
        case .refused: Image(systemName: "exclamationmark.circle").accessibilityHidden(true)
        case .connected: Image(systemName: "checkmark.circle").accessibilityHidden(true)
        }
        Text(description(of: attempt)).fixedSize(horizontal: false, vertical: true)
        Button {
            store.dismissSignIn(attempt)
        } label: {
            Image(systemName: "xmark").accessibilityHidden(true)
        }.buttonStyle(.surface).disabled(attempt.phase.is(\.cancelling)).accessibilityLabel(Text(help)).help(Text(help))
    }

    private func description(of attempt: SignInAttempt) -> String {
        let name = store.accounts[id: attempt.id]?.account.identifyingName
        return switch (attempt.phase, name) {
        case (.pending, _): String(localized: "Sign in to \(name ?? attempt.provider.name) in your browser")
        case (.cancelling, _): String(localized: "Canceling sign-in")
        case (.connected, _): String(localized: "Connected \(name ?? attempt.provider.name)")
        case (.refused(.signedInToOtherAccount(let actual)), let expected?): String(localized: "Signed in to \(actual). Choose \(expected) when signing in.")
        case (.refused(let error), _): error.presentation
        }
    }
}

struct AccountCards: View {
    @Environment(\.theme) private var theme
    @Environment(OverlayController.self) private var overlays: OverlayController?
    @State private var removing: AccountModel?

    let accounts: IdentifiedArrayOf<AccountModel>
    let menuBar: MenuBar
    let now: Date

    var body: some View {
        let store = removing.flatMap { model in menuBar.store.accepts(.remove, for: model) ? model.loginStore : nil }
        VStack(spacing: theme.spacing.xl) { ForEach(accounts) { model in AccountCard(model: model, menuBar: menuBar, now: now, remove: { removing = model }).reorderItem(model.id) }.reorderable() }
            .task(id: store) { [model = removing] in
                switch (model, store) {
                case (let model?, let store?):
                    let name = model.account.identifyingName
                    let message: LocalizedStringResource =
                        store == .active ? "Relay deletes the credential for \(name) and signs \(model.provider.tool) out." : "Relay deletes the credential for \(name)."
                    let confirmed = await overlays?.confirm("Remove Account", message: message, action: "Remove Account", role: .destructive)
                    let current = !Task.isCancelled && removing === model && model.loginStore == store
                    removing = current ? nil : removing
                    (current && confirmed == true ? menuBar.store : nil)?.remove(model, from: store)
                default: removing = removing === model && !Task.isCancelled ? nil : removing
                }
            }.onDisappear { removing = nil }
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
        let role = theme.progress.labelRole(for: controlSize)
        let signIn = model.signInPresentation(at: now)
        let plan = model.account.planLabel.map { name in String(localized: "\(model.provider.name) · \(name)", locale: locale) } ?? model.provider.name
        let label = Text("\(model.account.identifyingName), \(plan)")
        VStack(alignment: .leading, spacing: theme.spacing.item) {
            header(plan, label: label, expiresAt: signIn.expiresAt)
            HStack(alignment: .firstTextMidline, spacing: theme.spacing.md) {
                providerGlyph(signIn.cause, label: label)
                VStack(alignment: .leading, spacing: theme.spacing.item) {
                    switch model.meters(at: now) {
                    case let meters where !meters.isEmpty: ForEach(meters, id: \.window.id) { meter in gauge(meter.window, isFresh: meter.isFresh) }
                    default: model.usage?.balance.map { balance in balanceRow(balance, role: role) }
                    }
                    let notes = notes(for: signIn.cause)
                    ForEach(notes.enumerated(), id: \.offset) { _, note in
                        Text(verbatim: note).font(theme.typography.font(for: role)).foregroundStyle(theme.colors.secondary).fixedSize(horizontal: false, vertical: true)
                    }
                }.firstTextMidlineGuide(role: role).frame(maxWidth: .infinity, alignment: .leading)
            }
        }.contentShape(.interaction, .rect).contextMenu { actions }.accessibilityElement(children: .contain)
    }

    @ContentBuilder private var actions: some View {
        let store = menuBar.store
        let selection = model.isConnected(at: store.signInsCheckedAt) ? Binding(get: { model.isActive }, set: { _ in store.activate(model) }) : nil
        selection.map { Toggle(model.isActive ? "Active Account" : "Switch to This Account", isOn: $0).disabled(!store.accepts(.activate, for: model)) }
        Button(selection == nil ? "Sign In" : "Sign In Again") { store.signIn(model) }.disabled(!store.accepts(.signIn, for: model))
        Button("Check Usage Now") { store.checkUsage(model) }.disabled(!store.canCheckUsage(model))
        ReorderButtons(model.id)
        Divider()
        Button("Remove Account", role: .destructive, action: remove).disabled(!store.accepts(.remove, for: model))
        Divider()
        RelayMenuItems(menuBar: menuBar)
    }

    private func header(_ plan: String, label: Text, expiresAt: Date?) -> some View {
        HStack(spacing: theme.spacing.xs) {
            HStack(alignment: .firstTextBaseline, spacing: theme.spacing.xs) {
                HStack(alignment: .firstTextBaseline, spacing: theme.spacing.sm) {
                    Text(model.account.personLabel).textRole(.headline).truncationMode(.middle)
                    Text(plan).font(theme.typography.callout).foregroundStyle(theme.colors.secondary).layoutPriority(1)
                }.lineLimit(1).allowsTightening(true).accessibilityElement(children: .ignore).accessibilityLabel(label).accessibilityAddTraits(.isHeader).help(label)
                Spacer(minLength: 0)
                expiresAt.map { expiry in
                    let tooltip = Text("Sign-in expires \(expiry, format: .detail)")
                    return Text(expiry, format: .monthDay).font(theme.typography.caption).monospacedDigit().foregroundStyle(theme.colors.secondary).help(tooltip).accessibilityLabel(tooltip)
                }
            }
            Menu {
                actions
            } label: {
                Image(systemName: "ellipsis").accessibilityHidden(true)
            }.menuStyle(.button).menuIndicator(.hidden).buttonStyle(.surface).controlSize(.small).fixedSize().accessibilityLabel(Text("Actions for \(label)")).help("Account actions")
        }
    }

    private func notes(for signIn: SignInCause?) -> [String] {
        let parts: [String?] =
            switch (signIn, model.usage) {
            case (.expired(let expiry), _): [String(localized: "Sign-in expired \(expiry.formatted(.monthDay))", locale: locale)]
            case (.missing, _) where model.provider == .openAI && !model.isActive: [String(localized: "Sign in here to refresh this account", locale: locale)]
            case (.missing, _): [String(localized: "Signed out", locale: locale)]
            case (.ended, _): [String(localized: "Signed out by \(model.provider.tool)", locale: locale)]
            case (.otherAccount, _): [String(localized: "Signed in to another account", locale: locale)]
            case (nil, _) where model.failure?.operation == .activate: [model.failure?.cause.presentation]
            case (nil, nil): refreshNotes
            case (nil, let reading?): usageNotes(reading) + (model.usageIsStale || model.lastFailure?.operation == .refresh ? refreshNotes : [])
            }
        return parts.compactMap(\.self)
    }

    private var refreshNotes: [String?] {
        switch (model.running?.kind, model.lastFailure) {
        case (.refresh, _): return [String(localized: "Checking usage…", locale: locale)]
        case (_, let failure?) where failure.operation == .refresh:
            let error = failure.cause
            let reason = error.cause.is(\.usageUnavailable) ? String(localized: "No new data", locale: locale) : error.presentation
            let retry = model.pendingUsage.retry.flatMap { date in
                date > now ? String(localized: "Retry at \(date.formatted(Date.FormatStyle(locale: locale, timeZone: timeZone).hour().minute()))", locale: locale) : nil
            }
            return [reason, retry]
        default: return [model.usage == nil ? model.failure?.cause.presentation ?? String(localized: "Usage unavailable", locale: locale) : nil]
        }
    }

    private func usageNotes(_ reading: AccountUsage) -> [String?] {
        let stale = model.usageIsStale
        let block = reading.reportedRestriction?.label
        let previous = (stale ? block : nil) ?? reading.retainedRestriction?.label
        let spend = reading.unlimitedSpend.map {
            stale ? String(localized: "Last reported spend \($0.formattedAmount)", locale: locale) : String(localized: "Spent \($0.formattedAmount)", locale: locale)
        }
        let hasReading = block != nil || spend != nil || reading.balance != nil || reading.windows.contains(where: reading.isCurrent)
        let activity: [String?] = reading.balance?.activityNotes(in: locale) ?? []
        return [stale ? nil : block, previous.map { String(localized: "Last reported status was \($0)", locale: locale) }, spend] + activity + [
            stale || hasReading ? nil : String(localized: "Usage unavailable", locale: locale),
            reading.windows.allSatisfy(reading.isCurrent) ? nil : String(localized: "Previous meters shown", locale: locale),
            stale ? String(localized: "Last read \(reading.observedAt.formatted(.relative(presentation: .numeric, unitsStyle: .abbreviated).locale(locale)))", locale: locale) : nil
        ]
    }

    private func providerGlyph(_ signIn: SignInCause?, label: Text) -> some View {
        let store = menuBar.store
        let extent = metrics.minimumDimension
        let size = max(0, extent - 2 * metrics.padding.height)
        let progress: Text? =
            switch model.running?.kind {
            case .activate: Text("Switching accounts…")
            case .signIn: Text("Signing in…")
            case .refresh, .remove, nil: nil
            }
        return ZStack {
            switch (signIn, model.isActive) {
            case (nil, true):
                let title = Text("Active account")
                Glyph(model.provider.icon, size: size, label: title).foregroundStyle(theme.colors.accent).frame(width: extent, height: extent).help(title)
            case (nil, false), (.some, _):
                let (icon, title, isEnabled, act): (SymbolSource, Text, Bool, (AccountModel) -> Void) =
                    switch signIn {
                    case .some: (.system("person.crop.circle"), Text("Sign in"), store.accepts(.signIn, for: model), store.signIn)
                    case nil: (model.provider.icon, Text("Switch account"), store.accepts(.activate, for: model), { store.activate($0) })
                    }
                Button(action: { act(model) }) { Glyph(icon, size: size) }.buttonStyle(.surface).pointerStyle(isEnabled ? .link : nil).disabled(!isEnabled).accessibilityLabel(
                    Text("\(title) for \(label)")
                ).accessibilityValue(progress ?? Text(""), isEnabled: progress != nil).help(title)
            }
            progress.map { _ in ProgressView().controlSize(.mini).allowsHitTesting(false).accessibilityHidden(true) }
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

    private func gauge(_ window: RateLimitWindow, isFresh: Bool) -> some View {
        let (hasReset, readAt) = isFresh ? (window.hasReset(at: now), now) : (false, nil)
        let isCurrent = isFresh && !hasReset
        let tint = isCurrent ? UsageEntry.Meter.tint(for: window.fraction, accent: theme.colors.accent.swiftUIColor) : theme.colors.muted.swiftUIColor
        let reset: Text =
            switch (isFresh, window.resetsAt) {
            case (false, _): Text("Read \(window.observedAt, format: .relative(presentation: .named))")
            case (true, nil): Text("No reset scheduled")
            case (true, let time?): hasReset ? Text("Reset \(time, format: .detail)") : Text("Resets \(time, format: .detail)")
            }
        return Gauge(value: hasReset ? 0 : window.fraction) {
            Text(window.name).foregroundStyle(isCurrent ? theme.colors.primary : theme.colors.secondary).fixedSize(horizontal: false, vertical: true)
        } currentValueLabel: {
            Text(window.reading(at: readAt, in: locale, timeZone: timeZone)).foregroundStyle(isCurrent ? theme.colors.secondary : theme.colors.muted).fixedSize(horizontal: false, vertical: true)
                .layoutPriority(1)
        }.gaugeStyle(.meter(.init(tint: tint, freshness: isFresh ? .live : .previous))).frame(maxWidth: .infinity, alignment: .leading).help(reset).accessibilityHint(reset)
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
