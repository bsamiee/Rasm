internal import AccessibilityControl
internal import Algorithms
public import AppKit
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

private let webNotifications: [NSAccessibility.Notification] = [
    .activeElementChanged, .currentStateChanged, .elementBusyChanged, .expandedChanged, .invalidStatusChanged, .liveRegionChanged, .liveRegionCreated
]
let sessionNotifications: [NSAccessibility.Notification] =
    [
        .focusedWindowChanged, .mainWindowChanged, .windowCreated, .windowMoved, .windowResized, .windowMiniaturized, .windowDeminiaturized, .focusedUIElementChanged, .valueChanged,
        .selectedChildrenChanged, .selectedTextChanged, .rowCountChanged, .selectedRowsChanged, .rowExpanded, .rowCollapsed, .drawerCreated, .sheetCreated, .menuOpened, .menuClosed, .titleChanged,
        .layoutChanged, .layoutComplete, .loadComplete, .announcementRequested, .uiElementDestroyed, .focusedTabChanged, .remoteApplicationElementsAdded, .remoteApplicationElementsRemoved,
        .eventProcessed, .menuItemSelected
    ] + DragNotice.notifications.keys + webNotifications

let movingNotifications: Set<NSAccessibility.Notification> = [.windowMoved, .windowResized, .moved, .resized]
let passiveSessionNotifications: Set<NSAccessibility.Notification> = [.windowCreated, .drawerCreated, .sheetCreated]
let windowNamingNotifications: Set<NSAccessibility.Notification> = [.windowCreated, .focusedWindowChanged, .mainWindowChanged, .titleChanged]
let windowSelectionNotifications: Set<NSAccessibility.Notification> = [.mainWindowChanged, .focusedWindowChanged, .focusedTabChanged]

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
        public var conditionPolling: Duration? = nil
        public var recording: Duration = .seconds(2)
        public var foregroundHold: Duration = .seconds(30)
        public var observationRest = 4.0
        public var webContentDelay: Duration = .milliseconds(2500)
        public var crashReportBackoff: [Duration] = InstanceState.defaultReportBackoff
    }

    public var accessibility: AccessibilityScope = .attachedApplications
    public var limits: Limits = Limits()
    public var timing: Timing = Timing()
    public var pasteboard: Pasteboard.Policy = Pasteboard.Policy()
    public var windowFrameMatchTolerance: CGFloat = 2
    public var filePanelButtonIdentifiers: [NSAccessibility.Attribute: String] = [.defaultButton: "OKButton", .cancelButton: "CancelButton"]
    public var foregroundRecovery: (executable: FilePath, arguments: [String])?
    public var recognition: Recognition.Policy = .standard
    public var stateDirectory: URL?
    public var dictionaries: ScriptingDictionaries = .shared
}

public actor ApplicationSession {
    enum ObservationMode: String, Decodable, Sendable {
        case passive
        case active

        private static let activeInvalidations = passiveSessionNotifications.union(webNotifications).union([
            .uiElementDestroyed, .layoutChanged, .layoutComplete, .loadComplete, .rowCountChanged, .rowExpanded, .rowCollapsed, .selectedChildrenChanged, .focusedTabChanged,
            .remoteApplicationElementsAdded, .remoteApplicationElementsRemoved
        ])

        var invalidatingNotifications: Set<NSAccessibility.Notification> {
            switch self {
            case .passive: passiveSessionNotifications
            case .active: Self.activeInvalidations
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
            return instance == later.instance && language == later.language && prior.container == next.container && prior.opened == next.opened && prior.kind == next.kind && prior.build == next.build
                && prior.truncated == next.truncated && (!next.truncated || Set(prior.controls.keys) == Set(next.controls.keys))
        }
    }

    struct Account: Encodable, Sendable {
        let username: String
        let fullName: String
        let homedir: String

        static var current: Self { Self(username: NSUserName(), fullName: NSFullUserName(), homedir: NSHomeDirectory()) }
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
        private var replies: OrderedDictionary<NSAccessibility.Notification, Result<AXError, AccessibilityError>> = [:]

        init(
            _ client: AccessibilityClient, of process: ProcessInstance, on element: AXUIElement? = nil, startingAt start: ContinuousClock.Instant, ending: @escaping @Sendable () -> Void = {},
            receiving: @escaping @Sendable (ElementNotification<AXElementHandle>) -> Void
        ) async throws(AccessibilityError) {
            self.process = process
            observer = try await client.worker(for: process).observe(on: element, startingAt: start, ending: { failure in (failure == nil ? nil : ending)?() }, handler: receiving)
        }

        mutating func update(_ names: [NSAccessibility.Notification], retryUnsupported: Bool, startingAt start: ContinuousClock.Instant? = nil) async -> [AccessibilityError] {
            let wanted = Set(names)
            replies = retryUnsupported ? replies.filter { $0.value != .success(.notificationUnsupported) } : replies
            let missing = names.filter { name in !isUnsupported(name) && !observer.receives(name) }
            let retiring: [NSAccessibility.Notification] = replies.keys.filter { name in !wanted.contains(name) && !isUnsupported(name) }
            let answers = missing.isEmpty && retiring.isEmpty ? [:] : await observer.changeNotifications(adding: missing, removing: retiring, startingAt: start)
            let refused = chain(retiring, missing).compactMap { name -> AccessibilityError? in
                let adding = wanted.contains(name)
                let reply = answers[name]
                let failure = reply.flatMap { refusal($0, adding: adding) }
                replies[name] = adding || failure != nil ? reply : nil
                return failure
            }
            _ = refused.contains(.accessibility(AccessibilityStatus(.invalidUIElementObserver))) && observer.invalidate()
            return refused
        }

        func failure(of name: NSAccessibility.Notification) -> AccessibilityError { replies[name].flatMap { refusal($0, adding: true) } ?? .missing }

        func isUnsupported(_ name: NSAccessibility.Notification) -> Bool { replies[name] == .success(.notificationUnsupported) }

        static func retire(_ sessions: [Self]) async -> [AutomationError] {
            sessions.forEach { $0.observer.invalidate() }
            return await sessions.concurrentMap { await $0.retirement() }.flatMap(\.self)
        }

        func retirement() async -> [AutomationError] { await observer.retirement().compactMap { _, answer in refusal(answer, adding: false).map { AutomationError($0) } } }

        private func refusal(_ answer: Result<AXError, AccessibilityError>, adding: Bool) -> AccessibilityError? {
            switch answer {
            case .success(let status):
                let accepted = adding ? status.isRegistrationAccepted || status == .notificationUnsupported : status.confirmsNotificationRemoval
                return accepted ? nil : AccessibilityError(status, process: process, call: .action)
            case .failure(let failure): return !adding && failure.cause == .noSuchProcess ? nil : failure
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
        var deferredNotifications: OrderedDictionary<AXUIElement, NotificationSummary> = [:]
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

        mutating func admit(_ samples: some Sequence<ElementSnapshot<ElementID>>, asked: ContinuousClock.Instant, requiringAll: Bool = false) -> [ElementID: ElementSnapshot<ElementID>] {
            let strongest = samples.keyed(by: \.id) { _, held, next in held.withholding >= next.withholding ? held : next }
            let fresh = strongest.filter { id, sample in disclosures[id]?.superseded(by: Disclosure(asked: asked, isProtected: sample.isProtected)) != false }
            let admitted = requiringAll && fresh.count != strongest.count ? [:] : fresh
            disclosures.merge(admitted.mapValues { sample in Disclosure(asked: asked, isProtected: sample.isProtected) }) { _, later in later }
            return admitted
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
    nonisolated let applicationRoot: Element
    nonisolated let channels = Channels()
    let serial: ProcessSerial?
    private let queue: DispatchSerialQueue

    public internal(set) var language: Locale.Language
    public internal(set) var state: InstanceState
    struct Observation {
        var subscriptions: Result<Subscriptions, AutomationError>?
        var windows: ServerConnection.Notifications?
        var mode: ObservationMode = .passive
        var registrationReady = false
        var receiptSupport: Result<Bool, AccessibilityError>?
    }

    struct Publication {
        var secured: [Int: InstanceEvent.Answer] = [:]
        var sent: [Int: (kind: Container.Kind, opened: Date, snapshot: InterfaceSnapshot?)] = [:]
        var openCommandDocuments: OrderedSet<URL> = []
    }

    var observation = Observation()
    var publication = Publication()
    var closed = false
    var readyForInteraction: Bool
    var quitSent = false
    var reconciliation = ReconciliationState()
    var arrangement = ArrangementState()
    var elementReferences: ElementReferenceStore
    var switches = Dictionary(uniqueKeysWithValues: AccessibilitySwitch.Kind.allCases.map { ($0, AccessibilitySwitch()) })
    var webContentCompletes: ContinuousClock.Instant?
    var steps = 0
    var reconciling = 0
    var open: OrderedDictionary<Int, Container> = [:]
    var openedBy: [Int: (control: Control, container: Int)] = [:]
    var bars: OrderedDictionary<Int, Container> = [:]
    var focused: ElementID?
    var activation: (active: Bool, hidden: Bool)
    var sampling: (began: ContinuousClock.Instant, task: Task<Void, Never>)?
    var sequence = 0

    init(_ instance: RunningApplication, installation: Installation?, connection: ServerConnection, tables: URL, policy: SessionPolicy, foregroundGrant: ForegroundGrant) throws(AccessibilityError) {
        (self.instance, self.connection, self.policy, self.foregroundGrant) = (instance, connection, policy, foregroundGrant)
        let available = instance.bundleURL.flatMap { url in CFBundleCopyLocalizationsForURL(url as CFURL) as? [String] }
        let preferred = instance.bundleIdentifier.flatMap { identifier in CFPreferencesCopyAppValue("AppleLanguages" as CFString, identifier as CFString) as? [String] }
        let localization = available.flatMap { Bundle.preferredLocalizations(from: $0, forPreferences: preferred).first }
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
    var isPrompting: Bool { state.running?.prompting == true || open.values.contains(where: \.prompting) }

    private var replay: [Message] {
        let started = stamped(.started(identifier: instance.bundleIdentifier, name: instance.localizedName, url: instance.bundleURL))
        let replayed: [Message?] = [.state(state), .event(started), closed ? nil : observation.subscriptions?.failure.map(Message.failure)]
        let prompting: [Message] = open.values.filter(\.prompting).map { container in
            .event(stamped(InstanceEvent.Change(opened: container, active: instance.isActive, secure: publication.secured[container.ref])))
        }
        return replayed.compactMap(\.self) + prompting
    }

    // --- [RECORDING]

    func register(_ id: UUID, receiving sink: @escaping @Sendable (InstanceEvent) -> Void) throws(AutomationError) {
        try requireOpen()
        reconciliation.recordings[id] = sink
    }

    func unregister(_ id: UUID) { reconciliation.recordings[id] = nil }

    // --- [MESSAGING]

    public func states() -> some AsyncSequence<InstanceState, Never> & Sendable { channels.live.stream(initial: [.state(state)]).compactMap(\.state) }
    func messages() -> AsyncStream<Message> { reconciliation.messages(on: channels.live, closedWith: closed ? state : nil, replay: replay) }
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
