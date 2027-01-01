internal import Algorithms
internal import AppKit
internal import Concurrency
internal import Dispatch
public import Foundation
public import Interface
internal import MemberwiseInit
internal import Observation
public import Privacy
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

public struct PermissionList: View {
    @MemberwiseInit(.public) public struct Item: Identifiable, Sendable {
        @Init(label: "_") public let permission: Permission
        @Init(default: nil) public let title: LocalizedStringResource?
        @Init(default: nil) public let reason: LocalizedStringResource?
        public let symbol: SymbolSource

        public var id: Permission { permission }
    }

    private let items: [Item]
    private let permissions: Set<Permission>
    private let forResponsibleProcess: Bool
    private let grantedSymbol: SymbolSource?
    private let animation: Motion.Timing
    private let isCurrent: @MainActor () -> Bool
    private let onObservationFailure: (@MainActor (PrivacyError) -> Void)?

    public init(
        _ items: [Item], forResponsibleProcess: Bool = false, grantedSymbol: SymbolSource? = nil, animation: Motion.Timing = .micro, isCurrent: @escaping @MainActor () -> Bool = { true },
        onObservationFailure: (@MainActor (PrivacyError) -> Void)? = nil
    ) {
        self.items = items.uniqued(on: \.id)
        permissions = Set(self.items.lazy.map(\.id))
        self.forResponsibleProcess = forResponsibleProcess
        self.grantedSymbol = grantedSymbol
        self.animation = animation
        self.isCurrent = isCurrent
        self.onObservationFailure = onObservationFailure
    }

    public var body: some View {
        rows(
            observe: { permissions, events throws(PrivacyError) in try Permission.observe(permissions, refreshingOn: events) }, request: Permission.request(_:forResponsibleProcess:), center: .default)
    }

    func rows<Changes: AsyncSequence<[Permission: Permission.Status], Never> & Sendable>(
        observe: @escaping @Sendable (Set<Permission>, AsyncStream<Void>) throws(PrivacyError) -> (changes: Changes, unobserved: Set<Permission>),
        request: @escaping @Sendable ([Permission], Bool) async -> [PrivacyError], center: NotificationCenter, announce: (@MainActor (String) -> Void)? = nil
    ) -> some View {
        let source = PermissionObservation<Changes>.Source(observe: observe, request: request, center: center, isCurrent: isCurrent, onFailure: onObservationFailure)
        return items.isEmpty ? nil : Rows(list: self, source: source, announce: announce)
    }

    private struct Rows<Changes: AsyncSequence<[Permission: Permission.Status], Never> & Sendable>: View {
        @Environment(\.permissionPresentation) private var presentation
        @State private var observation = PermissionObservation<Changes>()

        let list: PermissionList
        let source: PermissionObservation<Changes>.Source
        let announce: (@MainActor (String) -> Void)?

        var body: some View {
            let input = observation.prepare(list.permissions, forResponsibleProcess: list.forResponsibleProcess, presentation: presentation, source: source)
            ForEach(list.items) { item in Row(item: item, grantedSymbol: list.grantedSymbol, animation: list.animation, observation: observation, input: input, announce: announce) }
        }
    }

    private struct Row<Changes: AsyncSequence<[Permission: Permission.Status], Never> & Sendable>: View {
        @Environment(\.openURL) private var openURL
        @Namespace private var mount

        let item: Item
        let grantedSymbol: SymbolSource?
        let animation: Motion.Timing
        let observation: PermissionObservation<Changes>
        let input: PermissionObservation<Changes>.Input
        let announce: (@MainActor (String) -> Void)?

        var body: some View {
            let permission = item.permission
            let entry = observation.entries[permission]
            let access = entry?.access ?? PermissionAccess()
            let label = PermissionLabel(
                item: item, grantedSymbol: grantedSymbol, updates: entry?.updates, reporting: observation.isReporting, announce: announce,
                isCurrent: { [weak observation, weak entry, mount] in observation?.owns(mount, for: permission, entry: entry, showing: access) == true },
                claimAnnouncement: { [weak entry] in entry?.claimAnnouncement() == true })
            PermissionControl(
                label: label, access: access, run: entry?.run, animation: animation, action: observation.action(for: permission, policy: input.forResponsibleProcess, mount: mount, openURL: openURL)
            ).onChange(of: ObjectIdentifier(input), initial: true) { observation.attach(mount, to: permission, input: input) }.onDisappear { observation.detach(mount) }
        }
    }
}

@MainActor @Observable private final class PermissionObservation<Changes: AsyncSequence<[Permission: Permission.Status], Never> & Sendable> {
    struct Source: Sendable {
        let observe: @Sendable (Set<Permission>, AsyncStream<Void>) throws(PrivacyError) -> (changes: Changes, unobserved: Set<Permission>)
        let request: @Sendable ([Permission], Bool) async -> [PrivacyError]
        let center: NotificationCenter
        let isCurrent: @MainActor () -> Bool
        let onFailure: (@MainActor (PrivacyError) -> Void)?
    }

    @MemberwiseInit final class Input {
        let permissions: Set<Permission>
        let forResponsibleProcess: Bool
        let presented: Bool
        let isKey: Bool
        let exposed: Bool
    }

    @MainActor @Observable final class Entry {
        let run = ActionRun()
        @ObservationIgnored private var announced = false
        var access: PermissionAccess { didSet { announced = announced && oldValue == access } }
        private(set) var updates: LocalizedStringResource?

        init(resetting previous: Entry? = nil) {
            access = previous?.access.resettingRequest ?? PermissionAccess()
            updates = previous?.updates
        }

        func receive(_ status: Permission.Status, coverage: Result<Bool, PrivacyError>) {
            var next = access
            next.observe(status)
            access = next
            updates =
                switch coverage {
                case .success(let automatic): automatic ? nil : .statusUpdatesWhenYouReturnToThisApp
                case .failure: .liveUpdatesAreUnavailableReturnToThisAppToTryAgain
                }
        }

        func claimAnnouncement() -> Bool { !exchange(&announced, with: true) }
    }

    private struct Subscription {
        let task: Task<Void, Never>
        let events: AsyncStream<Void>.Continuation

        func cancel() {
            task.cancel()
            events.finish()
        }
    }

    @ObservationIgnored private var source: Source?
    @ObservationIgnored private var presentation: PermissionPresentation?
    @ObservationIgnored private var mounts: [Namespace.ID: Permission] = [:]
    @ObservationIgnored private var latest = Input(permissions: [], forResponsibleProcess: false, presented: false, isKey: false, exposed: false)
    @ObservationIgnored private var applied: Input?
    @ObservationIgnored private var removed = Set<Permission>()
    @ObservationIgnored private var resetRequests = false
    @ObservationIgnored private var pending: Task<Void, Never>?
    @ObservationIgnored private var activation: NotificationCenter.ObservationToken?
    @ObservationIgnored private var subscription: Subscription?
    @ObservationIgnored private lazy var queue = DispatchSerialQueue(label: String(reflecting: PermissionList.self))

    private(set) var entries: [Permission: Entry] = [:]
    private(set) var isReporting = false

    isolated deinit {
        pending?.cancel()
        subscription?.cancel()
        entries.values.forEach { entry in entry.run.cancel() }
    }

    // --- [PRESENTATION]

    func prepare(_ permissions: Set<Permission>, forResponsibleProcess: Bool, presentation: PermissionPresentation, source: Source) -> Input {
        self.source = source
        self.presentation = presentation
        let members = source.isCurrent() ? permissions : []
        let presented = presentation.presented && !members.isEmpty
        let key = presentation.isKey
        let exposed = presentation.exposed
        let same = latest.permissions == members
        let policyChanged = latest.forResponsibleProcess != forResponsibleProcess
        let changed = !same || policyChanged || latest.presented != presented || latest.isKey != key || latest.exposed != exposed
        removed.formUnion(same ? [] : latest.permissions.subtracting(members))
        resetRequests = resetRequests || policyChanged
        latest = changed ? Input(permissions: members, forResponsibleProcess: forResponsibleProcess, presented: presented, isKey: key, exposed: exposed) : latest
        pending =
            changed && applied != nil && pending == nil
            ? Task { [weak self] in
                self?.pending = nil
                self?.update()
            } : pending
        return latest
    }

    func attach(_ mount: Namespace.ID, to permission: Permission, input: Input) { update { mounts[mount] = input === latest && entries[permission] != nil ? permission : mounts[mount] } }

    func detach(_ mount: Namespace.ID) { update { mounts[mount] = nil } }

    func owns(_ mount: Namespace.ID, for permission: Permission, entry: Entry?, showing access: PermissionAccess) -> Bool {
        isReporting && source?.isCurrent() == true && latest.exposed && presentation?.exposed == true && mounts[mount] == permission && entries[permission] === entry && entry?.access == access
            && !removed.contains(permission) && !resetRequests
    }

    private func update(refresh: Bool = false, changing change: () -> Void = {}) {
        let previous = exchange(&applied, with: latest)
        let members = source?.isCurrent() == true ? latest.permissions : []
        let changed = !removed.isEmpty || entries.count != members.count
        let reset = exchange(&resetRequests, with: false)
        let retired = changed || reset ? replace(members, resetting: reset) : []
        change()
        let active = latest.presented && presentation?.presented == true && !mounts.isEmpty ? source : nil
        let revealed = latest.isKey && previous?.isKey == false || latest.exposed && previous?.exposed == false
        switch (activation, active) {
        case (nil, let source?):
            activation = source.center.addObserver(for: NSApplication.DidBecomeActiveMessage.self) { [weak self] _ in self?.update(refresh: true) }
            restart(source)
        case (.some, nil):
            activation = nil
            isReporting = false
            subscription?.cancel()
        case (.some, let source?) where changed: restart(source)
        case (.some, let source?) where refresh || revealed:
            switch subscription?.events.yield() {
            case nil, .terminated?: restart(source)
            default: ()
            }
        default: ()
        }
        retired.forEach { run in run.cancel() }
    }

    private func replace(_ members: Set<Permission>, resetting: Bool) -> [ActionRun] {
        let prior = entries
        mounts = mounts.filter { _, permission in members.contains(permission) && !removed.contains(permission) }
        entries = Dictionary(
            uniqueKeysWithValues: members.map { permission in
                let held = removed.contains(permission) ? nil : prior[permission]
                return (permission, resetting ? Entry(resetting: held) : held ?? Entry())
            })
        removed.removeAll(keepingCapacity: true)
        return prior.compactMap { permission, entry in entries[permission] === entry ? nil : entry.run }
    }

    // --- [OBSERVATION]

    private func restart(_ source: Source) {
        switch subscription {
        case let held?: held.cancel()
        case nil:
            let (events, trigger) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
            let task = Task<Void, Never>(executorPreference: queue) { [weak self, permissions = latest.permissions, observe = source.observe] in
                let retry = await Self.follow(
                    permissions, events: events, observe: observe, mayRead: { [weak self] in self?.activeSource(for: permissions) != nil },
                    receive: { [weak self] readings, coverage in self?.receive(readings, for: permissions, coverage: coverage) })
                trigger.finish()
                await self?.finished(retry: retry)
            }
            subscription = Subscription(task: task, events: trigger)
        }
    }

    private func finished(retry: Bool) {
        subscription = nil
        update(refresh: retry || Task.isCancelled)
    }

    private func activeSource(for permissions: Set<Permission>) -> Source? {
        update()
        return !Task.isCancelled && activation != nil && latest.permissions == permissions ? source : nil
    }

    private func receive(_ readings: [Permission: Permission.Status], for permissions: Set<Permission>, coverage: Result<Set<Permission>, PrivacyError>) {
        switch activeSource(for: permissions) {
        case let source?:
            readings.forEach { permission, status in entries[permission]?.receive(status, coverage: coverage.map { !$0.contains(permission) }) }
            isReporting = true
            switch coverage {
            case .failure(let error): source.onFailure?(error)
            case .success: ()
            }
        case nil: ()
        }
    }

    @concurrent private nonisolated static func follow(
        _ permissions: Set<Permission>, events: AsyncStream<Void>, observe: @Sendable (Set<Permission>, AsyncStream<Void>) throws(PrivacyError) -> (changes: Changes, unobserved: Set<Permission>),
        mayRead: @MainActor @Sendable () -> Bool, receive: @MainActor @Sendable ([Permission: Permission.Status], Result<Set<Permission>, PrivacyError>) -> Void
    ) async -> Bool {
        let source = await mayRead() && !Task.isCancelled ? Result { () throws(PrivacyError) in try observe(permissions, events) } : nil
        switch source {
        case .success(let live)? where await mayRead() && !Task.isCancelled:
            await live.changes.prefix(while: { _ in !Task.isCancelled }).forEach { readings in await receive(readings, .success(live.unobserved)) }
            return false
        case .failure(let error)? where await mayRead() && !Task.isCancelled:
            let pending = permissions.lazy.prefix { _ in !Task.isCancelled }
            await receive(Dictionary(uniqueKeysWithValues: pending.map { ($0, $0.status()) }), .failure(error))
            var retry = events.makeAsyncIterator()
            return await retry.next() != nil
        default: return false
        }
    }

    // --- [ACTIONS]

    func action(for permission: Permission, policy: Bool, mount: Namespace.ID, openURL: OpenURLAction) -> @MainActor (PermissionAccess.Action, ProgressManager) async -> Void {
        { [weak self] choice, progress in
            switch self?.begin(choice, for: permission, policy: policy, mount: mount, progress: progress)?.request {
            case let request?:
                let outcome: PermissionAccess.Attempt? =
                    switch choice {
                    case .allow: await request([permission], policy).first.map { error in .refreshing(permission, error) }
                    case .settings: await Self.open(permission.settingsURL, using: openURL)
                    }
                self?.complete(outcome, for: permission, progress: progress)
            case nil: ()
            }
        }
    }

    private func begin(_ choice: PermissionAccess.Action, for permission: Permission, policy: Bool, mount: Namespace.ID, progress: ProgressManager) -> Source? {
        switch currentEntry(for: permission, progress: progress) {
        case let entry? where activation != nil && policy == latest.forResponsibleProcess && mounts[mount] == permission && entry.access.action(for: permission) == choice:
            entry.access.attempt = .submitted(choice)
            return source
        default: return nil
        }
    }

    private func complete(_ outcome: PermissionAccess.Attempt?, for permission: Permission, progress: ProgressManager) {
        let entry = currentEntry(for: permission, progress: progress)
        entry?.access.conclude(with: outcome, progress: ObjectIdentifier(progress))
        update(refresh: entry != nil)
    }

    private func currentEntry(for permission: Permission, progress: ProgressManager) -> Entry? {
        update()
        let entry = entries[permission]
        return !Task.isCancelled && entry?.run.progress === progress ? entry : nil
    }

    private static func open(_ url: URL, using openURL: OpenURLAction) async -> PermissionAccess.Attempt? {
        let reply = Deferred<Bool, Never>()
        openURL(url) { accepted in reply.resolve(accepted) }
        return await reply.outcome() == .success(false) ? .unopened : nil
    }
}
