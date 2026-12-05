import CasePathsCore
import ServiceManagement
import SwiftUI

// --- [OPERATIONS] ----------------------------------------------------------------------

extension AuthenticationPhase {
    var description: String {
        switch self {
            case .pending: "Waiting for browser sign-in"
            case .completing: "Completing sign-in"
            case .refused(.differentAccount(let email, .none)): "Signed-in account is not \(email)"
            case .refused(.differentAccount(let email, let actual?)): "Google signed in as \(actual). Choose \(email) to switch to that account."
            case .refused(.alreadyConnected(let email)): "\(email) is already connected"
            case .refused(.failure(let error)): error.localizedDescription
            case .cancelling: "Canceling sign-in"
        }
    }
}

// --- [VIEWS] ---------------------------------------------------------------------------

struct SettingsView: View {
    let store: AccountStore

    @AppStorage("settings.selection") private var savedSelection: SidebarItem = .general
    @State private var accountToRemove: AccountModel?

    var body: some View {
        NavigationSplitView {
            List(selection: Binding(get: { selection }, set: { savedSelection = $0 })) {
                Label("General", systemImage: "gearshape")
                    .tag(SidebarItem.general)

                Section("Accounts") {
                    ForEach(store.accounts, id: \.account.id) { model in
                        Label {
                            Text(model.account.identity.email)
                                .frame(maxWidth: .infinity, alignment: .leading)
                            if model.isActive {
                                Image(systemName: "checkmark")
                                    .foregroundStyle(.secondary)
                                    .accessibilityLabel("Active")
                                    .help("Active account")
                            }
                        } icon: {
                            Image(model.account.provider.symbol)
                        }
                        .accessibilityElement(children: .combine)
                        .tag(SidebarItem.account(model.account.id))
                        .contextMenu { AccountMenuItems(store: store, model: model) { accountToRemove = model } }
                    }
                    .onMove(perform: store.moveAccounts(from:to:))
                }
            }
            .listStyle(.sidebar)
            .safeAreaInset(edge: .bottom) {
                ControlGroup {
                    Menu {
                        ForEach(Provider.allCases, id: \.self) { provider in
                            Button {
                                store.addAccount(provider)
                            } label: {
                                Label(provider.name, image: provider.symbol)
                            }
                        }
                        Divider()
                        Button("Track Current Antigravity Account", systemImage: "arrow.clockwise", action: store.readAntigravityAccount)
                    } label: {
                        Label("Add Account", systemImage: "plus")
                    }
                    .menuIndicator(.hidden)
                    .disabled(!store.canAddAccount)
                    Button {
                        accountToRemove = selectedAccount
                    } label: {
                        Label(AccountRemovalAlert.title, systemImage: "minus")
                    }
                    .disabled(!AccountRemovalAlert.canRemove(selectedAccount, store: store))
                }
                .labelStyle(.iconOnly)
                .fixedSize()
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(8)
            }
            .navigationSplitViewColumnWidth(min: 220, ideal: 240, max: 280)
            .toolbar(removing: .sidebarToggle)
        } detail: {
            Group {
                if let selectedAccount {
                    AccountSettings(store: store, model: selectedAccount)
                } else {
                    GeneralSettings(store: store)
                }
            }
            .safeAreaInset(edge: .bottom) { antigravityStatus }
        }
        .frame(minWidth: 600, minHeight: 380)
        .sheet(item: Binding(get: { store.authentication }, set: { _ in })) { pending in
            SignInSheet(store: store, provider: pending.provider)
        }
        .modifier(AccountRemovalAlert(store: store, model: $accountToRemove))
        .onChange(of: store.authentication?.id) { previous, current in
            if current == nil, let previous, store.accounts.contains(where: { model in model.account.id == previous }) {
                savedSelection = .account(previous)
            }
        }
    }

    @ViewBuilder
    private var antigravityStatus: some View {
        if store.isReadingAntigravity || store.antigravityNotice != nil {
            HStack(spacing: 8) {
                if store.isReadingAntigravity {
                    ProgressView().controlSize(.small)
                    Text("Reading Antigravity usage…")
                } else if let notice = store.antigravityNotice {
                    Label(notice, systemImage: "exclamationmark.circle")
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .font(.callout)
            .foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(12)
            .background(.bar)
            .accessibilityElement(children: .combine)
        }
    }

    private var selectedAccount: AccountModel? {
        store.accounts.first { model in .account(model.account.id) == savedSelection }
    }

    private var selection: SidebarItem {
        selectedAccount.map { model in .account(model.account.id) } ?? .general
    }

    private enum SidebarItem: RawRepresentable, Hashable {
        case general
        case account(UUID)

        init?(rawValue: String) {
            switch (rawValue, UUID(uuidString: rawValue)) {
                case ("general", _): self = .general
                case (_, .some(let id)): self = .account(id)
                case (_, .none): return nil
            }
        }

        var rawValue: String {
            switch self {
                case .general: "general"
                case .account(let id): id.uuidString
            }
        }
    }
}

private struct AccountSettings: View {
    let store: AccountStore
    let model: AccountModel

    var body: some View {
        let isAntigravity = model.account.provider == .antigravity
        Form {
            if model.isConnected || model.isActive || !isAntigravity {
                Section {
                    LabeledContent("Active account") {
                        if model.isActive {
                            Label("Active", systemImage: "checkmark")
                                .foregroundStyle(.secondary)
                        }
                        if !model.isActive || isAntigravity {
                            let isActivating = model.running?.kind == .activate
                            Button {
                                store.activate(model.account.id)
                            } label: {
                                Text("Use Account").opacity(isActivating ? 0 : 1)
                            }
                            .disabled(!model.canActivate || (isAntigravity && !store.canAddAccount))
                            .overlay {
                                if isActivating { ProgressView().controlSize(.small) }
                            }
                        }
                    }
                }
            }

            Section {
                if !isAntigravity || !model.isConnected {
                    HStack {
                        switch model.signIn {
                            case .none: Button("Sign Out") { store.signOut(model.account.id) }
                            case .some:
                                Button("Sign In") { store.signIn(model.account.id) }
                                    .disabled(!store.canAddAccount)
                        }
                        Spacer()
                        if model.isBusy { ProgressView().controlSize(.small) }
                    }
                    .disabled(model.isBusy)
                }
                if isAntigravity {
                    Button("Refresh Current Account", action: store.refreshAntigravityAccount)
                        .help("Read usage for the account signed in to \(model.account.provider.tool)")
                        .disabled(!store.canAddAccount)
                }
            }
        }
        .formStyle(.grouped)
        .navigationTitle(model.account.identity.email)
        .navigationSubtitle(model.account.provider.name)
    }
}

private struct GeneralSettings: View {
    let store: AccountStore

    var body: some View {
        Form {
            Section {
                Toggle(
                    "Open at login",
                    isOn: Binding(
                        get: { [.enabled, .requiresApproval].contains(store.loginItem[case: \.success]) },
                        set: { enabled in
                            if enabled { store.registerLoginItem() } else { Task(name: "Unregister login item") { await store.unregisterLoginItem() } }
                        },
                    ),
                )
                if store.loginItem[case: \.success] == .requiresApproval {
                    Button("Open Login Items") { SMAppService.openSystemSettingsLoginItems() }
                }
            }
        }
        .formStyle(.grouped)
        .navigationTitle("General")
    }
}

private struct SignInSheet: View {
    let store: AccountStore
    let provider: Provider

    @State private var code: String = ""
    @FocusState private var isCodeFocused: Bool

    private var codeField: (title: LocalizedStringKey, prompt: LocalizedStringKey)? {
        switch provider {
            case .claude: ("Code", "Paste code if prompted")
            case .antigravity: ("Code or redirect URL", "Paste code or redirect URL")
            case .openAI: nil
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Label("Sign In to \(provider.name)", image: provider.symbol)
                .font(.title3.weight(.medium))
            if let pending = store.authentication {
                switch pending.phase {
                    case .refused:
                        Text(pending.phase.description)
                            .font(.callout)
                        Button("Done") { store.dismissAuthentication() }
                            .keyboardShortcut(.defaultAction)
                            .frame(maxWidth: .infinity, alignment: .trailing)
                    case .pending, .completing, .cancelling:
                        let accepting = pending.phase.is(\.pending)
                        let cancelling = pending.phase.is(\.cancelling)
                        HStack(spacing: 8) {
                            ProgressView().controlSize(.small)
                            Text(pending.phase.description)
                                .font(.callout)
                            Spacer()
                            Text(.durationOffset(to: pending.startedAt), format: .time(pattern: .minuteSecond))
                                .font(.caption)
                                .monospacedDigit()
                                .foregroundStyle(.secondary)
                        }
                        if provider == .antigravity {
                            if let existing = store.accounts.first(where: { model in model.account.id == pending.id }) {
                                Text("Choose \(existing.account.identity.email) on the Google sign-in page. Paste the code or redirect URL here.")
                                    .font(.callout)
                            } else {
                                Text("Choose a Google account in the browser. Paste the code or redirect URL here.")
                                    .font(.callout)
                            }
                        }
                        if let codeField {
                            TextField(codeField.title, text: $code, prompt: Text(codeField.prompt))
                                .focused($isCodeFocused)
                                .onSubmit { store.submitAuthenticationCode(code) }
                                .disabled(!accepting)
                        }
                        HStack {
                            Spacer()
                            Button("Cancel", role: .cancel) { store.cancelAuthentication() }
                                .keyboardShortcut(.cancelAction)
                                .disabled(cancelling)
                            if codeField != nil {
                                Button("Continue") { store.submitAuthenticationCode(code) }
                                    .keyboardShortcut(.defaultAction)
                                    .disabled(
                                        !accepting || code.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                                    )
                            }
                        }
                }
            }
        }
        .padding(24)
        .frame(width: 360)
        .interactiveDismissDisabled()
        .defaultFocus($isCodeFocused, true)
    }
}
