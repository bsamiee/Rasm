internal import AppIntents
internal import AppKit
internal import AsyncAlgorithms
internal import CasePathsCore
internal import Concurrency
internal import Configuration
internal import DequeModule
internal import Encoding
internal import Files
internal import Foundation
internal import Host
internal import Hosting
internal import IdentifiedCollections
internal import Interface
internal import Logging
internal import Network
internal import Observation
internal import Privacy
internal import PrivacyUI
internal import Processes
internal import RelayWidget
internal import ServiceLifecycle
internal import Subprocess
internal import SwiftUI
internal import UserNotifications

// --- [TYPES] ---------------------------------------------------------------------------

@MainActor @Observable final class MenuBar: Service {
    private static let providerKey: ConfigKey = "provider"

    let store: AccountStore
    var provider: Provider { didSet { keep(provider.rawValue, forKey: Self.providerKey) } }
    enum Destination: Sendable { case usage, alerts }
    private enum Feature: String { case notifications }
    private static let alerts = Permission.notifications([.alert, .badge, .providesAppNotificationSettings])
    var showsAlerts = false

    let login = LoginItem()
    let updates: SoftwareUpdate.Presentation
    let permissions = PermissionMonitor([
        PermissionFeature(
            Feature.notifications, title: "Account alerts", reason: "See when a usage limit resets or an account needs sign-in.", symbol: .system("bell"),
            items: [PermissionList.Item(MenuBar.alerts, reason: "See when a usage limit resets or an account needs sign-in.", symbol: .system("bell.badge"))])
    ])
    private let identity: AppIdentity?
    private let limitAlert: Double
    private let notifications: NotificationDelivery?
    private var latestOpening: (id: UUID, date: Date)?
    @ObservationIgnored private var openings: [AccountNotice.Scope: Deque<Date>] = [:]
    private let widgets: DocumentModel<[UsageEntry]>?
    private let shows: AsyncStream<Destination>
    private let logger = Logger(label: String(reflecting: MenuBar.self))

    init(
        store: AccountStore, identity: AppIdentity? = nil, notifications: NotificationDelivery? = nil, widgets: DocumentModel<[UsageEntry]>? = nil,
        shows: AsyncStream<Destination> = .init { $0.finish() }, updates: SoftwareUpdate.Presentation = .init()
    ) {
        self.updates = updates
        (self.store, self.identity, self.notifications, self.widgets, self.shows) = (store, identity, notifications, widgets, shows)
        limitAlert = identity?.settings.double(forKey: "usage.alert") ?? 0.95
        provider = identity?.settings.string(forKey: Self.providerKey).flatMap(Provider.init(rawValue:)) ?? .claude
    }

    var status: (needsAttention: Bool, reading: LocalizedStringResource?) {
        switch store.phase {
        case .unavailable: (true, "Relay could not start")
        case _ where store.signIn?.phase.is(\.refused) == true || store.accounts.contains(where: { !$0.isConnected(at: store.signInsCheckedAt) }): (true, "Sign-in required")
        default: highestUse.map { account, fraction in (fraction >= limitAlert, LocalizedStringResource("\(account.provider.name) \(fraction.formattedUse(in: .current)) used")) } ?? (false, nil)
        }
    }

    private var isRunning: Bool { !store.phase.is(\.stopping) && !Task.isCancelled && !Task.isShuttingDownGracefully }

    private var highestUse: (account: AccountModel, fraction: Double)? {
        let now = store.signInsCheckedAt
        let readings = store.accounts.lazy.filter(\.isActive).compactMap { model in model.currentUsage(at: now)?.usedFraction(at: now).map { (account: model, fraction: $0) } }
        return readings.max { first, second in first.fraction < second.fraction }
    }

    // --- [LIFECYCLE]

    func run() async {
        let panel = SurfacePanel(profile: .menuBar, transitionConfiguration: .instant) { MenuBarExtraContent(menuBar: self).theme { $0.apply(.compact) } }
        let session = StatusItemSession(
            autosaveName: AppIdentity.current.identifier, opening: .panel(panel), contextMenu: NSHostingMenu(rootView: RelayMenuItems(menuBar: self)),
            describing: { [self] in
                let reading = status.reading
                return StatusItemDescription(name: "Relay", value: reading, help: reading)
            }, label: { [self] in StatusItemGlyph(hasStatusDot: status.needsAttention) { Image(.mark).resizable().scaledToFit() } })
        panel.onPresented = menuOpened
        panel.onDismiss = { [store, permissions] _ in
            store.menuClosed()
            permissions.refresh()
        }
        NSApplication.shared.unhideWithoutActivation()
        session.install()
        defer { session.tearDownSession() }
        let present = { @MainActor (provider: Provider?) in
            self.provider = provider ?? self.provider
            session.isPresented = true
        }
        let tracking = Observations { session.isMenuTracking }.map { @Sendable _ in () }
        let refreshes = merge(tracking, permissions.refreshes)
        let usage = Observations { [store] in store.phase.is(\.ready) && !store.isRefreshing ? UsageEntry.changes(of: store.accounts) : nil }
        let names = Observations { [store] in store.accounts.map(\.account.identifyingName) }.removeDuplicates()
        await withDiscardingTaskGroup { group in
            let clockChanges = NotificationCenter.default.signals(of: Date.self, for: .systemClockDidChange)
            group.addTask(name: "Clock changes") { await clockChanges.forEach { _ in await self.store.reschedule() } }
            group.addTask(name: "Show usage") { [shows] in
                await shows.filter { _ in await self.isRunning }.forEach { @MainActor destination in
                    self.showsAlerts = destination == .alerts
                    present(nil)
                }
            }
            group.addTask(name: "Open at login") { await self.login.run(refreshingOn: refreshes) }
            group.addTask(name: "Notification settings") { await self.permissions.run() }
            group.addTask(name: "Widgets") { await self.publish(usage) }
            group.addTask(name: "Shortcut parameters") { await names.forEach { _ in RelayShortcuts.updateAppShortcutParameters() } }
            group.addTask(name: "Notices") { await self.deliverNotices() }
            group.addTask(name: "Notification responses") { [notifications] in await self.answer(notifications?.responses ?? .init { $0.finish() }, present: present) }
            group.addTask(name: "Accounts") { @MainActor in await self.store.run(clients: Self.clients, conditions: RefreshSchedule.Conditions.changes()) }
            try? await gracefulShutdown()
            (panel.onPresented, panel.onDismiss) = (nil, nil)
            group.cancelAll()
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

    func menuOpened() {
        let date = store.menuOpened()
        AccountNotice.Scope.allCases.forEach { openings[$0, default: []].append(date) }
        latestOpening = (UUID(), date)
        permissions.refresh()
    }

    func deliverNotices() async {
        async let resets: Void = observeNotices(.reset) { [store] in store.resetNotices }
        async let signIn: Void = observeNotices(.signIn) { [store] in store.signInNotices }
        _ = await (resets, signIn)
    }

    private func observeNotices(_ scope: AccountNotice.Scope, _ read: @escaping @MainActor @Sendable () -> [AccountNotice]?) async {
        var delivered: [AccountNotice]?
        func acknowledge() async throws(HostingError) {
            try await openings[scope]?.async.forEach { date async throws(HostingError) in
                switch scope {
                case .reset: try await notifications?.removeDelivered(in: scope.rawValue, through: date)
                case .signIn:
                    delivered = nil
                    try await notifications?.schedule([], in: scope.rawValue)
                    delivered = []
                }
                _ = openings[scope]?.popFirst()
            }
        }
        let changes = Observations { [self] in (latestOpening?.id, read(), store.signInsCheckedAt, permissions[Self.alerts]) }
        var authorization: Permission.Status?
        await changes.cancelOnGracefulShutdown().forEach { _, _, _, status in
            delivered = authorization == status ? delivered : nil
            authorization = status
            do throws(HostingError) {
                try await acknowledge()
                let now = store.now()
                let eligible = read()?.filter { notice in notice.deliversAt.map { $0 > now } ?? true }
                let keep: (@Sendable (String, Date) -> Bool)? =
                    switch scope {
                    case .reset: { [openedAt = latestOpening?.date] _, date in openedAt.map { date > $0 } ?? true }
                    case .signIn: nil
                    }
                delivered =
                    switch eligible {
                    case let notices? where isRunning && openings[scope]?.isEmpty != false && delivered != notices:
                        try await notifications?.schedule(notices.map(\.request), in: scope.rawValue, keepingDelivered: keep) == true ? notices : nil
                    case .some, nil: delivered
                    }
            } catch {
                delivered = nil
                logger.log(level: error.errors.allSatisfy { $0.is(\.cancelled) } ? .debug : .error, "notices not delivered", error: error)
            }
        }
        await withTaskCancellationShield { do throws(HostingError) { try await acknowledge() } catch { logger.error("notice acknowledgement failed", error: error) } }
    }

    func answer(_ responses: AsyncStream<NotificationDelivery.Response>, present: @MainActor (Provider?) -> Void) async {
        enum Action: Sendable {
            case open(Provider?)
            case switchAccount(UUID, Provider)
        }
        let actions = responses.cancelOnGracefulShutdown().compactMap { response -> Action? in
            let provider = response.information["provider"].flatMap(Provider.init(rawValue:))
            let account = response.information["account"].flatMap(UUID.init(uuidString:))
            return switch (response.action, response.category, response.scope.flatMap(AccountNotice.Scope.init(rawValue:)), account, provider) {
            case (.chosen(AccountNotice.switchAction), AccountNotice.category.identifier, .reset?, let id?, let provider?): .switchAccount(id, provider)
            case (.opened, _, _, _, _): .open(provider)
            case (.chosen, _, _, _, _), (.dismissed, _, _, _, _), (.answered, _, _, _, _): nil
            }
        }
        await actions.prefix { _ in await self.isRunning }.forEach { action in
            switch action {
            case .open(let provider): present(provider)
            case .switchAccount(let id, let provider):
                _ = await Observations { [store] in !store.phase.is(\.connecting) }.contains(true)
                switch (isRunning, store.accounts[id: id]?.provider) {
                case (false, _): return
                case (true, let owner?) where owner == provider:
                    do throws(AccountError) { try await store.switchAccount(to: id) } catch where error.isCancellation || !isRunning { return } catch { present(provider) }
                case (true, _): present(provider)
                }
            }
        }
    }

    // --- [SETTINGS]

    private func keep(_ value: some Sendable, forKey key: ConfigKey) {
        do throws(HostingError) { try identity?.store(value, forKey: key) } catch { logger.error("setting not stored", error: error, metadata: ["key": "\(key)"]) }
    }

    // --- [WIDGETS]

    private func publish(_ usage: some AsyncSequence<[UsageEntry]?, Never> & Sendable) async {
        await usage.compactMap(\.self).forEach { entries in
            do throws(FileError) { try await widgets?.save({ previous in previous == entries ? nil : entries }, publishing: { _ in entries.reloadWidgets() }) } catch {
                logger.error("widget usage not written", error: error)
            }
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension UsageEntry {
    static func changes(of accounts: some Sequence<AccountModel>) -> [Self] {
        let shown = accounts.filter(\.isActive)
        let read: Date = shown.compactMap(\.usage?.observedAt).max() ?? .distantPast
        let resets = shown.lazy.flatMap { model in model.currentUsage(at: read)?.reportedWindows.compactMap(\.resetsAt) ?? [] }
        let changes = Set(resets).union(shown.lazy.compactMap(\.knownSignInExpiry)).filter { $0 > read }.sorted()
        return ([read] + changes).map { date in Self(date: date, accounts: shown.map { model in Account(model, at: date) }) }
    }
}

extension UsageEntry.Account {
    fileprivate init(_ model: AccountModel, at date: Date) {
        self.init(
            id: model.id, service: model.provider.name, plan: model.account.identity.plan, needsSignIn: !model.isConnected(at: date),
            balance: model.currentUsage(at: date)?.balance?.formattedRemaining(in: .current),
            meters: model.meters(at: date).map { window, fresh in
                UsageEntry.Meter(id: window.kind.identifier, name: window.name, fraction: window.fraction, resetsAt: fresh ? window.resetsAt : nil, isCurrent: fresh && !window.hasReset(at: date))
            })
    }
}

extension RefreshSchedule.Conditions {
    static func changes(under power: PowerMonitor = .shared) -> some AsyncSequence<Self, Never> & Sendable {
        let workspace = NSWorkspace.shared
        let displays = merge(
            workspace.notificationCenter.messages(of: workspace, for: .screensDidSleep).map { _ in false }, workspace.notificationCenter.messages(of: workspace, for: .screensDidWake).map { _ in true }
        )
        let strain = Observations { power.isLowPowerModeEnabled || [.serious, .critical].contains(power.thermalState) }
        return combineLatest(chain([()].async.map { _ in CGDisplayIsAsleep(CGMainDisplayID()) == 0 }, displays), NWPathMonitor(), strain).map { isAwake, path, isStrained in
            Self(displayIsAwake: isAwake, networkIsReachable: path.status != .unsatisfied, savesEnergy: path.isConstrained || path.isExpensive || isStrained)
        }.removeDuplicates()
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

private func widgetUsage() -> DocumentModel<[UsageEntry]>? {
    do throws(FileError) { return DocumentModel(.file(try [UsageEntry].location()), initial: [], options: .init(replacesInvalidContents: true)) } catch {
        Logger.current.error("widget usage unavailable", error: error)
        return nil
    }
}

public func runRelay() -> Never {
    let ready = Deferred<AccountStore, Never>()
    let (shows, show) = AsyncStream<MenuBar.Destination>.makeStream(bufferingPolicy: .bufferingNewest(1))
    unsafe AppDependencyManager.shared.add(dependency: { @Sendable () async throws(any Error) -> AccountStore in try await ready.value() })
    unsafe AppDependencyManager.shared.add(dependency: UsagePresenter { show.yield(.usage) })
    let updates = SoftwareUpdate.Presentation()
    let notifications = NotificationDelivery(.init(presenting: [.banner, .list], bufferingPolicy: .unbounded, openSettings: { _ in show.yield(.alerts) }), categories: [AccountNotice.category])
    var app = AppLifecycle(scopes: [MenuBar.self], observability: .process(logging: .init(file: .init(age: .seconds(45 * 86_400))))) {
        let store = AccountStore(state: AppIdentity.current.state)
        ready.resolve(store)
        return [MenuBar(store: store, identity: .current, notifications: notifications, widgets: widgetUsage(), shows: shows, updates: updates)]
    }
    app.loginItems = nil
    app.offersInstallation = true
    app.updates = SoftwareUpdate(configuration: .automatic, controls: updates)
    app.reopen = { _, _ in
        show.yield(.usage)
        return false
    }
    app.main()
}
