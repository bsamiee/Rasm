import AppKit
import Carbon.HIToolbox
import Concurrency
@unsafe @preconcurrency import CoreFoundation
package import CoreGraphics
package import Encoding
import Logging
import Privacy
import Processes
import SPI.SkyLight
import Synchronization
import Telemetry

// --- [TYPES] ---------------------------------------------------------------------------

package enum InputRoute: CaseTagged, Hashable, Sendable {
    package enum Kind: String, CaseIterable, Codable, Sendable, CustomStringConvertible {
        case accessibility
        case process
        case window
        case focused
        case system

        package var description: String { rawValue }
    }

    case process(receiver: pid_t?)
    case window(number: CGWindowID)
    case focused(number: CGWindowID)
    case system

    var kind: Kind {
        switch self {
            case .process: .process
            case .window: .window
            case .focused: .focused
            case .system: .system
        }
    }

    func fallbacks(window: CGWindowID?) -> [Self] {
        switch (self, window) {
            case (.process, .some(let number)): [self, .focused(number: number), .system]
            case (.process, .none): [self, .system]
            case (.window(let number), _): [.window(number: number), .focused(number: number), .system]
            case (.focused(let number), _): [.focused(number: number), .system]
            case (.system, _): [.system]
        }
    }
}

// --- [CONSTANTS] -----------------------------------------------------------------------

private let postings = Logger(label: String(reflecting: InputRoute.self))

// --- [SERVICES] ------------------------------------------------------------------------

private final class SessionEventTap: Sendable {
    static let report: CGEventTapCallBack = { _, type, event, info in
        let registered: SessionEventTap? = unsafe info.map { info in unsafe Unmanaged<SessionEventTap>.fromOpaque(info).takeUnretainedValue() }
        switch (type, registered) {
            case (.tapDisabledByTimeout, let tap?), (.tapDisabledByUserInput, let tap?): tap.continuation.yield(.failure(ApplicationFailure(subject: "session event tap", reason: .refused)))
            case (_, let tap?) where event.getIntegerValueField(.eventSourceStateID) == tap.stateID: tap.continuation.yield(.success(event.getIntegerValueField(.eventSourceUserData)))
            case (_, _): break
        }
        return unsafe Unmanaged.passUnretained(event)
    }

    let stateID: Int64
    let events: AsyncStream<Result<Int64, ApplicationFailure>>
    private let continuation: AsyncStream<Result<Int64, ApplicationFailure>>.Continuation
    private let runLoopSource: Mutex<RunLoopSource?> = Mutex(nil)
    private let closing = Atomic<Bool>(false)

    @MainActor
    init(types: Set<CGEventType>, from stateID: Int64) throws(ApplicationFailure) {
        let (events, continuation) = AsyncStream<Result<Int64, ApplicationFailure>>.makeStream()
        self.stateID = stateID
        self.events = events
        self.continuation = continuation
        let mask: CGEventMask = types.reduce(0) { mask, type in mask | CGEventMask(1) << type.rawValue }
        let port: CFMachPort? = unsafe CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            options: .listenOnly,
            eventsOfInterest: mask,
            callback: Self.report,
            userInfo: Unmanaged.passUnretained(self).toOpaque(),
        )
        guard let port, let source = RunLoopSource(port: port) else {
            if let port { CFMachPortInvalidate(port) }
            continuation.finish()
            throw ApplicationFailure(subject: "session event tap", reason: .refused)
        }
        var pending: RunLoopSource? = source
        runLoopSource.withLock { held in held = pending.take() }
        continuation.onTermination = { [weak self] _ in self?.invalidate() }
    }

    func invalidate() {
        continuation.finish()
        if closing.exchange(true, ordering: .acquiringAndReleasing) == false {
            DispatchQueue.main.async {
                _ = self.runLoopSource.withLock { held in held.take() }
            }
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension InputRoute {
    private static let keyTypes: Set<CGEventType> = [.keyDown, .keyUp, .flagsChanged]
    private static let releaseTypes: Set<CGEventType> = [.leftMouseUp, .rightMouseUp, .otherMouseUp]
    private static let pressTypes: Set<CGEventType> = [.leftMouseDown, .rightMouseDown, .otherMouseDown, .scrollWheel]
    private static let mouseDownTypes: Set<CGEventType> = [.leftMouseDown, .rightMouseDown, .otherMouseDown]
    private static let dragTypes: Set<CGEventType> = [.leftMouseDragged, .rightMouseDragged, .otherMouseDragged, .mouseMoved]

    private struct Target {
        let number: CGWindowID?
        let origin: CGPoint?
        let receiver: pid_t
        let stamps: [(field: CGEventField, value: Int64)]
        let version: UInt32?
        let activation: (serial: ProcessSerialNumber, record: CGEvent)?
    }

    func post<Proof>(
        _ timeline: [(offset: Duration, event: CGEvent)],
        to process: pid_t,
        from source: CGEventSource,
        clock: some Clock<Duration> & Sendable,
        observing: (_ proving: (userData: ClosedRange<Int64>, stateID: Int64)?) async throws(ApplicationFailure) -> Proof,
    ) async throws(ApplicationFailure) -> (proof: Proof, restoration: ApplicationFailure?) {
        let subject = kind.rawValue
        let cancelled = ApplicationFailure(subject: subject, reason: .cancelled)
        if let missing = Permission.postEvent.missing { throw ApplicationFailure(subject: subject, reason: .privacy(missing)) }
        let tapped: Bool = self == .system
        let types: Set<CGEventType> = Set(timeline.map { _, event in event.type })
        let pointing: Bool = !types.isSubset(of: Self.keyTypes)
        let keyed: Bool = !types.isDisjoint(with: Self.keyTypes)
        if tapped {
            try await validateSystemDelivery(timeline: timeline, types: types, pointing: pointing, keyed: keyed, process: process, subject: subject)
        }
        let target = try resolveTarget(process: process, authenticated: keyed && !tapped, subject: subject)
        var currentPointer = CGPoint.zero
        let pointer: CGPoint? =
            if tapped, pointing {
                unsafe SLSGetCurrentCursorLocation(SLSMainConnectionID(), &currentPointer) == .success ? currentPointer : CGEvent(source: nil)?.location
            } else {
                nil
            }
        let stateID = Int64(source.sourceStateID.rawValue)
        let releaseKinds = Self.releaseTypes.intersection(types)
        let sessionTap: SessionEventTap? =
            if tapped, !releaseKinds.isEmpty {
                try await SessionEventTap(types: releaseKinds, from: stateID)
            } else {
                nil
            }
        defer { sessionTap?.invalidate() }
        let edges = Self.classifyEdges(in: timeline)
        let releasing: Bool = !edges.isEmpty && edges.allSatisfy { edge in edge?.down == false }
        guard !Task.isCancelled || releasing else { throw cancelled }
        if let activation = target.activation {
            let opened: CGError = Self.deliverActivation(activation)
            guard opened == .success else { throw ApplicationFailure(subject: subject, reason: .windowServer(opened)) }
        }
        let dispatched = await dispatchTimeline(
            timeline,
            edges: edges,
            releasing: releasing,
            tapped: tapped,
            target: target,
            source: source,
            clock: clock,
            subject: subject,
            cancelled: cancelled,
        )
        let observed: Result<Proof, ApplicationFailure>
        do throws(ApplicationFailure) {
            if let walked = dispatched.walked, !releasing { throw walked }
            guard !Task.isCancelled || releasing else { throw cancelled }
            observed = .success(try await observing(target.receiver == process ? dispatched.proving.map { run in (userData: run.userData, stateID: stateID) } : nil))
        } catch {
            observed = .failure(error)
        }
        let restoration = await finishDelivery(
            activation: target.activation,
            receiver: target.receiver,
            sessionReleases: sessionTap?.events,
            postedRelease: dispatched.postedRelease,
            pointer: pointer,
            clock: clock,
            subject: subject,
        )
        return (try observed.get(), restoration)
    }

    // --- [PHASES]

    private func validateSystemDelivery(
        timeline: [(offset: Duration, event: CGEvent)],
        types: Set<CGEventType>,
        pointing: Bool,
        keyed: Bool,
        process: pid_t,
        subject: String,
    ) async throws(ApplicationFailure) {
        if types.contains(.keyDown) {
            let chords: Set<SIMD2<Int>> = try await MainActor.run { Result { () throws(ApplicationFailure) in try KeyboardLayout.symbolicHotKeys } }.get()
            let claimed: [String] = timeline.compactMap { _, event in
                let keyCode = Int(event.getIntegerValueField(.keyboardEventKeycode))
                guard event.type == .keyDown, keyCode != Int(Key.unmappedCode) else { return nil }
                let held: [Modifier] = Modifier.allCases.filter { modifier in event.flags.contains(modifier.key.flag) }
                let chord = SIMD2(keyCode, held.reduce(0) { state, modifier in state | Int(modifier.key.state) << 8 })
                return chords.contains(chord) ? "key \(chord.x)+\(held.map(\.rawValue).joined(separator: "+"))" : nil
            }
            guard claimed.isEmpty else { throw ApplicationFailure(subject: claimed.joined(separator: ", "), reason: .systemShortcut) }
        }
        if pointing {
            let front: pid_t? = try WindowServerConnection.frontProcess()
            if front != process {
                throw ApplicationFailure(subject: subject, reason: .frontElsewhere(front.flatMap(ProcessInstance.name(of:))))
            }
        }
        if keyed {
            let keyFocus: pid_t? = try WindowServerConnection.keyFocusProcess()
            if keyFocus != process {
                throw ApplicationFailure(subject: subject, reason: .keyFocusElsewhere(keyFocus.flatMap(ProcessInstance.name(of:))))
            }
        }
        var checkedPoints: Set<SIMD2<Int>> = []
        for (_, event) in timeline where Self.pressTypes.contains(event.type) {
            let key = SIMD2(Int(event.location.x.rounded()), Int(event.location.y.rounded()))
            guard checkedPoints.insert(key).inserted else { continue }
            let hit = try WindowServerConnection.window(at: event.location)
            let owner: pid_t? = try hit.flatMap { hit throws(ApplicationFailure) in try WindowServerConnection.owner(of: hit.connection)?.process }
            guard owner == process else {
                throw ApplicationFailure(subject: "\(subject) \(Int(event.location.x)),\(Int(event.location.y))", reason: .covered(by: owner.flatMap(ProcessInstance.name(of:))))
            }
        }
    }

    private func resolveTarget(process: pid_t, authenticated: Bool, subject: String) throws(ApplicationFailure) -> Target {
        let (number, focused, serving): (CGWindowID?, CGWindowID?, pid_t?) =
            switch self {
                case .process(let receiver): (nil, nil, receiver)
                case .window(let number): (number, nil, nil)
                case .focused(let number): (number, number, nil)
                case .system: (nil, nil, nil)
            }
        let target: InstanceState.Window? = try number.map { number throws(ApplicationFailure) in
            guard let described = try InstanceState.Window.all(.optionIncludingWindow, relativeTo: number).first else {
                throw ApplicationFailure(subject: "window \(number)", reason: .absent)
            }
            return described
        }
        let receiver: pid_t = target?.owner ?? serving ?? process
        let stamps: [(field: CGEventField, value: Int64)] =
            number.map { number in
                [
                    (.eventTargetUnixProcessID, Int64(receiver)), (windowNumberField, Int64(number)), (.mouseEventWindowUnderMousePointer, Int64(number)),
                    (.mouseEventWindowUnderMousePointerThatCanHandleThisEvent, Int64(number)),
                ]
            } ?? []
        let serial: ProcessSerialNumber? = ProcessSerialNumber(process: receiver)
        let unserved = ApplicationFailure(subject: "window server serial of pid \(receiver)", reason: .absent)
        let version: UInt32? = try authenticated ? serial?.owner()?.version : nil
        guard version != nil || !authenticated else { throw unserved }
        let activation: (serial: ProcessSerialNumber, record: CGEvent)? =
            if let window = focused {
                try { () throws(ApplicationFailure) -> (serial: ProcessSerialNumber, record: CGEvent)? in
                    guard let serial else { throw unserved }
                    guard try !Self.receivingIsActive(receiver) else { return nil }
                    guard let record = CGEvent(source: nil) else { throw ApplicationFailure(subject: subject, reason: .refused) }
                    record.type = appKitDefinedEventType
                    record.setIntegerValueField(windowNumberField, value: Int64(window))
                    record.setIntegerValueField(compoundSubtypeField, value: Int64(NSEvent.EventSubtype.applicationActivated.rawValue))
                    return (serial, record)
                }()
            } else {
                nil
            }
        return Target(number: number, origin: target?.frame.origin, receiver: receiver, stamps: stamps, version: version, activation: activation)
    }

    private func dispatchTimeline(
        _ timeline: [(offset: Duration, event: CGEvent)],
        edges: [(contact: SIMD2<Int64>, down: Bool)?],
        releasing: Bool,
        tapped: Bool,
        target: Target,
        source: CGEventSource,
        clock: some Clock<Duration> & Sendable,
        subject: String,
        cancelled: ApplicationFailure,
    ) async -> (walked: ApplicationFailure?, proving: (userData: ClosedRange<Int64>, edge: Bool)?, postedRelease: Int64?) {
        let start = clock.now
        var walked: ApplicationFailure?
        var hovered = false
        var held: Set<SIMD2<Int64>> = []
        var proving: (userData: ClosedRange<Int64>, edge: Bool)?
        var postedRelease: Int64?
        for ((offset, event), edge) in zip(timeline, edges) {
            if walked == nil {
                let due = start.advanced(by: offset)
                if offset > .zero, clock.now < due {
                    do { try await clock.sleep(until: due, tolerance: nil) } catch { walked = cancelled }
                }
                if Task.isCancelled { walked = cancelled }
            }
            guard walked == nil || releasing || (edge.map { edge in !edge.down && held.contains(edge.contact) } ?? false) else { continue }
            let isKey = Self.keyTypes.contains(event.type)
            let local: CGPoint = target.origin.map { origin in CGPoint(x: event.location.x - origin.x, y: event.location.y - origin.y) } ?? event.location
            if target.origin != nil, !tapped, !hovered, Self.mouseDownTypes.contains(event.type),
                let enter = CGEvent(mouseEventSource: source, mouseType: .mouseMoved, mouseCursorPosition: event.location, mouseButton: .left)
            {
                enter.flags = event.flags
                for (field, value) in target.stamps { enter.setIntegerValueField(field, value: value) }
                SLEventSetWindowLocation(enter, local)
                enter.postToPid(target.receiver)
                hovered = true
            }
            source.userData += 1
            event.setSource(source)
            if target.origin != nil, !isKey {
                for (field, value) in target.stamps { event.setIntegerValueField(field, value: value) }
                SLEventSetWindowLocation(event, local)
            }
            if isKey, let version = target.version {
                guard let message = unsafe SLSEventAuthenticationMessage(eventRecord: SLEventRecordPointer(event), pid: target.receiver, version: version) else {
                    walked = walked ?? ApplicationFailure(subject: "\(subject) authentication", reason: .refused)
                    continue
                }
                SLEventSetAuthenticationMessage(event, message)
            }
            if tapped { event.post(tap: .cghidEventTap) } else { event.postToPid(target.receiver) }
            if !isKey, !Self.dragTypes.contains(event.type) {
                postings.debug(
                    "posted",
                    metadata: [
                        "type": "\(event.type.rawValue, privacy: .public)", "route": "\(String(describing: self), privacy: .public)", "pid": "\(target.receiver, privacy: .public)",
                        "window": "\(target.number ?? kCGNullWindowID, privacy: .public)",
                    ],
                )
            }
            switch edge {
                case .some(let edge) where edge.down: held.insert(edge.contact)
                case .some(let edge): held.remove(edge.contact)
                case .none: break
            }
            if Self.releaseTypes.contains(event.type) { postedRelease = source.userData }
            if !tapped || event.type != .mouseMoved {
                proving =
                    switch (proving, edge) {
                        case (.some(let run), .none) where !run.edge: (run.userData.lowerBound...source.userData, false)
                        case (_, _): (source.userData...source.userData, edge != nil)
                    }
            }
        }
        return (walked, proving, postedRelease)
    }

    private func finishDelivery(
        activation: (serial: ProcessSerialNumber, record: CGEvent)?,
        receiver: pid_t,
        sessionReleases: AsyncStream<Result<Int64, ApplicationFailure>>?,
        postedRelease: Int64?,
        pointer: CGPoint?,
        clock: some Clock<Duration> & Sendable,
        subject: String,
    ) async -> ApplicationFailure? {
        let closed: Result<CGError, ApplicationFailure> = Result { () throws(ApplicationFailure) in
            guard let activation, try !Self.receivingIsActive(receiver) else { return .success }
            activation.record.setIntegerValueField(compoundSubtypeField, value: Int64(NSEvent.EventSubtype.applicationDeactivated.rawValue))
            return Self.deliverActivation(activation)
        }
        let released: Result<Int64, ApplicationFailure>? = await withTaskCancellationShield { () async -> Result<Int64, ApplicationFailure>? in
            guard let sessionReleases, let postedRelease else { return nil }
            let unanswered = ApplicationFailure(subject: "session event tap", reason: .unanswered)
            return await Result { () async throws(ApplicationFailure) -> Int64 in
                try await Task.withTimeout(messagingTimeout, expired: unanswered, clock: clock) { () async throws(ApplicationFailure) -> Int64 in
                    let seen: Result<Int64, ApplicationFailure>? = await sessionReleases.first { seen in
                        if case .success(let userData) = seen { userData == postedRelease } else { true }
                    }
                    return try (seen ?? .failure(unanswered)).get()
                }
            }
        }
        let restored: Bool =
            pointer.map { pointer in SLSWarpCursorPosition(SLSMainConnectionID(), pointer) == .success } ?? true
        let unclosed: ApplicationFailure? =
            switch closed {
                case .success(.success): nil
                case .success(let refused): ApplicationFailure(subject: subject, reason: .windowServer(refused))
                case .failure(let failure): failure
            }
        let unreleased: ApplicationFailure? = if case .failure(let failure)? = released { failure } else { nil }
        let unrestored: ApplicationFailure? = restored ? nil : ApplicationFailure(subject: "pointer restore", reason: .refused)
        return unclosed ?? unreleased ?? unrestored
    }

    private static func classifyEdges(in timeline: [(offset: Duration, event: CGEvent)]) -> [(contact: SIMD2<Int64>, down: Bool)?] {
        timeline.map { _, event in
            let code: Int64 = event.getIntegerValueField(.keyboardEventKeycode)
            let button: Int64 = event.getIntegerValueField(.mouseEventButtonNumber)
            return switch event.type {
                case .keyDown, .keyUp: (SIMD2(0, code), event.type == .keyDown)
                case .flagsChanged: Modifier.byCode[CGKeyCode(truncatingIfNeeded: code)].map { flag in (SIMD2(0, code), event.flags.contains(flag)) }
                case .leftMouseDown, .rightMouseDown, .otherMouseDown: (SIMD2(1, button), true)
                case .leftMouseUp, .rightMouseUp, .otherMouseUp: (SIMD2(1, button), false)
                case .tabletProximity: (SIMD2(2, 0), event.getIntegerValueField(.tabletProximityEventEnterProximity) != 0)
                default: nil
            }
        }
    }

    private static func receivingIsActive(_ receiver: pid_t) throws(ApplicationFailure) -> Bool {
        try WindowServerConnection.frontProcess().map { front in front == receiver } ?? (NSRunningApplication(processIdentifier: receiver)?.isActive == true)
    }

    private static func deliverActivation(_ activation: (serial: ProcessSerialNumber, record: CGEvent)) -> CGError {
        var serial: ProcessSerialNumber = activation.serial
        return unsafe SLPSPostEventRecordTo(&serial, SLEventRecordPointer(activation.record))
    }
}
