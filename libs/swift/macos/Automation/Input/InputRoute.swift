import AppKit
import AsyncAlgorithms
import Carbon.HIToolbox
import Concurrency
@unsafe @preconcurrency import CoreFoundation
package import CoreGraphics
package import Encoding
import Logging
import Privacy
import Processes
import SPI.SkyLight
import System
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
        let registered: SessionEventTap? = unsafe info.map { (info: UnsafeMutableRawPointer) -> SessionEventTap in unsafe Unmanaged<SessionEventTap>.fromOpaque(info).takeUnretainedValue() }
        switch (type, registered) {
            case (.tapDisabledByTimeout, let tap?), (.tapDisabledByUserInput, let tap?): tap.continuation.yield(.failure(ApplicationFailure(subject: "session event tap", reason: .refused)))
            case (_, let tap?) where event.getIntegerValueField(.eventSourceStateID) == tap.stateID: tap.continuation.yield(.success(event.getIntegerValueField(.eventSourceUserData)))
            case (_, _): break
        }
        return unsafe Unmanaged.passUnretained(event)
    }

    let stateID: Int64
    let continuation: AsyncStream<Result<Int64, ApplicationFailure>>.Continuation

    private init(stateID: Int64, continuation: AsyncStream<Result<Int64, ApplicationFailure>>.Continuation) {
        (self.stateID, self.continuation) = (stateID, continuation)
    }

    static func events(of types: Set<CGEventType>, from stateID: Int64) throws(ApplicationFailure) -> AsyncStream<Result<Int64, ApplicationFailure>> {
        let (events, continuation) = AsyncStream<Result<Int64, ApplicationFailure>>.makeStream()
        let tap = SessionEventTap(stateID: stateID, continuation: continuation)
        let mask: CGEventMask = types.reduce(0) { (mask: CGEventMask, type: CGEventType) -> CGEventMask in mask | CGEventMask(1) << type.rawValue }
        let port: CFMachPort? = unsafe CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            options: .listenOnly,
            eventsOfInterest: mask,
            callback: report,
            userInfo: Unmanaged.passUnretained(tap).toOpaque(),
        )
        let source: CFRunLoopSource? = port.flatMap { (port: CFMachPort) -> CFRunLoopSource? in CFMachPortCreateRunLoopSource(nil, port, 0) }
        guard let port, let source else {
            if let port { CFMachPortInvalidate(port) }
            throw ApplicationFailure(subject: "session event tap", reason: .refused)
        }
        continuation.onTermination = { (_: AsyncStream<Result<Int64, ApplicationFailure>>.Continuation.Termination) -> Void in
            DispatchQueue.main.async {
                withExtendedLifetime(tap) {
                    CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes)
                    CFMachPortInvalidate(port)
                }
            }
        }
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        return events
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension InputRoute {
    func post<Proof>(
        _ timeline: [(offset: Duration, event: CGEvent)],
        to process: pid_t,
        from source: CGEventSource,
        clock: some Clock<Duration> & Sendable,
        observing: (_ proving: (userData: ClosedRange<Int64>, stateID: Int64)?) async throws(ApplicationFailure) -> Proof,
    ) async throws(ApplicationFailure) -> (proof: Proof, restoration: ApplicationFailure?) {
        let subject = kind.rawValue
        let cancelled = ApplicationFailure(subject: subject, reason: .cancelled)
        do throws(PrivacyFailure) { try Permission.postEvent.check() } catch { throw ApplicationFailure(subject: subject, reason: .privacy(error)) }
        let (number, focused, tapped, serving): (CGWindowID?, CGWindowID?, Bool, pid_t?) =
            switch self {
                case .process(let receiver): (nil, nil, false, receiver)
                case .window(let number): (number, nil, false, nil)
                case .focused(let number): (number, number, false, nil)
                case .system: (nil, nil, true, nil)
            }
        let keys: Set<CGEventType> = [.keyDown, .keyUp, .flagsChanged]
        let releases: Set<CGEventType> = [.leftMouseUp, .rightMouseUp, .otherMouseUp]
        let presses: Set<CGEventType> = [.leftMouseDown, .rightMouseDown, .otherMouseDown, .scrollWheel]
        let types: Set<CGEventType> = Set(timeline.map { _, event in event.type })
        let pointing: Bool = !types.isSubset(of: keys)
        let keyed: Bool = !types.isDisjoint(with: keys)
        let authenticated: Bool = keyed && !tapped
        let hotKeys: Result<Set<SIMD2<Int>>, ApplicationFailure> =
            if tapped, types.contains(.keyDown) {
                await MainActor.run { Result { () throws(ApplicationFailure) in try KeyboardLayout.symbolicHotKeys } }
            } else {
                .success([])
            }
        let chords: Set<SIMD2<Int>> = try hotKeys.get()
        let claimed: [String] = timeline.compactMap { _, event in
            let keyCode = Int(event.getIntegerValueField(.keyboardEventKeycode))
            guard event.type == .keyDown, keyCode != Int(unmappedKeyCode) else { return nil }
            let held: [Modifier] = Modifier.allCases.filter { modifier in event.flags.contains(modifier.key.flag) }
            let function: Int = event.flags.contains(.maskSecondaryFn) ? kEventKeyModifierFnMask : 0
            let chord = SIMD2(keyCode, held.reduce(function) { state, modifier in state | Int(modifier.key.state) << 8 })
            return chords.contains(chord) ? "key \(chord.x)+\(held.map(\.rawValue).joined(separator: "+"))" : nil
        }
        guard claimed.isEmpty else { throw ApplicationFailure(subject: claimed.joined(separator: ", "), reason: .systemShortcut) }
        let holders: (front: Result<pid_t?, ApplicationFailure>, keyFocus: Result<pid_t?, ApplicationFailure>)? = tapped ? WindowServerConnection.focusedProcesses() : nil
        let focus: (front: pid_t?, keyFocus: pid_t?)? = try holders.map { held throws(ApplicationFailure) in (try held.front.get(), try held.keyFocus.get()) }
        if let focus, pointing, focus.front != process {
            throw ApplicationFailure(subject: subject, reason: .frontElsewhere(focus.front.flatMap(ProcessInstance.name(of:))))
        }
        if let focus, keyed, focus.keyFocus != process {
            throw ApplicationFailure(subject: subject, reason: .keyFocusElsewhere(focus.keyFocus.flatMap(ProcessInstance.name(of:))))
        }
        for (_, event) in timeline where tapped && presses.contains(event.type) {
            let hit: (number: CGWindowID, connection: SLSConnectionID)? = try WindowServerConnection.window(at: event.location)
            let owner: pid_t? = try hit.flatMap { (hit: (number: CGWindowID, connection: SLSConnectionID)) throws(ApplicationFailure) -> pid_t? in
                try WindowServerConnection.owner(of: hit.connection)?.process
            }
            guard owner == process else {
                throw ApplicationFailure(subject: "\(subject) \(Int(event.location.x)),\(Int(event.location.y))", reason: .covered(by: owner.flatMap(ProcessInstance.name(of:))))
            }
        }
        let target: InstanceState.Window? = try number.map { number throws(ApplicationFailure) in
            guard let described = InstanceState.Window.all(.optionIncludingWindow, relativeTo: number).first else {
                throw ApplicationFailure(subject: "window \(number)", reason: .absent)
            }
            return described
        }
        let origin: CGPoint? = target?.frame.origin
        let receiver: pid_t = target?.owner ?? serving ?? process
        let stamps: [(field: CGEventField, value: Int64)] =
            number.map { number in
                [
                    (.eventTargetUnixProcessID, Int64(receiver)), (windowNumberField, Int64(number)), (.mouseEventWindowUnderMousePointer, Int64(number)),
                    (.mouseEventWindowUnderMousePointerThatCanHandleThisEvent, Int64(number)),
                ]
            } ?? []
        let pointer: CGPoint? = tapped && !types.isDisjoint(with: releases) ? CGEvent(source: nil)?.location : nil
        let stateID = Int64(source.sourceStateID.rawValue)
        let sessionReleases: AsyncStream<Result<Int64, ApplicationFailure>>? = try pointer.map { (_: CGPoint) throws(ApplicationFailure) -> AsyncStream<Result<Int64, ApplicationFailure>> in
            try SessionEventTap.events(of: releases.intersection(types), from: stateID)
        }
        let serial: ProcessSerialNumber? = ProcessSerialNumber(process: receiver)
        let unserved = ApplicationFailure(subject: "window server serial of pid \(receiver)", reason: .absent)
        let version: UInt32? = try authenticated ? serial?.owner()?.version : nil
        guard version != nil || !authenticated else { throw unserved }
        let activating: (window: CGWindowID, serial: ProcessSerialNumber)? = try focused.map { (window: CGWindowID) throws(ApplicationFailure) in
            guard let serial else { throw unserved }
            return (window, serial)
        }
        let receivingIsActive = { () throws(ApplicationFailure) -> Bool in
            try WindowServerConnection.focusedProcesses().front.get().map { front in front == receiver } ?? (NSRunningApplication(processIdentifier: receiver)?.isActive == true)
        }
        let modifiers: [CGKeyCode: CGEventFlags] = Dictionary(uniqueKeysWithValues: Modifier.allCases.map { modifier in (modifier.key.code, modifier.key.flag) })
        let edges: [(contact: SIMD2<Int64>, down: Bool)?] = timeline.map { _, event in
            let code: Int64 = event.getIntegerValueField(.keyboardEventKeycode)
            let button: Int64 = event.getIntegerValueField(.mouseEventButtonNumber)
            return switch event.type {
                case .keyDown, .keyUp: (SIMD2(0, code), event.type == .keyDown)
                case .flagsChanged: modifiers[CGKeyCode(truncatingIfNeeded: code)].map { flag in (SIMD2(0, code), event.flags.contains(flag)) }
                case .leftMouseDown, .rightMouseDown, .otherMouseDown: (SIMD2(1, button), true)
                case .leftMouseUp, .rightMouseUp, .otherMouseUp: (SIMD2(1, button), false)
                case .tabletProximity: (SIMD2(2, 0), event.getIntegerValueField(.tabletProximityEventEnterProximity) != 0)
                default: nil
            }
        }
        let releasing: Bool = !edges.isEmpty && edges.allSatisfy { edge in edge?.down == false }
        guard !Task.isCancelled || releasing else { throw cancelled }
        let activation: (serial: ProcessSerialNumber, record: CGEvent)? = try activating.flatMap { (activating: (window: CGWindowID, serial: ProcessSerialNumber)) throws(ApplicationFailure) in
            guard try !receivingIsActive() else { return nil }
            guard let record = CGEvent(source: nil) else { throw ApplicationFailure(subject: subject, reason: .refused) }
            record.type = appKitDefinedEventType
            record.setIntegerValueField(windowNumberField, value: Int64(activating.window))
            record.setIntegerValueField(compoundSubtypeField, value: Int64(NSEvent.EventSubtype.applicationActivated.rawValue))
            return (activating.serial, record)
        }
        let deliver = { (activation: (serial: ProcessSerialNumber, record: CGEvent)) -> CGError in
            var serial: ProcessSerialNumber = activation.serial
            return unsafe SLPSPostEventRecordTo(&serial, SLEventRecordPointer(activation.record))
        }
        let opened: CGError = activation.map(deliver) ?? .success
        guard opened == .success else { throw ApplicationFailure(subject: subject, reason: .windowServer(opened)) }
        let mouseDowns: Set<CGEventType> = [.leftMouseDown, .rightMouseDown, .otherMouseDown]
        let start = clock.now
        var walked: ApplicationFailure?
        var hovered = false
        var held: Set<SIMD2<Int64>> = []
        var proving: (userData: ClosedRange<Int64>, edge: Bool)?
        var postedRelease: Int64?
        for ((offset, event), edge) in zip(timeline, edges) {
            if walked == nil {
                do { try await clock.sleep(until: start.advanced(by: offset), tolerance: nil) } catch { walked = cancelled }
                if Task.isCancelled { walked = cancelled }
            }
            guard walked == nil || releasing || (edge.map { edge in !edge.down && held.contains(edge.contact) } ?? false) else { continue }
            let isKey = keys.contains(event.type)
            let local: CGPoint = origin.map { origin in CGPoint(x: event.location.x - origin.x, y: event.location.y - origin.y) } ?? event.location
            if origin != nil, !tapped, !hovered, mouseDowns.contains(event.type),
                let enter = CGEvent(mouseEventSource: source, mouseType: .mouseMoved, mouseCursorPosition: event.location, mouseButton: .left)
            {
                enter.flags = event.flags
                for (field, value) in stamps { enter.setIntegerValueField(field, value: value) }
                SLEventSetWindowLocation(enter, local)
                enter.postToPid(receiver)
                hovered = true
            }
            source.userData += 1
            event.setSource(source)
            if origin != nil, !isKey {
                for (field, value) in stamps { event.setIntegerValueField(field, value: value) }
                SLEventSetWindowLocation(event, local)
            }
            if isKey, let version {
                guard let message = unsafe SLSEventAuthenticationMessage(eventRecord: SLEventRecordPointer(event), pid: receiver, version: version) else {
                    walked = walked ?? ApplicationFailure(subject: "\(subject) authentication", reason: .refused)
                    continue
                }
                SLEventSetAuthenticationMessage(event, message)
            }
            if tapped { event.post(tap: .cghidEventTap) } else { event.postToPid(receiver) }
            if !isKey {
                postings.debug(
                    "posted",
                    metadata: [
                        "type": "\(event.type.rawValue, privacy: .public)", "route": "\(String(describing: self), privacy: .public)", "pid": "\(receiver, privacy: .public)",
                        "window": "\(number ?? kCGNullWindowID, privacy: .public)", "location": "\(Double(event.location.x), privacy: .private),\(Double(event.location.y), privacy: .private)",
                        "local": "\(Double(local.x), privacy: .private),\(Double(local.y), privacy: .private)",
                    ],
                )
            }
            switch edge {
                case .some(let edge) where edge.down: held.insert(edge.contact)
                case .some(let edge): held.remove(edge.contact)
                case .none: break
            }
            if releases.contains(event.type) { postedRelease = source.userData }
            if !tapped || event.type != .mouseMoved {
                proving =
                    switch (proving, edge) {
                        case (.some(let run), .none) where !run.edge: (run.userData.lowerBound...source.userData, false)
                        case (_, _): (source.userData...source.userData, edge != nil)
                    }
            }
        }
        let observed: Result<Proof, ApplicationFailure>
        do throws(ApplicationFailure) {
            if let walked, !releasing { throw walked }
            guard !Task.isCancelled || releasing else { throw cancelled }
            observed = .success(try await observing(receiver == process ? proving.map { run in (userData: run.userData, stateID: stateID) } : nil))
        } catch {
            observed = .failure(error)
        }
        let closed: Result<CGError, ApplicationFailure> = Result { () throws(ApplicationFailure) in
            guard let activation, try !receivingIsActive() else { return .success }
            activation.record.setIntegerValueField(compoundSubtypeField, value: Int64(NSEvent.EventSubtype.applicationDeactivated.rawValue))
            return deliver(activation)
        }
        let released: Result<Int64, ApplicationFailure>? = await withTaskCancellationShield { () async -> Result<Int64, ApplicationFailure>? in
            guard let sessionReleases, let postedRelease else { return nil }
            let unanswered = ApplicationFailure(subject: "session event tap", reason: .unanswered)
            return await Result { () async throws(ApplicationFailure) -> Int64 in
                try await Task.withTimeout(messagingTimeout, expired: unanswered, clock: clock) { () async throws(ApplicationFailure) -> Int64 in
                    let seen: Result<Int64, ApplicationFailure>? = await sessionReleases.first { (seen: Result<Int64, ApplicationFailure>) -> Bool in
                        if case .success(let userData) = seen { userData == postedRelease } else { true }
                    }
                    return try (seen ?? .failure(unanswered)).get()
                }
            }
        }
        let restored: Bool =
            pointer.map { (pointer: CGPoint) -> Bool in
                let suppression: TimeInterval = source.localEventsSuppressionInterval
                source.localEventsSuppressionInterval = 0
                defer { source.localEventsSuppressionInterval = suppression }
                return CGWarpMouseCursorPosition(pointer) == .success
            } ?? true
        let unclosed: ApplicationFailure? =
            switch closed {
                case .success(.success): nil
                case .success(let refused): ApplicationFailure(subject: subject, reason: .windowServer(refused))
                case .failure(let failure): failure
            }
        let unreleased: ApplicationFailure? = if case .failure(let failure)? = released { failure } else { nil }
        let unrestored: ApplicationFailure? = restored ? nil : ApplicationFailure(subject: "pointer restore", reason: .refused)
        return (try observed.get(), unclosed ?? unreleased ?? unrestored)
    }
}
