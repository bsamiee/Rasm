internal import AppKit
internal import Applications
internal import AsyncAlgorithms
internal import CasePathsCore
internal import Concurrency
internal import Foundation
internal import Hosting
internal import Interface
internal import Logging
internal import Observation
internal import Processes
internal import ServiceLifecycle
internal import Subprocess
internal import SwiftUI

// --- [COMPOSITION] ---------------------------------------------------------------------

public enum RelayApp {
    public static func main() -> Never {
        AppLifecycle.main(
            scopes: [Self.self], registering: { _ in [.mainApp] }, observability: .process(logRetention: .seconds(45 * 86_400)), services: { [MenuBar()] })
    }
}

// --- [SERVICES] ------------------------------------------------------------------------

@MainActor @Observable private final class MenuBar: Service {
    private var store: Result<AccountStore, ProcessError>?
    private var isPresented = false
    private var signInObservedAt = Date.now

    private var requiresAttention: Bool {
        switch store {
        case .failure: true
        case .success(let accounts):
            switch accounts.storageState {
            case .unavailable: true
            case .available, .loading:
                accounts.antigravityNotice != nil || accounts.authentication?.phase.is(\.refused) == true || accounts.accounts.contains { $0.signInPresentation(at: signInObservedAt).cause != nil }
            }
        case nil: false
        }
    }

    func run() async {
        let session = StatusItemSession(
            autosaveName: AppIdentity.current.identifier,
            presentation: { [self] in
                let attention = requiresAttention
                return StatusItemPresentation(artwork: .glyph(.init(resource: .mark, hasStatusDot: attention)), accessibilityValue: attention ? "Attention required" : nil)
            },
            menu: { RelayMenuItems(store: { [self] in store?[case: \.success] }) },
            content: { MenuBarExtraContent(store: { [self] in store }, isPresented: { [self] in isPresented }, signInObservedAt: { [self] in signInObservedAt }) })
        NSApplication.shared.unhideWithoutActivation()
        session.install(accessibilityLabel: "Relay")
        defer { session.tearDownSession() }
        let result = await Result { () async throws(ProcessError) in try await Subprocess.Environment.loginShell(within: .seconds(5), as: AccountStore.init(environment:)) }
        store = result
        switch result {
        case .failure(let error): Logger(label: String(reflecting: Self.self)).error("Login shell environment read failed", error: error)
        case .success(let accounts): accounts.start()
        }
        await withDiscardingTaskGroup { group in
            switch result {
            case .success(let accounts): group.addTask(name: "Relay sign-in expiry") { await self.observeSignInExpiry(in: accounts) }
            case .failure: break
            }
            await Observations { session.isPresented }.removeDuplicates().cancelOnGracefulShutdown().forEach { visible in
                isPresented = visible
                result[case: \.success]?.setMenuBarExtraVisible(visible)
            }
        }
        await withTaskCancellationShield { await result[case: \.success]?.stop() }
    }

    private func observeSignInExpiry(in accounts: AccountStore) async {
        let changes = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let center = NotificationCenter.default
        let workspace = NSWorkspace.shared
        let clockChange = center.addObserver(of: Date.self, for: .systemClockDidChange) { _ in changes.continuation.yield() }
        let wake = workspace.notificationCenter.addObserver(of: workspace, for: .didWake) { _ in changes.continuation.yield() }
        var timer: Timer?
        defer {
            timer?.invalidate()
            center.removeObserver(clockChange)
            workspace.notificationCenter.removeObserver(wake)
        }
        let expiries = Observations { Set(accounts.accounts.lazy.compactMap(\.knownSignInExpiry)) }.removeDuplicates()
        await merge(expiries.map { _ in () }, changes.stream).cancelOnGracefulShutdown().forEach { _ in
            timer?.invalidate()
            let now = Date.now
            signInObservedAt = now
            timer = accounts.accounts.lazy.compactMap { $0.signInPresentation(at: now).expiresAt }.min().map { expiry in
                let next = Timer(fire: expiry, interval: 0, repeats: false) { _ in changes.continuation.yield() }
                RunLoop.main.add(next, forMode: .common)
                RunLoop.main.add(next, forMode: .eventTracking)
                return next
            }
        }
    }
}
