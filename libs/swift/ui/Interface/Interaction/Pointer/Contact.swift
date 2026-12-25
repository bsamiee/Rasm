public import AppKit
public import CoreGraphics
internal import Desktop
public import Foundation
internal import MemberwiseInit
public import Pointer
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct Contact: Equatable, Sendable {
    @MemberwiseInit(.public) public struct Rule: Equatable, Sendable {
        public static let drawing = Self(pressureBehavior: .primaryGeneric, tools: [.unknown, .pen, .eraser], isCancelledByScrolling: false, coalescesMovement: false)

        @MainActor public static let hold = {
            let press = NSPressGestureRecognizer(target: nil, action: nil)
            return Self(duration: press.minimumPressDuration, allowableMovement: press.allowableMovement)
        }()

        public var buttons: MouseButton.Mask = .left
        public var stage: Int = 1
        public var duration: TimeInterval = 0
        public var allowableMovement: CGFloat? = nil
        public var pressureFallback: TimeInterval? = 0.6
        public var pressureBehavior: NSEvent.PressureBehavior? = nil
        public var tools: Set<NSEvent.PointingDeviceType> = [.unknown, .pen, .cursor, .eraser]
        public var isExclusive: Bool = false
        public var isCancelledByEscape: Bool = true
        public var isCancelledByScrolling: Bool = true
        public var coalescesMovement: Bool = true

        fileprivate var followsPressure: Bool { stage > 1 || pressureBehavior != nil }

        func delay(hasStages: Bool) -> TimeInterval? { hasStages || stage <= 1 ? duration : pressureFallback.map { max($0, duration) } }
    }

    public let start: CGPoint
    public let location: CGPoint
    public let localLocation: CGPoint
    public var translation: CGSize = .zero
    public var velocity: CGVector = .zero
    public let timestamp: TimeInterval
    public var duration: TimeInterval = 0
    public var button: MouseButton = .left
    public var modifiers: EventModifiers = []
    public var pressure: CGFloat = 1
    public var stage: Int = 1
    public var stageTransition: CGFloat = 0
    public var pen: Pen? = nil
}

enum ContactPress: CaseIterable, Sendable {
    case absent
    case held
    case foreign

    func next(from state: NSGestureRecognizer.State, on phase: MouseButton.Phase, isOwn: Bool, isMet: Bool) -> NSGestureRecognizer.State? {
        switch (state, phase, isOwn, self) {
        case (.possible, .down, true, .absent) where isMet, (.possible, .dragged, true, .held) where isMet: .began
        case (.began, .dragged, true, .held), (.changed, .dragged, true, .held): .changed
        case (.began, .up, true, .held), (.changed, .up, true, .held): .ended
        case (.began, .up, true, _), (.changed, .up, true, _): .cancelled
        case (.possible, .up, true, _), (.possible, .up, false, .absent): .failed
        default: nil
        }
    }
}

@MainActor struct ContactInterruption {
    private let window: WindowObservation
    private let escape: EventMonitor?

    init(in window: NSWindow, since timestamp: TimeInterval, cancelsOnEscape: Bool, cancel: @escaping @MainActor (Drag.Session.ReleaseReason) -> Bool) {
        self.window = WindowObservation(
            for: window,
            onInterruption: { interruption in
                switch interruption {
                case .application: _ = cancel(.applicationResigned)
                case .window, .visibility, .display: _ = cancel(.windowInvalidated)
                }
            })
        escape = cancelsOnEscape ? EventMonitor.escape(in: window, since: timestamp) { cancel(.escapeKey) } : nil
    }
}

final class ContactRecognizer: NSGestureRecognizer, NSGestureRecognizerDelegate {
    private struct Reading: Equatable {
        var place: CGPoint
        var timestamp: TimeInterval
        var modifiers: EventModifiers
        var pressure: CGFloat
        var stage: Int
        var stageTransition: CGFloat
        var pen: Contact.Pen?
    }

    private struct Press {
        let button: MouseButton
        let hasStages: Bool
        let start: Reading
        weak var window: NSWindow?
        weak var scrolled: NSView?
        let interruption: ContactInterruption
        let proximity: EventMonitor?
        let movement: UncoalescedMovement?
        var latest: Reading
        var event: NSEvent
        var unreported: [Reading] = []
        var track: (origin: CGPoint, velocity: VelocityEstimator)?
        var hold: Task<Void, Never>?
        var edgeScroll: FramePacer?

        func travel(to reading: Reading) -> CGFloat { hypot(reading.place.x - start.place.x, reading.place.y - start.place.y) }

        mutating func take(_ reading: Reading, isReported: Bool) {
            latest = reading
            unreported += isReported ? [reading] : []
        }
    }

    var rule: Contact.Rule { didSet { configure() } }
    var shouldBegin: (@MainActor (Contact) -> Bool)?
    var changed: (@MainActor (Contact) -> Void)?
    var ended: (@MainActor (Contact?) -> Void)?
    var drag: Drag.Configuration?
    var locate: (@MainActor () -> (location: CGPoint, local: CGPoint))?

    private var press: Press?
    private var projected: CGPoint?
    private var isReporting = false

    init(_ rule: Contact.Rule, drag: Drag.Configuration? = nil) {
        self.rule = rule
        self.drag = drag
        super.init(target: nil, action: nil)
        allowedTouchTypes = []
        delegate = self
        configure()
        _ = Tablet.shared
    }

    required init?(coder _: NSCoder) { nil }

    private func configure() {
        isCancellableByScrollGesture = rule.isCancelledByScrolling
        switch rule.pressureBehavior {
        case let behavior?: pressureConfiguration = NSPressureConfiguration(pressureBehavior: behavior)
        case nil: ()
        }
    }

    // --- [ARBITRATION]

    override func canPrevent(_ other: NSGestureRecognizer) -> Bool { rule.isExclusive && super.canPrevent(other) }

    override func canBePrevented(by other: NSGestureRecognizer) -> Bool { rule.isExclusive && super.canBePrevented(by: other) }

    func gestureRecognizer(_: NSGestureRecognizer, shouldRecognizeSimultaneouslyWith _: NSGestureRecognizer) -> Bool { !rule.isExclusive }

    func gestureRecognizerShouldBegin(_: NSGestureRecognizer) -> Bool {
        switch (shouldBegin, press) {
        case (nil, _): true
        case (.some, nil): false
        case (let shouldBegin?, var press?): shouldBegin(contact(press.start, of: &press))
        }
    }

    // --- [EVENTS]

    override func mouseDown(with event: NSEvent) {
        super.mouseDown(with: event)
        receive(event)
    }

    override func rightMouseDown(with event: NSEvent) {
        super.rightMouseDown(with: event)
        receive(event)
    }

    override func otherMouseDown(with event: NSEvent) {
        super.otherMouseDown(with: event)
        receive(event)
    }

    override func mouseDragged(with event: NSEvent) {
        super.mouseDragged(with: event)
        receive(event)
    }

    override func rightMouseDragged(with event: NSEvent) {
        super.rightMouseDragged(with: event)
        receive(event)
    }

    override func otherMouseDragged(with event: NSEvent) {
        super.otherMouseDragged(with: event)
        receive(event)
    }

    override func mouseUp(with event: NSEvent) {
        super.mouseUp(with: event)
        receive(event)
    }

    override func rightMouseUp(with event: NSEvent) {
        super.rightMouseUp(with: event)
        receive(event)
    }

    override func otherMouseUp(with event: NSEvent) {
        super.otherMouseUp(with: event)
        receive(event)
    }

    override func mouseCancelled(with event: NSEvent) {
        super.mouseCancelled(with: event)
        cancel()
    }

    override func tabletPoint(with event: NSEvent) {
        super.tabletPoint(with: event)
        switch (press, read(event)) {
        case (.some, let reading?): advance(reading, on: .dragged)
        case (nil, _), (.some, nil): ()
        }
    }

    override func pressureChange(with event: NSEvent) {
        super.pressureChange(with: event)
        switch (rule.followsPressure ? press?.latest : nil, event.phase.contains(.cancelled)) {
        case (.some, true): cancel()
        case (var reading?, false) where event.timestamp >= reading.timestamp:
            (reading.timestamp, reading.pressure) = (event.timestamp, min(max(CGFloat(event.pressure), 0), 1))
            (reading.stage, reading.stageTransition) = (event.stage, event.stageTransition)
            advance(reading, on: event.stage <= 0 || event.phase.contains(.ended) ? .up : .dragged)
        case (.some, false), (nil, _): ()
        }
    }

    override func location(in view: NSView?) -> NSPoint { (projected ?? press?.latest.place).map { place in view?.convert(place, from: nil) ?? place } ?? super.location(in: view) }

    override func reset() {
        super.reset()
        finish(nil)
        press?.hold?.cancel()
        press = nil
    }

    func cancel() {
        switch (state, press) {
        case (.began, _), (.changed, _): state = .cancelled
        case (.possible, .some): state = .failed
        default: ()
        }
        finish(nil)
    }

    private func interrupt() -> Bool {
        let isRunning = [.possible, .began, .changed].contains(state)
        cancel()
        return isRunning
    }

    // --- [RECOGNITION]

    private func read(_ event: NSEvent) -> Reading? {
        let pen = Contact.Pen(event)
        let sensesPressure = pen != nil || (press?.hasStages ?? event.associatedEventsMask.contains(.pressure))
        let pointed: CGPoint? =
            event.type == .tabletPoint ? event.cgEvent.flatMap { point in unsafe view?.window?.convertPoint(fromScreen: point.unflippedLocation) } ?? press?.latest.place : event.locationInWindow
        return pointed.flatMap { place in
            place.isFinite && event.timestamp.isFinite
                ? Reading(
                    place: place, timestamp: event.timestamp, modifiers: EventModifiers(appKitFlags: event.modifierFlags), pressure: sensesPressure ? min(max(CGFloat(event.pressure), 0), 1) : 1,
                    stage: press?.latest.stage ?? 1, stageTransition: press?.latest.stageTransition ?? 0, pen: pen) : nil
        }
    }

    private func receive(_ event: NSEvent) {
        let reading = read(event)
        let isHeld = reading.flatMap { reading in press.map { press in press.window === event.window && reading.timestamp >= press.start.timestamp } } ?? false
        let origin: ContactPress = press == nil ? .absent : isHeld ? .held : .foreign
        switch (MouseButton.Change(event), origin, reading, event.window) {
        case (.button(let button, .down), .absent, let reading?, let window?) where state == .possible && rule.buttons.contains(button) && accepts(reading.pen):
            begin(event, reading, with: button, in: window)
        case (.button(_, .down), _, _, _): ()
        case (.button(let button, let phase), _, _, _):
            switch isHeld {
            case true: press?.event = event
            case false: ()
            }
            advance(reading, on: phase, isOwn: press.map { $0.button == button } ?? rule.buttons.contains(button), origin)
            scroll()
        case (.cancelled, _, _, _), (nil, _, _, _): ()
        }
    }

    private func accepts(_ pen: Contact.Pen?) -> Bool { pen.map { pen in rule.tools.contains(pen.tool?.deviceType ?? .unknown) } ?? true }

    private func begin(_ event: NSEvent, _ reading: Reading, with button: MouseButton, in window: NSWindow) {
        let hasStages = reading.pen == nil && event.associatedEventsMask.contains(.pressure)
        let surface = drag?.scrollsAtEdges == true ? view : nil
        press = Press(
            button: button, hasStages: hasStages, start: reading, window: window,
            scrolled: surface.flatMap { surface in (unsafe surface.superview).flatMap { surface.hitTest($0.convert(reading.place, from: nil)) } },
            interruption: ContactInterruption(in: window, since: reading.timestamp, cancelsOnEscape: rule.isCancelledByEscape) { [weak self] _ in self?.interrupt() ?? false },
            proximity: reading.pen.map { pen in
                EventMonitor.local(matching: .tabletProximity) { [weak self] event in
                    switch (event.deviceID == pen.device, event.isEnteringProximity) {
                    case (true, false): self?.cancel()
                    case (true, true), (false, _): ()
                    }
                    return event
                }
            }, movement: rule.coalescesMovement ? nil : UncoalescedMovement.acquire(), latest: reading, event: event)
        press?.hold = rule.delay(hasStages: hasStages).flatMap { delay in
            delay > 0
                ? Task { [weak self] in
                    switch await Result(catching: { () async throws(any Error) in try await Task.sleep(for: .seconds(delay)) }) {
                    case .success: self?.hold(until: reading.timestamp + delay)
                    case .failure: ()
                    }
                } : nil
        }
        advance(reading, on: .down, isOwn: true, .absent)
    }

    private func hold(until deadline: TimeInterval) {
        switch press {
        case let press?:
            var reading = press.latest
            reading.timestamp = max(reading.timestamp, deadline, ProcessInfo.processInfo.systemUptime)
            reading.stage = press.hasStages ? reading.stage : max(reading.stage, rule.stage)
            advance(reading, on: .dragged)
        case nil: ()
        }
    }

    private func advance(_ candidate: Reading?, on phase: MouseButton.Phase, isOwn: Bool = true, _ origin: ContactPress = .held) {
        let reading = isOwn && origin != .foreign ? candidate : nil
        switch (press, reading) {
        case (let press?, let reading?) where phase == .dragged && (reading == press.latest || reading.pen?.device != press.start.pen?.device): ()
        case (let press?, let reading?) where state == .possible && press.hold != nil && press.travel(to: reading) > rule.allowableMovement ?? Contact.Rule.hold.allowableMovement ?? .infinity:
            cancel()
        case (_, let reading):
            let next = origin.next(from: state, on: phase, isOwn: isOwn, isMet: reading.map { isMet($0) } ?? false)
            switch reading {
            case let reading?: press?.take(reading, isReported: next != nil)
            case nil: ()
            }
            switch next {
            case let next?: state = next
            case nil: ()
            }
        }
    }

    private func isMet(_ reading: Reading) -> Bool {
        press.map { press in reading.stage >= rule.stage && reading.timestamp - press.start.timestamp >= rule.duration && press.travel(to: reading) >= drag?.minimumDistance ?? 0 } ?? false
    }

    // --- [SCROLLING]

    private func scroll() {
        let isRunning = state == .began || state == .changed
        let scrolls = isRunning && press.map { press in press.scrolled?.autoscroll(with: press.event) == true } ?? false
        let pacer = scrolls ? press?.edgeScroll ?? edgePacer() : nil
        press?.edgeScroll = pacer
    }

    private func edgePacer() -> FramePacer {
        let pacer = FramePacer { [weak self] _ in self?.repeatScroll() }
        view.map { pacer.attach(to: $0) }
        return pacer
    }

    private func repeatScroll() {
        scroll()
        switch press {
        case let press? where press.edgeScroll != nil:
            var reading = press.latest
            reading.timestamp = max(reading.timestamp, ProcessInfo.processInfo.systemUptime)
            advance(reading, on: .dragged)
        case .some, nil: ()
        }
    }

    // --- [REPORTS]

    func report() {
        switch state {
        case .began, .changed: drain().forEach { tell($0) }
        case .ended:
            let contacts = drain()
            contacts.dropLast().forEach { tell($0) }
            finish(contacts.last)
        case .cancelled, .failed: finish(nil)
        case .possible: ()
        @unknown default: ()
        }
    }

    private func drain() -> [Contact] {
        switch press {
        case var current?:
            let readings = exchange(&current.unreported, with: [])
            let contacts = readings.map { reading in contact(reading, of: &current) }
            press = current
            return contacts
        case nil: return []
        }
    }

    private func tell(_ contact: Contact) {
        isReporting = true
        changed?(contact)
    }

    private func finish(_ contact: Contact?) {
        switch exchange(&isReporting, with: false) {
        case true: ended?(contact)
        case false: ()
        }
    }

    private func contact(_ reading: Reading, of press: inout Press) -> Contact {
        let (here, start) = (project(reading), project(press.start))
        let track = press.track ?? (start.location, VelocityEstimator().recording(start.location, at: press.start.timestamp))
        let translation = CGSize(width: here.location.x - start.location.x, height: here.location.y - start.location.y)
        let velocity = track.velocity.recording(CGPoint(x: track.origin.x + translation.width, y: track.origin.y + translation.height), at: reading.timestamp)
        press.track = (track.origin, velocity)
        return Contact(
            start: track.origin, location: here.location, localLocation: here.local, translation: translation, velocity: velocity.velocity, timestamp: reading.timestamp,
            duration: reading.timestamp - press.start.timestamp, button: press.button, modifiers: reading.modifiers, pressure: reading.pressure, stage: reading.stage,
            stageTransition: reading.stageTransition, pen: reading.pen)
    }

    private func project(_ reading: Reading) -> (location: CGPoint, local: CGPoint) {
        projected = reading.place
        defer { projected = nil }
        let own = location(in: view)
        return locate?() ?? (own, own)
    }
}

struct ContactModifier<Space: CoordinateSpaceProtocol>: ViewModifier {
    @MainActor fileprivate final class Attachment { var recognizer: ContactRecognizer? }

    let rule: Contact.Rule
    var drag: Drag.Configuration? = nil
    let space: Space
    let isEnabled: Bool
    let shouldBegin: (@MainActor (Contact) -> Bool)?
    let changed: @MainActor (Contact) -> Void
    let ended: @MainActor (Contact?) -> Void

    @State private var attachment = Attachment()

    func body(content: Content) -> some View { content.gesture(ContactGesture(contact: self, attachment: attachment)).onDisappear { attachment.recognizer?.cancel() } }
}

private struct ContactGesture<Space: CoordinateSpaceProtocol>: NSGestureRecognizerRepresentable {
    let contact: ContactModifier<Space>
    let attachment: ContactModifier<Space>.Attachment

    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.suppressesPointerHover) private var isSuppressed

    func makeNSGestureRecognizer(context: Context) -> ContactRecognizer {
        let recognizer = ContactRecognizer(contact.rule, drag: contact.drag)
        attachment.recognizer = recognizer
        updateNSGestureRecognizer(recognizer, context: context)
        return recognizer
    }

    func updateNSGestureRecognizer(_ recognizer: ContactRecognizer, context: Context) {
        let isAllowed = contact.isEnabled && isEnabled && !isSuppressed
        let converter = context.converter
        switch isAllowed && recognizer.rule == contact.rule && recognizer.drag == contact.drag {
        case true: ()
        case false:
            recognizer.cancel()
            recognizer.rule = contact.rule
            recognizer.drag = contact.drag
        }
        recognizer.shouldBegin = contact.shouldBegin
        recognizer.changed = contact.changed
        recognizer.ended = contact.ended
        recognizer.locate = { (converter.location(in: contact.space), converter.localLocation) }
        recognizer.isEnabled = isAllowed
    }

    func handleNSGestureRecognizerAction(_ recognizer: ContactRecognizer, context _: Context) { recognizer.report() }
}

private struct ClickGesture: NSGestureRecognizerRepresentable {
    let button: MouseButton
    let count: Int
    let perform: @MainActor () -> Void

    @Environment(\.isEnabled) private var isEnabled

    func makeNSGestureRecognizer(context: Context) -> NSClickGestureRecognizer {
        let recognizer = NSClickGestureRecognizer(target: nil, action: nil)
        recognizer.allowedTouchTypes = []
        recognizer.isCancellableByScrollGesture = true
        updateNSGestureRecognizer(recognizer, context: context)
        return recognizer
    }

    func updateNSGestureRecognizer(_ recognizer: NSClickGestureRecognizer, context _: Context) {
        recognizer.buttonMask = MouseButton.Mask(button).rawValue
        recognizer.numberOfClicksRequired = max(1, count)
        recognizer.delaysOtherMouseButtonEvents = false
        recognizer.isEnabled = isEnabled && button.isAuxiliary
    }

    func handleNSGestureRecognizerAction(_ recognizer: NSClickGestureRecognizer, context _: Context) {
        switch recognizer.state {
        case .ended: perform()
        default: ()
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension View {
    public func onContact(
        _ rule: Contact.Rule = .init(), in space: some CoordinateSpaceProtocol = .local, isEnabled: Bool = true, shouldBegin: (@MainActor (Contact) -> Bool)? = nil,
        changed: @escaping @MainActor (Contact) -> Void, ended: @escaping @MainActor (Contact?) -> Void = { _ in }
    ) -> some View { modifier(ContactModifier(rule: rule, space: space, isEnabled: isEnabled, shouldBegin: shouldBegin, changed: changed, ended: ended)) }

    @MainActor public func onAuxiliaryClick(_ button: MouseButton = .center, count: Int = 1, perform: @escaping @MainActor () -> Void) -> some View {
        gesture(ClickGesture(button: button, count: count, perform: perform))
    }
}
