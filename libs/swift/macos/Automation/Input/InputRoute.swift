internal import Algorithms
internal import AppKit
@unsafe @preconcurrency internal import ApplicationServices.HIServices
internal import AsyncAlgorithms
internal import CasePathsCore
internal import Concurrency
public import CoreGraphics
internal import Desktop
internal import Dispatch
internal import Encoding
internal import Foundation
internal import IdentifiedCollections
internal import Keyboard
internal import OrderedCollections
internal import Processes
internal import Synchronization
internal import System
internal import WindowServer

// --- [TYPES] ---------------------------------------------------------------------------

@TaggedEncodable public enum InputRoute: Hashable, Sendable {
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

    case accessibility
    case window(number: CGWindowID)
    case focused(number: CGWindowID)

    var kind: Kind {
        switch self {
        case .accessibility: .accessibility
        case .window: .window
        case .focused: .focused
        }
    }

    var number: CGWindowID? {
        switch self {
        case .accessibility: nil
        case .window(let number), .focused(let number): number
        }
    }
}

extension InputRoute {
    struct WindowActivation: Sendable {
        let process: ProcessInstance
        let serial: ProcessSerial
        let window: CGWindowID
        let receiver: pid_t

        var pid: pid_t { process.pid }
    }

    private struct Target: Sendable {
        let process: ProcessInstance
        let window: WindowRecord
        let stamps: [(field: CGEventField, value: Int64)]
        let version: UInt32?
        let activation: WindowActivation?
    }

    private struct DeliveryState<Instant: InstantProtocol> {
        var start: Instant
        var sent = 0
        var led = false
        var pending: OrderedDictionary<InputTimeline.Control, CGEvent> = [:]
        var stopped: AutomationError?
    }

    final class Release: Sendable {
        fileprivate struct Terminal: Sendable {
            let control: InputTimeline.Control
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
            modifiers = Set(Modifier.allCases.filter { modifier in terminals.contains { $0.control.modifier.contains(modifier.key.flag) } })
            self.terminals = Mutex(terminals)
            self.deliver = deliver
        }

        func discard(_ control: InputTimeline.Control) -> Bool {
            terminals.withLock { held in
                let count = held.count
                held.removeAll { $0.control == control }
                return held.count != count
            }
        }

        func post() -> [AutomationError] {
            let pending: [Terminal] = terminals.withLock { held in exchange(&held, with: []) }
            return withTaskCancellationShield {
                pending.compactMap { terminal -> AutomationError? in
                    let result: Result<Void, AutomationError> =
                        CGEvent(withDataAllocator: nil, data: terminal.data as CFData).map { deliver($0, terminal.id) } ?? .failure(.refused)
                    return switch result {
                    case .success: nil
                    case .failure(let error): error
                    }
                }
            }
        }
    }

    private static let issued = Atomic<Int64>(0)
    private static let keyed: Set<CGEventType> = [.keyDown, .keyUp, .flagsChanged]
    private static let buttons: [CGMouseButton] = [.left, .right, .center]

    // --- [ACTIVATION]

    static func activation(
        for described: WindowRecord, receiving: ProcessInstance?, host: pid_t, connection: ServerConnection, windowRecords: IdentifiedArrayOf<WindowRecord>
    ) throws(AutomationError) -> WindowActivation {
        let receiver = described.ownerPID
        switch ProcessSerial.of(receiver) {
        case let serial?:
            let process: ProcessInstance =
                switch receiving {
                case let process?: process
                case nil: try AutomationError.catching { try ProcessInstance(of: receiver) }
                }
            return WindowActivation(process: process, serial: serial, window: described.id, receiver: receiver)
        case nil:
            let hostSerial: ProcessSerial =
                switch ProcessSerial.of(host) {
                case let serial?: serial
                case nil: throw AutomationError.absent
                }
            let hostProcess = try AutomationError.catching { try ProcessInstance(of: host) }
            let rows = try windowRecords.isEmpty ? AutomationError.catching { try connection.windows(reading: []) } : windowRecords
            let hostWindow: CGWindowID =
                described.parentID.flatMap { parent in rows[id: parent].flatMap { row in row.ownerPID == host ? row.id : nil } } ?? rows.first { row in
                    row.ownerPID == host && row.isVisible && row.bounds == described.bounds
                }?.id ?? rows.first { row in row.ownerPID == host && row.isVisible && row.bounds.contains(CGPoint(x: described.bounds.midX, y: described.bounds.midY)) }?.id ?? described.id
            return WindowActivation(process: hostProcess, serial: hostSerial, window: hostWindow, receiver: receiver)
        }
    }

    static func withActivation<Value>(
        _ activation: WindowActivation?, connection: ServerConnection, onActivated: (WindowActivation, Bool) async throws(AutomationError) -> Void = { _, _ in },
        _ body: () async throws(AutomationError) -> Value
    ) async throws(AutomationError) -> (value: Result<Value, AutomationError>, closed: AutomationError?) {
        let opened: WindowActivation? = try activation.flatMap { activation throws(AutomationError) in
            (try ProcessSerial.frontPID.map { front in front == activation.pid } ?? (NSRunningApplication(processIdentifier: activation.pid)?.isActive == true)) ? nil : activation
        }
        let activateWindow = { @Sendable (activation: WindowActivation, active: Bool) -> AutomationError? in
            switch Result(catching: { () throws(WindowServerError) in try activation.serial.postWindowActivation(windowID: activation.window, receiver: activation.pid, active: active) }) {
            case .success: nil
            case .failure(let failure): AutomationError(failure)
            }
        }
        let transients = { (activation: WindowActivation) throws(AutomationError) in
            try AutomationError.catching { try connection.windows(reading: []).transients(of: activation.pid, activation.receiver) }
        }
        let beforeTransient = opened.map { activation in Result { () throws(AutomationError) in try transients(activation) } }
        try AutomationError.checkCancellation()
        switch opened.flatMap({ activation in activateWindow(activation, true).map { error in (activation, error) } }) {
        case (let activation, let error)?: throw AutomationError.unansweredMayHaveRun.adding([error, activateWindow(activation, false)])
        case nil: ()
        }
        let value = await Result { () async throws(AutomationError) -> Value in
            switch activation {
            case let activation?: try await onActivated(activation, opened != nil)
            case nil: break
            }
            try AutomationError.checkCancellation()
            return try await body()
        }
        let closed: AutomationError? = opened.flatMap { activation in
            switch activation.process.hasExited {
            case true: nil
            case false:
                switch Result(catching: { () throws(AutomationError) in try ProcessSerial.frontPID }) {
                case .failure(let failure): failure
                case .success(activation.pid?): nil
                case .success:
                    switch Result(catching: { () throws(AutomationError) in
                        let before = try beforeTransient?.get() ?? []
                        return try transients(activation).isSubset(of: before)
                    }) {
                    case .success(true): activateWindow(activation, false)
                    case .success(false): nil
                    case .failure(let failure): failure
                    }
                }
            }
        }
        return (value, closed)
    }

    // --- [DELIVERY]

    func post<Proof: Sendable>(
        _ input: consuming sending InputTimeline, for process: pid_t, connection: ServerConnection, clock: some Clock<Duration>, expected: (window: WindowRecord, process: ProcessInstance)? = nil,
        landing: (owner: pid_t, frame: CGRect, tolerance: CGFloat)? = nil,
        onActivated: (WindowActivation, Bool) async throws(AutomationError) -> Void = { _, _ in }, beforePrimaryInput: () async throws(AutomationError) -> Void = {},
        beforeStroke: () async throws(AutomationError) -> Void = {}, matching verify: @escaping @Sendable ((userData: ClosedRange<Int64>, stateID: Int64)?) async throws(AutomationError) -> Proof, onReleased: (InputTimeline.Control) -> Void = { _ in },
        onPosted: (Release?) -> Void = { _ in }
    ) async throws(AutomationError) -> (proof: Result<Proof, AutomationError>, posted: Int, restored: AutomationError?) {
        let (source, timeline, dwell) = (input.source, input.events, input.dwellAfterLastEvent)
        func conflict(_ transition: InputTimeline.Transition?) -> AutomationError? {
            switch transition {
            case .press(.button(let button, _)) where Self.buttons.contains(where: connection.holdsHardwareButton) || (!Self.buttons.contains(button) && connection.holdsHardwareButton(button)):
                AutomationError.hardwareButtonHeld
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
        let primary = keyboard ?? timeline.startIndex
        let points = timeline.filter { sample in !Self.keyed.contains(sample.event.type) }.map(\.event.location)
        let target = try aimed(at: expected, host: process, pointing: points, landing: landing, authenticating: keyboard, activating: input.partials.first?.edge != .up, connection: connection)
        let receiving = target.process
        let receiver = receiving.pid
        let deliver = { @Sendable (event: CGEvent, stamp: Int64) -> Result<Void, AutomationError> in
            event.timestamp = DispatchTime.now().uptimeNanoseconds
            event.setIntegerValueField(.eventSourceUserData, value: stamp)
            let positioned = Self.keyed.contains(event.type) ? nil : CGPoint(x: event.location.x - target.window.bounds.minX, y: event.location.y - target.window.bounds.minY)
            _ = positioned.map { location in ServerConnection.setEventWindowLocation(event, location) }
            target.stamps.forEach { stamp in event.setIntegerValueField(stamp.field, value: stamp.value) }
            return switch (receiving.hasExited, target.version) {
            case (true, _): .failure(AutomationError.system(.noSuchProcess))
            case (false, let version?) where !connection.authenticateEvent(event, pid: receiver, version: version): .failure(AutomationError.refused)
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
                    switch (index, sample.transition) {
                    case (primary, _):
                        try await beforePrimaryInput()
                        delivery.start = clock.now.advanced(by: .zero - sample.offset)
                    case (_, .press(.key)), (_, .update(.key)): try await beforeStroke()
                    default: break
                    }
                    switch sample.offset {
                    case .zero: break
                    default: _ = try await LoginSession.require(waking: .zero)
                    }
                    try AutomationError.checkCancellation()
                    let live = try AutomationError.catching { try connection.window(id: target.window.id, reading: []) }
                    switch live {
                    case let window? where target.window.sameOwner(as: window) && (points.isEmpty || target.window.bounds == window.bounds): break
                    default: throw .notOpen(nearest: nil)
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
            let incomplete = terminals.count == pending.count ? [] : [AutomationError.refused]
            let release = terminals.isEmpty ? nil : Release(stateID: sourceState, terminals: terminals, deliver: deliver)
            let restoredInput = stopped.flatMap { _ in release?.post() }
            switch stopped {
            case nil: onPosted(release)
            case .some: ()
            }
            let proving: (userData: ClosedRange<Int64>, stateID: Int64)? = last.map { ($0...$0, stateID) }
            let proof = await Result { () async throws(AutomationError) -> Proof in
                switch stopped {
                case let stopped?: throw stopped
                case nil: try await verify(proving)
                }
            }
            return (proof, sent + (led ? 1 : 0), (incomplete + (restoredInput ?? [])).map(Optional.some))
        }
        let (proof, posted, extra): (Result<Proof, AutomationError>, Int, [AutomationError?]) =
            switch activated.value {
            case .success(let outcome): outcome
            case .failure(let failure): (.failure(failure), 0, [])
            }
        let restored = AutomationError([activated.closed] + extra)
        switch (posted, proof) {
        case (0, .failure(let failure)): throw failure.adding([restored])
        default: return (proof, posted, restored)
        }
    }

    private static func pace<Pacing: Clock<Duration>>(_ clock: Pacing, until deadline: Pacing.Instant) async throws(AutomationError) {
        switch clock.now.duration(to: deadline) {
        case ...Duration.zero: ()
        default: try await AutomationError.catching { try await clock.sleep(until: deadline, tolerance: .zero) }
        }
    }

    private func aimed(
        at expected: (window: WindowRecord, process: ProcessInstance)?, host: pid_t, pointing points: [CGPoint], landing: (owner: pid_t, frame: CGRect, tolerance: CGFloat)?, authenticating keyboard: Int?,
        activating: Bool, connection: ServerConnection
    ) throws(AutomationError) -> Target {
        let number: CGWindowID =
            switch self {
            case .window(let id), .focused(let id): id
            case .accessibility: throw .refused
            }
        let described: WindowRecord =
            switch try AutomationError.catching({ try connection.window(id: number, reading: []) }) {
            case let current? where expected?.window.sameOwner(as: current) == false: throw .notOpen(nearest: nil)
            case let described?: described
            case nil: throw .absent
            }
        switch landing {
        case let landing? where described.ownerPID != landing.owner || !described.bounds.edgesMatch(landing.frame, within: landing.tolerance): throw .notOpen(nearest: nil)
        default: ()
        }
        switch points.allSatisfy({ point in described.bounds.contains(point) }) {
        case true: ()
        case false: throw .outsideWindow
        }
        let receiver = described.ownerPID
        let serial = ProcessSerial.of(receiver)
        let served = { (owner: Int32) throws(AutomationError) -> UInt32? in
            try AutomationError.catching { try connection.connectionIdentity(of: owner) }.flatMap { identity in identity.process == receiver ? identity.version : nil }
        }
        let direct: UInt32? = try (described.ownerConnection != 0 ? described.ownerConnection : nil).flatMap(served)
        let owned: UInt32? = try (direct == nil ? serial : nil).flatMap { serial throws(AutomationError) in try AutomationError.catching { try serial.owner()?.version } }
        let scanned: UInt32? = try
            (direct == nil && owned == nil
            ? AutomationError.catching { try connection.windows(reading: []) }.first { row in row.ownerPID == receiver && row.ownerConnection != 0 }?.ownerConnection : nil).flatMap(served)
        let version = direct ?? owned ?? scanned
        switch (keyboard, version) {
        case (.some, nil): throw .absent
        case (nil, _), (.some, .some): ()
        }
        let process: ProcessInstance =
            switch expected {
            case let expected? where expected.process.hasExited: throw .system(.noSuchProcess)
            case let expected?: expected.process
            case nil: try AutomationError.catching { try ProcessInstance(of: receiver) }
            }
        let field: CGEventField =
            switch CGEventField.windowNumber {
            case let field?: field
            case nil: throw .absent
            }
        let activation: WindowActivation? =
            switch (activating && kind == .focused, described.isTransientSurface) {
            case (false, _), (true, true): nil
            case (true, false): try Self.activation(for: described, receiving: process, host: host, connection: connection, windowRecords: [])
            }
        let stamps: [(CGEventField, Int64)] = [
            (.eventTargetUnixProcessID, Int64(receiver)), (field, Int64(number)), (.mouseEventWindowUnderMousePointer, Int64(number)), (.mouseEventWindowUnderMousePointerThatCanHandleThisEvent, Int64(number))
        ]
        return Target(process: process, window: described, stamps: stamps, version: version, activation: activation)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension CGRect {
    func edgesMatch(_ other: Self, within tolerance: CGFloat) -> Bool { [minX - other.minX, minY - other.minY, maxX - other.maxX, maxY - other.maxY].allSatisfy { abs($0) <= tolerance } }
}

extension ProcessSerial {
    static var frontPID: pid_t? { get throws(AutomationError) { try AutomationError.catching { try frontProcess() } } }

    func bringForward(showing window: CGWindowID?, options: FrontOptions = [.allWindows, .causedByUser]) throws(WindowServerError) {
        switch window {
        case let id?: try focusKeyWindow(id, options: options)
        case nil: try setFront(options: options)
        }
    }
}

extension ServerConnection { func transientWindows(of process: pid_t) -> Set<CGWindowID> { (try? windows(reading: []))?.transients(of: process) ?? [] } }

extension Sequence<WindowRecord> {
    func transients(of processes: pid_t...) -> Set<CGWindowID> {
        let menu = CGWindowLevelForKey(.mainMenuWindow)
        return Set(lazy.filter { record in processes.contains(record.ownerPID) && record.isVisible && record.isTransientSurface && record.level != menu }.map(\.id))
    }

    func popUps(of process: pid_t) -> [CGWindowID] {
        let level = CGWindowLevelForKey(.popUpMenuWindow)
        return filter { record in record.ownerPID == process && record.isVisible && record.level >= level }.map(\.id)
    }
}

extension WindowRecord {
    var isVisible: Bool { isOrderedIn && alpha > 0 && !bounds.isEmpty && tags.isDisjoint(with: [.hidden, .minimized, .desktopPicture]) }

    var isTransientSurface: Bool { !tags.isDisjoint(with: [.hideOnDeactivate, .attachesToMenuBar]) || level >= CGWindowLevelForKey(.popUpMenuWindow) || level == CGWindowLevelForKey(.statusWindow) }

    func isDocumentWindow(of process: pid_t) -> Bool {
        ownerPID == process && isVisible && !isTransientSurface && level >= CGWindowLevelForKey(.normalWindow) && level != CGWindowLevelForKey(.mainMenuWindow)
    }
}
