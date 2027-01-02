internal import Algorithms
@unsafe @preconcurrency internal import ApplicationServices.HIServices
internal import AsyncAlgorithms
internal import CasePathsCore
internal import Concurrency
@unsafe @preconcurrency public import CoreGraphics
internal import Darwin
internal import Desktop
internal import Encoding
internal import IdentifiedCollections
internal import MacOSSPI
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
            case (_, _): []
            }
        }
    }

    case accessibility
    case window(number: CGWindowID)
    case focused(number: CGWindowID)

    var destination: (kind: Kind, number: CGWindowID?) {
        switch self {
        case .accessibility: (.accessibility, nil)
        case .window(let number): (.window, number)
        case .focused(let number): (.focused, number)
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

        fileprivate func deactivate(on host: Host) throws(AutomationError) {
            try host.requireCurrent(window, of: process)
            try host.activate(self, false)
        }
    }

    struct Host: Sendable {
        var window: @Sendable (CGWindowID) throws(AutomationError) -> WindowRecord?
        var windows: @Sendable () throws(AutomationError) -> IdentifiedArrayOf<WindowRecord>
        var front: @Sendable () throws(AutomationError) -> pid_t?
        var hasExited: @Sendable (ProcessInstance) -> Bool
        var eventVersion: @Sendable (WindowRecord, Bool) throws(WindowServerError) -> UInt32?
        var isHoldingButton: @Sendable () -> Bool
        var activate: @Sendable (WindowActivation, Bool) throws(AutomationError) -> Void
        var post: @Sendable (CGEvent, WindowRecord, UInt32?) throws(WindowServerError) -> Void
        var requireAwake: @Sendable () async throws(AutomationError) -> Void

        init(_ connection: ServerConnection, clock: some Clock<Duration> = SuspendingClock()) {
            window = { id throws(AutomationError) in try AutomationError.catching { try connection.window(id: id, reading: []) } }
            windows = { () throws(AutomationError) in try AutomationError.catching { try connection.windows(reading: []) } }
            front = { () throws(AutomationError) in try ProcessSerial.frontPID }
            hasExited = \.hasExited
            eventVersion = connection.eventVersion(for:typing:)
            isHoldingButton = { MouseButton.quartzButtons.lazy.compactMap(\.cgMouseButton).contains(where: connection.holdsHardwareButton) }
            activate = { target, isActive throws(AutomationError) in
                try AutomationError.catching { try target.serial.postWindowActivation(windowID: target.window.id, receiver: target.pid, active: isActive) }
            }
            post = connection.post(_:to:version:)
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
        private let deliver: @Sendable (CGEvent) throws(AutomationError) -> Void

        fileprivate init(_ owed: consuming sending PendingReleases?, delivering deliver: @escaping @Sendable (CGEvent) throws(AutomationError) -> Void) {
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
            return taken?.drain(delivering: deliver) ?? []
        }
    }

    fileprivate struct Target: Sendable {
        let process: ProcessInstance
        let window: WindowRecord
        let version: UInt32?
    }

    private static let issued = Atomic<Int64>(0)

    // --- [FOREGROUND]

    static func activation(for window: WindowRecord, receiving receiver: pid_t, host: ProcessInstance) throws(AutomationError) -> WindowActivation {
        let process: ProcessInstance =
            switch window.ownerPID {
            case host.pid: host
            case receiver: try AutomationError.catching { try ProcessInstance(of: receiver) }
            default: throw .notOpen(nearest: nil)
            }
        try AutomationError.require(!process.hasExited, .system(.noSuchProcess))
        let serial = try AutomationError.require(ProcessSerial.of(process.pid), or: .system(.noSuchProcess))
        return WindowActivation(process: process, serial: serial, window: window, receiver: receiver)
    }

    static func withActivation<Value>(
        _ activation: WindowActivation?, on host: Host,
        onActivated: (WindowActivation, (@Sendable (WindowActivation, Bool) throws(AutomationError) -> Void)?) async throws(AutomationError) -> Void = { _, _ in },
        _ body: () async throws(AutomationError) -> Value
    ) async throws(AutomationError) -> (value: Result<Value, AutomationError>, closed: AutomationError?) {
        try AutomationError.checkCancellation()
        let target: WindowActivation
        switch activation {
        case nil: return (await Result(catching: body), nil)
        case let active?: target = active
        }
        func backgroundTransients() throws(AutomationError) -> Set<CGWindowID>? { try host.front() == target.pid ? nil : host.windows().transients(of: target.pid, target.receiver) }
        let previous = try backgroundTransients()
        try host.requireCurrent(target.window, of: target.process)
        try AutomationError.checkCancellation()
        let activate = previous.map { _ in host.activate }
        func close() -> AutomationError? {
            withTaskCancellationShield {
                AutomationError.failure { () throws(AutomationError) in
                    let closing = try previous.flatMap { prior throws(AutomationError) -> WindowActivation? in
                        let remaining = try host.hasExited(target.process) ? nil : backgroundTransients()
                        return remaining?.isSubset(of: prior) == true ? target : nil
                    }
                    try closing?.deactivate(on: host)
                }
            }
        }
        do throws(AutomationError) { try activate?(target, true) } catch { throw AutomationError.unansweredMayHaveRun.adding([error, close()]) }
        let value = await Result { () async throws(AutomationError) -> Value in
            try await onActivated(target, previous == nil ? host.activate : nil)
            try AutomationError.checkCancellation()
            return try await body()
        }
        return (value, close())
    }

    // --- [DELIVERY]

    func post<Proof: Sendable>(
        _ input: consuming sending InputTimeline, for process: pid_t, on host: Host, clock: some Clock<Duration>, expected: (window: WindowRecord, process: ProcessInstance)? = nil,
        ending original: Release? = nil, besides held: [(code: CGKeyCode, window: CGWindowID, receiver: ProcessInstance)] = [], activation: WindowActivation? = nil,
        windowHit: (owner: pid_t, frame: CGRect, tolerance: CGFloat)? = nil,
        onActivated: (WindowActivation, (@Sendable (WindowActivation, Bool) throws(AutomationError) -> Void)?) async throws(AutomationError) -> Void = { _, _ in },
        beforePrimaryInput: () async throws(AutomationError) -> Void = {}, beforeStroke: () async throws(AutomationError) -> Void = {},
        matching verify: ((userData: ClosedRange<Int64>, stateID: Int64)?) async throws(AutomationError) -> Proof, onPosted: (Release?, WindowRecord, ProcessInstance) -> Void = { _, _, _ in }
    ) async throws(AutomationError) -> (proof: Result<Proof, AutomationError>, posted: Int, restored: AutomationError?) {
        let (timeline, dwell, isHolding, source) = (input.events, input.dwellAfterLastEvent, !input.partials.isEmpty, input.owed.source)
        var owed: PendingReleases? = input.owed
        let pointers = timeline.indices.lazy.filter { timeline[$0].transition?.control.code == nil }
        let pointed = pointers.first
        let keyboard = timeline.firstIndex { $0.transition?.control.code != nil }
        let primary = keyboard ?? timeline.startIndex
        var posted = 0
        let ran = await Result { () async throws(AutomationError) in
            try AutomationError.checkCancellation()
            try AutomationError.require(!timeline.contains { $0.transition?.pressesButton == true } || !host.isHoldingButton(), .hardwareButtonHeld)
            let target = try target(matching: expected, pointing: pointers.map { timeline[$0].event.location }, windowHit: windowHit, isTyping: keyboard != nil, isHolding: isHolding, on: host)
            let codes = Set(held.lazy.filter { key in key.window == target.window.id && key.receiver == target.process }.map(\.code))
            try AutomationError.require(codes.isEmpty || codes.isDisjoint(with: timeline.lazy.compactMap(\.transition?.control.code)), .refused)
            let isRouted = activation.map { $0.receiver == target.process.pid && ($0.pid == process || $0.pid == target.process.pid) } != false
            try AutomationError.require(isRouted, .notOpen(nearest: nil))
            let release = { @Sendable (event: CGEvent) throws(AutomationError) in try target.deliver(event, stamped: Self.issued.wrappingAdd(1, ordering: .relaxed).newValue, holding: false, on: host)
            }
            let lead = try pointed.flatMap { index throws(AutomationError) in try Self.lead(into: timeline[index], from: source) }
            let capacity = Int64(timeline.count + (lead == nil ? 0 : 1))
            let first = Self.issued.wrappingAdd(capacity, ordering: .relaxed).oldValue + 1
            return try await Self.withActivation(activation, on: host, onActivated: onActivated) {
                () async throws(AutomationError) -> (proof: Result<Proof, AutomationError>, restored: [AutomationError]) in
                var start = clock.now
                func send(_ event: CGEvent, _ transition: InputTimeline.Transition? = nil) throws(AutomationError) {
                    try AutomationError.checkCancellation()
                    try AutomationError.require(transition?.pressesButton != true || !host.isHoldingButton(), .hardwareButtonHeld)
                    let stamp = first + Int64(posted)
                    try owed?.post(event, transition: transition) { event throws(AutomationError) in
                        try target.deliver(event, stamped: stamp, holding: pointed != nil && transition?.phase != .release, on: host)
                        posted += 1
                    }
                }
                do throws(AutomationError) {
                    try await timeline.indexed().async.forEach { index, sample async throws(AutomationError) in
                        try await Self.pace(clock, until: start.advanced(by: sample.offset))
                        try AutomationError.checkCancellation()
                        start = try await Self.prepare(sample, primary: index == primary, at: start, clock: clock, beforePrimaryInput: beforePrimaryInput, beforeStroke: beforeStroke)
                        let awake = sample.offset > .zero && sample.transition?.phase != .release ? host.requireAwake : nil
                        try await awake?()
                        let opening = index == pointed ? lead : nil
                        let events = (opening.map { [InputTimeline.TimedEvent(offset: sample.offset, event: $0, transition: nil)] } ?? []) + [sample]
                        try events.forEach { event throws(AutomationError) in try send(event.event, event.transition) }
                    }
                    try AutomationError.checkCancellation()
                    try await Self.pace(clock, until: clock.now.advanced(by: dwell))
                    try AutomationError.checkCancellation()
                } catch { return (.failure(error), posted == 0 ? [] : owed?.drain(delivering: release) ?? []) }
                let leftover = isHolding ? [] : owed?.drain(delivering: release) ?? []
                onPosted(owed?.isEmpty == false ? Release(owed.take(), delivering: release) : nil, target.window, target.process)
                let proving = (0..<posted).last.map { (userData: first...(first + Int64($0)), stateID: Int64(source.sourceStateID.rawValue)) }
                return (await Result { () async throws(AutomationError) -> Proof in try await verify(proving) }, leftover)
            }
        }
        let unposted = posted == 0 ? owed.take() : nil
        original?.restore(unposted)
        let activated = try ran.get()
        let restored = AutomationError([activated.closed] + (activated.value.success?.restored ?? []))
        let proof = activated.value.flatMap(\.proof)
        switch (posted, proof) {
        case (0, .failure(let failure)): throw failure.adding([restored])
        case (_, .success), (_, .failure): return (proof, posted, restored)
        }
    }

    private static func prepare<C: Clock<Duration>>(
        _ sample: InputTimeline.TimedEvent, primary: Bool, at start: C.Instant, clock: C, beforePrimaryInput: () async throws(AutomationError) -> Void,
        beforeStroke: () async throws(AutomationError) -> Void
    ) async throws(AutomationError) -> C.Instant {
        switch (primary, sample.transition?.phase, sample.transition?.control) {
        case (true, _, _):
            try await beforePrimaryInput()
            return clock.now.advanced(by: .zero - sample.offset)
        case (false, .press?, .key?), (false, .update?, .key?):
            try await beforeStroke()
            return start
        case (false, _, _): return start
        }
    }

    private static func lead(into opening: InputTimeline.TimedEvent, from source: CGEventSource) throws(AutomationError) -> CGEvent? {
        switch (opening.event.type, opening.transition?.phase, opening.transition?.control) {
        case (_, .press?, .button?), (_, .press?, .pen?), (.scrollWheel, .press?, .wheel?), (.scrollWheel, nil, _):
            let move = try AutomationError.require(CGEvent(mouseEventSource: source, mouseType: .mouseMoved, mouseCursorPosition: opening.event.location, mouseButton: .left), or: .refused)
            move.flags = opening.event.flags.union(.maskNonCoalesced)
            return move
        default: return nil
        }
    }

    static func pace<Pacing: Clock<Duration>>(_ clock: Pacing, until deadline: Pacing.Instant, tolerance: Duration = .zero) async throws(AutomationError) {
        let pending = deadline > clock.now ? clock.sleep(until:tolerance:) : nil
        _ = try await AutomationError.catching { try await pending?(deadline, tolerance) }
    }

    private func target(
        matching expected: (window: WindowRecord, process: ProcessInstance)?, pointing points: some Collection<CGPoint>, windowHit: (owner: pid_t, frame: CGRect, tolerance: CGFloat)?, isTyping: Bool,
        isHolding: Bool, on host: Host
    ) throws(AutomationError) -> Target {
        let number = try AutomationError.require(destination.number, or: .refused)
        let described = try AutomationError.require(host.window(number), or: .absent)
        let isExpected =
            expected.map { $0.window.sameOwner(as: described) && $0.process.pid == described.ownerPID && (points.isEmpty || windowHit != nil || $0.window.bounds == described.bounds) } != false
        let matchesHit = windowHit.map { described.ownerPID == $0.owner && described.bounds.edgesMatch($0.frame, within: $0.tolerance) } != false
        try AutomationError.require(isExpected && matchesHit && (!isHolding || described.ownerConnection != 0), .notOpen(nearest: nil))
        try AutomationError.require(points.allSatisfy(described.bounds.contains), .outsideWindow)
        let receiver = described.ownerPID
        let process =
            switch expected {
            case let expected?: expected.process
            case nil: try AutomationError.catching { try ProcessInstance(of: receiver) }
            }
        try AutomationError.require(!host.hasExited(process), .system(.noSuchProcess))
        let version = try AutomationError.catching { try host.eventVersion(described, isTyping) }
        return Target(process: process, window: described, version: version)
    }
}

extension InputRoute.Target {
    fileprivate func deliver(_ event: CGEvent, stamped stamp: Int64, holding bounds: Bool, on host: InputRoute.Host) throws(AutomationError) {
        try host.requireCurrent(window, of: process, holding: bounds)
        event.timestamp = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
        event.setIntegerValueField(.eventSourceUserData, value: stamp)
        try AutomationError.catching { try host.post(event, window, version) }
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

extension ServerConnection { func transientWindows(of process: pid_t) throws(AutomationError) -> Set<CGWindowID> { try AutomationError.catching { try windows(reading: []) }.transients(of: process) } }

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
