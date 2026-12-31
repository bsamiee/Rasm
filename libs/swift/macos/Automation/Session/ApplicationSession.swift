internal import AccessibilityControl
internal import Algorithms
internal import AppKit
@unsafe @preconcurrency internal import ApplicationServices.HIServices
public import Applications
internal import CasePaths
internal import CasePathsCore
internal import Concurrency
internal import CoreFoundation
internal import CoreGraphics
internal import Desktop
internal import Dispatch
internal import Encoding
public import Foundation
internal import IdentifiedCollections
internal import MemberwiseInit
internal import OrderedCollections
internal import Processes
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

@MemberwiseInit(.public, optionalsDefaultNil: true) public struct SessionPolicy: Sendable {
    public enum AccessibilityScope: Sendable {
        case attachedApplications
        case allApplications
    }

    @MemberwiseInit(.public) public struct Limits: Sendable {
        public var handles = 16_384
        public var walk = 4000
        public var lineage = 256
        public var projectedAttributes = 64
        public var textRangeLength = 65_536
        public var menuDepth = 2
    }

    @MemberwiseInit(.public) public struct Timing: Sendable {
        public var geometryDebounce: Duration = .milliseconds(50)
        public var messaging: Duration = .seconds(1)
        public var recording: Duration = .seconds(2)
        public var foregroundHold: Duration = .seconds(30)
        public var observationRest = 4.0
        public var webContentDelay: Duration = .milliseconds(2500)
        public var crashReportBackoff: [Duration] = InstanceState.defaultReportBackoff
    }

    public var accessibility: AccessibilityScope = .attachedApplications
    public var limits: Limits = Limits()
    public var timing: Timing = Timing()
    public var windowFrameMatchTolerance: CGFloat = 2
    public var foregroundRecovery: (executable: FilePath, arguments: [String])?
    public var recognition: Recognition.Policy = .standard
    public var stateDirectory: URL?
    public var dictionaries: ScriptingDictionaries = .shared
}

public actor ApplicationSession {
    enum ObservationMode: String, Decodable, Sendable {
        case passive
        case active

        var invalidatingNotifications: Set<NSAccessibility.Notification> {
            switch self {
            case .passive: passiveSessionNotifications
            case .active:
                passiveSessionNotifications.union([
                    .uiElementDestroyed, .layoutChanged, .layoutComplete, .loadComplete, .rowCountChanged, .rowExpanded, .rowCollapsed, .selectedChildrenChanged, .focusedTabChanged,
                    .remoteApplicationElementsAdded, .remoteApplicationElementsRemoved
                ])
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

    struct SessionSnapshot: Encodable, Sendable {
        let instance: ProcessInstance
        let identifier: String?
        let language: String
        let observation: InterfaceSnapshot
        let user: Account

        func continues(as later: Self) -> Bool {
            let (prior, next) = (observation, later.observation)
            return instance == later.instance && language == later.language && prior.container == next.container && prior.opened == next.opened && prior.kind == next.kind
                && prior.build == next.build && prior.truncated == next.truncated && (!next.truncated || Set(prior.controls.keys) == Set(next.controls.keys))
        }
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

    struct Subscriptions: Sendable {
        let process: ProcessInstance
        let observer: AXObserverSession
        let ended = Deferred<Void, Never>()
        private(set) var replies: OrderedDictionary<NSAccessibility.Notification, Result<AXError, AccessibilityError>> = [:]

        init(
            _ worker: ProcessRequests, of process: ProcessInstance, on element: AXUIElement? = nil, startingAt start: ContinuousClock.Instant, ending: @escaping @Sendable () -> Void = {},
            receiving: @escaping @Sendable (ElementNotification<AXElementHandle>) -> Void
        ) async throws(AccessibilityError) {
            self.process = process
            observer = try await worker.observe(
                on: element, startingAt: start,
                ending: { [ended] failure in
                    ended.resolve()
                    switch failure {
                    case .some: ending()
                    case nil: ()
                    }
                }, handler: receiving)
        }

        static func retire(_ sessions: [Self]) async -> [AutomationError] {
            sessions.forEach { $0.observer.invalidate() }
            return await withTaskCancellationShield {
                await sessions.concurrentMap { session in
                    await session.observer.retirement().compactMap { _, answer in session.unconfirmed(answer).map { AutomationError($0) } }
                }.flatMap(\.self)
            }
        }

        func receives(_ name: NSAccessibility.Notification) -> Bool { !ended.isResolved && observer.receives(name) }

        mutating func update(
            _ names: [NSAccessibility.Notification], retryUnsupported: Bool, startingAt start: ContinuousClock.Instant? = nil
        ) async -> [AccessibilityError] {
            let wanted = Set(names)
            let missing = names.filter { name in !receives(name) && (retryUnsupported || !isUnsupported(name)) }
            let retiring: [NSAccessibility.Notification] = replies.keys.filter { name in !wanted.contains(name) }
            let answers = await observer.changeNotifications(adding: missing, removing: retiring, startingAt: start)
            let changes: [(name: NSAccessibility.Notification, answer: Result<AXError, AccessibilityError>)] = OrderedSet(retiring).union(missing).compactMap { name in
                answers[name].map { answer in (name: name, answer: answer) }
            }
            changes.forEach { name, answer in replies[name] = wanted.contains(name) || unconfirmed(answer) != nil ? answer : nil }
            let refused: [AccessibilityError] = changes.compactMap { name, answer -> AccessibilityError? in wanted.contains(name) ? rejected(answer) : unconfirmed(answer) }
            switch refused.first(where: { failure in failure == .accessibility(AccessibilityStatus(.invalidUIElementObserver)) }) {
            case .some: observer.invalidate()
            case nil: ()
            }
            return refused
        }

        func failure(of name: NSAccessibility.Notification) -> AccessibilityError? { replies[name].map { answer in rejected(answer) } ?? .missing }

        func isUnsupported(_ name: NSAccessibility.Notification) -> Bool { replies[name] == .success(.notificationUnsupported) }

        private func rejected(_ answer: Result<AXError, AccessibilityError>) -> AccessibilityError? {
            switch answer {
            case .success(let status) where status.isRegistrationAccepted || status == .notificationUnsupported: nil
            case .success(let status): AccessibilityError(status, process: process, call: .action)
            case .failure(let failure): failure
            }
        }

        private func unconfirmed(_ answer: Result<AXError, AccessibilityError>) -> AccessibilityError? {
            switch answer {
            case .success(let status) where status.confirmsNotificationRemoval: nil
            case .success(let status): AccessibilityError(status, process: process, call: .action)
            case .failure(let failure): failure.cause == .noSuchProcess ? nil : failure
            }
        }
    }

    struct Disclosure: Sendable {
        let asked: ContinuousClock.Instant
        let isProtected: Result<Bool, AccessibilityError>

        var isClear: Bool { isProtected == .success(false) }

        func superseded(by later: Self) -> Bool { asked < later.asked || (asked == later.asked && (isClear || !later.isClear)) }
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
        var disclosures: [ElementID: Disclosure] = [:]
        private(set) var exits: [Message] = []
        var recordings: [UUID: @Sendable (InstanceEvent) -> Void] = [:]

        mutating func publish(_ event: InstanceEvent, to live: Broadcast<Message>) {
            recordings.values.forEach { $0(event) }
            let message = Message.event(event)
            switch event.change {
            case .exited: exits.append(message)
            default: break
            }
            live.yield(message)
        }

        func messages(on live: Broadcast<Message>, closedWith state: InstanceState?, replay: @autoclosure () -> [Message]) -> AsyncStream<Message> {
            live.stream(initial: state.map { [.state($0)] + exits } ?? replay())
        }

        mutating func admit(_ samples: some Sequence<ElementSnapshot<ElementID>>, asked: ContinuousClock.Instant) -> [ElementID: ElementSnapshot<ElementID>] {
            let strongest = samples.keyed(by: \.id) { _, held, next in held.withholding >= next.withholding ? held : next }
            let fresh = strongest.filter { id, sample in disclosures[id].map { $0.superseded(by: Disclosure(asked: asked, isProtected: sample.isProtected)) } ?? true }
            disclosures.merge(fresh.mapValues { sample in Disclosure(asked: asked, isProtected: sample.isProtected) }) { _, later in later }
            return fresh
        }

        mutating func windowChanged(_ change: WindowServerEvent.Change, isContained: Bool) -> [Channels.Wake] {
            let wakes: [Channels.Wake] =
                switch change {
                case .created where !isContained, .shown where !isContained: [.interruption, .appearance, .update, .windows]
                case .created, .shown, .destroyed, .hidden: [.interruption, .update, .windows]
                default: [.windows]
                }
            (windowsChanged, reordered) = (windowsChanged || wakes.contains(.update), reordered || change == .reordered)
            return wakes
        }

        mutating func forget(_ ids: some Sequence<ElementID>) { ids.forEach { id in (walked[id], disclosures[id]) = (nil, nil) } }

        func accessibilityStalled(after timeout: Duration) -> Bool { accessibility?.silence.map { range in range.since.duration(to: range.checked) >= timeout } == true }

        mutating func recordAccessibilityReply(_ answered: Bool, asked: ContinuousClock.Instant, checked: ContinuousClock.Instant) -> Bool {
            let accepted = accessibility.map { latest in asked > latest.asked || (asked == latest.asked && (answered || latest.silence != nil)) } ?? true
            accessibility = accepted ? (asked, answered ? nil : (accessibility?.silence?.since ?? asked, checked)) : accessibility
            return accepted
        }
    }

    struct ArrangementState {
        var histories: [CGWindowID: WindowHistory] = [:]
        var cycles: [CGWindowID: CycleProgress<String, WindowPlacement, Never>] = [:]
        var stash: IdentifiedArrayOf<StashedWindow<CGWindowID>> = []
        var elements: [CGWindowID: SessionElement] = [:]

        mutating func remove(_ number: CGWindowID) {
            (histories[number], cycles[number], elements[number]) = (nil, nil, nil)
            stash.remove(id: number)
        }

        mutating func adopt(_ element: SessionElement, at number: CGWindowID) {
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
    nonisolated let referenceScope = UUID()
    nonisolated let policy: SessionPolicy
    nonisolated let foregroundGrant: ForegroundGrant
    public nonisolated let build: String?
    public internal(set) var language: Locale.Language
    nonisolated let applicationRoot: Element
    nonisolated let channels = Channels()
    let serial: ProcessSerial?

    private let queue: DispatchSerialQueue
    var observer: Result<Subscriptions, AutomationError>?
    var retired: [Subscriptions] = []
    var windowNotifications: ServerConnection.Notifications?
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
    var receiptSupport: Result<Bool, AccessibilityError>?
    var steps = 0
    var reconciling = 0
    var open: OrderedDictionary<Int, Container> = [:]
    var secured: [Int: InstanceEvent.Answer] = [:]
    var sent: [Int: (kind: Container.Kind, opened: Date, snapshot: InterfaceSnapshot?)] = [:]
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
        _ instance: RunningApplication, installation: Installation?, connection: ServerConnection, tables: URL, policy: SessionPolicy, foregroundGrant: ForegroundGrant
    ) throws(AccessibilityError) {
        (self.instance, self.connection, self.policy, self.foregroundGrant) = (instance, connection, policy, foregroundGrant)
        let bundle: Bundle? = instance.bundleURL.flatMap(Bundle.init(url:))
        let preferred: [String]? = bundle?.bundleIdentifier.flatMap { identifier in CFPreferencesCopyAppValue("AppleLanguages" as CFString, identifier as CFString) as? [String] }
        let localization: String? = bundle.flatMap { bundle in Bundle.preferredLocalizations(from: bundle.localizations, forPreferences: preferred).first ?? bundle.developmentLocalization }
        language = localization.map { localization in Locale.Language(identifier: Locale.canonicalLanguageIdentifier(from: localization)) } ?? Locale.current.language
        build = installation?.build
        applicationRoot = try connection.accessibility.application(instance.process)
        assisting = try ApplicationAssistance(connection.accessibility.worker(for: instance.process))
        let (active, launched) = (instance.isActive, instance.isFinishedLaunching)
        activation = (active, instance.isHidden)
        readyForInteraction = launched
        state = .running(InstanceState.Activity(status: .init(ready: launched), active: active, windows: [], usage: nil, statusItems: nil))
        serial = ProcessSerial.of(instance.process.pid)
        queue = DispatchSerialQueue(label: "\(String(reflecting: Self.self)) \(instance.process)")
        elementReferences = ElementReferenceStore(table: tables.appending(component: instance.process.rawValue), limit: policy.limits.handles, client: connection.accessibility)
    }

    public nonisolated var unownedExecutor: UnownedSerialExecutor { unsafe queue.asUnownedSerialExecutor() }

    nonisolated var accessibility: AccessibilityClient { connection.accessibility }

    nonisolated var applicationElement: AXUIElement { applicationRoot.element }

    // --- [EVENTS]

    func register(_ id: UUID, receiving sink: @escaping @Sendable (InstanceEvent) -> Void) throws(AutomationError) {
        try requireOpen()
        reconciliation.recordings[id] = sink
    }

    func unregister(_ id: UUID) { reconciliation.recordings[id] = nil }

    func messages() -> AsyncStream<Message> { reconciliation.messages(on: channels.live, closedWith: closed ? state : nil, replay: replay) }

    private var replay: [Message] {
        let replayed: [Message?] = [
            .state(state), .event(stamped(.started(identifier: instance.bundleIdentifier, name: instance.localizedName, url: instance.bundleURL))), observer?.failure.map(Message.failure)
        ]
        let prompting: [Message] = open.values.filter(\.prompting).map { container in
            .event(stamped(InstanceEvent.Change(opened: container, active: instance.isActive, secure: secured[container.ref])))
        }
        return replayed.compactMap(\.self) + prompting
    }

    public func states() -> some AsyncSequence<InstanceState, Never> & Sendable { channels.live.stream(initial: [.state(state)]).compactMap(\.state) }

    func send(_ message: Message) { channels.live.yield(message) }

    func emit(_ change: InstanceEvent.Change?) {
        switch change {
        case let change?:
            sequence += 1
            reconciliation.publish(stamped(change), to: channels.live)
        case nil: ()
        }
    }

    private func stamped(_ change: InstanceEvent.Change) -> InstanceEvent { InstanceEvent(instance: instance.process, sequence: sequence, at: .now, change: change) }
}
