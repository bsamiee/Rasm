package import AppKit
package import AppleEvents
@unsafe @preconcurrency import ApplicationServices
import AsyncAlgorithms
import CasePaths
import CasePathsCore
import Concurrency
import Diagnostics
import Encoding
import Files
import OSLog
import OrderedCollections
import Processes
import SPI
import Synchronization
import System

// --- [CONSTANTS] -----------------------------------------------------------------------

private let notifications: [NSAccessibility.Notification] = [
    .mainWindowChanged, .focusedWindowChanged, .focusedUIElementChanged, .windowCreated, .windowMoved, .windowResized, .windowMiniaturized, .windowDeminiaturized, .drawerCreated,
    .sheetCreated, .helpTagCreated, .valueChanged, .uiElementDestroyed, NSAccessibility.Notification(rawValue: kAXElementBusyChangedNotification), .menuOpened, .menuClosed,
    NSAccessibility.Notification(rawValue: kAXMenuItemSelectedNotification), .rowCountChanged, .rowExpanded, .rowCollapsed, .selectedCellsChanged, .unitsChanged,
    .selectedChildrenMoved, .selectedChildrenChanged, .resized, .moved, .created, .selectedRowsChanged, .selectedColumnsChanged, .selectedTextChanged, .titleChanged, .layoutChanged,
    .announcementRequested, .layoutComplete, .loadComplete, .remoteApplicationElementsAdded, .remoteApplicationElementsRemoved,
]
private let attending: Set<NSAccessibility.Notification> = [.windowCreated, .drawerCreated, .sheetCreated]
private let invalidating: Set<NSAccessibility.Notification> = [
    .windowCreated, .drawerCreated, .sheetCreated, .created, .uiElementDestroyed, .layoutChanged, .rowCountChanged, .rowExpanded, .rowCollapsed, .titleChanged, .windowMiniaturized,
    .windowDeminiaturized, .unitsChanged, .selectedChildrenChanged, .selectedRowsChanged, .selectedCellsChanged, .layoutComplete, .loadComplete, .remoteApplicationElementsAdded,
    .remoteApplicationElementsRemoved,
]
private let windowSelection: Set<NSAccessibility.Notification> = [.mainWindowChanged, .focusedWindowChanged]
private let menuVisibility: Set<NSAccessibility.Notification> = [.menuOpened, .menuClosed]
private let moving: Set<NSAccessibility.Notification> = [.windowMoved, .windowResized, .moved, .resized]
private let menuRoles: Set<NSAccessibility.Role> = [.menuBar, .menuBarItem, .menu, .menuItem]
private let budget: (nodes: Int, time: Duration) = (4000, .seconds(3))
let pressOpened: Set<NSAccessibility.Role> = [.menuBarItem, .popUpButton, .menuButton]

// --- [SERVICES] ------------------------------------------------------------------------

struct RunLoopSource: ~Copyable {
    private let source: CFRunLoopSource

    init(_ source: CFRunLoopSource) {
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        self.source = source
    }

    deinit {
        let invalidated: CFRunLoopSource = source
        CFRunLoopPerformBlock(CFRunLoopGetMain(), CFRunLoopMode.commonModes.rawValue) { CFRunLoopSourceInvalidate(invalidated) }
        CFRunLoopWakeUp(CFRunLoopGetMain())
    }
}

package actor InstanceObserver {
    // --- [STATE]

    package enum Depth: String, Decodable, Sendable {
        case attended
        case driven
    }

    static let tables: URL = .temporaryDirectory.appending(
        components: Bundle.main.bundleIdentifier ?? ProcessInfo.processInfo.processName,
        String(describing: InstanceObserver.self),
        directoryHint: .isDirectory,
    )

    package nonisolated let instance: Instance
    package private(set) var language: Locale.Language
    private let queue: DispatchSerialQueue
    private let serial: ProcessSerialNumber?
    private let build: String?
    private let applicationElement: AXUIElement
    private let observer: Result<AXObserver, ApplicationFailure>
    private let updates: (stream: AsyncStream<Void>, continuation: AsyncStream<Void>.Continuation) = AsyncStream.makeStream(bufferingPolicy: .bufferingNewest(1))
    private let pendingNotifications: Mutex<[AXUIElement: Set<NSAccessibility.Notification>]> = Mutex([:])
    private let noticed: Mutex<(announced: [(text: String, priority: InstanceEvent.Change.Priority?)], waiting: [NSAccessibility.Notification: [UUID: AsyncStream<Void>.Continuation]])> = Mutex(
        ([], [:])
    )
    private let subscribers: Mutex<[UUID: AsyncStream<Message>.Continuation]?> = Mutex([:])
    private let windowUpdates: (stream: AsyncStream<Void>, continuation: AsyncStream<Void>.Continuation) = AsyncStream.makeStream(bufferingPolicy: .bufferingNewest(1))
    private var observing: RunLoopSource?
    private var deferredNotifications: [AXUIElement: Set<NSAccessibility.Notification>] = [:]
    private var reordered: Bool = false
    private var lowered: Set<CGWindowID> = []
    private var stepWindows: Set<CGWindowID> = []
    private var quitSent: Bool = false
    private var windowsChanged: Bool = false
    private var rows: [InstanceState.Window] = []
    private var depth: Depth = .attended
    private var manual: Bool?
    private var observations: [NSKeyValueObservation] = []
    private var answered: Set<NSAccessibility.Notification> = []
    private var table: [AXUIElement: Int] = [:]
    private var handles: [AXUIElement?] = []
    private var locators: OrderedSet<Locator>
    private let tableFile: (url: URL, handle: Result<FileHandle, ApplicationFailure>)
    private var located: [Int: Int] = [:]
    private var scrolled: Set<Int> = []
    private var steps: (running: Int, waiting: [CheckedContinuation<Void, Never>]) = (0, [])
    @TaskLocal private static var stepping: Bool = false
    private var drawn: [Int: (window: CGWindowID, frame: CGRect)] = [:]
    private var latency: Duration?
    private var owners: [Int: Int] = [:]
    private var controls: [Int: (control: Control, container: Int)] = [:]
    private var lists: [Int: Int] = [:]
    private var open: OrderedDictionary<Int, Container> = [:]
    private var secured: [Int: InstanceEvent.Answer] = [:]
    private var sent: [Int: Observation] = [:]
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
        let callback: AXObserverCallbackWithInfo = { _, element, notification, info, refcon in
            guard let watch: InstanceObserver = unsafe refcon.map({ refcon in unsafe Unmanaged<InstanceObserver>.fromOpaque(refcon).takeUnretainedValue() }) else { return }
            let name = NSAccessibility.Notification(rawValue: notification as String)
            let fields: [String: Any] = info as? [String: Any] ?? [:]
            let named: [AXUIElement] = [kAXUIElementsKey, remoteApplicationElementsKey].flatMap { (key: String) -> [AXUIElement] in fields[key] as? [AXUIElement] ?? [] }
            let announcement: String? = name == .announcementRequested ? (fields[kAXAnnouncementKey] as? NSAttributedString)?.string ?? (fields[kAXAnnouncementKey] as? String) : nil
            let priority: InstanceEvent.Change.Priority? = (fields[kAXPriorityKey] as? Int).flatMap(AXPriority.init(rawValue:)).flatMap(InstanceEvent.Change.Priority.init)
            watch.pendingNotifications.withLock { pending in
                for changed in named.isEmpty ? [element] : named {
                    if menuVisibility.contains(name) { pending[changed, default: []].subtract(menuVisibility) }
                    pending[changed, default: []].insert(name)
                }
            }
            watch.noticed.withLock { noticed in
                noticed.announced += announcement.map { text in [(text, priority)] } ?? []
                for waiter in noticed.waiting[name, default: [:]].values { waiter.yield() }
            }
            watch.updates.continuation.yield()
        }
        var created: AXObserver?
        let answer: AXError = unsafe AXObserverCreateWithInfoCallback(instance.process.pid, callback, &created)
        self.instance = instance
        let localization: String? = bundle.flatMap { (bundle: Bundle) -> String? in
            Bundle.preferredLocalizations(from: bundle.localizations, forPreferences: preferred).first ?? bundle.developmentLocalization
        }
        language = localization.map { localization in Locale.Language(identifier: Locale.canonicalLanguageIdentifier(from: localization)) } ?? Locale.current.language
        build = bundle?.object(forInfoDictionaryKey: kCFBundleVersionKey as String) as? String
        applicationElement = AXUIElementCreateApplication(instance.process.pid)
        observer =
            if let created { .success(created) } else {
                .failure(ApplicationFailure(answer, subject: "Accessibility notifications of \(instance.application.name)", process: instance.process.pid))
            }
        activation = (instance.application.isActive, instance.application.isHidden)
        state = .running(
            InstanceState.Activity(status: .launching, active: instance.application.isActive, windows: [], usage: nil, statusItems: nil)
        )
        var serial = ProcessSerialNumber()
        self.serial = unsafe findProcess(instance.process.pid, &serial) ? serial : nil
        queue = DispatchSerialQueue(label: "\(String(reflecting: InstanceObserver.self)) \(instance.process)")
        let file: URL = InstanceObserver.tables.appending(component: instance.process.rawValue)
        var seed: OrderedSet<Locator> = []
        let handle: Result<FileHandle, ApplicationFailure>
        do {
            let decoder = JSONDecoder()
            let lines: [Data] = try file.ifPresent { () throws -> Data in try Data(contentsOf: file) }?.split(separator: UInt8(ascii: "\n")) ?? []
            seed = OrderedSet(try lines.map { (line: Data) throws -> Locator in Locator(steps: try decoder.decode([Locator.Step].self, from: line)) })
            try FileManager.default.createDirectory(at: InstanceObserver.tables, withIntermediateDirectories: true)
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
        var stated: CFTypeRef?
        let spoken: String? = unsafe AXUIElementCopyAttributeValue(applicationElement, NSAccessibility.Attribute.preferredLanguage.rawValue as CFString, &stated) == .success ? stated as? String : nil
        language = spoken.map { (spoken: String) -> Locale.Language in Locale.Language(identifier: Locale.canonicalLanguageIdentifier(from: spoken)) } ?? language
        observing = observer[case: \.success].map { observer in RunLoopSource(AXObserverGetRunLoopSource(observer)) }
        observations = [\NSRunningApplication.isActive, \.isHidden, \.isFinishedLaunching].map { [updates] property in
            instance.application.observe(property) { _, _ in updates.continuation.yield() }
        }
        rows = InstanceState.Window.all(.optionAll, of: process)[process, default: []]
        register()
        switch observer {
            case .success: update()
            case .failure(let failure): publish(.failed(failure: failure))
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
        let refcon = unsafe Unmanaged.passUnretained(self).toOpaque()
        let wanted: Set<NSAccessibility.Notification> = depth == .driven ? Set(notifications) : attending
        let added: [(notification: NSAccessibility.Notification, answer: AXError)] = notifications.filter { (notification: NSAccessibility.Notification) -> Bool in
            wanted.contains(notification) && !answered.contains(notification)
        }
        .map { (notification: NSAccessibility.Notification) -> (notification: NSAccessibility.Notification, answer: AXError) in
            (notification, unsafe AXObserverAddNotification(observer, applicationElement, notification.rawValue as CFString, refcon))
        }
        let removed: [(notification: NSAccessibility.Notification, answer: AXError)] =
            steps.running > 0
            ? []
            : answered.subtracting(wanted).map { (notification: NSAccessibility.Notification) -> (notification: NSAccessibility.Notification, answer: AXError) in
                (notification, AXObserverRemoveNotification(observer, applicationElement, notification.rawValue as CFString))
            }
        let registered: [NSAccessibility.Notification] = added.filter { (held: (notification: NSAccessibility.Notification, answer: AXError)) -> Bool in held.answer != .cannotComplete }
            .map(\.notification)
        let unregistered: [NSAccessibility.Notification] = removed.filter { (held: (notification: NSAccessibility.Notification, answer: AXError)) -> Bool in held.answer != .cannotComplete }
            .map(\.notification)
        answered.formUnion(registered)
        answered.subtract(unregistered)
        let answers: [(notification: NSAccessibility.Notification, answer: AXError)] = added + removed
        for (notification, answer) in answers where ![AXError.success, .cannotComplete, .notificationUnsupported, .notificationAlreadyRegistered, .notificationNotRegistered].contains(answer) {
            send(.failure(ApplicationFailure(answer, subject: "\(notification.rawValue) notifications of \(instance.application.name)", process: instance.process.pid)))
        }
    }

    package func drive() {
        guard depth == .attended else { return }
        depth = .driven
        manual = nil
        reordered = true
        register()
        windowUpdates.continuation.yield()
        updates.continuation.yield()
    }

    package func attend() {
        guard depth == .driven else { return }
        depth = .attended
        if steps.running == 0 { release() }
    }

    private func release() {
        register()
        let restored: AXError? =
            manual == true ? AXUIElementSetAttributeValue(applicationElement, NSAccessibility.Attribute.manualAccessibility.rawValue as CFString, kCFBooleanFalse) : nil
        if let restored, restored != .success { send(.failure(applicationElement.failure(restored, reading: NSAccessibility.Attribute.manualAccessibility.rawValue))) }
        manual = nil
        lowered = []
    }

    func report(_ found: Result<DiagnosticReport, ProcessFailure>) { emit(found.map(InstanceEvent.Change.reported(report:))) }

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
        let ordered: Bool = exchange(&reordered, with: false)
        let blocking: Bool = state[case: \.running]?.status.is(\.unresponsive) == true
        let before: [CGWindowID: InstanceState.Window] = Dictionary(windows(blocking: blocking).map { row in (row.number, row) }) { first, _ in first }
        rows = InstanceState.Window.all(.optionAll, of: process)[process, default: []]
        let shown: [InstanceState.Window] = windows(blocking: blocking)
        let after: [CGWindowID: InstanceState.Window] = Dictionary(shown.map { row in (row.number, row) }) { first, _ in first }
        let events: [(change: WindowNotification, window: InstanceState.Window)] = OrderedSet(shown.map(\.number) + before.keys.sorted()).flatMap {
            (number: CGWindowID) -> [(change: WindowNotification, window: InstanceState.Window)] in
            let changes: [WindowNotification?] =
                switch (before[number], after[number]) {
                    case (.none, .some): [.created]
                    case (.some, .none): [.destroyed]
                    case (.some(let held), .some(let read)):
                        [
                            held.onScreen != read.onScreen && (read.spaces.isEmpty || held.hidden != read.hidden) ? (read.onScreen ? .shown : .hidden) : nil,
                            held.layer != read.layer ? .levelChanged : nil, held.frame.origin != read.frame.origin ? .moved : nil, held.frame.size != read.frame.size ? .resized : nil,
                            Set(read.spaces).isSubset(of: held.spaces) ? nil : .addedToSpace, Set(held.spaces).isSubset(of: read.spaces) ? nil : .removedFromSpace,
                        ]
                    case (.none, .none): []
                }
            return (after[number] ?? before[number]).map { row in changes.compactMap(\.self).map { change in (change: change, window: row) } } ?? []
        }
        for event in events where event.window.container == nil || ![WindowNotification.created, .destroyed, .moved, .resized].contains(event.change) {
            emit(.window(change: event.change, window: event.window))
        }
        let gone: [CGWindowID: Bool] = Dictionary(
            events.compactMap { (event: (change: WindowNotification, window: InstanceState.Window)) -> (CGWindowID, Bool)? in
                switch event.change {
                    case .destroyed: (event.window.number, true)
                    case .hidden: (event.window.number, false)
                    default: nil
                }
            }
        ) { first, second in first || second }
        for container in open.values {
            switch (container.window.flatMap { (number: CGWindowID) -> Bool? in gone[number] }, container.kind) {
                case (true?, _), (false?, .menu): shut(container)
                case (false?, _), (nil, _): continue
            }
        }
        if case .running(var activity) = state {
            activity.windows = windows(blocking: blocking)
            publish(.running(activity))
        }
        let appeared: [CGWindowID] = events.filter { (event: (change: WindowNotification, window: InstanceState.Window)) -> Bool in [WindowNotification.shown, .created].contains(event.change) }
            .map(\.window.number)
        if steps.running > 0 { stepWindows.formUnion(appeared) }
        if depth == .driven, ordered || !appeared.isEmpty { reorder() }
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
        let listed: [[String: Any]] = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
        let normal: [(owner: pid_t, window: CGWindowID)] = listed.compactMap { (row: [String: Any]) -> (owner: pid_t, window: CGWindowID)? in
            guard row[kCGWindowLayer as String] as? Int == InstanceState.Window.Band.normal.level, let owner = row[kCGWindowOwnerPID as String] as? pid_t,
                let window = row[kCGWindowNumber as String] as? CGWindowID
            else { return nil }
            return (owner, window)
        }
        let fronted: Int = front == process ? 0 : normal.firstIndex { (row: (owner: pid_t, window: CGWindowID)) -> Bool in row.owner == front } ?? 0
        let covering: Set<CGWindowID> = Set(normal[..<fronted].compactMap { (row: (owner: pid_t, window: CGWindowID)) -> CGWindowID? in row.owner == process ? row.window : nil })
        let raised: Bool = !covering.isSubset(of: lowered) && covering.isDisjoint(with: stepWindows)
        lowered = raised ? covering : lowered.intersection(covering)
        if raised, !instance.application.unhide() { send(.failure(ApplicationFailure(subject: "Unhiding \(instance.application.name)", reason: .refused))) }
    }

    func finish() async {
        guard let living else { return }
        living.cancel()
        await living.value
    }

    private func close() async {
        observing = nil
        CFRunLoopPerformBlock(CFRunLoopGetMain(), CFRunLoopMode.commonModes.rawValue) { @Sendable [self] in withExtendedLifetime(self) {} }
        CFRunLoopWakeUp(CFRunLoopGetMain())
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
        let running: [Task<Void, Never>] = exchange(&tasks, with: []) + [exchange(&sampling, with: nil)?.task].compactMap(\.self)
        for task in running { task.cancel() }
        for task in running { await task.value }
    }

    // --- [MESSAGES]

    @CasePathable
    enum Message: Sendable {
        case state(InstanceState)
        case event(InstanceEvent)
        case observation(Report)
        case failure(ApplicationFailure)
    }

    package struct Report: Encodable, Sendable {
        let instance: ProcessInstance
        let identifier: String?
        let language: String
        let observation: Observation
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
            for container in open.values where container.asking {
                let presentation: Presentation? = secured[container.ref].map { _ in instance.application.isActive ? .forward : .behind }
                let asking = InstanceEvent.Change(asking: container, secure: secured[container.ref], presentation: presentation)
                continuation.yield(.event(InstanceEvent(instance: instance.process, sequence: sequence, at: .now, change: asking)))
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
        if depth == .driven, sampling == nil, after?.status.is(\.unresponsive) == true, before?.status.is(\.unresponsive) != true {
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

    func reference(of element: AXUIElement) -> Int? { table[element].flatMap { (id: Int) -> Int? in owners[id] } }

    private func intern(_ locator: Locator) -> Int {
        let (inserted, ref) = locators.append(locator)
        guard inserted else { return ref }
        do {
            try tableFile.handle.get().write(contentsOf: JSONEncoder.jsonLines.encodeLine(locator.steps))
        } catch {
            send(.failure(error as? ApplicationFailure ?? ApplicationFailure(subject: tableFile.url.path(percentEncoded: false), cause: error)))
        }
        return ref
    }

    package func intern(_ locators: [Locator]) -> [Int] {
        drive()
        let opened: [Locator] = open.values.map(\.locator)
        let documented: [Locator] = opened.filter { (held: Locator) -> Bool in held != held.stored }
        let documents: [Locator: [Locator]] = Dictionary(grouping: documented) { (held: Locator) -> Locator in held.stored }
        return locators.map { (locator: Locator) -> Int in
            let index: Int? = locator.steps.firstIndex { step in step.key.is(\.document) }
            let live: [Locator] = index.flatMap { index in documents[Locator(steps: Array(locator.steps[...index]))] } ?? []
            return intern(live.count == 1 ? Locator(steps: live[0].steps + locator.steps.dropFirst((index ?? 0) + 1)) : locator)
        }
    }

    private func root(of locator: Locator) -> Int? { locators.firstIndex(of: Locator(steps: Array(locator.steps.prefix(1)))).flatMap { ref in located[ref] } }

    private func locate(_ model: InterfaceModel) {
        located.merge(model.located) { _, read in read }
        drawn.merge(model.drawn) { _, read in read }
        owners.merge(model.located.map { ref, element in (element, ref) }) { _, read in read }
        controls.merge(model.containers.flatMap { container in container.controls.map { control in (control.ref, (control: control, container: container.ref)) } }) { _, read in read }
        for container in model.containers {
            var list: Int?
            for control in container.controls where control.parent == nil || control.parent == control.ref {
                list = control.kind == .row ? list : control.kind == .multi ? control.ref : nil
                if control.kind == .row, let list { lists[control.ref] = list }
            }
        }
    }

    // --- [READS]

    private enum Reach {
        case window
        case menu
    }

    private func read(_ element: AXUIElement) -> (answer: AXError, element: Element) {
        let id = intern(element)
        let asked: ContinuousClock.Instant = .now
        let (answer, read) = element.element(id, interning: intern)
        unanswered = answer == .cannotComplete ? unanswered ?? asked : nil
        guard read.role == .textArea, let range = read.facts[.visibleCharacterRange]?.range, let value = read.facts[.value]?.text,
            let visible = Range(NSRange(location: range.location, length: range.length), in: value)
        else { return (answer, read) }
        var shown: Element = read
        shown.facts[.value] = .text(value: String(value[visible]))
        return (answer, shown)
    }

    private func application() throws(ApplicationFailure) -> Element {
        let (answer, app) = read(applicationElement)
        guard answer == .success else { throw applicationElement.failure(answer, reading: NSAccessibility.Attribute.windows.rawValue) }
        return app
    }

    private func walk(_ starts: [(id: Int, reach: Reach, depth: Int)], page: Hierarchy.Page?) throws(ApplicationFailure) -> (elements: [Int: Element], truncated: [Int]) {
        let deadline: SuspendingClock.Instant = SuspendingClock.now + budget.time
        let top: Int = intern(applicationElement)
        var elements: [Int: Element] = [:]
        var pending: [(id: Int, parent: Int?, reach: Reach, depth: Int)] = starts.reversed().map { start in (start.id, nil, start.reach, start.depth) }
        while let next = pending.popLast() {
            guard elements.count < budget.nodes, SuspendingClock.now < deadline else { return (elements, ([next] + pending).compactMap(\.parent)) }
            guard elements[next.id] == nil, let element = handles[next.id] else { continue }
            let (answer, node) = read(element)
            switch answer {
                case .success: elements[next.id] = node
                case .cannotComplete, .apiDisabled: throw applicationElement.failure(answer, reading: NSAccessibility.Attribute.children.rawValue)
                default: continue
            }
            let reach: Reach = next.reach == .menu && node.role.map(menuRoles.contains) == false ? .window : next.reach
            let depth: Int = reach == next.reach ? next.depth : Int.max
            let children: [Int] = depth > 0 ? node.children(paging: page) : []
            pending += children.reversed().map { child -> (id: Int, parent: Int?, reach: Reach, depth: Int) in (child, next.id, reach, depth - 1) }
            if let parent = node.facts[.parent]?.element, reach != .menu, parent != top, elements[parent] == nil { pending.append((parent, nil, .window, 0)) }
        }
        return (elements, [])
    }

    private func hierarchy(of app: Element, full: Set<Int>, menus: Bool = false, page: Hierarchy.Page? = nil) throws(ApplicationFailure) -> Hierarchy {
        let windows: [Int] = app.facts[.windows]?.elements ?? []
        let bars: [Int] = [NSAccessibility.Attribute.menuBar, .extrasMenuBar].compactMap { attribute in app.facts[attribute]?.element }.filter { bar in menus || full.contains(bar) }
        let starts: [(id: Int, reach: Reach, depth: Int)] =
            bars.map { bar in (id: bar, reach: Reach.menu, depth: 2) } + windows.map { window in (id: window, reach: Reach.window, depth: full.contains(window) ? Int.max : 0) }
        let (elements, truncated) = try walk(starts, page: page)
        var read = Hierarchy(
            elements: Array(elements.values),
            roots: windows + bars,
            windows: self.windows(blocking: false),
            documents: open.values.compactMap(\.document),
            regular: instance.application.activationPolicy == .regular,
            focused: app.facts[.focusedUIElement]?.element,
            truncated: truncated + windows.filter { window in !full.contains(window) },
            extras: app.facts[.extrasMenuBar]?.element,
            page: page,
        )
        let (described, hollow): (Set<CGWindowID>, [CGWindowID: Int]) = (read.described, read.unreadable)
        let served: [(id: Int, host: Int?)] = try read.windows.filter { row in row.remote != nil && !described.contains(row.number) }.map {
            (row: InstanceState.Window) throws(ApplicationFailure) -> (id: Int, host: Int?)? in
            let server: pid_t? = row.remote.flatMap(windowDescription(of:))?.owner
            let listed: [AXUIElement] =
                try server.map { (owner: pid_t) throws(ApplicationFailure) -> [AXUIElement] in
                    do throws(ApplicationFailure) {
                        return try AXUIElementCreateApplication(owner).elements(.windows)
                    } catch  where error.reason.is(\.notOpen) || error.reason == .system(.noSuchProcess) {
                        return []
                    }
                } ?? []
            let shown: AXUIElement? = listed.first { (element: AXUIElement) -> Bool in element.window == row.number }
            return shown.map { (element: AXUIElement) -> (id: Int, host: Int?) in (id: intern(element), host: hollow[row.number]) }
        }
        .compactMap(\.self)
        let (reached, cut) = try walk(served.map { entry in (id: entry.id, reach: Reach.window, depth: Int.max) }, page: page)
        let links: [Int: [NSAccessibility.Attribute: Fact]] = Dictionary(
            served.flatMap { (entry: (id: Int, host: Int?)) -> [(Int, [NSAccessibility.Attribute: Fact])] in
                entry.host.map { (host: Int) -> [(Int, [NSAccessibility.Attribute: Fact])] in
                    [(host, [.children: Fact.list(values: [.element(id: entry.id)])]), (entry.id, [.parent: Fact.element(id: host)])]
                } ?? []
            }
        ) { first, _ in first }
        read.elements = elements.merging(reached) { held, _ in held }.values.map { (element: Element) -> Element in
            links[element.id].map { (link: [NSAccessibility.Attribute: Fact]) -> Element in
                var linked: Element = element
                linked.facts.merge(link) { (_: Fact, linked: Fact) -> Fact in linked }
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

    private func merged(_ hierarchy: Hierarchy) throws(ApplicationFailure) -> InterfaceModel {
        scrolled.subtract(hierarchy.full)
        let read = InterfaceModel(hierarchy, sequence: sequence, ref: intern)
        for control in read.containers.flatMap(\.controls) {
            guard let held = controls[control.ref]?.control else { continue }
            if let value = control.value, held.value != value { emit(.value(control: control.ref, kind: control.kind, fact: value)) }
            if let evidence = control.selected, held.selected != evidence || held.value != control.value { emit(.selection(control: control.ref, kind: control.kind, evidence: evidence)) }
            if held.label != control.label { emit(.title(control: control.ref)) }
            if held.expanded != control.expanded { emit(.expanded(control: control.ref)) }
        }
        locate(read)
        let windows: Set<Int> = Set(hierarchy.roots)
        let menuKinds: Set<Container.Kind> = [.menuBar, .statusItem]
        let menuBars: [Container] = read.containers.filter { (container: Container) -> Bool in menuKinds.contains(container.kind) }
        let within: [Container] = read.containers.filter { (container: Container) -> Bool in
            let root: Int? = root(of: container.locator)
            return !menuKinds.contains(container.kind) && root.map(hierarchy.full.contains) == true
        }
        let fresh: OrderedDictionary<Int, Container> = OrderedDictionary(within.map { (container: Container) -> (Int, Container) in (container.ref, container) }) { first, _ in first }
        let closed: OrderedDictionary<Int, Container> = open.filter { ref, container in
            container.kind != .menu && fresh[ref] == nil && root(of: container.locator).map { root in hierarchy.full.contains(root) || !windows.contains(root) } != false
        }
        let opened: OrderedDictionary<Int, Container> = fresh.filter { ref, _ in open[ref] == nil }
        for container in closed.values { shut(container) }
        for ref in opened.keys { openedBy[ref] = pressed }
        var entered: [Int: InstanceEvent.Answer] = [:]
        for container in fresh.values where container.asking && secured[container.ref] == nil {
            let field: Control? = container.controls.first { (control: Control) -> Bool in control.subrole == .secureTextField }
            let element: AXUIElement? = field.flatMap { (field: Control) -> AXUIElement? in located[field.ref].flatMap { (id: Int) -> AXUIElement? in handles[id] } }
            guard let field, let element else { continue }
            let writable: Bool
            do throws(ApplicationFailure) { writable = try element.settable(.value) } catch  where error.reason.is(\.notOpen) { continue }
            guard !writable else { continue }
            entered[container.ref] = InstanceEvent.Answer(ref: field.ref, label: field.label?.text)
        }
        for (ref, container) in fresh where opened[ref] != nil || entered[ref] != nil {
            let presentation: Presentation? = entered[ref].map { _ in instance.application.isActive ? .forward : .behind }
            let asking = InstanceEvent.Change(asking: container, secure: entered[ref], presentation: presentation)
            emit(container.asking ? asking : .opened(container: ref, kind: container.kind, title: container.title))
        }
        secured.merge(entered) { _, read in read }
        open.merge(fresh) { _, read in read }
        if !closed.isEmpty || !opened.isEmpty { refresh() }
        bars = menuBars + bars.filter { held in !menuBars.contains { read in read.kind == held.kind } }
        let records: [Int: Element] = Dictionary(hierarchy.elements.map { (element: Element) -> (Int, Element) in (element.id, element) }) { first, _ in first }
        for container in fresh.values + menuBars {
            let popover: Element? = container.kind == .popover ? located[container.ref].flatMap { (id: Int) -> Element? in records[id] } : nil
            let linked: Int? = popover?.facts[.linkedUIElements]?.elements.first
            let anchor: (control: Control, container: Int)? = linked.flatMap { (id: Int) -> Int? in owners[id] }.flatMap { (ref: Int) -> (control: Control, container: Int)? in controls[ref] }
            try observe(container, opener: anchor ?? openedBy[container.ref])
        }
        return InterfaceModel(sequence: sequence, containers: read.containers + open.values.filter { container in container.kind == .menu }, located: read.located)
    }

    private func observe(_ container: Container, opener: (control: Control, container: Int)?) throws(ApplicationFailure) {
        guard let observation = try Observation(container, in: open, build: build, opener: opener, after: sent[container.ref], at: .now, locator: { ref in locators[ref] }) else { return }
        sent[container.ref] = observation
        send(.observation(Report(instance: instance.process, identifier: instance.application.bundleIdentifier, language: language.minimalIdentifier, observation: observation)))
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
        for (element, names) in marked where !names.isDisjoint(with: moving) {
            guard let ref = table[element].flatMap({ id in owners[id] }), let container = open[ref], let frame = read(element).element.frame else { continue }
            emit(.moved(container: ref, kind: container.kind, frame: frame))
        }
        for (element, names) in marked where names.contains(.menuClosed) {
            guard let ref = table[element].flatMap({ id in owners[id] }), let menu = open[ref], menu.kind == .menu else { continue }
            shut(menu)
        }
        for (element, names) in marked where names.contains(.menuOpened) { try track(element) }
        let changed: [AXUIElement: Element] = Dictionary(
            uniqueKeysWithValues: marked.compactMap { (entry: (key: AXUIElement, value: Set<NSAccessibility.Notification>)) -> (AXUIElement, Element)? in
                guard entry.value.contains(.valueChanged), entry.value.isDisjoint(with: invalidating) else { return nil }
                return (entry.key, read(entry.key).element)
            }
        )
        let scrollBars: [AXUIElement: Element] = changed.filter { (entry: (key: AXUIElement, value: Element)) -> Bool in entry.value.role == .scrollBar }
        scrolled.formUnion(scrollBars.values.compactMap { (bar: Element) -> Int? in bar.facts[.topLevelUIElement]?.element })
        var restated: Set<AXUIElement> = Set(scrollBars.keys)
        for (element, shown) in changed where scrollBars[element] == nil {
            guard let ref = table[element].flatMap({ id in owners[id] }), let held = controls[ref], held.control.kind.holdsValueAttribute, held.control.subrole != .secureTextField,
                let index = open[held.container]?.controls.firstIndex(where: { (control: Control) -> Bool in control.ref == ref })
            else { continue }
            restated.insert(element)
            let fact: Fact? = shown.facts[.value].flatMap { (fact: Fact) -> Fact? in fact.elements.isEmpty ? fact : nil }
            guard fact != held.control.value else { continue }
            let characters: Int? = held.control.numberOfCharacters.flatMap { _ in shown.facts[.numberOfCharacters]?.integer }
            controls[ref]?.control.value = fact
            controls[ref]?.control.numberOfCharacters = characters
            open[held.container]?.controls[index].value = fact
            open[held.container]?.controls[index].numberOfCharacters = characters
            if let fact { emit(.value(control: ref, kind: held.control.kind, fact: fact)) }
            if let container = open[held.container] { try observe(container, opener: nil) }
        }
        let rewalked: [AXUIElement: Set<NSAccessibility.Notification>] = marked.filter { element, names in
            !names.isDisjoint(with: invalidating) || (names.contains(.valueChanged) && !restated.contains(element))
        }
        let touched: Set<Int> = Set(
            rewalked.keys.compactMap { (element: AXUIElement) -> Int? in
                table[element].flatMap { id in owners[id] }.flatMap { ref in root(of: locators[ref]) } ?? read(element).element.facts[.topLevelUIElement]?.element
            }
        )
        let selectedWindow: Bool = marked.values.contains { (names: Set<NSAccessibility.Notification>) -> Bool in !names.isDisjoint(with: windowSelection) }
        let refocused: Bool = marked.values.contains { (names: Set<NSAccessibility.Notification>) -> Bool in names.contains(.focusedUIElementChanged) }
        if windowsChanged || marked.isEmpty || selectedWindow || refocused || !rewalked.isEmpty {
            let app = try application()
            windowsChanged = false
            if let element = app.facts[.focusedUIElement]?.element, element != focused {
                focused = element
                if let control = owners[element], let held = controls[control] { emit(.focused(control: control, kind: held.control.kind)) }
            }
            let windows: Set<Int> = Set(app.facts[.windows]?.elements ?? [])
            let known: Set<Int> = Set(open.values.filter { container in container.parent == nil && container.kind != .menu }.compactMap { container in located[container.ref] })
            let selected: [Int] = selectedWindow ? [NSAccessibility.Attribute.mainWindow, .focusedWindow].compactMap { attribute in app.facts[attribute]?.element }.filter(windows.contains) : []
            let full: Set<Int> = touched.union(windows.subtracting(known)).union(selected)
            if windows != known || !full.isEmpty { _ = try merged(try hierarchy(of: app, full: full)) }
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
        activation = now
        if marked.values.contains(where: { names in names.contains(.titleChanged) }) { windowUpdates.continuation.yield() }
        let read = Result { () throws(ApplicationFailure) -> InstanceState.Activity in
            let thread: MainThread
            do throws(Errno) { thread = try MainThread(of: instance.process) } catch { throw ApplicationFailure(subject: subject, reason: .system(error)) }
            let pending: Duration? = try serial.flatMap { serial throws(ApplicationFailure) -> Duration? in try pendingEventAge(of: serial) }
            let held: Bool = [.stopped, .traced].contains(thread.state) || pending != nil
            let standing: Bool = state[case: \.running]?.status.is(\.unresponsive) == true
            let inFlight: Duration? = [unanswered, sampling?.began].compactMap(\.self).min().map { (began: ContinuousClock.Instant) -> Duration in began.duration(to: .now) }
            let stalled: Bool =
                switch (pending, inFlight) {
                    case (.none, _): false
                    case (.some, .none): true
                    case (.some(let age), .some(let asked)): standing || asked < age
                }
            if held { deferredNotifications = marked }
            do throws(ApplicationFailure) {
                if !held, instance.application.activationPolicy != .prohibited || !marked.isEmpty { try reconcile(marked) }
                let settable: Bool? =
                    switch (held, depth, manual) {
                        case (false, .driven, nil): try applicationElement.settable(.manualAccessibility)
                        case (true, _, _), (_, .attended, _), (_, _, .some): nil
                    }
                let written: AXError? = settable.map { (settable: Bool) -> AXError in
                    settable ? AXUIElementSetAttributeValue(applicationElement, NSAccessibility.Attribute.manualAccessibility.rawValue as CFString, kCFBooleanTrue) : .success
                }
                let refused: ApplicationFailure? = written.flatMap { answer in
                    answer == .success ? nil : applicationElement.failure(answer, reading: NSAccessibility.Attribute.manualAccessibility.rawValue)
                }
                if let refused, refused.reason.is(\.unanswered) || refused.reason.is(\.unansweredMayHaveRun) || refused.reason == .system(.noSuchProcess) { throw refused }
                if let settable { manual = settable && written == .success }
                if let refused { send(.failure(refused)) }
            } catch  where error.reason.is(\.unanswered) || error.reason.is(\.unansweredMayHaveRun) {
                deferredNotifications = marked
            }
            let ready: Bool = instance.application.isFinishedLaunching || open.values.contains(where: \.asking)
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
                    let now = try ResourceUsage(of: instance.process)
                    return now.since(began ?? now)
                } : nil
            return InstanceState.Activity(
                status: status,
                active: activation.active,
                windows: windows(blocking: stalled),
                usage: usage,
                statusItems: nil,
            )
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
                blocking: (blocking || quitSent) && row.onScreen && row.band == .modalPanel,
            )
            described.asking = described.asking || held.contains(where: \.asking)
            return described
        }
    }

    // --- [MODEL]

    package func model(_ scope: InterfaceModel.Scope, known: InterfaceModel.Known? = nil) async throws(ApplicationFailure) -> InterfaceModel {
        while !InstanceObserver.stepping, steps.running > 0 { await withCheckedContinuation { (waiter: CheckedContinuation<Void, Never>) in steps.waiting.append(waiter) } }
        drive()
        update()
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
                let windows: Set<Int> = Set(app.facts[.windows]?.elements ?? []).subtracting(kept)
                var read: Hierarchy = try hierarchy(of: app, full: windows, menus: menus)
                read.recognized = try await recognizeText(in: read.flyouts.map(\.number), labels: known?.labels ?? [])
                let model: InterfaceModel = try merged(read)
                let fresh: [Container] = model.containers.filter { (container: Container) -> Bool in root(of: container.locator).map(kept.contains) != true }
                let held: [Container] = open.values.filter { (container: Container) -> Bool in container.kind != .menu && root(of: container.locator).map(kept.contains) == true }
                let containers: [Container] = fresh + held
                return InterfaceModel(sequence: model.sequence, containers: containers, located: model.located, pointer: Pointer(of: instance.application, windows: read.windows))
            case .container(let ref):
                guard let within = open[ref]?.locator, let root = root(of: within) else { throw stale(ref) }
                let model = try merged(try hierarchy(of: try application(), full: [root]))
                return InterfaceModel(
                    sequence: model.sequence,
                    containers: model.containers.filter { container in container.locator.steps.starts(with: within.steps) },
                    located: model.located,
                )
            case .menu(let ref):
                return try level(of: ref)
            case .rows(let ref, let from, let count):
                guard let multi = located[ref], let element = handles[multi], let held = controls[ref], let root = root(of: held.control.locator) else { throw stale(ref) }
                let ancestors: [Element] = Array(
                    Swift.sequence(first: read(element).element) { (node: Element) -> Element? in
                        let parent: AXUIElement? = node.facts[.parent]?.element.flatMap { (id: Int) -> AXUIElement? in self.handles[id] }
                        return parent.map { (parent: AXUIElement) -> Element in self.read(parent).element }
                    }
                    .prefix(while: { (node: Element) -> Bool in node.id != intern(applicationElement) })
                )
                let positions: [(bar: AXUIElement, value: Fact.Scalar?)] = try ancestors.flatMap { (node: Element) -> [Int] in
                    [NSAccessibility.Attribute.verticalScrollBar, .horizontalScrollBar].compactMap { (attribute: NSAccessibility.Attribute) -> Int? in node.facts[attribute]?.element }
                }
                .compactMap { (id: Int) -> AXUIElement? in handles[id] }
                .map { (bar: AXUIElement) throws(ApplicationFailure) -> (bar: AXUIElement, value: Fact.Scalar?) in (bar, try bar.fact(.value)?.scalar) }
                var listed: CFArray?
                let answer = unsafe AXUIElementCopyAttributeValues(element, NSAccessibility.Attribute.rows.rawValue as CFString, from, count, &listed)
                guard answer == .success else { throw element.failure(answer, reading: NSAccessibility.Attribute.rows.rawValue) }
                let rows: [Int] = listed.flatMap { list in Fact(list, interning: intern) }?.elements ?? []
                let model = InterfaceModel(try hierarchy(of: try application(), full: [root], page: Hierarchy.Page(multi: multi, rows: rows)), sequence: sequence, ref: intern)
                locate(model)
                for (bar, value) in positions {
                    let restored: Result<Void, ApplicationFailure> = Result { () throws(ApplicationFailure) in
                        let now: Fact.Scalar? = try bar.fact(.value)?.scalar
                        guard let value, let boxed = value.accessibility, now != value else { return }
                        let subject = "Scroll position of \(bar.name)"
                        let written: AXError = AXUIElementSetAttributeValue(bar, NSAccessibility.Attribute.value.rawValue as CFString, boxed)
                        guard written == .success else { throw ApplicationFailure(written, subject: subject, process: instance.process.pid, call: .action) }
                        let after: Fact.Scalar? = try bar.fact(.value)?.scalar
                        guard after == value else { throw ApplicationFailure(subject: subject, reason: .readBack(after)) }
                    }
                    if case .failure(let failure) = restored { send(.failure(failure)) }
                }
                return InterfaceModel(sequence: sequence, containers: model.containers.filter { read in read.ref == held.container }, located: model.located)
            case .text(let ref):
                guard let id = located[ref], let element = handles[id], let held = controls[ref], let root = root(of: held.control.locator) else { throw stale(ref) }
                var read = try hierarchy(of: try application(), full: [root])
                let record: Element? = read.elements.first { (record: Element) -> Bool in record.id == id }
                read.runs[id] = try record.map { (record: Element) throws(ApplicationFailure) -> [Control.Run] in try element.runs(of: record, interning: intern) } ?? []
                let model = InterfaceModel(read, sequence: sequence, ref: intern)
                return InterfaceModel(sequence: sequence, containers: model.containers.filter { container in container.ref == held.container }, located: model.located)
            case .menus:
                return InterfaceModel(sequence: sequence, containers: bars + levels.values, located: [:])
        }
    }

    private func level(of ref: Int) throws(ApplicationFailure) -> InterfaceModel {
        guard let item = located[ref].flatMap({ id in handles[id] }), let opener = controls[ref], let opens = opener.control.opens else { throw stale(ref) }
        var level = InterfaceModel(sequence: sequence, containers: [], located: [:])
        for _ in 0..<2 where level.containers.first?.controls.isEmpty != false {
            let children: [Int] = read(item).element.facts[.children]?.elements ?? []
            let menus: [Int] = [
                children.first { (child: Int) -> Bool in handles[child].map { (handle: AXUIElement) -> Bool in read(handle).element.role == .menu } == true }
            ].compactMap(\.self)
            let (elements, truncated) = try walk(menus.map { menu in (id: menu, reach: .menu, depth: 2) }, page: nil)
            let hierarchy = Hierarchy(
                elements: Array(elements.values),
                roots: menus,
                windows: [],
                documents: open.values.compactMap(\.document),
                regular: true,
                focused: nil,
                truncated: truncated,
                extras: nil,
            )
            level = InterfaceModel(hierarchy, sequence: sequence, under: Dictionary(uniqueKeysWithValues: menus.map { menu in (menu, locators[opens]) }), ref: intern)
        }
        if let held = level.containers.first, !held.controls.isEmpty {
            levels[ref] = held
            locate(level)
            try observe(held, opener: opener)
        }
        return level
    }

    // --- [ACTIVATION]

    package enum Presentation: CaseTagged, Equatable, Sendable {
        case behind
        case forward
        case restored(back: Bool)
    }

    package func forward(clock: some Clock<Duration> = SuspendingClock()) async throws(ApplicationFailure) -> Presentation {
        let subject = "Bringing \(instance.application.name) forward"
        let ahead: Bool = instance.application.isActive
        let activations: AsyncStream<Message> = messages()
        try PermittedFrontList.shared.permit(instance.process.pid).get()
        let front: NSRunningApplication = try WindowServerConnection.focusedProcesses().front.get().flatMap(NSRunningApplication.init(processIdentifier:)) ?? .current
        guard ahead || instance.application.activate(from: front, options: []) else { throw ApplicationFailure(subject: subject, reason: .refused) }
        let seen: Void? = if ahead { () } else { try await next({ (change: InstanceEvent.Change) -> Void? in change[case: \.frontmost] == true ? () : nil }, in: activations, clock: clock) }
        guard seen != nil else { throw ApplicationFailure(subject: subject, reason: .noChangeSeen) }
        return .forward
    }

    package func consent() async {
        let process: pid_t = instance.process.pid
        let read: OSStatus = await NSAppleEventDescriptor(processIdentifier: process).consent(to: AEEventClass(kAECoreSuite), AEEventID(kAEGetData), asking: false)
        guard read == OSStatus(errAEEventWouldRequireUserConsent) else { return }
        emit(.consenting(granted: nil))
        let answer: OSStatus = await NSAppleEventDescriptor(processIdentifier: process).consent(to: AEEventClass(kAECoreSuite), AEEventID(kAEGetData), asking: true)
        emit(.consenting(granted: answer == OSStatus(noErr)))
    }

    // --- [MENUS]

    private func track(_ menu: AXUIElement, openedBy control: Control? = nil) throws(ApplicationFailure) {
        let head: Element = read(menu).element
        guard head.role == .menu, let frame = head.frame, !frame.isEmpty else { return }
        let row: InstanceState.Window? = rows.filter { row in row.onScreen && row.band == .popUpMenu && row.frame.contains(frame) }
            .min { first, second in first.frame.width * first.frame.height < second.frame.width * second.frame.height }
        let listing: Int? = owners[head.id].flatMap { (ref: Int) -> Int? in locators.firstIndex(of: Locator(steps: Array(locators[ref].steps.dropLast()))) }
        let parent: Int? = head.facts[.parent]?.element.flatMap { (id: Int) -> Int? in owners[id] }
        let opener: (control: Control, container: Int)? = [control?.ref, listing, parent].compactMap { (ref: Int?) -> (control: Control, container: Int)? in
            ref.flatMap { (ref: Int) -> (control: Control, container: Int)? in controls[ref] }
        }.first
        let (elements, truncated) = try walk([(id: head.id, reach: .menu, depth: 2)], page: nil)
        let shown: [Element] = elements.values.map { (element: Element) -> Element in
            guard element.id == head.id else { return element }
            var placed: Element = element
            placed.window = row?.number
            return placed
        }
        let hierarchy = Hierarchy(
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
            entry.control.opens.map { ref in locators[ref] } ?? entry.control.locator.appending(Locator.Step(role: NSAccessibility.Role.menu.rawValue, key: .sole))
        }
        let model = InterfaceModel(hierarchy, sequence: sequence, under: address.map { locator in [head.id: locator] } ?? [:], ref: intern)
        guard let container = model.containers.first(where: { container in container.kind == .menu && !container.controls.isEmpty }) else { return }
        let appeared: Bool = open[container.ref] == nil
        locate(model)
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
    ) async throws(ApplicationFailure) -> (value: Value, presentation: Presentation?, restored: ApplicationFailure?) {
        guard let ref else { return (try await body([]), nil, nil) }
        let process: pid_t = instance.process.pid
        let front: NSRunningApplication? = try WindowServerConnection.focusedProcesses().front.get().flatMap(NSRunningApplication.init(processIdentifier:))
        var levels: [(container: Container?, presentation: Presentation?, keeping: Bool)] = []
        let value: Result<Value, ApplicationFailure> = await Result { () async throws(ApplicationFailure) -> Value in
            while let level = try await self.popUp(toward: ref, by: opening, keeping: keeping, past: levels.count, clock: clock) { levels.append(level) }
            return try await body(levels.compactMap(\.container))
        }
        let kept: Bool = value.is(\.success) && levels.contains(where: \.keeping)
        let keptMenu: Bool = kept && levels.last?.container?.kind == .menu
        let opened: Int? = keptMenu ? nil : levels.first { level in level.container?.kind == .menu && level.presentation != nil }?.container?.ref
        let closed: Result<Void, ApplicationFailure> = await withTaskCancellationShield { await Result { () async throws(ApplicationFailure) in try await self.cancel(opened, clock: clock) } }
        let standing: Bool = kept || levels.contains { level in level.container.map { container in container.kind != .menu } == true }
        let restoring: Result<Bool?, ApplicationFailure> = await withTaskCancellationShield {
            await Result { () async throws(ApplicationFailure) -> Bool? in
                let fronted: pid_t? = try WindowServerConnection.focusedProcesses().front.get()
                guard !standing, let front, front.processIdentifier != process, fronted == process else { return nil }
                let activations = await self.messages()
                guard front.activate(from: self.instance.application, options: []) else { return false }
                let receded: Void? = try await self.next({ (change: InstanceEvent.Change) -> Void? in change[case: \.frontmost] == false ? () : nil }, in: activations, clock: clock)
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
        let shown: [Presentation] = levels.compactMap(\.presentation)
        let fronted: pid_t? = try WindowServerConnection.focusedProcesses().front.get()
        let ahead: Bool = standing && !shown.isEmpty && front?.processIdentifier != process && fronted == process
        let stated: Presentation? = ahead ? Presentation.forward : shown.first { (held: Presentation) -> Bool in held == .forward } ?? shown.first
        let presentation: Presentation? = back.map(Presentation.restored(back:)) ?? stated
        return (presented, presentation, unclosed ?? unrestored)
    }

    nonisolated func presenting<Value>(
        _ refs: ArraySlice<Int>,
        clock: some Clock<Duration> = SuspendingClock(),
        _ body: ([Container]) async throws(ApplicationFailure) -> Value,
    ) async throws(ApplicationFailure) -> (value: Value, presentation: Presentation?, restored: ApplicationFailure?) {
        guard let ref = refs.first else { return (try await body([]), nil, nil) }
        let reached = try await presenting(ref, clock: clock) {
            (outer: [Container]) async throws(ApplicationFailure) -> (value: Value, presentation: Presentation?, restored: ApplicationFailure?) in
            try await presenting(refs.dropFirst(), clock: clock) { (inner: [Container]) async throws(ApplicationFailure) -> Value in try await body(outer + inner) }
        }
        return (reached.value.value, reached.presentation ?? reached.value.presentation, reached.value.restored ?? reached.restored)
    }

    private func popUp(
        toward ref: Int,
        by opening: NSAccessibility.Action?,
        keeping: Bool,
        past count: Int,
        clock: some Clock<Duration>,
    ) async throws(ApplicationFailure) -> (
        container: Container?, presentation: Presentation?, keeping: Bool
    )? {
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
        let shown: Element = read(element).element
        let standing: Container? = open.values.first { (held: Container) -> Bool in
            let anchored: Bool = held.kind == .menu ? held.locator.steps.dropLast().elementsEqual(opener.locator.steps) : openedBy[held.ref]?.control.ref == opener.ref
            return anchored && usable(held)
        }
        if let standing { return (standing, nil, kept) }
        let action: NSAccessibility.Action = !terminal && !shown.actions.contains(requested) && shown.actions.contains(.showMenu) ? .showMenu : requested
        let subject: String = "\(action.rawValue) on \(element.name)"
        guard action != .showMenu || shown.actions.contains(.showMenu) else { throw ApplicationFailure(subject: subject, reason: .refused) }
        let process: pid_t = instance.process.pid
        if shown.frame?.isEmpty != false, extra {
            throw ApplicationFailure(subject: "frame of \(element.name)", reason: .absent)
        }
        if native, opener.role == .menuBarItem {
            let owner: NSRunningApplication? = NSWorkspace.shared.menuBarOwningApplication
            guard owner?.processIdentifier == process else { throw ApplicationFailure(subject: subject, reason: .frontElsewhere(owner?.localizedName)) }
        }
        let events = messages(replaying: false)
        let before: Set<CGWindowID> = Set(InstanceState.Window.all([.optionOnScreenOnly, .excludeDesktopElements], of: process)[process, default: []].map(\.number))
        let existing: Set<Int> = Set(open.values.filter { held in held.kind != .menu || !held.locator.steps.dropLast().elementsEqual(opener.locator.steps) }.map(\.ref))
        let collapsed: Bool = shown.flag(.expanded) == false
        let menus: AsyncStream<Void> = notices(of: .menuOpened)
        pressing(opener.ref)
        defer { pressing(nil) }
        let hold = try await PermittedFrontList.shared.holding(
            excluding: { application in application.processIdentifier == process },
            { () async -> Task<Result<AXError, ApplicationFailure>, Never> in
                let pressing = Task(executorPreference: self.queue) {
                    Result { () throws(ApplicationFailure) -> AXError in try InstanceObserver.press(element, action: action) }
                }
                _ = await Task.race(
                    { () async -> Void? in await menus.first { _ in true } },
                    against: { () async -> Void? in
                        _ = await pressing.value
                        return nil
                    },
                )
                return pressing
            },
        )
        let answer = await hold.value.get().value
        if let released = hold.released { send(.failure(released)) }
        let replied: AXError = try answer.get()
        let readback: Opening? = try await Task.withTimeout(messagingTimeout, clock: clock) { () async throws(ApplicationFailure) -> Opening in
            if let read = try await self.opening(of: opener, after: existing, windows: before, collapsed: collapsed) { return read }
            for await message in events where message.is(\.state) {
                if let read = try await self.opening(of: opener, after: existing, windows: before, collapsed: collapsed) { return read }
            }
            throw ApplicationFailure(subject: subject, reason: Task.isCancelled ? .cancelled : .system(.noSuchProcess))
        }
        let presentation: Presentation = instance.application.isActive ? .forward : .behind
        switch readback {
            case .container(let container): return (container, presentation, kept)
            case .expanded: return (nil, presentation, kept)
            case .none where replied == .cannotComplete:
                throw ApplicationFailure(replied, subject: subject, process: process, call: .action)
            case .none: throw ApplicationFailure(subject: subject, reason: .noChangeSeen)
        }
    }

    private enum Opening: Sendable {
        case container(Container)
        case expanded
    }

    private func opening(of opener: Control, after existing: Set<Int>, windows: Set<CGWindowID>, collapsed: Bool) throws(ApplicationFailure) -> Opening? {
        guard let element = located[opener.ref].flatMap({ id in handles[id] }) else { return nil }
        let (answer, shown) = read(element)
        guard answer == .success else { return nil }
        let children = Set(shown.children)
        let linked = Set(shown.facts[.linkedUIElements]?.elements ?? [])
        for id in children {
            guard let child = handles[id] else { continue }
            do throws(ApplicationFailure) {
                try track(child, openedBy: opener)
            } catch  where error.reason == .unanswered {}
        }
        let fresh = open.values.filter { held in !existing.contains(held.ref) }
        let scope: Container? = fresh.first { (held: Container) -> Bool in
            guard let id = located[held.ref] else { return false }
            let addressed: Bool = held.kind == .menu && held.locator.steps.dropLast().elementsEqual(opener.locator.steps)
            return (addressed || children.contains(id) || linked.contains(id)) && usable(held)
        }
        if let scope { return .container(scope) }
        let appeared: [Container] = fresh.filter { (held: Container) -> Bool in
            held.parent == nil && openedBy[held.ref]?.control.ref == opener.ref && held.window.map { number in !windows.contains(number) } == true && usable(held)
        }
        if appeared.count == 1 { return appeared.first.map(Opening.container) }
        let expanded: Bool? = shown.flag(.expanded)
        guard collapsed, expanded == true else { return nil }
        if let root = root(of: opener.locator) { scrolled.insert(root) }
        return .expanded
    }

    private func usable(_ container: Container) -> Bool {
        guard !container.unreadable, !container.closed, !container.controls.isEmpty || !container.text.isEmpty,
            let element = located[container.ref].flatMap({ id in handles[id] })
        else { return false }
        if let number = container.window {
            let row: InstanceState.Window? = InstanceState.Window.all(.optionIncludingWindow, relativeTo: number).values.joined().first { (row: InstanceState.Window) -> Bool in row.number == number }
            guard row?.onScreen == true else { return false }
        }
        let (answer, read) = read(element)
        return answer == .success && read.frame?.isEmpty == false
    }

    private func openers(along steps: [Locator.Step], by opening: NSAccessibility.Action?) -> some Sequence<(control: Control, action: NSAccessibility.Action)> {
        steps.indices.lazy.compactMap { (index: Int) -> (control: Control, action: NSAccessibility.Action)? in
            let control: Control? = self.locators.firstIndex(of: Locator(steps: Array(steps[...index]))).flatMap { ref in self.controls[ref]?.control }
            return switch (control, index < steps.count - 1, opening) {
                case (.some(let control), false, .some(let action)): (control, action)
                case (.some(let control), _, _) where control.opens != nil || pressOpened.contains(control.role): (control, .press)
                case (.some(let control), true, _) where steps[index + 1].role == NSAccessibility.Role.menu.rawValue: (control, .showMenu)
                case (.some, _, _), (.none, _, _): nil
            }
        }
    }

    private func cancel(_ level: Int?, clock: some Clock<Duration>) async throws(ApplicationFailure) {
        guard let level, open[level] != nil, let element = located[level].flatMap({ id in handles[id] }) else { return }
        let events = messages()
        let answer = AXUIElementPerformAction(element, NSAccessibility.Action.cancel.rawValue as CFString)
        guard try await next({ (change: InstanceEvent.Change) -> Void? in change[case: \.closed]?.container == level ? () : nil }, in: events, clock: clock) != nil else {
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
            for await event in events.compactMap({ (message: Message) -> InstanceEvent? in message[case: \.event] }) {
                if event.change.is(\.started) { replayed = event.sequence }
                guard event.sequence > replayed, let matched = await change(event.change) else { continue }
                return matched
            }
            throw ApplicationFailure(subject: subject, reason: Task.isCancelled ? .cancelled : .system(.noSuchProcess))
        }
    }

    // --- [ACTIONS]

    struct Aim: Sendable {
        let window: CGWindowID?
        let control: Int?
        let placed: [Int: CGWindowID]
    }

    func placements() -> [Int: CGWindowID] {
        Dictionary(
            uniqueKeysWithValues: open.values.compactMap { (container: Container) -> (Int, CGWindowID)? in
                container.window.map { (window: CGWindowID) -> (Int, CGWindowID) in (container.ref, window) }
            }
        )
    }

    func evidence(of change: InstanceEvent.Change, aimed aim: Aim) -> ActStep.Delivery.Evidence? {
        let windowed = { (number: CGWindowID?) -> Bool in
            number != nil && (number == aim.window || self.rows.first { (row: InstanceState.Window) -> Bool in row.number == number }?.parent == aim.window)
        }
        let inside = { (container: Int) -> Bool in windowed(self.open[container]?.window ?? aim.placed[container]) }
        let owned = { (control: Int) -> Bool in self.controls[control].map { (held: (control: Control, container: Int)) -> Bool in inside(held.container) } == true }
        let shown = { (container: Int, kind: Container.Kind) -> Bool in
            switch kind {
                case .menu, .dialog, .prompt, .window: self.open[container]?.unreadable == false
                case .popover, .sheet, .drawer: inside(container) || self.openedBy[container]?.control.ref == aim.control
                case .panel, .menuBar, .statusItem, .toolbar, .web: false
            }
        }
        return switch change {
            case .value(let control, _, _): owned(control) ? ActStep.Delivery.Evidence(ref: control, change: .value) : nil
            case .selection(let control, _, _): owned(control) ? ActStep.Delivery.Evidence(ref: control, change: .selection) : nil
            case .title(let control): owned(control) ? ActStep.Delivery.Evidence(ref: control, change: .title) : nil
            case .expanded(let control): owned(control) ? ActStep.Delivery.Evidence(ref: control, change: .expanded) : nil
            case .focused(let control, _): control == aim.control ? ActStep.Delivery.Evidence(ref: control, change: .focused) : nil
            case .opened(let container, let kind, _), .asking(let container, let kind, _, _, _, _, _, _, _, _):
                shown(container, kind) ? ActStep.Delivery.Evidence(ref: container, change: .opened) : nil
            case .closed(let container, let kind, _, _): kind == .menu || windowed(aim.placed[container]) ? ActStep.Delivery.Evidence(ref: container, change: .closed) : nil
            case .window(let notice, let window): window.number == aim.window && [.destroyed, .hidden].contains(notice) ? ActStep.Delivery.Evidence(ref: nil, change: .window) : nil
            case .started, .consenting, .moved, .frontmost, .hidden, .status, .announced, .reported, .sampled, .exited: nil
        }
    }

    func pictured(_ control: Int?, in window: CGWindowID?) -> Int? {
        let held: (control: Control, container: Int)? = control.flatMap { (ref: Int) -> (control: Control, container: Int)? in controls[ref] }
        let reached: Container? = held.flatMap { (held: (control: Control, container: Int)) -> Container? in open[held.container] } ?? control.flatMap { (ref: Int) -> Container? in open[ref] }
        let hollow: Container? = open.values.first { (container: Container) -> Bool in container.unreadable && container.window != nil && container.window == window }
        return switch (held?.control.kind, reached?.kind, reached?.unreadable) {
            case (.region, _, _), (_, .web, _), (_, _, true?): control
            case (_, _, false?): nil
            case (_, _, nil): hollow?.ref
        }
    }

    @discardableResult
    nonisolated static func press(_ element: AXUIElement, action: NSAccessibility.Action) throws(ApplicationFailure) -> AXError {
        let shortened: AXError = AXUIElementSetMessagingTimeout(element, Float(messagingTimeout / 2 / .seconds(1)))
        guard shortened == .success else { throw ApplicationFailure(shortened, subject: "Messaging timeout of \(element.name)", process: element.process) }
        let answer: AXError = AXUIElementPerformAction(element, action.rawValue as CFString)
        let restored: AXError = AXUIElementSetMessagingTimeout(element, 0)
        guard [.success, .cannotComplete].contains(answer) else { throw ApplicationFailure(answer, subject: "\(action.rawValue) on \(element.name)", process: element.process) }
        guard restored == .success else { throw ApplicationFailure(restored, subject: "Restoring the messaging timeout of \(element.name)", process: element.process) }
        return answer
    }

    func pressing(_ ref: Int?) { pressed = ref.flatMap { (ref: Int) -> (control: Control, container: Int)? in controls[ref] } }

    nonisolated func step<Value: Sendable, Failure: Error>(_ body: @escaping @Sendable () async throws(Failure) -> Value) async throws(Failure) -> Value {
        await hold(1)
        let session: AsyncStream<Message> = await messages()
        let outcome: Result<Value, Failure> = await Result { () async throws(Failure) -> Value in
            try await Task.race(
                { () async throws(Failure) -> Value in try await InstanceObserver.$stepping.withValue(true) { await Result(catching: body) }.get() },
                until: {
                    () async -> Result<Value, Failure>? in
                    _ = await session.first { (message: Message) -> Bool in message[case: \.event]?.change.is(\.exited) == true }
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
        if depth == .attended { release() }
        guard !exchange(&stepWindows, with: []).isEmpty else { return }
        reordered = true
        windowUpdates.continuation.yield()
    }

    func invalidate(window number: CGWindowID) {
        scrolled.formUnion(open.values.filter { (container: Container) -> Bool in container.parent == nil && container.window == number }.compactMap { container in located[container.ref] })
    }

    func perform<Value: Sendable>(on ref: Int?, _ body: @Sendable (AXUIElement?) throws(ApplicationFailure) -> Value) async throws(ApplicationFailure) -> Value {
        let element: AXUIElement? = if let ref { try await resolve(ref) } else { nil }
        return try body(element)
    }

    private func resolve(_ ref: Int) async throws(ApplicationFailure) -> AXUIElement {
        guard locators.indices.contains(ref) else { throw stale(ref) }
        let live = { () -> AXUIElement? in self.located[ref].flatMap { id in self.handles[id] } }
        let steps: [Locator.Step] = locators[ref].steps
        let within: InterfaceModel.Scope? = open.values.last { (container: Container) -> Bool in steps.starts(with: container.locator.steps) }
            .map { (container: Container) -> InterfaceModel.Scope in .container(ref: container.ref) }
        let scope: InterfaceModel.Scope? = within ?? (open.isEmpty && bars.isEmpty ? .application : nil)
        if live() == nil, let scope { _ = try await model(scope) }
        for (opener, _) in openers(along: locators[ref].steps, by: nil) where live() == nil && opener.ref != ref && opener.opens != nil && located[opener.ref].flatMap({ id in handles[id] }) != nil {
            _ = try level(of: opener.ref)
        }
        let row: (control: Control, container: Int)? = controls[ref].flatMap { (held: (control: Control, container: Int)) -> (control: Control, container: Int)? in
            held.control.kind == .row ? held : held.control.parent.flatMap { (parent: Int) -> (control: Control, container: Int)? in self.controls[parent] }
        }
        let list: AXUIElement? = row.flatMap { (row: (control: Control, container: Int)) -> Int? in self.lists[row.control.ref] }.flatMap { (list: Int) -> Int? in self.located[list] }
            .flatMap { (id: Int) -> AXUIElement? in self.handles[id] }
        if live() == nil, let row, let index = row.control.index, let list {
            var rows: CFArray?
            let read: AXError = unsafe AXUIElementCopyAttributeValues(list, NSAccessibility.Attribute.rows.rawValue as CFString, index, 1, &rows)
            guard read == .success else { throw list.failure(read, reading: NSAccessibility.Attribute.rows.rawValue) }
            let fetched: AXUIElement? = rows.flatMap { (rows: CFArray) -> Fact? in Fact(rows, interning: intern) }?.elements.first.flatMap { (id: Int) -> AXUIElement? in self.handles[id] }
            let scrolling: NSAccessibility.Action = .scrollToVisibleAction
            let shown: AXError? = fetched.map { (row: AXUIElement) -> AXError in AXUIElementPerformAction(row, scrolling.rawValue as CFString) }
            if let fetched, let shown, shown != .success { throw ApplicationFailure(shown, subject: "\(scrolling.rawValue) on \(fetched.name)", process: fetched.process, call: .action) }
            if shown == .success { _ = try await model(.container(ref: row.container)) }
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
        let (answer, shown): (AXError, Element) = read(element)
        guard answer == .success else { throw element.failure(answer, reading: "frame") }
        guard let frame = shown.frame else { throw ApplicationFailure(subject: "frame of \(element.name)", reason: .absent) }
        return (open[controls[ref]?.container ?? ref]?.window, frame)
    }

    func faults(since began: Date) async -> Result<[LogEntry], ProcessFailure> {
        await Result { () async throws(ProcessFailure) -> [LogEntry] in try await LogEntry.history(of: .process(instance.process.pid), since: began, limit: .max, levels: [.fault]) }
    }

    var answerTime: Duration { min(latency ?? messagingTimeout, messagingTimeout) }

    func prove(after elapsed: Duration) { latency = max(latency ?? .zero, elapsed) }

    func documents() -> [CGWindowID: URL] {
        Dictionary(open.values.compactMap { container in container.window.flatMap { window in container.document.map { document in (window, document) } } }) { first, _ in first }
    }

    func addOpenCommandDocuments(_ documents: [URL]) { openCommandDocuments.append(contentsOf: documents) }

    package var documentFiles: [URL] { openCommandDocuments.union(open.values.compactMap(\.document)).elements.filter(\.isFileURL) }

    private func stale(_ ref: Int) -> ApplicationFailure {
        let steps: [Locator.Step] = locators.indices.contains(ref) ? locators[ref].steps : []
        let reached: Container? = open.values.lazy.filter { container in steps.starts(with: container.locator.steps) }.max { first, second in first.locator.steps.count < second.locator.steps.count }
        let control: Control? = controls[ref]?.control
        let role: String = control.flatMap { control in control.role.description(with: control.subrole) } ?? "reference"
        let subject: String = (control?.label?.text ?? open[ref]?.title).map { label in "\(role) \(String(reflecting: label))" } ?? role
        return ApplicationFailure(subject: subject, reason: .notOpen(nearest: reached?.controls.compactMap(\.label?.text) ?? []))
    }
}

extension InstanceObserver {
    package enum QuitMode: String, Decodable, Sendable {
        case asking
        case saving
        case discarding
        case forcing

        var saveOptions: OSType? {
            switch self {
                case .asking: kAEAsk
                case .saving: kAEYes
                case .discarding: kAENo
                case .forcing: nil
            }
        }
    }

    package nonisolated func quit(
        _ mode: QuitMode,
        within deadline: Duration = NSAppleEventDescriptor.replyDeadline,
        in dictionary: ScriptingDictionary? = nil,
        clock: some Clock<Duration> & Sendable = ContinuousClock(),
    ) async throws(ApplicationFailure) -> InstanceState {
        let subject = "Quit of \(instance.application.name)"
        let saves = { (eventClass: AEEventClass, eventID: AEEventID) -> Bool in
            dictionary?.commands.contains { (command: ScriptingDictionary.Command) -> Bool in
                command.eventClass == eventClass && command.eventID == eventID && command.parameters.contains { parameter in parameter.code == AEKeyword(keyAESaveOptions) }
            } == true
        }
        let (quitting, closing): (OSType?, OSType?) =
            switch (mode, saves(AEEventClass(kCoreEventClass), AEEventID(kAEQuitApplication)), saves(AEEventClass(kAECoreSuite), AEEventID(kAEClose))) {
                case (.forcing, _, _), (.asking, false, _), (_, false, false): (nil, nil)
                case (_, true, _): (mode.saveOptions, nil)
                case (.saving, false, true), (.discarding, false, true): (nil, mode.saveOptions)
            }
        let (readiness, ready) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let refusals = readiness.prefix(1).compactMap { [instance] () async -> ApplicationFailure? in
            let event = { (eventClass: AEEventClass, eventID: AEEventID, parameters: [AEKeyword: NSAppleEventDescriptor]) -> NSAppleEventDescriptor in
                let target = NSAppleEventDescriptor(processIdentifier: instance.process.pid)
                let built = NSAppleEventDescriptor(
                    eventClass: eventClass,
                    eventID: eventID,
                    targetDescriptor: target,
                    returnID: AEReturnID(kAutoGenerateReturnID),
                    transactionID: AETransactionID(kAnyTransactionID),
                )
                for (keyword, value) in parameters { built.setParam(value, forKeyword: keyword) }
                return built
            }
            let signal: Int32
            if mode == .forcing {
                signal = SIGKILL
            } else {
                do throws(AppleEventFailure) {
                    if let closing, let every = Ordinal.every.specifier(DescType(cDocument)) {
                        let closed = event(
                            AEEventClass(kAECoreSuite),
                            AEEventID(kAEClose),
                            [AEKeyword(keyDirectObject): every, AEKeyword(keyAESaveOptions): NSAppleEventDescriptor(enumCode: closing)],
                        )
                        do throws(AppleEventFailure) {
                            try await NSAppleEventDescriptor.send(closed, within: deadline) { _ in }
                        } catch {
                            guard case .replied(let status, _, _) = error.reason, status.code == OSStatus(errAENoSuchObject) else { throw error }
                        }
                    }
                    let quit = event(
                        AEEventClass(kCoreEventClass),
                        AEEventID(kAEQuitApplication),
                        quitting.map { saving in [AEKeyword(keyAESaveOptions): NSAppleEventDescriptor(enumCode: saving)] } ?? [:],
                    )
                    try await NSAppleEventDescriptor.send(quit, within: deadline) { _ in }
                    return nil
                } catch  where instance.process.hasExited {
                    return nil
                } catch  where error.reason == .undelivered(AppleEventFailure.Status(OSStatus(procNotFound))) {
                    signal = SIGTERM
                } catch {
                    return ApplicationFailure(subject: subject, reason: .event(error))
                }
            }
            do throws(Errno) {
                try instance.process.signal(signal)
                return nil
            } catch Errno.noSuchProcess {
                return nil
            } catch {
                return ApplicationFailure(subject: subject, reason: .system(error))
            }
        }
        let outcome: Result<InstanceState, ApplicationFailure> = await Result { () async throws(ApplicationFailure) -> InstanceState in
            var sent: Bool = false
            var asked: Bool = false
            for await element in merge(
                await messages().map { message -> Result<Message, ApplicationFailure>? in .success(message) },
                refusals.map { refusal -> Result<Message, ApplicationFailure>? in .failure(refusal) },
                AsyncTimerSequence(interval: deadline, clock: clock).prefix(1).map { _ in Result<Message, ApplicationFailure>?.none },
            ) {
                guard let message = try element?.get() else { break }
                asked = asked || message[case: \.event]?.change.is(\.asking) == true
                guard let state = message[case: \.state] else { continue }
                switch (state, mode == .forcing, sent) {
                    case (.exited, _, _): return await states().reduce(state) { _, next in next }
                    case (.running(let running), false, _) where asked || !running.asking.isEmpty || running.status.is(\.unresponsive) && running.status.isIdle: return state
                    case (.running(let running), false, false) where running.status.is(\.unresponsive) && !running.status.isIdle && running.status != .unresponsive(thread: .runnable): continue
                    case (_, _, false):
                        sent = true
                        ready.yield()
                        await mark(quitSent: true)
                    case (_, _, true): continue
                }
            }
            return await current
        }
        await mark(quitSent: false)
        return try outcome.get()
    }

    private func mark(quitSent sent: Bool) {
        quitSent = sent
        update()
    }
}
