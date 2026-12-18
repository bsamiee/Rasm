internal import AppKit
@unsafe @preconcurrency internal import ApplicationServices.HIServices
internal import Applications
internal import CasePaths
internal import CasePathsCore
internal import Concurrency
internal import ConcurrencyExtras
internal import CoreGraphics
internal import Desktop
internal import Dispatch
internal import Encoding
internal import Files
public import Foundation
internal import Hosting
internal import Logging
internal import OrderedCollections
internal import Processes
internal import Synchronization
internal import System
internal import Tagged
internal import WindowServer

// --- [CONSTANTS] -----------------------------------------------------------------------

let sessionNotifications: [NSAccessibility.Notification] = [
    .focusedWindowChanged, .mainWindowChanged, .windowCreated, .windowMoved, .windowResized, .windowMiniaturized, .windowDeminiaturized, .focusedUIElementChanged, .valueChanged,
    .selectedChildrenChanged, .selectedTextChanged, .rowCountChanged, .selectedRowsChanged, .rowExpanded, .rowCollapsed, .drawerCreated, .sheetCreated, .menuOpened, .menuClosed, .titleChanged,
    .layoutChanged, .layoutComplete, .loadComplete, .announcementRequested, .uiElementDestroyed, .focusedTabChanged, .remoteApplicationElementsAdded, .remoteApplicationElementsRemoved, .eventProcessed
]

let passiveSessionNotifications: Set<NSAccessibility.Notification> = [.windowCreated, .drawerCreated, .sheetCreated]

let windowNamingNotifications: Set<NSAccessibility.Notification> = [.windowCreated, .focusedWindowChanged, .mainWindowChanged, .titleChanged]

let invalidatingNotifications: Set<NSAccessibility.Notification> = [
    .windowCreated, .drawerCreated, .sheetCreated, .uiElementDestroyed, .layoutChanged, .layoutComplete, .loadComplete, .rowCountChanged, .rowExpanded, .rowCollapsed, .selectedChildrenChanged,
    .focusedTabChanged, .remoteApplicationElementsAdded, .remoteApplicationElementsRemoved
]

let windowSelectionNotifications: Set<NSAccessibility.Notification> = [.mainWindowChanged, .focusedWindowChanged, .focusedTabChanged]
let menuVisibilityNotifications: Set<NSAccessibility.Notification> = [.menuOpened, .menuClosed]
let movingNotifications: Set<NSAccessibility.Notification> = [.windowMoved, .windowResized, .moved, .resized]

// --- [MODELS] --------------------------------------------------------------------------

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
    public var menuWalkDepth = 2
    public var windowFrameMatchTolerance: CGFloat = 2
    public var geometryDebounce: Duration = .milliseconds(50)
    public var messagingTimeout: Duration = .seconds(1)
    public var recordingTimeout: Duration = .seconds(2)
    public var crashReportBackoff: [Duration] = InstanceState.defaultReportBackoff
    public var recognition = Recognition.Policy.standard
    public var stateDirectory: URL?
    public var grantDirectory: URL?
    var cachedDefinition: @Sendable (Installation) -> URL? = { _ in nil }

    public init() {}
}

// --- [SERVICES] ------------------------------------------------------------------------

public actor ApplicationSession {
    // --- [TYPES]

    enum ObservationMode: String, Decodable, Sendable {
        case passive
        case active
    }

    enum Assistance {
        case undecided
        case manual
        case unmanaged
    }

    @CasePathable @dynamicMemberLookup enum Message: Sendable {
        case state(InstanceState)
        case event(InstanceEvent)
        case observation(SessionSnapshot)
        case failure(AutomationError)
    }

    struct EventReceipt: Sendable {
        let userData: Int64
        let stateID: Int64

        static func decode(_ fields: [NSAccessibility.NotificationUserInfoKey: Any], from process: pid_t) -> Self? {
            switch (fields[.eventSourceProcessID] as? pid_t, fields[.eventSourceUserData] as? Int64, fields[.eventSourceStateID] as? Int64) {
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
    }

    @TaggedEncodable public enum ActivationState: Equatable, Sendable {
        case foreground
        case background
        case restored(back: Bool)
    }

    struct ActionTarget: Sendable {
        let window: CGWindowID?
        let control: Int?
        let container: Int?
        let placed: [Int: CGWindowID?]
    }

    struct ReconciliationState {
        var deferredNotifications: [AXUIElement: (names: Set<NSAccessibility.Notification>, since: ContinuousClock.Instant)] = [:]
        var reordered = false
        var lowered: Set<CGWindowID> = []
        var stepWindows: Set<CGWindowID> = []
        var windowsChanged = false
        var rows: [InstanceState.Window] = []
        var notifiedWindows: OrderedDictionary<CGWindowID, AXUIElement> = [:]
        var scrolled: Set<AccessibilityElement.ID> = []
        var accessibility: (asked: ContinuousClock.Instant, silence: (since: ContinuousClock.Instant, checked: ContinuousClock.Instant)?)?
        var walked: [AccessibilityElement.ID: ContinuousClock.Instant] = [:]
        var listedWindows: Set<AccessibilityElement.ID> = []

        func accessibilityStalled(after timeout: Duration) -> Bool { accessibility?.silence.map { range in range.since.duration(to: range.checked) >= timeout } == true }

        mutating func recordAccessibilityReply(_ answered: Bool, asked: ContinuousClock.Instant, checked: ContinuousClock.Instant) {
            switch accessibility?.asked {
            case let latest? where asked < latest: ()
            case .some, nil: accessibility = (asked, answered ? nil : (accessibility?.silence?.since ?? asked, checked))
            }
        }
    }

    struct ArrangementState {
        var windowLedger = WindowLedger<CGWindowID>()
        var cycleStore = CycleProgressStore<CGWindowID, String, Int, Never>()
        var stashLedger = StashLedger<CGWindowID>()
        var arrangementWindows: [CGWindowID: AXUIElement] = [:]

        func removing(_ numbers: some Sequence<CGWindowID>) -> Self {
            numbers.reduce(self) { state, number in
                Self(
                    windowLedger: state.windowLedger.removing(number), cycleStore: state.cycleStore.removing(number), stashLedger: state.stashLedger.unstashing(number).ledger,
                    arrangementWindows: state.arrangementWindows.filter { held, _ in held != number })
            }
        }

        func holding(_ element: AXUIElement, at number: CGWindowID) -> Self { arrangementWindows[number].map { held in held != element } == true ? removing([number]) : self }

        func adopting(_ element: AXUIElement, at number: CGWindowID) -> Self {
            let held = holding(element, at: number)
            return Self(
                windowLedger: held.windowLedger, cycleStore: held.cycleStore, stashLedger: held.stashLedger,
                arrangementWindows: held.arrangementWindows.merging([number: element]) { _, element in element })
        }

        func recording(_ frame: CGRect, from initial: CGRect, of element: AXUIElement, at number: CGWindowID, in display: DisplayFrame) -> Self {
            let adopted = adopting(element, at: number)
            return Self(
                windowLedger: adopted.windowLedger.recording(frame, previousFrame: initial, for: number, in: display), cycleStore: adopted.cycleStore, stashLedger: adopted.stashLedger,
                arrangementWindows: adopted.arrangementWindows)
        }
    }

    // --- [CONSTANTS]

    @TaskLocal static var stepping = false

    // --- [PROPERTIES]

    nonisolated let instance: RunningApplication
    let connection: ServerConnection
    let axWorkers: ProcessAXWorkerPool
    let actionTurns = TurnQueue<Int>()
    let reconcileTurns = TurnQueue<Int>()
    let referenceScope = UUID()
    nonisolated let policy: SessionPolicy
    nonisolated let foregroundGrant: ForegroundGrant
    nonisolated let dictionaries: ScriptingDictionaries
    public nonisolated let build: String?
    public nonisolated var identity: ApplicationIdentity { ApplicationIdentity(instance.process) }
    public internal(set) var language: Locale.Language
    let applicationElement: AXUIElement
    let serial: ProcessSerial?

    private let queue: DispatchSerialQueue
    var observer: Result<AXObserverSession, AutomationError>?
    let updates = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
    let windowUpdates = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
    let pendingNotifications = Mutex<[NoticeElement: (names: Set<NSAccessibility.Notification>, since: ContinuousClock.Instant)]>([:])
    let announced = Mutex<[(text: String, priority: InstanceEvent.Change.Priority?)]>([])
    let notified = Dictionary(uniqueKeysWithValues: sessionNotifications.map { name in (name, Broadcast<Void>()) })
    let live = Broadcast<Message>()
    let eventReceipts = Broadcast<EventReceipt>()
    let absorbing = Broadcast<Bool>()
    let windowAppeared = Broadcast<Void>()
    let stepped = Broadcast<Void>()
    let stopping = Broadcast<Void>()
    var closed = false
    var revealing = false
    var quitSent = false
    var reconciliation = ReconciliationState()
    var arrangement = ArrangementState()
    var handleStore: HandleStore
    var mode: ObservationMode = .passive
    var assistance: Assistance = .undecided
    var observations: [NSKeyValueObservation] = []
    var answered: Set<NSAccessibility.Notification> = []
    var rejected: [NSAccessibility.Notification: AXError] = [:]
    var registrationReady = false
    var supportsEventReceipts: Bool?
    var steps = 0
    var reconciling = 0
    var open: OrderedDictionary<Int, Container> = [:]
    var secured: [Int: InstanceEvent.Answer] = [:]
    var sent: [Int: InterfaceSnapshot] = [:]
    var openedBy: [Int: (control: Control, container: Int)] = [:]
    var bars: OrderedDictionary<Int, Container> = [:]
    var focused: AccessibilityElement.ID?
    var activation: (active: Bool, hidden: Bool)
    var sampling: (began: ContinuousClock.Instant, task: Task<Void, Never>)?
    var sequence = 0
    public internal(set) var state: InstanceState
    var openCommandDocuments: OrderedSet<URL> = []

    public nonisolated var unownedExecutor: UnownedSerialExecutor { unsafe queue.asUnownedSerialExecutor() }

    // --- [INITIALIZATION]

    init(_ instance: RunningApplication, connection: ServerConnection, tables: URL, policy: SessionPolicy, foregroundGrant: ForegroundGrant, dictionaries: ScriptingDictionaries) {
        (self.instance, self.connection, self.policy, self.foregroundGrant, self.dictionaries) = (instance, connection, policy, foregroundGrant, dictionaries)
        let bundle: Bundle? = instance.bundleURL.flatMap(Bundle.init(url:))
        let preferred: [String]? = bundle?.bundleIdentifier.flatMap { identifier in CFPreferencesCopyAppValue("AppleLanguages" as CFString, identifier as CFString) as? [String] }
        let localization: String? = bundle.flatMap { bundle in Bundle.preferredLocalizations(from: bundle.localizations, forPreferences: preferred).first ?? bundle.developmentLocalization }
        language = localization.map { localization in Locale.Language(identifier: Locale.canonicalLanguageIdentifier(from: localization)) } ?? Locale.current.language
        build = bundle?.object(forInfoDictionaryKey: kCFBundleVersionKey as String) as? String
        applicationElement = AXUIElementCreateApplication(instance.process.pid)
        axWorkers = ProcessAXWorkerPool(connectionID: connection.sharedConnectionID, policy: AXWorkerPolicy(messagingTimeout: policy.messagingTimeout))
        activation = (instance.isActive, instance.isHidden)
        state = .running(InstanceState.Activity(status: .launching, active: instance.isActive, windows: [], usage: nil, statusItems: nil))
        serial = ProcessSerial.of(instance.process.pid)
        queue = DispatchSerialQueue(label: "\(String(reflecting: Self.self)) \(instance.process)")
        handleStore = HandleStore(instance.process, tables: tables)
    }

    // --- [STREAMS]

    func messages() -> AsyncStream<Message> {
        let replayed: [Message?] = [
            .state(state), .event(stamped(.started(identifier: instance.bundleIdentifier, name: instance.localizedName, url: instance.bundleURL))), observer?[case: \.failure].map(Message.failure)
        ]
        let prompting: [Message] = open.values.filter(\.prompting).map { container in
            .event(stamped(InstanceEvent.Change(opened: container, active: instance.isActive, secure: secured[container.ref])))
        }
        return live.stream(initial: replayed.compactMap(\.self) + prompting)
    }

    public func states() -> some AsyncSequence<InstanceState, Never> & Sendable { messages().compactMap(\.state) }

    nonisolated func notices(of name: NSAccessibility.Notification) -> AsyncStream<Void> { notified[name]?.stream() ?? .finished }

    func send(_ message: Message) { live.yield(message) }

    func emit(_ change: InstanceEvent.Change) {
        sequence += 1
        send(.event(stamped(change)))
    }

    func emit(_ read: Result<InstanceEvent.Change, HostingError>) {
        switch read {
        case .success(let change): emit(change)
        case .failure(let failure): send(.failure(AutomationError(.foundation(failure as NSError))))
        }
    }

    private func stamped(_ change: InstanceEvent.Change) -> InstanceEvent { InstanceEvent(instance: instance.process, sequence: sequence, at: .now, change: change) }
}

extension ApplicationSession {
    struct HandleStore: ~Copyable {
        // --- [PROPERTIES]

        let tableFile: (url: URL, handle: Result<FileDescriptor, AutomationError>)
        private(set) var locators: OrderedSet<Locator>
        private(set) var table: [AXUIElement: AccessibilityElement.ID] = [:]
        private(set) var handles: [AccessibilityElement.ID: AXUIElement] = [:]
        private var next = 0
        private var nextSlot = 0
        private var liveSlots: [AccessibilityElement.ID: Int] = [:]
        private var liveReferences: OrderedDictionary<Int, (handle: AccessibilityElement.ID, owner: ProcessInstance, receiver: ProcessInstance)> = [:]
        var located: [Int: AccessibilityElement.ID] = [:]
        var drawn: [Int: (window: CGWindowID, frame: CGRect)] = [:]
        var owners: [AccessibilityElement.ID: Int] = [:]
        var controls: [Int: (control: Control, container: Int)] = [:]
        var optionOwners: [Int: (control: Int, container: Int)] = [:]
        var lists: [Int: Int] = [:]

        // --- [LIFECYCLE]

        init(_ process: ProcessInstance, tables: URL) {
            let url: URL = tables.appending(component: process.rawValue)
            let opened = Result { () throws(AutomationError) -> (OrderedSet<Locator>, FileDescriptor) in
                let decoder = JSONDecoder()
                let lines: [Data] = try AutomationError.foundation { try url.ifPresent { try Data(contentsOf: url) } }?.split(separator: UInt8(ascii: "\n")) ?? []
                let seed = OrderedSet(
                    try lines.map { line throws(AutomationError) -> Locator in
                        Locator(
                            steps: try AutomationError.catching(as: AutomationError.Reason.coding) { () throws(CodingError) in try JSONLines.decode([Locator.Step].self, from: line, using: decoder) })
                    })
                try AutomationError.foundation { try FileManager.default.createDirectory(at: tables, withIntermediateDirectories: true) }
                return (
                    seed,
                    try AutomationError.system {
                        try FileDescriptor.open(FilePath(url.path(percentEncoded: false)), .writeOnly, options: [.append, .create, .closeOnExec], permissions: .ownerReadWrite)
                    }
                )
            }
            (locators, tableFile) =
                switch opened {
                case .success((let seed, let descriptor)): (seed, (url, .success(descriptor)))
                case .failure(let error): ([], (url, .failure(error)))
                }
        }

        deinit {
            switch tableFile.handle {
            case .success(let descriptor):
                switch Result(catching: descriptor.closeTyped) {
                case .success: ()
                case .failure(let error): Logger(label: String(reflecting: ApplicationSession.self)).error("Failed to close locator table descriptor", error: error)
                }
            case .failure: ()
            }
        }

        // --- [INTERNING]

        mutating func intern(_ element: AXUIElement) -> AccessibilityElement.ID {
            let id = table[element] ?? AccessibilityElement.ID(rawValue: next)
            (table[element], handles[id], next) = (id, element, max(next, id.rawValue + 1))
            return id
        }

        mutating func intern(_ locator: Locator) -> (ref: Int, refused: AutomationError?) {
            let (inserted, ref) = locators.append(locator)
            return (
                ref,
                inserted
                    ? Result { () throws(AutomationError) -> Int in
                        let handle = try tableFile.handle.get()
                        let line = try AutomationError.catching(as: AutomationError.Reason.coding) { () throws(CodingError) in try JSONLines.encode(locator.steps) }
                        return try AutomationError.system { try handle.writeAll(line) }
                    }[case: \.failure] : nil
            )
        }

        mutating func forget(_ element: AXUIElement) {
            switch table.removeValue(forKey: element) {
            case let id?:
                (handles[id], owners[id]) = (nil, nil)
                switch liveSlots.removeValue(forKey: id) {
                case let slot?: _ = liveReferences.removeValue(forKey: slot)
                case nil: ()
                }
            case nil: ()
            }
        }

        // --- [LOOKUP]

        var liveHandleIDs: some Collection<AccessibilityElement.ID> { liveSlots.keys }

        mutating func bind(_ target: ScopedQueryElement, limiting limit: Int) -> Int {
            let handle = intern(target.element)
            let slot =
                switch liveSlots[handle].flatMap({ slot in liveReferences.removeValue(forKey: slot).map { (slot, $0) } }) {
                case (let slot, let previous)? where previous.owner == target.owner && previous.receiver == target.receiver: slot
                case .some, nil: nextSlot
                }
            nextSlot = max(nextSlot, slot + 1)
            liveSlots[handle] = slot
            liveReferences[slot] = (handle, target.owner, target.receiver)
            let excess = max(0, liveReferences.count - limit)
            let retired = liveReferences.values.prefix(excess).map(\.handle)
            retired.forEach { handle in liveSlots[handle] = nil }
            liveReferences.removeFirst(excess)
            return slot
        }

        func target(in slot: Int, ownedBy scope: ProcessInstance) -> ScopedQueryElement? {
            liveReferences[slot].flatMap { held in
                switch handles[held.handle].flatMap({ element in ScopedQueryElement(element, in: scope) }) {
                case let target? where target.owner == held.owner && target.receiver == held.receiver: target
                case .some, nil: nil
                }
            }
        }

        func element(_ ref: Int) -> AXUIElement? { located[ref].flatMap { id in handles[id] } }

        func locator(_ ref: Int) -> Locator? { locators.indices.contains(ref) ? locators[ref] : nil }
    }
}
