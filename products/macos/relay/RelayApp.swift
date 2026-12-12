internal import AppKit
internal import Concurrency
internal import Applications
internal import AsyncAlgorithms
internal import CasePathsCore
internal import Encoding
internal import Foundation
internal import Logging
internal import Observation
internal import Processes
internal import ServiceLifecycle
internal import Subprocess
internal import SwiftUI
internal import Hosting
internal import Interface

// --- [COMPOSITION] ---------------------------------------------------------------------

public enum RelayApp {
    public static func main() -> Never {
        AppLifecycle.main(scopes: [Self.self], registering: { _ in [.mainApp] }, observability: .process(logRetention: .seconds(45 * 86_400))) { [MenuBar()] }
    }
}

// --- [SERVICES] ------------------------------------------------------------------------

@MainActor @Observable private final class MenuBar: Service {
    private var store: Result<AccountStore, DomainError<ProcessReason>>?

    private var requiresAttention: Bool {
        switch store {
        case .failure: true
        case .success(let accounts):
            switch accounts.storageState {
            case .unavailable: true
            case .available, .loading: accounts.antigravityNotice != nil || accounts.authentication?.phase.is(\.refused) == true || accounts.accounts.contains { !$0.isConnected }
            }
        case nil: false
        }
    }

    func run() async {
        let session = StatusItemSession(
            autosaveName: AppIdentity.current.identifier,
            glyph: { [self] in StatusItemGlyphSpec(resource: .mark, hasStatusDot: requiresAttention) },
            menu: { RelayMenuItems(store: { [self] in store?[case: \.success] }) }
        ) { MenuBarExtraContent(store: { [self] in store }) }
        NSApplication.shared.unhideWithoutActivation()
        session.install(accessibilityTitle: "Relay")
        defer { session.tearDownSession() }
        let result = await Result { () async throws(DomainError<ProcessReason>) in
            try await Subprocess.Environment.loginShell(within: .seconds(5), as: AccountStore.init(environment:))
        }
        store = result
        switch result {
        case .failure(let error): Logger(label: String(reflecting: Self.self)).error("Login shell environment read failed", error: error)
        case .success(let accounts): accounts.start()
        }
        await Observations { session.isPresented }.removeDuplicates().cancelOnGracefulShutdown().forEach { visible in
            result[case: \.success]?.setMenuBarExtraVisible(visible)
        }
        await withTaskCancellationShield { await result[case: \.success]?.stop() }
    }
}
