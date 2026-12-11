internal import AppKit
internal import Applications
internal import Concurrency
package import CoreGraphics
internal import Darwin
internal import Encoding
internal import Errors
internal import Foundation
internal import KeyLayout
internal import Synchronization
internal import WindowServer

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

private final class SessionEventTap: Sendable {
    // --- [CONSTANTS]

    static let subject = "\(CGEvent.self) session tap"

    // --- [STATE]

    let events: AsyncStream<Result<Int64, DomainError<AutomationReason>>>
    private let continuation: AsyncStream<Result<Int64, DomainError<AutomationReason>>>.Continuation
    private let tap: EventTap

    // --- [INITIALIZATION]

    init(releases: [Int64: CGEventType], stateID: Int64) throws(DomainError<AutomationReason>) {
        let mask: CGEventMask = releases.values.reduce(0) { mask, type in mask | CGEventMask(1) << type.rawValue }
        let (events, continuation) = AsyncStream<Result<Int64, DomainError<AutomationReason>>>.makeStream(bufferingPolicy: .bufferingOldest(releases.count))
        let pending = Mutex(releases)
        do throws(DomainError<WindowServerReason>) {
            tap = try EventTap(
                location: .cgSessionEventTap,
                eventsOfInterest: mask,
                placement: .headInsertEventTap,
                options: .listenOnly,
                threadName: "rasm.automation.session-tap",
            ) { type, event in
                if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
                    continuation.yield(.failure(DomainError<AutomationReason>(subject: Self.subject, reason: .refused)))
                    continuation.finish()
                    return .passThrough
                }
                let sourceState = event.getIntegerValueField(.eventSourceStateID)
                let receipt = event.getIntegerValueField(.eventSourceUserData)
                guard sourceState == stateID else { return .passThrough }
                let remaining = pending.withLock { held -> Int? in
                    guard held[receipt] == type else { return nil }
                    held.removeValue(forKey: receipt)
                    return held.count
                }
                guard let remaining else { return .passThrough }
                continuation.yield(.success(receipt))
                if remaining == 0 { continuation.finish() }
                return .passThrough
            }
        } catch {
            continuation.finish()
            throw DomainError<AutomationReason>(subject: Self.subject, reason: .refused)
        }
        self.events = events
        self.continuation = continuation
    }

    func close() {
        tap.invalidate()
        continuation.finish()
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension InputRoute {
    private static let lastEventID = Mutex(Int64(0))
    private static let keyTypes: Set<CGEventType> = [.keyDown, .keyUp, .flagsChanged]
    private static let releaseTypes: Set<CGEventType> = [.leftMouseUp, .rightMouseUp, .otherMouseUp]
    private static let pressTypes: Set<CGEventType> = [.leftMouseDown, .rightMouseDown, .otherMouseDown, .scrollWheel]

    private enum EdgeContact: Hashable {
        case key(Int64)
        case button(Int64)
    }

    private struct Target {
        let number: CGWindowID?
        let origin: CGPoint?
        let receiver: pid_t
        let stamps: [(field: CGEventField, value: Int64)]
        let version: UInt32?
        let activation: (serial: ProcessSerial, windowID: CGWindowID)?
    }

    func post<Proof: Sendable>(
        _ timeline: [(offset: Duration, event: CGEvent)],
        for process: pid_t,
        connection: ServerConnection,
        timeout: Duration,
        cursorRestore: Bool,
        matching verify: @escaping @Sendable ((userData: ClosedRange<Int64>, stateID: Int64)?) async throws(DomainError<AutomationReason>) -> Proof,
        onPosted: @escaping @Sendable () -> Void = {},
    ) async throws(DomainError<AutomationReason>) -> (proof: Proof, release: Int64?, restored: DomainError<AutomationReason>?) {
        let subject = kind.rawValue
        let cancelled = DomainError<AutomationReason>(subject: subject, reason: .cancelled)
        let tapped: Bool = self == .system
        let types: Set<CGEventType> = Set(timeline.map { _, event in event.type })
        let pointing: Bool = !types.isSubset(of: Self.keyTypes)
        let keyed: Bool = !types.isDisjoint(with: Self.keyTypes)
        if tapped {
            try await validateSystemDelivery(timeline: timeline, process: process, pointing: pointing, connection: connection, subject: subject)
        }
        let target = try resolveTarget(process: process, connection: connection, authenticated: keyed && !tapped)
        let pointer: CGPoint? = pointing && cursorRestore ? CursorController(connection: connection).cursorLocation() : nil
        guard let source = CGEventSource(stateID: .privateState) else {
            throw DomainError<AutomationReason>(subject: subject, reason: .refused)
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
            throw DomainError<AutomationReason>(subject: subject, reason: .refused)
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
        let sessionTap: SessionEventTap? = releases.isEmpty ? nil : try SessionEventTap(releases: releases, stateID: stateID)
        defer { sessionTap?.close() }
        if let activation = target.activation, try !Self.receivingIsActive(target.receiver) {
            try DomainError<AutomationReason>.mapping(
                activation.serial.postWindowActivation(windowID: activation.windowID, receiver: target.receiver, active: true)
            )
        }
        let dispatched = await dispatchTimeline(
            timeline,
            source: source,
            stateID: stateID,
            previousID: previousID,
            target: target,
            connection: connection,
            cancelled: cancelled,
            onPosted: onPosted,
        )
        let proving: (userData: ClosedRange<Int64>, stateID: Int64)? =
            target.receiver == process ? dispatched.proving.map { range in (userData: range, stateID: stateID) } : nil
        let observed: Result<Proof, DomainError<AutomationReason>> = await Result { () async throws(DomainError<AutomationReason>) -> Proof in
            if let failure = dispatched.walked { throw failure }
            if tapped, !releases.isEmpty {
                return try await verify(proving)
            }
            return try await Task.withTimeout(timeout, expired: DomainError<AutomationReason>(subject: subject, reason: .unansweredMayHaveRun)) {
                () async throws(DomainError<AutomationReason>) -> Proof in
                try await verify(proving)
            }
        }
        let restoration = await finishDelivery(
            postedRelease: dispatched.postedRelease,
            sessionTap: sessionTap,
            target: target,
            tapped: tapped,
            releases: releases,
            pointer: pointer,
            cursorRestore: cursorRestore,
            connection: connection,
            timeout: timeout,
            cancelled: cancelled,
        )
        return (try observed.get(), dispatched.postedRelease, restoration)
    }

    private func validateSystemDelivery(
        timeline: [(offset: Duration, event: CGEvent)],
        process: pid_t,
        pointing: Bool,
        connection: ServerConnection,
        subject: String,
    ) async throws(DomainError<AutomationReason>) {
        let reserved: Set<SystemShortcut> =
            switch await MainActor.run(body: { Result { () throws(DomainError<KeyLayoutReason>) in try KeyboardLayout.reservedShortcuts } }) {
                case .success(let shortcuts): shortcuts
                case .failure(let error): throw DomainError<AutomationReason>(error)
            }
        let claimed: String? = timeline.lazy.compactMap { _, event -> String? in
            guard let chord = SystemShortcut(event: event), reserved.contains(chord) else { return nil }
            let modifiers = Modifier.allCases.filter(chord.modifiers.contains).map(\.rawValue)
            let keyName = Key.Special.allCases.first { special in special.codes.key == chord.keyCode }?.rawValue ?? String(chord.keyCode)
            return (modifiers + [keyName]).joined(separator: "+")
        }.first
        if let first = claimed {
            throw DomainError<AutomationReason>(subject: "\(subject) \(first)", reason: .systemShortcut)
        }
        let front: pid_t? = try DomainError<AutomationReason>.mapping(ProcessSerial.frontProcess())
        if let front, front != process {
            throw DomainError<AutomationReason>(subject: subject, reason: .frontElsewhere(connection.processDisplayName(of: front)))
        }
        if !pointing {
            let keyFocus: pid_t? = try DomainError<AutomationReason>.mapping(ProcessSerial.keyFocusProcess())
            if let keyFocus, keyFocus != process {
                throw DomainError<AutomationReason>(subject: subject, reason: .keyFocusElsewhere(connection.processDisplayName(of: keyFocus)))
            }
        }
        let catalog = WindowCatalog(connection: connection)
        let pressPoints: Set<CGPoint> = Set(
            timeline.filter { _, event in Self.pressTypes.contains(event.type) }.map { _, event in event.location }
        )
        for point in pressPoints {
            guard point.x.isFinite, point.y.isFinite else { throw DomainError<AutomationReason>(subject: subject, reason: .outsideWindow) }
            let hit = catalog.window(at: point)
            let owner = hit?.ownerPID
            guard owner == process else {
                throw DomainError<AutomationReason>(
                    subject: "\(subject) \(point.x),\(point.y)",
                    reason: .covered(by: owner.flatMap { pid in connection.processDisplayName(of: pid) }),
                )
            }
        }
    }

    private func resolveTarget(process: pid_t, connection: ServerConnection, authenticated: Bool) throws(DomainError<AutomationReason>) -> Target {
        let (number, focused, serving): (CGWindowID?, CGWindowID?, pid_t?) =
            switch self {
                case .process(let receiver): (nil, nil, receiver)
                case .window(let number): (number, nil, nil)
                case .focused(let number): (number, number, nil)
                case .system: (nil, nil, nil)
            }
        let catalog = WindowCatalog(connection: connection)
        let target: InstanceState.Window? = try number.map { number throws(DomainError<AutomationReason>) in
            guard let described = try InstanceState.Window.described(number, catalog: catalog) else {
                throw DomainError<AutomationReason>(subject: "window \(number)", reason: .absent)
            }
            return described
        }
        let receiver: pid_t = target?.owner ?? serving ?? process
        guard let windowNumberField = WindowServerEventConstants.windowNumberField else {
            throw DomainError<AutomationReason>(subject: "window server event fields", reason: .absent)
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
        let unserved = DomainError<AutomationReason>(subject: "window server serial of pid \(receiver)", reason: .absent)
        let version: UInt32? = try authenticated ? DomainError<AutomationReason>.mapping(serial?.owner()?.version) : nil
        guard version != nil || !authenticated else { throw unserved }
        let activation: (serial: ProcessSerial, windowID: CGWindowID)? =
            try focused.map { number throws(DomainError<AutomationReason>) -> (serial: ProcessSerial, windowID: CGWindowID) in
                guard let serial else { throw unserved }
                return (serial, number)
            }
        return Target(number: number, origin: target?.frame.origin, receiver: receiver, stamps: stamps, version: version, activation: activation)
    }

    private func dispatchTimeline(
        _ timeline: [(offset: Duration, event: CGEvent)],
        source: CGEventSource,
        stateID: Int64,
        previousID: Int64,
        target: Target,
        connection: ServerConnection,
        cancelled: DomainError<AutomationReason>,
        onPosted: @Sendable () -> Void,
    ) async -> (walked: DomainError<AutomationReason>?, proving: ClosedRange<Int64>?, postedRelease: Int64?) {
        let clock = ContinuousClock()
        let start = clock.now
        let tapped = self == .system
        let edges = Self.classifyEdges(in: timeline)
        let firstPointing = timeline.firstIndex { sample in !Self.keyTypes.contains(sample.event.type) }
        var failure: DomainError<AutomationReason>?
        var postedCount = 0

        for (index, sample) in timeline.enumerated() {
            let (offset, event) = sample
            let due = start.advanced(by: offset)
            if clock.now < due {
                do { try await clock.sleep(until: due, tolerance: .zero) } catch {
                    failure = cancelled
                    break
                }
            }
            guard !Task.isCancelled else {
                failure = cancelled
                break
            }
            let isKey = Self.keyTypes.contains(event.type)
            let position = event.location
            let local = target.origin.map { origin in CGPoint(x: position.x - origin.x, y: position.y - origin.y) } ?? position
            if !tapped, index == firstPointing, target.number != nil,
                let enter = CGEvent(mouseEventSource: source, mouseType: .mouseMoved, mouseCursorPosition: position, mouseButton: .left)
            {
                ServerConnection.setEventWindowLocation(enter, local)
                enter.setIntegerValueField(.eventSourceStateID, value: stateID)
                for (field, value) in target.stamps { enter.setIntegerValueField(field, value: value) }
                enter.postToPid(target.receiver)
            }
            let eventID = previousID + Int64(index) + 1
            event.setIntegerValueField(.eventSourceStateID, value: stateID)
            event.setIntegerValueField(.eventSourceUserData, value: eventID)
            if !tapped {
                if !isKey { ServerConnection.setEventWindowLocation(event, local) }
                for (field, value) in target.stamps { event.setIntegerValueField(field, value: value) }
                if let version = target.version, !connection.authenticateEvent(event, pid: target.receiver, version: version) {
                    failure = DomainError<AutomationReason>(subject: kind.rawValue, reason: .refused)
                    break
                }
                event.postToPid(target.receiver)
            } else {
                event.post(tap: .cghidEventTap)
            }
            if index == 0 { onPosted() }
            postedCount += 1
        }

        let posted = timeline.prefix(postedCount)
        let qualifying = posted.indices.filter { !tapped || posted[$0].event.type != .mouseMoved }
        let proving: ClosedRange<Int64>? = qualifying.last.map { last in
            let first =
                if edges[last] != nil { last } else { qualifying.reversed().prefix { edges[$0] == nil }.last ?? last }
            return (previousID + Int64(first) + 1)...(previousID + Int64(last) + 1)
        }
        let postedRelease: Int64? =
            tapped
            ? posted.lastIndex { sample in Self.keyTypes.contains(sample.event.type) || Self.releaseTypes.contains(sample.event.type) }
                .map { previousID + Int64($0) + 1 }
            : nil
        guard let failure else { return (nil, proving, postedRelease) }
        let contacts = posted.indices.compactMap { index in
            edges[index].map { edge in (index: index, contact: edge.contact, edge: edge.edge) }
        }
        let grouped = Dictionary(grouping: contacts, by: \.contact)
        let pendingDownIndices: [Int] = grouped.values.compactMap { events -> Int? in
            guard let last = events.last, last.edge == .down else { return nil }
            return last.index
        }
        let rollback: [Int] = pendingDownIndices.sorted(by: >)
        for index in rollback {
            let original = posted[index].event
            let reversedType: CGEventType? =
                switch original.type {
                    case .leftMouseDown: .leftMouseUp
                    case .rightMouseDown: .rightMouseUp
                    case .otherMouseDown: .otherMouseUp
                    case .keyDown: .keyUp
                    default: nil
                }
            guard let reversedType, let release = CGEvent(source: source) else { continue }
            release.type = reversedType
            release.location = original.location
            let field: CGEventField = reversedType == .keyUp ? .keyboardEventKeycode : .mouseEventButtonNumber
            release.setIntegerValueField(field, value: original.getIntegerValueField(field))
            if tapped { release.post(tap: .cghidEventTap) } else { release.postToPid(target.receiver) }
        }
        return (failure, proving, postedRelease)
    }

    private func finishDelivery(
        postedRelease: Int64?,
        sessionTap: SessionEventTap?,
        target: Target,
        tapped: Bool,
        releases: [Int64: CGEventType],
        pointer: CGPoint?,
        cursorRestore: Bool,
        connection: ServerConnection,
        timeout: Duration,
        cancelled: DomainError<AutomationReason>,
    ) async -> DomainError<AutomationReason>? {
        let closed: Result<Void, DomainError<AutomationReason>> = Result { () throws(DomainError<AutomationReason>) in
            guard let activation = target.activation else { return }
            try DomainError<AutomationReason>.mapping(
                activation.serial.postWindowActivation(windowID: activation.windowID, receiver: target.receiver, active: false)
            )
        }
        let released: Result<Int64, DomainError<AutomationReason>>? = await withTaskCancellationShield { () async -> Result<Int64, DomainError<AutomationReason>>? in
            guard tapped, let sessionReleases = sessionTap?.events, let postedRelease, releases[postedRelease] != nil else { return nil }
            let unanswered = DomainError<AutomationReason>(subject: SessionEventTap.subject, reason: .unanswered)
            return await Result { () async throws(DomainError<AutomationReason>) -> Int64 in
                try await Task.withTimeout(timeout, expired: unanswered) { () async throws(DomainError<AutomationReason>) -> Int64 in
                    let seen: Result<Int64, DomainError<AutomationReason>>? = await sessionReleases.first { seen in
                        if case .success(let receipt) = seen { receipt == postedRelease } else { true }
                    }
                    return try (seen ?? .failure(cancelled)).get()
                }
            }
        }
        let unrestored: DomainError<AutomationReason>? =
            if let pointer, cursorRestore {
                switch Result(catching: { () throws(DomainError<WindowServerReason>) in try CursorController(connection: connection).warp(to: pointer) }) {
                    case .success: nil
                    case .failure(let error): DomainError<AutomationReason>(error)
                }
            } else {
                nil
            }
        let unclosed: DomainError<AutomationReason>? =
            switch closed {
                case .success: nil
                case .failure(let error): error
            }
        let unreleased: DomainError<AutomationReason>? =
            switch released {
                case .failure(let error): error
                case .success, nil: nil
            }
        let errors = [unclosed, unreleased, unrestored].compactMap(\.self)
        return errors.count > 1 ? DomainError<AutomationReason>(subject: kind.rawValue, reason: .attempts(errors)) : errors.first
    }

    private static func classifyEdges(in timeline: [(offset: Duration, event: CGEvent)]) -> [(contact: EdgeContact, edge: Input.Edge)?] {
        timeline.map { _, event in
            switch event.type {
                case .keyDown: (.key(event.getIntegerValueField(.keyboardEventKeycode)), .down)
                case .keyUp: (.key(event.getIntegerValueField(.keyboardEventKeycode)), .up)
                case .leftMouseDown, .rightMouseDown, .otherMouseDown: (.button(event.getIntegerValueField(.mouseEventButtonNumber)), .down)
                case .leftMouseUp, .rightMouseUp, .otherMouseUp: (.button(event.getIntegerValueField(.mouseEventButtonNumber)), .up)
                default: nil
            }
        }
    }

    private static func receivingIsActive(_ receiver: pid_t) throws(DomainError<AutomationReason>) -> Bool {
        if let front = try DomainError<AutomationReason>.mapping(ProcessSerial.frontProcess()) {
            return front == receiver
        }
        do throws(DomainError<ApplicationReason>) {
            return try RunningApplication.all { application in application.processIdentifier == receiver }.first?.isActive == true
        } catch {
            throw DomainError<AutomationReason>(error)
        }
    }
}
