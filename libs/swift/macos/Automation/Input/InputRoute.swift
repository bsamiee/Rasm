internal import Algorithms
@unsafe @preconcurrency internal import ApplicationServices.HIServices
internal import Concurrency
@unsafe @preconcurrency public import CoreGraphics
internal import Desktop
internal import Dispatch
internal import Encoding
internal import IdentifiedCollections
internal import OrderedCollections
internal import Pointer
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
        let window: WindowRecord
        let receiver: pid_t

        var pid: pid_t { process.pid }
    }

    fileprivate struct Target: Sendable {
        let process: ProcessInstance
        let window: WindowRecord
        let stamps: [(field: CGEventField, value: Int64)]
        let version: UInt32?
    }

    struct Host: Sendable {
        var window: @Sendable (CGWindowID) throws(AutomationError) -> WindowRecord?
        var windows: @Sendable () throws(AutomationError) -> IdentifiedArrayOf<WindowRecord>
        var front: @Sendable () throws(AutomationError) -> pid_t?
        var hasExited: @Sendable (ProcessInstance) -> Bool
        var identity: @Sendable (Int32) throws(AutomationError) -> (process: pid_t, version: UInt32)?
        var owner: @Sendable (pid_t) throws(AutomationError) -> (process: pid_t, version: UInt32)?
        var isHoldingButton: @Sendable (CGMouseButton) -> Bool
        var activate: @Sendable (WindowActivation, Bool) throws(AutomationError) -> Void
        var authenticate: @Sendable (CGEvent, pid_t, UInt32) -> Bool
        var post: @Sendable (CGEvent, pid_t) -> Void
        var requireAwake: @Sendable () async throws(AutomationError) -> Void

        init(_ connection: ServerConnection, clock: some Clock<Duration> = SuspendingClock()) {
            window = { id throws(AutomationError) in try AutomationError.catching { try connection.window(id: id, reading: []) } }
            windows = { () throws(AutomationError) in try AutomationError.catching { try connection.windows(reading: []) } }
            front = { () throws(AutomationError) in try ProcessSerial.frontPID }
            hasExited = \.hasExited
            identity = { owner throws(AutomationError) in try AutomationError.catching { try connection.connectionIdentity(of: owner) } }
            owner = { pid throws(AutomationError) in
                try AutomationError.catching { try ProcessSerial.of(pid)?.owner() }.map { owner in (process: owner.process, version: owner.version) }
            }
            isHoldingButton = connection.holdsHardwareButton
            activate = { target, isActive throws(AutomationError) in
                try AutomationError.catching { try target.serial.postWindowActivation(windowID: target.window.id, receiver: target.pid, active: isActive) }
            }
            authenticate = { event, pid, version in connection.authenticateEvent(event, pid: pid, version: version) }
            post = { event, pid in connection.post(event, to: pid) }
            requireAwake = { () async throws(AutomationError) in _ = try await AutomationError.catching { try await LoginSession.require(waking: .zero, clock: clock) } }
        }

        func requireCurrent(_ window: WindowRecord, of process: ProcessInstance, holding bounds: Bool = false) throws(AutomationError) {
            try AutomationError.require(!hasExited(process), .system(.noSuchProcess))
            let current = try self.window(window.id)
            try AutomationError.require(current.map { window.sameOwner(as: $0) && (!bounds || window.bounds == $0.bounds) } == true, .notOpen(nearest: nil))
        }
    }

    final class Release: Sendable {
        private let owed: Mutex<Disconnected<PendingReleases?>>
        private let deliver: @Sendable (CGEvent, Int64) throws(AutomationError) -> Void

        fileprivate init(_ owed: consuming sending PendingReleases?, delivering deliver: @escaping @Sendable (CGEvent, Int64) throws(AutomationError) -> Void) {
            self.owed = Mutex(Disconnected(owed))
            self.deliver = deliver
        }

        func take() -> sending PendingReleases? { owed.withLock { held in held.exchange(newValue: nil) } }

        func restore(_ taken: consuming sending PendingReleases?) {
            var returned = Disconnected(taken)
            owed.withLock { held in swap(&held, &returned) }
        }

        func post() -> [AutomationError] {
            var taken = take()
            return withTaskCancellationShield { taken?.drain(delivering: deliver) ?? [] }
        }
    }

    private static let issued = Atomic<Int64>(0)
    fileprivate static let keyed: Set<CGEventType> = [.keyDown, .keyUp, .flagsChanged]

    // --- [ACTIVATION]

    static func activation(for window: WindowRecord, receiving receiver: pid_t, host: ProcessInstance) throws(AutomationError) -> WindowActivation {
        let process: ProcessInstance =
            switch window.ownerPID {
            case host.pid: host
            case receiver: try AutomationError.catching { try ProcessInstance(of: receiver) }
            default: throw .notOpen(nearest: nil)
            }
        let serial = try AutomationError.require(process.hasExited ? nil : ProcessSerial.of(process.pid), or: .system(.noSuchProcess))
        return WindowActivation(process: process, serial: serial, window: window, receiver: receiver)
    }

    static func withActivation<Value>(
        _ activation: WindowActivation?, on host: Host, onActivated: (WindowActivation, Bool) async throws(AutomationError) -> Void = { _, _ in },
        _ body: () async throws(AutomationError) -> Value
    ) async throws(AutomationError) -> (value: Result<Value, AutomationError>, closed: AutomationError?) {
        let transients = { (activation: WindowActivation) throws(AutomationError) in try host.windows().transients(of: activation.pid, activation.receiver) }
        let opened = try [activation].compactMap(\.self).filter { target throws(AutomationError) in try host.front() != target.pid }
        let before = opened.map { target in Result { () throws(AutomationError) in try transients(target) } }.first
        try AutomationError.checkCancellation()
        try activation.map { target throws(AutomationError) in try host.requireCurrent(target.window, of: target.process) }
        try opened.forEach { target throws(AutomationError) in
            do throws(AutomationError) { try host.activate(target, true) } catch {
                throw AutomationError.unansweredMayHaveRun.adding([error, AutomationError.failure { () throws(AutomationError) in try host.activate(target, false) }])
            }
        }
        let value = await Result { () async throws(AutomationError) -> Value in
            switch activation {
            case let target?: try await onActivated(target, !opened.isEmpty)
            case nil: ()
            }
            try AutomationError.checkCancellation()
            return try await body()
        }
        let closing = AutomationError.failure { () throws(AutomationError) in
            try opened.filter { target throws(AutomationError) in
                let isBehind = try host.hasExited(target.process) ? false : host.front() != target.pid
                return try isBehind ? transients(target).isSubset(of: before?.get() ?? []) : false
            }.forEach { target throws(AutomationError) in try host.activate(target, false) }
        }
        return (value, closing)
    }

    // --- [DELIVERY]

    func post<Proof: Sendable>(
        _ input: consuming sending InputTimeline, for process: pid_t, on host: Host, clock: some Clock<Duration>, expected: (window: WindowRecord, process: ProcessInstance)? = nil,
        ending original: Release? = nil, besides held: [(code: CGKeyCode, window: CGWindowID, receiver: ProcessInstance)] = [], activation: WindowActivation? = nil,
        landing: (owner: pid_t, frame: CGRect, tolerance: CGFloat)? = nil, onActivated: (WindowActivation, Bool) async throws(AutomationError) -> Void = { _, _ in },
        beforePrimaryInput: () async throws(AutomationError) -> Void = {}, beforeStroke: () async throws(AutomationError) -> Void = {},
        matching verify: ((userData: ClosedRange<Int64>, stateID: Int64)?) async throws(AutomationError) -> Proof, onPosted: (Release?, WindowRecord, ProcessInstance) -> Void = { _, _, _ in }
    ) async throws(AutomationError) -> (proof: Result<Proof, AutomationError>, posted: Int, restored: AutomationError?) {
        let (timeline, dwell, isHolding) = (input.events, input.dwellAfterLastEvent, !input.partials.isEmpty)
        var owed: PendingReleases? = input.owed
        let points = timeline.filter { sample in !Self.keyed.contains(sample.event.type) }.map(\.event.location)
        let base = Self.issued.wrappingAdd(Int64(timeline.count * 2 + 2), ordering: .relaxed).oldValue
        let stamp = { @Sendable (index: Int) in base + Int64(index) + 1 }
        let pointed = timeline.firstIndex { sample in !Self.keyed.contains(sample.event.type) }
        let keyboard = timeline.firstIndex { sample in Self.keyed.contains(sample.event.type) }
        let primary = keyboard ?? timeline.startIndex
        var posted = 0
        let ran = await Result { () async throws(AutomationError) in
            try timeline.forEach { sample throws(AutomationError) in try requireFree(sample.transition, on: host) }
            let target = try aimed(at: expected, pointing: points, landing: landing, isTyping: keyboard != nil, isHolding: isHolding, on: host)
            let codes = Set(held.filter { key in key.window == target.window.id && key.receiver == target.process }.map(\.code))
            try AutomationError.require(!timeline.contains { sample in sample.transition?.control.code.map(codes.contains) == true }, .refused)
            let isRouted = activation.map { $0.receiver == target.process.pid && ($0.pid == process || $0.pid == target.process.pid) } != false
            try AutomationError.require(isRouted, .notOpen(nearest: nil))
            let deliver = { @Sendable (event: CGEvent, stamp: Int64) throws(AutomationError) in try target.deliver(event, stamped: stamp, holding: false, on: host) }
            let source = try AutomationError.require(owed?.source, or: .refused)
            let lead = pointed.flatMap { index in Self.lead(into: timeline[index], from: source) }
            return try await Self.withActivation(activation, on: host, onActivated: onActivated) {
                () async throws(AutomationError) -> (proof: Result<Proof, AutomationError>, restored: [AutomationError]) in
                var start = clock.now
                func send(_ event: CGEvent, _ transition: InputTimeline.Transition? = nil, at index: Int) throws(AutomationError) {
                    try AutomationError.checkCancellation()
                    try requireFree(transition, on: host)
                    let terminal = try owed?.terminal(after: transition, posting: event, stamp: stamp(timeline.count + 1 + index))
                    try target.deliver(event, stamped: stamp(posted), holding: !points.isEmpty && transition?.isRelease != true, on: host)
                    posted += 1
                    owed?.commit(transition, event, owing: terminal)
                }
                func submit(_ index: Int, _ sample: InputTimeline.TimedEvent) async throws(AutomationError) {
                    try await Self.pace(clock, until: start.advanced(by: sample.offset))
                    try AutomationError.checkCancellation()
                    switch (index, sample.transition) {
                    case (primary, _):
                        try await beforePrimaryInput()
                        start = clock.now.advanced(by: .zero - sample.offset)
                    case (_, .press(.key)), (_, .update(.key)): try await beforeStroke()
                    default: ()
                    }
                    switch sample.transition {
                    case .release?: ()
                    case _ where sample.offset > .zero: try await host.requireAwake()
                    default: ()
                    }
                    try (index == pointed ? lead : nil).map { move throws(AutomationError) in try send(move, at: index) }
                    try send(sample.event, sample.transition, at: index)
                }
                var stopped: AutomationError?
                do throws(AutomationError) {
                    for (index, sample) in timeline.indexed() { try await submit(index, sample) }
                    try AutomationError.checkCancellation()
                    try await Self.pace(clock, until: clock.now.advanced(by: dwell))
                    try AutomationError.checkCancellation()
                } catch { stopped = error }
                switch stopped {
                case let error?: return (.failure(error), posted == 0 ? [] : withTaskCancellationShield { owed?.drain(delivering: deliver) ?? [] })
                case nil:
                    let leftover = original == nil ? [] : withTaskCancellationShield { owed?.drain(delivering: deliver) ?? [] }
                    onPosted(owed?.isEmpty == false ? Release(owed.take(), delivering: deliver) : nil, target.window, target.process)
                    let proving = (0..<posted).last.map { (userData: stamp(0)...stamp($0), stateID: Int64(source.sourceStateID.rawValue)) }
                    return (await Result { () async throws(AutomationError) -> Proof in try await verify(proving) }, leftover)
                }
            }
        }
        let unposted = posted == 0 ? owed.take() : nil
        original?.restore(unposted)
        let activated = try ran.get()
        let restored = AutomationError([activated.closed] + ((try? activated.value.get().restored) ?? []))
        let proof = activated.value.flatMap(\.proof)
        switch (posted, proof) {
        case (0, .failure(let failure)): throw failure.adding([restored])
        default: return (proof, posted, restored)
        }
    }

    private func requireFree(_ transition: InputTimeline.Transition?, on host: Host) throws(AutomationError) {
        switch transition {
        case .press(.button(let button))?:
            try AutomationError.require(!OrderedSet([CGMouseButton.left, .right, .center, button.cgMouseButton]).contains(where: host.isHoldingButton), .hardwareButtonHeld)
        case .press?, .update?, .release?, nil: ()
        }
    }

    private static func lead(into opening: InputTimeline.TimedEvent, from source: CGEventSource) -> CGEvent? {
        switch (opening.event.type, opening.transition) {
        case (_, .press(.button)), (_, .press(.pen)), (.scrollWheel, .press(.wheel)), (.scrollWheel, nil):
            CGEvent(mouseEventSource: source, mouseType: .mouseMoved, mouseCursorPosition: opening.event.location, mouseButton: .left).map { move in
                move.flags = opening.event.flags.union(.maskNonCoalesced)
                return move
            }
        default: nil
        }
    }

    private static func pace<Pacing: Clock<Duration>>(_ clock: Pacing, until deadline: Pacing.Instant) async throws(AutomationError) {
        switch clock.now {
        case deadline...: ()
        default: try await AutomationError.catching { try await clock.sleep(until: deadline, tolerance: .zero) }
        }
    }

    private func aimed(
        at expected: (window: WindowRecord, process: ProcessInstance)?, pointing points: [CGPoint], landing: (owner: pid_t, frame: CGRect, tolerance: CGFloat)?, isTyping: Bool, isHolding: Bool,
        on host: Host
    ) throws(AutomationError) -> Target {
        let number = try AutomationError.require(number, or: .refused)
        let described = try AutomationError.require(host.window(number), or: .absent)
        let isExpected = expected.map { $0.window.sameOwner(as: described) && $0.process.pid == described.ownerPID && (points.isEmpty || landing != nil || $0.window.bounds == described.bounds) } != false
        let isLanded = landing.map { described.ownerPID == $0.owner && described.bounds.edgesMatch($0.frame, within: $0.tolerance) } != false
        try AutomationError.require(isExpected && isLanded && (!isHolding || described.ownerConnection != 0), .notOpen(nearest: nil))
        try AutomationError.require(points.allSatisfy(described.bounds.contains), .outsideWindow)
        let receiver = described.ownerPID
        let process: ProcessInstance =
            switch expected {
            case let expected?: expected.process
            case nil: try AutomationError.catching { try ProcessInstance(of: receiver) }
            }
        try AutomationError.require(!host.hasExited(process), .system(.noSuchProcess))
        let served = { (reported: (process: pid_t, version: UInt32)?) throws(AutomationError) -> UInt32? in
            try AutomationError.require(reported.map { $0.process == receiver } != false, .notOpen(nearest: nil))
            return reported?.version
        }
        let direct: UInt32? = try described.ownerConnection == 0 ? nil : served(host.identity(described.ownerConnection))
        let owned: UInt32? =
            switch direct {
            case let direct?: direct
            case nil: try served(host.owner(receiver))
            }
        let version: UInt32? =
            switch owned {
            case let owned?: owned
            case nil:
                try host.windows().first { row in row.ownerPID == receiver && row.ownerConnection != 0 }.flatMap { row throws(AutomationError) -> UInt32? in
                    try served(host.identity(row.ownerConnection))
                }
            }
        try AutomationError.require(!isTyping || version != nil, .absent)
        let field = try AutomationError.require(CGEventField.windowNumber, or: .absent)
        let stamps: [(CGEventField, Int64)] = [
            (.eventTargetUnixProcessID, Int64(receiver)), (field, Int64(number)), (.mouseEventWindowUnderMousePointer, Int64(number)),
            (.mouseEventWindowUnderMousePointerThatCanHandleThisEvent, Int64(number))
        ]
        return Target(process: process, window: described, stamps: stamps, version: version)
    }
}

extension InputRoute.Target {
    fileprivate func deliver(_ event: CGEvent, stamped stamp: Int64, holding bounds: Bool, on host: InputRoute.Host) throws(AutomationError) {
        try host.requireCurrent(window, of: process, holding: bounds)
        event.timestamp = DispatchTime.now().uptimeNanoseconds
        ([(.eventSourceUserData, stamp)] + stamps).forEach { field, value in event.setIntegerValueField(field, value: value) }
        let positioned = InputRoute.keyed.contains(event.type) ? [] : [CGPoint(x: event.location.x - window.bounds.minX, y: event.location.y - window.bounds.minY)]
        positioned.forEach { location in ServerConnection.setEventWindowLocation(event, location) }
        try AutomationError.require(version.map { version in host.authenticate(event, process.pid, version) } != false, .refused)
        host.post(event, process.pid)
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

extension ServerConnection {
    func transientWindows(of process: pid_t) throws(AutomationError) -> Set<CGWindowID> { try AutomationError.catching { try windows(reading: []) }.transients(of: process) }
}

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
