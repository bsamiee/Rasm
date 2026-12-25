internal import AppKit
internal import AsyncAlgorithms
internal import CasePathsCore
internal import Concurrency
internal import Encoding
internal import Files
internal import Foundation
internal import Host
internal import Hosting
internal import Interface
internal import Logging
internal import Network
internal import Observation
internal import Processes
internal import ServiceLifecycle
internal import ServiceManagement
internal import Subprocess
internal import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

@MainActor @Observable final class MenuBar: Service {
    static let defaultsKeys = (opensAtLogin: "login.open", limitAlert: "usage.alert")

    let store: AccountStore
    private(set) var isPresented = false
    private(set) var opensAtLogin: Bool
    private(set) var loginStatus: SMAppService.Status
    private let limitAlert: Double

    init(store: AccountStore, opensAtLogin: Bool = true, loginStatus: SMAppService.Status = .notRegistered, limitAlert: Double = 0.95) {
        (self.store, self.opensAtLogin, self.loginStatus, self.limitAlert) = (store, opensAtLogin, loginStatus, limitAlert)
    }

    private var highestUse: (account: AccountModel, fraction: Double)? {
        store.accounts.filter { model in model.isActive && model.usage != nil && !model.usageIsStale }.map { model in (account: model, fraction: model.usedFraction(at: store.signInsCheckedAt)) }.max {
            lhs, rhs in lhs.fraction < rhs.fraction
        }
    }

    var status: (needsAttention: Bool, reading: LocalizedStringResource?) {
        let highest = highestUse
        let needsSignIn = store.accounts.contains { model in model.signInPresentation(at: store.signInsCheckedAt).cause != nil }
        let reading = highest.map { account, fraction in LocalizedStringResource("\(account.provider.name) \(fraction.formatted(.percent.rounded(rule: .down).precision(.fractionLength(0)))) used") }
        switch (store.phase.is(\.unavailable), needsSignIn || store.signIn?.phase.is(\.refused) == true, (highest?.fraction ?? 0) >= limitAlert) {
        case (true, _, _): return (true, "Relay could not start")
        case (false, true, _): return (true, "Sign-in required")
        case (false, false, let isNearLimit): return (isNearLimit, reading)
        }
    }

    // --- [LIFECYCLE]

    func run() async {
        let session = StatusItemSession(
            autosaveName: AppIdentity.current.identifier,
            presentation: { [self] in
                let status = status
                return StatusItemPresentation(
                    artwork: .glyph(.init(artwork: .resource(.mark), hasStatusDot: status.needsAttention)), label: "Relay", help: status.reading, accessibilityValue: status.reading)
            }, menu: { RelayMenuItems(menuBar: self) }, content: { MenuBarExtraContent(menuBar: self) })
        NSApplication.shared.unhideWithoutActivation()
        session.install()
        defer { session.tearDownSession() }
        await withDiscardingTaskGroup { group in
            let clockChanges = NotificationCenter.default.signals(of: Date.self, for: .systemClockDidChange)
            group.addTask(name: "Clock changes") { await clockChanges.cancelOnGracefulShutdown().forEach { _ in await self.store.reschedule() } }
            let accounts = Task(name: "Accounts") { await store.run(clients: Self.clients, conditions: RefreshSchedule.Conditions.changes()) }
            await Observations { session.isPresented }.removeDuplicates().cancelOnGracefulShutdown().forEach { isPresented in
                self.isPresented = isPresented
                loginStatus = LaunchdService.mainApp.status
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

    // --- [LOGIN_ITEM]

    func openAtLogin(_ isWanted: Bool) async {
        let item = LaunchdService.mainApp
        do throws(HostingError) {
            switch (isWanted, item.status) {
            case (true, .enabled), (false, .notRegistered), (false, .notFound): break
            case (true, .requiresApproval): LaunchdService.openSettings()
            case (true, _): try await item.register()
            case (false, _): try await item.unregister()
            }
            loginStatus = item.status
            opensAtLogin = [.enabled, .requiresApproval].contains(loginStatus)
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
        return combineLatest(chain([()].async.map { _ in CGDisplayIsAsleep(CGMainDisplayID()) == 0 }, displays), NWPathMonitor(), chain([()].async, power)).map { isAwake, path, _ in
            Self(displayIsAwake: isAwake, networkIsReachable: path.status != .unsatisfied, savesEnergy: path.isConstrained || path.isExpensive || ProcessInfo.processInfo.isLowPowerModeEnabled)
        }.removeDuplicates()
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

public func runRelay() -> Never {
    let keys = MenuBar.defaultsKeys
    let (opensAtLogin, limitAlert) = (UserDefaults.standard.object(forKey: keys.opensAtLogin) as? Bool ?? true, UserDefaults.standard.object(forKey: keys.limitAlert) as? Double ?? 0.95)
    var app = AppLifecycle(scopes: [MenuBar.self]) {
        [MenuBar(store: AccountStore(state: AppIdentity.current.state), opensAtLogin: opensAtLogin, loginStatus: LaunchdService.mainApp.status, limitAlert: limitAlert)]
    }
    app.loginItems = { _ in opensAtLogin ? [.mainApp] : [] }
    app.observability = .process(logging: .init(file: .init(age: .seconds(45 * 86_400))))
    app.main()
}
