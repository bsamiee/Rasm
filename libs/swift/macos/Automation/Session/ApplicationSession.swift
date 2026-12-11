package import Errors
internal import AppKit
package import Applications
@unsafe @preconcurrency internal import ApplicationServices.HIServices
internal import CasePaths
internal import CasePathsCore
internal import Concurrency
internal import Diagnostics
internal import Dispatch
internal import Encoding
package import Foundation
internal import OrderedCollections
package import Processes
internal import Synchronization
internal import WindowLayout
internal import WindowServer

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

// --- [MODELS] --------------------------------------------------------------------------

package struct SessionPolicy: Sendable {
    package var handleLimit: Int = 16_384
    package var walkBudget: Int = 4000
    package var lineageLimit: Int = 256
    package var geometryDebounce: Duration = .milliseconds(50)
    package var messagingTimeout: Duration = .seconds(1)

    package init() {}
}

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
        case failure(DomainError<AutomationReason>)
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

    struct ReconciliationState {
        var deferredNotifications: [AXUIElement: Set<NSAccessibility.Notification>] = [:]
        var reordered = false
        var lowered: Set<CGWindowID> = []
        var stepWindows: Set<CGWindowID> = []
        var windowsChanged = false
        var rows: [InstanceState.Window] = []
        var notifiedWindows: OrderedDictionary<CGWindowID, AXUIElement> = [:]
        var scrolled: Set<Int> = []
        var unanswered: ContinuousClock.Instant?
    }

    struct ArrangementState {
        var windowLedger = WindowLedger<CGWindowID>()
        var cycleStore = CycleProgressStore<CGWindowID, String, Int>()
        var stashLedger = StashLedger<CGWindowID>()
        var arrangementWindows: [CGWindowID: AXUIElement] = [:]
    }

    // --- [CONSTANTS]

    @TaskLocal static var stepping = false

    // --- [PROPERTIES]

    package nonisolated let instance: RunningApplication
    let connection: ServerConnection
    nonisolated let policy: SessionPolicy
    nonisolated let foregroundGrant: ForegroundGrant
    let build: String?
    package var language: Locale.Language
    let applicationElement: AXUIElement
    let serial: ProcessSerial?

    private let queue: DispatchSerialQueue
    var observer: Result<AXObserverSession, DomainError<AutomationReason>>?
    let updates: (stream: AsyncStream<Void>, continuation: AsyncStream<Void>.Continuation) = AsyncStream.makeStream(bufferingPolicy: .bufferingNewest(1))
    let pendingNotifications: Mutex<[AXUIElement: Set<NSAccessibility.Notification>]> = Mutex([:])
    let announced = Mutex<[(text: String, priority: InstanceEvent.Change.Priority?)]>([])
    let notificationStreams = Mutex<[NSAccessibility.Notification: Broadcast<Void>]?>([:])
    let subscribers = Broadcast<Message>()
    let processing = Broadcast<Processed>()
    let processingCount = Mutex<Int>(0)
    let windowUpdates: (stream: AsyncStream<Void>, continuation: AsyncStream<Void>.Continuation) = AsyncStream.makeStream(bufferingPolicy: .bufferingNewest(1))
    var closed = false
    var revealing = false
    var quitSent = false
    var reconciliation = ReconciliationState()
    var arrangement = ArrangementState()
    var handleStore: HandleStore
    var mode: ObservationMode = .passive
    var assistance: Assistance = .undecided
    var observations: [NotificationCenter.ObservationToken] = []
    var answered: Set<NSAccessibility.Notification> = []
    var supported: Set<NSAccessibility.Notification>?
    var steps: (running: Int, waiting: [CheckedContinuation<Void, Never>]) = (0, [])
    var open: OrderedDictionary<Int, Container> = [:]
    var secured: [Int: InstanceEvent.Answer] = [:]
    var sent: [Int: InterfaceSnapshot] = [:]
    var openedBy: [Int: (control: Control, container: Int)] = [:]
    var bars: [Container] = []
    var focused: Int?
    var activation: (active: Bool, hidden: Bool)
    var sampling: (began: ContinuousClock.Instant, task: Task<Void, Never>)?
    var sequence = 0
    var state: InstanceState
    var living: Task<Void, Never>?
    var openCommandDocuments: OrderedSet<URL> = []

    package nonisolated var unownedExecutor: UnownedSerialExecutor {
        unsafe queue.asUnownedSerialExecutor()
    }

    package var current: InstanceState { state }

    // --- [INITIALIZATION]

    init(_ instance: RunningApplication, connection: ServerConnection, tables: URL, policy: SessionPolicy, foregroundGrant: ForegroundGrant) {
        self.foregroundGrant = foregroundGrant
        self.instance = instance
        self.connection = connection
        self.policy = policy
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
        handleStore = HandleStore(instance.process, tables: tables)
    }

    // --- [STREAMS]

    func messages(replaying: Bool = true) -> AsyncStream<Message> {
        let live = subscribers.stream()
        guard replaying else { return live }
        let replay: [Message] =
            [
                .state(state),
                .event(
                    InstanceEvent(
                        instance: instance.process,
                        sequence: sequence,
                        at: .now,
                        change: .started(identifier: instance.bundleIdentifier, name: instance.localizedName, url: instance.bundlePathURL),
                    )
                ),
            ]
            + (observer.flatMap { result in result[case: \.failure] }.map { failure in [Message.failure(failure)] } ?? [])
            + open.values.filter(\.prompting).map { container in
                let activation: ActivationState? = secured[container.ref].map { _ in instance.isActive ? .foreground : .background }
                let prompting = InstanceEvent.Change(opened: container, secure: secured[container.ref], activation: activation)
                return .event(InstanceEvent(instance: instance.process, sequence: sequence, at: .now, change: prompting))
            }
        let (stream, continuation) = AsyncStream<Message>.makeStream()
        replay.forEach { message in _ = continuation.yield(message) }
        let forwarder = Task {
            defer { continuation.finish() }
            for await message in live {
                if case .terminated = continuation.yield(message) { break }
            }
        }
        continuation.onTermination = { _ in forwarder.cancel() }
        return stream
    }

    func states() -> some AsyncSequence<InstanceState, Never> & Sendable {
        messages().compactMap { message in message[case: \.state] }
    }

    nonisolated func notices(of name: NSAccessibility.Notification) -> AsyncStream<Void> {
        let broadcast = notificationStreams.withLock { held -> Broadcast<Void>? in
            guard held != nil else { return nil }
            let channel = held?[name] ?? Broadcast<Void>()
            held?[name] = channel
            return channel
        }
        return broadcast?.stream() ?? AsyncStream { continuation in continuation.finish() }
    }

    func send(_ message: Message) {
        subscribers.yield(message)
    }

    func emit(_ change: InstanceEvent.Change) {
        sequence += 1
        send(.event(InstanceEvent(instance: instance.process, sequence: sequence, at: .now, change: change)))
    }

    func emit(_ read: Result<InstanceEvent.Change, DomainError<DiagnosticReason>>) {
        switch read {
            case .success(let change): emit(change)
            case .failure(let failure): send(.failure(DomainError<AutomationReason>(subject: "Diagnostics of \(instance.displayName)", reason: .foundation(failure as NSError))))
        }
    }
}
