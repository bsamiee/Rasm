internal import AccessibilityControl
internal import AppKit
@unsafe @preconcurrency internal import ApplicationServices.HIServices
public import Applications
internal import CasePaths
internal import CasePathsCore
internal import Concurrency
internal import ConcurrencyExtras
internal import CoreGraphics
internal import Desktop
internal import Dispatch
internal import Encoding
public import Foundation
internal import IdentifiedCollections
internal import OrderedCollections
internal import Processes
internal import Synchronization
public import System
internal import WindowServer

// --- [VALUES] --------------------------------------------------------------------------

let sessionNotifications: [NSAccessibility.Notification] =
    [
        .focusedWindowChanged, .mainWindowChanged, .windowCreated, .windowMoved, .windowResized, .windowMiniaturized, .windowDeminiaturized, .focusedUIElementChanged, .valueChanged,
        .selectedChildrenChanged, .selectedTextChanged, .rowCountChanged, .selectedRowsChanged, .rowExpanded, .rowCollapsed, .drawerCreated, .sheetCreated, .menuOpened, .menuClosed, .titleChanged,
        .layoutChanged, .layoutComplete, .loadComplete, .announcementRequested, .uiElementDestroyed, .focusedTabChanged, .remoteApplicationElementsAdded, .remoteApplicationElementsRemoved,
        .eventProcessed
    ] + DragNotice.notifications.keys

let passiveSessionNotifications: Set<NSAccessibility.Notification> = [.windowCreated, .drawerCreated, .sheetCreated]

let windowNamingNotifications: Set<NSAccessibility.Notification> = [.windowCreated, .focusedWindowChanged, .mainWindowChanged, .titleChanged]

let windowSelectionNotifications: Set<NSAccessibility.Notification> = [.mainWindowChanged, .focusedWindowChanged, .focusedTabChanged]
let menuVisibilityNotifications: Set<NSAccessibility.Notification> = [.menuOpened, .menuClosed]
let movingNotifications: Set<NSAccessibility.Notification> = [.windowMoved, .windowResized, .moved, .resized]

// --- [TYPES] ---------------------------------------------------------------------------

public struct SessionPolicy: Sendable {
    public enum AccessibilityScope: Sendable {
        case attachedApplications
        case allApplications
    }

    public var accessibility: AccessibilityScope = .attachedApplications
    public var handleLimit = 16_384
    public var walkBudget = 4000
    public var lineageLimit = 256
    public var maxProjectedAttributes = 64
    public var maximumTextRangeLength = 65_536
    public var menuWalkDepth = 2
    public var windowFrameMatchTolerance: CGFloat = 2
    public var geometryDebounce: Duration = .milliseconds(50)
    public var messagingTimeout: Duration = .seconds(1)
    public var recordingTimeout: Duration = .seconds(2)
    public var foregroundHoldLimit: Duration = .seconds(30)
    public var foregroundRecovery: (executable: FilePath, arguments: [String])?
    public var observationRest = 4.0
    public var webContentDelay: Duration = .milliseconds(2500)
    public var crashReportBackoff: [Duration] = InstanceState.defaultReportBackoff
    public var recognition = Recognition.Policy.standard
    public var stateDirectory: URL?
    public var dictionaries = ScriptingDictionaries.shared

    public init() {}
}

public actor ApplicationSession {
    enum ObservationMode: String, Decodable, Sendable {
        case passive
        case active

        var invalidatingNotifications: Set<NSAccessibility.Notification> {
            switch self {
            case .passive: passiveSessionNotifications
            case .active:
                [
                    .windowCreated, .drawerCreated, .sheetCreated, .uiElementDestroyed, .layoutChanged, .layoutComplete, .loadComplete, .rowCountChanged, .rowExpanded, .rowCollapsed,
                    .selectedChildrenChanged, .focusedTabChanged, .remoteApplicationElementsAdded, .remoteApplicationElementsRemoved
                ]
            }
        }
    }

    @CasePathable @dynamicMemberLookup enum Signal: Sendable {
        case retitled(control: Int)
        case value(control: Int)
        case expanded(control: Int)
        case moved(container: Int, kind: Container.Kind)
        case surfaced(window: CGWindowID)
        case vanished(window: CGWindowID)
        case frontmost(active: Bool)
    }

    @CasePathable @dynamicMemberLookup enum Message: Sendable {
        case state(InstanceState)
        case event(InstanceEvent)
        case signal(Signal)
        case observation(SessionSnapshot)
        case failure(AutomationError)
    }

    struct EventReceipt: Sendable {
        let userData: Int64
        let stateID: Int64

        static func decode(_ fields: [NSAccessibility.NotificationUserInfoKey: AttributeValue<AXElementHandle>], from process: pid_t) -> Self? {
            switch (
                fields[.eventSourceProcessID]?.integer.flatMap(pid_t.init(exactly:)), fields[.eventSourceUserData]?.integer.flatMap(Int64.init(exactly:)),
                fields[.eventSourceStateID]?.integer.flatMap(Int64.init(exactly:))
            ) {
            case (.some(process), let userData?, let stateID?): Self(userData: userData, stateID: stateID)
            case (.some, _, _), (nil, _, _): nil
            }
        }
    }

    struct SessionSnapshot: Encodable, Sendable {
        let instance: ProcessInstance
        let identifier: String?
        let language: String
        let observation: InterfaceSnapshot
        let user = Account.current
    }

    struct Account: Encodable, Sendable {
        static var current: Self { Self(username: NSUserName(), fullName: NSFullUserName(), homedir: NSHomeDirectory()) }

        let username: String
        let fullName: String
        let homedir: String
    }

    @TaggedEncodable public enum ActivationState: Equatable, Sendable {
        case foreground
        case background
        case restored(back: Bool)
    }

    struct ActionTarget: Sendable {
        let window: CGWindowID?
        let control: ElementReference?
        let container: Int?
        let placed: (windows: OrderedDictionary<Int, CGWindowID?>, elements: [Int: ElementID])
    }

    struct NotificationSummary: Sendable {
        let names: Set<NSAccessibility.Notification>
        let since: ContinuousClock.Instant

        func includes(anyOf asked: Set<NSAccessibility.Notification>) -> Bool { !names.isDisjoint(with: asked) }

        func followed(by later: Self) -> Self {
            Self(names: (later.includes(anyOf: menuVisibilityNotifications) ? names.subtracting(menuVisibilityNotifications) : names).union(later.names), since: later.since)
        }
    }

    struct Subscriptions: Sendable {
        let observer: AXObserverSession
        let ended = Deferred<Void, Never>()
        private var replies: [NSAccessibility.Notification: AXError] = [:]

        init(
            _ worker: ProcessRequests, on element: AXUIElement? = nil, ending: @escaping @Sendable () -> Void = {}, receiving: @escaping @Sendable (ElementNotification<AXElementHandle>) -> Void
        ) async throws(AccessibilityError) {
            observer = try await worker.observe(
                on: element,
                ending: { [ended] failure in
                    ended.resolve()
                    switch failure {
                    case .some: ending()
                    case nil: ()
                    }
                }, handler: receiving)
        }

        func receives(_ name: NSAccessibility.Notification) -> Bool { !ended.isResolved && replies[name]?.isRegistrationAccepted == true }

        mutating func update(_ names: [NSAccessibility.Notification], retryUnsupported: Bool) async -> [AXError] {
            let wanted = Set(names)
            let missing = names.filter { !receives($0) && (retryUnsupported || replies[$0] != .notificationUnsupported) }
            let retiring = replies.keys.filter { !wanted.contains($0) && (receives($0) || replies[$0] == .cannotComplete) }
            let answers = await observer.changeNotifications(adding: missing, removing: retiring)
            let changes: [NSAccessibility.Notification: AXError] = answers.compactMapKeyedValues { name, answer in
                switch answer {
                case _ where wanted.contains(name): answer
                case _ where answer.confirmsNotificationRemoval: nil
                default: .cannotComplete
                }
            }
            replies = replies.filter { wanted.contains($0.key) }.merging(changes) { _, current in current }
            let rejected = missing.compactMap { answers[$0] }.filter { !$0.isRegistrationAccepted && $0 != .notificationUnsupported }
            let unremoved = retiring.compactMap { answers[$0] }.filter { !$0.confirmsNotificationRemoval }
            let failures = OrderedSet((rejected + unremoved).filter { $0 != .cannotComplete })
            switch failures.contains(.invalidUIElementObserver) {
            case true: observer.invalidate()
            case false: ()
            }
            return Array(failures)
        }
    }

    struct NotificationBuffer: Sendable {
        var marks: [AXElementHandle: NotificationSummary] = [:]
        var announcements: [InstanceEvent.Change] = []
    }

    struct ReconciliationState {
        var deferredNotifications: [AXUIElement: NotificationSummary] = [:]
        var reordered = false
        var lowered: Set<CGWindowID> = []
        var stepWindows: Set<CGWindowID> = []
        var windowsChanged = false
        var rows: [InstanceState.Window] = []
        var notifiedWindows: OrderedDictionary<CGWindowID, AXUIElement> = [:]
        var invalidated: Set<ElementID> = []
        var accessibility: (asked: ContinuousClock.Instant, silence: (since: ContinuousClock.Instant, checked: ContinuousClock.Instant)?)?
        var walked: [ElementID: ContinuousClock.Instant] = [:]
        var applicationRead: ContinuousClock.Instant?
        var interfaceReads = 0
        var listedWindows: Set<ElementID> = []

        func accessibilityStalled(after timeout: Duration) -> Bool { accessibility?.silence.map { range in range.since.duration(to: range.checked) >= timeout } == true }

        mutating func recordAccessibilityReply(_ answered: Bool, asked: ContinuousClock.Instant, checked: ContinuousClock.Instant) {
            switch accessibility?.asked {
            case let latest? where asked < latest: ()
            case .some, nil: accessibility = (asked, answered ? nil : (accessibility?.silence?.since ?? asked, checked))
            }
        }
    }

    struct ArrangementState {
        var histories: [CGWindowID: WindowHistory] = [:]
        var cycles: [CGWindowID: CycleProgress<String, Int, Never>] = [:]
        var stash: IdentifiedArrayOf<StashedWindow<CGWindowID>> = []
        var elements: [CGWindowID: AXUIElement] = [:]

        mutating func remove(_ number: CGWindowID) {
            (histories[number], cycles[number], elements[number]) = (nil, nil, nil)
            stash.remove(id: number)
        }

        mutating func adopt(_ element: AXUIElement, at number: CGWindowID) {
            switch elements[number] {
            case let held? where held != element: remove(number)
            case .some, nil: ()
            }
            elements[number] = element
        }
    }

    @TaskLocal static var stepping = false

    public nonisolated let instance: RunningApplication
    nonisolated let connection: ServerConnection
    let acting = AsyncLock()
    let assisting: ApplicationAssistance
    let registering = AsyncLock()
    let updating = AsyncLock()
    let referenceScope = UUID()
    nonisolated let policy: SessionPolicy
    nonisolated let foregroundGrant: ForegroundGrant
    nonisolated let dictionaries: ScriptingDictionaries
    public nonisolated let build: String?
    public internal(set) var language: Locale.Language
    nonisolated let applicationRoot: Element
    let serial: ProcessSerial?

    private let queue: DispatchSerialQueue
    var observer: Result<Subscriptions, AutomationError>?
    var windowNotifications: ServerConnection.Notifications?
    let updates = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
    let windowUpdates = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
    let pendingNotifications = Mutex<NotificationBuffer?>(NotificationBuffer())
    let notified = Dictionary(uniqueKeysWithValues: sessionNotifications.map { name in (name, Broadcast<Void>()) })
    let live = Broadcast<Message>()
    let eventReceipts = Broadcast<EventReceipt>()
    let dragNotices = Broadcast<DragNotice>()
    let absorbing = Broadcast<Bool>()
    let windowAppeared = Broadcast<Void>()
    let demanded = Broadcast<Void>()
    let stepped = Broadcast<Void>()
    let stopping = Broadcast<Void>()
    var closed = false
    var readyForInteraction: Bool
    var quitSent = false
    var reconciliation = ReconciliationState()
    var arrangement = ArrangementState()
    var elementReferences: ElementReferenceStore
    var mode: ObservationMode = .passive
    var switches = Dictionary(uniqueKeysWithValues: AccessibilitySwitch.Kind.allCases.map { ($0, AccessibilitySwitch()) })
    var webContentCompletes: ContinuousClock.Instant?
    var registrationReady = false
    var supportsEventReceipts: Bool?
    var steps = 0
    var reconciling = 0
    var open: OrderedDictionary<Int, Container> = [:]
    var secured: [Int: InstanceEvent.Answer] = [:]
    var sent: [Int: InterfaceSnapshot] = [:]
    var openedBy: [Int: (control: Control, container: Int)] = [:]
    var bars: OrderedDictionary<Int, Container> = [:]
    var focused: ElementID?
    var activation: (active: Bool, hidden: Bool)
    var sampling: (began: ContinuousClock.Instant, task: Task<Void, Never>)?
    var sequence = 0
    public internal(set) var state: InstanceState
    var isPrompting: Bool { state.running?.prompting == true || open.values.contains(where: \.prompting) }
    var openCommandDocuments: OrderedSet<URL> = []

    init(
        _ instance: RunningApplication, connection: ServerConnection, tables: URL, policy: SessionPolicy, foregroundGrant: ForegroundGrant, dictionaries: ScriptingDictionaries
    ) throws(AccessibilityError) {
        (self.instance, self.connection, self.policy, self.foregroundGrant, self.dictionaries) = (instance, connection, policy, foregroundGrant, dictionaries)
        let bundle: Bundle? = instance.bundleURL.flatMap(Bundle.init(url:))
        let preferred: [String]? = bundle?.bundleIdentifier.flatMap { identifier in CFPreferencesCopyAppValue("AppleLanguages" as CFString, identifier as CFString) as? [String] }
        let localization: String? = bundle.flatMap { bundle in Bundle.preferredLocalizations(from: bundle.localizations, forPreferences: preferred).first ?? bundle.developmentLocalization }
        language = localization.map { localization in Locale.Language(identifier: Locale.canonicalLanguageIdentifier(from: localization)) } ?? Locale.current.language
        build = bundle?.object(forInfoDictionaryKey: kCFBundleVersionKey as String) as? String
        applicationRoot = try connection.accessibility.application(instance.process)
        assisting = try ApplicationAssistance(connection.accessibility.worker(for: instance.process))
        let (active, launched) = (instance.isActive, instance.isFinishedLaunching)
        activation = (active, instance.isHidden)
        readyForInteraction = launched
        state = .running(InstanceState.Activity(status: .init(ready: launched), active: active, windows: [], usage: nil, statusItems: nil))
        serial = ProcessSerial.of(instance.process.pid)
        queue = DispatchSerialQueue(label: "\(String(reflecting: Self.self)) \(instance.process)")
        elementReferences = ElementReferenceStore(table: tables.appending(component: instance.process.rawValue), limit: policy.handleLimit, client: connection.accessibility)
    }

    public nonisolated var unownedExecutor: UnownedSerialExecutor { unsafe queue.asUnownedSerialExecutor() }

    nonisolated var accessibility: AccessibilityClient { connection.accessibility }

    nonisolated var applicationElement: AXUIElement { applicationRoot.element }

    // --- [EVENTS]

    func messages() -> AsyncStream<Message> {
        let initial: [Message] =
            switch closed {
            case true: [.state(state)]
            case false: replay
            }
        return live.stream(initial: initial)
    }

    private var replay: [Message] {
        let replayed: [Message?] = [
            .state(state), .event(stamped(.started(identifier: instance.bundleIdentifier, name: instance.localizedName, url: instance.bundleURL))), observer?[case: \.failure].map(Message.failure)
        ]
        let prompting: [Message] = open.values.filter(\.prompting).map { container in
            .event(stamped(InstanceEvent.Change(opened: container, active: instance.isActive, secure: secured[container.ref])))
        }
        return replayed.compactMap(\.self) + prompting
    }

    public func states() -> some AsyncSequence<InstanceState, Never> & Sendable { live.stream(initial: [.state(state)]).compactMap(\.state) }

    nonisolated func notices(of name: NSAccessibility.Notification) -> AsyncStream<Void> { notified[name]?.stream() ?? .finished }

    func send(_ message: Message) { live.yield(message) }

    func emit(_ change: InstanceEvent.Change) {
        sequence += 1
        send(.event(stamped(change)))
    }

    func emit(_ read: Result<InstanceEvent.Change, ProcessError>) {
        switch read {
        case .success(let change): emit(change)
        case .failure(let failure): send(.failure(.process(failure)))
        }
    }

    private func stamped(_ change: InstanceEvent.Change) -> InstanceEvent { InstanceEvent(instance: instance.process, sequence: sequence, at: .now, change: change) }
}
