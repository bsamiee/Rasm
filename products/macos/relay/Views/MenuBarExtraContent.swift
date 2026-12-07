import AppKit
import CasePathsCore
import Processes
import SwiftUI

// --- [VIEWS] ---------------------------------------------------------------------------

struct AccountRemovalAlert: ViewModifier {
    static let title: LocalizedStringKey = "Remove Account"

    let store: AccountStore
    @Binding var model: AccountModel?

    static func canRemove(_ model: AccountModel?, store: AccountStore) -> Bool {
        guard let model, !model.isBusy else { return false }
        return model.account.provider != .antigravity || (!store.isReadingAntigravity && store.signingIn != .antigravity)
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
        VStack(spacing: 8) {
            ScrollView {
                TimelineView(.everyMinute) { context in accounts(at: context.date) }
            }
            .contentMargins(.horizontal, 16, for: .scrollContent)
            .frame(maxHeight: 960)
            .fixedSize(horizontal: false, vertical: true)
            .scrollBounceBehavior(.basedOnSize)

            if let store = store?[case: \.success] { StatusRow(store: store) }
        }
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
        .padding(.horizontal, 16)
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
    private struct Drag {
        let id: UUID
        let source: Int
        let destination: Int
        let distance: CGFloat
        let stride: CGFloat

        func offset(at index: Int) -> CGFloat {
            switch index {
                case source: distance
                case _ where source < index && index < destination: -stride
                case _ where destination <= index && index < source: stride
                default: 0
            }
        }
    }

    let store: AccountStore
    let now: Date
    @Binding var accountToRemove: AccountModel?

    @Environment(\.accessibilityReduceMotion) private var reduceMotion: Bool
    @Namespace private var coordinates
    @GestureState private var drag: Drag?
    @State private var frames: [UUID: CGRect] = [:]
    @State private var viewport: CGRect = .null

    private let spacing: CGFloat = 24
    private var motion: Animation? { reduceMotion ? nil : .smooth(duration: 0.14) }

    var body: some View {
        VStack(spacing: spacing) {
            ForEach(store.accounts.enumerated(), id: \.element.account.id) { index, model in
                let id = model.account.id
                let lifted = drag?.id == id
                let displacement = drag?.offset(at: index) ?? 0
                AccountCard(model: model, store: store, now: now, remove: { accountToRemove = model })
                    .background {
                        if lifted {
                            RoundedRectangle(cornerRadius: 8)
                                .fill(Color(nsColor: .windowBackgroundColor))
                                .padding(-6)
                                .transition(.identity)
                        }
                    }
                    .compositingGroup()
                    .offset(y: displacement)
                    .animation(lifted ? nil : motion, value: lifted ? 0 : displacement)
                    .onGeometryChange(for: CGRect.self) { [coordinates] proxy in
                        proxy.frame(in: .named(coordinates))
                    } action: { frame in
                        frames[id] = frame
                    }
                    .gesture(reorder(id), isEnabled: store.accounts.count > 1)
                    .zIndex(lifted ? 1 : 0)
            }
        }
        .coordinateSpace(.named(coordinates))
        .onGeometryChange(for: CGRect.self) { proxy in
            proxy.bounds(of: .scrollView(axis: .vertical)) ?? .null
        } action: { frame in
            viewport = frame
        }
    }

    private func reorder(_ id: UUID) -> some Gesture {
        DragGesture(minimumDistance: 3, coordinateSpace: .named(coordinates))
            .updating($drag) { value, drag, transaction in
                transaction.animation = nil
                drag = placement(of: id, distance: value.translation.height)
            }
            .onEnded { value in
                guard viewport.contains(value.location), let moved = placement(of: id, distance: value.translation.height),
                    moved.destination != moved.source, moved.destination != moved.source + 1
                else { return }
                withAnimation(motion) {
                    store.moveAccounts(from: [moved.source], to: moved.destination)
                }
            }
    }

    private func placement(of id: UUID, distance: CGFloat) -> Drag? {
        guard let frame = frames[id], let source = store.accounts.firstIndex(where: { model in model.account.id == id }) else { return nil }
        let center = frame.midY + distance
        let destination = store.accounts.firstIndex { model in frames[model.account.id].map { frame in center < frame.midY } ?? false } ?? store.accounts.endIndex
        return Drag(id: id, source: source, destination: destination, distance: distance, stride: frame.height + spacing)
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
        let (help, action): (LocalizedStringKey, (@MainActor () -> Void)?) =
            switch (requiresSignIn, model.isActive, model.account.provider) {
                case (true, _, _): ("Sign in", store.canSignIn(model) ? signIn : nil)
                case (false, true, _): ("Active account", {})
                case (false, false, .antigravity): ("Switch account with Google sign-in", store.canActivate(model) ? activate : nil)
                case (false, false, .claude), (false, false, .openAI): ("Switch account", store.canActivate(model) ? activate : nil)
            }
        return Button {
            action?()
        } label: {
            if requiresSignIn {
                Image(systemName: "person.crop.circle").imageScale(.large)
            } else {
                Image(model.account.provider.symbol)
            }
        }
        .buttonStyle(.accessoryBar)
        .foregroundStyle(model.isActive ? AnyShapeStyle(Color.accentColor) : AnyShapeStyle(.secondary))
        .disabled(action == nil)
        .overlay(alignment: .center) {
            if let kind = model.running?.kind, [.activate, .signIn].contains(kind) { ProgressView().controlSize(.mini) }
        }
        .accessibilityLabel(model.account.provider.name)
        .accessibilityAddTraits(model.isActive ? .isSelected : [])
        .help(Text(help))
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
