internal import Accessibility
internal import Algorithms
internal import AppKit
internal import Concurrency
public import Foundation
public import Interface
internal import MemberwiseInit
internal import Observation
public import Privacy
public import SwiftUI
internal import Symbols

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
    private let grantedSymbol: SymbolSource
    private let animation: Motion.Timing
    private let isCurrent: @MainActor () -> Bool

    public init(
        _ items: [Item], forResponsibleProcess: Bool = false, grantedSymbol: SymbolSource = .system("checkmark.circle.fill"), animation: Motion.Timing = .micro,
        isCurrent: @escaping @MainActor () -> Bool = { true }
    ) {
        self.items = items.uniqued(on: \.id)
        permissions = Set(self.items.lazy.map(\.id))
        self.forResponsibleProcess = forResponsibleProcess
        self.grantedSymbol = grantedSymbol
        self.animation = animation
        self.isCurrent = isCurrent
    }

    public var body: some View {
        rows(
            observe: { permissions throws(PrivacyError) in try Permission.observe(permissions) }, request: Permission.request(_:forResponsibleProcess:), center: .default,
            announce: { message in AccessibilityNotification.Announcement(message).post() })
    }

    func rows<Changes: AsyncSequence<[Permission: Permission.Status], Never> & Sendable>(
        observe: @escaping @Sendable (Set<Permission>) throws(PrivacyError) -> (changes: Changes, unobserved: Set<Permission>),
        request: @escaping @Sendable ([Permission], Bool) async -> [PrivacyError], center: NotificationCenter, announce: @escaping @MainActor (String) -> Void
    ) -> some View { items.isEmpty ? nil : Rows(list: self, observation: PermissionObservation(observe: observe, request: request, center: center, announce: announce)) }

    private struct Rows<Changes: AsyncSequence<[Permission: Permission.Status], Never> & Sendable>: View {
        @Environment(\.panelPresentation) private var panelPresentation
        @Environment(\.windowObserver) private var windowObserver

        private let list: PermissionList
        @State private var observation: PermissionObservation<Changes>

        init(list: PermissionList, observation: PermissionObservation<Changes>) {
            self.list = list
            _observation = State(initialValue: observation)
        }

        var body: some View {
            let presented = list.isCurrent() && panelPresentation?.wrappedValue != false && windowObserver?.isVisible != false && windowObserver?.isMiniaturized != true
            let input = observation.prepare(list.permissions, forResponsibleProcess: list.forResponsibleProcess, presented: presented, isCurrent: list.isCurrent)
            ForEach(list.items) { item in Row(item: item, grantedSymbol: list.grantedSymbol, animation: list.animation, observation: observation, input: input) }
        }
    }

    private struct Row<Changes: AsyncSequence<[Permission: Permission.Status], Never> & Sendable>: View {
        @Environment(\.actionPresentation) private var actionPresentation
        @Environment(\.motionPolicy) private var motionPolicy
        @Environment(\.openURL) private var openURL
        @Environment(\.renderActivity) private var renderActivity
        @Environment(\.theme) private var theme
        @Environment(\.windowObserver) private var windowObserver

        @AccessibilityFocusState private var isSubjectFocused: Bool
        @AccessibilityFocusState private var isActionFocused: Bool
        @Namespace private var mount
        @State private var bounce = false
        @State private var isInViewport = false

        let item: Item
        let grantedSymbol: SymbolSource
        let animation: Motion.Timing
        let observation: PermissionObservation<Changes>
        let input: PermissionObservation<Changes>.Input

        var body: some View {
            let permission = item.permission
            let entry = observation.entries[permission]
            let access = entry?.access ?? PermissionAccess()
            let action = access.action(for: permission)
            let title = item.title ?? permission.title
            let subject = String(localized: title)
            let animates = motionPolicy.permitsMotion && !renderActivity.isPaused && animation != .instant
            let visible = input.presented && observation.isReporting && windowObserver?.isOccluded != true && !renderActivity.isPaused && isInViewport
            LabeledContent {
                HStack(spacing: theme.spacing.sm) {
                    switch access.reading {
                    case .granted?:
                        Label {
                            Text(access.title)
                        } icon: {
                            Glyph(grantedSymbol).symbolEffect(.bounce, options: .nonRepeating, value: bounce).symbolEffectsRemoved(!animates)
                        }.foregroundStyle(theme.colors.success).accessibilityHidden(true)
                    case nil, .denied?, .notDetermined?, .restricted?, .unavailable?:
                        action == .allow ? nil : Text(access.title).foregroundStyle(theme.colors.secondary).accessibilityHidden(true)
                        if let action, let entry { button(action, for: subject, run: entry.run, animates: animates) }
                    }
                }.motionAnimation(renderActivity.isPaused ? .instant : animation, value: access.reading, fallback: .fade).onGeometryChange(for: Bool.self) { proxy in
                    let bounds = CGRect(origin: .zero, size: proxy.size)
                    return !bounds.isEmpty && bounds.intersects(proxy.bounds(of: .scrollView) ?? bounds)
                } action: { isInside in
                    isInViewport = isInside
                }
            } label: {
                Label {
                    VStack(alignment: .leading, spacing: theme.spacing.xs) {
                        Text(title).foregroundStyle(theme.colors.primary)
                        item.reason.map { reason in Text(reason) }
                        access.guidance(for: subject).map { guidance in Text(guidance) }
                        if observation.unobserved.contains(permission) { Text(LocalizedStringResource("Status updates when you return to this app.", bundle: .module)) }
                    }.foregroundStyle(theme.colors.secondary).fixedSize(horizontal: false, vertical: true)
                } icon: {
                    Glyph(item.symbol).accessibilityHidden(true)
                }.accessibilityElement(children: .combine).accessibilityValue(Text(access.title)).accessibilityFocused($isSubjectFocused).help(Text(item.reason ?? title))
            }.accessibilityElement(children: .contain).onChange(of: ObjectIdentifier(input), initial: true) { observation.attach(mount, to: permission, input: input) }.onDisappear {
                observation.detach(mount, from: permission)
            }.onChange(of: visible ? access : nil) { previous, current in
                switch (previous, current) {
                case (let previous?, let current?) where observation.report(current, since: previous, for: permission, subject: subject, mount: mount):
                    isSubjectFocused = isSubjectFocused || isActionFocused
                    bounce = animates ? !bounce : bounce
                default: ()
                }
            }
        }

        private func button(_ action: PermissionAccess.Action, for subject: String, run: ActionRun, animates: Bool) -> some View {
            let titles = action.titles
            let submit = observation.action(action, for: item.permission, input: input, mount: mount, openURL: openURL)
            let staticProgress = run.isRunning && (!animates || actionPresentation.indicator == nil)
            return AsyncActionButton(staticProgress ? titles.running : titles.idle, run: run, action: submit).transformEnvironment(\.actionPresentation) { presentation in
                presentation.indicator = animates ? presentation.indicator : nil
            }.accessibilityLabel(Text(LocalizedStringResource("\(subject), \(String(localized: titles.idle))", bundle: .module))).accessibilityFocused($isActionFocused)
        }
    }
}

struct PermissionAccess: Equatable, Sendable {
    enum Action: Equatable, Sendable {
        case allow
        case settings

        var titles: (idle: LocalizedStringResource, running: LocalizedStringResource) {
            switch self {
            case .allow: (LocalizedStringResource("Allow", bundle: .module), LocalizedStringResource("Requesting…", bundle: .module))
            case .settings: (LocalizedStringResource("Open System Settings", bundle: .module), LocalizedStringResource("Opening…", bundle: .module))
            }
        }
    }

    enum Attempt: Equatable, Sendable {
        case submitted(Action)
        case refreshing(Permission, PrivacyError)
        case unanswered(PrivacyError)
        case unopened
        case requested
    }

    private(set) var reading: Permission.Status?
    private(set) var decision: Permission.Status?
    var attempt: Attempt?
    private var rejection: ObjectIdentifier?

    var resettingRequest: Self { Self(reading: reading, decision: decision) }

    var title: LocalizedStringResource {
        switch reading {
        case nil: LocalizedStringResource("Checking access", bundle: .module)
        case .granted?: LocalizedStringResource("Allowed", bundle: .module)
        case .denied?: LocalizedStringResource("Denied", bundle: .module)
        case .notDetermined?: LocalizedStringResource("Undecided", bundle: .module)
        case .restricted?: LocalizedStringResource("Restricted", bundle: .module)
        case .unavailable?: LocalizedStringResource("Access unavailable", bundle: .module)
        }
    }

    mutating func observe(_ status: Permission.Status) {
        attempt =
            switch (attempt, status) {
            case (_, .unavailable): attempt
            case (.submitted(.allow)?, .denied) where decision == .notDetermined: attempt
            case (.refreshing(let permission, let error)?, .denied): if case .denied(permission, _) = error { .unanswered(error) } else { nil }
            case (.refreshing(let permission, let error)?, .notDetermined) where decision == .notDetermined: if case .notDetermined(permission, _) = error { .unanswered(error) } else { .requested }
            default: status == decision ? attempt : nil
            }
        reading = status
        decision = status == .unavailable ? decision : status
        rejection = attempt == .unopened ? rejection : nil
    }

    mutating func conclude(with outcome: Attempt?, progress: ObjectIdentifier? = nil) {
        switch attempt {
        case .submitted?:
            attempt = outcome ?? (decision == .notDetermined ? .requested : nil)
            rejection = outcome == .unopened ? progress : nil
        default: ()
        }
    }

    func action(for permission: Permission) -> Action? {
        switch (reading, attempt) {
        case (nil, _), (.granted?, _), (.restricted?, _), (.unavailable?, _): nil
        case (.denied?, .submitted(let action)?), (.notDetermined?, .submitted(let action)?): action
        case (.notDetermined?, nil): permission.isRequestable ? .allow : .settings
        case (.denied?, _), (.notDetermined?, .some): .settings
        }
    }

    func guidance(for subject: String) -> String? {
        switch (attempt, reading) {
        case (.unanswered(let error)?, .denied?): if case .denied = error { error.recoverySuggestion } else { nil }
        case (.unanswered(let error)?, .notDetermined?): if case .notDetermined = error { error.recoverySuggestion } else { nil }
        case (.unopened?, .denied?), (.unopened?, .notDetermined?):
            String(localized: "Couldn’t open System Settings. Open System Settings and turn on \(subject) under Privacy & Security.", bundle: .module)
        default: nil
        }
    }

    func announcement(about subject: String, since previous: Self?) -> String? {
        switch (reading, previous?.decision) {
        case (.granted?, .denied?), (.granted?, .notDetermined?), (.granted?, .restricted?): String(localized: "\(subject) allowed", bundle: .module)
        case (.denied?, .some), (.notDetermined?, .some):
            attempt == .unopened && (previous?.attempt != .unopened || previous?.rejection != rejection) ? String(localized: "Couldn’t open System Settings for \(subject).", bundle: .module) : nil
        default: nil
        }
    }
}

@MainActor @Observable private final class PermissionObservation<Changes: AsyncSequence<[Permission: Permission.Status], Never> & Sendable> {
    @MemberwiseInit final class Input {
        let permissions: Set<Permission>
        let forResponsibleProcess: Bool
        let presented: Bool
    }

    @MainActor @Observable final class Entry {
        let run = ActionRun()
        var access: PermissionAccess

        init(resetting previous: Entry? = nil) { access = previous?.access.resettingRequest ?? PermissionAccess() }

        func receive(_ status: Permission.Status) {
            var next = access
            next.observe(status)
            access = next
        }
    }

    private let observe: @Sendable (Set<Permission>) throws(PrivacyError) -> (changes: Changes, unobserved: Set<Permission>)
    private let request: @Sendable ([Permission], Bool) async -> [PrivacyError]
    private let center: NotificationCenter
    private let announce: @MainActor (String) -> Void

    @ObservationIgnored private var isCurrent: @MainActor () -> Bool = { false }
    @ObservationIgnored private var latest = Input(permissions: [], forResponsibleProcess: false, presented: false)
    @ObservationIgnored private var mounts: [Permission: Namespace.ID] = [:]
    @ObservationIgnored private var removed = Set<Permission>()
    @ObservationIgnored private var resetRequests = false
    @ObservationIgnored private var pending: Task<Void, Never>?
    @ObservationIgnored private var activation: NotificationCenter.ObservationToken?
    @ObservationIgnored private var reader: Task<Void, Never>?
    @ObservationIgnored private var restarting = false

    private(set) var entries: [Permission: Entry] = [:]
    private(set) var isReporting = false
    private(set) var unobserved = Set<Permission>()

    init(
        observe: @escaping @Sendable (Set<Permission>) throws(PrivacyError) -> (changes: Changes, unobserved: Set<Permission>),
        request: @escaping @Sendable ([Permission], Bool) async -> [PrivacyError], center: NotificationCenter, announce: @escaping @MainActor (String) -> Void
    ) {
        self.observe = observe
        self.request = request
        self.center = center
        self.announce = announce
    }

    isolated deinit {
        reader?.cancel()
        entries.values.forEach { entry in entry.run.cancel() }
    }

    func prepare(_ permissions: Set<Permission>, forResponsibleProcess: Bool, presented: Bool, isCurrent: @escaping @MainActor () -> Bool) -> Input {
        self.isCurrent = isCurrent
        let sameMembers = latest.permissions == permissions
        let changedPolicy = latest.forResponsibleProcess != forResponsibleProcess
        let changed = !sameMembers || changedPolicy || latest.presented != presented
        resetRequests = resetRequests || changedPolicy
        removed.formUnion(sameMembers ? [] : latest.permissions.subtracting(permissions))
        pending =
            changed && !latest.permissions.isEmpty && pending == nil
            ? Task { [weak self] in
                self?.pending = nil
                self?.update()
            } : pending
        latest = changed ? Input(permissions: permissions, forResponsibleProcess: forResponsibleProcess, presented: presented) : latest
        return latest
    }

    func attach(_ mount: Namespace.ID, to permission: Permission, input: Input) { update { mounts[permission] = input === latest && isCurrent() ? mount : mounts[permission] } }

    func detach(_ mount: Namespace.ID, from permission: Permission) { update { mounts[permission] = mounts[permission] == mount ? nil : mounts[permission] } }

    private func update(refresh: Bool = false, changing change: () -> Void = {}) {
        let membersChanged = !removed.isEmpty || entries.count != latest.permissions.count
        let policyChanged = exchange(&resetRequests, with: false)
        let retired = membersChanged || policyChanged ? replaceEntries(policyChanged: policyChanged) : []
        change()
        let active = latest.presented && !mounts.isEmpty && isCurrent()
        switch activation {
        case nil where active:
            activation = center.addObserver(for: NSApplication.DidBecomeActiveMessage.self) { [weak self] _ in self?.update(refresh: true) }
            restart()
        case .some where !active:
            activation = nil
            isReporting = false
            restarting = false
            reader?.cancel()
        case .some where membersChanged || refresh: restart()
        default: ()
        }
        retired.forEach { run in run.cancel() }
    }

    private func replaceEntries(policyChanged: Bool) -> [ActionRun] {
        let prior = entries
        removed.forEach { permission in mounts[permission] = nil }
        entries = Dictionary(
            uniqueKeysWithValues: latest.permissions.map { permission in
                let held = removed.contains(permission) ? nil : prior[permission]
                return (permission, policyChanged ? Entry(resetting: held) : held ?? Entry())
            })
        removed.removeAll(keepingCapacity: true)
        return prior.compactMap { permission, entry in entries[permission] === entry ? nil : entry.run }
    }

    private func restart() {
        switch reader {
        case let current?:
            restarting = true
            current.cancel()
        case nil:
            reader = Task { [weak self, permissions = latest.permissions, observe] in
                defer { self?.finished() }
                await Self.follow(
                    permissions, observe: observe, mayRead: { [weak self] in self?.accepts(permissions) == true },
                    receive: { [weak self] readings, unobserved in
                        let owner = self?.accepts(permissions) == true ? self : nil
                        readings.forEach { permission, status in owner?.entries[permission]?.receive(status) }
                        owner?.unobserved = unobserved
                        owner?.isReporting = true
                    })
            }
        }
    }

    private func accepts(_ permissions: Set<Permission>) -> Bool {
        update()
        return activation != nil && !Task.isCancelled && permissions == latest.permissions
    }

    private func finished() {
        reader = nil
        let requested = exchange(&restarting, with: false)
        switch activation {
        case .some where requested && isCurrent(): restart()
        default: ()
        }
    }

    @concurrent private nonisolated static func follow(
        _ permissions: Set<Permission>, observe: @Sendable (Set<Permission>) throws(PrivacyError) -> (changes: Changes, unobserved: Set<Permission>), mayRead: @MainActor @Sendable () -> Bool,
        receive: @MainActor @Sendable ([Permission: Permission.Status], Set<Permission>) -> Void
    ) async {
        let opening = await mayRead() && !Task.isCancelled ? Result { () throws(PrivacyError) in try observe(permissions) } : nil
        switch opening {
        case .success(let source)? where await mayRead() && !Task.isCancelled:
            await source.changes.prefix(while: { _ in !Task.isCancelled }).forEach { readings in await receive(readings, source.unobserved) }
        case .failure? where await mayRead() && !Task.isCancelled:
            await receive(Dictionary(uniqueKeysWithValues: permissions.lazy.map { permission in (permission, permission.status()) }), permissions)
        default: ()
        }
    }

    func action(_ choice: PermissionAccess.Action, for permission: Permission, input: Input, mount: Namespace.ID, openURL: OpenURLAction) -> @MainActor (ProgressManager) async -> Void {
        { [weak self, request] progress in
            switch self?.entry(for: permission, progress: progress)?.access.action(for: permission) {
            case choice? where input === self?.latest && self?.activation != nil && self?.mounts[permission] == mount && !Task.isCancelled:
                self?.entries[permission]?.access.attempt = .submitted(choice)
                let outcome: PermissionAccess.Attempt? =
                    switch choice {
                    case .allow: await request([permission], input.forResponsibleProcess).first.map { error in .refreshing(permission, error) }
                    case .settings: await Self.open(permission.settingsURL, using: openURL)
                    }
                let entry = self?.entry(for: permission, progress: progress)
                entry?.access.conclude(with: !Task.isCancelled && self?.activation != nil ? outcome : nil, progress: ObjectIdentifier(progress))
                self?.update(refresh: entry != nil)
            default: ()
            }
        }
    }

    private func entry(for permission: Permission, progress: ProgressManager) -> Entry? {
        update()
        let entry = entries[permission]
        return entry?.run.progress === progress ? entry : nil
    }

    private static func open(_ url: URL, using openURL: OpenURLAction) async -> PermissionAccess.Attempt? {
        let reply = Deferred<Bool, Never>()
        openURL(url) { accepted in reply.resolve(accepted) }
        return await reply.outcome() == .success(false) ? .unopened : nil
    }

    func report(_ current: PermissionAccess, since previous: PermissionAccess, for permission: Permission, subject: String, mount: Namespace.ID) -> Bool {
        switch current.announcement(about: subject, since: previous) {
        case let message? where latest.presented && mounts[permission] == mount && entries[permission]?.access == current && isReporting && isCurrent():
            announce(message)
            return current.reading == .granted
        default: return false
        }
    }
}
