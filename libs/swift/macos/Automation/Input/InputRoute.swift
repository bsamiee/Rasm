import AppKit
import Concurrency
import CoreFoundation
package import CoreGraphics
import Darwin
import Encoding
import Foundation
import Logging
import Privacy
import Processes
import SPI.SkyLight
import Synchronization
import System
import Telemetry

// --- [TYPES] ---------------------------------------------------------------------------

package enum InputRoute: Encodable, Hashable, Sendable {
    package enum Kind: String, CaseIterable, Codable, Sendable, CustomStringConvertible {
        case accessibility
        case process
        case window
        case focused
        case system

        package var description: String { rawValue }
    }

    private enum CodingKeys: CodingKey {
        case receiver, number
    }

    case process(receiver: pid_t?)
    case window(number: CGWindowID)
    case focused(number: CGWindowID)
    case system

    package func encode(to encoder: any Encoder) throws {
        switch self {
            case .process(let receiver):
                var fields = try encoder.encodeTag("process", keyedBy: CodingKeys.self)
                try fields.encodeIfPresent(receiver, forKey: .receiver)
            case .window(let number):
                var fields = try encoder.encodeTag("window", keyedBy: CodingKeys.self)
                try fields.encode(number, forKey: .number)
            case .focused(let number):
                var fields = try encoder.encodeTag("focused", keyedBy: CodingKeys.self)
                try fields.encode(number, forKey: .number)
            case .system:
                try encoder.encodeTag("system")
        }
    }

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

@MainActor
private final class SessionEventTap {
    // --- [RECEIPTS]

    @MainActor
    private final class Receipts {
        let stateID: Int64
        let continuation: AsyncStream<Result<Int64, AutomationError>>.Continuation
        var pending: [Int64: CGEventType]

        init(_ releases: [Int64: CGEventType], stateID: Int64, continuation: AsyncStream<Result<Int64, AutomationError>>.Continuation) {
            pending = releases
            self.stateID = stateID
            self.continuation = continuation
        }
    }

    nonisolated static let subject = "session event tap"

    private nonisolated static let report: CGEventTapCallBack = { _, type, event, info in
        let receipts: Receipts? = unsafe info.map { info in unsafe Unmanaged<Receipts>.fromOpaque(info).takeUnretainedValue() }
        switch type {
            case .tapDisabledByTimeout, .tapDisabledByUserInput:
                MainActor.assumeIsolated {
                    receipts?.continuation.yield(.failure(AutomationError(subject: subject, reason: .refused)))
                    receipts?.continuation.finish()
                }
                return nil
            default:
                if let receipts, event.getIntegerValueField(.eventSourceUnixProcessID) == Int64(getpid()) {
                    let stateID = event.getIntegerValueField(.eventSourceStateID)
                    let receipt = event.getIntegerValueField(.eventSourceUserData)
                    MainActor.assumeIsolated {
                        guard receipts.stateID == stateID, receipts.pending[receipt] == type else { return }
                        receipts.pending[receipt] = nil
                        receipts.continuation.yield(.success(receipt))
                    }
                }
                return unsafe Unmanaged.passUnretained(event)
        }
    }

    // --- [LIFECYCLE]

    let events: AsyncStream<Result<Int64, AutomationError>>
    private let receipts: Receipts
    private var runLoopSource: RunLoopSource?

    init(releases: [Int64: CGEventType], stateID: Int64) throws(AutomationError) {
        let mask: CGEventMask = releases.values.reduce(0) { mask, type in mask | CGEventMask(1) << type.rawValue }
        let (events, continuation) = AsyncStream<Result<Int64, AutomationError>>.makeStream(bufferingPolicy: .bufferingOldest(releases.count))
        let receipts = Receipts(releases, stateID: stateID, continuation: continuation)
        let port: CFMachPort? = unsafe CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            options: .listenOnly,
            eventsOfInterest: mask,
            callback: Self.report,
            userInfo: Unmanaged.passUnretained(receipts).toOpaque(),
        )
        guard let port, let source = RunLoopSource(port: port, runLoop: CFRunLoopGetMain()) else {
            if let port { CFMachPortInvalidate(port) }
            continuation.finish()
            throw AutomationError(subject: Self.subject, reason: .refused)
        }
        self.events = events
        self.receipts = receipts
        runLoopSource = consume source
    }

    isolated deinit { close() }

    func close() {
        runLoopSource = nil
        receipts.continuation.finish()
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension InputRoute {
    private static let lastEventID = Mutex(Int64(0))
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
        didDispatch: ((_ posted: IndexSet, _ held: Set<Int>) -> Void)? = nil,
        observing: (_ proving: (userData: ClosedRange<Int64>, stateID: Int64)?) async throws(AutomationError) -> Proof,
    ) async throws(AutomationError) -> (proof: Proof, restoration: AutomationError?) {
        let subject = kind.rawValue
        let cancelled = AutomationError(subject: subject, reason: .cancelled)
        let edges = Self.classifyEdges(in: timeline)
        let releasing: Bool = !edges.isEmpty && edges.allSatisfy { edge in edge?.down == false }
        guard !Task.isCancelled || releasing else { throw cancelled }
        if let missing = Permission.postEvent.missing { throw AutomationError(subject: subject, reason: .privacy(missing)) }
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
        let eventCount = Int64(timeline.count)
        let reserved = Self.lastEventID.withLock { last -> Int64? in
            let (next, overflow) = last.addingReportingOverflow(eventCount)
            return overflow ? nil : exchange(&last, with: next)
        }
        guard let previousID = reserved else { throw AutomationError(subject: subject, reason: .system(.overflow)) }
        let releases: [Int64: CGEventType] =
            if tapped {
                timeline.enumerated().reduce(into: [:]) { releases, entry in
                    let type = entry.element.event.type
                    if Self.releaseTypes.contains(type) { releases[previousID + Int64(entry.offset) + 1] = type }
                }
            } else {
                [:]
            }
        let sessionTap: SessionEventTap? = releases.isEmpty ? nil : try await SessionEventTap(releases: releases, stateID: stateID)
        guard !Task.isCancelled || releasing else {
            await sessionTap?.close()
            throw cancelled
        }
        if let activation = target.activation {
            let opened: CGError = Self.deliverActivation(activation)
            guard opened == .success else { throw AutomationError(opened, subject: subject) }
        }
        let dispatched = await dispatchTimeline(
            timeline,
            edges: edges,
            releasing: releasing,
            tapped: tapped,
            previousID: previousID,
            target: target,
            source: source,
            clock: clock,
            subject: subject,
            cancelled: cancelled,
            didDispatch: didDispatch,
        )
        let observed: Result<Proof, AutomationError>
        do throws(AutomationError) {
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
        await sessionTap?.close()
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
    ) async throws(AutomationError) {
        if types.contains(.keyDown) {
            let chords = try await KeyboardLayout.reservedShortcuts
            let claimed: [String] = timeline.compactMap { _, event in
                guard let chord = SystemShortcut(event: event), chords.contains(chord) else { return nil }
                let modifiers = Modifier.allCases.filter(chord.modifiers.contains).map(\.rawValue)
                return (["key \(chord.keyCode)"] + modifiers).joined(separator: "+")
            }
            guard claimed.isEmpty else { throw AutomationError(subject: claimed.joined(separator: ", "), reason: .systemShortcut) }
        }
        if pointing {
            let front: pid_t? = try WindowServerConnection.frontProcess()
            if front != process {
                throw AutomationError(subject: subject, reason: .frontElsewhere(front.flatMap(ProcessInstance.name(of:))))
            }
        }
        if keyed {
            let keyFocus: pid_t? = try WindowServerConnection.keyFocusProcess()
            if keyFocus != process {
                throw AutomationError(subject: subject, reason: .keyFocusElsewhere(keyFocus.flatMap(ProcessInstance.name(of:))))
            }
        }
        var checkedPoints: Set<CGPoint> = []
        for (_, event) in timeline where Self.pressTypes.contains(event.type) {
            let point = event.location
            guard point.x.isFinite, point.y.isFinite else { throw AutomationError(subject: subject, reason: .outsideWindow) }
            guard checkedPoints.insert(point).inserted else { continue }
            let hit = try WindowServerConnection.window(at: point)
            let owner: pid_t? = try hit.flatMap { hit throws(AutomationError) in try WindowServerConnection.owner(of: hit.connection)?.process }
            guard owner == process else {
                throw AutomationError(subject: "\(subject) \(point.x),\(point.y)", reason: .covered(by: owner.flatMap(ProcessInstance.name(of:))))
            }
        }
    }

    private func resolveTarget(process: pid_t, authenticated: Bool, subject: String) throws(AutomationError) -> Target {
        let (number, focused, serving): (CGWindowID?, CGWindowID?, pid_t?) =
            switch self {
                case .process(let receiver): (nil, nil, receiver)
                case .window(let number): (number, nil, nil)
                case .focused(let number): (number, number, nil)
                case .system: (nil, nil, nil)
            }
        let target: InstanceState.Window? = try number.map { number throws(AutomationError) in
            guard let described = try InstanceState.Window.described(number) else {
                throw AutomationError(subject: "window \(number)", reason: .absent)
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
        let unserved = AutomationError(subject: "window server serial of pid \(receiver)", reason: .absent)
        let version: UInt32? = try authenticated ? serial?.owner()?.version : nil
        guard version != nil || !authenticated else { throw unserved }
        let activation: (serial: ProcessSerialNumber, record: CGEvent)? =
            if let window = focused {
                try { () throws(AutomationError) -> (serial: ProcessSerialNumber, record: CGEvent)? in
                    guard let serial else { throw unserved }
                    guard try !Self.receivingIsActive(receiver) else { return nil }
                    guard let record = CGEvent(source: nil) else { throw AutomationError(subject: subject, reason: .refused) }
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
        previousID: Int64,
        target: Target,
        source: CGEventSource,
        clock: some Clock<Duration> & Sendable,
        subject: String,
        cancelled: AutomationError,
        didDispatch: ((_ posted: IndexSet, _ held: Set<Int>) -> Void)?,
    ) async -> (walked: AutomationError?, proving: (userData: ClosedRange<Int64>, edge: Bool)?, postedRelease: Int64?) {
        let start = clock.now
        var walked: AutomationError?
        var hovered = false
        var held: [SIMD2<Int64>: Int] = [:]
        var posted = IndexSet()
        var proving: (userData: ClosedRange<Int64>, edge: Bool)?
        var postedRelease: Int64?
        for (index, (sample, edge)) in zip(timeline, edges).enumerated() {
            let (offset, event) = sample
            if walked == nil {
                let due = start.advanced(by: offset)
                if offset > .zero, clock.now < due {
                    do { try await clock.sleep(until: due, tolerance: nil) } catch { walked = cancelled }
                }
                if Task.isCancelled { walked = cancelled }
            }
            guard walked == nil || releasing || (edge.map { edge in !edge.down && held[edge.contact] != nil } ?? false) else { continue }
            let isKey = Self.keyTypes.contains(event.type)
            let position = event.location
            let local: CGPoint = target.origin.map { origin in CGPoint(x: position.x - origin.x, y: position.y - origin.y) } ?? position
            if target.origin != nil, !tapped, !hovered, Self.mouseDownTypes.contains(event.type),
                let enter = CGEvent(mouseEventSource: source, mouseType: .mouseMoved, mouseCursorPosition: position, mouseButton: .left)
            {
                enter.flags = event.flags
                for (field, value) in target.stamps { enter.setIntegerValueField(field, value: value) }
                SLEventSetWindowLocation(enter, local)
                enter.postToPid(target.receiver)
                hovered = true
            }
            let eventID = previousID + Int64(index) + 1
            event.setSource(source)
            event.setIntegerValueField(.eventSourceUserData, value: eventID)
            if target.origin != nil, !isKey {
                for (field, value) in target.stamps { event.setIntegerValueField(field, value: value) }
                SLEventSetWindowLocation(event, local)
            }
            if isKey, let version = target.version {
                guard let message = unsafe SLSEventAuthenticationMessage(eventRecord: SLEventRecordPointer(event), pid: target.receiver, version: version) else {
                    walked = walked ?? AutomationError(subject: "\(subject) authentication", reason: .refused)
                    continue
                }
                SLEventSetAuthenticationMessage(event, message)
            }
            if tapped { event.post(tap: .cghidEventTap) } else { event.postToPid(target.receiver) }
            if didDispatch != nil { posted.insert(index) }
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
                case .some(let edge): held[edge.contact] = edge.down ? index : nil
                case .none: break
            }
            if Self.releaseTypes.contains(event.type) { postedRelease = eventID }
            if !tapped || event.type != .mouseMoved {
                proving =
                    switch (proving, edge) {
                        case (.some(let run), .none) where !run.edge: (run.userData.lowerBound...eventID, false)
                        case (_, _): (eventID...eventID, edge != nil)
                    }
            }
        }
        didDispatch?(posted, Set(held.values))
        return (walked, proving, postedRelease)
    }

    private func finishDelivery(
        activation: (serial: ProcessSerialNumber, record: CGEvent)?,
        receiver: pid_t,
        sessionReleases: AsyncStream<Result<Int64, AutomationError>>?,
        postedRelease: Int64?,
        pointer: CGPoint?,
        clock: some Clock<Duration> & Sendable,
        subject: String,
    ) async -> AutomationError? {
        let closed: Result<CGError, AutomationError> = Result { () throws(AutomationError) in
            guard let activation, try !Self.receivingIsActive(receiver) else { return .success }
            activation.record.setIntegerValueField(compoundSubtypeField, value: Int64(NSEvent.EventSubtype.applicationDeactivated.rawValue))
            return Self.deliverActivation(activation)
        }
        let released: Result<Int64, AutomationError>? = await withTaskCancellationShield { () async -> Result<Int64, AutomationError>? in
            guard let sessionReleases, let postedRelease else { return nil }
            let unanswered = AutomationError(subject: SessionEventTap.subject, reason: .unanswered)
            return await Result { () async throws(AutomationError) -> Int64 in
                try await Task.withTimeout(messagingTimeout, expired: unanswered, clock: clock) { () async throws(AutomationError) -> Int64 in
                    let seen: Result<Int64, AutomationError>? = await sessionReleases.first { seen in
                        if case .success(let userData) = seen { userData == postedRelease } else { true }
                    }
                    return try (seen ?? .failure(unanswered)).get()
                }
            }
        }
        let restored: Bool =
            pointer.map { pointer in SLSWarpCursorPosition(SLSMainConnectionID(), pointer) == .success } ?? true
        let unclosed: AutomationError? =
            switch closed {
                case .success(.success): nil
                case .success(let refused): AutomationError(refused, subject: subject)
                case .failure(let failure): failure
            }
        let unreleased: AutomationError? = if case .failure(let failure)? = released { failure } else { nil }
        let unrestored: AutomationError? = restored ? nil : AutomationError(subject: "pointer restore", reason: .refused)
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

    private static func receivingIsActive(_ receiver: pid_t) throws(AutomationError) -> Bool {
        try WindowServerConnection.frontProcess().map { front in front == receiver } ?? (NSRunningApplication(processIdentifier: receiver)?.isActive == true)
    }

    private static func deliverActivation(_ activation: (serial: ProcessSerialNumber, record: CGEvent)) -> CGError {
        var serial: ProcessSerialNumber = activation.serial
        return unsafe SLPSPostEventRecordTo(&serial, SLEventRecordPointer(activation.record))
    }
}
