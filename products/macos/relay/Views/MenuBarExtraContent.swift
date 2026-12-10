import AppKit
import CasePathsCore
import DeveloperToolsSupport
import Foundation
import Interaction
import Interface
import OrderedCollections
import Overlays
import Processes
import SwiftUI
import Windowing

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

nonisolated extension FormatStyle where Self == Date.FormatStyle {
    static var monthDay: Self { .dateTime.month(.abbreviated).day() }
    static var detail: Self { .dateTime.weekday(.wide).month().day().hour().minute() }
}

// --- [VIEWS] ---------------------------------------------------------------------------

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
        Button("Remove Account", role: .destructive, action: remove)
            .disabled(!store.canRemove(model))
        Divider()
        RelayMenuItems(store: store)
    }
}

struct MenuBarExtraContent: View {
    let store: Result<AccountStore, ProcessError>?
    let overlays: OverlayController?

    init(store: Result<AccountStore, ProcessError>?, overlays: OverlayController? = nil) {
        self.store = store
        self.overlays = overlays
    }

    var body: some View {
        let activeStore = store?[case: \.success]
        OverlayCanvas(controller: overlays) {
            FittedScrollPanel(maximumHeight: 960, spacing: 8) {
                ActivityTimelineView(.everyMinute) { context in
                    accounts(at: context.date)
                }
                .padding(.horizontal, 16)
            } footer: {
                if let activeStore {
                    StatusRow(store: activeStore)
                        .padding(.horizontal, 16)
                }
            }
            .padding(.vertical, 16)
            .frame(width: 384)
            .contentShape(.interaction, .rect)
            .contextMenu { RelayMenuItems(store: activeStore) }
        }
    }

    private func accounts(at now: Date) -> some View {
        Group {
            switch store {
                case .success(let store) where store.storageState != .loading:
                    if store.accounts.isEmpty {
                        AddAccountMenu(store: store)
                            .fixedSize()
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 8)
                    } else {
                        AccountCards(accounts: store.accounts, store: store, now: now)
                    }
                case .success, .none:
                    ProgressView().controlSize(.small)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 8)
                case .failure(let error):
                    ContentUnavailableView("Relay Could Not Start", systemImage: "exclamationmark.triangle", description: Text(error.localizedDescription))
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

struct AccountCards: View {
    @Environment(OverlayController.self) private var overlays: OverlayController?

    let accounts: [AccountModel]
    let store: AccountStore
    let now: Date

    var body: some View {
        VStack(spacing: 24) {
            ForEach(accounts, id: \.account.id) { model in
                AccountCard(model: model, store: store, now: now, remove: { confirmRemoval(of: model) })
            }
            .reorderable()
        }
        .alignedColumnGroup()
        .reorderContainer(for: AccountModel.self, itemID: \.account.id, isEnabled: accounts.count > 1) { difference in
            guard let move = difference.move(in: accounts.map(\.account.id)) else { return }
            store.moveAccounts(from: move.from, to: move.to)
        }
    }

    private func confirmRemoval(of model: AccountModel) {
        guard store.canRemove(model), let overlays else { return }
        let configuration = OverlayConfirmConfiguration(
            "Remove Account",
            message: removalMessage(for: model),
            confirmLabel: "Remove Account",
            cancelLabel: "Cancel",
            isDestructive: true,
        )
        Task(name: "Confirm Account Removal") {
            if case .success(true) = await Result(catching: { () async throws(CancellationError) in
                try await overlays.confirm(configuration)
            }) {
                store.remove(model.account.id)
            }
        }
    }

    private func removalMessage(for model: AccountModel) -> LocalizedStringResource {
        let email = model.account.identity.email
        let tool = model.account.provider.tool
        return switch (model.account.provider, model.isActive) {
            case (.antigravity, _): "Relay stops tracking \(email)."
            case (.claude, true), (.openAI, true): "Relay deletes the credential for \(email) and signs \(tool) out."
            case (.claude, false), (.openAI, false): "Relay deletes the credential for \(email)."
        }
    }
}

struct AccountCard: View {
    @Environment(\.controlSize) private var controlSize
    @Environment(\.fontResolutionContext) private var fontResolutionContext

    let model: AccountModel
    let store: AccountStore
    let now: Date
    let remove: () -> Void

    private var metrics: (glyphExtent: CGFloat, firstLineFont: Font) {
        switch controlSize {
            case .mini: (20, .caption)
            case .small: (24, .caption)
            case .regular: (28, .subheadline)
            case .large: (32, .body)
            case .extraLarge: (36, .body)
            @unknown default: (28, .subheadline)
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
        let cardMetrics = metrics
        let capHeight = VerticalTextMetrics.capHeight(of: cardMetrics.firstLineFont, in: fontResolutionContext)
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
            HStack(alignment: .firstTextMidline, spacing: 12) {
                providerGlyph(extent: cardMetrics.glyphExtent)
                VStack(alignment: .leading, spacing: 8) {
                    gauges
                    if let note {
                        Text(note)
                            .font(cardMetrics.firstLineFont)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .alignedColumn(1, alignment: .leading, sizing: .flexible)
                .firstTextMidlineGuide(capHeight: capHeight)
            }
        }
        .contentShape(.interaction, .rect)
        .contextMenu { AccountMenuItems(store: store, model: model, remove: remove) }
    }

    private func providerGlyph(extent: CGFloat) -> some View {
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
        .foregroundStyle(model.isActive ? AnyShapeStyle(Color.accentColor) : AnyShapeStyle(.secondary))
        .frame(width: extent, height: extent, alignment: .center)
        .alignedColumn(0, alignment: .center, sizing: .fit)
        .overlay(alignment: .center) {
            if let kind = model.running?.kind, [.activate, .signIn].contains(kind) { ProgressView().controlSize(.mini) }
        }
    }

    @ViewBuilder
    private var gauges: some View {
        if let usage = model.usage.usage, !usage.windows.isEmpty {
            let isCurrent = model.usage.is(\.current)
            Grid(alignment: .leading, horizontalSpacing: 0, verticalSpacing: 8) {
                ForEach(usage.windows.values, id: \.kind) { window in
                    GridRow {
                        let reading = window.reading(at: now)
                        let detail = window.resetsAt.map { reset in reset.formatted(.detail) } ?? "No reset"
                        let hasReset = window.hasReset(at: now)
                        let activeReading = isCurrent && !hasReset
                        let fraction = hasReset ? 0 : window.fraction
                        ProgressView(value: fraction) {
                            Text(window.kind.name)
                                .lineLimit(1)
                                .foregroundStyle(activeReading ? .primary : .secondary)
                        } currentValueLabel: {
                            Text(reading)
                                .lineLimit(1)
                                .foregroundStyle(activeReading ? .secondary : .tertiary)
                                .layoutPriority(1)
                        }
                        .progressViewStyle(.meter)
                        .saturation(activeReading ? 1 : 0)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .help(detail)
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}
