internal import Accessibility
internal import Algorithms
internal import AppKit
internal import Concurrency
public import Foundation
internal import Host
internal import Interface
public import Observation
public import Privacy
internal import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

struct PermissionAccess: Equatable, Sendable {
    enum Action: Hashable, Sendable {
        case allow
        case settings
        case relaunch
        case refresh

        @MainActor func command(
            for permission: Permission, in monitor: PermissionMonitor, style: PermissionListStyle, openURL: OpenURLAction
        ) -> (idle: LocalizedStringResource, running: LocalizedStringResource, perform: @MainActor () async -> Attempt?, completion: (@MainActor () -> Void)?) {
            let operations = monitor.operations
            return switch self {
            case .allow:
                (monitor.actions(for: permission).count > 1 ? .init("Try Again", bundle: .module) : .allow, .requesting, { await operations.request([permission]).first.map(Attempt.refreshing) }, nil)
            case .settings: (style.settingsTitle ?? .openSystemSettings, .opening, { await PermissionMonitor.open(permission.settings, using: openURL) ? .opened : .unopened }, nil)
            case .relaunch: (.reopen, .opening, { .opened }, operations.relaunch)
            case .refresh: (.init("Refresh", bundle: .module), .checkingAccess, { nil }, nil)
            }
        }
    }

    enum Attempt: Equatable, Sendable {
        case submitted(Action)
        case refreshing(PrivacyError)
        case unanswered(PrivacyError)
        case unopened
        case opened
        case requested
    }

    var requiresRelaunch = false
    private(set) var reading: Permission.Status?
    private var decision: Permission.Status?
    private var rejection: ObjectIdentifier?
    private(set) var attempt: Attempt?

    var isMissing: Bool { requiresRelaunch || reading?.canAdvanceSetup == false }

    var title: LocalizedStringResource {
        switch reading {
        case nil: .checkingAccess
        case .granted?: requiresRelaunch ? .init("Reopen to finish", bundle: .module) : .allowed
        case .limited?: .init("Limited delivery", bundle: .module)
        case .indeterminate?: .init("Waiting for a device", bundle: .module)
        case .denied?: .denied
        case .notDetermined?: .notAllowed
        case .awaitingApproval?: .waitingForApproval
        case .restricted?: .restricted
        case .unavailable?: .accessUnavailable
        }
    }

    func actions(for permission: Permission) -> [Action] {
        switch (reading, attempt) {
        case (nil, _), (.restricted?, _): []
        case (.some, .submitted(let action)?): [action]
        case _ where requiresRelaunch: [.relaunch, .settings, .refresh]
        case (.granted?, _): []
        case (.unavailable?, _): [.refresh]
        case (.notDetermined?, nil) where permission.isRequestable: [.allow]
        case (.notDetermined?, .unanswered(.request)?) where permission.isRequestable, (.notDetermined?, .unanswered(.registration)?) where permission.isRequestable: [.allow, .settings, .refresh]
        case (.notDetermined?, _) where permission.isRequestable: [.settings, .refresh, .allow]
        case (.indeterminate?, _) where permission.isRequestable: [.allow, .settings, .refresh]
        case (.notDetermined?, _), (.indeterminate?, _), (.limited?, _), (.denied?, _), (.awaitingApproval?, _): [.settings, .refresh]
        }
    }

    func guidance(for permission: Permission) -> (text: Text, isUrgent: Bool)? {
        func text(_ resource: LocalizedStringResource) -> Text { Text(resource) }
        let path = permission.settings.path
        return switch (reading, attempt) {
        case (nil, _): nil
        case (_, .unopened?): (text(.init("System Settings did not open. Go to \(path, format: .localized).", bundle: .module)), true)
        case (.restricted?, _): (text(.init("A restriction on this Mac blocks it. Ask whoever manages this Mac.", bundle: .module)), false)
        case _ where requiresRelaunch: (text(.init("Reopen the app to use the access you enabled in \(path, format: .localized).", bundle: .module)), true)
        case (.granted?, _): (text(.init("You can change this in \(path, format: .localized).", bundle: .module)), false)
        case (.unavailable?, _) where !permission.isRequestable: (text(.init("This feature is unavailable in this copy of the app. Check for an update.", bundle: .module)), true)
        case (.unavailable?, _): (text(.init("macOS could not find this service. Check the installation, then refresh.", bundle: .module)), true)
        case (.indeterminate?, _): (text(.init("Discovery is on. If no devices appear, check \(path, format: .localized).", bundle: .module)), true)
        case (.limited?, _): (text(.init("Some alerts are quiet or turned off. Review delivery in \(path, format: .localized).", bundle: .module)), true)
        case (.awaitingApproval?, _) where permission.requiresAdministrator:
            (text(.init("Ask an administrator to approve the background service in \(path, format: .localized).", bundle: .module)), true)
        case (_, .unanswered(.registration(let message, _))?): (text(message), true)
        case (_, .unanswered(.notDetermined(_, let owner?))?), (_, .unanswered(.denied(_, let owner?))?): (text(.init("Allow \(owner) in \(path, format: .localized).", bundle: .module)), true)
        case (_, .unanswered(.request)?): (text(.init("macOS could not complete the request. Try again or check \(path, format: .localized).", bundle: .module)), true)
        case (.notDetermined?, nil) where permission.isRequestable, (.notDetermined?, .submitted(.allow)?) where permission.isRequestable:
            (text(.init("Select Allow to request access. If you don’t see a prompt, go to \(path, format: .localized).", bundle: .module)), false)
        case (_, let attempt): (text(.init("Turn it on in \(path, format: .localized).", bundle: .module)), attempt != nil && attempt != .requested || reading == .awaitingApproval)
        }
    }

    // --- [REQUESTS]

    var recovery: LocalizedStringResource? {
        switch attempt {
        case .unanswered(.registration(_, let recovery))?: recovery
        case .unanswered?, .submitted?, .refreshing?, .unopened?, .opened?, .requested?, nil: nil
        }
    }

    mutating func submit(_ action: Action, for permission: Permission) -> Bool {
        let isOffered = actions(for: permission).contains(action)
        attempt = isOffered ? .submitted(action) : attempt
        return isOffered
    }

    mutating func observe(_ status: Permission.Status) {
        attempt =
            switch (attempt, status) {
            case (.submitted(.refresh)?, _): nil
            case (_, .unavailable): attempt
            case (.submitted(.allow)?, .denied) where decision == .notDetermined: attempt
            case (.refreshing(let error)?, .denied), (.refreshing(let error)?, .notDetermined): .unanswered(error)
            case (_, .granted), (_, .limited), (_, .indeterminate), (_, .denied), (_, .notDetermined), (_, .awaitingApproval), (_, .restricted): status == decision ? attempt : nil
            }
        reading = status
        decision = status == .unavailable ? decision : status
        rejection = attempt == .unopened ? rejection : nil
    }

    mutating func conclude(with outcome: Attempt?, progress: ObjectIdentifier? = nil) {
        (attempt, rejection) =
            switch attempt {
            case .submitted?: (outcome ?? (decision == .notDetermined ? .requested : nil), outcome == .unopened ? progress : nil)
            case .refreshing?, .unanswered?, .unopened?, .opened?, .requested?, nil: (attempt, rejection)
            }
    }

    mutating func withdraw() { attempt = nil }

    // --- [ANNOUNCEMENTS]

    func announcement(about subject: LocalizedStringResource, since previous: Self?) -> LocalizedStringResource? {
        switch (reading, previous?.decision) {
        case (.granted?, .some(let before)) where before != .granted: .init("\(subject, format: .localized) allowed", bundle: .module)
        case (.some, .some) where attempt == .unopened && (previous?.attempt != .unopened || previous?.rejection != rejection):
            .init("System Settings did not open for \(subject, format: .localized).", bundle: .module)
        case (.some, _), (nil, _): nil
        }
    }
}

@MainActor @Observable public final class PermissionMonitor {
    enum ProgressFailure: Equatable {
        case read
        case write
    }

    struct Progress: Codable, Equatable, Sendable {
        var choices: [PermissionFeature.ID: Bool] = [:]
        var hasChosen = false
        var deferred: [PermissionFeature.ID: Set<Permission.ID>] = [:]
        var finished: [PermissionFeature.ID: Set<Permission.ID>] = [:]
    }

    struct Operations: Sendable {
        var center = NotificationCenter.default
        var workspace = NSWorkspace.shared.notificationCenter
        var request: @Sendable ([Permission]) async -> [PrivacyError] = Permission.request
        var relaunch: (@MainActor @Sendable () -> Void)? = nil
        var announce: @MainActor @Sendable (AttributedString?) -> Void = { message in message.map { AccessibilityNotification.Announcement($0) }?.post() }

        var progress: @MainActor (_ key: String) throws(any Error) -> Progress = { _ in Progress() }
        var save: @MainActor (Progress, _ key: String) throws(any Error) -> Void = { _, _ in }
    }

    @MainActor @Observable final class Entry {
        let run = ActionRun()
        @ObservationIgnored private var announced = false
        fileprivate(set) var access = PermissionAccess() { didSet { announced = announced && oldValue == access } }

        fileprivate func receive(_ status: Permission.Status) {
            var next = access
            next.observe(status)
            access = next
        }

        func claim(_ message: LocalizedStringResource) -> LocalizedStringResource? { exchange(&announced, with: true) ? nil : message }
    }

    public var features: [PermissionFeature] {
        didSet {
            saved = nil
            let active = Set(items.map(\.permission))
            entries.filter { entry in !active.contains(entry.key) }.values.forEach { $0.run.cancel() }
            entries = entries.filter { entry in active.contains(entry.key) }
        }
    }
    private(set) var entries: [Permission: Entry] = [:]
    private(set) var progressFailure: ProgressFailure?
    var progress: Progress { didSet { saveProgress() } }

    @ObservationIgnored private var saved: (@MainActor () -> Void)?

    func saveProgress() {
        let completed: (@MainActor () -> Void)?
        (progressFailure, completed) =
            switch progressFailure {
            case .read: (.read, nil)
            case .write, nil:
                switch Result(catching: { try operations.save(progress, progressKey) }) {
                case .success: (nil, saved.take())
                case .failure: (.write, nil)
                }
            }
        completed?()
    }

    @ObservationIgnored private let progressKey: String
    @ObservationIgnored fileprivate let operations: Operations
    @ObservationIgnored private let invalidations = Broadcast<Void>()
    @ObservationIgnored private let follows = SharedTasks<Permission, Void, Never>()
    @ObservationIgnored private var activation: NotificationCenter.ObservationToken?

    public convenience init(_ features: [PermissionFeature] = [], progressKey: String = "permissionSetup", defaults: UserDefaults = .standard, relaunch: (@MainActor @Sendable () -> Void)? = nil) {
        let storage = Operations(
            relaunch: relaunch,
            progress: { key in
                switch defaults.object(forKey: key) {
                case nil: Progress()
                case let data as Data: try PropertyListDecoder().decode(Progress.self, from: data)
                default: throw CocoaError(.propertyListReadCorrupt)
                }
            }, save: { progress, key in defaults.set(try PropertyListEncoder().encode(progress), forKey: key) })
        self.init(features, operations: storage, progressKey: progressKey)
    }

    init(_ features: [PermissionFeature] = [], operations: Operations, progressKey: String) {
        (self.features, self.operations, self.progressKey) = (features, operations, progressKey)
        let saved = Result { try operations.progress(progressKey) }
        switch saved {
        case .success(let previous): progress = previous
        case .failure:
            progress = Progress()
            progressFailure = .read
        }
        activation = operations.center.addObserver(for: NSApplication.DidBecomeActiveMessage.self) { [invalidations] _ in invalidations.yield(()) }
    }

    isolated deinit { entries.values.forEach { entry in entry.run.cancel() } }

    // --- [READINGS]

    public subscript(_ permission: Permission) -> Permission.Status? { entries[permission]?.access.reading }

    public var items: [PermissionList.Item] { features.flatMap(\.items).uniqued(on: \.id) }
    public var missing: [PermissionList.Item] { reachable(in: chosen.filter { !$0.isOptional && $0.isUsed() }).filter(isMissing) }
    public var isRequesting: Bool { entries.values.contains { entry in entry.run.isRunning } }

    func isMissing(_ item: PermissionList.Item) -> Bool { entries[item.permission]?.access.isMissing == true }

    private func reachable(in features: [PermissionFeature]) -> [PermissionList.Item] { features.flatMap(\.items).filter { item in isReachable(item) }.uniqued(on: \.id) }

    // --- [SETUP]

    private var requirements: [PermissionFeature.ID: Set<Permission.ID>] {
        Dictionary(features.map { feature in (feature.id, Set(feature.items.map(\.id))) }, uniquingKeysWith: { first, next in first.union(next) })
    }

    public var isSetupFinished: Bool { progressFailure == nil && !progress.finished.isEmpty && requirements.allSatisfy { id, grants in progress.finished[id] == grants } }

    func isReachable(_ item: PermissionList.Item) -> Bool { item.prerequisite.map { grant in self[grant]?.allowsUse == true } ?? true }
    func isReady(_ feature: PermissionFeature) -> Bool { feature.items.allSatisfy { item in self[item.permission] != nil && !isMissing(item) } }
    func isChosen(_ feature: PermissionFeature) -> Bool { progress.choices[feature.id] ?? true }
    func isDeferred(_ feature: PermissionFeature) -> Bool { progress.deferred[feature.id] == Set(feature.items.map(\.id)) }

    var chosen: [PermissionFeature] { features.filter { feature in isChosen(feature) && !isDeferred(feature) } }
    var steps: [PermissionList.Item] { reachable(in: chosen) }
    var unanswered: PermissionList.Item? { steps.first { item in self[item.permission] == nil || isMissing(item) } }

    func deferFeature(_ id: PermissionFeature.ID) { progress.deferred[id] = requirements[id] }

    func select(_ feature: PermissionFeature, enabled: Bool) {
        var next = progress
        next.choices[feature.id] = enabled
        next.deferred[feature.id] = nil
        progress = next
    }

    func finishSetup(onSaved: (@MainActor () -> Void)? = nil) {
        saved = onSaved
        progress.finished = requirements
    }

    public func restartSetup() {
        saved = nil
        progressFailure = nil
        progress = Progress(choices: progress.choices)
    }

    public func requireRelaunch(for permission: Permission, required: Bool = true) { entries[permission]?.access.requiresRelaunch = required && operations.relaunch != nil }

    // --- [OBSERVATION]

    public var refreshes: AsyncStream<Void> { invalidations.stream(bufferingPolicy: .bufferingNewest(1)) }

    public func refresh() { invalidations.yield(()) }

    public func run() async {
        let declared = Observations { [self] in Dictionary(items.map { item in (item.id, item.permission) }) { first, _ in first } }
        let changes = AsyncStream<URL?>(
            { (message: NSWorkspace.DidDeactivateApplicationMessage) in message.application.bundleURL },
            observing: { observer in operations.workspace.addObserver(of: NSWorkspace.self, for: .didDeactivateApplication, using: observer) })
        let settings = Permission.SettingsPage.systemSettings
        async let _: Void = changes.compactMap(\.self).filter { $0 == settings }.forEach { [invalidations] _ in invalidations.yield(()) }
        await declared.forEachKeyed { _, permission in await self.follow(permission) }
    }

    func follow(_ permissions: Set<Permission>) async { await withDiscardingTaskGroup { group in permissions.forEach { permission in group.addTask { await self.follow(permission) } } } }

    private func follow(_ permission: Permission) async {
        let entry = entries[permission] ?? Entry()
        entries[permission] = entry
        _ = await follows.outcome(for: permission) { [invalidations] in
            await permission.readings(after: invalidations.stream(initial: [()], bufferingPolicy: .bufferingNewest(1))).forEach { status in await entry.receive(status) }
        }
    }

    // --- [ACTIONS]

    func actions(for permission: Permission) -> [PermissionAccess.Action] { entries[permission]?.access.actions(for: permission) ?? [] }

    func perform(
        _ action: PermissionAccess.Action, for permission: Permission, progress: ProgressManager, request: @MainActor () async -> PermissionAccess.Attempt?, completion: (@MainActor () -> Void)?
    ) async {
        let entry = entries[permission]
        let result: (@MainActor () -> Void)?
        switch entry {
        case let entry? where entry.run.progress === progress && entry.access.submit(action, for: permission):
            let answer = await request()
            result =
                switch (entries[permission] === entry, entry.run.progress === progress, Task.isCancelled) {
                case (true, true, false):
                    {
                        entry.access.conclude(with: answer, progress: ObjectIdentifier(progress))
                        completion?()
                        self.refresh()
                    }
                case (_, true, _): { entry.access.withdraw() }
                case (_, false, _): nil
                }
        case .some, nil: result = nil
        }
        result?()
    }

    fileprivate static func open(_ page: Permission.SettingsPage, using openURL: OpenURLAction) async -> Bool {
        switch (page.open, page.url) {
        case (let open?, _):
            open()
            return true
        case (nil, let url?):
            let reply = Deferred<Bool, Never>()
            openURL(url) { accepted in reply.resolve(accepted) }
            return await reply.outcome() == .success(true)
        case (nil, nil): return false
        }
    }

    func announce(_ message: LocalizedStringResource?, as severity: Notice.Severity, in locale: Locale) {
        operations.announce(message.map { message in AttributedString(message.resolved(in: locale), attributes: AttributeContainer.accessibilitySpeechAnnouncementPriority(severity.speech)) })
    }
}
