package import AppKit
import Applications
import CasePathsCore
import Concurrency
package import CoreGraphics
import Encoding
import Foundation
import KeyLayout
import Logging
import PrivateSPI.SkyLightProcesses
import PrivateSPI.SkyLightSession
import Processes
import Synchronization
import WindowServer

// --- [MODELS] --------------------------------------------------------------------------

@TaggedEncodable
package enum InputRoute: Hashable, Sendable {
    // --- [TYPES]

    package enum Kind: String, CaseIterable, Codable, Sendable, CustomStringConvertible {
        case source
        case accessibility
        case process
        case window
        case focused
        case system

        package var description: String { rawValue }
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

    func fallbacks(window: CGWindowID?) -> [Self] {
        switch (self, window) {
            case (.process(nil), let number?): [.window(number: number), .focused(number: number), .system]
            case (.process, _): [.system]
            case (.window(let number), _): [.focused(number: number), .system]
            case (.focused, _): [.system]
            case (.system, _): []
        }
    }
}

// --- [SERVICES] ------------------------------------------------------------------------

private let postings = Logger(label: String(reflecting: InputRoute.self))

private final class SessionEventTap: Sendable {
    // --- [TYPES]

    static let subject = "\(CGEvent.self) session tap"

    private final class Receipts: Sendable {
        @unsafe static let deliver: CGEventTapCallBack = { _, type, event, info in
            let receipts: Receipts? = unsafe info.map { ptr in unsafe Unmanaged<Receipts>.fromOpaque(ptr).takeUnretainedValue() }
            guard let receipts else { return unsafe Unmanaged.passUnretained(event) }
            if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
                receipts.continuation.yield(.failure(AutomationError(subject: SessionEventTap.subject, reason: .refused)))
                receipts.continuation.finish()
                return unsafe Unmanaged.passUnretained(event)
            }
            let remaining = receipts.state.withLock { held -> Int? in
                let sourceState = event.getIntegerValueField(.eventSourceStateID)
                let receipt = event.getIntegerValueField(.eventSourceUserData)
                guard sourceState == held.stateID, let expected = held.pending[receipt] else { return nil }
                if expected == type {
                    held.pending.removeValue(forKey: receipt)
                    receipts.continuation.yield(.success(receipt))
                    return held.pending.count
                }
                return nil
            }
            if remaining == 0 {
                receipts.continuation.finish()
            }
            return unsafe Unmanaged.passUnretained(event)
        }

        private struct State: Sendable {
            let stateID: Int64
            var pending: [Int64: CGEventType]
        }

        private let state: Mutex<State>
        private let continuation: AsyncStream<Result<Int64, AutomationError>>.Continuation

        init(_ releases: [Int64: CGEventType], stateID: Int64, continuation: AsyncStream<Result<Int64, AutomationError>>.Continuation) {
            state = Mutex(State(stateID: stateID, pending: releases))
            self.continuation = continuation
        }
    }

    // --- [STATE]

    let events: AsyncStream<Result<Int64, AutomationError>>
    private let receipts: Receipts
    private let runLoopSource: Mutex<RunLoopSource?>

    // --- [INITIALIZATION]

    init(releases: [Int64: CGEventType], stateID: Int64) throws(AutomationError) {
        let mask: CGEventMask = releases.values.reduce(0) { mask, type in mask | CGEventMask(1) << type.rawValue }
        let (events, continuation) = AsyncStream<Result<Int64, AutomationError>>.makeStream(bufferingPolicy: .bufferingOldest(releases.count))
        let receipts = Receipts(releases, stateID: stateID, continuation: continuation)
        let port: CFMachPort? = unsafe CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            options: .listenOnly,
            eventsOfInterest: mask,
            callback: Receipts.deliver,
            userInfo: Unmanaged.passUnretained(receipts).toOpaque(),
        )
        guard let port, let source = RunLoopSource(port: port, runLoop: CFRunLoopGetMain()) else {
            continuation.finish()
            throw AutomationError(subject: Self.subject, reason: .refused)
        }
        self.events = events
        self.receipts = receipts
        runLoopSource = Mutex(source)
        CGEvent.tapEnable(tap: port, enable: true)
    }

    func close() {
        runLoopSource.withLock { held in held = nil }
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
        let activation: (serial: ProcessSerial, record: CGEvent)?
    }

    func post<Proof: Sendable>(
        _ timeline: [(offset: Duration, event: CGEvent)],
        for process: pid_t,
        connection: ServerConnection,
        timeout: Duration,
        cursorRestore: Bool,
        matching verify: @escaping @Sendable () async throws(AutomationError) -> Proof,
        onPosted: @escaping @Sendable () -> Void = {},
    ) async throws(AutomationError) -> (proof: Proof, release: Int64?, restored: AutomationError?) {
        let subject = kind.rawValue
        let cancelled = AutomationError(subject: subject, reason: .cancelled)
        let edges = Self.classifyEdges(in: timeline)
        let releasing: Bool = !edges.isEmpty && edges.allSatisfy { edge in edge?.down == false }
        let tapped: Bool = self == .system
        let types: Set<CGEventType> = Set(timeline.map { _, event in event.type })
        let pointing: Bool = !types.isSubset(of: Self.keyTypes)
        let keyed: Bool = !types.isDisjoint(with: Self.keyTypes)
        if tapped {
            try await validateSystemDelivery(timeline: timeline, process: process, pointing: pointing, connection: connection, subject: subject)
        }
        let target = try resolveTarget(process: process, connection: connection, authenticated: keyed && !tapped)
        let pointer: CGPoint? = pointing && cursorRestore ? CursorController(connection: connection).currentCursor()?.location : nil
        guard let source = CGEventSource(stateID: .privateState) else {
            throw AutomationError(subject: subject, reason: .refused)
        }
        let stateID = Int64(source.sourceStateID.rawValue)
        let eventCount = Int64(timeline.count)
        let reserved = Self.lastEventID.withLock { last -> Int64? in
            let (next, overflow) = last.addingReportingOverflow(eventCount)
            guard !overflow else { return nil }
            last = next
            return next - eventCount
        }
        guard let previousID = reserved else {
            throw AutomationError(subject: subject, reason: .refused)
        }
        let releases: [Int64: CGEventType] =
            tapped
            ? Dictionary(
                uniqueKeysWithValues: timeline.enumerated().compactMap { offset, item in
                    let type = item.event.type
                    return Self.keyTypes.contains(type) || Self.releaseTypes.contains(type) ? (previousID + Int64(offset) + 1, type) : nil
                }
            )
            : [:]
        let sessionTap: SessionEventTap? =
            if releases.isEmpty {
                nil
            } else {
                try await MainActor.run {
                    Result { () throws(AutomationError) in try SessionEventTap(releases: releases, stateID: stateID) }
                }.get()
            }
        defer { sessionTap?.close() }
        if let activation = target.activation, try !Self.receivingIsActive(target.receiver) {
            let opened: CGError = Self.deliverActivation(activation)
            guard opened == .success else { throw AutomationError(opened, subject: "window focus \(activation.serial.number)") }
        }
        let dispatched = await dispatchTimeline(
            timeline,
            source: source,
            stateID: stateID,
            previousID: previousID,
            target: target,
            tapped: tapped,
            releasing: releasing,
            edges: edges,
            connection: connection,
            subject: subject,
            cancelled: cancelled,
            onPosted: onPosted,
        )
        let observed: Result<Proof, AutomationError> = await Result { () async throws(AutomationError) -> Proof in
            if let failure = dispatched.walked { throw failure }
            if tapped, !releases.isEmpty {
                return try await verify()
            }
            return try await Task.withTimeout(timeout, expired: AutomationError(subject: subject, reason: .unansweredMayHaveRun)) {
                () async throws(AutomationError) -> Proof in
                try await verify()
            }
        }
        let restoration = await finishDelivery(
            dispatched: dispatched,
            sessionTap: sessionTap,
            target: target,
            tapped: tapped,
            releases: releases,
            pointer: pointer,
            cursorRestore: cursorRestore,
            connection: connection,
            timeout: timeout,
            cancelled: cancelled,
            timeline: timeline,
        )
        return (try observed.get(), dispatched.postedRelease, restoration)
    }

    private func validateSystemDelivery(
        timeline: [(offset: Duration, event: CGEvent)],
        process: pid_t,
        pointing: Bool,
        connection: ServerConnection,
        subject: String,
    ) async throws(AutomationError) {
        let reserved: Set<SystemShortcut> = try await MainActor.run {
            Result { () throws(KeyLayoutError) in try KeyboardLayout.reservedShortcuts }
        }
        .mapError(AutomationError.init)
        .get()
        let claimed: [String] = timeline.compactMap { _, event in
            guard let chord = SystemShortcut(event: event), reserved.contains(chord) else { return nil }
            let modifiers = Modifier.allCases.filter(chord.modifiers.contains).map(\.rawValue)
            let keyName = Key.Special.allCases.first { special in special.codes.key == chord.keyCode }?.rawValue ?? String(chord.keyCode)
            return (modifiers + [keyName]).joined(separator: "+")
        }
        if let first = claimed.first {
            throw AutomationError(subject: "\(subject) \(first)", reason: .systemShortcut)
        }
        let front: pid_t? = try ProcessSerial.frontProcess()
        if let front, front != process {
            throw AutomationError(subject: subject, reason: .frontElsewhere(connection.processDisplayName(of: front) ?? ProcessInstance.name(of: front)))
        }
        if !pointing {
            let keyFocus: pid_t? = try ProcessSerial.keyFocusProcess()
            if let keyFocus, keyFocus != process {
                throw AutomationError(subject: subject, reason: .keyFocusElsewhere(connection.processDisplayName(of: keyFocus) ?? ProcessInstance.name(of: keyFocus)))
            }
        }
        let catalog = WindowCatalog(connection: connection)
        let pressPoints: Set<CGPoint> = Set(
            timeline.filter { _, event in Self.pressTypes.contains(event.type) }.map { _, event in event.location }
        )
        for point in pressPoints {
            guard point.x.isFinite, point.y.isFinite else { throw AutomationError(subject: subject, reason: .outsideWindow) }
            let hit = catalog.window(at: point)
            let owner = hit?.ownerPID
            guard owner == process else {
                throw AutomationError(
                    subject: "\(subject) \(point.x),\(point.y)",
                    reason: .covered(by: owner.flatMap { pid in connection.processDisplayName(of: pid) ?? ProcessInstance.name(of: pid) }),
                )
            }
        }
    }

    private func resolveTarget(process: pid_t, connection: ServerConnection, authenticated: Bool) throws(AutomationError) -> Target {
        let (number, focused, serving): (CGWindowID?, CGWindowID?, pid_t?) =
            switch self {
                case .process(let receiver): (nil, nil, receiver)
                case .window(let number): (number, nil, nil)
                case .focused(let number): (number, number, nil)
                case .system: (nil, nil, nil)
            }
        let catalog = WindowCatalog(connection: connection)
        let target: InstanceState.Window? = try number.map { number throws(AutomationError) in
            guard let described = try InstanceState.Window.described(number, catalog: catalog) else {
                throw AutomationError(subject: "window \(number)", reason: .absent)
            }
            return described
        }
        let receiver: pid_t = target?.owner ?? serving ?? process
        guard let windowNumberField = CGEventField(rawValue: rasm_sls_event_window_number_field),
            let compoundSubtypeField = CGEventField(rawValue: rasm_sls_event_compound_subtype_field),
            let appKitDefinedEventType = CGEventType(rawValue: rasm_sls_event_app_kit_defined_type)
        else {
            throw AutomationError(subject: "window server event fields", reason: .absent)
        }
        let stamps: [(field: CGEventField, value: Int64)] =
            number.map { number in
                [
                    (.eventTargetUnixProcessID, Int64(receiver)),
                    (windowNumberField, Int64(number)),
                    (.mouseEventWindowUnderMousePointer, Int64(number)),
                    (.mouseEventWindowUnderMousePointerThatCanHandleThisEvent, Int64(number)),
                ]
            } ?? []
        let serial: ProcessSerial? = ProcessSerial(process: receiver)
        let unserved = AutomationError(subject: "window server serial of pid \(receiver)", reason: .absent)
        let version: UInt32? = try authenticated ? serial?.owner()?.version : nil
        guard version != nil || !authenticated else { throw unserved }
        let activation: (serial: ProcessSerial, record: CGEvent)? =
            try focused.flatMap { number throws(AutomationError) in
                try { () throws(AutomationError) -> (serial: ProcessSerial, record: CGEvent)? in
                    guard let serial, let record = CGEvent(source: nil) else { throw unserved }
                    record.type = appKitDefinedEventType
                    record.setIntegerValueField(compoundSubtypeField, value: 1)
                    record.setIntegerValueField(.eventSourceUnixProcessID, value: Int64(receiver))
                    record.setIntegerValueField(windowNumberField, value: Int64(number))
                    return (serial, record)
                }()
            }
        return Target(number: number, origin: target?.frame.origin, receiver: receiver, stamps: stamps, version: version, activation: activation)
    }

    private func dispatchTimeline(
        _ timeline: [(offset: Duration, event: CGEvent)],
        source: CGEventSource,
        stateID: Int64,
        previousID: Int64,
        target: Target,
        tapped: Bool,
        releasing: Bool,
        edges: [(contact: SIMD2<Int64>, down: Bool)?],
        connection: ServerConnection,
        subject: String,
        cancelled: AutomationError,
        onPosted: @Sendable () -> Void,
    ) async -> (walked: AutomationError?, posted: IndexSet, proving: (userData: ClosedRange<Int64>, edge: Bool)?, postedRelease: Int64?) {
        let clock = ContinuousClock()
        let start = clock.now
        var walked: AutomationError?
        var hovered = false
        var held: [SIMD2<Int64>: Int] = [:]
        var posted = IndexSet()
        var proving: (userData: ClosedRange<Int64>, edge: Bool)?
        var postedRelease: Int64?

        for (index, (sample, edge)) in zip(timeline, edges).enumerated() {
            let (offset, event) = sample
            if offset > .zero {
                let due = start.advanced(by: offset)
                if clock.now < due {
                    do { try await clock.sleep(until: due, tolerance: .zero) } catch {
                        walked = cancelled
                        break
                    }
                }
            }
            guard !Task.isCancelled else {
                walked = cancelled
                break
            }
            let isKey = Self.keyTypes.contains(event.type)
            let position = event.location
            let local: CGPoint = target.origin.map { origin in CGPoint(x: position.x - origin.x, y: position.y - origin.y) } ?? position
            if !tapped, !isKey, !hovered, target.number != nil {
                let enter = CGEvent(mouseEventSource: source, mouseType: .mouseMoved, mouseCursorPosition: position, mouseButton: .left)
                if let enter {
                    rasm_sls_event_window_location_set(enter, local)
                    enter.setIntegerValueField(.eventSourceStateID, value: stateID)
                    for (field, value) in target.stamps { enter.setIntegerValueField(field, value: value) }
                    enter.postToPid(target.receiver)
                }
                hovered = true
            }
            let eventID = previousID + Int64(index) + 1
            event.setIntegerValueField(.eventSourceStateID, value: stateID)
            event.setIntegerValueField(.eventSourceUserData, value: eventID)
            if !tapped {
                if !isKey { rasm_sls_event_window_location_set(event, local) }
                for (field, value) in target.stamps { event.setIntegerValueField(field, value: value) }
                if let version = target.version {
                    guard connection.authenticateEvent(event, pid: target.receiver, version: version) else {
                        walked = AutomationError(subject: subject, reason: .refused)
                        break
                    }
                }
                event.postToPid(target.receiver)
            } else {
                event.post(tap: .cghidEventTap)
            }
            if index == 0 { onPosted() }
            if let edge { held[edge.contact, default: 0] += edge.down ? 1 : -1 }
            posted.insert(index)
            if tapped, Self.keyTypes.contains(event.type) || Self.releaseTypes.contains(event.type) {
                postedRelease = eventID
            }
            let proofRange: ClosedRange<Int64>? =
                switch (proving, Self.mouseDownTypes.contains(event.type), Self.dragTypes.contains(event.type)) {
                    case (.none, true, _): eventID...eventID
                    case (.some(let range), _, true) where range.edge: range.userData.lowerBound...eventID
                    default: nil
                }
            if let proofRange { proving = (proofRange, true) }
        }
        if !releasing, !held.values.allSatisfy({ balance in balance <= 0 }) {
            let releases = zip(timeline, edges).reversed().compactMap { entry -> CGEvent? in
                guard let edge = entry.1, edge.down, held[edge.contact, default: 0] > 0 else { return nil }
                held[edge.contact, default: 0] -= 1
                let reversedType: CGEventType? =
                    switch entry.0.event.type {
                        case .leftMouseDown: .leftMouseUp
                        case .rightMouseDown: .rightMouseUp
                        case .otherMouseDown: .otherMouseUp
                        case .keyDown: .keyUp
                        default: nil
                    }
                return reversedType.flatMap { type in
                    let rollback = CGEvent(source: source)
                    rollback?.type = type
                    rollback?.location = entry.0.event.location
                    return rollback
                }
            }
            for releaseEvent in releases {
                if tapped { releaseEvent.post(tap: .cghidEventTap) } else { releaseEvent.postToPid(target.receiver) }
            }
        }
        return (walked, posted, proving, postedRelease)
    }

    private func finishDelivery(
        dispatched: (walked: AutomationError?, posted: IndexSet, proving: (userData: ClosedRange<Int64>, edge: Bool)?, postedRelease: Int64?),
        sessionTap: SessionEventTap?,
        target: Target,
        tapped: Bool,
        releases: [Int64: CGEventType],
        pointer: CGPoint?,
        cursorRestore: Bool,
        connection: ServerConnection,
        timeout: Duration,
        cancelled: AutomationError,
        timeline: [(offset: Duration, event: CGEvent)],
    ) async -> AutomationError? {
        let closed: Result<CGError, AutomationError> = Result { () throws(AutomationError) in
            guard let activation = target.activation else { return .success }
            guard let windowNumberField = CGEventField(rawValue: rasm_sls_event_window_number_field),
                let compoundSubtypeField = CGEventField(rawValue: rasm_sls_event_compound_subtype_field),
                let dockControlEventType = CGEventType(rawValue: rasm_sls_event_dock_control_type),
                let record = CGEvent(source: nil)
            else {
                throw AutomationError(subject: "window server event fields", reason: .absent)
            }
            record.type = dockControlEventType
            record.setIntegerValueField(compoundSubtypeField, value: 0)
            record.setIntegerValueField(.eventSourceUnixProcessID, value: Int64(target.receiver))
            record.setIntegerValueField(windowNumberField, value: Int64(target.number ?? 0))
            return Self.deliverActivation((activation.serial, record))
        }
        let released: Result<Int64, AutomationError>? = await withTaskCancellationShield { () async -> Result<Int64, AutomationError>? in
            guard tapped, let sessionReleases = sessionTap?.events, let postedRelease = dispatched.postedRelease, releases[postedRelease] != nil else { return nil }
            let unanswered = AutomationError(subject: SessionEventTap.subject, reason: .unanswered)
            return await Result { () async throws(AutomationError) -> Int64 in
                try await Task.withTimeout(timeout, expired: unanswered) { () async throws(AutomationError) -> Int64 in
                    let seen: Result<Int64, AutomationError>? = await sessionReleases.first { seen in
                        if case .success(let receipt) = seen { receipt == postedRelease } else { true }
                    }
                    return try (seen ?? .failure(cancelled)).get()
                }
            }
        }
        let unrestored: AutomationError? =
            if let pointer, cursorRestore {
                switch Result(catching: { () throws(WindowServerError) in try CursorController(connection: connection).warp(to: pointer) }) {
                    case .success: nil
                    case .failure(let error): AutomationError(error)
                }
            } else {
                nil
            }
        let unclosed: AutomationError? =
            switch closed {
                case .success(let status) where status != .success: AutomationError(status, subject: "window focus restore")
                case .failure(let error): error
                default: nil
            }
        let unreleased: AutomationError? = if case .failure(let failure)? = released { failure } else { nil }
        let errors = [unclosed, unreleased, unrestored].compactMap(\.self)
        if errors.isEmpty {
            if let used = dispatched.posted.max(), !timeline.indices.contains(used) {
                postings.debug("delivery completed without posting all events")
            }
            return nil
        }
        return errors.count > 1 ? AutomationError(subject: kind.rawValue, reason: .attempts(errors)) : errors.first
    }

    private static func classifyEdges(in timeline: [(offset: Duration, event: CGEvent)]) -> [(contact: SIMD2<Int64>, down: Bool)?] {
        timeline.map { _, event in
            let code: Int64 = event.getIntegerValueField(.keyboardEventKeycode)
            let button: Int64 = event.getIntegerValueField(.mouseEventButtonNumber)
            return switch event.type {
                case .keyDown: (SIMD2(1, code), true)
                case .keyUp: (SIMD2(1, code), false)
                case .leftMouseDown, .rightMouseDown, .otherMouseDown: (SIMD2(2, button), true)
                case .leftMouseUp, .rightMouseUp, .otherMouseUp: (SIMD2(2, button), false)
                default: nil
            }
        }
    }

    private static func receivingIsActive(_ receiver: pid_t) throws(AutomationError) -> Bool {
        if let front = try ProcessSerial.frontProcess() {
            return front == receiver
        }
        return try Result { () throws(ApplicationError) in
            try RunningApplication.all { application in application.processIdentifier == receiver }
        }
        .mapError(AutomationError.init)
        .get()
        .first?
        .isActive == true
    }

    private static func deliverActivation(_ activation: (serial: ProcessSerial, record: CGEvent)) -> CGError {
        CGError(rawValue: rasm_sls_cg_event_record_post(activation.serial.number, activation.record)) ?? .failure
    }
}
