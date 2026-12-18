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

        static func allowed(from floor: Self?, through ceiling: Self?) -> ArraySlice<Self> {
            let routes = allCases
            return switch (routes.firstIndex(of: floor ?? .accessibility), routes.firstIndex(of: ceiling ?? .focused)) {
            case (let lower?, let upper?) where lower <= upper: routes[lower...upper]
            default: []
            }
        }
    }

    // --- [CASES]

    case process(receiver: pid_t?)
    case window(number: CGWindowID)
    case focused(number: CGWindowID)

    // --- [PROPERTIES]

    var kind: Kind {
        switch self {
        case .process: .process
        case .window: .window
        case .focused: .focused
        }
    }

    func escalation(window: CGWindowID?) -> [Self] {
        switch (self, window) {
        case (.process, let number?): [self, .window(number: number)]
        case (.process, nil), (.window, _), (.focused, _): [self]
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension InputRoute {
    // --- [TYPES]

    private struct Target: Sendable {
        let process: ProcessInstance
        let window: (number: CGWindowID, frame: CGRect, stamps: [(field: CGEventField, value: Int64)])?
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

        fileprivate init(stateID: CGEventSourceStateID, terminals: sending [Terminal], deliver: @escaping @Sendable (CGEvent, Int64) -> Result<Void, AutomationError>) {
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
            self.deliver = deliver
        }

        func discard(_ control: Input.Control) { terminals.withLock { pending in pending.withValue { held in held.removeAll { terminal in terminal.control == control } } } }

        func post() -> (last: Int64?, errors: [AutomationError]) {
            let sent = terminals.withLock { pending in pending.exchange(newValue: []) }.map { terminal -> (id: Int64, failure: AutomationError?) in
                switch deliver(terminal.event, terminal.id) {
                case .success: (terminal.id, nil)
                case .failure(let failure): (terminal.id, failure)
                }
            }
            return (sent.last { terminal in terminal.failure == nil }?.id, sent.compactMap(\.failure))
        }
    }

    // --- [CONSTANTS]

    private static let issued = Atomic<Int64>(0)
    private static let keyed: Set<CGEventType> = [.keyDown, .keyUp, .flagsChanged]

    // --- [DELIVERY]

    func post<Proof: Sendable>(
        _ input: consuming sending Input.Timeline, for process: pid_t, connection: ServerConnection, clock: some Clock<Duration>, beforeKeyboard: () async throws(AutomationError) -> Void = {},
        matching verify: @escaping @Sendable ((userData: ClosedRange<Int64>, stateID: Int64)?) async throws(AutomationError) -> Proof, onReleased: (Input.Control) -> Void = { _ in },
        onPosted: (Release?) -> Void = { _ in }
    ) async throws(AutomationError) -> (proof: Result<Proof, AutomationError>, posted: Int, restored: AutomationError?) {
        let failure = { @Sendable (reason: AutomationError.Reason) in AutomationError(reason) }
        let (source, timeline) = (input.source, input.events)
        let sourceState = source.sourceStateID
        let stateID = Int64(sourceState.rawValue)
        let capacity = timeline.count * 2 + 1
        let base = Self.issued.wrappingAdd(Int64(capacity), ordering: .relaxed).oldValue
        let id = { @Sendable (index: Int) in base + Int64(index) + 1 }
        let pointed = timeline.firstIndex { sample in !Self.keyed.contains(sample.event.type) }
        let keyboard = timeline.firstIndex { sample in Self.keyed.contains(sample.event.type) }
        let target: Target =
            switch self {
            case .process(let receiver): try Self.aimed(serving: receiver ?? process, host: process, window: nil, focusing: nil, authenticating: keyboard, connection: connection)
            case .window(let number): try Self.aimed(serving: process, host: process, window: number, focusing: nil, authenticating: keyboard, connection: connection)
            case .focused(let number): try Self.aimed(serving: process, host: process, window: number, focusing: number, authenticating: keyboard, connection: connection)
            }
        switch timeline.lazy.filter({ sample in !Self.keyed.contains(sample.event.type) }).allSatisfy({ sample in target.window?.frame.contains(sample.event.location) == true }) {
        case true: ()
        case false: throw failure(.outsideWindow)
        }
        let receiving = target.process
        let receiver = receiving.pid
        let opened: (serial: ProcessSerial, window: CGWindowID)? = try target.activation.flatMap { activation throws(AutomationError) in
            (try ProcessSerial.frontPID.map { front in front == receiver } ?? (NSRunningApplication(processIdentifier: receiver)?.isActive == true)) ? nil : activation
        }
        let activateWindow = { @Sendable (activation: (serial: ProcessSerial, window: CGWindowID), active: Bool) -> AutomationError? in
            switch Result(catching: { () throws(WindowServerError) in try activation.serial.postWindowActivation(windowID: activation.window, receiver: receiver, active: active) }) {
            case .success: nil
            case .failure(let failure): AutomationError(failure)
            }
        }
        let beforeTransient: Set<CGWindowID>? = opened.map { _ in connection.transientWindows(of: receiver) }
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
        switch opened.flatMap({ activation in activateWindow(activation, true).map { error in (activation, error) } }) {
        case (let activation, let error)?: throw .init(.attempts([failure(.unansweredMayHaveRun), error] + [activateWindow(activation, false)].compactMap(\.self)))
        case nil: ()
        }

        let deliver = { @Sendable (event: CGEvent, stamp: Int64) -> Result<Void, AutomationError> in
            event.setIntegerValueField(.eventSourceUserData, value: stamp)
            let positioned = Self.keyed.contains(event.type) ? nil : CGPoint(x: event.location.x - (target.window?.frame.minX ?? 0), y: event.location.y - (target.window?.frame.minY ?? 0))
            _ = positioned.map { location in ServerConnection.setEventWindowLocation(event, location) }
            target.window?.stamps.forEach { stamp in event.setIntegerValueField(stamp.field, value: stamp.value) }
            return switch (receiving.hasExited, target.version) {
            case (true, _): .failure(failure(.system(.noSuchProcess)))
            case (false, let version?) where !connection.authenticateEvent(event, pid: receiver, version: version): .failure(failure(.refused))
            case (false, _): .success(event.postToPid(receiver))
            }
        }
        let lead = target.window.flatMap { _ in pointed }.flatMap { index in
            CGEvent(mouseEventSource: source, mouseType: .mouseMoved, mouseCursorPosition: timeline[index].event.location, mouseButton: .left)
        }
        var delivery = DeliveryState(start: clock.now)
        do throws(AutomationError) {
            for (index, sample) in timeline.indexed() {
                try await AutomationError.catching(as: { (_: any Error) in .cancelled }, { try await clock.sleep(until: delivery.start.advanced(by: sample.offset), tolerance: .zero) })
                try AutomationError.checkCancellation()
                var start = delivery.start
                switch keyboard {
                case .some(index):
                    try await beforeKeyboard()
                    try AutomationError.checkCancellation()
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
        let release = terminals.isEmpty ? nil : Release(stateID: sourceState, terminals: terminals, deliver: deliver)
        let restoredInput = stopped.flatMap { _ in release?.post() }
        switch stopped {
        case nil: onPosted(release)
        case .some: ()
        }
        let proving: (userData: ClosedRange<Int64>, stateID: Int64)? = receiver == process ? last.map { ($0...$0, stateID) } : nil
        let proof = await Result { () async throws(AutomationError) -> Proof in
            switch stopped {
            case let stopped?: throw stopped
            case nil: try await verify(proving)
            }
        }
        let closed = closing()
        let posted = sent + (led ? 1 : 0)
        let restored = AutomationError.joined([promoted, closed] + (incomplete + (restoredInput?.errors ?? [])).map(Optional.some))
        switch (posted, closed, proof) {
        case (0, nil, .failure(let failure)): throw AutomationError.joined([failure, restored]) ?? failure
        default: return (proof, posted, restored)
        }
    }

    // --- [RESOLUTION]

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
        let window: (number: CGWindowID, frame: CGRect, stamps: [(field: CGEventField, value: Int64)])? = try described.map { described throws(AutomationError) in
            switch CGEventField.windowNumber {
            case let field?:
                (
                    described.id, described.bounds,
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
