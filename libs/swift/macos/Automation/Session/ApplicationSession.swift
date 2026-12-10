import AppKit
import AppleEvents
import Applications
@unsafe @preconcurrency import ApplicationServices.HIServices
import AsyncAlgorithms
import CasePaths
import CasePathsCore
import Concurrency
import Diagnostics
import Dispatch
import Encoding
import Files
package import Foundation
import Logging
import OrderedCollections
package import Processes
import Synchronization
import System
import WindowLayout
import WindowServer

// --- [CONSTANTS] -----------------------------------------------------------------------

let sessionNotifications: [NSAccessibility.Notification] = [
    .focusedWindowChanged, .mainWindowChanged, .windowCreated, .windowMoved, .windowResized, .windowMiniaturized,
    .windowDeminiaturized, .focusedUIElementChanged, .valueChanged, .selectedChildrenChanged, .selectedTextChanged,
    .rowCountChanged, .selectedRowsChanged, .rowExpanded, .rowCollapsed, .drawerCreated, .sheetCreated,
    .menuOpened, .menuClosed, .titleChanged, .layoutChanged, .announcementRequested, .uiElementDestroyed,
    .focusedTabChanged, .remoteApplicationElementsAdded, .remoteApplicationElementsRemoved, .eventProcessed, .mainThreadIdle,
]

let passiveSessionNotifications: Set<NSAccessibility.Notification> = [.windowCreated, .drawerCreated, .sheetCreated]

let processedSessionNotifications: [NSAccessibility.Attribute: NSAccessibility.Notification] = [
    .supportsEventProcessedNotification: .eventProcessed,
    .supportsMainThreadIdleNotification: .mainThreadIdle,
]

let windowNamingNotifications: Set<NSAccessibility.Notification> = [.windowCreated, .focusedWindowChanged, .mainWindowChanged, .titleChanged]

let invalidatingNotifications: Set<NSAccessibility.Notification> = [
    .windowCreated, .drawerCreated, .sheetCreated, .uiElementDestroyed, .layoutChanged, .rowCountChanged,
    .rowExpanded, .rowCollapsed, .selectedChildrenChanged, .focusedTabChanged,
    .remoteApplicationElementsAdded, .remoteApplicationElementsRemoved,
]

let windowSelectionNotifications: Set<NSAccessibility.Notification> = [.mainWindowChanged, .focusedWindowChanged, .focusedTabChanged]
let menuVisibilityNotifications: Set<NSAccessibility.Notification> = [.menuOpened, .menuClosed]
let movingNotifications: Set<NSAccessibility.Notification> = [.windowMoved, .windowResized, .moved, .resized]
let maxSessionHandleEntries = 16_384
private let sessionLogger = Logger(label: String(reflecting: ApplicationSession.self))

// --- [SERVICES] ------------------------------------------------------------------------

package actor ApplicationSession {
    // --- [TYPES]

    package enum ObservationMode: String, Decodable, Sendable {
        case passive
        case active
    }

    enum Assistance {
        case undecided
        case manual
        case unmanaged
    }

    @CasePathable
    enum Message: Sendable {
        case state(InstanceState)
        case event(InstanceEvent)
        case observation(SessionSnapshot)
        case failure(AutomationError)
    }

    enum Processed: Sendable {
        case event(userData: Int64, stateID: Int64)
        case idle

        init?(_ name: NSAccessibility.Notification, fields: [NSAccessibility.NotificationUserInfoKey: Any], from process: pid_t) {
            switch (name, fields[.eventSourceProcessID] as? pid_t, fields[.eventSourceUserData] as? Int64, fields[.eventSourceStateID] as? Int64) {
                case (.mainThreadIdle, _, _, _): self = .idle
                case (.eventProcessed, .some(process), .some(let userData), .some(let stateID)): self = .event(userData: userData, stateID: stateID)
                case (_, _, _, _): return nil
            }
        }
    }

    package struct SessionSnapshot: Encodable, Sendable {
        let instance: ProcessInstance
        let identifier: String?
        let language: String
        let observation: InterfaceSnapshot
    }

    @TaggedEncodable
    package enum ActivationState: Equatable, Sendable {
        case foreground
        case background
        case restored(back: Bool)
    }

    struct ActionTarget: Sendable {
        let window: CGWindowID?
        let control: Int?
        let placed: [Int: CGWindowID]
    }

    final class TableDescriptor {
        let raw: FileDescriptor

        init(_ descriptor: FileDescriptor) {
            raw = descriptor
        }

        deinit {
            do throws(Errno) {
                try raw.closeTyped()
            } catch {
                sessionLogger.error("Failed to close locator table descriptor", error: error)
            }
        }
    }

    // --- [CONSTANTS]

    @TaskLocal static var stepping = false

    static let tables: URL = .temporaryDirectory.appending(component: String(reflecting: ApplicationSession.self), directoryHint: .isDirectory)

    // --- [PROPERTIES]

    package nonisolated let instance: Instance
    let connection: ServerConnection
    let build: String?
    package var language: Locale.Language
    let applicationElement: AXUIElement
    let serial: ProcessSerial?

    private let queue: DispatchSerialQueue
    var observer: Result<ElementObservation, AutomationError>?
    let updates: (stream: AsyncStream<Void>, continuation: AsyncStream<Void>.Continuation) = AsyncStream.makeStream(bufferingPolicy: .bufferingNewest(1))
    let pendingNotifications: Mutex<[AXUIElement: Set<NSAccessibility.Notification>]> = Mutex([:])
    let noticed: Mutex<(announced: [(text: String, priority: InstanceEvent.Change.Priority?)], waiting: [NSAccessibility.Notification: [UUID: AsyncStream<Void>.Continuation]]?)> = Mutex(([], [:]))
    let subscribers: Mutex<[UUID: AsyncStream<Message>.Continuation]?> = Mutex([:])
    let processing: Mutex<[UUID: AsyncStream<Processed>.Continuation]?> = Mutex([:])
    let windowUpdates: (stream: AsyncStream<Void>, continuation: AsyncStream<Void>.Continuation) = AsyncStream.makeStream(bufferingPolicy: .bufferingNewest(1))
    var deferredNotifications: [AXUIElement: Set<NSAccessibility.Notification>] = [:]
    var closed = false
    var reordered = false
    var lowered: Set<CGWindowID> = []
    var stepWindows: Set<CGWindowID> = []
    var revealing = false
    var quitSent = false
    var windowsChanged = false
    var rows: [InstanceState.Window] = []
    var windowLedger = WindowLedger<CGWindowID>()
    var cycleStore = CycleProgressStore<CGWindowID, String, Int>()
    var stashLedger = StashLedger<CGWindowID>()
    let motionCoordinator = FrameMotionCoordinator()
    var arrangementWindows: [CGWindowID: AXUIElement] = [:]
    var mode: ObservationMode = .passive
    var assistance: Assistance = .undecided
    var observations: [NotificationCenter.ObservationToken] = []
    var answered: Set<NSAccessibility.Notification> = []
    var supported: Set<NSAccessibility.Notification>?
    var notifiedWindows: OrderedDictionary<CGWindowID, AXUIElement> = [:]
    var table: [AXUIElement: Int] = [:]
    var handles: [AXUIElement?] = []
    var locators: OrderedSet<Locator>
    let tableFile: (url: URL, handle: Result<TableDescriptor, AutomationError>)
    var located: [Int: Int] = [:]
    var scrolled: Set<Int> = []
    var steps: (running: Int, waiting: [CheckedContinuation<Void, Never>]) = (0, [])
    var drawn: [Int: (window: CGWindowID, frame: CGRect)] = [:]
    var owners: [Int: Int] = [:]
    var controls: [Int: (control: Control, container: Int)] = [:]
    var lists: [Int: Int] = [:]
    var open: OrderedDictionary<Int, Container> = [:]
    var secured: [Int: InstanceEvent.Answer] = [:]
    var sent: [Int: InterfaceSnapshot] = [:]
    var openedBy: [Int: (control: Control, container: Int)] = [:]
    var bars: [Container] = []
    var focused: Int?
    var activation: (active: Bool, hidden: Bool)
    var unanswered: ContinuousClock.Instant?
    var sampling: (began: ContinuousClock.Instant, task: Task<Void, Never>)?
    var sequence = 0
    var state: InstanceState
    var living: Task<Void, Never>?
    var tasks: [Task<Void, Never>] = []
    var openCommandDocuments: OrderedSet<URL> = []

    package nonisolated var unownedExecutor: UnownedSerialExecutor {
        unsafe queue.asUnownedSerialExecutor()
    }

    package var current: InstanceState { state }

    // --- [INITIALIZATION]

    init(_ instance: Instance, connection: ServerConnection) {
        self.instance = instance
        self.connection = connection
        let bundle: Bundle? = instance.bundleURL.flatMap(Bundle.init(url:))
        let preferred: [String]? = bundle?.bundleIdentifier.flatMap { identifier in
            CFPreferencesCopyAppValue("AppleLanguages" as CFString, identifier as CFString) as? [String]
        }
        let localization: String? = bundle.flatMap { bundle in
            Bundle.preferredLocalizations(from: bundle.localizations, forPreferences: preferred).first ?? bundle.developmentLocalization
        }
        language = localization.map { localization in Locale.Language(identifier: Locale.canonicalLanguageIdentifier(from: localization)) } ?? Locale.current.language
        build = bundle?.object(forInfoDictionaryKey: kCFBundleVersionKey as String) as? String
        applicationElement = AXUIElement.application(for: instance.process.pid)
        activation = (instance.isActive, instance.isHidden)
        state = .running(InstanceState.Activity(status: .launching, active: instance.isActive, windows: [], usage: nil, statusItems: nil))
        serial = ProcessSerial(process: instance.process.pid)
        queue = DispatchSerialQueue(label: "\(String(reflecting: Self.self)) \(instance.process)")
        let file: URL = Self.tables.appending(component: instance.process.rawValue)
        let loaded = Result { () throws -> (OrderedSet<Locator>, TableDescriptor) in
            let decoder = JSONDecoder()
            let lines: [Data] = try file.ifPresent { () throws -> Data in try Data(contentsOf: file) }?.split(separator: UInt8(ascii: "\n")) ?? []
            let seed = OrderedSet(try lines.map { line throws -> Locator in Locator(steps: try decoder.decode([Locator.Step].self, from: line)) })
            try FileManager.default.createDirectory(at: Self.tables, withIntermediateDirectories: true)
            let descriptor = try FileDescriptor.open(FilePath(file.path(percentEncoded: false)), .writeOnly, options: [.append, .create, .closeOnExec], permissions: .ownerReadWrite)
            return (seed, TableDescriptor(descriptor))
        }
        switch loaded {
            case .success(let pair):
                locators = pair.0
                tableFile = (file, .success(pair.1))
            case .failure(let error):
                locators = []
                tableFile = (file, .failure(AutomationError(subject: file.path(percentEncoded: false), cause: error)))
        }
    }

    // --- [LIFECYCLE]

    func start(windows notices: AsyncStream<Result<SessionRegistry.Notice, AutomationError>>, ending: @escaping @Sendable () async -> Void) {
        let process: pid_t = instance.process.pid
        let own: pid_t = getpid()
        observer = Result { () throws(AutomationError) -> ElementObservation in
            try ElementObservation(process: process, connectionID: connection.sharedConnectionID) { [weak self] element, name, fields in
                guard let self else { return }
                let processed: Bool = processedSessionNotifications.values.contains(name)
                if processed, let report = Processed(name, fields: fields, from: own) {
                    for span in processing.withLock({ held in Array((held ?? [:]).values) }) { span.yield(report) }
                }
                guard !processed else { return }
                let named: [AXUIElement] = [NSAccessibility.NotificationUserInfoKey.uiElements, .remoteApplicationElements]
                    .flatMap { key in (fields[key] as? [AnyObject])?.compactMap(AXUIElement.decode) ?? [] }
                let announcement: String? = name == .announcementRequested ? (fields[.announcement] as? NSAttributedString)?.string ?? (fields[.announcement] as? String) : nil
                let priority: InstanceEvent.Change.Priority? = (fields[.priority] as? Int).flatMap(AXPriority.init(rawValue:)).flatMap(InstanceEvent.Change.Priority.init)
                let cleared: Set<NSAccessibility.Notification> = menuVisibilityNotifications.contains(name) ? menuVisibilityNotifications : []
                pendingNotifications.withLock { pending in
                    for changed in named.isEmpty ? [element] : named {
                        pending[changed, default: []].subtract(cleared)
                        pending[changed, default: []].insert(name)
                    }
                }
                let waiters: [AsyncStream<Void>.Continuation] = noticed.withLock { noticed in
                    noticed.announced += announcement.map { text in [(text, priority)] } ?? []
                    return Array((noticed.waiting?[name] ?? [:]).values)
                }
                for waiter in waiters { waiter.yield() }
                updates.continuation.yield()
            }
        }
        let spoken: String? = applicationElement.rawAttribute(.preferredLanguage).value as? String
        if let spoken, !spoken.isEmpty {
            language = Locale.Language(identifier: Locale.canonicalLanguageIdentifier(from: spoken))
        }
        let workspace = NSWorkspace.shared
        let workspaceCenter = workspace.notificationCenter
        let onWorkspaceChange: @MainActor (NSRunningApplication) -> Void = { [updates] application in
            if application.processIdentifier == process { updates.continuation.yield() }
        }
        observations = [
            workspaceCenter.addObserver(of: workspace, for: NSWorkspace.DidActivateApplicationMessage.self) { message in onWorkspaceChange(message.application) },
            workspaceCenter.addObserver(of: workspace, for: NSWorkspace.DidDeactivateApplicationMessage.self) { message in onWorkspaceChange(message.application) },
            workspaceCenter.addObserver(of: workspace, for: NSWorkspace.DidHideApplicationMessage.self) { message in onWorkspaceChange(message.application) },
            workspaceCenter.addObserver(of: workspace, for: NSWorkspace.DidUnhideApplicationMessage.self) { message in onWorkspaceChange(message.application) },
            workspaceCenter.addObserver(of: workspace, for: NSWorkspace.DidLaunchApplicationMessage.self) { message in onWorkspaceChange(message.application) },
        ]
        refresh()
        living = Task {
            let ended = AsyncStream<Void> { continuation in
                let watcher = Task {
                    for await updatedState in self.instance.lifetime(clock: SuspendingClock()) {
                        self.publish(updatedState)
                        if updatedState.is(\.exited) || updatedState.is(\.failed) { continuation.yield() }
                    }
                    continuation.finish()
                }
                let ax = Task {
                    for await _ in self.updates.stream { _ = self.update() }
                }
                let windowEvents = Task {
                    for await delivered in notices { self.note(delivered) }
                }
                let windowPoller = Task {
                    for await _ in self.windowUpdates.stream { self.refresh() }
                }
                continuation.onTermination = { _ in
                    watcher.cancel()
                    ax.cancel()
                    windowEvents.cancel()
                    windowPoller.cancel()
                }
            }
            for await _ in ended { break }
            await self.close()
            await ending()
        }
    }

    func finish() async {
        guard let living else { return }
        living.cancel()
        await living.value
    }

    private func close() async {
        closed = true
        windowLedger = WindowLedger()
        cycleStore = CycleProgressStore()
        stashLedger = StashLedger()
        motionCoordinator.cancelAll()
        arrangementWindows.removeAll()
        for waiter in exchange(&steps.waiting, with: []) { waiter.resume() }
        if !instance.process.hasExited { relinquish() }
        observer = nil
        for token in exchange(&observations, with: []) { NSWorkspace.shared.notificationCenter.removeObserver(token) }
        updates.continuation.finish()
        windowUpdates.continuation.finish()
        do {
            if instance.process.hasExited { _ = try tableFile.url.ifPresent { () throws in try FileManager.default.removeItem(at: tableFile.url) } }
        } catch {
            send(.failure(AutomationError(subject: tableFile.url.path(percentEncoded: false), cause: error)))
        }
        let ending: [UUID: AsyncStream<Message>.Continuation] = subscribers.withLock { held in held.take() } ?? [:]
        for subscriber in ending.values { subscriber.finish() }
        let waiting: [NSAccessibility.Notification: [UUID: AsyncStream<Void>.Continuation]] = noticed.withLock { noticed in noticed.waiting.take() } ?? [:]
        for waiter in waiting.values.flatMap(\.values) { waiter.finish() }
        let spans: [UUID: AsyncStream<Processed>.Continuation] = processing.withLock { held in held.take() } ?? [:]
        for span in spans.values { span.finish() }
        let running: [Task<Void, Never>] = exchange(&tasks, with: []) + [exchange(&sampling, with: nil)?.task].compactMap(\.self)
        for task in running { task.cancel() }
        for task in running { await task.value }
    }

    // --- [MODE]

    package func setActive() {
        mode = .active
        register()
        updates.continuation.yield()
    }

    package func setPassive() {
        mode = .passive
        relinquish()
        register()
    }

    func register() {
        guard case .success(let observer) = observer else { return }
        if mode == .active, supported == nil {
            let read = applicationElement.attributes(Array(processedSessionNotifications.keys))
            supported = read.answer == .success ? Set(processedSessionNotifications.filter { attribute, _ in read.values[attribute]?.bool == true }.values) : nil
        }
        let spanning: Bool = processing.withLock { held in held?.isEmpty == false }
        let unwanted: Set<NSAccessibility.Notification> = Set(processedSessionNotifications.values).subtracting(supported ?? []).union(spanning ? [] : [.mainThreadIdle])
        let wanted: Set<NSAccessibility.Notification> = mode == .active ? Set(sessionNotifications).subtracting(unwanted) : passiveSessionNotifications
        let added: [(notification: NSAccessibility.Notification, answer: AXError)] =
            sessionNotifications
            .filter { notification in wanted.contains(notification) && !answered.contains(notification) }
            .map { notification in (notification, observer.addNotification(notification, for: applicationElement)) }
        let staleNotifications = answered.subtracting(wanted)
        let removed: [(notification: NSAccessibility.Notification, answer: AXError)] =
            staleNotifications
            .filter { notification in steps.running == 0 || notification == .mainThreadIdle }
            .map { notification in (notification, observer.removeNotification(notification, for: applicationElement)) }
        answered.formUnion(added.compactMap { entry in entry.answer == .cannotComplete ? nil : entry.notification })
        answered.subtract(removed.compactMap { entry in entry.answer == .cannotComplete ? nil : entry.notification })
        for (notification, answer) in added + removed
        where ![AXError.success, .cannotComplete, .notificationUnsupported, .notificationAlreadyRegistered, .notificationNotRegistered].contains(answer) {
            send(.failure(AutomationError(answer, subject: "\(notification.rawValue) of \(instance.displayName)", process: instance.process.pid)))
        }
    }

    func relinquish() {
        if case .manual = assistance {
            _ = manuallyAccessible(false)
            assistance = .undecided
        }
    }

    func manuallyAccessible(_ enabled: Bool) -> AutomationError? {
        let answer = applicationElement.writeAttribute(.manualAccessibility, value: enabled as CFBoolean)
        if answer == .success || answer == .attributeUnsupported || answer == .notImplemented { return nil }
        return AutomationError(answer, subject: "AXManualAccessibility of \(instance.displayName)", process: instance.process.pid)
    }

    // --- [WINDOWS_AND_STATE]

    private func note(_ notice: Result<SessionRegistry.Notice, AutomationError>) {
        guard !closed else { return }
        switch notice {
            case .failure(let failure):
                send(.failure(failure))
            case .success(let received):
                switch received.notification {
                    case .appUnresponsive, .appResponsive:
                        _ = update()
                    case .created, .destroyed, .shown, .hidden:
                        if received.notification == .destroyed, let number = received.window { forgetArrangement(of: number) }
                        windowsChanged = true
                        windowUpdates.continuation.yield()
                        updates.continuation.yield()
                    default:
                        reordered = reordered || received.notification == .reordered
                        windowUpdates.continuation.yield()
                }
        }
    }

    func refresh() {
        guard !closed else { return }
        let process: pid_t = instance.process.pid
        let catalog = WindowCatalog(connection: connection)
        let listedResult = Result { () throws(AutomationError) in
            try InstanceState.Window.all(.optionAll, catalog: catalog, of: process, remote: true)
        }
        guard case .success(let listed) = listedResult else {
            if case .failure(let error) = listedResult { send(.failure(error)) }
            return
        }
        let ordered: Bool = exchange(&reordered, with: false)
        let running: InstanceState.Activity? = state[case: \.running]
        let blocking: Bool = running?.status.is(\.unresponsive) == true
        let before: [CGWindowID: InstanceState.Window] = Dictionary(windows(blocking: blocking).map { row in (row.number, row) }) { first, _ in first }
        rows = listed
        let numbered: Set<CGWindowID> = Set(listed.map(\.number))
        notifiedWindows = notifiedWindows.filter { number, _ in numbered.contains(number) }
        let shown: [InstanceState.Window] = windows(blocking: blocking)
        let after: [CGWindowID: InstanceState.Window] = Dictionary(shown.map { row in (row.number, row) }) { first, _ in first }
        let numbers: OrderedSet<CGWindowID> = OrderedSet(shown.map(\.number) + before.keys.sorted())
        let events: [(change: WindowNotification, window: InstanceState.Window)] = numbers.flatMap { number -> [(WindowNotification, InstanceState.Window)] in
            guard let row = after[number] ?? before[number] else { return [] }
            let changes: [WindowNotification] =
                switch (before[number], after[number]) {
                    case (.none, .some): [.created]
                    case (.some, .none): [.destroyed]
                    case (.some(let held), .some(let read)):
                        [
                            held.onScreen != read.onScreen && (read.spaces.isEmpty || held.hidden != read.hidden) ? (read.onScreen ? .shown : .hidden) : nil,
                            held.layer != read.layer ? .levelChanged : nil,
                            held.frame.origin != read.frame.origin ? .moved : nil,
                            held.frame.size != read.frame.size ? .resized : nil,
                            Set(read.spaces.map(\.id)).isSubset(of: held.spaces.map(\.id)) ? nil : .addedToSpace,
                            Set(held.spaces.map(\.id)).isSubset(of: read.spaces.map(\.id)) ? nil : .removedFromSpace,
                        ].compactMap(\.self)
                    case (.none, .none): []
                }
            return changes.map { change in (change, row) }
        }
        for event in events where event.window.container == nil || ![WindowNotification.created, .destroyed, .moved, .resized].contains(event.change) {
            emit(.window(change: event.change, window: event.window))
        }
        let gone: [CGWindowID: Bool] = Dictionary(
            events.compactMap { event -> (CGWindowID, Bool)? in
                switch event.change {
                    case .destroyed: (event.window.number, true)
                    case .hidden: (event.window.number, false)
                    default: nil
                }
            }
        ) { first, second in first || second }
        for (number, destroyed) in gone where destroyed { forgetArrangement(of: number) }
        for container in open.values {
            switch (container.window.flatMap { number in gone[number] }, container.kind) {
                case (true?, _), (false?, .menu): shut(container)
                case (false?, _), (nil, _): continue
            }
        }
        if case .running(var activity) = state {
            activity.windows = windows(blocking: blocking)
            publish(.running(activity))
        }
        let appeared: [CGWindowID] = events.filter { event in [WindowNotification.shown, .created].contains(event.change) }.map(\.window.number)
        if steps.running > 0 { stepWindows.formUnion(appeared) }
        if mode == .active, ordered || !appeared.isEmpty { reorder() }
    }

    private func reorder() {
        let process: pid_t = instance.process.pid
        let frontResult = Result { () throws(AutomationError) in try AutomationError.mapping { try ProcessSerial.frontProcess() } }
        guard case .success(let front) = frontResult else {
            if case .failure(let error) = frontResult { send(.failure(error)) }
            return
        }
        let catalog = WindowCatalog(connection: connection)
        let normalResult = Result { () throws(AutomationError) in
            try InstanceState.Window.all([.optionOnScreenOnly, .excludeDesktopElements], catalog: catalog)
                .filter { row in row.layer == CGWindowLevelForKey(.normalWindow) }
        }
        guard case .success(let normal) = normalResult else {
            if case .failure(let error) = normalResult { send(.failure(error)) }
            return
        }
        let ahead: Int = front == process ? 0 : normal.firstIndex { row in row.owner == front } ?? 0
        let aheadNumbers: [CGWindowID] = normal[..<ahead].filter { row in row.owner == process }.map(\.number)
        let covering: Set<CGWindowID> = Set(aheadNumbers)
        let raised: Bool = !covering.isSubset(of: lowered) && covering.isDisjoint(with: stepWindows)
        lowered = raised ? covering : lowered.intersection(covering)
        if raised { _ = instance.unhide() }
    }

    func update() -> InstanceState {
        guard !closed else { return state }
        let subject: String = instance.displayName
        let noticedNow: [AXUIElement: Set<NSAccessibility.Notification>] = pendingNotifications.withLock { held in exchange(&held, with: [:]) }
        for (number, element) in arrangementWindows where noticedNow[element]?.contains(.uiElementDestroyed) == true { forgetArrangement(of: number) }
        let marked: [AXUIElement: Set<NSAccessibility.Notification>] = exchange(&deferredNotifications, with: [:]).merging(noticedNow) { kept, read in
            (read.isDisjoint(with: menuVisibilityNotifications) ? kept : kept.subtracting(menuVisibilityNotifications)).union(read)
        }
        let announced: [(text: String, priority: InstanceEvent.Change.Priority?)] = noticed.withLock { noticed in exchange(&noticed.announced, with: []) }
        for (text, priority) in announced { emit(.announced(text: text, priority: priority)) }
        let now: (active: Bool, hidden: Bool) = (instance.isActive, instance.isHidden)
        if now.active != activation.active { emit(.frontmost(active: now.active)) }
        if now.hidden != activation.hidden { emit(.hidden(hidden: now.hidden)) }
        if revealing, now.hidden { _ = instance.unhide() }
        revealing = revealing && !now.hidden && !now.active
        activation = now
        if marked.values.contains(where: { names in names.contains(.titleChanged) }) { windowUpdates.continuation.yield() }
        let read = Result { () throws(AutomationError) -> InstanceState.Activity in
            let thread: MainThread =
                switch Result(catching: { () throws(Errno) in try MainThread(of: instance.process) }) {
                    case .success(let thread): thread
                    case .failure(let error): throw AutomationError(subject: subject, reason: .system(error))
                }
            let pending: Duration? = try AutomationError.mapping { try serial?.pendingEventAge() }
            let held: Bool = [.stopped, .traced].contains(thread.state) || pending != nil
            let running: InstanceState.Activity? = state[case: \.running]
            let standing: Bool = running?.status.is(\.unresponsive) == true
            let inFlight: Duration? = [unanswered, sampling?.began].compactMap(\.self).min().map { began in began.duration(to: .now) }
            let stalled: Bool =
                switch (pending, inFlight) {
                    case (.none, _): false
                    case (.some, .none): true
                    case (.some(let age), .some(let asked)): standing || asked < age
                }
            if held { deferredNotifications = marked }
            do throws(AutomationError) {
                if !held, instance.activationPolicy != .prohibited || !marked.isEmpty { try reconcile(marked) }
                let writes: Bool = if case .undecided = assistance { !held && mode == .active } else { false }
                let accepts: Bool = try writes ? applicationElement.settable(.manualAccessibility) : false
                let refused: AutomationError? = accepts ? manuallyAccessible(true) : nil
                if let refused, refused.reason.is(\.unanswered) || refused.reason.is(\.unansweredMayHaveRun) || refused.reason == .system(.noSuchProcess) { throw refused }
                if writes { assistance = accepts && refused == nil ? .manual : .unmanaged }
                if let refused { send(.failure(refused)) }
            } catch  where error.reason.is(\.unanswered) || error.reason.is(\.unansweredMayHaveRun) {
                deferredNotifications = marked
            }
            let ready: Bool = instance.isFinishedLaunching || open.values.contains(where: \.prompting)
            let status: InstanceState.Activity.Status =
                switch (stalled, ready) {
                    case (true, _): .unresponsive(thread: thread.state)
                    case (false, false): .launching
                    case (false, true): .responding
                }
            let began: ResourceUsage? = state[case: \.running]?.usage?[case: \.success]?.start
            let usage: Result<ResourceUsage.Interval, Errno>? =
                stalled
                ? Result { () throws(Errno) -> ResourceUsage.Interval in
                    let start: ResourceUsage = if let began { began } else { try ResourceUsage(of: instance.process) }
                    return try ResourceUsage.Interval(since: start)
                } : nil
            return InstanceState.Activity(status: status, active: activation.active, windows: windows(blocking: stalled), usage: usage, statusItems: nil)
        }
        switch read {
            case .success(let activity): publish(.running(activity))
            case .failure(let failure): publish(.failed(failure: failure))
        }
        return state
    }

    func windows(blocking: Bool) -> [InstanceState.Window] {
        let placed: [CGWindowID: [Container]] = Dictionary(grouping: open.values.filter { container in container.window != nil }) { container in
            container.window ?? kCGNullWindowID
        }
        return rows.map { row in
            let held: [Container] = placed[row.number] ?? []
            var described: InstanceState.Window = row.described(
                by: held.first { container in container.parent == nil } ?? held.first,
                blocking: (blocking || quitSent) && row.onScreen && row.layer == CGWindowLevelForKey(.modalPanelWindow),
            )
            described.prompting = described.prompting || held.contains(where: \.prompting)
            return described
        }
    }

    func publish(_ next: InstanceState) {
        guard !state.is(\.exited) || next.is(\.exited), next[case: \.failed]?.reason != .system(.noSuchProcess) else { return }
        let before: InstanceState.Activity? = state[case: \.running]
        let after: InstanceState.Activity? = next[case: \.running]
        if let after, after.status != before?.status { emit(.status(status: after.status)) }
        if mode == .active, sampling == nil, after?.status.is(\.unresponsive) == true, before?.status.is(\.unresponsive) != true {
            let process: ProcessInstance = instance.process
            sampling = (
                ContinuousClock.now,
                Task {
                    let sampled: Result<URL, DiagnosticError> = await Result { () async throws(DiagnosticError) -> URL in
                        try await ProcessSampler.sample(process, for: messagingTimeout)
                    }
                    let currentRunning: InstanceState.Activity? = self.state[case: \.running]
                    if currentRunning?.status.is(\.unresponsive) == true { self.emit(sampled.map(InstanceEvent.Change.sampled(report:))) }
                    self.sampling = nil
                    _ = self.update()
                },
            )
        }
        if let ending = next[case: \.exited], state[case: \.exited] != ending { emit(.exited(termination: ending)) }
        state = next
        send(.state(next))
    }

    // --- [STREAMS]

    func messages(replaying: Bool = true) -> AsyncStream<Message> {
        let (stream, continuation) = AsyncStream<Message>.makeStream()
        let id = UUID()
        if replaying {
            continuation.yield(.state(state))
            continuation.yield(
                .event(
                    InstanceEvent(
                        instance: instance.process,
                        sequence: sequence,
                        at: .now,
                        change: .started(identifier: instance.bundleIdentifier, name: instance.localizedName, url: instance.bundlePathURL),
                    )
                )
            )
            for container in open.values where container.prompting {
                let activation: ActivationState? = secured[container.ref].map { _ in instance.isActive ? .foreground : .background }
                let prompting = InstanceEvent.Change(opened: container, secure: secured[container.ref], activation: activation)
                continuation.yield(.event(InstanceEvent(instance: instance.process, sequence: sequence, at: .now, change: prompting)))
            }
        }
        let listening: Bool = subscribers.withLock { held in
            guard held != nil else { return false }
            held?[id] = continuation
            return true
        }
        if listening {
            continuation.onTermination = { [weak self] _ in
                _ = self?.subscribers.withLock { held in held?.removeValue(forKey: id) }
            }
        } else {
            continuation.finish()
        }
        return stream
    }

    func states() -> some AsyncSequence<InstanceState, Never> & Sendable {
        messages().compactMap { message in message[case: \.state] }
    }

    nonisolated func notices(of name: NSAccessibility.Notification) -> AsyncStream<Void> {
        let (stream, continuation) = AsyncStream<Void>.makeStream()
        let id = UUID()
        let listening: Bool = noticed.withLock { held in
            guard held.waiting != nil else { return false }
            held.waiting?[name, default: [:]][id] = continuation
            return true
        }
        if listening {
            continuation.onTermination = { [weak self] _ in
                _ = self?.noticed.withLock { held in held.waiting?[name]?.removeValue(forKey: id) }
            }
        } else {
            continuation.finish()
        }
        return stream
    }

    func send(_ message: Message) {
        let targets: [AsyncStream<Message>.Continuation] = subscribers.withLock { held in Array((held ?? [:]).values) }
        for subscriber in targets { subscriber.yield(message) }
    }

    func emit(_ change: InstanceEvent.Change) {
        sequence += 1
        send(.event(InstanceEvent(instance: instance.process, sequence: sequence, at: .now, change: change)))
    }

    func emit(_ read: Result<InstanceEvent.Change, DiagnosticError>) {
        switch read {
            case .success(let change): emit(change)
            case .failure(let failure): send(.failure(AutomationError(subject: "Diagnostics of \(instance.displayName)", reason: .foundation(failure as NSError))))
        }
    }
}
