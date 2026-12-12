internal import Algorithms
internal import AppKit
internal import Applications
internal import AsyncAlgorithms
internal import Concurrency
public import CoreGraphics
internal import Darwin
internal import Encoding
internal import Desktop
internal import Keyboard
internal import OrderedCollections
internal import Processes
internal import Synchronization
internal import System
internal import WindowServer

// --- [MODELS] --------------------------------------------------------------------------

@TaggedEncodable public enum InputRoute: Hashable, Sendable {
    // --- [TYPES]

    public enum Kind: String, CaseIterable, Codable, Sendable {
        case source
        case accessibility
        case process
        case window
        case focused
        case system

        static func allowed(from floor: Self?, through ceiling: Self?) -> ArraySlice<Self> {
            let first = floor ?? .accessibility
            let last = ceiling ?? (first == .focused || first == .system ? first : .window)
            let routes = allCases
            return switch (routes.firstIndex(of: first), routes.firstIndex(of: last)) {
            case let (lower?, upper?) where lower <= upper: routes[lower...upper]
            default: []
            }
        }
    }

    // --- [CASES]

    case process(receiver: pid_t?)
    case window(number: CGWindowID)
    case focused(number: CGWindowID)
    case system

    // --- [PROPERTIES]

    var kind: Kind {
        switch self {
        case .process: .process
        case .window: .window
        case .focused: .focused
        case .system: .system
        }
    }

    func escalation(window: CGWindowID?) -> [Self] {
        switch (self, window) {
        case (.process, let number?): [self, .window(number: number), .focused(number: number), .system]
        case (.process, _), (.focused, _): [self, .system]
        case (.window(let number), _): [self, .focused(number: number), .system]
        case (.system, _): [self]
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension InputRoute {
    // --- [TYPES]

    enum Cursor: Sendable {
        case restored
        case kept
    }

    private struct Target: Sendable {
        let process: ProcessInstance
        let window: (number: CGWindowID, origin: CGPoint, stamps: [(field: CGEventField, value: Int64)])?
        let version: UInt32?
        let activation: (serial: ProcessSerial, window: CGWindowID)?
    }

    final class Release: Sendable {
        fileprivate struct Terminal {
            let control: Input.Control
            let id: Int64
            let event: CGEvent
        }

        let stateID: CGEventSourceStateID
        let keyCode: CGKeyCode?
        let modifiers: Set<Modifier>
        private let terminals: Mutex<[Terminal]>
        private let deliver: @Sendable (CGEvent, Int64) -> Result<Void, DomainError<AutomationReason>>
        private let cursor: CursorController?

        fileprivate init(stateID: CGEventSourceStateID, terminals: sending [Terminal], cursor: CursorController?, deliver: @escaping @Sendable (CGEvent, Int64) -> Result<Void, DomainError<AutomationReason>>) {
            self.stateID = stateID
            keyCode =
                terminals.lazy.compactMap { terminal in
                    switch terminal.control {
                    case .key(let code), .modifier(let code, _): code
                    case .button, .wheel, .pen: nil
                    }
                }.first
            modifiers = Set(Modifier.allCases.filter { modifier in terminals.contains { terminal in terminal.control.modifier.contains(modifier.key.flag) } })
            self.terminals = Mutex(terminals)
            self.cursor = cursor
            self.deliver = deliver
        }

        func discard(_ control: Input.Control) { terminals.withLock { pending in pending.removeAll { terminal in terminal.control == control } } }

        func post() -> (last: Int64?, errors: [DomainError<AutomationReason>]) {
            let events = terminals.withLock { pending in exchange(&pending, with: []) }
            let point = events.contains { terminal in !InputRoute.keyed.contains(terminal.event.type) } ? cursor?.cursorLocation() : nil
            let sent = events.map { terminal in (id: terminal.id, failure: deliver(terminal.event, terminal.id).error) }
            let last = sent.last { terminal in terminal.failure == nil }?.id
            let restored = last.flatMap { _ in
                point.flatMap { point in Result { () throws(DomainError<WindowServerReason>) in try cursor?.warp(to: point) }.error.map(DomainError<AutomationReason>.init) }
            }
            return (last, sent.compactMap(\.failure) + [restored].compactMap(\.self))
        }
    }

    private struct Barrier: Sendable {
        static let subject = "\(CGEvent.self) session tap"
        private static let disabling: Set<CGEventType> = [.tapDisabledByTimeout, .tapDisabledByUserInput]

        let receipts: AsyncStream<Result<Int64, DomainError<AutomationReason>>>
        let tap: EventTap

        static func watching(_ types: Set<CGEventType>, stateID: Int64, ids: ClosedRange<Int64>) throws(DomainError<AutomationReason>) -> Self? {
            try types.first.map { _ throws(DomainError<AutomationReason>) in
                let (receipts, continuation) = AsyncStream.makeStream(of: Result<Int64, DomainError<AutomationReason>>.self, bufferingPolicy: .bufferingNewest(ids.count))
                let refusal = DomainError<AutomationReason>(subject: subject, reason: .refused)
                let tap = try DomainError<AutomationReason>.catching {
                    try EventTap(
                        location: .cgSessionEventTap, eventsOfInterest: types.reduce(0) { mask, type in mask | CGEventMask(1) << type.rawValue }, options: .listenOnly,
                        thread: DedicatedRunLoopThread(name: subject, qualityOfService: .userInteractive)
                    ) { type, event in
                        let id = event.getIntegerValueField(.eventSourceUserData)
                        switch (Self.disabling.contains(type), event.getIntegerValueField(.eventSourceStateID) == stateID && ids.contains(id)) {
                        case (true, _): _ = continuation.yield(.failure(refusal))
                        case (false, true): _ = continuation.yield(.success(id))
                        case (false, false): break
                        }
                        return event
                    }
                }
                return Self(receipts: receipts, tap: tap)
            }
        }
    }

    // --- [CONSTANTS]

    private static let issued = Atomic<Int64>(0)
    private static let keyed: Set<CGEventType> = [.keyDown, .keyUp, .flagsChanged]
    private static let pressing: Set<CGEventType> = [.leftMouseDown, .rightMouseDown, .otherMouseDown, .scrollWheel]

    // --- [DELIVERY]

    func post<Proof: Sendable>(
        _ input: consuming sending Input.Timeline, for process: pid_t, connection: ServerConnection, timeout: Duration, clock: some Clock<Duration>, cursor: Cursor = .restored,
        beforeKeyboard: () async throws(DomainError<AutomationReason>) -> Void = {},
        matching verify: @escaping @Sendable ((userData: ClosedRange<Int64>, stateID: Int64)?) async throws(DomainError<AutomationReason>) -> Proof, onReleased: (Input.Control) -> Void = { _ in },
        onPosted: (Release?) -> Void = { _ in }
    ) async throws(DomainError<AutomationReason>) -> (proof: Result<Proof, DomainError<AutomationReason>>, posted: Int, tapped: Bool, restored: DomainError<AutomationReason>?) {
        let failure = { @Sendable (reason: AutomationReason) in DomainError<AutomationReason>(subject: kind.rawValue, reason: reason) }
        let (source, timeline) = (input.source, input.events)
        let stateID = Int64(source.sourceStateID.rawValue)
        let capacity = timeline.count * 2 + 1
        let base = Self.issued.wrappingAdd(Int64(capacity), ordering: .relaxed).oldValue
        let id = { @Sendable (index: Int) in base + Int64(index) + 1 }
        let ids = id(0)...id(capacity - 1)
        let pointed = timeline.firstIndex { sample in !Self.keyed.contains(sample.event.type) }
        let keyboard = timeline.firstIndex { sample in Self.keyed.contains(sample.event.type) }
        let keyed = keyboard != nil
        let (target, barrier): (Target?, Barrier?) =
            switch self {
            case .process(let receiver): (try Self.aimed(serving: receiver ?? process, window: nil, focusing: nil, keyed: keyed, connection: connection), nil)
            case .window(let number): (try Self.aimed(serving: process, window: number, focusing: nil, keyed: keyed, connection: connection), nil)
            case .focused(let number): (try Self.aimed(serving: process, window: number, focusing: number, keyed: keyed, connection: connection), nil)
            case .system: (nil, try await Self.screened(timeline, pointed: pointed, for: process, connection: connection, subject: kind.rawValue, stateID: stateID, ids: ids))
            }
        defer { barrier?.tap.invalidate() }
        let receiving =
            switch target {
            case let target?: target.process
            case nil: try DomainError<AutomationReason>.catching { try ProcessInstance(of: process) }
            }
        let receiver = receiving.pid
        let controller = CursorController(connection: connection)
        let pointer = cursor == .restored && pointed != nil ? controller.cursorLocation() : nil
        let opened: (serial: ProcessSerial, window: CGWindowID)? = try target?.activation.flatMap { activation throws(DomainError<AutomationReason>) in
            try DomainError<AutomationReason>.catching {
                try ProcessSerial.frontProcess().map { front in front == receiver } ?? RunningApplication.all { application in application.processIdentifier == receiver }.contains(where: \.isActive)
            } ? nil : activation
        }
        let cancelled = failure(.cancelled)
        try DomainError<AutomationReason>.catching(subject: kind.rawValue, Task.checkCancellation)
        try opened.map { activation throws(DomainError<AutomationReason>) in
            switch Result(catching: { () throws(DomainError<WindowServerReason>) in try activation.serial.postWindowActivation(windowID: activation.window, receiver: receiver, active: true) }) {
            case .success: break
            case .failure(let error):
                let restored = Result { () throws(DomainError<WindowServerReason>) in try activation.serial.postWindowActivation(windowID: activation.window, receiver: receiver, active: false) }.error
                    .map(DomainError<AutomationReason>.init)
                throw .init(subject: kind.rawValue, reason: .attempts([failure(.unansweredMayHaveRun), DomainError<AutomationReason>(error)] + [restored].compactMap(\.self)))
            }
        }

        let deliver = { @Sendable (event: CGEvent, stamp: Int64) -> Result<Void, DomainError<AutomationReason>> in
            event.setIntegerValueField(.eventSourceUserData, value: stamp)
            switch target {
            case let target? where !receiving.hasExited:
                switch event.type {
                case .keyDown, .keyUp, .flagsChanged: break
                default:
                    let point = event.location
                    let origin = target.window?.origin ?? .zero
                    ServerConnection.setEventWindowLocation(event, CGPoint(x: point.x - origin.x, y: point.y - origin.y))
                }
                target.window?.stamps.forEach { stamp in event.setIntegerValueField(stamp.field, value: stamp.value) }
                switch target.version {
                case let version? where !connection.authenticateEvent(event, pid: receiver, version: version): return .failure(failure(.refused))
                case .some, nil: return .success(event.postToPid(receiver))
                }
            case .some: return .failure(failure(.system(.noSuchProcess)))
            case nil: return .success(event.post(tap: .cghidEventTap))
            }
        }
        let lead = target?.window.flatMap { _ in pointed }.flatMap { index in
            CGEvent(mouseEventSource: source, mouseType: .mouseMoved, mouseCursorPosition: timeline[index].event.location, mouseButton: .left)
        }
        var start = clock.now
        var sent = 0
        var led = false
        var stopped: DomainError<AutomationReason>?
        var pending: OrderedDictionary<Input.Control, CGEvent> = [:]
        for (index, sample) in timeline.indexed() {
            do throws(DomainError<AutomationReason>) {
                try await DomainError<AutomationReason>.catching(subject: kind.rawValue) {
                    try await clock.sleep(until: start.advanced(by: sample.offset), tolerance: .zero)
                    try Task.checkCancellation()
                }
                switch target {
                case nil where receiving.hasExited: throw failure(.system(.noSuchProcess))
                case .some, nil: break
                }
                switch keyboard {
                case .some(index):
                    try await beforeKeyboard()
                    try DomainError<AutomationReason>.catching(subject: kind.rawValue, Task.checkCancellation)
                    switch self {
                    case .system: try Self.requireKeyFocus(of: receiving, connection: connection, subject: kind.rawValue)
                    case .process, .window, .focused: break
                    }
                    start = clock.now.advanced(by: .zero - sample.offset)
                case .some, nil: break
                }
                switch index == pointed ? lead : nil {
                case let lead?:
                    try deliver(lead, id(capacity - 1)).get()
                    led = true
                case nil: break
                }
                try deliver(sample.event, id(index)).get()
                sent += 1
                switch sample.transition {
                case .press(let control): pending[control] = sample.event
                case .update(let control) where pending[control] != nil: pending[control] = sample.event
                case .release(let control):
                    pending[control] = nil
                    onReleased(control)
                case .update, nil: break
                }
            } catch {
                stopped = error
                break
            }
        }
        let closing = { @Sendable () -> DomainError<AutomationReason>? in
            opened.flatMap { activation in
                Result { () throws(DomainError<WindowServerReason>) in try activation.serial.postWindowActivation(windowID: activation.window, receiver: receiver, active: false) }.error.map(
                    DomainError<AutomationReason>.init)
            }
        }
        let last = sent > 0 ? id(sent - 1) : nil
        let flags = timeline.prefix(sent).last?.event.flags ?? []
        let releasingFlags = pending.keys.reversed().lazy.reductions(flags) { flags, control in flags.subtracting(control.modifier) }.dropFirst()
        let terminals = zip(pending.reversed(), releasingFlags).enumerated().compactMap { index, pair -> Release.Terminal? in
                let (held, flags) = pair
                return held.key.release(from: held.value, source: source, flags: flags).map { event in Release.Terminal(control: held.key, id: id(timeline.count + index), event: event) }
            }
        let incomplete = terminals.count == pending.count ? [] : [failure(.refused)]
        let release = terminals.isEmpty ? nil : Release(stateID: source.sourceStateID, terminals: terminals, cursor: cursor == .restored && stopped == nil ? controller : nil, deliver: deliver)
        let restoredInput = stopped.flatMap { _ in release?.post() }
        switch stopped {
        case nil: onPosted(release)
        case .some: break
        }
        let settlementID = restoredInput?.last ?? last
        let proving: (userData: ClosedRange<Int64>, stateID: Int64)? = receiver == process ? last.map { ($0...$0, stateID) } : nil
        let proof = await Result { () async throws(DomainError<AutomationReason>) -> Proof in
            switch stopped {
            case let stopped?: throw stopped
            case nil: try await verify(proving)
            }
        }
        let closed = closing()
        let unanswered = DomainError<AutomationReason>(subject: Barrier.subject, reason: .unanswered)
        let settlement = await withTaskCancellationShield { () async -> Result<Void, DomainError<AutomationReason>>? in
            switch (barrier?.receipts, settlementID) {
            case let (receipts?, awaited?):
                await Result { () async throws(DomainError<AutomationReason>) in
                    try await Task.withTimeout(timeout, expired: unanswered, clock: clock) { () async throws(DomainError<AutomationReason>) in
                        try
                            (await receipts.first { receipt in
                                switch receipt {
                                case .success(let id): id == awaited
                                case .failure: true
                                }
                            } ?? .failure(cancelled)).map { _ in }.get()
                    }
                }
            case (nil, _), (_, nil): nil
            }
        }
        let posted = sent + (led ? 1 : 0)
        let warped =
            posted > 0 ? pointer.flatMap { point in Result { () throws(DomainError<WindowServerReason>) in try controller.warp(to: point) }.error.map(DomainError<AutomationReason>.init) } : nil
        let released = incomplete + (restoredInput?.errors ?? [])
        let restored = DomainError<AutomationReason>.joined([closed, settlement?.error, warped] + released.map(Optional.some), subject: kind.rawValue)
        switch (posted, opened, proof) {
        case (0, nil, .failure(let refusal)): throw DomainError<AutomationReason>.joined([refusal, restored], subject: kind.rawValue) ?? refusal
        default: return (proof, posted, settlement?.error == nil && settlement != nil, restored)
        }
    }

    // --- [RESOLUTION]

    private static func requireKeyFocus(of process: ProcessInstance, connection: ServerConnection, subject: String) throws(DomainError<AutomationReason>) {
        let front = try DomainError<AutomationReason>.catching(subject: subject) { try ProcessSerial.keyFocusProcess() }
        switch front {
        case .some(process.pid) where !process.hasExited: break
        case let front?: throw .init(subject: subject, reason: .keyFocusElsewhere(connection.processDisplayName(of: front)))
        case nil: throw .init(subject: subject, reason: .unanswered)
        }
    }

    private static func aimed(serving: pid_t, window number: CGWindowID?, focusing: CGWindowID?, keyed: Bool, connection: ServerConnection) throws(DomainError<AutomationReason>) -> Target {
        let described: InstanceState.Window? = try number.map { number throws(DomainError<AutomationReason>) in
            switch InstanceState.Window.described(number, in: connection) {
            case let described?: described
            case nil: throw .init(subject: "window \(number)", reason: .absent)
            }
        }
        let receiver = described?.owner ?? serving
        let process = try DomainError<AutomationReason>.catching { try ProcessInstance(of: receiver) }
        let serial = ProcessSerial.of(receiver)
        let unserved = DomainError<AutomationReason>(subject: "window server serial of pid \(receiver)", reason: .absent)
        let window: (number: CGWindowID, origin: CGPoint, stamps: [(field: CGEventField, value: Int64)])? = try described.map { described throws(DomainError<AutomationReason>) in
            switch CGEventField.windowNumber {
            case let field?:
                (
                    described.number, described.frame.origin,
                    [
                        (.eventTargetUnixProcessID, Int64(receiver)), (field, Int64(described.number)), (.mouseEventWindowUnderMousePointer, Int64(described.number)),
                        (.mouseEventWindowUnderMousePointerThatCanHandleThisEvent, Int64(described.number))
                    ]
                )
            case nil: throw .init(subject: "window server event fields", reason: .absent)
            }
        }
        let version: UInt32? =
            switch keyed {
            case true:
                switch try DomainError<AutomationReason>.catching({ try serial?.owner()?.version }) {
                case let version?: version
                case nil: throw unserved
                }
            case false: nil
            }
        let activation: (serial: ProcessSerial, window: CGWindowID)? = try focusing.map { number throws(DomainError<AutomationReason>) in
            switch serial {
            case let serial?: (serial, number)
            case nil: throw unserved
            }
        }
        return Target(process: process, window: window, version: version, activation: activation)
    }

    private static func screened(
        _ timeline: [Input.TimedEvent], pointed: Int?, for process: pid_t, connection: ServerConnection, subject: String, stateID: Int64, ids: ClosedRange<Int64>
    ) async throws(DomainError<AutomationReason>) -> Barrier? {
        let reserved: Set<SystemShortcut> = try await DomainError<AutomationReason>.catching { try await KeyboardLayout.reservedShortcuts }
        let fn = Modifier.function.key.flag
        let held = timeline.reductions(false) { holding, sample in
            switch sample.transition {
            case .press(let control) where control.modifier.contains(fn): true
            case .release(let control) where control.modifier.contains(fn): false
            default: holding
            }
        }
        let keys = zip(timeline, held).lazy.filter { sample, _ in sample.event.type == .keyDown }
        let chords = keys.compactMap { sample, functionHeld in SystemShortcut(event: sample.event, functionHeld: functionHeld) }
        let chord = chords.first { candidate in reserved.contains { shortcut in shortcut.matchesEvent(candidate) } }
        let claimed: String? = chord.map(\.chord.description)
        let front: pid_t? = try DomainError<AutomationReason>.catching { try ProcessSerial.frontProcess() }.flatMap { front in front == process ? nil : front }
        let focus: pid_t? =
            switch pointed {
            case .some: nil
            case nil: try DomainError<AutomationReason>.catching { try ProcessSerial.keyFocusProcess() }.flatMap { focus in focus == process ? nil : focus }
            }
        let pressed = Set(timeline.filter { sample in pressing.contains(sample.event.type) }.map(\.event.location))
        let covered = pressed.lazy.filter(\.isFinite).map { point in (point: point, owner: connection.window(at: point)?.ownerPID) }.first { hit in hit.owner != process }
        return switch (claimed, front, focus, pressed.first { point in !point.isFinite }, covered) {
        case (let chord?, _, _, _, _): throw .init(subject: "\(subject) \(chord)", reason: .systemShortcut)
        case (nil, let front?, _, _, _): throw .init(subject: subject, reason: .frontElsewhere(connection.processDisplayName(of: front)))
        case (nil, nil, let focus?, _, _): throw .init(subject: subject, reason: .keyFocusElsewhere(connection.processDisplayName(of: focus)))
        case (nil, nil, nil, _?, _): throw .init(subject: subject, reason: .outsideWindow)
        case (nil, nil, nil, nil, let hit?):
            throw .init(subject: "\(subject) \(hit.point.x),\(hit.point.y)", reason: .covered(by: hit.owner.flatMap { owner in connection.processDisplayName(of: owner) }))
        case (nil, nil, nil, nil, nil): try Barrier.watching(Set(timeline.map(\.event.type)), stateID: stateID, ids: ids)
        }
    }
}
