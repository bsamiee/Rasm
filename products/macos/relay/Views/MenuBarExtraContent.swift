import AppKit
import CasePathsCore
import Logging
import Processes
import Sparkle
import SwiftUI

// --- [VIEWS] ---------------------------------------------------------------------------

struct AccountRemovalAlert: ViewModifier {
    static let title: LocalizedStringKey = "Remove Account"

    let store: AccountStore
    @Binding var model: AccountModel?

    static func canRemove(_ model: AccountModel?, store: AccountStore) -> Bool {
        guard let model, !model.isBusy else { return false }
        return model.account.provider != .antigravity || (!store.isReadingAntigravity && store.authentication?.provider != .antigravity)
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
                Text("Relay will stop tracking usage for \(email).")
            } else if model.isActive {
                Text("Removal deletes \(email) credential and signs \(tool) out")
            } else {
                Text("Removal deletes \(email) credential")
            }
        }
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
    }
}

struct MenuBarExtraContent: View {
    let store: Result<AccountStore, ProcessFailure>?
    let updater: SPUUpdater

    @Environment(\.openWindow) private var openWindow: OpenWindowAction
    @Environment(\.dismiss) private var dismiss: DismissAction
    @State private var accountToRemove: AccountModel?
    @State private var canCheckForUpdates: Bool = false

    var body: some View {
        VStack(spacing: 8) {
            ScrollView {
                TimelineView(.everyMinute) { context in accounts(at: context.date) }
            }
            .contentMargins(.horizontal, 16, for: .scrollContent)
            .frame(maxHeight: 960)
            .fixedSize(horizontal: false, vertical: true)
            .scrollBounceBehavior(.basedOnSize)

            HStack {
                Spacer()
                Menu {
                    Button("Settings", action: showSettings)
                        .keyboardShortcut(",", modifiers: .command)
                    Button("Check for Updates…", action: updater.checkForUpdates)
                        .disabled(!canCheckForUpdates)
                    Divider()
                    Button("Quit Relay") { NSApplication.shared.terminate(nil) }
                        .keyboardShortcut("q", modifiers: .command)
                } label: {
                    Image(systemName: "gearshape")
                        .font(.body)
                }
                .menuIndicator(.hidden)
                .buttonStyle(.accessoryBar)
                .accessibilityLabel("Relay menu")
            }
            .padding(.horizontal, 16)
        }
        .padding(.vertical, 16)
        .frame(width: 384)
        .background { MenuBarExtraToolTips() }
        .onReceive(updater.publisher(for: \.canCheckForUpdates)) { canCheck in canCheckForUpdates = canCheck }
    }

    private func accounts(at now: Date) -> some View {
        Group {
            switch store {
                case .success(let store) where store.storageState != .loading:
                    VStack {
                        if store.accounts.isEmpty {
                            Button("Add Account", action: showSettings)
                                .disabled(!store.canAddAccount)
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 8)
                        } else {
                            AccountCards(store: store, now: now, showSettings: showSettings, accountToRemove: $accountToRemove)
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

    private func showSettings() {
        dismiss()
        openWindow(id: RelayApp.settingsWindow)
        Task(name: "Activate Relay") {
            let reopened = await Result {
                try await NSWorkspace.shared.openApplication(at: Bundle.main.bundleURL, configuration: NSWorkspace.OpenConfiguration())
            }
            if case .failure(let error) = reopened {
                Logger(label: String(reflecting: Self.self)).error("Relay activation failed", error: error)
            }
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
    let showSettings: () -> Void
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
                AccountCard(model: model, store: store, now: now, showSettings: showSettings, remove: { accountToRemove = model })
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
    let showSettings: () -> Void
    let remove: () -> Void

    private var note: String? {
        let expired = model.usage.usage?.signInExpiresAt.flatMap { expiry in expiry <= now ? expiry : nil }
        let parts: [String?] =
            switch (model.signIn, model.usage.usage, expired) {
                case (_, _, .some(let expiry)), (.expired(let expiry), _, .none): ["Sign-in expired \(expiry.formatted(.monthDay))"]
                case (.missing, _, .none): ["Sign in required"]
                case (.ended, _, .none): ["Login ended by \(model.account.provider.tool)"]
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
        let isAntigravity = model.account.provider == .antigravity
        let canActivate = model.canActivate && (!isAntigravity || store.canAddAccount)
        let help: LocalizedStringKey =
            switch (model.isActive, isAntigravity) {
                case (true, _): "Active account"
                case (false, true): "Switch account with Google sign-in"
                case (false, false): "Switch account"
            }
        return Button {
            guard !model.isActive, canActivate else { return }
            store.activate(model.account.id)
            if isAntigravity { showSettings() }
        } label: {
            Image(model.account.provider.symbol)
        }
        .buttonStyle(.accessoryBar)
        .foregroundStyle(model.isActive ? AnyShapeStyle(Color.accentColor) : AnyShapeStyle(.secondary))
        .disabled(!model.isActive && !canActivate)
        .overlay(alignment: .center) {
            if model.running?.kind == .activate { ProgressView().controlSize(.mini) }
        }
        .accessibilityLabel(model.account.provider.name)
        .accessibilityAddTraits(model.isActive ? .isSelected : [])
        .help(Text(help))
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
