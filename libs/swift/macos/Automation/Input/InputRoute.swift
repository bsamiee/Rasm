internal import Algorithms
internal import AppKit
@unsafe @preconcurrency internal import ApplicationServices.HIServices
internal import AsyncAlgorithms
internal import CasePathsCore
internal import Concurrency
public import CoreGraphics
internal import Dispatch
internal import Encoding
internal import Foundation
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

    case window(number: CGWindowID)
    case focused(number: CGWindowID)

    // --- [PROPERTIES]

    var kind: Kind {
        switch self {
        case .window: .window
        case .focused: .focused
        }
    }

    var number: CGWindowID {
        switch self {
        case .window(let number), .focused(let number): number
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension InputRoute {
    // --- [TYPES]

    struct WindowActivation: Sendable {
        let process: ProcessInstance
        let serial: ProcessSerial
        let window: CGWindowID
        let receiver: pid_t

        var pid: pid_t { process.pid }
    }

    private struct Target: Sendable {
        let process: ProcessInstance
        let window: (number: CGWindowID, frame: CGRect, stamps: [(field: CGEventField, value: Int64)])
        let version: UInt32?
        let activation: WindowActivation?
    }

    private struct DeliveryState<Instant: InstantProtocol> {
        var start: Instant
        var sent = 0
        var led = false
        var pending: OrderedDictionary<Input.Control, CGEvent> = [:]
        var stopped: AutomationError?
    }

    final class Release: Sendable {
        fileprivate struct Terminal: Sendable {
            let control: Input.Control
            let id: Int64
            let data: Data
        }

        let stateID: CGEventSourceStateID
        let keyCode: CGKeyCode?
        let modifiers: Set<Modifier>
        private let terminals: Mutex<[Terminal]>
        private let deliver: @Sendable (CGEvent, Int64) -> Result<Void, AutomationError>

        fileprivate init(stateID: CGEventSourceStateID, terminals: [Terminal], deliver: @escaping @Sendable (CGEvent, Int64) -> Result<Void, AutomationError>) {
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
            self.deliver = deliver
        }

        func discard(_ control: Input.Control) { terminals.withLock { held in held.removeAll { terminal in terminal.control == control } } }

        func post() -> (last: Int64?, errors: [AutomationError]) {
            let pending: [Terminal] = terminals.withLock { held in exchange(&held, with: []) }
            let sent: [(id: Int64?, failure: AutomationError?)] = pending.map { terminal in
                let outcome: Result<Void, AutomationError> =
                    switch CGEvent(withDataAllocator: nil, data: terminal.data as CFData) {
                    case let event?: deliver(event, terminal.id)
                    case nil: .failure(.init(.refused))
                    }
                return switch outcome {
                case .success: (terminal.id, nil)
                case .failure(let failure): (nil, failure)
                }
            }
            let last = sent.last { $0.id != nil }?.id
            let failures = sent.compactMap(\.failure)
            return (last, failures)
        }
    }

    // --- [CONSTANTS]

    private static let issued = Atomic<Int64>(0)
    private static let keyed: Set<CGEventType> = [.keyDown, .keyUp, .flagsChanged]
    private static let buttons: [CGMouseButton] = [.left, .right, .center]

    // --- [ACTIVATION]

    static func activation(for number: CGWindowID, host: pid_t, connection: ServerConnection, windowRecords: [WindowRecord] = []) throws(AutomationError) -> WindowActivation? {
        let described = windowRecords.first { row in row.id == number } ?? connection.window(id: number, reading: [])
        return switch described {
        case nil: nil
        case let described? where described.isTransientSurface: nil
        case let described?: try activation(for: described, receiving: nil, host: host, connection: connection, windowRecords: windowRecords)
        }
    }

    private static func activation(
        for described: WindowRecord, receiving: ProcessInstance?, host: pid_t, connection: ServerConnection, windowRecords: [WindowRecord]
    ) throws(AutomationError) -> WindowActivation {
        let receiver = described.ownerPID
        switch ProcessSerial.of(receiver) {
        case let serial?:
            let process: ProcessInstance =
                switch receiving {
                case let process?: process
                case nil: try AutomationError.catching(as: AutomationError.Reason.system) { () throws(Errno) in try ProcessInstance(of: receiver) }
                }
            return WindowActivation(process: process, serial: serial, window: described.id, receiver: receiver)
        case nil:
            let hostSerial: ProcessSerial =
                switch ProcessSerial.of(host) {
                case let serial?: serial
                case nil: throw AutomationError(.absent)
                }
            let hostProcess = try AutomationError.catching(as: AutomationError.Reason.system) { () throws(Errno) in try ProcessInstance(of: host) }
            let rows = windowRecords.isEmpty ? connection.windows(reading: []) : windowRecords
            let hostWindow: CGWindowID =
                described.parentID.flatMap { parent in rows.first { row in row.id == parent && row.ownerPID == host }?.id } ?? rows.first { row in
                    row.ownerPID == host && row.isVisible && row.bounds == described.bounds
                }?.id ?? rows.first { row in row.ownerPID == host && row.isVisible && row.bounds.contains(CGPoint(x: described.bounds.midX, y: described.bounds.midY)) }?.id ?? described.id
            return WindowActivation(process: hostProcess, serial: hostSerial, window: hostWindow, receiver: receiver)
        }
    }

    static func promote(_ activation: WindowActivation) -> AutomationError? {
        switch Result(catching: { () throws(AutomationError) -> AXError? in
            try AXUIElementCreateApplication(activation.pid).elements(.windows).first { window in window.drawingWindowID == activation.window }.map { window throws(AutomationError) in
                try window.becomeMain()
            }
        }) {
        case .success(let answer?) where answer != .success && !answer.isAbsent: AutomationError(answer, process: activation.pid, call: .action)
        case .success: nil
        case .failure(let failure): failure
        }
    }

    static func withActivation<Value>(
        _ activation: WindowActivation?, connection: ServerConnection,
        onActivated: (WindowActivation, Bool) async throws(AutomationError) -> AutomationError? = { activation, _ in promote(activation) }, _ body: () async throws(AutomationError) -> Value
    ) async throws(AutomationError) -> (value: Result<Value, AutomationError>, promoted: AutomationError?, closed: AutomationError?) {
        let opened: WindowActivation? = try activation.flatMap { activation throws(AutomationError) in
            (try ProcessSerial.frontPID.map { front in front == activation.pid } ?? (NSRunningApplication(processIdentifier: activation.pid)?.isActive == true)) ? nil : activation
        }
        let activateWindow = { @Sendable (activation: WindowActivation, active: Bool) -> AutomationError? in
            switch Result(catching: { () throws(WindowServerError) in try activation.serial.postWindowActivation(windowID: activation.window, receiver: activation.pid, active: active) }) {
            case .success: nil
            case .failure(let failure): AutomationError(failure)
            }
        }
        let watchedPIDs: [pid_t] = activation.map { activation in activation.pid == activation.receiver ? [activation.pid] : [activation.pid, activation.receiver] } ?? []
        let transients = { Set(watchedPIDs.flatMap { pid in connection.transientWindows(of: pid) }) }
        let beforeTransient: Set<CGWindowID>? = opened.map { _ in transients() }
        try AutomationError.checkCancellation()
        switch opened.flatMap({ activation in activateWindow(activation, true).map { error in (activation, error) } }) {
        case (let activation, let error)?: throw .init(.attempts([AutomationError(.unansweredMayHaveRun), error] + [activateWindow(activation, false)].compactMap(\.self)))
        case nil: ()
        }
        let promoted: Result<AutomationError?, AutomationError> = await Result { () async throws(AutomationError) in
            switch activation {
            case let activation?: try await onActivated(activation, opened != nil)
            case nil: nil
            }
        }
        let value: Result<Value, AutomationError> = await Result { () async throws(AutomationError) in
            switch promoted {
            case .failure(let failure): throw failure
            case .success:
                try AutomationError.checkCancellation()
                return try await body()
            }
        }
        let closed: AutomationError? = opened.flatMap { activation in
            switch activation.process.hasExited {
            case true: nil
            case false:
                switch Result(catching: { () throws(AutomationError) in try ProcessSerial.frontPID }) {
                case .failure(let failure): failure
                case .success(activation.pid?): nil
                case .success: beforeTransient.map { before in !transients().isSubset(of: before) } == true ? nil : activateWindow(activation, false)
                }
            }
        }
        return (value, promoted[case: \.success].flatMap(\.self), closed)
    }

    // --- [DELIVERY]

    func post<Proof: Sendable>(
        _ input: consuming sending Input.Timeline, for process: pid_t, connection: ServerConnection, clock: some Clock<Duration>, landing: (owner: pid_t, frame: CGRect, tolerance: CGFloat)? = nil,
        onActivated: (WindowActivation, Bool) async throws(AutomationError) -> AutomationError? = { activation, _ in Self.promote(activation) },
        beforeKeyboard: () async throws(AutomationError) -> Void = {}, matching verify: @escaping @Sendable ((userData: ClosedRange<Int64>, stateID: Int64)?) async throws(AutomationError) -> Proof,
        onReleased: (Input.Control) -> Void = { _ in }, onPosted: (Release?) -> Void = { _ in }
    ) async throws(AutomationError) -> (proof: Result<Proof, AutomationError>, posted: Int, restored: AutomationError?) {
        let failure = { @Sendable (reason: AutomationError.Reason) in AutomationError(reason) }
        let (source, timeline, dwell) = (input.source, input.events, input.dwellAfterLastEvent)
        func conflict(_ transition: Input.Transition?) -> AutomationError? {
            switch transition {
            case .press(.button(let button, _)) where Self.buttons.contains(where: connection.holdsHardwareButton) || (!Self.buttons.contains(button) && connection.holdsHardwareButton(button)):
                failure(.hardwareButtonHeld)
            case .press, .update, .release, nil: nil
            }
        }
        switch timeline.firstNonNil({ conflict($0.transition) }) {
        case let error?: throw error
        case nil: ()
        }
        let sourceState = source.sourceStateID
        let stateID = Int64(sourceState.rawValue)
        let capacity = timeline.count * 2 + 1
        let base = Self.issued.wrappingAdd(Int64(capacity), ordering: .relaxed).oldValue
        let id = { @Sendable (index: Int) in base + Int64(index) + 1 }
        let pointed = timeline.firstIndex { sample in !Self.keyed.contains(sample.event.type) }
        let keyboard = timeline.firstIndex { sample in Self.keyed.contains(sample.event.type) }
        let points = timeline.filter { sample in !Self.keyed.contains(sample.event.type) }.map(\.event.location)
        let target =
            switch self {
            case .window(let number): try Self.aimed(window: number, host: process, focusing: false, pointing: points, landing: landing, authenticating: keyboard, connection: connection)
            case .focused(let number): try Self.aimed(window: number, host: process, focusing: true, pointing: points, landing: landing, authenticating: keyboard, connection: connection)
            }
        let receiving = target.process
        let receiver = receiving.pid
        let deliver = { @Sendable (event: CGEvent, stamp: Int64) -> Result<Void, AutomationError> in
            event.timestamp = DispatchTime.now().uptimeNanoseconds
            event.setIntegerValueField(.eventSourceUserData, value: stamp)
            let positioned = Self.keyed.contains(event.type) ? nil : CGPoint(x: event.location.x - target.window.frame.minX, y: event.location.y - target.window.frame.minY)
            _ = positioned.map { location in ServerConnection.setEventWindowLocation(event, location) }
            target.window.stamps.forEach { stamp in event.setIntegerValueField(stamp.field, value: stamp.value) }
            return switch (receiving.hasExited, target.version) {
            case (true, _): .failure(failure(.system(.noSuchProcess)))
            case (false, let version?) where !connection.authenticateEvent(event, pid: receiver, version: version): .failure(failure(.refused))
            case (false, _): .success(connection.post(event, to: receiver))
            }
        }
        let lead = pointed.flatMap { index -> CGEvent? in
            let opening = timeline[index]
            return switch (opening.event.type, opening.transition) {
            case (_, .press(.button)), (_, .press(.pen)), (.scrollWheel, .press(.wheel)), (.scrollWheel, nil):
                CGEvent(mouseEventSource: source, mouseType: .mouseMoved, mouseCursorPosition: opening.event.location, mouseButton: .left).map { move in
                    move.flags = opening.event.flags.union(.maskNonCoalesced)
                    return move
                }
            default: nil
            }
        }
        let activated = try await Self.withActivation(target.activation, connection: connection, onActivated: onActivated) {
            () async throws(AutomationError) -> (proof: Result<Proof, AutomationError>, posted: Int, extra: [AutomationError?]) in
            var delivery = DeliveryState(start: clock.now)
            do throws(AutomationError) {
                try await timeline.indexed().async.forEach { index, sample async throws(AutomationError) in
                    try await Self.pace(clock, until: delivery.start.advanced(by: sample.offset))
                    try AutomationError.checkCancellation()
                    switch keyboard {
                    case .some(index):
                        try await beforeKeyboard()
                        try AutomationError.checkCancellation()
                        delivery.start = clock.now.advanced(by: .zero - sample.offset)
                    case .some, nil: ()
                    }
                    switch conflict(sample.transition) {
                    case let error?: throw error
                    case nil: ()
                    }
                    let leadEvent = index == pointed ? lead : nil
                    switch leadEvent {
                    case let lead?:
                        try deliver(lead, id(capacity - 1)).get()
                        delivery.led = true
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
                    delivery.sent += 1
                }
                try AutomationError.checkCancellation()
                try await Self.pace(clock, until: clock.now.advanced(by: dwell))
            } catch { delivery.stopped = error }
            let (sent, led, stopped, pending) = (delivery.sent, delivery.led, delivery.stopped, delivery.pending)
            let last = sent > 0 ? id(sent - 1) : nil
            let flags = timeline.prefix(sent).last?.event.flags ?? []
            let releasingFlags = pending.keys.reversed().lazy.reductions(flags) { flags, control in flags.subtracting(control.modifier) }.dropFirst()
            let terminals = zip(pending.reversed(), releasingFlags).enumerated().compactMap { index, pair -> Release.Terminal? in
                let (held, flags) = pair
                return held.key.release(from: held.value, source: source, flags: flags)?.data.map { data in Release.Terminal(control: held.key, id: id(timeline.count + index), data: data as Data) }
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
            return (proof, sent + (led ? 1 : 0), (incomplete + (restoredInput?.errors ?? [])).map(Optional.some))
        }
        let (proof, posted, extra): (Result<Proof, AutomationError>, Int, [AutomationError?]) =
            switch activated.value {
            case .success(let outcome): outcome
            case .failure(let failure): (.failure(failure), 0, [])
            }
        let restored = AutomationError.joined([activated.promoted, activated.closed] + extra)
        switch (posted, activated.closed, proof) {
        case (0, nil, .failure(let failure)): throw AutomationError.joined([failure, restored]) ?? failure
        default: return (proof, posted, restored)
        }
    }

    // --- [RESOLUTION]

    private static func pace<Pacing: Clock<Duration>>(_ clock: Pacing, until deadline: Pacing.Instant) async throws(AutomationError) {
        switch clock.now.duration(to: deadline) {
        case ...Duration.zero: ()
        default: try await AutomationError.catching(as: { (_: any Error) in .cancelled }, { try await clock.sleep(until: deadline, tolerance: .zero) })
        }
    }

    private static func aimed(
        window number: CGWindowID, host: pid_t, focusing: Bool, pointing points: [CGPoint], landing: (owner: pid_t, frame: CGRect, tolerance: CGFloat)?, authenticating keyboard: Int?,
        connection: ServerConnection
    ) throws(AutomationError) -> Target {
        let described: WindowRecord =
            switch connection.window(id: number, reading: []) {
            case let described?: described
            case nil: throw .init(.absent)
            }
        let drift = landing.map { landing in
            let (actual, expected) = (described.bounds, landing.frame)
            return max(abs(actual.minX - expected.minX), abs(actual.minY - expected.minY), abs(actual.maxX - expected.maxX), abs(actual.maxY - expected.maxY))
        }
        switch (landing, drift) {
        case (let landing?, let drift?) where described.ownerPID != landing.owner || !(drift <= landing.tolerance): throw .init(.notOpen(nearest: nil))
        default: ()
        }
        switch points.allSatisfy({ point in described.bounds.contains(point) }) {
        case true: ()
        case false: throw .init(.outsideWindow)
        }
        let receiver = described.ownerPID
        let serial = ProcessSerial.of(receiver)
        let unserved = AutomationError(.absent)
        let direct: UInt32? = try (described.ownerConnection != 0 ? described.ownerConnection : nil).flatMap { owner throws(AutomationError) in
            try AutomationError.catching(as: AutomationError.Reason.init) { () throws(WindowServerError) in try connection.connectionIdentity(of: owner) }.flatMap { identity in
                identity.process == receiver ? identity.version : nil
            }
        }
        let owned: UInt32? = try (direct == nil ? serial : nil).flatMap { serial throws(AutomationError) in
            try AutomationError.catching(as: AutomationError.Reason.init) { () throws(WindowServerError) in try serial.owner()?.version }
        }
        let scanned: UInt32? = try (direct == nil && owned == nil ? connection.windows(reading: []).first { row in row.ownerPID == receiver && row.ownerConnection != 0 }?.ownerConnection : nil)
            .flatMap { owner throws(AutomationError) in
                try AutomationError.catching(as: AutomationError.Reason.init) { () throws(WindowServerError) in try connection.connectionIdentity(of: owner) }.flatMap { identity in
                    identity.process == receiver ? identity.version : nil
                }
            }
        let version = direct ?? owned ?? scanned
        switch (keyboard, version) {
        case (.some, nil): throw unserved
        case (nil, _), (.some, .some): ()
        }
        let process = try AutomationError.catching(as: AutomationError.Reason.system) { () throws(Errno) in try ProcessInstance(of: receiver) }
        let field: CGEventField =
            switch CGEventField.windowNumber {
            case let field?: field
            case nil: throw unserved
            }
        let activation: WindowActivation? =
            switch (focusing, described.isTransientSurface) {
            case (false, _), (true, true): nil
            case (true, false): try Self.activation(for: described, receiving: process, host: host, connection: connection, windowRecords: [])
            }
        return Target(
            process: process,
            window: (
                described.id, described.bounds,
                [
                    (.eventTargetUnixProcessID, Int64(receiver)), (field, Int64(described.id)), (.mouseEventWindowUnderMousePointer, Int64(described.id)),
                    (.mouseEventWindowUnderMousePointerThatCanHandleThisEvent, Int64(described.id))
                ]
            ), version: version, activation: activation)
    }
}

extension ProcessSerial {
    static var frontPID: pid_t? { get throws(AutomationError) { try AutomationError.catching(as: AutomationError.Reason.init, frontProcess) } }

    func bringForward(showing window: CGWindowID?, options: FrontOptions = [.allWindows, .causedByUser]) throws(WindowServerError) {
        switch window {
        case let id?: try focusKeyWindow(id, options: options)
        case nil: try setFront(options: options)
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
