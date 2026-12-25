internal import AppKit
internal import AsyncAlgorithms
internal import CasePathsCore
internal import Concurrency
internal import Foundation
internal import Host
internal import Hosting
internal import Interface
internal import Logging
internal import Network
internal import Observation
internal import Processes
internal import ServiceLifecycle
internal import Subprocess
internal import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

@Observable final class MenuBar: Service {
    static let defaultsKeys = (opensAtLogin: "login.open", limitAlert: "usage.alert")

    let store: AccountStore
    private(set) var isPresented = false
    private(set) var signInObservedAt = Date.now
    private(set) var opensAtLogin: Bool
    private let limitAlert: Double

    init(store: AccountStore, opensAtLogin: Bool = true, limitAlert: Double = 0.95) { (self.store, self.opensAtLogin, self.limitAlert) = (store, opensAtLogin, limitAlert) }

    var requiresAttention: Bool {
        store.phase.is(\.unavailable) || store.signIn?.phase.is(\.refused) == true
            || store.accounts.contains { model in model.signInPresentation(at: signInObservedAt).cause != nil || model.isActive && model.usedFraction(at: signInObservedAt) >= limitAlert }
    }

    // --- [LIFECYCLE]

    func run() async {
        let session = StatusItemSession(
            autosaveName: AppIdentity.current.identifier,
            presentation: { [self] in
                let attention = requiresAttention
                return StatusItemPresentation(artwork: .glyph(.init(artwork: .resource(.mark), hasStatusDot: attention)), accessibilityValue: attention ? "Attention required" : nil)
            }, menu: { RelayMenuItems(menuBar: self) }, content: { MenuBarExtraContent(menuBar: self) })
        NSApplication.shared.unhideWithoutActivation()
        session.install(accessibilityLabel: "Relay")
        defer { session.tearDownSession() }
        await withDiscardingTaskGroup { group in
            group.addTask(name: "Sign-in expiry") { await self.observeSignInExpiry() }
            let accounts = Task(name: "Accounts") { await store.run(clients: Self.clients, conditions: RefreshSchedule.Conditions.changes()) }
            await Observations { session.isPresented }.removeDuplicates().cancelOnGracefulShutdown().forEach { isPresented in
                self.isPresented = isPresented
                (isPresented ? store.menuOpened : store.menuClosed)()
            }
            accounts.cancel()
            await accounts.value
        }
    }

    private static func clients() async throws(AccountError) -> [any ProviderClient] {
        let environment = try await AccountError.catching { try await Subprocess.Environment.loginShell(within: .seconds(5)) }
        let locations = FileLocations(state: AppIdentity.current.state, environment: environment)
        return [
            ClaudeClient(locations: locations, environment: environment), CodexClient(locations: locations, environment: environment),
            AntigravityClient(locations: locations, environment: environment), ColabClient(locations: locations, environment: environment)
        ]
    }

    private func observeSignInExpiry() async {
        let clockChanges = NotificationCenter.default.stream { center, changed in [center.addObserver(of: Date.self, for: .systemClockDidChange) { _ in changed.yield() }] }
        let expiries = Observations { self.store.accounts.compactMap(\.knownSignInExpiry).sorted() }.removeDuplicates()
        await combineLatest(expiries, chain([()].async, clockChanges)).flatMapLatest { expiries, _ in
            let now = ContinuousClock.now
            let ends = expiries.map { expiry in now + .seconds(expiry.timeIntervalSinceNow) }.filter { end in end > now }
            return ([now] + ends).async.compactMap { end in try? await ContinuousClock().sleep(until: end) }
        }.cancelOnGracefulShutdown().forEach { _ in signInObservedAt = .now }
    }

    // --- [LOGIN_ITEM]

    func toggleLoginItem() async {
        let item = LaunchdService.mainApp
        do throws(HostingError) {
            switch item.status {
            case .enabled: try await item.unregister()
            default: try await item.register()
            }
            opensAtLogin = item.status == .enabled
            UserDefaults.standard.set(opensAtLogin, forKey: Self.defaultsKeys.opensAtLogin)
        } catch { Logger(label: String(reflecting: Self.self)).error("login item change refused", error: error) }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

nonisolated extension RefreshSchedule.Conditions {
    static func changes() -> some AsyncSequence<Self, Never> & Sendable {
        let workspace = NSWorkspace.shared
        let displays = merge(
            workspace.notificationCenter.messages(of: workspace, for: .screensDidSleep).map { _ in false }, workspace.notificationCenter.messages(of: workspace, for: .screensDidWake).map { _ in true }
        )
        let power = NotificationCenter.default.messages(of: ProcessInfo.self, for: .powerStateDidChange).map { _ in () }
        return combineLatest(chain([CGDisplayIsAsleep(CGMainDisplayID()) == 0].async, displays), NWPathMonitor(), chain([()].async, power)).map { isAwake, path, _ in
            Self(displayIsAwake: isAwake, networkIsReachable: path.status != .unsatisfied, savesEnergy: path.isConstrained || path.isExpensive || ProcessInfo.processInfo.isLowPowerModeEnabled)
        }.removeDuplicates()
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

public func runRelay() -> Never {
    let keys = MenuBar.defaultsKeys
    let (opensAtLogin, limitAlert) = (UserDefaults.standard.object(forKey: keys.opensAtLogin) as? Bool ?? true, UserDefaults.standard.object(forKey: keys.limitAlert) as? Double ?? 0.95)
    AppLifecycle.main(
        scopes: [MenuBar.self], registering: { _ in opensAtLogin ? [.mainApp] : [] }, observability: .process(logRetention: .seconds(45 * 86_400)),
        { [MenuBar(store: AccountStore(state: AppIdentity.current.state), opensAtLogin: opensAtLogin, limitAlert: limitAlert)] })
}
