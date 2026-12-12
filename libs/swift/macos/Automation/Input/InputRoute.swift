internal import Algorithms
internal import AppKit
internal import Applications
internal import AsyncAlgorithms
internal import Concurrency
package import CoreGraphics
internal import Darwin
internal import Encoding
internal import Errors
internal import KeyLayout
internal import Synchronization
internal import WindowServer

// --- [MODELS] --------------------------------------------------------------------------

@TaggedEncodable package enum InputRoute: Hashable, Sendable {
    // --- [TYPES]

    package enum Kind: String, CaseIterable, Codable, Sendable {
        case source
        case accessibility
        case process
        case window
        case focused
        case system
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
        case (.process(nil), let number?): [self, .window(number: number), .focused(number: number), .system]
        case (.process, _), (.focused, _): [self, .system]
        case (.window(let number), _): [self, .focused(number: number), .system]
        case (.system, _): [self]
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension InputRoute {
    // --- [TYPES]

    private struct Target {
        let receiver: pid_t
        let window: (number: CGWindowID, origin: CGPoint, stamps: [(field: CGEventField, value: Int64)])?
        let version: UInt32?
        let activation: (serial: ProcessSerial, window: CGWindowID)?

        func send(_ event: CGEvent, through connection: ServerConnection, refusal: DomainError<AutomationReason>) -> Result<Void, DomainError<AutomationReason>> {
            let point = event.location
            let local = window.map { window in CGPoint(x: point.x - window.origin.x, y: point.y - window.origin.y) } ?? point
            (InputRoute.keyed.contains(event.type) ? [] : [local]).forEach { location in ServerConnection.setEventWindowLocation(event, location) }
            (window?.stamps ?? []).forEach { stamp in event.setIntegerValueField(stamp.field, value: stamp.value) }
            let admitted: CGEvent? = version.map { version in connection.authenticateEvent(event, pid: receiver, version: version) ? event : nil } ?? event
            return admitted.map { admitted in .success(admitted.postToPid(receiver)) } ?? .failure(refusal)
        }
    }

    // --- [CONSTANTS]

    private static let issued = Atomic<Int64>(0)
    private static let keyed: Set<CGEventType> = [.keyDown, .keyUp, .flagsChanged]
    private static let settling: Set<CGEventType> = keyed.union([.leftMouseUp, .rightMouseUp, .otherMouseUp])
    private static let pressing: Set<CGEventType> = [.leftMouseDown, .rightMouseDown, .otherMouseDown, .scrollWheel]
    private static let tapSubject = "\(CGEvent.self) session tap"

    // --- [DELIVERY]

    @concurrent func post<Proof: Sendable>(
        _ timeline: [(offset: Duration, event: CGEvent)], for process: pid_t, connection: ServerConnection, timeout: Duration,
        matching verify: @escaping @Sendable ((userData: ClosedRange<Int64>, stateID: Int64)?) async throws(DomainError<AutomationReason>) -> Proof, onPosted: @Sendable () -> Void = {}
    ) async throws(DomainError<AutomationReason>) -> (proof: Proof, restored: DomainError<AutomationReason>?) {
        let failure = { (reason: AutomationReason) in DomainError<AutomationReason>(subject: kind.rawValue, reason: reason) }
        let source: CGEventSource =
            switch CGEventSource(stateID: .privateState) {
            case let source?: source
            case nil: throw failure(.refused)
            }
        let stateID = Int64(source.sourceStateID.rawValue)
        let base = Self.issued.wrappingAdd(Int64(timeline.count), ordering: .relaxed).oldValue
        let id = { (index: Int) in base + Int64(index) + 1 }
        let pointed = timeline.firstIndex { _, event in !Self.keyed.contains(event.type) }
        let keyed = timeline.first { _, event in Self.keyed.contains(event.type) }
        let (target, barrier): (Target?, (receipts: AsyncStream<Result<Int64, DomainError<AutomationReason>>>, tap: EventTap)?) =
            switch self {
            case .process(let receiver): (try Self.aimed(serving: receiver ?? process, window: nil, focusing: nil, keyed: keyed, connection: connection), nil)
            case .window(let number): (try Self.aimed(serving: process, window: number, focusing: nil, keyed: keyed, connection: connection), nil)
            case .focused(let number): (try Self.aimed(serving: process, window: number, focusing: number, keyed: keyed, connection: connection), nil)
            case .system: (nil, try await Self.screened(timeline, pointed: pointed, stateID: stateID, for: process, connection: connection, subject: kind.rawValue))
            }
        defer { barrier?.tap.invalidate() }
        let receiver = target?.receiver ?? process
        let cursor = CursorController(connection: connection)
        let pointer = pointed.flatMap { _ in cursor.cursorLocation() }
        let opened: (serial: ProcessSerial, window: CGWindowID)? = try target?.activation.flatMap { activation throws(DomainError<AutomationReason>) in
            try DomainError<AutomationReason>.catching {
                try ProcessSerial.frontProcess().map { front in front == receiver } ?? RunningApplication.all { application in application.processIdentifier == receiver }.contains(where: \.isActive)
            } ? nil : activation
        }
        try opened.map { activation throws(DomainError<AutomationReason>) in
            try DomainError<AutomationReason>.catching { try activation.serial.postWindowActivation(windowID: activation.window, receiver: receiver, active: true) }
        }
        let deliver = { (event: CGEvent) -> Result<Void, DomainError<AutomationReason>> in
            target.map { target in target.send(event, through: connection, refusal: failure(.refused)) } ?? .success(event.post(tap: .cghidEventTap))
        }
        let leads: [Int: CGEvent] =
            switch (target?.window, pointed) {
            case (.some, let index?):
                CGEvent(mouseEventSource: source, mouseType: .mouseMoved, mouseCursorPosition: timeline[index].event.location, mouseButton: .left).map { lead in [index: lead] } ?? [:]
            case (.some, nil), (nil, _): [:]
            }
        let step = { (index: Int) -> (index: Int, failure: DomainError<AutomationReason>)? in
            let event = timeline[index].event
            event.setIntegerValueField(.eventSourceStateID, value: stateID)
            event.setIntegerValueField(.eventSourceUserData, value: id(index))
            return ([leads[index]].compactMap(\.self) + [event]).firstNonNil { posting in
                switch deliver(posting) {
                case .success: nil
                case .failure(let refusal): (index, refusal)
                }
            }
        }
        let clock = ContinuousClock()
        let start = clock.now
        let instants = timeline.indices.chunked { index in timeline[index].offset }.map { offset, indices in (due: start.advanced(by: offset), indices: indices) }
        let halt: (index: Int, failure: DomainError<AutomationReason>)? = await instants.async.reduce(into: nil) { halt, instant in
            halt =
                switch halt {
                case nil:
                    switch await Result(catching: { try await clock.sleep(until: instant.due, tolerance: .zero) }) {
                    case .success: instant.indices.firstNonNil(step)
                    case .failure: (instant.indices.lowerBound, failure(.cancelled))
                    }
                case let halt?: halt
                }
        }
        let posted = timeline[..<(halt?.index ?? timeline.endIndex)]
        let edges = posted.reversed().lazy.compactMap { sample in Self.contact(of: sample.event).map { held in (event: sample.event, contact: held.contact, release: held.release) } }
        let releases = edges.uniqued { held in held.contact }.compactMap { held in held.release.flatMap { release in held.event.copy().map { copy in (copy, release) } } }
        switch halt {
        case nil: onPosted()
        case .some:
            releases.forEach { copy, release in
                copy.type = release
                _ = deliver(copy)
            }
        }
        let proven = receiver == process ? posted.indices.filter { index in target != nil || posted[index].event.type != .mouseMoved } : []
        let proving: (userData: ClosedRange<Int64>, stateID: Int64)? = proven.last.map { last in
            (id(proven.reversed().prefix { index in Self.contact(of: posted[index].event) == nil }.last ?? last)...id(last), stateID)
        }
        let expired = failure(.unansweredMayHaveRun)
        let observed: Result<Proof, DomainError<AutomationReason>> = await Result { () async throws(DomainError<AutomationReason>) -> Proof in
            switch (halt, barrier) {
            case (let halt?, _): throw halt.failure
            case (nil, _?): try await verify(proving)
            case (nil, nil): try await Task.withTimeout(timeout, expired: expired) { () async throws(DomainError<AutomationReason>) -> Proof in try await verify(proving) }
            }
        }
        let closing: Result<Void, DomainError<AutomationReason>>? = opened.map { activation in
            Result { () throws(DomainError<WindowServerReason>) in try activation.serial.postWindowActivation(windowID: activation.window, receiver: receiver, active: false) }.mapError { error in
                DomainError<AutomationReason>(error)
            }
        }
        let unanswered = DomainError<AutomationReason>(subject: Self.tapSubject, reason: .unanswered)
        let cancelled = failure(.cancelled)
        let settling: Result<Void, DomainError<AutomationReason>>? = await withTaskCancellationShield { () async -> Result<Void, DomainError<AutomationReason>>? in
            switch (barrier?.receipts, posted.lastIndex(where: { _, event in Self.settling.contains(event.type) }).map(id)) {
            case let (receipts?, awaited?):
                await Result { () async throws(DomainError<AutomationReason>) in
                    try await Task.withTimeout(timeout, expired: unanswered) { () async throws(DomainError<AutomationReason>) in
                        try
                            (await receipts.first { receipt in
                                switch receipt {
                                case .success(let receipt): receipt == awaited
                                case .failure: true
                                }
                            } ?? .failure(cancelled)).map { _ in }.get()
                    }
                }
            case (nil, _), (_, nil): nil
            }
        }
        let warping: Result<Void, DomainError<AutomationReason>>? = pointer.map { point in
            Result { () throws(DomainError<WindowServerReason>) in try cursor.warp(to: point) }.mapError { error in DomainError<AutomationReason>(error) }
        }
        return (try observed.get(), DomainError<AutomationReason>.joined([closing?.error, settling?.error, warping?.error], subject: kind.rawValue))
    }

    // --- [RESOLUTION]

    private static func aimed(
        serving: pid_t, window number: CGWindowID?, focusing: CGWindowID?, keyed: (offset: Duration, event: CGEvent)?, connection: ServerConnection
    ) throws(DomainError<AutomationReason>) -> Target {
        let described: InstanceState.Window? = try number.map { number throws(DomainError<AutomationReason>) in
            switch InstanceState.Window.described(number, in: WindowCatalog(connection: connection)) {
            case let described?: described
            case nil: throw .init(subject: "window \(number)", reason: .absent)
            }
        }
        let receiver = described?.owner ?? serving
        let serial = ProcessSerial(process: receiver)
        let unserved = DomainError<AutomationReason>(subject: "window server serial of pid \(receiver)", reason: .absent)
        let window: (number: CGWindowID, origin: CGPoint, stamps: [(field: CGEventField, value: Int64)])? = try described.map { described throws(DomainError<AutomationReason>) in
            switch WindowServerEventConstants.windowNumberField {
            case let field?:
                (
                    described.number, described.frame.origin,
                    [
                        (.eventTargetUnixProcessID, Int64(receiver)), (field, Int64(described.number)), (.mouseEventWindowUnderMousePointer, Int64(described.number)),
                        (.mouseEventWindowUnderMousePointerThatCanHandleThisEvent, Int64(described.number))
                    ]
                )
            case nil: throw .init(subject: "window server event fields", reason: .absent)
            }
        }
        let version: UInt32? = try keyed.map { _ throws(DomainError<AutomationReason>) in
            switch try DomainError<AutomationReason>.catching({ try serial?.owner()?.version }) {
            case let version?: version
            case nil: throw unserved
            }
        }
        let activation: (serial: ProcessSerial, window: CGWindowID)? = try focusing.map { number throws(DomainError<AutomationReason>) in
            switch serial {
            case let serial?: (serial, number)
            case nil: throw unserved
            }
        }
        return Target(receiver: receiver, window: window, version: version, activation: activation)
    }

    private static func screened(
        _ timeline: [(offset: Duration, event: CGEvent)], pointed: Int?, stateID: Int64, for process: pid_t, connection: ServerConnection, subject: String
    ) async throws(DomainError<AutomationReason>) -> (receipts: AsyncStream<Result<Int64, DomainError<AutomationReason>>>, tap: EventTap)? {
        let reserved: Set<SystemShortcut> = try await DomainError<AutomationReason>.catching { try await KeyboardLayout.reservedShortcuts }
        let chord: SystemShortcut? = timeline.lazy.compactMap { _, event in event.systemShortcut }.first(where: reserved.contains)
        let claimed: String? = chord.map { chord in
            let key: String = Key.Special.allCases.first { special in special.codes.key == chord.keyCode }?.rawValue ?? String(chord.keyCode)
            return (Modifier.allCases.filter(chord.modifiers.contains).map(\.rawValue) + [key]).joined(separator: "+")
        }
        let front: pid_t? = try DomainError<AutomationReason>.catching { try ProcessSerial.frontProcess() }.flatMap { front in front == process ? nil : front }
        let focus: pid_t? =
            switch pointed {
            case .some: nil
            case nil: try DomainError<AutomationReason>.catching { try ProcessSerial.keyFocusProcess() }.flatMap { focus in focus == process ? nil : focus }
            }
        let catalog = WindowCatalog(connection: connection)
        let pressed = Set(timeline.filter { _, event in pressing.contains(event.type) }.map(\.event.location))
        let covered = pressed.lazy.filter(\.isFinite).map { point in (point: point, owner: catalog.window(at: point)?.ownerPID) }.first { hit in hit.owner != process }
        return switch (claimed, front, focus, pressed.first { point in !point.isFinite }, covered) {
        case (let chord?, _, _, _, _): throw .init(subject: "\(subject) \(chord)", reason: .systemShortcut)
        case (nil, let front?, _, _, _): throw .init(subject: subject, reason: .frontElsewhere(connection.processDisplayName(of: front)))
        case (nil, nil, let focus?, _, _): throw .init(subject: subject, reason: .keyFocusElsewhere(connection.processDisplayName(of: focus)))
        case (nil, nil, nil, _?, _): throw .init(subject: subject, reason: .outsideWindow)
        case (nil, nil, nil, nil, let hit?):
            throw .init(subject: "\(subject) \(hit.point.x),\(hit.point.y)", reason: .covered(by: hit.owner.flatMap { owner in connection.processDisplayName(of: owner) }))
        case (nil, nil, nil, nil, nil): try barrier(on: Set(timeline.map(\.event.type)).intersection(settling), from: stateID)
        }
    }

    private static func barrier(
        on types: Set<CGEventType>, from stateID: Int64
    ) throws(DomainError<AutomationReason>) -> (receipts: AsyncStream<Result<Int64, DomainError<AutomationReason>>>, tap: EventTap)? {
        try types.first.map { _ throws(DomainError<AutomationReason>) in
            let (receipts, continuation) = AsyncStream.makeStream(of: Result<Int64, DomainError<AutomationReason>>.self)
            let tap = try DomainError<AutomationReason>.catching {
                try EventTap(
                    location: .cgSessionEventTap, eventsOfInterest: types.reduce(0) { mask, type in mask | CGEventMask(1) << type.rawValue }, options: .listenOnly,
                    threadName: "rasm.automation.session-tap"
                ) { type, event in
                    receipt(of: type, event, from: stateID).map { receipt in _ = continuation.yield(receipt) }
                    return .passThrough
                }
            }
            return (receipts, tap)
        }
    }

    // --- [EVENTS]

    private static func receipt(of type: CGEventType, _ event: CGEvent, from stateID: Int64) -> Result<Int64, DomainError<AutomationReason>>? {
        switch (type, event.getIntegerValueField(.eventSourceStateID)) {
        case (.tapDisabledByTimeout, _), (.tapDisabledByUserInput, _): .failure(DomainError<AutomationReason>(subject: tapSubject, reason: .refused))
        case (_, stateID): .success(event.getIntegerValueField(.eventSourceUserData))
        case (_, _): nil
        }
    }

    private static func contact(of event: CGEvent) -> (contact: Input.Contact, release: CGEventType?)? {
        let key = { (release: CGEventType?) in CGKeyCode(exactly: event.getIntegerValueField(.keyboardEventKeycode)).map { code in (contact: Input.Contact.key(.code(code)), release: release) } }
        let button = { (release: CGEventType?) in
            CGMouseButton(rawValue: UInt32(truncatingIfNeeded: event.getIntegerValueField(.mouseEventButtonNumber))).map { button in (contact: Input.Contact.button(button), release: release) }
        }
        return switch event.type {
        case .keyDown: key(.keyUp)
        case .keyUp: key(nil)
        case .leftMouseDown: button(.leftMouseUp)
        case .rightMouseDown: button(.rightMouseUp)
        case .otherMouseDown: button(.otherMouseUp)
        case .leftMouseUp, .rightMouseUp, .otherMouseUp: button(nil)
        default: nil
        }
    }
}
