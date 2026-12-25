internal import AppIntents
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
internal import RelayWidget
internal import ServiceLifecycle
internal import ServiceManagement
internal import Subprocess
internal import SwiftUI
internal import UserNotifications

// --- [TYPES] ---------------------------------------------------------------------------

@MainActor @Observable final class MenuBar: Service {
    static let defaultsKeys = (opensAtLogin: "login.open", limitAlert: "usage.alert", provider: "provider")

    let store: AccountStore
    private(set) var opensAtLogin: Bool
    private(set) var loginStatus: SMAppService.Status
    private let limitAlert: Double
    private let notifications: NotificationDelivery?
    private let widgets: UsageFile?

    init(
        store: AccountStore, opensAtLogin: Bool = true, loginStatus: SMAppService.Status = .notRegistered, limitAlert: Double = UsageLevel.critical.rawValue,
        notifications: NotificationDelivery? = nil, widgets: UsageFile? = nil
    ) { (self.store, self.opensAtLogin, self.loginStatus, self.limitAlert, self.notifications, self.widgets) = (store, opensAtLogin, loginStatus, limitAlert, notifications, widgets) }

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
        let panel = SurfacePanel(profile: .menuBar, transitionConfiguration: .instant) { MenuBarExtraContent(menuBar: self) }
        let session = StatusItemSession(
            autosaveName: AppIdentity.current.identifier, opening: .panel(panel), contextMenu: NSHostingMenu(rootView: RelayMenuItems(menuBar: self)),
            describing: { [self] in StatusItemDescription(name: "Relay", value: status.reading, help: status.reading) },
            label: { [self] in StatusItemGlyph(hasStatusDot: status.needsAttention) { Image(.mark).resizable().scaledToFit() } })
        NSApplication.shared.unhideWithoutActivation()
        session.install()
        defer { session.tearDownSession() }
        unsafe AppDependencyManager.shared.add(dependency: self.store)
        unsafe AppDependencyManager.shared.add(dependency: UsagePresenter { session.isPresented = true })
        switch notifications {
        case .some:
            let action = UNNotificationAction(identifier: "switch", title: "Switch to This Account")
            UNUserNotificationCenter.current().setNotificationCategories([UNNotificationCategory(identifier: action.identifier, actions: [action], intentIdentifiers: [])])
        case nil: ()
        }
        let signIns = Observations { [self] in panel.isPresented ? [] : [store.signIn.flatMap(AccountNotice.init(signIn:))].compactMap(\.self) }.removeDuplicates()
        let resets = Observations { [store] in store.resetNotices }.removeDuplicates()
        let usage = Observations { [store] in store.phase.is(\.ready) && !store.accounts.contains { model in model.running?.kind == .refresh } ? UsageEntry.changes(of: store.accounts) : nil }
        let names = Observations { [store] in store.accounts.map(\.account.identifyingName) }.removeDuplicates()
        await withDiscardingTaskGroup { group in
            let clockChanges = NotificationCenter.default.signals(of: Date.self, for: .systemClockDidChange)
            group.addTask(name: "Clock changes") { await clockChanges.cancelOnGracefulShutdown().forEach { _ in await self.store.reschedule() } }
            group.addTask(name: "Sign-in notices") { await signIns.cancelOnGracefulShutdown().forEach { notices in await self.deliver(notices, in: "sign-in") } }
            group.addTask(name: "Reset notices") { await resets.cancelOnGracefulShutdown().forEach { notices in await self.deliver(notices, in: "reset") } }
            group.addTask(name: "Widgets") { await usage.compactMap { @Sendable entries in entries }.removeDuplicates().cancelOnGracefulShutdown().forEach { entries in await self.publish(entries) } }
            group.addTask(name: "Shortcut parameters") { await names.cancelOnGracefulShutdown().forEach { _ in RelayShortcuts.updateAppShortcutParameters() } }
            group.addTask(name: "Notification responses") { [notifications] in
                await notifications?.responses.cancelOnGracefulShutdown().forEach { response in await self.answer(response, in: session) }
            }
            let accounts = Task(name: "Accounts") { await store.run(clients: Self.clients, conditions: RefreshSchedule.Conditions.changes()) }
            await Observations { panel.isPresented }.removeDuplicates().cancelOnGracefulShutdown().forEach { isPresented in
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

    // --- [NOTIFICATIONS]

    private func deliver(_ notices: [AccountNotice], in scope: String) async {
        do throws(HostingError) { try await notifications?.schedule(notices.map { notice in (name: notice.name, content: notice.content, trigger: notice.trigger) }, in: scope) } catch {
            Logger(label: String(reflecting: Self.self)).error("notices not delivered", error: error, metadata: ["scope": "\(scope, privacy: .public)"])
        }
    }

    private func answer(_ response: NotificationDelivery.Response, in session: StatusItemSession) async {
        let account = response.information["account"].flatMap(UUID.init(uuidString:))
        func open() {
            UserDefaults.standard.set(response.information["provider"], forKey: Self.defaultsKeys.provider)
            session.isPresented = true
        }
        switch (response.action, account) {
        case (.chosen, let id?):
            do throws(AccountError) { try await store.switchAccount(to: id) } catch {
                switch error.isCancellation {
                case true: ()
                case false: open()
                }
            }
        case (.opened, _): open()
        case (.chosen, nil), (.answered, _), (.dismissed, _): ()
        }
    }

    // --- [WIDGETS]

    private func publish(_ entries: [UsageEntry]) { do { try widgets?.publish(entries) } catch { Logger(label: String(reflecting: Self.self)).error("widget usage not written", error: error) } }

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

extension UsageEntry {
    static func changes(of accounts: some Sequence<AccountModel>) -> [Self] {
        let shown = accounts.filter(\.isActive)
        let read: Date = shown.compactMap(\.usage?.observedAt).max() ?? .distantPast
        let resets: [Date] = shown.flatMap { model in model.usage?.windows.compactMap(\.resetsAt) ?? [] }
        let changes: [Date] = Set(resets).union(shown.compactMap(\.knownSignInExpiry)).filter { change in change > read }.sorted()
        let dates: [Date] = [read] + changes
        return dates.map { date in Self(date: date, accounts: shown.map { model in Account(model, at: date) }) }
    }
}

extension UsageEntry.Account {
    fileprivate init(_ model: AccountModel, at date: Date) {
        let usage = model.usage
        let windows = usage?.displayedWindows(at: model.usageIsStale ? usage?.observedAt ?? date : date) ?? []
        self.init(
            id: model.id, service: model.provider.name, plan: model.account.identity.plan, needsSignIn: !model.isConnected(at: date), balance: usage?.balance?.formattedRemaining(in: .current),
            meters: windows.map { window in
                let isCurrent = !model.usageIsStale && usage?.isCurrent(window) == true
                let hasReset = isCurrent && window.hasReset(at: date)
                return UsageEntry.Meter(
                    id: "\(window.kind)", name: window.name, fraction: hasReset ? 0 : window.fraction, resetsAt: hasReset || !isCurrent ? nil : window.resetsAt, isCurrent: isCurrent)
            })
    }
}

extension AccountNotice {
    fileprivate var content: UNNotificationContent {
        let content = UNMutableNotificationContent()
        (content.title, content.body, content.sound, content.categoryIdentifier) = (title, body, .default, offersSwitch ? "switch" : "")
        content.userInfo = ["account": account.uuidString, "provider": provider.rawValue]
        return content
    }

    fileprivate var trigger: UNNotificationTrigger? {
        deliversAt.map { date in UNCalendarNotificationTrigger(dateMatching: Calendar.current.dateComponents([.year, .month, .day, .hour, .minute, .second], from: date), repeats: false) }
    }
}

nonisolated extension RefreshSchedule.Conditions {
    static func changes() -> some AsyncSequence<Self, Never> & Sendable {
        let workspace = NSWorkspace.shared
        let displays = merge(
            workspace.notificationCenter.messages(of: workspace, for: .screensDidSleep).map { _ in false }, workspace.notificationCenter.messages(of: workspace, for: .screensDidWake).map { _ in true }
        )
        let power = merge(
            NotificationCenter.default.messages(of: ProcessInfo.self, for: .powerStateDidChange).map { _ in () },
            NotificationCenter.default.messages(of: ProcessInfo.self, for: .thermalStateDidChange).map { _ in () })
        return combineLatest(chain([()].async.map { _ in CGDisplayIsAsleep(CGMainDisplayID()) == 0 }, displays), NWPathMonitor(), chain([()].async, power)).map { isAwake, path, _ in
            let host = ProcessInfo.processInfo
            let savesEnergy = path.isConstrained || path.isExpensive || host.isLowPowerModeEnabled || [.serious, .critical].contains(host.thermalState)
            return Self(displayIsAwake: isAwake, networkIsReachable: path.status != .unsatisfied, savesEnergy: savesEnergy)
        }.removeDuplicates()
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

public func runRelay() -> Never {
    let keys = MenuBar.defaultsKeys
    let (opensAtLogin, limitAlert) = (
        UserDefaults.standard.object(forKey: keys.opensAtLogin) as? Bool ?? true, UserDefaults.standard.object(forKey: keys.limitAlert) as? Double ?? UsageLevel.critical.rawValue
    )
    let notifications = NotificationDelivery()
    var app = AppLifecycle(scopes: [MenuBar.self]) {
        [
            MenuBar(
                store: AccountStore(state: AppIdentity.current.state), opensAtLogin: opensAtLogin, loginStatus: LaunchdService.mainApp.status, limitAlert: limitAlert, notifications: notifications,
                widgets: .shared)
        ]
    }
    app.loginItems = { _ in opensAtLogin ? [.mainApp] : [] }
    app.observability = .process(logging: .init(file: .init(age: .seconds(45 * 86_400))))
    app.main()
}
