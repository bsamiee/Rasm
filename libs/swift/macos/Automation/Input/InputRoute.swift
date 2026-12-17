internal import Algorithms
internal import AppKit
@unsafe @preconcurrency internal import ApplicationServices.HIServices
internal import CasePathsCore
internal import Concurrency
public import CoreGraphics
internal import Desktop
internal import Encoding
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
            let last = ceiling ?? (first == .system ? .system : .focused)
            let routes = allCases
            return switch (routes.firstIndex(of: first), routes.firstIndex(of: last)) {
            case (let lower?, let upper?) where lower <= upper: routes[lower...upper]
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

    private struct DeliveryState<Instant: InstantProtocol> {
        var start: Instant
        var sent = 0
        var led = false
        var pending: OrderedDictionary<Input.Control, CGEvent> = [:]
        var stopped: AutomationError?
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
        private let terminals: Mutex<Disconnected<[Terminal]>>
        private let deliver: @Sendable (CGEvent, Int64) -> Result<Void, AutomationError>
        private let cursor: CursorController?

        fileprivate init(stateID: CGEventSourceStateID, terminals: sending [Terminal], cursor: CursorController?, deliver: @escaping @Sendable (CGEvent, Int64) -> Result<Void, AutomationError>) {
            self.stateID = stateID
            keyCode =
                terminals.lazy.compactMap { terminal in
                    switch terminal.control {
                    case .key(let code), .modifier(let code, _): code
                    case .button, .wheel, .pen: nil
                    }
                }.first
            modifiers = Set(Modifier.allCases.filter { modifier in terminals.contains { terminal in terminal.control.modifier.contains(modifier.key.flag) } })
            self.terminals = Mutex(Disconnected(terminals))
            self.cursor = cursor
            self.deliver = deliver
        }

        func discard(_ control: Input.Control) { terminals.withLock { pending in pending.withValue { held in held.removeAll { terminal in terminal.control == control } } } }

        func post() -> (last: Int64?, errors: [AutomationError]) {
            let events = terminals.withLock { pending in pending.exchange(newValue: []) }
            let point = events.contains { terminal in !InputRoute.keyed.contains(terminal.event.type) } ? cursor?.cursorLocation() : nil
            let sent: [(id: Int64, failure: AutomationError?)] = events.map { terminal in
                switch deliver(terminal.event, terminal.id) {
                case .success: (terminal.id, nil)
                case .failure(let error): (terminal.id, error)
                }
            }
            let last = sent.last { terminal in terminal.failure == nil }?.id
            let restored: AutomationError? = last.flatMap { _ in
                point.flatMap { point in
                    switch Result(catching: { () throws(WindowServerError) in try cursor?.warp(to: point) }) {
                    case .success: nil
                    case .failure(let failure): AutomationError(failure)
                    }
                }
            }
            return (last, sent.compactMap(\.failure) + [restored].compactMap(\.self))
        }
    }

    private struct Barrier: Sendable {
        private static let disabling: Set<CGEventType> = [.tapDisabledByTimeout, .tapDisabledByUserInput]

        let receipts: AsyncStream<Result<Int64, AutomationError>>
        let tap: EventTap

        static func watching(_ types: Set<CGEventType>, stateID: Int64, ids: ClosedRange<Int64>) throws(AutomationError) -> Self? {
            try types.first.map { _ throws(AutomationError) in
                let (receipts, continuation) = AsyncStream.makeStream(of: Result<Int64, AutomationError>.self, bufferingPolicy: .bufferingNewest(ids.count))
                let refusal = AutomationError(.refused)
                let tap = try AutomationError.catching(as: AutomationError.Reason.init) { () throws(WindowServerError) in
                    try EventTap(location: .cgSessionEventTap, eventsOfInterest: types.reduce(0) { mask, type in mask | CGEventMask(1) << type.rawValue }, options: .listenOnly) { type, event in
                        let id = event.getIntegerValueField(.eventSourceUserData)
                        switch (Self.disabling.contains(type), event.getIntegerValueField(.eventSourceStateID) == stateID && ids.contains(id)) {
                        case (true, _): _ = continuation.yield(.failure(refusal))
                        case (false, true): _ = continuation.yield(.success(id))
                        case (false, false): ()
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
        beforeKeyboard: () async throws(AutomationError) -> Void = {}, matching verify: @escaping @Sendable ((userData: ClosedRange<Int64>, stateID: Int64)?) async throws(AutomationError) -> Proof,
        onReleased: (Input.Control) -> Void = { _ in }, onPosted: (Release?) -> Void = { _ in }
    ) async throws(AutomationError) -> (proof: Result<Proof, AutomationError>, posted: Int, tapped: Bool, restored: AutomationError?) {
        let failure = { @Sendable (reason: AutomationError.Reason) in AutomationError(reason) }
        let (source, timeline) = (input.source, input.events)
        let sourceState = source.sourceStateID
        let stateID = Int64(sourceState.rawValue)
        let capacity = timeline.count * 2 + 1
        let base = Self.issued.wrappingAdd(Int64(capacity), ordering: .relaxed).oldValue
        let id = { @Sendable (index: Int) in base + Int64(index) + 1 }
        let ids = id(0)...id(capacity - 1)
        let pointed = timeline.firstIndex { sample in !Self.keyed.contains(sample.event.type) }
        let keyboard = timeline.firstIndex { sample in Self.keyed.contains(sample.event.type) }
        let (target, barrier): (Target?, Barrier?) =
            switch self {
            case .process(let receiver): (try Self.aimed(serving: receiver ?? process, host: process, window: nil, focusing: nil, authenticating: keyboard, connection: connection), nil)
            case .window(let number): (try Self.aimed(serving: process, host: process, window: number, focusing: nil, authenticating: keyboard, connection: connection), nil)
            case .focused(let number): (try Self.aimed(serving: process, host: process, window: number, focusing: number, authenticating: keyboard, connection: connection), nil)
            case .system: (nil, try await Self.screened(timeline, pointed: pointed, for: process, connection: connection, stateID: stateID, ids: ids))
            }
        defer { barrier?.tap.invalidate() }
        let receiving =
            switch target {
            case let target?: target.process
            case nil: try AutomationError.catching(as: AutomationError.Reason.system) { () throws(Errno) in try ProcessInstance(of: process) }
            }
        let receiver = receiving.pid
        let controller = CursorController(connection: connection)
        let pointer = cursor == .restored && pointed != nil ? controller.cursorLocation() : nil
        let opened: (serial: ProcessSerial, window: CGWindowID)? = try target?.activation.flatMap { activation throws(AutomationError) in
            (try ProcessSerial.frontPID.map { front in front == receiver } ?? (NSRunningApplication(processIdentifier: receiver)?.isActive == true)) ? nil : activation
        }
        let activateWindow = { @Sendable (activation: (serial: ProcessSerial, window: CGWindowID), active: Bool) -> AutomationError? in
            switch Result(catching: { () throws(WindowServerError) in try activation.serial.postWindowActivation(windowID: activation.window, receiver: receiver, active: active) }) {
            case .success: nil
            case .failure(let failure): AutomationError(failure)
            }
        }
        let beforeTransient: Set<CGWindowID>? = opened.map { _ in connection.transientWindows(of: receiver) }
        let cancelled = failure(.cancelled)
        try AutomationError.checkCancellation()
        let promoted: AutomationError? = opened.flatMap { activation in
            switch Result(catching: { () throws(AutomationError) -> AXError? in
                try AXUIElementCreateApplication(receiver).elements(.windows).first { window in window.drawingWindowID == activation.window }.map { window throws(AutomationError) in
                    try window.becomeMain()
                }
            }) {
            case .success(let answer?) where answer != .success && !answer.isAbsent: AutomationError(answer, process: receiver, call: .action)
            case .success: nil
            case .failure(let failure): failure
            }
        }
        switch opened {
        case let activation?:
            switch activateWindow(activation, true) {
            case let error?: throw .init(.attempts([failure(.unansweredMayHaveRun), error] + [activateWindow(activation, false)].compactMap(\.self)))
            case nil: ()
            }
        case nil: ()
        }

        let deliver = { @Sendable (event: CGEvent, stamp: Int64) -> Result<Void, AutomationError> in
            event.setIntegerValueField(.eventSourceUserData, value: stamp)
            switch target {
            case let target? where !receiving.hasExited:
                let positioned = Self.keyed.contains(event.type) ? nil : CGPoint(x: event.location.x - (target.window?.origin.x ?? 0), y: event.location.y - (target.window?.origin.y ?? 0))
                _ = positioned.map { location in ServerConnection.setEventWindowLocation(event, location) }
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
        var delivery = DeliveryState(start: clock.now)
        do throws(AutomationError) {
            for (index, sample) in timeline.indexed() {
                try await AutomationError.catching(as: { (_: any Error) in .cancelled }, { try await clock.sleep(until: delivery.start.advanced(by: sample.offset), tolerance: .zero) })
                try AutomationError.checkCancellation()
                switch target {
                case nil where receiving.hasExited: throw failure(.system(.noSuchProcess))
                case .some, nil: ()
                }
                var start = delivery.start
                switch keyboard {
                case .some(index):
                    try await beforeKeyboard()
                    try AutomationError.checkCancellation()
                    switch self {
                    case .system: try Self.requireKeyFocus(of: receiving, connection: connection)
                    case .process, .window, .focused: ()
                    }
                    start = clock.now.advanced(by: .zero - sample.offset)
                case .some, nil: ()
                }
                let leadEvent = index == pointed ? lead : nil
                switch leadEvent {
                case let lead?: try deliver(lead, id(capacity - 1)).get()
                case nil: ()
                }
                try deliver(sample.event, id(index)).get()
                switch sample.transition {
                case .press(let control): delivery.pending[control] = sample.event
                case .update(let control) where delivery.pending[control] != nil: delivery.pending[control] = sample.event
                case .release(let control):
                    delivery.pending[control] = nil
                    onReleased(control)
                case .update, nil: ()
                }
                delivery.start = start
                delivery.sent += 1
                delivery.led = delivery.led || leadEvent != nil
            }
        } catch { delivery.stopped = error }
        let (sent, led, stopped, pending) = (delivery.sent, delivery.led, delivery.stopped, delivery.pending)
        let closing = { @Sendable () -> AutomationError? in
            opened.flatMap { activation in
                switch Result(catching: { () throws(AutomationError) in try ProcessSerial.frontPID }) {
                case .failure(let failure): failure
                case .success(receiver?): nil
                case .success: beforeTransient.map { before in !connection.transientWindows(of: receiver).isSubset(of: before) } == true ? nil : activateWindow(activation, false)
                }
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
        let release = terminals.isEmpty ? nil : Release(stateID: sourceState, terminals: terminals, cursor: cursor == .restored && stopped == nil ? controller : nil, deliver: deliver)
        let restoredInput = stopped.flatMap { _ in release?.post() }
        switch stopped {
        case nil: onPosted(release)
        case .some: ()
        }
        let settlementID = restoredInput?.last ?? last
        let proving: (userData: ClosedRange<Int64>, stateID: Int64)? = receiver == process ? last.map { ($0...$0, stateID) } : nil
        let proof = await Result { () async throws(AutomationError) -> Proof in
            switch stopped {
            case let stopped?: throw stopped
            case nil: try await verify(proving)
            }
        }
        let closed = closing()
        let unanswered = AutomationError(.unanswered)
        let settlement = await withTaskCancellationShield { () async -> Result<Void, AutomationError>? in
            switch (barrier?.receipts, settlementID) {
            case (let receipts?, let awaited?):
                await Result { () async throws(AutomationError) in
                    try await Task.withTimeout(timeout, expired: unanswered, clock: clock) { () async throws(AutomationError) in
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
        let warped: AutomationError? =
            posted > 0
            ? pointer.flatMap { point in
                switch Result(catching: { () throws(WindowServerError) in try controller.warp(to: point) }) {
                case .success: nil
                case .failure(let failure): AutomationError(failure)
                }
            } : nil
        let settlementFailure: AutomationError? =
            switch settlement {
            case .failure(let failure)?: failure
            case .success?, nil: nil
            }
        let released = incomplete + (restoredInput?.errors ?? [])
        let restored = AutomationError.joined([promoted, closed, settlementFailure, warped] + released.map(Optional.some))
        switch (posted, closed, proof) {
        case (0, nil, .failure(let failure)): throw AutomationError.joined([failure, restored]) ?? failure
        default: return (proof, posted, settlementFailure == nil && settlement != nil, restored)
        }
    }

    // --- [RESOLUTION]

    private static func requireKeyFocus(of process: ProcessInstance, connection: ServerConnection) throws(AutomationError) {
        let front = try AutomationError.catching(as: AutomationError.Reason.init, ProcessSerial.keyFocusProcess)
        switch front {
        case .some(process.pid) where !process.hasExited: ()
        case let front?: throw .init(.keyFocusElsewhere(connection.processDisplayName(of: front)))
        case nil: throw .init(.unanswered)
        }
    }

    private static func aimed(
        serving: pid_t, host: pid_t, window number: CGWindowID?, focusing: CGWindowID?, authenticating keyboard: Int?, connection: ServerConnection
    ) throws(AutomationError) -> Target {
        let described: WindowRecord? = try number.map { number throws(AutomationError) in
            switch connection.window(id: number, reading: []) {
            case let described?: described
            case nil: throw .init(.absent)
            }
        }
        let identity = { (pid: pid_t) throws(AutomationError) -> (pid: pid_t, serial: ProcessSerial?, version: UInt32?) in
            let serial = ProcessSerial.of(pid)
            let version: UInt32? =
                switch try AutomationError.catching(as: AutomationError.Reason.init, { () throws(WindowServerError) in try serial?.owner()?.version }) {
                case let version?: version
                case nil:
                    try
                        (described?.ownerPID == pid && described?.ownerConnection != 0
                        ? described?.ownerConnection : connection.windows(reading: []).first { row in row.ownerPID == pid && row.ownerConnection != 0 }?.ownerConnection).flatMap {
                            owner throws(AutomationError) in
                            try AutomationError.catching(as: AutomationError.Reason.init) { () throws(WindowServerError) in try connection.connectionIdentity(of: owner)?.version }
                        }
                }
            return (pid, serial, version)
        }
        let first = try identity(described?.ownerPID ?? serving)
        let (receiver, serial, resolvedVersion) =
            switch (first.serial, first.version) {
            case (nil, nil):
                try
                    ((Result { () throws(Errno) in try ProcessResponsibility.responsible(for: first.pid) }[case: \.success]).flatMap { pid in pid != first.pid ? pid : nil }
                    ?? (first.pid != host ? host : nil)).map(identity) ?? first
            case (_, _): first
            }
        let process = try AutomationError.catching(as: AutomationError.Reason.system) { () throws(Errno) in try ProcessInstance(of: receiver) }
        let unserved = AutomationError(.absent)
        let window: (number: CGWindowID, origin: CGPoint, stamps: [(field: CGEventField, value: Int64)])? = try described.map { described throws(AutomationError) in
            switch CGEventField.windowNumber {
            case let field?:
                (
                    described.id, described.bounds.origin,
                    [
                        (.eventTargetUnixProcessID, Int64(receiver)), (field, Int64(described.id)), (.mouseEventWindowUnderMousePointer, Int64(described.id)),
                        (.mouseEventWindowUnderMousePointerThatCanHandleThisEvent, Int64(described.id))
                    ]
                )
            case nil: throw unserved
            }
        }
        let version: UInt32? =
            switch (keyboard, resolvedVersion) {
            case (_?, nil): throw unserved
            case (_, let version): version
            }
        let activation: (serial: ProcessSerial, window: CGWindowID)? = try focusing.flatMap { number throws(AutomationError) -> (serial: ProcessSerial, window: CGWindowID)? in
            switch (described?.isTransientSurface == true, serial ?? ProcessSerial.of(host)) {
            case (true, _): nil
            case (false, let serial?): (serial, number)
            case (false, nil): throw unserved
            }
        }
        return Target(process: process, window: window, version: version, activation: activation)
    }

    private static func screened(
        _ timeline: [Input.TimedEvent], pointed: Int?, for process: pid_t, connection: ServerConnection, stateID: Int64, ids: ClosedRange<Int64>
    ) async throws(AutomationError) -> Barrier? {
        let reserved: Set<SystemShortcut> = try await AutomationError.catching(as: AutomationError.Reason.init) { () async throws(KeyboardError) in try await KeyboardLayout.reservedShortcuts }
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
        let claimed: KeyChord? = chord.map(\.chord)
        let front: pid_t? = try ProcessSerial.frontPID.flatMap { front in front == process ? nil : front }
        let focus: pid_t? =
            switch pointed {
            case .some: nil
            case nil: try AutomationError.catching(as: AutomationError.Reason.init, ProcessSerial.keyFocusProcess).flatMap { focus in focus == process ? nil : focus }
            }
        let pressed = Set(timeline.filter { sample in pressing.contains(sample.event.type) }.map(\.event.location))
        let covered = pressed.lazy.filter(\.isFinite).map { point in (point: point, owner: connection.window(at: point)?.ownerPID) }.first { hit in hit.owner != process }
        return switch (claimed, front, focus, pressed.first { point in !point.isFinite }, covered) {
        case (let chord?, _, _, _, _): throw .init(.systemShortcut(chord))
        case (nil, let front?, _, _, _): throw .init(.frontElsewhere(connection.processDisplayName(of: front)))
        case (nil, nil, let focus?, _, _): throw .init(.keyFocusElsewhere(connection.processDisplayName(of: focus)))
        case (nil, nil, nil, _?, _): throw .init(.outsideWindow)
        case (nil, nil, nil, nil, let hit?): throw .init(.covered(by: hit.owner.flatMap { owner in connection.processDisplayName(of: owner) }))
        case (nil, nil, nil, nil, nil): try Barrier.watching(Set(timeline.map(\.event.type)), stateID: stateID, ids: ids)
        }
    }
}

extension ProcessSerial {
    static var frontPID: pid_t? { get throws(AutomationError) { try AutomationError.catching(as: AutomationError.Reason.init, frontProcess) } }

    func bringForward(showing window: CGWindowID?) throws(WindowServerError) {
        switch window {
        case let id?: try focusKeyWindow(id)
        case nil: try setFront()
        }
    }
}

extension ServerConnection {
    func transientWindows(of process: pid_t) -> Set<CGWindowID> {
        Set(
            windows(reading: []).filter { record in
                record.ownerPID == process && record.isVisible && record.isTransientSurface && record.level != CGWindowLevelForKey(.mainMenuWindow) && !record.tags.contains(.mergesWithMenuBar)
            }.map(\.id))
    }
}

extension WindowRecord {
    var isVisible: Bool { isOrderedIn && alpha > 0 && !bounds.isEmpty && tags.isDisjoint(with: [.hidden, .minimized, .desktopPicture]) }

    func isDocumentWindow(of process: pid_t) -> Bool {
        ownerPID == process && isVisible && !isTransientSurface && level >= CGWindowLevelForKey(.normalWindow) && level != CGWindowLevelForKey(.mainMenuWindow)
    }

    var isTransientSurface: Bool {
        !tags.isDisjoint(with: [.hideOnDeactivate, .attachesToMenuBar]) || level >= CGWindowLevelForKey(.popUpMenuWindow)
            || (level == CGWindowLevelForKey(.statusWindow) && !tags.contains(.mergesWithMenuBar))
    }
}
