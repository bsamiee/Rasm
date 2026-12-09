import AppKit
package import AppleEvents
@unsafe @preconcurrency import ApplicationServices
import Applications
import CasePaths
import CasePathsCore
import Concurrency
import Diagnostics
import Encoding
package import Files
package import Foundation
import OrderedCollections
import Processes
import SPI.AppKit
import Synchronization
import System

// --- [CONSTANTS] -----------------------------------------------------------------------

private let notifications: [NSAccessibility.Notification] = [
    .mainWindowChanged, .focusedWindowChanged, .focusedTabChanged, .focusedUIElementChanged, .windowCreated, .windowMoved, .windowResized, .windowMiniaturized, .windowDeminiaturized,
    .drawerCreated, .sheetCreated, .helpTagCreated, .valueChanged, .uiElementDestroyed, .elementBusyChanged, .menuOpened, .menuClosed,
    .menuItemSelected, .rowCountChanged, .rowExpanded, .rowCollapsed, .selectedCellsChanged, .unitsChanged,
    .selectedChildrenMoved, .selectedChildrenChanged, .resized, .moved, .created, .selectedRowsChanged, .selectedColumnsChanged, .selectedTextChanged, .titleChanged, .layoutChanged,
    .announcementRequested, .layoutComplete, .loadComplete, .remoteApplicationElementsAdded, .remoteApplicationElementsRemoved, .eventProcessed, .mainThreadIdle,
]
private let passiveNotifications: Set<NSAccessibility.Notification> = [.windowCreated, .drawerCreated, .sheetCreated]
private let processedNotifications: [NSAccessibility.Attribute: NSAccessibility.Notification] = [
    .supportsEventProcessedNotification: .eventProcessed, .supportsMainThreadIdleNotification: .mainThreadIdle,
]
private let windowNaming: Set<NSAccessibility.Notification> = [
    .windowCreated, .mainWindowChanged, .focusedWindowChanged, .focusedTabChanged, .windowMoved, .windowResized, .windowMiniaturized, .windowDeminiaturized,
]
private let invalidating: Set<NSAccessibility.Notification> = [
    .windowCreated, .drawerCreated, .sheetCreated, .created, .uiElementDestroyed, .layoutChanged, .rowCountChanged, .rowExpanded, .rowCollapsed, .titleChanged, .windowMiniaturized,
    .windowDeminiaturized, .unitsChanged, .selectedChildrenChanged, .selectedRowsChanged, .selectedCellsChanged, .layoutComplete, .loadComplete, .remoteApplicationElementsAdded,
    .remoteApplicationElementsRemoved,
]
private let windowSelection: Set<NSAccessibility.Notification> = [.mainWindowChanged, .focusedWindowChanged, .focusedTabChanged]
private let menuVisibility: Set<NSAccessibility.Notification> = [.menuOpened, .menuClosed]
private let moving: Set<NSAccessibility.Notification> = [.windowMoved, .windowResized, .moved, .resized]
private let maxHandleEntries: Int = 16_384

// --- [SERVICES] ------------------------------------------------------------------------

package actor ApplicationSession {
    // --- [STATE]

    package enum ObservationMode: String, Decodable, Sendable {
        case passive
        case active
    }

    private enum Assistance {
        case undecided
        case unmanaged
        case unneeded
        case manual
        case enhanced(area: AXUIElement, complete: Bool)
    }

    static let tables: URL = .temporaryDirectory.appending(
        components: Bundle.main.bundleIdentifier ?? ProcessInfo.processInfo.processName,
        String(describing: ApplicationSession.self),
        directoryHint: .isDirectory,
    )
    static let actions = DispatchQueue(label: String(reflecting: ApplicationSession.self), attributes: .concurrent)

    package nonisolated let instance: Instance
    package private(set) var language: Locale.Language
    private let queue: DispatchSerialQueue
    private let serial: ProcessSerialNumber?
    let build: String?
    let applicationElement: AXUIElement
    private var observer: Result<AXNotificationObserver, AutomationError>?
    private let updates: (stream: AsyncStream<Void>, continuation: AsyncStream<Void>.Continuation) = AsyncStream.makeStream(bufferingPolicy: .bufferingNewest(1))
    private let pendingNotifications: Mutex<[AXUIElement: Set<NSAccessibility.Notification>]> = Mutex([:])
    private let noticed: Mutex<(announced: [(text: String, priority: InstanceEvent.Change.Priority?)], waiting: [NSAccessibility.Notification: [UUID: AsyncStream<Void>.Continuation]]?)> = Mutex(
        ([], [:])
    )
    private let subscribers: Mutex<[UUID: AsyncStream<Message>.Continuation]?> = Mutex([:])
    private let processing: Mutex<[UUID: AsyncStream<Processed>.Continuation]?> = Mutex([:])
    private let windowUpdates: (stream: AsyncStream<Void>, continuation: AsyncStream<Void>.Continuation) = AsyncStream.makeStream(bufferingPolicy: .bufferingNewest(1))
    private var deferredNotifications: [AXUIElement: Set<NSAccessibility.Notification>] = [:]
    var closed: Bool = false
    private var reordered: Bool = false
    private var lowered: Set<CGWindowID> = []
    private var stepWindows: Set<CGWindowID> = []
    private var revealing: Bool = false
    private var quitSent: Bool = false
    private var windowsChanged: Bool = false
    var rows: [InstanceState.Window] = []
    var windowHistory = WindowHistory()
    var arrangementWindows: [CGWindowID: AXUIElement] = [:]
    private var mode: ObservationMode = .passive
    private var assistance: Assistance = .undecided
    private var observations: [NSKeyValueObservation] = []
    private var answered: Set<NSAccessibility.Notification> = []
    private var supported: Set<NSAccessibility.Notification>?
    var notifiedWindows: OrderedDictionary<CGWindowID, AXUIElement> = [:]
    var table: [AXUIElement: Int] = [:]
    var handles: [AXUIElement?] = []
    var locators: OrderedSet<Locator>
    private let tableFile: (url: URL, handle: Result<FileHandle, AutomationError>)
    var located: [Int: Int] = [:]
    var scrolled: Set<Int> = []
    var steps: (running: Int, waiting: [CheckedContinuation<Void, Never>]) = (0, [])
    @TaskLocal static var stepping: Bool = false
    var drawn: [Int: (window: CGWindowID, frame: CGRect)] = [:]
    var owners: [Int: Int] = [:]
    var controls: [Int: (control: Control, container: Int)] = [:]
    var lists: [Int: Int] = [:]
    var open: OrderedDictionary<Int, Container> = [:]
    var secured: [Int: InstanceEvent.Answer] = [:]
    var sent: [Int: InterfaceSnapshot] = [:]
    var pressed: (control: Control, container: Int)?
    var openedBy: [Int: (control: Control, container: Int)] = [:]
    var bars: [Container] = []
    var levels: OrderedDictionary<Int, Container> = [:]
    private var focused: Int?
    private var activation: (active: Bool, hidden: Bool)
    var unanswered: ContinuousClock.Instant?
    private var sampling: (began: ContinuousClock.Instant, task: Task<Void, Never>)?
    var sequence: Int = 0
    private var state: InstanceState
    private var living: Task<Void, Never>?
    private var tasks: [Task<Void, Never>] = []
    private var openCommandDocuments: OrderedSet<URL> = []

    // --- [LIFECYCLE]

    init(_ instance: Instance) {
        let bundle: Bundle? = instance.application.bundleURL.flatMap(Bundle.init(url:))
        let preferred: [String]? = bundle?.bundleIdentifier.flatMap { identifier in CFPreferencesCopyAppValue("AppleLanguages" as CFString, identifier as CFString) as? [String] }
        self.instance = instance
        let localization: String? = bundle.flatMap { bundle in
            Bundle.preferredLocalizations(from: bundle.localizations, forPreferences: preferred).first ?? bundle.developmentLocalization
        }
        language = localization.map { localization in Locale.Language(identifier: Locale.canonicalLanguageIdentifier(from: localization)) } ?? Locale.current.language
        build = bundle?.object(forInfoDictionaryKey: kCFBundleVersionKey as String) as? String
        applicationElement = AXUIElementCreateApplication(instance.process.pid)
        activation = (instance.application.isActive, instance.application.isHidden)
        state = .running(InstanceState.Activity(status: .launching, active: instance.application.isActive, windows: [], usage: nil, statusItems: nil))
        serial = ProcessSerialNumber(process: instance.process.pid)
        queue = DispatchSerialQueue(label: "\(String(reflecting: ApplicationSession.self)) \(instance.process)")
        let file: URL = ApplicationSession.tables.appending(component: instance.process.rawValue)
        var seed: OrderedSet<Locator> = []
        let handle: Result<FileHandle, AutomationError>
        do {
            let decoder = JSONDecoder()
            let lines: [Data] = try file.ifPresent { () throws -> Data in try Data(contentsOf: file) }?.split(separator: UInt8(ascii: "\n")) ?? []
            seed = OrderedSet(try lines.map { line throws -> Locator in Locator(steps: try decoder.decode([Locator.Step].self, from: line)) })
            try FileManager.default.createDirectory(at: ApplicationSession.tables, withIntermediateDirectories: true)
            let descriptor = try FileDescriptor.open(FilePath(file.path(percentEncoded: false)), .writeOnly, options: [.append, .create, .closeOnExec], permissions: .ownerReadWrite)
            handle = .success(FileHandle(fileDescriptor: descriptor.rawValue, closeOnDealloc: true))
        } catch {
            handle = .failure(AutomationError(subject: file.path(percentEncoded: false), cause: error))
        }
        locators = seed
        tableFile = (file, handle)
    }

    package nonisolated var unownedExecutor: UnownedSerialExecutor { unsafe queue.asUnownedSerialExecutor() }

    func start(windows notices: AsyncStream<Result<WindowServerConnection.Notice, AutomationError>>, ending: @escaping @Sendable () async -> Void) {
        let process: pid_t = instance.process.pid
        let own: pid_t = getpid()
        observer = Result { () throws(AutomationError) -> AXNotificationObserver in
            try AXNotificationObserver(process: process) { [weak self] element, name, fields in
                guard let self else { return }
                let processed: Bool = processedNotifications.values.contains(name)
                if processed, let report = Processed(name, fields: fields, from: own) {
                    for span in processing.withLock({ held in Array((held ?? [:]).values) }) { span.yield(report) }
                }
                guard !processed else { return }
                let named: [AXUIElement] = [NSAccessibility.NotificationUserInfoKey.uiElements, .remoteApplicationElements]
                    .flatMap { key in (fields[key] as? [AnyObject])?.compactMap(AXUIElement.decode) ?? [] }
                let announcement: String? = name == .announcementRequested ? (fields[.announcement] as? NSAttributedString)?.string ?? (fields[.announcement] as? String) : nil
                let priority: InstanceEvent.Change.Priority? = (fields[.priority] as? Int).flatMap(AXPriority.init(rawValue:)).flatMap(InstanceEvent.Change.Priority.init)
                let cleared: Set<NSAccessibility.Notification> = menuVisibility.contains(name) ? menuVisibility : []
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
        language = spoken.map { spoken in Locale.Language(identifier: Locale.canonicalLanguageIdentifier(from: spoken)) } ?? language
        observations = [\NSRunningApplication.isActive, \.isHidden, \.isFinishedLaunching].map { [updates] property in
            instance.application.observe(property) { _, _ in updates.continuation.yield() }
        }
        do throws(AutomationError) { rows = try InstanceState.Window.querySpaces(of: InstanceState.Window.all(.optionAll, of: process, remote: true)) } catch { send(.failure(error)) }
        register()
        switch observer {
            case .success: update()
            case .failure(let failure): publish(.failed(failure: failure))
            case nil: break
        }
        tasks = [
            Task { [updates] in
                for await _ in updates.stream { self.update() }
            },
            Task {
                for await notice in notices { self.note(notice) }
            },
            Task { [windowUpdates] in
                for await _ in windowUpdates.stream { self.refresh() }
            },
        ]
        living = Task { [instance] in
            for await next in instance.lifetime(clock: SuspendingClock()) { self.publish(next) }
            await self.close()
            await ending()
        }
    }

    private func register() {
        guard case .success(let observer) = observer else { return }
        if mode == .active, supported == nil {
            let read = applicationElement.attributes(Array(processedNotifications.keys))
            supported = read.answer == .success ? Set(processedNotifications.filter { attribute, _ in read.values[attribute]?.bool == true }.values) : nil
        }
        let spanning: Bool = processing.withLock { held in held?.isEmpty == false }
        let unwanted: Set<NSAccessibility.Notification> = Set(processedNotifications.values).subtracting(supported ?? []).union(spanning ? [] : [.mainThreadIdle])
        let wanted: Set<NSAccessibility.Notification> = mode == .active ? Set(notifications).subtracting(unwanted) : passiveNotifications
        let added: [(notification: NSAccessibility.Notification, answer: AXError)] =
            notifications
            .filter { (notification: NSAccessibility.Notification) -> Bool in wanted.contains(notification) && !answered.contains(notification) }
            .map { (notification: NSAccessibility.Notification) -> (notification: NSAccessibility.Notification, answer: AXError) in
                (notification, observer.addNotification(notification, for: applicationElement))
            }
        let removed: [(notification: NSAccessibility.Notification, answer: AXError)] = answered.subtracting(wanted)
            .filter { (notification: NSAccessibility.Notification) -> Bool in steps.running == 0 || notification == .mainThreadIdle }
            .map { (notification: NSAccessibility.Notification) -> (notification: NSAccessibility.Notification, answer: AXError) in
                (notification, observer.removeNotification(notification, for: applicationElement))
            }
        answered.formUnion(
            added.compactMap { (entry: (notification: NSAccessibility.Notification, answer: AXError)) -> NSAccessibility.Notification? in
                entry.answer == .cannotComplete ? nil : entry.notification
            }
        )
        answered.subtract(
            removed.compactMap { (entry: (notification: NSAccessibility.Notification, answer: AXError)) -> NSAccessibility.Notification? in
                entry.answer == .cannotComplete ? nil : entry.notification
            }
        )
        for (notification, answer) in added + removed
        where ![AXError.success, .cannotComplete, .notificationUnsupported, .notificationAlreadyRegistered, .notificationNotRegistered].contains(answer) {
            send(.failure(AutomationError(answer, subject: "\(notification.rawValue) of \(instance.application.name)", process: instance.process.pid)))
        }
    }

    package func setActive() {
        guard mode == .passive else { return }
        mode = .active
        reordered = true
        register()
        windowUpdates.continuation.yield()
        updates.continuation.yield()
    }

    package func setPassive() {
        guard mode == .active else { return }
        mode = .passive
        if steps.running == 0 { release() }
    }

    private func release() {
        register()
        relinquish()
        lowered = []
    }

    private func relinquish() {
        switch exchange(&assistance, with: .undecided) {
            case .manual:
                if let refused = manuallyAccessible(false) { send(.failure(refused)) }
            case .enhanced:
                do throws(AutomationError) {
                    if let refused = try enhanced(false) { send(.failure(refused)) }
                } catch {
                    send(.failure(error))
                }
            case .undecided, .unmanaged, .unneeded: break
        }
    }

    private func manuallyAccessible(_ enabled: Bool) -> AutomationError? {
        let answer = AXUIElementSetAttributeValue(applicationElement, NSAccessibility.Attribute.manualAccessibility.rawValue as CFString, enabled as NSNumber)
        return answer == .success ? nil : applicationElement.failure(answer, reading: NSAccessibility.Attribute.manualAccessibility.rawValue)
    }

    private func enhanced(_ enabled: Bool) throws(AutomationError) -> AutomationError? {
        let attribute: NSAccessibility.Attribute = .enhancedUserInterface
        let subject = "\(attribute.rawValue) of \(instance.application.name)"
        let answer: AXError = AXUIElementSetAttributeValue(applicationElement, attribute.rawValue as CFString, enabled as NSNumber)
        let after: Bool? = try applicationElement.value(attribute)?.bool
        return switch (after == enabled, answer) {
            case (true, _): nil
            case (false, .success), (false, .notImplemented): AutomationError(subject: subject, reason: .readBack(after.map(AttributeValue.Scalar.bool)))
            case (false, _): AutomationError(answer, subject: subject, process: instance.process.pid, call: .action)
        }
    }

    func enhance(_ area: AXUIElement, complete: Bool) throws(AutomationError) {
        switch (assistance, mode, complete || NSWorkspace.shared.isVoiceOverEnabled) {
            case (.enhanced(_, let shown), _, _): assistance = .enhanced(area: area, complete: shown)
            case (.undecided, .active, true), (.unmanaged, .active, true): assistance = .unneeded
            case (.undecided, .active, false):
                if try applicationElement.settable(.manualAccessibility) {
                    let refused = manuallyAccessible(true)
                    assistance = refused == nil ? .manual : .unmanaged
                    if let refused { send(.failure(refused)) }
                    return
                }
                let refused: AutomationError? = try enhanced(true)
                assistance = refused == nil ? .enhanced(area: area, complete: false) : .unneeded
                if let refused { send(.failure(refused)) }
            case (.unmanaged, .active, false):
                let refused: AutomationError? = try enhanced(true)
                assistance = refused == nil ? .enhanced(area: area, complete: false) : .unneeded
                if let refused { send(.failure(refused)) }
            case (.undecided, _, _), (.unmanaged, _, _), (.unneeded, _, _), (.manual, _, _): break
        }
    }

    func shifted() throws(AutomationError) -> Bool {
        guard case .enhanced(let area, let shown) = assistance else { return false }
        do throws(AutomationError) {
            let complete: Bool = try area.value(.language)?.text?.isEmpty == false
            assistance = .enhanced(area: area, complete: complete)
            return complete != shown
        } catch  where error.reason.is(\.notOpen) {
            return false
        }
    }

    func report(_ found: Result<DiagnosticReport, DiagnosticFailure>) {
        switch found {
            case .success(let report): emit(.reported(report: report))
            case .failure(let failure): send(.failure(AutomationError(subject: "Diagnostics of \(instance.application.name)", reason: .foundation(failure as NSError))))
        }
    }

    func mark(quitSent sent: Bool) {
        quitSent = sent
        update()
    }

    private func note(_ notice: Result<WindowServerConnection.Notice, AutomationError>) {
        guard !closed else { return }
        switch notice {
            case .failure(let failure):
                send(.failure(failure))
            case .success(let received):
                switch received.notification {
                    case .appUnresponsive, .appResponsive: update()
                    case .created, .destroyed, .shown, .hidden:
                        if received.notification == .destroyed, let number = received.window { forgetArrangement(of: number) }
                        windowsChanged = true
                        windowUpdates.continuation.yield()
                        updates.continuation.yield()
                    case let notification:
                        reordered = reordered || notification == .reordered
                        windowUpdates.continuation.yield()
                }
        }
    }

    func refresh() {
        guard !closed else { return }
        let process: pid_t = instance.process.pid
        let listed: [InstanceState.Window]
        do throws(AutomationError) { listed = try InstanceState.Window.querySpaces(of: InstanceState.Window.all(.optionAll, of: process, remote: true)) } catch {
            send(.failure(error))
            return
        }
        let ordered: Bool = exchange(&reordered, with: false)
        let blocking: Bool = state[case: \.running]?.status.is(\.unresponsive) == true
        let before: [CGWindowID: InstanceState.Window] = Dictionary(windows(blocking: blocking).map { row in (row.number, row) }) { first, _ in first }
        rows = listed
        let numbered: Set<CGWindowID> = Set(listed.map(\.number))
        notifiedWindows = notifiedWindows.filter { number, _ in numbered.contains(number) }
        let shown: [InstanceState.Window] = windows(blocking: blocking)
        let after: [CGWindowID: InstanceState.Window] = Dictionary(shown.map { row in (row.number, row) }) { first, _ in first }
        let numbers: OrderedSet<CGWindowID> = OrderedSet(shown.map(\.number) + before.keys.sorted())
        let events: [(change: WindowNotification, window: InstanceState.Window)] = numbers.flatMap { (number: CGWindowID) -> [(change: WindowNotification, window: InstanceState.Window)] in
            guard let row: InstanceState.Window = after[number] ?? before[number] else { return [] }
            let changes: [WindowNotification]
            switch (before[number], after[number]) {
                case (.none, .some): changes = [.created]
                case (.some, .none): changes = [.destroyed]
                case (.some(let held), .some(let read)):
                    let visibility: WindowNotification? = held.onScreen != read.onScreen && (read.spaces.isEmpty || held.hidden != read.hidden) ? (read.onScreen ? .shown : .hidden) : nil
                    let layer: WindowNotification? = held.layer != read.layer ? .levelChanged : nil
                    let moved: WindowNotification? = held.frame.origin != read.frame.origin ? .moved : nil
                    let resized: WindowNotification? = held.frame.size != read.frame.size ? .resized : nil
                    let addedSpace: WindowNotification? = Set(read.spaces.map(\.id)).isSubset(of: held.spaces.map(\.id)) ? nil : .addedToSpace
                    let removedSpace: WindowNotification? = Set(held.spaces.map(\.id)).isSubset(of: read.spaces.map(\.id)) ? nil : .removedFromSpace
                    changes = [visibility, layer, moved, resized, addedSpace, removedSpace].compactMap(\.self)
                case (.none, .none): changes = []
            }
            return changes.map { change in (change: change, window: row) }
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
        let front: pid_t?
        do throws(AutomationError) { front = try WindowServerConnection.frontProcess() } catch {
            send(.failure(error))
            return
        }
        let normal: [InstanceState.Window]
        do throws(AutomationError) { normal = try InstanceState.Window.all([.optionOnScreenOnly, .excludeDesktopElements]).filter { row in row.layer == CGWindowLevelForKey(.normalWindow) } } catch {
            send(.failure(error))
            return
        }
        let ahead: Int = front == process ? 0 : normal.firstIndex { row in row.owner == front } ?? 0
        let aheadNumbers: [CGWindowID] = normal[..<ahead].filter { row in row.owner == process }.map(\.number)
        let covering: Set<CGWindowID> = Set(aheadNumbers)
        let raised: Bool = !covering.isSubset(of: lowered) && covering.isDisjoint(with: stepWindows)
        lowered = raised ? covering : lowered.intersection(covering)
        if raised { _ = instance.application.unhide() }
    }

    func finish() async {
        guard let living else { return }
        living.cancel()
        await living.value
    }

    private func close() async {
        closed = true
        windowHistory = WindowHistory()
        arrangementWindows.removeAll()
        for waiter in exchange(&steps.waiting, with: []) { waiter.resume() }
        if !instance.process.hasExited { relinquish() }
        observer = nil
        observations = []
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

    // --- [MESSAGES]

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
                        change: .started(identifier: instance.application.bundleIdentifier, name: instance.application.localizedName, url: instance.url),
                    )
                )
            )
            for container in open.values where container.prompting {
                let activation: ActivationState? = secured[container.ref].map { _ in instance.application.isActive ? .foreground : .background }
                let prompting = InstanceEvent.Change(opened: container, secure: secured[container.ref], activation: activation)
                continuation.yield(.event(InstanceEvent(instance: instance.process, sequence: sequence, at: .now, change: prompting)))
            }
        }
        continuation.onTermination = { [weak self] _ in self?.subscribers.withLock { held in held?[id] = nil } }
        let listening: Bool = subscribers.withLock { held in
            held?[id] = continuation
            return held != nil
        }
        if !listening { continuation.finish() }
        return stream
    }

    func states() -> some AsyncSequence<InstanceState, Never> & Sendable { messages().compactMap { message in message[case: \.state] } }

    nonisolated func notices(of name: NSAccessibility.Notification) -> AsyncStream<Void> {
        let (stream, continuation) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let id = UUID()
        continuation.onTermination = { [weak self] _ in self?.noticed.withLock { noticed in noticed.waiting?[name]?[id] = nil } }
        let listening: Bool = noticed.withLock { noticed in
            guard noticed.waiting != nil else { return false }
            noticed.waiting?[name, default: [:]][id] = continuation
            return true
        }
        if !listening { continuation.finish() }
        return stream
    }

    func processed() -> (reports: AsyncStream<Processed>, idling: Bool)? {
        guard !closed, case .success = observer, answered.contains(.eventProcessed) else { return nil }
        let (reports, continuation) = AsyncStream<Processed>.makeStream()
        let id = UUID()
        continuation.onTermination = { [weak self, updates] _ in
            self?.processing.withLock { held in held?[id] = nil }
            updates.continuation.yield()
        }
        let listening: Bool = processing.withLock { held in
            guard held != nil else { return false }
            held?[id] = continuation
            return true
        }
        if !listening {
            continuation.finish()
            return nil
        }
        register()
        return (reports, answered.contains(.mainThreadIdle))
    }

    nonisolated func delivered(
        _ proving: (userData: ClosedRange<Int64>, stateID: Int64)?,
        in reports: AsyncStream<Processed>?,
        clock: some Clock<Duration>,
    ) async throws(AutomationError) -> Bool {
        guard let proving, let reports else { return false }
        let subject = "events delivered to \(instance.application.name)"
        return try await Task.withTimeout(messagingTimeout, expired: AutomationError(subject: subject, reason: .unansweredMayHaveRun), clock: clock) {
            () async throws(AutomationError) -> Bool in
            for await case .event(proving.userData, proving.stateID) in reports { return true }
            throw AutomationError(subject: subject, reason: Task.isCancelled ? .cancelled : .system(.noSuchProcess))
        }
    }

    nonisolated func drained(_ reports: AsyncStream<Processed>?, clock: some Clock<Duration>, within limit: Duration) async throws(AutomationError) -> Bool {
        guard let reports else { return false }
        let subject = "main thread of \(instance.application.name)"
        return try await Task.withTimeout(limit, clock: clock) { () async throws(AutomationError) -> Bool in
            for await case .idle in reports { return true }
            throw AutomationError(subject: subject, reason: Task.isCancelled ? .cancelled : .system(.noSuchProcess))
        } ?? false
    }

    package var current: InstanceState { state }

    func send(_ message: Message) {
        let targets: [AsyncStream<Message>.Continuation] = subscribers.withLock { held in Array((held ?? [:]).values) }
        for subscriber in targets { subscriber.yield(message) }
    }

    func emit(_ change: InstanceEvent.Change) {
        sequence += 1
        send(.event(InstanceEvent(instance: instance.process, sequence: sequence, at: .now, change: change)))
    }

    private func emit(_ read: Result<InstanceEvent.Change, ProcessFailure>) {
        switch read {
            case .success(let change): emit(change)
            case .failure(let failure): send(.failure(AutomationError(subject: "Diagnostics of \(instance.application.name)", reason: .process(failure))))
        }
    }

    private func publish(_ next: InstanceState) {
        guard !state.is(\.exited) || next.is(\.exited), next[case: \.failed]?.reason != .system(.noSuchProcess) else { return }
        let before: InstanceState.Activity? = state[case: \.running]
        let after: InstanceState.Activity? = next[case: \.running]
        if let after, after.status != before?.status { emit(.status(status: after.status)) }
        if mode == .active, sampling == nil, after?.status.is(\.unresponsive) == true, before?.status.is(\.unresponsive) != true {
            let process: ProcessInstance = instance.process
            sampling = (
                ContinuousClock.now,
                Task {
                    let sampled: Result<URL, ProcessFailure> = await Result { () async throws(ProcessFailure) -> URL in try await process.sample(for: messagingTimeout) }
                    if self.state[case: \.running]?.status.is(\.unresponsive) == true { self.emit(sampled.map(InstanceEvent.Change.sampled(report:))) }
                    self.sampling = nil
                    self.update()
                },
            )
        }
        if let ending = next[case: \.exited], state[case: \.exited] != ending { emit(.exited(termination: ending)) }
        state = next
        send(.state(next))
    }

    // --- [TABLES]

    func intern(_ element: AXUIElement) -> Int {
        if let id = table[element] { return id }
        table[element] = handles.count
        handles.append(element)
        return handles.count - 1
    }

    func reference(of element: AXUIElement) -> Int? { table[element].flatMap { id in owners[id] } }

    func intern(_ locator: Locator) -> Int {
        let (inserted, ref) = locators.append(locator)
        guard inserted else { return ref }
        switch tableFile.handle {
            case .success(let handle):
                do { try handle.write(contentsOf: JSONLines.encode(locator.steps)) } catch {
                    send(.failure(AutomationError(subject: tableFile.url.path(percentEncoded: false), cause: error)))
                }
            case .failure(let failure): send(.failure(failure))
        }
        return ref
    }

    package func intern(_ locators: [Locator]) -> [Int] {
        setActive()
        let documented: [Locator] = open.values.map(\.locator).filter { held in held != held.stored }
        let documents: [Locator: [Locator]] = Dictionary(grouping: documented) { held in held.stored }
        return locators.map { locator in
            let index: Int? = locator.steps.firstIndex { step in step.key.isDocument }
            let live: [Locator] = index.flatMap { index in documents[Locator(steps: Array(locator.steps[...index]))] } ?? []
            return intern(live.count == 1 ? Locator(steps: live[0].steps + locator.steps.dropFirst((index ?? 0) + 1)) : locator)
        }
    }

    func root(of locator: Locator) -> Int? { locators.firstIndex(of: Locator(steps: Array(locator.steps.prefix(1)))).flatMap { ref in located[ref] } }

    func locate(_ tree: InterfaceTree) {
        located.merge(tree.located) { _, read in read }
        drawn.merge(tree.drawn) { _, read in read }
        owners.merge(tree.located.map { ref, element in (element, ref) }) { _, read in read }
        controls.merge(tree.containers.flatMap { container in container.controls.map { control in (control.ref, (control: control, container: container.ref)) } }) { _, read in read }
        for container in tree.containers {
            var list: Int?
            for control in container.controls where control.parent == nil || control.parent == control.ref {
                list = control.kind == .row ? list : control.kind == .collection ? control.ref : nil
                if control.kind == .row, let list { lists[control.ref] = list }
            }
        }
        pruneHandlesIfNeeded()
    }

    func pruneHandlesIfNeeded() {
        guard table.count > maxHandleEntries else { return }
        var live: Set<Int> = Set(located.values)
        for element in notifiedWindows.values {
            if let id = table[element] { live.insert(id) }
        }
        if let appID = table[applicationElement] { live.insert(appID) }
        var stale: [(AXUIElement, Int)] = []
        for (element, id) in table where !live.contains(id) { stale.append((element, id)) }
        for (element, id) in stale {
            table.removeValue(forKey: element)
            handles[id] = nil
            owners.removeValue(forKey: id)
        }
    }

    // --- [RECONCILIATION]

    private func reconcile(_ marked: [AXUIElement: Set<NSAccessibility.Notification>]) throws(AutomationError) {
        register()
        notifiedWindows = notifiedWindows.filter { _, element in marked[element]?.contains(.uiElementDestroyed) != true }
        for (element, names) in marked where !names.isDisjoint(with: windowNaming) && !notifiedWindows.values.contains(element) {
            if try element.role == .window, let number = try element.window { notifiedWindows[number] = element }
        }
        for (element, names) in marked where !names.isDisjoint(with: moving) {
            guard let ref = table[element].flatMap({ id in owners[id] }), let container = open[ref], let frame = try element.frame else { continue }
            emit(.moved(container: ref, kind: container.kind, frame: frame))
        }
        for (element, names) in marked where names.contains(.menuClosed) {
            guard let ref = table[element].flatMap({ id in owners[id] }), let menu = open[ref], menu.kind == .menu else { continue }
            shut(menu)
        }
        for (element, names) in marked where names.contains(.menuOpened) { try track(element) }
        for (element, names) in marked where names.contains(.selectedTextChanged) {
            guard let ref = table[element].flatMap({ id in owners[id] }), let held = controls[ref] else { continue }
            emit(.selection(control: ref, kind: held.control.kind, evidence: .attribute))
        }
        let changed: [AXUIElement: Element] = Dictionary(
            uniqueKeysWithValues: try marked.map { (entry: [AXUIElement: Set<NSAccessibility.Notification>].Element) throws(AutomationError) -> (AXUIElement, Element)? in
                guard entry.value.contains(.valueChanged), entry.value.isDisjoint(with: invalidating) else { return nil }
                return try readAvailable(entry.key).map { element in (entry.key, element) }
            }.compactMap(\.self)
        )
        let scrollBars: [AXUIElement: Element] = changed.filter { entry in entry.value.role == .scrollBar }
        scrolled.formUnion(scrollBars.values.compactMap { bar in bar.values[.topLevelUIElement]?.element })
        var restated: Set<AXUIElement> = Set(scrollBars.keys)
        for (element, shown) in changed where scrollBars[element] == nil {
            guard let ref = table[element].flatMap({ id in owners[id] }), let held = controls[ref], held.control.kind.holdsValueAttribute, held.control.subrole != .secureTextField,
                let index = open[held.container]?.controls.firstIndex(where: { control in control.ref == ref })
            else { continue }
            restated.insert(element)
            let value: AttributeValue? = shown.values[.value].flatMap { value in value.elements.isEmpty ? value : nil }
            guard value != held.control.value else { continue }
            let characters: Int? = held.control.numberOfCharacters.flatMap { _ in shown.values[.numberOfCharacters]?.integer }
            controls[ref]?.control.value = value
            controls[ref]?.control.numberOfCharacters = characters
            open[held.container]?.controls[index].value = value
            open[held.container]?.controls[index].numberOfCharacters = characters
            if let value { emit(.value(control: ref, kind: held.control.kind, value: value)) }
            if let container = open[held.container] { try observe(container, opener: nil) }
        }
        let rewalked: [AXUIElement: Set<NSAccessibility.Notification>] = marked.filter { element, names in
            !names.isDisjoint(with: invalidating) || (names.contains(.valueChanged) && !restated.contains(element))
        }
        let touched: Set<Int> = Set(
            try rewalked.keys.map { (element: AXUIElement) throws(AutomationError) -> Int? in
                guard let rooted = table[element].flatMap({ id in owners[id] }).flatMap({ ref in root(of: locators[ref]) }) else {
                    return try readAvailable(element).flatMap { (read: Element) -> Int? in read.values[.window]?.element ?? read.values[.topLevelUIElement]?.element }
                }
                return rooted
            }.compactMap(\.self)
        )
        let selectedWindow: Bool = marked.values.contains { names in !names.isDisjoint(with: windowSelection) }
        let refocused: Bool = marked.values.contains { names in names.contains(.focusedUIElementChanged) }
        if windowsChanged || marked.isEmpty || selectedWindow || refocused || !rewalked.isEmpty {
            let app = try application()
            windowsChanged = false
            if let element = app.values[.focusedUIElement]?.element, element != focused {
                focused = element
                if let control = owners[element], let held = controls[control] { emit(.focused(control: control, kind: held.control.kind)) }
            }
            let windows: Set<Int> = Set(app.values[.windows]?.elements ?? [])
            let known: Set<Int> = Set(open.values.filter { container in container.parent == nil && container.kind != .menu }.compactMap { container in located[container.ref] })
            let selected: [Int] = selectedWindow ? [NSAccessibility.Attribute.mainWindow, .focusedWindow].compactMap { attribute in app.values[attribute]?.element }.filter(windows.contains) : []
            let full: Set<Int> = touched.union(windows.subtracting(known)).union(selected)
            if windows != known || !full.isEmpty { _ = try merged(try snapshot(of: app, full: full)) }
        }
        for (element, names) in marked where names.contains(.uiElementDestroyed) {
            guard let id = table.removeValue(forKey: element) else { continue }
            handles[id] = nil
            if let menu = owners[id].flatMap({ ref in open[ref] }), menu.kind == .menu { shut(menu) }
        }
    }

    @discardableResult
    func update() -> InstanceState {
        guard !closed else { return state }
        let subject: String = instance.application.name
        let noticedNow: [AXUIElement: Set<NSAccessibility.Notification>] = pendingNotifications.withLock { held in exchange(&held, with: [:]) }
        for (number, element) in arrangementWindows where noticedNow[element]?.contains(.uiElementDestroyed) == true { forgetArrangement(of: number) }
        let marked: [AXUIElement: Set<NSAccessibility.Notification>] = exchange(&deferredNotifications, with: [:]).merging(noticedNow) { kept, read in
            (read.isDisjoint(with: menuVisibility) ? kept : kept.subtracting(menuVisibility)).union(read)
        }
        let announced: [(text: String, priority: InstanceEvent.Change.Priority?)] = noticed.withLock { noticed in exchange(&noticed.announced, with: []) }
        for (text, priority) in announced { emit(.announced(text: text, priority: priority)) }
        let now: (active: Bool, hidden: Bool) = (instance.application.isActive, instance.application.isHidden)
        if now.active != activation.active { emit(.frontmost(active: now.active)) }
        if now.hidden != activation.hidden { emit(.hidden(hidden: now.hidden)) }
        if revealing, now.hidden { _ = instance.application.unhide() }
        revealing = revealing && !now.hidden && !now.active
        activation = now
        if marked.values.contains(where: { names in names.contains(.titleChanged) }) { windowUpdates.continuation.yield() }
        let read = Result { () throws(AutomationError) -> InstanceState.Activity in
            let thread: MainThread
            do throws(Errno) { thread = try MainThread(of: instance.process) } catch { throw AutomationError(subject: subject, reason: .system(error)) }
            let pending: Duration? = try serial.flatMap { serial throws(AutomationError) -> Duration? in try serial.pendingEventAge() }
            let held: Bool = [.stopped, .traced].contains(thread.state) || pending != nil
            let standing: Bool = state[case: \.running]?.status.is(\.unresponsive) == true
            let inFlight: Duration? = [unanswered, sampling?.began].compactMap(\.self).min().map { began in began.duration(to: .now) }
            let stalled: Bool =
                switch (pending, inFlight) {
                    case (.none, _): false
                    case (.some, .none): true
                    case (.some(let age), .some(let asked)): standing || asked < age
                }
            if held { deferredNotifications = marked }
            do throws(AutomationError) {
                if !held, instance.application.activationPolicy != .prohibited || !marked.isEmpty { try reconcile(marked) }
                let writes: Bool = if case .undecided = assistance { !held && mode == .active } else { false }
                let accepts: Bool = try writes ? applicationElement.settable(.manualAccessibility) : false
                let refused: AutomationError? = accepts ? manuallyAccessible(true) : nil
                if let refused, refused.reason.is(\.unanswered) || refused.reason.is(\.unansweredMayHaveRun) || refused.reason == .system(.noSuchProcess) { throw refused }
                if writes { assistance = accepts && refused == nil ? .manual : .unmanaged }
                if let refused { send(.failure(refused)) }
            } catch  where error.reason.is(\.unanswered) || error.reason.is(\.unansweredMayHaveRun) {
                deferredNotifications = marked
            }
            let ready: Bool = instance.application.isFinishedLaunching || open.values.contains(where: \.prompting)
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
        let placed: [CGWindowID: [Container]] = Dictionary(grouping: open.values.filter { container in container.window != nil }) { container in container.window ?? kCGNullWindowID }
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

    // --- [ACTIVATION]

    package enum ActivationState: Encodable, Equatable, Sendable {
        private enum CodingKeys: CodingKey {
            case back
        }

        case background
        case foreground
        case restored(back: Bool)

        package func encode(to encoder: any Encoder) throws {
            switch self {
                case .background:
                    try encoder.encodeTag("background")
                case .foreground:
                    try encoder.encodeTag("foreground")
                case .restored(let back):
                    var fields = try encoder.encodeTag("restored", keyedBy: CodingKeys.self)
                    try fields.encode(back, forKey: .back)
            }
        }
    }

    package func activate(clock: some Clock<Duration> = SuspendingClock()) async throws(AutomationError) -> ActivationState {
        let subject = "activating \(instance.application.name)"
        let ahead: Bool = instance.application.isActive
        let activations: AsyncStream<Message> = messages()
        try await ForegroundGrant.shared.permit(instance.process.pid).get()
        let front: NSRunningApplication = try WindowServerConnection.frontProcess().flatMap(NSRunningApplication.init(processIdentifier:)) ?? .current
        guard ahead || instance.application.activate(from: front, options: []) else { throw AutomationError(subject: subject, reason: .refused) }
        let seen: Void? = if ahead { () } else { try await next({ change in change[case: \.frontmost] == true ? () : nil }, in: activations, clock: clock) }
        guard seen != nil else { throw AutomationError(subject: subject, reason: .noChangeSeen) }
        return .foreground
    }

    func reveal() -> Bool? {
        revealing = !instance.application.isHidden
        return revealing ? nil : instance.application.unhide()
    }

    private func consent() async {
        let process: pid_t = instance.process.pid
        let read: OSStatus = await NSAppleEventDescriptor(processIdentifier: process).consent(to: AEEventClass(kAECoreSuite), AEEventID(kAEGetData), asking: false)
        guard read == OSStatus(errAEEventWouldRequireUserConsent) else { return }
        emit(.consenting(granted: nil))
        let answer: OSStatus = await NSAppleEventDescriptor(processIdentifier: process).consent(to: AEEventClass(kAECoreSuite), AEEventID(kAEGetData), asking: true)
        emit(.consenting(granted: answer == OSStatus(noErr)))
    }

    // --- [ACTIONS]

    func forgetArrangement(of number: CGWindowID) {
        windowHistory.remove(number)
        arrangementWindows[number] = nil
    }

    struct ActionTarget: Sendable {
        let window: CGWindowID?
        let control: Int?
        let placed: [Int: CGWindowID]
    }

    nonisolated func next<Matched: Sendable>(
        _ change: @escaping @Sendable (InstanceEvent.Change) async -> Matched?,
        in events: AsyncStream<Message>,
        clock: some Clock<Duration>,
        within limit: Duration = messagingTimeout,
    ) async throws(AutomationError) -> Matched? {
        let subject = "waiting on \(instance.application.name)"
        return try await Task.withTimeout(limit, clock: clock) { () async throws(AutomationError) -> Matched in
            var replayed: Int = .min
            for await event in events.compactMap({ message in message[case: \.event] }) {
                if event.change.is(\.started) { replayed = event.sequence }
                guard event.sequence > replayed, let matched = await change(event.change) else { continue }
                return matched
            }
            throw AutomationError(subject: subject, reason: Task.isCancelled ? .cancelled : .system(.noSuchProcess))
        }
    }

    func placements() -> [Int: CGWindowID] {
        Dictionary(uniqueKeysWithValues: open.values.compactMap { container in container.window.map { window in (container.ref, window) } })
    }

    func evidence(of change: InstanceEvent.Change, target: ActionTarget) -> ActionStep.StepOutcome.Evidence? {
        let windowed = { (number: CGWindowID?) -> Bool in
            number != nil && (number == target.window || self.rows.first { row in row.number == number }?.parent == target.window)
        }
        let inside = { (container: Int) -> Bool in windowed(self.open[container]?.window ?? target.placed[container]) }
        let owned = { (control: Int) -> Bool in self.controls[control].map { held in inside(held.container) } == true }
        let shown = { (container: Int, kind: Container.Kind) -> Bool in
            switch kind {
                case .menu, .dialog, .prompt, .window: self.open[container]?.opaque == false
                case .popover, .sheet, .drawer: inside(container) || self.openedBy[container]?.control.ref == target.control
                case .panel, .menuBar, .statusItem, .toolbar, .web: false
            }
        }
        return switch change {
            case .value(let control, _, _): owned(control) ? ActionStep.StepOutcome.Evidence(ref: control, change: .value) : nil
            case .selection(let control, _, _): owned(control) ? ActionStep.StepOutcome.Evidence(ref: control, change: .selection) : nil
            case .title(let control): owned(control) ? ActionStep.StepOutcome.Evidence(ref: control, change: .title) : nil
            case .expanded(let control): owned(control) ? ActionStep.StepOutcome.Evidence(ref: control, change: .expanded) : nil
            case .focused(let control, _): control == target.control ? ActionStep.StepOutcome.Evidence(ref: control, change: .focused) : nil
            case .opened(let container, let kind, _, _, _), .prompting(let container, let kind, _, _, _, _, _, _, _, _):
                shown(container, kind) ? ActionStep.StepOutcome.Evidence(ref: container, change: .opened) : nil
            case .closed(let container, let kind, _, _): kind == .menu || windowed(target.placed[container]) ? ActionStep.StepOutcome.Evidence(ref: container, change: .closed) : nil
            case .window(let notice, let window): window.number == target.window && [.destroyed, .hidden].contains(notice) ? ActionStep.StepOutcome.Evidence(ref: nil, change: .window) : nil
            case .started, .consenting, .moved, .frontmost, .hidden, .status, .announced, .reported, .sampled, .exited: nil
        }
    }

    func pictured(_ control: Int?, in window: CGWindowID?) -> Int? {
        let held: (control: Control, container: Int)? = control.flatMap { ref in controls[ref] }
        let reached: Container? = held.flatMap { held in open[held.container] } ?? control.flatMap { ref in open[ref] }
        let hollow: Container? = open.values.first { container in container.opaque && container.window != nil && container.window == window }
        return switch (held?.control.kind, reached?.kind, reached?.opaque) {
            case (.region, _, _), (_, .web, _), (_, _, true?): control
            case (_, _, false?): nil
            case (_, _, nil): hollow?.ref
        }
    }

    @discardableResult
    nonisolated static func press(_ element: AXUIElement, action: NSAccessibility.Action) throws(AutomationError) -> AXError {
        let shortened: AXError = AXUIElementSetMessagingTimeout(element, Float(messagingTimeout / 2 / .seconds(1)))
        guard shortened == .success else { throw AutomationError(shortened, subject: "AX timeout of \(element.name)", process: element.process) }
        let answer: AXError = AXUIElementPerformAction(element, action.rawValue as CFString)
        let restored: AXError = AXUIElementSetMessagingTimeout(element, 0)
        guard [.success, .cannotComplete].contains(answer) else { throw AutomationError(answer, subject: "\(action.rawValue) on \(element.name)", process: element.process) }
        guard restored == .success else { throw AutomationError(restored, subject: "restoring AX timeout of \(element.name)", process: element.process) }
        return answer
    }

    func pressing(_ ref: Int?) { pressed = ref.flatMap { ref in controls[ref] } }

    nonisolated func step<Value: Sendable, Failure: Error>(_ body: @escaping @Sendable () async throws(Failure) -> Value) async throws(Failure) -> Value {
        await hold(1)
        let outcome: Result<Value, Failure> = await ApplicationSession.$stepping.withValue(true) { await Result(catching: body) }
        await hold(-1)
        return try outcome.get()
    }

    private func hold(_ change: Int) {
        steps.running += change
        guard steps.running == 0 else { return }
        for waiter in exchange(&steps.waiting, with: []) { waiter.resume() }
        if mode == .passive { release() }
        guard !exchange(&stepWindows, with: []).isEmpty else { return }
        reordered = true
        windowUpdates.continuation.yield()
    }

    func invalidate(window number: CGWindowID) {
        scrolled.formUnion(open.values.filter { container in container.parent == nil && container.window == number }.compactMap { container in located[container.ref] })
    }

    func perform<Value: Sendable>(on ref: Int?, _ body: @Sendable (AXUIElement?) throws(AutomationError) -> Value) async throws(AutomationError) -> Value {
        let element: AXUIElement? = if let ref { try await resolve(ref) } else { nil }
        return try body(element)
    }

    func faults(since began: Date) async -> Result<[LogEntry], DiagnosticFailure> {
        await Result { () async throws(DiagnosticFailure) -> [LogEntry] in try await LogEntry.history(of: .process(instance.process), since: began, limit: .max, levels: [.fault]) }
    }

    func documents() -> [CGWindowID: URL] {
        Dictionary(open.values.compactMap { container in container.window.flatMap { window in container.document.map { document in (window, document) } } }) { first, _ in first }
    }

    func addOpenCommandDocuments(_ documents: [URL]) { openCommandDocuments.append(contentsOf: documents) }

    var documentFiles: [URL] { openCommandDocuments.union(open.values.compactMap(\.document)).elements.filter(\.isFileURL) }

    package nonisolated func execute(
        arguments: [String: AppleEventValue],
        dictionaries: ScriptingDictionaries,
    ) async throws(AutomationError) -> (reply: AppleEventValue, written: Result<[URL], FileFailure>, released: AutomationError?) {
        guard let url = instance.application.bundleURL else { throw AutomationError(subject: "pid \(instance.process.pid)", reason: .absent) }
        await consent()
        let installation: Installation
        do throws(ApplicationsFailure) {
            installation = try Installation(at: url)
        } catch {
            throw AutomationError(error)
        }
        let dictionary = try await dictionaries.dictionary(of: installation)
        let pid = instance.process.pid
        let (hold, written) = try await FileEvent.written(await documentFiles) { () async throws(AutomationError) in
            try await ForegroundGrant.shared.holding(
                excluding: { application in application.processIdentifier == pid },
                { () async throws(AggregateError<AppleEventFailure>) in try await dictionary.send(nil, arguments: arguments, target: NSAppleEventDescriptor(processIdentifier: pid)) },
            )
        }
        let reply: Result<AppleEventValue, AutomationError> = hold.value.mapError { (failures: AggregateError<AppleEventFailure>) -> AutomationError in
            AutomationError(
                subject: instance.application.name,
                reason: .attempts(failures.errors.map { failure in AutomationError(subject: instance.application.name, reason: .event(failure)) }),
            )
        }
        return (try reply.get(), written, hold.released)
    }
}
