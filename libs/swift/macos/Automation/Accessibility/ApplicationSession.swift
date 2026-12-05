import AppKit
package import AppleEvents
@unsafe @preconcurrency import ApplicationServices
import Applications
import AsyncAlgorithms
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
private let menuRoles: Set<NSAccessibility.Role> = [.menuBar, .menuBarItem, .menu, .menuItem]
private let budget: Int = 4000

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

    package nonisolated let instance: Instance
    package private(set) var language: Locale.Language
    private let queue: DispatchSerialQueue
    private let serial: ProcessSerialNumber?
    private let build: String?
    private let applicationElement: AXUIElement
    private var observer: Result<AXNotificationObserver, ApplicationFailure>?
    private let updates: (stream: AsyncStream<Void>, continuation: AsyncStream<Void>.Continuation) = AsyncStream.makeStream(bufferingPolicy: .bufferingNewest(1))
    private let pendingNotifications: Mutex<[AXUIElement: Set<NSAccessibility.Notification>]> = Mutex([:])
    private let noticed: Mutex<(announced: [(text: String, priority: InstanceEvent.Change.Priority?)], waiting: [NSAccessibility.Notification: [UUID: AsyncStream<Void>.Continuation]])> = Mutex(
        ([], [:])
    )
    private let subscribers: Mutex<[UUID: AsyncStream<Message>.Continuation]?> = Mutex([:])
    private let processing: Mutex<[UUID: AsyncStream<Processed>.Continuation]> = Mutex([:])
    private let windowUpdates: (stream: AsyncStream<Void>, continuation: AsyncStream<Void>.Continuation) = AsyncStream.makeStream(bufferingPolicy: .bufferingNewest(1))
    private var deferredNotifications: [AXUIElement: Set<NSAccessibility.Notification>] = [:]
    private var reordered: Bool = false
    private var lowered: Set<CGWindowID> = []
    private var stepWindows: Set<CGWindowID> = []
    private var revealing: Bool = false
    private var quitSent: Bool = false
    private var windowsChanged: Bool = false
    private var rows: [InstanceState.Window] = []
    private var mode: ObservationMode = .passive
    private var assistance: Assistance = .undecided
    private var observations: [NSKeyValueObservation] = []
    private var answered: Set<NSAccessibility.Notification> = []
    private var supported: Set<NSAccessibility.Notification>?
    private var notifiedWindows: OrderedDictionary<CGWindowID, AXUIElement> = [:]
    private var table: [AXUIElement: Int] = [:]
    private var handles: [AXUIElement?] = []
    private var locators: OrderedSet<Locator>
    private let tableFile: (url: URL, handle: Result<FileHandle, ApplicationFailure>)
    private var located: [Int: Int] = [:]
    private var scrolled: Set<Int> = []
    private var steps: (running: Int, waiting: [CheckedContinuation<Void, Never>]) = (0, [])
    @TaskLocal private static var stepping: Bool = false
    private var drawn: [Int: (window: CGWindowID, frame: CGRect)] = [:]
    private var owners: [Int: Int] = [:]
    private var controls: [Int: (control: Control, container: Int)] = [:]
    private var lists: [Int: Int] = [:]
    private var open: OrderedDictionary<Int, Container> = [:]
    private var secured: [Int: InstanceEvent.Answer] = [:]
    private var sent: [Int: InterfaceSnapshot] = [:]
    private var pressed: (control: Control, container: Int)?
    private var openedBy: [Int: (control: Control, container: Int)] = [:]
    private var bars: [Container] = []
    private var levels: OrderedDictionary<Int, Container> = [:]
    private var focused: Int?
    private var activation: (active: Bool, hidden: Bool)
    private var unanswered: ContinuousClock.Instant?
    private var sampling: (began: ContinuousClock.Instant, task: Task<Void, Never>)?
    private var sequence: Int = 0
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
        let handle: Result<FileHandle, ApplicationFailure>
        do {
            let decoder = JSONDecoder()
            let lines: [Data] = try file.ifPresent { () throws -> Data in try Data(contentsOf: file) }?.split(separator: UInt8(ascii: "\n")) ?? []
            seed = OrderedSet(try lines.map { line throws -> Locator in Locator(steps: try decoder.decode([Locator.Step].self, from: line)) })
            try FileManager.default.createDirectory(at: ApplicationSession.tables, withIntermediateDirectories: true)
            let descriptor = try FileDescriptor.open(FilePath(file.path(percentEncoded: false)), .writeOnly, options: [.append, .create, .closeOnExec], permissions: .ownerReadWrite)
            handle = .success(FileHandle(fileDescriptor: descriptor.rawValue, closeOnDealloc: true))
        } catch {
            handle = .failure(ApplicationFailure(subject: file.path(percentEncoded: false), cause: error))
        }
        locators = seed
        tableFile = (file, handle)
    }

    package nonisolated var unownedExecutor: UnownedSerialExecutor { unsafe queue.asUnownedSerialExecutor() }

    func start(windows notices: AsyncStream<Result<WindowServerConnection.Notice, ApplicationFailure>>, ending: @escaping @Sendable () async -> Void) {
        let process: pid_t = instance.process.pid
        let own: pid_t = getpid()
        observer = Result { () throws(ApplicationFailure) -> AXNotificationObserver in
            try AXNotificationObserver(process: process) { [weak self] element, name, fields in
                guard let self else { return }
                let processed: Bool = processedNotifications.values.contains(name)
                if processed, let report = Processed(name, fields: fields, from: own) {
                    for span in processing.withLock({ held in Array(held.values) }) { span.yield(report) }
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
                noticed.withLock { noticed in
                    noticed.announced += announcement.map { text in [(text, priority)] } ?? []
                    for waiter in noticed.waiting[name, default: [:]].values { waiter.yield() }
                }
                updates.continuation.yield()
            }
        }
        let spoken: String? = applicationElement.rawAttribute(.preferredLanguage).value as? String
        language = spoken.map { spoken in Locale.Language(identifier: Locale.canonicalLanguageIdentifier(from: spoken)) } ?? language
        observations = [\NSRunningApplication.isActive, \.isHidden, \.isFinishedLaunching].map { [updates] property in
            instance.application.observe(property) { _, _ in updates.continuation.yield() }
        }
        do throws(ApplicationFailure) { rows = try InstanceState.Window.querySpaces(of: InstanceState.Window.all(.optionAll, of: process, remote: true)) } catch { send(.failure(error)) }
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
        let spanning: Bool = processing.withLock { held in !held.isEmpty }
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
            send(.failure(ApplicationFailure(answer, subject: "\(notification.rawValue) of \(instance.application.name)", process: instance.process.pid)))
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
                do throws(ApplicationFailure) {
                    if let refused = try enhanced(false) { send(.failure(refused)) }
                } catch {
                    send(.failure(error))
                }
            case .undecided, .unmanaged, .unneeded: break
        }
    }

    private func manuallyAccessible(_ enabled: Bool) -> ApplicationFailure? {
        let answer = AXUIElementSetAttributeValue(applicationElement, NSAccessibility.Attribute.manualAccessibility.rawValue as CFString, enabled as NSNumber)
        return answer == .success ? nil : applicationElement.failure(answer, reading: NSAccessibility.Attribute.manualAccessibility.rawValue)
    }

    private func enhanced(_ enabled: Bool) throws(ApplicationFailure) -> ApplicationFailure? {
        let attribute: NSAccessibility.Attribute = .enhancedUserInterface
        let subject = "\(attribute.rawValue) of \(instance.application.name)"
        let answer: AXError = AXUIElementSetAttributeValue(applicationElement, attribute.rawValue as CFString, enabled as NSNumber)
        let after: Bool? = try applicationElement.value(attribute)?.bool
        return switch (after == enabled, answer) {
            case (true, _): nil
            case (false, .success), (false, .notImplemented): ApplicationFailure(subject: subject, reason: .readBack(after.map(AttributeValue.Scalar.bool)))
            case (false, _): ApplicationFailure(answer, subject: subject, process: instance.process.pid, call: .action)
        }
    }

    private func enhance(_ area: AXUIElement, complete: Bool) throws(ApplicationFailure) {
        switch (assistance, mode, complete || NSWorkspace.shared.isVoiceOverEnabled) {
            case (.enhanced(_, let shown), _, _): assistance = .enhanced(area: area, complete: shown)
            case (.unmanaged, .active, true): assistance = .unneeded
            case (.unmanaged, .active, false):
                let refused: ApplicationFailure? = try enhanced(true)
                assistance = refused == nil ? .enhanced(area: area, complete: false) : .unneeded
                if let refused { send(.failure(refused)) }
            case (.undecided, _, _), (.unmanaged, _, _), (.unneeded, _, _), (.manual, _, _): break
        }
    }

    private func shifted() throws(ApplicationFailure) -> Bool {
        guard case .enhanced(let area, let shown) = assistance else { return false }
        do throws(ApplicationFailure) {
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
            case .failure(let failure): send(.failure(ApplicationFailure(subject: "Diagnostics of \(instance.application.name)", reason: .foundation(failure as NSError))))
        }
    }

    func mark(quitSent sent: Bool) {
        quitSent = sent
        update()
    }

    private func note(_ notice: Result<WindowServerConnection.Notice, ApplicationFailure>) {
        switch notice[case: \.success]?.notification {
            case .appUnresponsive, .appResponsive: update()
            case .created, .destroyed, .shown, .hidden:
                windowsChanged = true
                windowUpdates.continuation.yield()
                updates.continuation.yield()
            case let notification:
                reordered = reordered || notification == .reordered
                windowUpdates.continuation.yield()
        }
    }

    private func refresh() {
        let process: pid_t = instance.process.pid
        let listed: [InstanceState.Window]
        do throws(ApplicationFailure) { listed = try InstanceState.Window.querySpaces(of: InstanceState.Window.all(.optionAll, of: process, remote: true)) } catch {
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
        switch WindowServerConnection.focusedProcesses().front {
            case .success(let read): front = read
            case .failure(let failure):
                send(.failure(failure))
                return
        }
        let normal: [InstanceState.Window]
        do throws(ApplicationFailure) { normal = try InstanceState.Window.all([.optionOnScreenOnly, .excludeDesktopElements]).filter { row in row.layer == CGWindowLevelForKey(.normalWindow) } } catch
        {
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
        if !instance.process.hasExited { relinquish() }
        observer = nil
        observations = []
        updates.continuation.finish()
        windowUpdates.continuation.finish()
        do {
            if instance.process.hasExited { _ = try tableFile.url.ifPresent { () throws in try FileManager.default.removeItem(at: tableFile.url) } }
        } catch {
            send(.failure(ApplicationFailure(subject: tableFile.url.path(percentEncoded: false), cause: error)))
        }
        let ending: [UUID: AsyncStream<Message>.Continuation] = subscribers.withLock { held in held.take() } ?? [:]
        for subscriber in ending.values { subscriber.finish() }
        let waiting: [NSAccessibility.Notification: [UUID: AsyncStream<Void>.Continuation]] = noticed.withLock { noticed in exchange(&noticed.waiting, with: [:]) }
        for waiter in waiting.values.flatMap(\.values) { waiter.finish() }
        let spans: [UUID: AsyncStream<Processed>.Continuation] = processing.withLock { held in exchange(&held, with: [:]) }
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
        case failure(ApplicationFailure)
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
                        change: .started(identifier: instance.application.bundleIdentifier, name: instance.application.localizedName, url: instance.application.bundleURL),
                    )
                )
            )
            for container in open.values where container.prompting {
                let activation: ActivationState? = secured[container.ref].map { _ in instance.application.isActive ? .foreground : .background }
                let prompting = InstanceEvent.Change(prompting: container, secure: secured[container.ref], activation: activation)
                continuation.yield(.event(InstanceEvent(instance: instance.process, sequence: sequence, at: .now, change: prompting)))
            }
        }
        continuation.onTermination = { _ in self.subscribers.withLock { held in held?[id] = nil } }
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
        continuation.onTermination = { _ in self.noticed.withLock { noticed in noticed.waiting[name]?[id] = nil } }
        noticed.withLock { noticed in noticed.waiting[name, default: [:]][id] = continuation }
        return stream
    }

    func processed() -> (reports: AsyncStream<Processed>, idling: Bool)? {
        guard case .success = observer, answered.contains(.eventProcessed) else { return nil }
        let (reports, continuation) = AsyncStream<Processed>.makeStream()
        let id = UUID()
        continuation.onTermination = { [updates] _ in
            self.processing.withLock { held in held[id] = nil }
            updates.continuation.yield()
        }
        processing.withLock { held in held[id] = continuation }
        register()
        return (reports, answered.contains(.mainThreadIdle))
    }

    nonisolated func delivered(
        _ proving: (userData: ClosedRange<Int64>, stateID: Int64)?,
        in reports: AsyncStream<Processed>?,
        clock: some Clock<Duration>,
    ) async throws(ApplicationFailure) -> Bool {
        guard let proving, let reports else { return false }
        let subject = "events delivered to \(instance.application.name)"
        return try await Task.withTimeout(messagingTimeout, expired: ApplicationFailure(subject: subject, reason: .unansweredMayHaveRun), clock: clock) {
            () async throws(ApplicationFailure) -> Bool in
            for await case .event(proving.userData, proving.stateID) in reports { return true }
            throw ApplicationFailure(subject: subject, reason: Task.isCancelled ? .cancelled : .system(.noSuchProcess))
        }
    }

    nonisolated func drained(_ reports: AsyncStream<Processed>?, clock: some Clock<Duration>, within limit: Duration) async throws(ApplicationFailure) -> Bool {
        guard let reports else { return false }
        let subject = "main thread of \(instance.application.name)"
        return try await Task.withTimeout(limit, clock: clock) { () async throws(ApplicationFailure) -> Bool in
            for await case .idle in reports { return true }
            throw ApplicationFailure(subject: subject, reason: Task.isCancelled ? .cancelled : .system(.noSuchProcess))
        } ?? false
    }

    package var current: InstanceState { state }

    private func send(_ message: Message) {
        subscribers.withLock { held in
            for subscriber in (held ?? [:]).values { subscriber.yield(message) }
        }
    }

    private func emit(_ change: InstanceEvent.Change) {
        sequence += 1
        send(.event(InstanceEvent(instance: instance.process, sequence: sequence, at: .now, change: change)))
    }

    private func emit(_ read: Result<InstanceEvent.Change, ProcessFailure>) {
        switch read {
            case .success(let change): emit(change)
            case .failure(let failure): send(.failure(ApplicationFailure(subject: "Diagnostics of \(instance.application.name)", reason: .process(failure))))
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

    private func intern(_ element: AXUIElement) -> Int {
        if let id = table[element] { return id }
        table[element] = handles.count
        handles.append(element)
        return handles.count - 1
    }

    func reference(of element: AXUIElement) -> Int? { table[element].flatMap { id in owners[id] } }

    private func intern(_ locator: Locator) -> Int {
        let (inserted, ref) = locators.append(locator)
        guard inserted else { return ref }
        switch tableFile.handle {
            case .success(let handle):
                do { try handle.write(contentsOf: JSONLines.encode(locator.steps)) } catch {
                    send(.failure(ApplicationFailure(subject: tableFile.url.path(percentEncoded: false), cause: error)))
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
            let index: Int? = locator.steps.firstIndex { step in step.key.is(\.document) }
            let live: [Locator] = index.flatMap { index in documents[Locator(steps: Array(locator.steps[...index]))] } ?? []
            return intern(live.count == 1 ? Locator(steps: live[0].steps + locator.steps.dropFirst((index ?? 0) + 1)) : locator)
        }
    }

    private func root(of locator: Locator) -> Int? { locators.firstIndex(of: Locator(steps: Array(locator.steps.prefix(1)))).flatMap { ref in located[ref] } }

    private func locate(_ tree: InterfaceTree) {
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
    }

    // --- [READS]

    private enum Reach {
        case window
        case menu
        case web
    }

    private func read(_ element: AXUIElement) throws(ApplicationFailure) -> (answer: AXError, element: Element) {
        let id = intern(element)
        let asked: ContinuousClock.Instant = .now
        let (answer, read) = try element.element(id, interning: intern)
        unanswered = answer == .cannotComplete ? unanswered ?? asked : nil
        guard read.role == .textArea, let range = read.values[.visibleCharacterRange]?.range, let value = read.values[.value]?.text,
            let visible = Range(NSRange(location: range.location, length: range.length), in: value)
        else { return (answer, read) }
        var shown: Element = read
        shown.values[.value] = .text(value: String(value[visible]))
        return (answer, shown)
    }

    private func application() throws(ApplicationFailure) -> Element {
        let (answer, app) = try read(applicationElement)
        guard answer == .success else { throw applicationElement.failure(answer, reading: NSAccessibility.Attribute.windows.rawValue) }
        guard let listed = app.values[.windows]?.list, !notifiedWindows.isEmpty else { return app }
        let windows: OrderedSet<Int> = OrderedSet(listed.compactMap(\.element) + notifiedWindows.values.map { element in intern(element) })
        var shown: Element = app
        shown.values[.windows] = .list(values: windows.map { id in AttributeValue.element(id: id) })
        return shown
    }

    private func walk(_ starts: [(id: Int, reach: Reach, depth: Int)], page: AccessibilitySnapshot.Page?) throws(ApplicationFailure) -> (elements: [Int: Element], truncated: [Int]) {
        let top: Int = intern(applicationElement)
        var elements: [Int: Element] = [:]
        var pending: [(id: Int, parent: Int?, reach: Reach, depth: Int)] = starts.reversed().map { start in (start.id, nil, start.reach, start.depth) }
        while let next = pending.popLast() {
            guard elements.count < budget, !Task.isCancelled else { return (elements, ([next] + pending).compactMap(\.parent)) }
            guard elements[next.id] == nil, let element = handles[next.id] else { continue }
            let (answer, node) = try read(element)
            switch answer {
                case .success: elements[next.id] = node
                case .cannotComplete, .apiDisabled: throw applicationElement.failure(answer, reading: NSAccessibility.Attribute.children.rawValue)
                default: continue
            }
            if node.role == .webAreaRole, node.values[.chromeAXNodeId] != nil { try enhance(element, complete: node.values[.language]?.text?.isEmpty == false) }
            let reach: Reach = next.reach == .menu && node.role.map(menuRoles.contains) == false ? .window : next.reach
            let depth: Int = reach == next.reach ? next.depth : Int.max
            let searched: Bool =
                try depth > 0 && node.role == .webAreaRole ? element.parameterizedAttributes().contains(.uiElementsForSearchPredicateParameterizedAttribute) : false
            let (children, below): ([Int], Reach) =
                switch (depth > 0, searched, reach, page?.collection == next.id) {
                    case (false, _, _, _), (true, false, .web, false): ([], reach)
                    case (true, true, _, _):
                        (try element.elements(matching: [.anyTypeSearchKey], containing: nil, visibleOnly: false).map { (found: AXUIElement) -> Int in intern(found) }, .web)
                    case (true, false, .web, true): (node.children(paging: page), .window)
                    case (true, false, .window, _), (true, false, .menu, _): (node.children(paging: page), reach)
                }
            pending += children.reversed().map { child in (child, next.id, below, depth - 1) }
            if let parent = node.values[.parent]?.element, reach != .menu, parent != top, elements[parent] == nil { pending.append((parent, nil, .window, 0)) }
        }
        return (elements, [])
    }

    private func snapshot(
        of app: Element,
        full: Set<Int>,
        menus: Bool = false,
        page: AccessibilitySnapshot.Page? = nil,
        reaching target: Int? = nil,
    ) throws(ApplicationFailure) -> AccessibilitySnapshot {
        let windows: [Int] = app.values[.windows]?.elements ?? []
        let bars: [Int] = [NSAccessibility.Attribute.menuBar, .extrasMenuBar].compactMap { attribute in app.values[attribute]?.element }.filter { bar in menus || full.contains(bar) }
        let targets: [Int] = [page?.collection, target].compactMap(\.self)
        let starts: [(id: Int, reach: Reach, depth: Int)] =
            bars.map { bar in (id: bar, reach: Reach.menu, depth: 2) } + windows.map { window in (id: window, reach: Reach.window, depth: full.contains(window) ? Int.max : 0) }
            + targets.map { id in (id: id, reach: Reach.window, depth: Int.max) }
        let (elements, truncated) = try walk(starts, page: page)
        var read = AccessibilitySnapshot(
            elements: Array(elements.values),
            roots: windows + bars,
            windows: self.windows(blocking: false),
            documents: open.values.compactMap(\.document),
            regular: instance.application.activationPolicy == .regular,
            focused: app.values[.focusedUIElement]?.element,
            truncated: truncated + windows.filter { window in !full.contains(window) },
            extras: app.values[.extrasMenuBar]?.element,
            page: page,
        )
        let (described, hollow): (Set<CGWindowID>, [CGWindowID: Int]) = (read.described, read.opaqueContainers)
        let served: [(id: Int, host: Int?)] = try read.windows.filter { row in row.remote != nil && !described.contains(row.number) }.map {
            (row: InstanceState.Window) throws(ApplicationFailure) -> (id: Int, host: Int?)? in
            let server: pid_t? = try row.remote.flatMap { (remote: CGWindowID) throws(ApplicationFailure) -> pid_t? in
                try InstanceState.Window.all(.optionIncludingWindow, relativeTo: remote).first?.owner
            }
            let listed: [AXUIElement] =
                try server.map { (owner: pid_t) throws(ApplicationFailure) -> [AXUIElement] in
                    do throws(ApplicationFailure) {
                        return try AXUIElementCreateApplication(owner).elements(.windows)
                    } catch  where error.reason.is(\.notOpen) || error.reason == .system(.noSuchProcess) {
                        return []
                    }
                } ?? []
            for element in listed where try element.window == row.number { return (id: intern(element), host: hollow[row.number]) }
            return nil
        }
        .compactMap(\.self)
        let (reached, cut) = try walk(served.map { entry in (id: entry.id, reach: Reach.window, depth: Int.max) }, page: page)
        let links: [Int: [NSAccessibility.Attribute: AttributeValue]] = Dictionary(
            served.flatMap { (entry: (id: Int, host: Int?)) -> [(Int, [NSAccessibility.Attribute: AttributeValue])] in
                entry.host.map { host in
                    [(host, [.children: AttributeValue.list(values: [.element(id: entry.id)])]), (entry.id, [.parent: AttributeValue.element(id: host)])]
                } ?? []
            }
        ) { first, _ in first }
        read.elements = elements.merging(reached) { held, _ in held }.values.map { element in
            links[element.id].map { link in
                var linked: Element = element
                linked.values.merge(link) { _, linked in linked }
                return linked
            } ?? element
        }
        let unhosted: [Int] = served.filter { entry in entry.host == nil }.map(\.id)
        read.roots = windows + unhosted + bars
        read.truncated += cut
        read.full = full.union(unhosted)
        return read
    }

    // --- [CHANGES]

    private func merged(_ snapshot: AccessibilitySnapshot) throws(ApplicationFailure) -> InterfaceTree {
        scrolled.subtract(snapshot.full)
        let read = InterfaceTree(snapshot, sequence: sequence, ref: intern)
        for control in read.containers.flatMap(\.controls) {
            guard let held = controls[control.ref]?.control else { continue }
            if let value = control.value, held.value != value { emit(.value(control: control.ref, kind: control.kind, value: value)) }
            if let evidence = control.selected, held.selected != evidence || held.value != control.value { emit(.selection(control: control.ref, kind: control.kind, evidence: evidence)) }
            if held.label != control.label { emit(.title(control: control.ref)) }
            if held.expanded != control.expanded { emit(.expanded(control: control.ref)) }
        }
        locate(read)
        let windows: Set<Int> = Set(snapshot.roots)
        let menuKinds: Set<Container.Kind> = [.menuBar, .statusItem]
        let menuBars: [Container] = read.containers.filter { container in menuKinds.contains(container.kind) }
        let within: [Container] = read.containers.filter { container in
            !menuKinds.contains(container.kind) && root(of: container.locator).map(snapshot.full.contains) == true
        }
        let fresh: OrderedDictionary<Int, Container> = OrderedDictionary(within.map { container in (container.ref, container) }) { first, _ in first }
        let closed: OrderedDictionary<Int, Container> = open.filter { ref, container in
            container.kind != .menu && fresh[ref] == nil && root(of: container.locator).map { root in snapshot.full.contains(root) || !windows.contains(root) } != false
        }
        let opened: OrderedDictionary<Int, Container> = fresh.filter { ref, _ in open[ref] == nil }
        for container in closed.values { shut(container) }
        for ref in opened.keys { openedBy[ref] = pressed }
        var entered: [Int: InstanceEvent.Answer] = [:]
        for container in fresh.values where container.prompting && secured[container.ref] == nil {
            let field: Control? = container.controls.first { control in control.subrole == .secureTextField }
            let element: AXUIElement? = field.flatMap { field in located[field.ref].flatMap { id in handles[id] } }
            guard let field, let element else { continue }
            let writable: Bool
            do throws(ApplicationFailure) { writable = try element.settable(.value) } catch  where error.reason.is(\.notOpen) { continue }
            guard !writable else { continue }
            entered[container.ref] = InstanceEvent.Answer(ref: field.ref, label: field.label?.text)
        }
        for (ref, container) in fresh where opened[ref] != nil || entered[ref] != nil {
            let activation: ActivationState? = entered[ref].map { _ in instance.application.isActive ? .foreground : .background }
            let prompting = InstanceEvent.Change(prompting: container, secure: entered[ref], activation: activation)
            emit(container.prompting ? prompting : .opened(container: ref, kind: container.kind, title: container.title))
        }
        secured.merge(entered) { _, read in read }
        open.merge(fresh) { _, read in read }
        if !closed.isEmpty || !opened.isEmpty { refresh() }
        bars = menuBars + bars.filter { held in !menuBars.contains { read in read.kind == held.kind } }
        let records: [Int: Element] = Dictionary(snapshot.elements.map { element in (element.id, element) }) { first, _ in first }
        for container in fresh.values + menuBars {
            let popover: Element? = container.kind == .popover ? located[container.ref].flatMap { id in records[id] } : nil
            let linked: Int? = popover?.values[.linkedUIElements]?.elements.first
            let anchor: (control: Control, container: Int)? = linked.flatMap { id in owners[id] }.flatMap { ref in controls[ref] }
            try observe(container, opener: anchor ?? openedBy[container.ref])
        }
        let existing: Set<Int> = Set(read.containers.map(\.ref))
        return InterfaceTree(sequence: sequence, containers: read.containers + open.values.filter { container in container.kind == .menu && !existing.contains(container.ref) }, located: read.located)
    }

    private func observe(_ container: Container, opener: (control: Control, container: Int)?) throws(ApplicationFailure) {
        guard let observation = try InterfaceSnapshot(container, in: open, build: build, opener: opener, after: sent[container.ref], at: .now, locator: { ref in locators[ref] }) else { return }
        sent[container.ref] = observation
        send(.observation(SessionSnapshot(instance: instance.process, identifier: instance.application.bundleIdentifier, language: language.minimalIdentifier, observation: observation)))
    }

    private func shut(_ container: Container) {
        let ref = container.ref
        let front: String? = instance.application.isActive ? nil : NSWorkspace.shared.frontmostApplication?.localizedName
        emit(.closed(container: ref, kind: container.kind, title: container.title, front: front))
        sent[ref] = nil
        open[ref] = nil
        secured[ref] = nil
        openedBy[ref] = nil
    }

    private func reconcile(_ marked: [AXUIElement: Set<NSAccessibility.Notification>]) throws(ApplicationFailure) {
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
            uniqueKeysWithValues: try marked.map { (entry: [AXUIElement: Set<NSAccessibility.Notification>].Element) throws(ApplicationFailure) -> (AXUIElement, Element)? in
                guard entry.value.contains(.valueChanged), entry.value.isDisjoint(with: invalidating) else { return nil }
                return try (entry.key, read(entry.key).element)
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
            try rewalked.keys.map { (element: AXUIElement) throws(ApplicationFailure) -> Int? in
                guard let rooted = table[element].flatMap({ id in owners[id] }).flatMap({ ref in root(of: locators[ref]) }) else {
                    return try read(element).element.values[.topLevelUIElement]?.element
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
        let subject: String = instance.application.name
        let noticedNow: [AXUIElement: Set<NSAccessibility.Notification>] = pendingNotifications.withLock { held in exchange(&held, with: [:]) }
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
        let read = Result { () throws(ApplicationFailure) -> InstanceState.Activity in
            let thread: MainThread
            do throws(Errno) { thread = try MainThread(of: instance.process) } catch { throw ApplicationFailure(subject: subject, reason: .system(error)) }
            let pending: Duration? = try serial.flatMap { serial throws(ApplicationFailure) -> Duration? in try pendingEventAge(of: serial) }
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
            do throws(ApplicationFailure) {
                if !held, instance.application.activationPolicy != .prohibited || !marked.isEmpty { try reconcile(marked) }
                let writes: Bool = if case .undecided = assistance { !held && mode == .active } else { false }
                let accepts: Bool = try writes ? applicationElement.settable(.manualAccessibility) : false
                let refused: ApplicationFailure? = accepts ? manuallyAccessible(true) : nil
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

    private func windows(blocking: Bool) -> [InstanceState.Window] {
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

    // --- [INTERFACE]

    package func interface(_ scope: InterfaceTree.ReadScope, known: InterfaceTree.CachedContainers? = nil) async throws(ApplicationFailure) -> InterfaceTree {
        while !ApplicationSession.stepping, steps.running > 0 { await withCheckedContinuation { waiter in steps.waiting.append(waiter) } }
        setActive()
        update()
        return try await tree(scope, known: try shifted() ? nil : known)
    }

    private func tree(_ scope: InterfaceTree.ReadScope, known: InterfaceTree.CachedContainers?) async throws(ApplicationFailure) -> InterfaceTree {
        switch scope {
            case .application:
                let verified: Set<String> = known?.build == build ? known?.containers ?? [] : []
                var menus: Bool = bars.isEmpty
                for bar in bars where !verified.contains(try bar.locator.text()) { menus = true }
                let app: Element = try application()
                var kept: Set<Int> = []
                for container in open.values where container.parent == nil {
                    if verified.contains(try container.locator.text()), let element = located[container.ref], !scrolled.contains(element) { kept.insert(element) }
                }
                let windows: Set<Int> = Set(app.values[.windows]?.elements ?? []).subtracting(kept)
                var read: AccessibilitySnapshot = try snapshot(of: app, full: windows, menus: menus)
                read.recognized = try await recognizeText(in: read.popUpWindows.map(\.number), labels: known?.labels ?? [])
                let tree: InterfaceTree = try merged(read)
                let fresh: [Container] = tree.containers.filter { container in root(of: container.locator).map(kept.contains) != true }
                let held: [Container] = open.values.filter { container in container.kind != .menu && root(of: container.locator).map(kept.contains) == true }
                return InterfaceTree(sequence: tree.sequence, containers: fresh + held, located: tree.located, pointer: try Pointer(of: instance.application, windows: read.windows))
            case .container(let ref):
                guard let within = open[ref]?.locator, let root = root(of: within) else { throw stale(ref) }
                let tree = try merged(try snapshot(of: try application(), full: [root]))
                return InterfaceTree(sequence: tree.sequence, containers: tree.containers.filter { container in container.locator.steps.starts(with: within.steps) }, located: tree.located)
            case .menu(let ref):
                return try level(of: ref)
            case .rows(let ref, let from, let count):
                guard let collection = located[ref], let element = handles[collection], let held = controls[ref], let root = root(of: held.control.locator) else { throw stale(ref) }
                func lineage(from current: AXUIElement?) throws(ApplicationFailure) -> [Element] {
                    guard let current, current != applicationElement else { return [] }
                    let node: Element = try read(current).element
                    return [node] + (try lineage(from: node.values[.parent]?.element.flatMap { (id: Int) -> AXUIElement? in handles[id] }))
                }
                let ancestors: [Element] = try lineage(from: element)
                let barAttributes: [NSAccessibility.Attribute] = [.verticalScrollBar, .horizontalScrollBar]
                let barIDs: [Int] = ancestors.flatMap { node in barAttributes.compactMap { attribute in node.values[attribute]?.element } }
                let bars: [AXUIElement] = barIDs.compactMap { id in handles[id] }
                let positions: [(bar: AXUIElement, value: AttributeValue.Scalar?)] = try bars.map { (bar: AXUIElement) throws(ApplicationFailure) in
                    (bar, try bar.value(.value)?.scalar)
                }
                var rowValues: CFArray?
                let listedError = unsafe AXUIElementCopyAttributeValues(element, NSAccessibility.Attribute.rows.rawValue as CFString, from, count, &rowValues)
                guard listedError == .success else { throw element.failure(listedError, reading: NSAccessibility.Attribute.rows.rawValue) }
                let rows: [Int] = rowValues.flatMap { values in AttributeValue(values, interning: intern)?.elements } ?? []
                let tree = InterfaceTree(try snapshot(of: try application(), full: [root], page: AccessibilitySnapshot.Page(collection: collection, rows: rows)), sequence: sequence, ref: intern)
                locate(tree)
                for (bar, value) in positions {
                    let restored: Result<Void, ApplicationFailure> = Result { () throws(ApplicationFailure) in
                        let now: AttributeValue.Scalar? = try bar.value(.value)?.scalar
                        guard let value, let boxed = value.accessibility, now != value else { return }
                        let subject = "scroll position of \(bar.name)"
                        let written: AXError = AXUIElementSetAttributeValue(bar, NSAccessibility.Attribute.value.rawValue as CFString, boxed as CFTypeRef)
                        guard written == .success else { throw ApplicationFailure(written, subject: subject, process: bar.process, call: .action) }
                        let after: AttributeValue.Scalar? = try bar.value(.value)?.scalar
                        guard after == value else { throw ApplicationFailure(subject: subject, reason: .readBack(after)) }
                    }
                    if case .failure(let failure) = restored { send(.failure(failure)) }
                }
                return InterfaceTree(sequence: sequence, containers: tree.containers.filter { read in read.ref == held.container }, located: tree.located)
            case .text(let ref):
                let scope: (locator: Locator, container: Int)? =
                    controls[ref].map { (held: (control: Control, container: Int)) -> (locator: Locator, container: Int) in (held.control.locator, held.container) }
                    ?? open[ref].map { (held: Container) -> (locator: Locator, container: Int) in (held.locator, held.ref) }
                guard let id = located[ref], let element = handles[id], let scope, let root = root(of: scope.locator) else { throw stale(ref) }
                var read = try snapshot(of: try application(), full: [root], reaching: id)
                let record: Element? = read.elements.first { record in record.id == id }
                read.runs[id] = try record.map { (record: Element) throws(ApplicationFailure) in try element.runs(of: record, interning: intern) } ?? []
                let tree = InterfaceTree(read, sequence: sequence, ref: intern)
                return InterfaceTree(sequence: sequence, containers: tree.containers.filter { container in container.ref == scope.container }, located: tree.located)
            case .menus:
                return InterfaceTree(sequence: sequence, containers: bars + levels.values, located: [:])
        }
    }

    private func level(of ref: Int) throws(ApplicationFailure) -> InterfaceTree {
        guard let item = located[ref].flatMap({ id in handles[id] }), let opener = controls[ref], let opens = opener.control.opens else { throw stale(ref) }
        let children: [Int] = try read(item).element.values[.children]?.elements ?? []
        let held: [Int] = try children.filter { (child: Int) throws(ApplicationFailure) -> Bool in
            let role: NSAccessibility.Role? = try handles[child]?.role
            return role == .menu
        }
        let menus: [Int] = Array(held.prefix(1))
        let (elements, truncated) = try walk(menus.map { menu in (id: menu, reach: .menu, depth: 2) }, page: nil)
        let snap = AccessibilitySnapshot(
            elements: Array(elements.values),
            roots: menus,
            windows: [],
            documents: open.values.compactMap(\.document),
            regular: true,
            focused: nil,
            truncated: truncated,
            extras: nil,
        )
        let level = InterfaceTree(snap, sequence: sequence, under: Dictionary(uniqueKeysWithValues: menus.map { menu in (menu, locators[opens]) }), ref: intern)
        if let held = level.containers.first, !held.controls.isEmpty {
            levels[ref] = held
            locate(level)
            try observe(held, opener: opener)
        }
        return level
    }

    // --- [ACTIVATION]

    package enum ActivationState: CaseTagged, Equatable, Sendable {
        case background
        case foreground
        case restored(back: Bool)
    }

    package func activate(clock: some Clock<Duration> = SuspendingClock()) async throws(ApplicationFailure) -> ActivationState {
        let subject = "activating \(instance.application.name)"
        let ahead: Bool = instance.application.isActive
        let activations: AsyncStream<Message> = messages()
        try ForegroundGrant.shared.permit(instance.process.pid).get()
        let front: NSRunningApplication = try WindowServerConnection.focusedProcesses().front.get().flatMap(NSRunningApplication.init(processIdentifier:)) ?? .current
        guard ahead || instance.application.activate(from: front, options: []) else { throw ApplicationFailure(subject: subject, reason: .refused) }
        let seen: Void? = if ahead { () } else { try await next({ change in change[case: \.frontmost] == true ? () : nil }, in: activations, clock: clock) }
        guard seen != nil else { throw ApplicationFailure(subject: subject, reason: .noChangeSeen) }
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

    // --- [MENUS]

    private static let actions = DispatchQueue(label: String(reflecting: ApplicationSession.self), attributes: .concurrent)

    private func track(_ menu: AXUIElement, openedBy control: Control? = nil) throws(ApplicationFailure) {
        let head: Element = try read(menu).element
        guard head.role == .menu, let frame = head.frame, !frame.isEmpty else { return }
        let row: InstanceState.Window? = rows.filter { row in row.onScreen && row.layer == CGWindowLevelForKey(.popUpMenuWindow) && row.frame.contains(frame) }
            .min { first, second in first.frame.width * first.frame.height < second.frame.width * second.frame.height }
        let listing: Int? = owners[head.id].flatMap { ref in locators.firstIndex(of: Locator(steps: Array(locators[ref].steps.dropLast()))) }
        let parent: Int? = head.values[.parent]?.element.flatMap { id in owners[id] }
        let opener: (control: Control, container: Int)? = [control?.ref, listing, parent].compactMap { ref in ref.flatMap { ref in controls[ref] } }.first
        let (elements, truncated) = try walk([(id: head.id, reach: .menu, depth: 2)], page: nil)
        let shown: [Element] = elements.values.map { element in
            guard element.id == head.id else { return element }
            var placed: Element = element
            placed.window = row?.number
            return placed
        }
        let snap = AccessibilitySnapshot(
            elements: shown,
            roots: [head.id],
            windows: row.map { row in [row] } ?? [],
            documents: open.values.compactMap(\.document),
            regular: true,
            focused: nil,
            truncated: truncated,
            extras: nil,
        )
        let address: Locator? = opener.map { entry in
            entry.control.opens.map { ref in locators[ref] } ?? entry.control.locator.appending(Locator.Step(role: .element(.menu), key: .sole))
        }
        let tree = InterfaceTree(snap, sequence: sequence, under: address.map { locator in [head.id: locator] } ?? [:], ref: intern)
        guard let container = tree.containers.first(where: { container in container.kind == .menu && !container.controls.isEmpty }) else { return }
        let appeared: Bool = open[container.ref] == nil
        locate(tree)
        open[container.ref] = container
        if let opener { openedBy[container.ref] = opener }
        if appeared { emit(.opened(container: container.ref, kind: .menu, title: container.title)) }
        try observe(container, opener: opener)
    }

    nonisolated func presenting<Value>(
        _ ref: Int?,
        by opening: NSAccessibility.Action? = nil,
        keeping: Bool = false,
        clock: some Clock<Duration> = SuspendingClock(),
        _ body: ([Container]) async throws(ApplicationFailure) -> Value,
    ) async throws(ApplicationFailure) -> (value: Value, activation: ActivationState?, restored: ApplicationFailure?) {
        guard let ref else { return (try await body([]), nil, nil) }
        let process: pid_t = instance.process.pid
        let front: NSRunningApplication? = try WindowServerConnection.focusedProcesses().front.get().flatMap(NSRunningApplication.init(processIdentifier:))
        var levels: [(container: Container?, activation: ActivationState?, keeping: Bool)] = []
        let value: Result<Value, ApplicationFailure> = await Result { () async throws(ApplicationFailure) -> Value in
            while let level = try await self.popUp(toward: ref, by: opening, keeping: keeping, past: levels.count, clock: clock) { levels.append(level) }
            return try await body(levels.compactMap(\.container))
        }
        let kept: Bool = value.is(\.success) && levels.contains(where: \.keeping)
        let keptMenu: Bool = kept && levels.last?.container?.kind == .menu
        let opened: Int? = keptMenu ? nil : levels.first { level in level.container?.kind == .menu && level.activation != nil }?.container?.ref
        let closed: Result<Void, ApplicationFailure> = await withTaskCancellationShield { await Result { () async throws(ApplicationFailure) in try await self.cancel(opened, clock: clock) } }
        let standing: Bool = kept || levels.contains { level in level.container.map { container in container.kind != .menu } == true }
        let restoring: Result<Bool?, ApplicationFailure> = await withTaskCancellationShield {
            await Result { () async throws(ApplicationFailure) -> Bool? in
                let fronted: pid_t? = try WindowServerConnection.focusedProcesses().front.get()
                guard !standing, let front, front.processIdentifier != process, fronted == process else { return nil }
                let activations = await self.messages()
                guard front.activate(from: self.instance.application, options: []) else { return false }
                let receded: Void? = try await self.next({ change in change[case: \.frontmost] == false ? () : nil }, in: activations, clock: clock)
                return receded != nil
            }
        }
        let (back, unrestored): (Bool?, ApplicationFailure?) =
            switch restoring {
                case .success(let back): (back, nil)
                case .failure(let failure): (false, failure)
            }
        let unclosed: ApplicationFailure? =
            switch closed {
                case .success: nil
                case .failure(let failure): failure
            }
        let presented: Value = try value.get()
        let shown: [ActivationState] = levels.compactMap(\.activation)
        let fronted: pid_t? = try WindowServerConnection.focusedProcesses().front.get()
        let ahead: Bool = standing && !shown.isEmpty && front?.processIdentifier != process && fronted == process
        let stated: ActivationState? = ahead ? .foreground : shown.first { held in held == .foreground } ?? shown.first
        let activation: ActivationState? = back.map(ActivationState.restored(back:)) ?? stated
        return (presented, activation, unclosed ?? unrestored)
    }

    nonisolated func presenting<Value>(
        _ refs: ArraySlice<Int>,
        clock: some Clock<Duration> = SuspendingClock(),
        _ body: ([Container]) async throws(ApplicationFailure) -> Value,
    ) async throws(ApplicationFailure) -> (value: Value, activation: ActivationState?, restored: ApplicationFailure?) {
        guard let ref = refs.first else { return (try await body([]), nil, nil) }
        let reached = try await presenting(ref, clock: clock) {
            (outer: [Container]) async throws(ApplicationFailure) -> (value: Value, activation: ActivationState?, restored: ApplicationFailure?) in
            try await presenting(refs.dropFirst(), clock: clock) { (inner: [Container]) async throws(ApplicationFailure) -> Value in try await body(outer + inner) }
        }
        return (reached.value.value, reached.activation ?? reached.value.activation, reached.value.restored ?? reached.restored)
    }

    private func popUp(
        toward ref: Int,
        by opening: NSAccessibility.Action?,
        keeping: Bool,
        past count: Int,
        clock: some Clock<Duration>,
    ) async throws(ApplicationFailure) -> (container: Container?, activation: ActivationState?, keeping: Bool)? {
        guard locators.indices.contains(ref) else { throw stale(ref) }
        let openers: [(control: Control, action: NSAccessibility.Action)] = Array(openers(along: locators[ref].steps, by: opening))
        guard openers.indices.contains(count) else { return nil }
        let (opener, requested): (Control, NSAccessibility.Action) = openers[count]
        let terminal: Bool = opener.ref == ref && opening != nil
        let kept: Bool = keeping && terminal
        let extra: Bool = bars.contains { bar in bar.kind == .statusItem && opener.locator.steps.starts(with: bar.locator.steps) }
        let native: Bool = bars.contains { bar in bar.kind == .menuBar && opener.locator.steps.starts(with: bar.locator.steps) }
        guard !extra || opening != nil || opener.ref != ref else { return nil }
        let element: AXUIElement = try await resolve(opener.ref)
        let shown: Element = try read(element).element
        let anchored: [Container] = open.values.filter { (held: Container) -> Bool in
            held.kind == .menu ? held.locator.steps.dropLast().elementsEqual(opener.locator.steps) : openedBy[held.ref]?.control.ref == opener.ref
        }
        for standing in anchored where try usable(standing) { return (standing, nil, kept) }
        let action: NSAccessibility.Action = !terminal && !shown.actions.contains(requested) && shown.actions.contains(.showMenu) ? .showMenu : requested
        let subject: String = "\(action.rawValue) on \(element.name)"
        guard action != .showMenu || shown.actions.contains(.showMenu) else { throw ApplicationFailure(subject: subject, reason: .refused) }
        let process: pid_t = instance.process.pid
        if shown.frame?.isEmpty != false, extra { throw ApplicationFailure(subject: "frame of \(element.name)", reason: .absent) }
        if native, opener.role == .menuBarItem {
            let owner: NSRunningApplication? = NSWorkspace.shared.menuBarOwningApplication
            guard owner?.processIdentifier == process else { throw ApplicationFailure(subject: subject, reason: .frontElsewhere(owner?.localizedName)) }
        }
        let events = messages(replaying: false)
        let before: Set<CGWindowID> = try Set(InstanceState.Window.all([.optionOnScreenOnly, .excludeDesktopElements], of: process).map(\.number))
        let existing: Set<Int> = Set(open.values.filter { held in held.kind != .menu || !held.locator.steps.dropLast().elementsEqual(opener.locator.steps) }.map(\.ref))
        let collapsed: Bool = shown.flag(.expanded) == false
        let (replies, reply) = AsyncStream<Result<AXError, ApplicationFailure>>.makeStream(bufferingPolicy: .bufferingNewest(1))
        pressing(opener.ref)
        defer { pressing(nil) }
        let hold = try await ForegroundGrant.shared.holding(
            excluding: { application in application.processIdentifier == process },
            { () async throws(ApplicationFailure) -> (readback: Opening?, pressed: Task<Result<AXError, ApplicationFailure>, Never>) in
                let pressed: Task<Result<AXError, ApplicationFailure>, Never> = Task(executorPreference: ApplicationSession.actions) {
                    let answer = Result { () throws(ApplicationFailure) -> AXError in try ApplicationSession.press(element, action: action) }
                    reply.yield(answer)
                    reply.finish()
                    return answer
                }
                let readback: Opening? = try await Task.withTimeout(messagingTimeout, clock: clock) { () async throws(ApplicationFailure) -> Opening in
                    let states = events.filter { message in message.is(\.state) }.map { _ in Result<AXError, ApplicationFailure>?.none }
                    for await wake in chain([Result<AXError, ApplicationFailure>?.none].async, merge(states, replies.map(Optional.some))) {
                        _ = try wake?.get()
                        guard let read = try await self.opening(of: opener, after: existing, windows: before, collapsed: collapsed) else { continue }
                        return read
                    }
                    throw ApplicationFailure(subject: subject, reason: Task.isCancelled ? .cancelled : .system(.noSuchProcess))
                }
                return (readback, pressed)
            },
        )
        if let released = hold.released { send(.failure(released)) }
        let (readback, pressed) = try hold.value.get()
        let activation: ActivationState = instance.application.isActive ? .foreground : .background
        switch readback {
            case .container(let container): return (container, activation, kept)
            case .expanded: return (nil, activation, kept)
            case .none:
                let replied: AXError = try await pressed.value.get()
                throw replied == .cannotComplete ? ApplicationFailure(replied, subject: subject, process: process, call: .action) : ApplicationFailure(subject: subject, reason: .noChangeSeen)
        }
    }

    private enum Opening: Sendable {
        case container(Container)
        case expanded
    }

    private func opening(of opener: Control, after existing: Set<Int>, windows: Set<CGWindowID>, collapsed: Bool) throws(ApplicationFailure) -> Opening? {
        guard let element = located[opener.ref].flatMap({ id in handles[id] }) else { return nil }
        let (answer, shown) = try read(element)
        guard answer == .success else { return nil }
        let children = Set(shown.children)
        let linked = Set(shown.values[.linkedUIElements]?.elements ?? [])
        for id in children {
            guard let child = handles[id] else { continue }
            do throws(ApplicationFailure) {
                try track(child, openedBy: opener)
            } catch  where error.reason == .unanswered {}
        }
        let fresh = open.values.filter { held in !existing.contains(held.ref) }
        let attached: [Container] = fresh.filter { (held: Container) -> Bool in
            guard let id = located[held.ref] else { return false }
            let addressed: Bool = held.kind == .menu && held.locator.steps.dropLast().elementsEqual(opener.locator.steps)
            return addressed || children.contains(id) || linked.contains(id)
        }
        for scope in attached where try usable(scope) { return .container(scope) }
        let appeared: [Container] = try fresh.filter { (held: Container) throws(ApplicationFailure) -> Bool in
            guard held.parent == nil, openedBy[held.ref]?.control.ref == opener.ref, held.window.map({ number in !windows.contains(number) }) == true else { return false }
            return try usable(held)
        }
        if appeared.count == 1 { return appeared.first.map(Opening.container) }
        let expanded: Bool? = shown.flag(.expanded)
        guard collapsed, expanded == true else { return nil }
        if let root = root(of: opener.locator) { scrolled.insert(root) }
        return .expanded
    }

    private func usable(_ container: Container) throws(ApplicationFailure) -> Bool {
        guard !container.opaque, !container.closed, !container.controls.isEmpty || !container.text.isEmpty,
            let element = located[container.ref].flatMap({ id in handles[id] })
        else { return false }
        if let number = container.window {
            let row: InstanceState.Window? = try InstanceState.Window.all(.optionIncludingWindow, relativeTo: number).first { row in row.number == number }
            guard row?.onScreen == true else { return false }
        }
        return try element.frame?.isEmpty == false
    }

    private func openers(along steps: [Locator.Step], by opening: NSAccessibility.Action?) -> some Sequence<(control: Control, action: NSAccessibility.Action)> {
        steps.indices.lazy.compactMap { index -> (control: Control, action: NSAccessibility.Action)? in
            let control: Control? = self.locators.firstIndex(of: Locator(steps: Array(steps[...index]))).flatMap { ref in self.controls[ref]?.control }
            return switch (control, index < steps.count - 1, opening) {
                case (.some(let control), false, .some(let action)): (control, action)
                case (.some(let control), _, _) where control.opens != nil || control.opensPopup == true: (control, .press)
                case (.some(let control), true, _) where steps[index + 1].role == .element(.menu): (control, .showMenu)
                case (.some, _, _), (.none, _, _): nil
            }
        }
    }

    private func cancel(_ level: Int?, clock: some Clock<Duration>) async throws(ApplicationFailure) {
        guard let level, open[level] != nil, let element = located[level].flatMap({ id in handles[id] }) else { return }
        let events = messages()
        let answer = AXUIElementPerformAction(element, NSAccessibility.Action.cancel.rawValue as CFString)
        guard try await next({ change in change[case: \.closed]?.container == level ? () : nil }, in: events, clock: clock) != nil else {
            let subject = "\(NSAccessibility.Action.cancel.rawValue) on \(element.name)"
            throw answer == .success
                ? ApplicationFailure(subject: subject, reason: .noChangeSeen)
                : ApplicationFailure(answer, subject: subject, process: instance.process.pid)
        }
    }

    nonisolated func next<Matched: Sendable>(
        _ change: @escaping @Sendable (InstanceEvent.Change) async -> Matched?,
        in events: AsyncStream<Message>,
        clock: some Clock<Duration>,
        within limit: Duration = messagingTimeout,
    ) async throws(ApplicationFailure) -> Matched? {
        let subject = "waiting on \(instance.application.name)"
        return try await Task.withTimeout(limit, clock: clock) { () async throws(ApplicationFailure) -> Matched in
            var replayed: Int = .min
            for await event in events.compactMap({ message in message[case: \.event] }) {
                if event.change.is(\.started) { replayed = event.sequence }
                guard event.sequence > replayed, let matched = await change(event.change) else { continue }
                return matched
            }
            throw ApplicationFailure(subject: subject, reason: Task.isCancelled ? .cancelled : .system(.noSuchProcess))
        }
    }

    // --- [ACTIONS]

    struct ActionTarget: Sendable {
        let window: CGWindowID?
        let control: Int?
        let placed: [Int: CGWindowID]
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
            case .opened(let container, let kind, _), .prompting(let container, let kind, _, _, _, _, _, _, _, _):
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
    nonisolated static func press(_ element: AXUIElement, action: NSAccessibility.Action) throws(ApplicationFailure) -> AXError {
        let shortened: AXError = AXUIElementSetMessagingTimeout(element, Float(messagingTimeout / 2 / .seconds(1)))
        guard shortened == .success else { throw ApplicationFailure(shortened, subject: "AX timeout of \(element.name)", process: element.process) }
        let answer: AXError = AXUIElementPerformAction(element, action.rawValue as CFString)
        let restored: AXError = AXUIElementSetMessagingTimeout(element, 0)
        guard [.success, .cannotComplete].contains(answer) else { throw ApplicationFailure(answer, subject: "\(action.rawValue) on \(element.name)", process: element.process) }
        guard restored == .success else { throw ApplicationFailure(restored, subject: "restoring AX timeout of \(element.name)", process: element.process) }
        return answer
    }

    func pressing(_ ref: Int?) { pressed = ref.flatMap { ref in controls[ref] } }

    nonisolated func step<Value: Sendable, Failure: Error>(_ body: @escaping @Sendable () async throws(Failure) -> Value) async throws(Failure) -> Value {
        await hold(1)
        let session: AsyncStream<Message> = await messages()
        let outcome: Result<Value, Failure> = await Result { () async throws(Failure) -> Value in
            try await Task.race(
                { () async throws(Failure) -> Value in try await ApplicationSession.$stepping.withValue(true) { await Result(catching: body) }.get() },
                until: { () async -> Result<Value, Failure>? in
                    _ = await session.first { message in message[case: \.event]?.change.is(\.exited) == true }
                    return nil
                },
            )
        }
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

    func perform<Value: Sendable>(on ref: Int?, _ body: @Sendable (AXUIElement?) throws(ApplicationFailure) -> Value) async throws(ApplicationFailure) -> Value {
        let element: AXUIElement? = if let ref { try await resolve(ref) } else { nil }
        return try body(element)
    }

    private func resolve(_ ref: Int) async throws(ApplicationFailure) -> AXUIElement {
        guard locators.indices.contains(ref) else { throw stale(ref) }
        let live = { () -> AXUIElement? in self.located[ref].flatMap { id in self.handles[id] } }
        let steps: [Locator.Step] = locators[ref].steps
        let within: InterfaceTree.ReadScope? = open.values.last { container in steps.starts(with: container.locator.steps) }.map { container in .container(ref: container.ref) }
        let scope: InterfaceTree.ReadScope? = within ?? (open.isEmpty && bars.isEmpty ? .application : nil)
        if live() == nil, let scope { _ = try await interface(scope) }
        for (opener, _) in openers(along: locators[ref].steps, by: nil)
        where live() == nil && opener.ref != ref && opener.opens != nil && located[opener.ref].flatMap({ id in handles[id] }) != nil {
            _ = try level(of: opener.ref)
        }
        let row: (control: Control, container: Int)?
        if let held = controls[ref] {
            row = held.control.kind == .row ? held : held.control.parent.flatMap { parent in controls[parent] }
        } else {
            row = nil
        }
        let list: AXUIElement? = row.flatMap { row in self.lists[row.control.ref] }.flatMap { list in self.located[list] }.flatMap { id in self.handles[id] }
        if live() == nil, let row, let index = row.control.index, let list {
            var rowValues: CFArray?
            let readError = unsafe AXUIElementCopyAttributeValues(list, NSAccessibility.Attribute.rows.rawValue as CFString, index, 1, &rowValues)
            guard readError == .success else { throw list.failure(readError, reading: NSAccessibility.Attribute.rows.rawValue) }
            let fetched: AXUIElement? = rowValues.flatMap { values in AttributeValue(values, interning: intern)?.elements.first }.flatMap { id in self.handles[id] }
            let scrolling: NSAccessibility.Action = .scrollToVisibleAction
            let shown: AXError? = fetched.map { row in AXUIElementPerformAction(row, scrolling.rawValue as CFString) }
            if let fetched, let shown, shown != .success { throw ApplicationFailure(shown, subject: "\(scrolling.rawValue) on \(fetched.name)", process: fetched.process, call: .action) }
            if shown == .success { _ = try await interface(.container(ref: row.container)) }
        }
        guard let element = live() else { throw stale(ref) }
        return element
    }

    func frame(of ref: Int) async throws(ApplicationFailure) -> (window: CGWindowID?, frame: CGRect) {
        if let shown = drawn[ref] {
            guard rows.contains(where: { row in row.number == shown.window }) else { throw stale(ref) }
            return (shown.window, shown.frame)
        }
        let element = try await resolve(ref)
        let (answer, values) = element.attributes([.position, .size], interning: intern)
        guard answer == .success else { throw element.failure(answer, reading: "frame") }
        guard let frame = values.frame else { throw ApplicationFailure(subject: "frame of \(element.name)", reason: .absent) }
        return (open[controls[ref]?.container ?? ref]?.window, frame)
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
    ) async throws(ApplicationFailure) -> (reply: AppleEventValue, written: Result<[URL], FileFailure>, released: ApplicationFailure?) {
        guard let url = instance.application.bundleURL else { throw ApplicationFailure(subject: "pid \(instance.process.pid)", reason: .absent) }
        await consent()
        let installation: Installation
        do throws(ApplicationsFailure) {
            installation = try Installation(at: url)
        } catch {
            throw ApplicationFailure(error)
        }
        let dictionary = try await dictionaries.dictionary(of: installation)
        let pid = instance.process.pid
        let (hold, written) = try await FileEvent.written(await documentFiles) { () async throws(ApplicationFailure) in
            try await ForegroundGrant.shared.holding(
                excluding: { application in application.processIdentifier == pid },
                { () async throws(AggregateError<AppleEventFailure>) in try await dictionary.send(nil, arguments: arguments, target: NSAppleEventDescriptor(processIdentifier: pid)) },
            )
        }
        let reply: Result<AppleEventValue, ApplicationFailure> = hold.value.mapError { (failures: AggregateError<AppleEventFailure>) -> ApplicationFailure in
            ApplicationFailure(
                subject: instance.application.name,
                reason: .attempts(failures.errors.map { failure in ApplicationFailure(subject: instance.application.name, reason: .event(failure)) }),
            )
        }
        return (try reply.get(), written, hold.released)
    }

    private func stale(_ ref: Int) -> ApplicationFailure {
        let steps: [Locator.Step] = locators.indices.contains(ref) ? locators[ref].steps : []
        let reached: Container? = open.values.lazy.filter { container in steps.starts(with: container.locator.steps) }.max { first, second in first.locator.steps.count < second.locator.steps.count }
        let control: Control? = controls[ref]?.control
        let role: String = control.flatMap { control in control.role.description(with: control.subrole) } ?? "reference"
        let subject: String = (control?.label?.text ?? open[ref]?.title).map { label in "\(role) \(String(reflecting: label))" } ?? role
        return ApplicationFailure(subject: subject, reason: .notOpen(nearest: reached?.controls.compactMap(\.label?.text) ?? []))
    }
}
