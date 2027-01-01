internal import AppKit
private import Applications
internal import AsyncAlgorithms
internal import Concurrency
internal import Configuration
private import Dispatch
private import Encoding
internal import Foundation
internal import Host
internal import Hosting
internal import Interface
internal import Observation
internal import Privacy
internal import PrivacyUI
internal import ServiceManagement
internal import UserNotifications

// --- [TYPES] ---------------------------------------------------------------------------

@Observable final class Access {
    enum Grant: CaseIterable, Hashable {
        case input
        case accessibility
        case bluetooth
        case background
        case notifications
        case network

        var required: Bool { self != .notifications && self != .network }
        var permission: Permission? {
            switch self {
            case .input: .listenEvent
            case .accessibility: .accessibility
            case .bluetooth: .bluetooth
            case .background, .notifications, .network: nil
            }
        }

        var title: LocalizedStringResource {
            switch self {
            case .input: Permission.listenEvent.title
            case .accessibility: Permission.accessibility.title
            case .bluetooth: Permission.bluetooth.title
            case .background: "Background service"
            case .notifications: "Notifications"
            case .network: "Local Network"
            }
        }
    }

    private static let setupKey: ConfigKey = "setup.complete"
    static let required = Grant.allCases.filter(\.required)
    static let optional = Grant.allCases.filter { !$0.required }
    let runs = Dictionary(uniqueKeysWithValues: Grant.allCases.map { ($0, ActionRun()) })
    let fileAccess = ActionRun()
    private let network = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
    private let refresh = Broadcast<Void>()
    private let inquiries = DispatchSerialQueue(label: String(reflecting: Grant.self))
    private var readings: [Permission: Permission.Status] = [:]
    private var unanswered: Set<Permission> = []
    private var alerts: Permission.Status?
    private var discovery = Permission.Status.notDetermined
    private var keyboard: KeyRoute?
    private(set) var needsSetup = !AppIdentity.current.settings.bool(forKey: Access.setupKey, default: false)
    private(set) var login: SMAppService.Status?
    private(set) var changingLogin = false
    let otherApps = DeviceApps()

    var monitorsInput: Bool { readings[.listenEvent] == .granted }
    var isAccessible: Bool { readings[.accessibility] == .granted }
    var bluetooth: Bool { readings[.bluetooth] == .granted }
    var notifications: Bool { alerts == .granted }
    var localNetwork: Bool { discovery == .granted }
    var networkRequests: AsyncStream<Void> { network.stream }
    var refreshes: AsyncStream<Void> { refresh.stream(bufferingPolicy: .bufferingNewest(1)) }
    var keyboardBusy: Bool { otherApps.keyboardBusy }
    var isRequesting: Bool { fileAccess.isRunning || changingLogin || runs.values.contains { $0.isRunning } }
    var missing: [Grant] { needsSetup ? [] : Self.required.filter(isMissing) }
    var issue: LocalizedStringResource? { needsSetup ? nil : Self.required.first(where: isMissing)?.title }
    var needsAttention: Bool { issue != nil }

    func status(_ grant: Grant) -> Permission.Status? {
        switch grant {
        case .input, .accessibility, .bluetooth: grant.permission.flatMap { readings[$0] }
        case .background: keyboard.map { $0.enabled ? .granted : $0.needsApproval ? .denied : .notDetermined }
        case .notifications: alerts
        case .network: discovery
        }
    }

    func canRequest(_ grant: Grant) -> Bool { grant.permission.map { $0.isRequestable && !unanswered.contains($0) } ?? true }

    private func isMissing(_ grant: Grant) -> Bool { status(grant).map { $0 != .granted } == true }

    func networkStatus(_ status: Permission.Status) { discovery = status }

    func complete() throws(HostingError) {
        try AppIdentity.current.store(true, forKey: Self.setupKey)
        needsSetup = false
    }

    // --- [OBSERVATION]

    func run(in session: Session) async {
        keyboard = session.keyboard
        defer { keyboard = nil }
        let permissions = Set(Self.required.compactMap(\.permission))
        let activations = NotificationCenter.default.signals(of: NSApplication.shared, for: NotificationCenter.BaseMessageIdentifier<NSApplication.DidBecomeActiveMessage>())
        let loginEvents = LaunchdService.mainApp.statuses(refreshingOn: refreshes)
        let snapshots = refreshes
        let notices = refreshes.readings { await Permission.notificationStatus() }
        let switches = Observations { [self] in needsSetup ? nil : session.store.preferences.app.openAtLogin }.compactMap(\.self).removeDuplicates()
        await withDiscardingTaskGroup { group in
            group.addTask { @MainActor in await loginEvents.forEach { status in self.login = status } }
            group.addTask { @MainActor in await notices.forEach { status in self.alerts = status } }
            group.addTask { @MainActor in await switches.forEach { enabled in await self.applyLogin(enabled, in: session) } }
            group.addTask { await self.otherApps.run(in: session) }
            group.addTask(name: inquiries.label, executorPreference: inquiries) { await self.observe(permissions, refreshingOn: snapshots, in: session) }
            await activations.forEach { _ in refreshPermissions() }
            group.cancelAll()
        }
    }

    func refreshPermissions() { refresh.yield(()) }

    @concurrent private nonisolated func observe(_ permissions: Set<Permission>, refreshingOn events: AsyncStream<Void>, in session: Session) async {
        var reported: PrivacyError?
        await chain(CollectionOfOne(()).async, events).prefix { _ in !Task.isCancelled }.forEach { _ in
            do throws(PrivacyError) {
                let observation = try Permission.observe(permissions, refreshingOn: events)
                reported = nil
                await observation.changes.prefix { _ in !Task.isCancelled }.forEach { values in await self.receive(values) }
            } catch {
                let pending = permissions.lazy.prefix { _ in !Task.isCancelled }
                let values = Dictionary(uniqueKeysWithValues: pending.map { ($0, $0.status()) })
                await self.receive(values)
                let reporter = exchange(&reported, with: error) == error ? nil : session
                await reporter?.report(error)
            }
        }
    }

    private func receive(_ snapshot: [Permission: Permission.Status]) {
        unanswered = unanswered.filter { snapshot[$0] == .notDetermined || snapshot[$0] == .unavailable }
        readings = snapshot
    }

    // --- [REQUESTS]

    func perform(_ action: PermissionAccess.Action, for grant: Grant) async throws(any Error) {
        defer { refreshPermissions() }
        let subject = grant.permission
        let reading: Permission.Status? =
            switch grant {
            case .notifications: await Permission.notificationStatus()
            case .input, .accessibility, .bluetooth: await withTaskExecutorPreference(inquiries, isolation: nil) { @Sendable in subject?.status() }
            case .background, .network: status(grant)
            }
        let current = PermissionAccess(reading).action(isRequestable: canRequest(grant))
        switch (action, grant, subject) {
        case _ where Task.isCancelled || action != current: break
        case (.allow, _, let permission?):
            let failures = await Permission.request([permission])
            unanswered.formUnion(
                failures.compactMap { error in
                    switch error {
                    case .notDetermined(let subject, _) where !Task.isCancelled: subject
                    default: nil
                    }
                })
        case (.allow, .background, _): await keyboard?.allow()
        case (.allow, .notifications, _): do throws(PrivacyError) { try await Permission.requestNotifications(options: [.alert, .sound]) } catch .cancelled { return }
        case (.allow, .network, _): network.continuation.yield()
        case (.settings, .background, _): LaunchdService.openSettings()
        case (.settings, _, _):
            let destination =
                switch grant {
                case .notifications: Permission.notificationSettingsURL()
                case .network: Permission.privacySettingsURL
                default: subject?.settingsURL
                }
            do throws(ApplicationError) {
                let url = try ApplicationError.require(destination, or: .absent)
                _ = try await Installation.open(url)
            } catch .cancelled { return }
        default: break
        }
    }

    // --- [LOGIN]

    func applyLogin(_ enabled: Bool, in session: Session) async {
        let service = LaunchdService.mainApp
        changingLogin = true
        defer { changingLogin = false }
        do throws(HostingError) {
            let registration: LaunchdService.Registration? = if enabled { try await service.register() } else { nil }
            switch registration {
            case .registered, .unchanged: NSApplication.shared.disableRelaunchOnLogin()
            case .requestedApproval, .awaitingApproval: break
            case nil: try await service.unregister()
            }
        } catch .cancelled { return } catch { session.report(error) }
    }
}
