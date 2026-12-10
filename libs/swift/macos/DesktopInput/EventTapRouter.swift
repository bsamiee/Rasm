@unsafe @preconcurrency internal import CoreFoundation
public import CoreGraphics
internal import Foundation
public import KeyLayout
internal import Synchronization
internal import WindowServer

// --- [TYPES] ---------------------------------------------------------------------------

public enum TapEventKind: Equatable, Hashable, Sendable {
    case flagsChanged
    case keyDown
    case keyUp
    case leftMouseDown
    case leftMouseDragged
    case leftMouseUp
    case otherMouseDown
    case otherMouseDragged
    case otherMouseUp
    case tapDisabledByTimeout
    case tapDisabledByUserInput
}

public struct TapEventSample: Equatable, Hashable, Sendable {
    public let kind: TapEventKind
    public let location: CGPoint
    public let delta: CGVector
    public let keyCode: CGKeyCode?
    public let buttonNumber: Int64
    public let modifiers: Set<Modifier>
    public let timestamp: Duration

    public init(
        kind: TapEventKind,
        location: CGPoint = .zero,
        delta: CGVector = .zero,
        keyCode: CGKeyCode? = nil,
        buttonNumber: Int64 = 0,
        modifiers: Set<Modifier> = [],
        timestamp: Duration = .zero,
    ) {
        self.kind = kind
        self.location = location
        self.delta = delta
        self.keyCode = keyCode
        self.buttonNumber = buttonNumber
        self.modifiers = modifiers
        self.timestamp = timestamp
    }
}

public enum TapCascadeAction: Equatable, Hashable, Sendable {
    case reenableTap
    case cascadeBreakerTripped
}

public struct EventTapPolicy: Equatable, Sendable {
    public let tapLocation: CGEventTapLocation
    public let triggerModifier: Modifier?
    public let middleClickButtonNumber: Int64
    public let enableMiddleClickTrigger: Bool
    public let doubleTapInterval: Duration
    public let dragThreshold: Double
    public let interceptKeyChordsWhileTriggered: Bool
    public let escapeCancelsTrigger: Bool
    public let cascadeDisableLimit: Int
    public let cascadeDisableWindow: Duration

    public static let `default` = Self()
    public static let maxDoubleTapInterval: Duration = .milliseconds(400)

    public init(
        tapLocation: CGEventTapLocation = .cgSessionEventTap,
        triggerModifier: Modifier? = .function,
        middleClickButtonNumber: Int64 = 2,
        enableMiddleClickTrigger: Bool = true,
        doubleTapInterval: Duration = .milliseconds(250),
        dragThreshold: Double = 6.0,
        interceptKeyChordsWhileTriggered: Bool = true,
        escapeCancelsTrigger: Bool = true,
        cascadeDisableLimit: Int = 5,
        cascadeDisableWindow: Duration = .seconds(2),
    ) {
        self.tapLocation = tapLocation
        self.triggerModifier = triggerModifier
        self.middleClickButtonNumber = middleClickButtonNumber
        self.enableMiddleClickTrigger = enableMiddleClickTrigger
        self.doubleTapInterval = min(max(.zero, doubleTapInterval), Self.maxDoubleTapInterval)
        self.dragThreshold = max(0, dragThreshold)
        self.interceptKeyChordsWhileTriggered = interceptKeyChordsWhileTriggered
        self.escapeCancelsTrigger = escapeCancelsTrigger
        self.cascadeDisableLimit = max(1, cascadeDisableLimit)
        self.cascadeDisableWindow = max(.zero, cascadeDisableWindow)
    }
}

// --- [CONSTANTS] -----------------------------------------------------------------------

private let escapeKeyCode: CGKeyCode = Key.Special.escape.codes.key
private let globeKeyCode: CGKeyCode = 0xB3
private let synthesizedFnKeyCodes: Set<CGKeyCode> = Set(
    [
        Key.Special.f1, .f2, .f3, .f5, .f6, .f7, .f8, .f9, .f10, .f11, .f12, .f13, .f14, .f15, .f16,
        .home, .pageUp, .forwardDelete, .end, .pageDown, .left, .right, .down, .up,
    ].map(\.codes.key)
)

// --- [MODELS] --------------------------------------------------------------------------

public struct TapRouterState: Equatable, Sendable {
    public var modifierHeld = false
    public var mouseButtonHeld = false
    public var mouseDragActive = false
    public var mousePressOrigin: CGPoint?
    public var lastModifierRelease: Duration?
    public var secureInputPaused = false
    public var modalLayerActive = false
    public var disableTimestamps: [Duration] = []
    public var isCascadeTripped = false

    public var isTriggered: Bool {
        modifierHeld || mouseButtonHeld
    }

    public init() {}

    public mutating func rearm() {
        disableTimestamps.removeAll()
        isCascadeTripped = false
    }

    public mutating func step(
        sample: TapEventSample,
        policy: EventTapPolicy,
        secureInputActive: Bool,
    ) -> (events: [InputEvent], swallow: Bool) {
        let transition = advance(sample: sample, policy: policy, secureInputActive: secureInputActive)
        return (transition.events, transition.swallow)
    }

    public mutating func advance(
        sample: TapEventSample,
        policy: EventTapPolicy,
        secureInputActive: Bool,
    ) -> (events: [InputEvent], swallow: Bool, action: TapCascadeAction?) {
        if sample.kind == .tapDisabledByTimeout || sample.kind == .tapDisabledByUserInput {
            let cancelled = cancelActiveTriggers(at: sample.location, policy: policy)
            let cutoff = sample.timestamp - policy.cascadeDisableWindow
            disableTimestamps = disableTimestamps.filter { timestamp in timestamp >= cutoff } + [sample.timestamp]
            if disableTimestamps.count >= policy.cascadeDisableLimit {
                isCascadeTripped = true
                return (cancelled, false, .cascadeBreakerTripped)
            }
            return (cancelled, false, isCascadeTripped ? nil : .reenableTap)
        }

        if secureInputActive {
            let prefix: [InputEvent] = secureInputPaused ? [] : [.secureInputChanged(enabled: true)]
            secureInputPaused = true
            return (prefix + cancelActiveTriggers(at: sample.location, policy: policy), false, nil)
        }

        let resumeEvents: [InputEvent] = secureInputPaused ? [.secureInputChanged(enabled: false)] : []
        secureInputPaused = false
        if modalLayerActive {
            return (resumeEvents + cancelActiveTriggers(at: sample.location, policy: policy), false, nil)
        }

        let (stepEvents, swallow): ([InputEvent], Bool) =
            switch sample.kind {
                case .flagsChanged:
                    (handleFlagsChanged(sample, policy: policy), false)
                case .otherMouseDown where policy.enableMiddleClickTrigger && sample.buttonNumber == policy.middleClickButtonNumber:
                    (handleMiddleMouseDown(sample), true)
                case .otherMouseDragged where mouseButtonHeld && sample.buttonNumber == policy.middleClickButtonNumber:
                    (handleMiddleMouseDragged(sample, policy: policy), true)
                case .otherMouseUp where mouseButtonHeld && sample.buttonNumber == policy.middleClickButtonNumber:
                    (handleMiddleMouseUp(sample), true)
                case .keyDown where policy.escapeCancelsTrigger && isTriggered && sample.keyCode == escapeKeyCode:
                    (cancelActiveTriggers(at: sample.location, policy: policy), true)
                case .keyDown where policy.interceptKeyChordsWhileTriggered && isTriggered:
                    if let keyCode = sample.keyCode {
                        ([.keyChord(SystemShortcut(keyCode: keyCode, modifiers: sample.modifiers))], true)
                    } else {
                        ([], false)
                    }
                default:
                    ([], false)
            }
        return (resumeEvents + stepEvents, swallow, nil)
    }

    private mutating func handleFlagsChanged(_ sample: TapEventSample, policy: EventTapPolicy) -> [InputEvent] {
        guard let trigger = policy.triggerModifier else { return [] }
        let triggerPressed = effectiveModifiers(for: sample).contains(trigger)
        switch (triggerPressed, modifierHeld) {
            case (true, false):
                modifierHeld = true
                let isDoubleTap =
                    lastModifierRelease.map { released in
                        sample.timestamp - released <= policy.doubleTapInterval
                    } ?? false
                return [
                    .modifierTrigger(
                        ModifierTriggerEvent(
                            modifier: trigger,
                            phase: .began,
                            isDoubleTap: isDoubleTap,
                            cursorLocation: sample.location,
                            activeModifiers: sample.modifiers,
                        )
                    )
                ]
            case (false, true):
                modifierHeld = false
                lastModifierRelease = sample.timestamp
                return [
                    .modifierTrigger(
                        ModifierTriggerEvent(
                            modifier: trigger,
                            phase: .ended,
                            cursorLocation: sample.location,
                            activeModifiers: sample.modifiers,
                        )
                    )
                ]
            default:
                return []
        }
    }

    private mutating func handleMiddleMouseDown(_ sample: TapEventSample) -> [InputEvent] {
        mouseButtonHeld = true
        mouseDragActive = false
        mousePressOrigin = sample.location
        return [
            .mouseTrigger(
                MouseTriggerEvent(
                    buttonNumber: sample.buttonNumber,
                    phase: .began,
                    location: sample.location,
                    modifiers: sample.modifiers,
                )
            )
        ]
    }

    private mutating func handleMiddleMouseDragged(_ sample: TapEventSample, policy: EventTapPolicy) -> [InputEvent] {
        if !mouseDragActive, let origin = mousePressOrigin {
            let distance = hypot(sample.location.x - origin.x, sample.location.y - origin.y)
            mouseDragActive = distance >= policy.dragThreshold
        }
        guard mouseDragActive else { return [] }
        return [
            .mouseTrigger(
                MouseTriggerEvent(
                    buttonNumber: sample.buttonNumber,
                    phase: .changed,
                    location: sample.location,
                    delta: sample.delta,
                    modifiers: sample.modifiers,
                )
            )
        ]
    }

    private mutating func handleMiddleMouseUp(_ sample: TapEventSample) -> [InputEvent] {
        mouseButtonHeld = false
        mouseDragActive = false
        mousePressOrigin = nil
        return [
            .mouseTrigger(
                MouseTriggerEvent(
                    buttonNumber: sample.buttonNumber,
                    phase: .ended,
                    location: sample.location,
                    modifiers: sample.modifiers,
                )
            )
        ]
    }

    private mutating func cancelActiveTriggers(at location: CGPoint, policy: EventTapPolicy) -> [InputEvent] {
        let modifierEvent: [InputEvent] =
            if modifierHeld, let modifier = policy.triggerModifier {
                [.modifierTrigger(ModifierTriggerEvent(modifier: modifier, phase: .cancelled, cursorLocation: location))]
            } else {
                []
            }
        let mouseEvent: [InputEvent] =
            if mouseButtonHeld {
                [.mouseTrigger(MouseTriggerEvent(buttonNumber: policy.middleClickButtonNumber, phase: .cancelled, location: location))]
            } else {
                []
            }
        modifierHeld = false
        mouseButtonHeld = false
        mouseDragActive = false
        mousePressOrigin = nil
        return modifierEvent + mouseEvent
    }

    private func effectiveModifiers(for sample: TapEventSample) -> Set<Modifier> {
        guard let keyCode = sample.keyCode, keyCode != globeKeyCode, synthesizedFnKeyCodes.contains(keyCode) else {
            return sample.modifiers
        }
        return sample.modifiers.subtracting([.function])
    }
}

// --- [SERVICES] ------------------------------------------------------------------------

package struct EventTapClient: Sendable {
    package var start:
        @Sendable (
            CGEventTapLocation,
            CGEventMask,
            @escaping @Sendable (TapEventSample) -> Bool,
        ) throws(DesktopInputError) -> @Sendable () -> Void
    package var isSecureInputActive: @Sendable () -> Bool
    package var reenable: @Sendable () -> Void

    package init(
        start:
            @escaping @Sendable (
                CGEventTapLocation,
                CGEventMask,
                @escaping @Sendable (TapEventSample) -> Bool,
            ) throws(DesktopInputError) -> @Sendable () -> Void = { _, _, _ in {} },
        isSecureInputActive: @escaping @Sendable () -> Bool = { false },
        reenable: @escaping @Sendable () -> Void = {},
    ) {
        self.start = start
        self.isSecureInputActive = isSecureInputActive
        self.reenable = reenable
    }

    package static let live = Self(
        start: { location, mask, handler throws(DesktopInputError) in
            try LiveCGEventTapRegistry.start(location: location, mask: mask, handler: handler)
        },
        isSecureInputActive: {
            isSecureInputEnabled()
        },
        reenable: {
            LiveCGEventTapRegistry.reenable()
        },
    )
}

private enum LiveCGEventTapRegistry {
    private struct Registration: Sendable {
        var port: CFMachPort?
        let handler: @Sendable (TapEventSample) -> Bool
    }

    private struct RegistryState: Sendable {
        var nextToken: UInt = 1
        var registrations: [UInt: Registration] = [:]
    }

    private final class RunLoopSourceBox: Sendable {
        private let source: Mutex<RunLoopSource?>

        init(_ source: consuming RunLoopSource) {
            self.source = Mutex(source)
        }

        func invalidate() {
            source.withLock { slot in
                slot = nil
            }
        }
    }

    private static let state = Mutex(RegistryState())

    static func reenable() {
        let ports = state.withLock { current in
            current.registrations.values.compactMap(\.port)
        }
        for port in ports {
            CGEvent.tapEnable(tap: port, enable: true)
        }
    }

    static func start(
        location: CGEventTapLocation,
        mask: CGEventMask,
        handler: @escaping @Sendable (TapEventSample) -> Bool,
    ) throws(DesktopInputError) -> @Sendable () -> Void {
        let token = state.withLock { current in
            let assigned = current.nextToken
            current.nextToken &+= 1
            current.registrations[assigned] = Registration(port: nil, handler: handler)
            return assigned
        }
        let context = unsafe UnsafeMutableRawPointer(bitPattern: token)
        guard
            let port = unsafe CGEvent.tapCreate(
                tap: location,
                place: .headInsertEventTap,
                options: .defaultTap,
                eventsOfInterest: mask,
                callback: cgEventTapTrampoline,
                userInfo: context,
            )
        else {
            _ = state.withLock { current in current.registrations.removeValue(forKey: token) }
            throw DesktopInputError(subject: "CGEventTapCreate", reason: .eventTapCreationFailed)
        }
        let dedicatedLoop = spawnDedicatedRunLoop()
        guard let source = RunLoopSource(port: port, runLoop: dedicatedLoop ?? CFRunLoopGetMain()) else {
            CFMachPortInvalidate(port)
            if let dedicatedLoop {
                CFRunLoopStop(dedicatedLoop)
            }
            _ = state.withLock { current in current.registrations.removeValue(forKey: token) }
            throw DesktopInputError(subject: "CFMachPortCreateRunLoopSource", reason: .eventTapCreationFailed)
        }
        state.withLock { current in
            current.registrations[token]?.port = port
        }
        CGEvent.tapEnable(tap: port, enable: true)
        let sourceBox = RunLoopSourceBox(source)
        return { @Sendable in
            sourceBox.invalidate()
            if let dedicatedLoop {
                CFRunLoopStop(dedicatedLoop)
            }
            _ = state.withLock { current in current.registrations.removeValue(forKey: token) }
        }
    }

    @unsafe
    static func dispatch(type: CGEventType, event: CGEvent, context: UnsafeMutableRawPointer?) -> Unmanaged<CGEvent>? {
        guard let context = unsafe context else { return unsafe Unmanaged.passUnretained(event) }
        let token = UInt(bitPattern: context)
        let entry = state.withLock { current in current.registrations[token] }
        guard let entry, let sample = sampleFromCGEvent(type: type, event: event) else {
            return unsafe Unmanaged.passUnretained(event)
        }
        let swallowed = entry.handler(sample)
        return swallowed ? nil : unsafe Unmanaged.passUnretained(event)
    }

    private static func spawnDedicatedRunLoop() -> CFRunLoop? {
        let ready = DispatchSemaphore(value: 0)
        let captured = Mutex<CFRunLoop?>(nil)
        let thread = Thread {
            guard let loop = CFRunLoopGetCurrent() else {
                ready.signal()
                return
            }
            var sourceContext = unsafe CFRunLoopSourceContext()
            let keepAlive = unsafe CFRunLoopSourceCreate(nil, 0, &sourceContext).map { source in
                RunLoopSource(source: source, runLoop: loop)
            }
            captured.withLock { slot in slot = loop }
            ready.signal()
            withExtendedLifetime(keepAlive) {
                CFRunLoopRun()
            }
        }
        thread.name = "rasm.desktopinput.eventtap"
        thread.qualityOfService = .userInteractive
        thread.start()
        ready.wait()
        return captured.withLock { $0 }
    }
}

public final class EventTapRouter: Sendable {
    // --- [STATE]

    private struct RouterState: Sendable {
        var machine = TapRouterState()
        var stopTap: (@Sendable () -> Void)?
    }

    // --- [PROPERTIES]

    public let policy: EventTapPolicy
    public let latestSamples = LatestSampleMailbox<TapEventSample>()
    private let client: EventTapClient
    private let state = Mutex(RouterState())
    private let broadcaster = InputEventBroadcaster()

    // --- [INITIALIZATION]

    public convenience init(policy: EventTapPolicy = .default) {
        self.init(client: .live, policy: policy)
    }

    package init(client: EventTapClient, policy: EventTapPolicy = .default) {
        self.policy = policy
        self.client = client
    }

    deinit {
        stop()
    }

    // --- [LIFECYCLE]

    public func start() throws(DesktopInputError) {
        let alreadyRunning = state.withLock { current in current.stopTap != nil }
        guard !alreadyRunning else { return }
        let mask = Self.eventMask(for: policy)
        let stop = try client.start(policy.tapLocation, mask) { [weak self] sample in
            self?.process(sample) ?? false
        }
        state.withLock { current in
            current.stopTap = stop
        }
    }

    public func stop() {
        let stopper = state.withLock { current in current.stopTap.take() }
        stopper?()
    }

    public var isRunning: Bool {
        state.withLock { current in current.stopTap != nil }
    }

    public var isCascadeTripped: Bool {
        state.withLock { current in current.machine.isCascadeTripped }
    }

    public func rearm() {
        state.withLock { current in
            current.machine.rearm()
        }
        client.reenable()
    }

    public func setModalLayerActive(_ active: Bool) {
        let cancelled = state.withLock { current -> [InputEvent] in
            current.machine.modalLayerActive = active
            guard active else { return [] }
            return current.machine.advance(
                sample: TapEventSample(kind: .flagsChanged),
                policy: policy,
                secureInputActive: client.isSecureInputActive(),
            ).events
        }
        broadcaster.yield(cancelled)
    }

    // --- [PROCESSING]

    @discardableResult
    public func process(_ sample: TapEventSample) -> Bool {
        latestSamples.post(sample)
        let secureActive = client.isSecureInputActive()
        let policy = policy
        let (events, swallow, action) = state.withLock { current in
            current.machine.advance(sample: sample, policy: policy, secureInputActive: secureActive)
        }
        if action == .reenableTap {
            client.reenable()
        }
        broadcaster.yield(events)
        return swallow
    }

    public func events() -> AsyncStream<InputEvent> {
        broadcaster.events()
    }

    // --- [MASK]

    public static func eventMask(for policy: EventTapPolicy) -> CGEventMask {
        let modifierEvents: [CGEventType] = policy.triggerModifier != nil ? [.flagsChanged] : []
        let mouseTriggerEvents: [CGEventType] =
            policy.enableMiddleClickTrigger ? [.otherMouseDown, .otherMouseDragged, .otherMouseUp] : []
        let types: [CGEventType] =
            [
                .keyDown,
                .keyUp,
                .leftMouseDown,
                .leftMouseDragged,
                .leftMouseUp,
            ] + modifierEvents + mouseTriggerEvents
        return types.reduce(CGEventMask(0)) { combined, eventType in
            combined | (CGEventMask(1) << eventType.rawValue)
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

private let cgEventTapTrampoline: @convention(c) (CGEventTapProxy, CGEventType, CGEvent, UnsafeMutableRawPointer?) -> Unmanaged<CGEvent>? = {
    _,
    type,
    event,
    userInfo in
    unsafe LiveCGEventTapRegistry.dispatch(type: type, event: event, context: userInfo)
}

private func sampleFromCGEvent(type: CGEventType, event: CGEvent) -> TapEventSample? {
    let kind: TapEventKind? =
        switch type {
            case .flagsChanged: .flagsChanged
            case .keyDown: .keyDown
            case .keyUp: .keyUp
            case .leftMouseDown: .leftMouseDown
            case .leftMouseDragged: .leftMouseDragged
            case .leftMouseUp: .leftMouseUp
            case .otherMouseDown: .otherMouseDown
            case .otherMouseDragged: .otherMouseDragged
            case .otherMouseUp: .otherMouseUp
            case .tapDisabledByTimeout: .tapDisabledByTimeout
            case .tapDisabledByUserInput: .tapDisabledByUserInput
            default: nil
        }
    guard let kind else { return nil }
    let flags = event.flags
    let modifiers = Set(Modifier.allCases.filter { modifier in flags.contains(modifier.key.logicalFlag) })
    let rawCode = event.getIntegerValueField(.keyboardEventKeycode)
    let keyCode: CGKeyCode? = (kind == .keyDown || kind == .keyUp || kind == .flagsChanged) ? CGKeyCode(exactly: rawCode) : nil
    let delta = CGVector(
        dx: event.getDoubleValueField(.mouseEventDeltaX),
        dy: event.getDoubleValueField(.mouseEventDeltaY),
    )
    return TapEventSample(
        kind: kind,
        location: event.location,
        delta: delta,
        keyCode: keyCode,
        buttonNumber: event.getIntegerValueField(.mouseEventButtonNumber),
        modifiers: modifiers,
        timestamp: .nanoseconds(Int64(bitPattern: UInt64(event.timestamp))),
    )
}
