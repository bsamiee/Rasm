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

        func delay(hasStages: Bool) -> TimeInterval? {
            let fallback = hasStages || stage <= 1 ? 0 : pressureFallback?.nonnegativeFinite
            return duration.nonnegativeFinite.flatMap { minimum in fallback.map { max(minimum, $0) } }
        }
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
    @Init(.ignore) package internal(set) var clickCount = 1
    @Init(.ignore) package internal(set) var receivedAlignmentInput = false
}

@MainActor struct ContactInterruption {
    private let window: WindowObservation
    private let monitor: EventMonitor?

    init(in window: NSWindow, since timestamp: TimeInterval, cancelsOnEscape: Bool, onModifiers: (@MainActor (NSEvent) -> Void)?, cancel: @escaping @MainActor (Drag.Session.ReleaseReason) -> Bool) {
        self.window = WindowObservation(for: window, onInterruption: { _ = cancel($0 == .application ? .applicationResigned : .windowInvalidated) })
        let mask: NSEvent.EventTypeMask = onModifiers == nil ? [] : .flagsChanged
        monitor = EventMonitor.local(in: window, since: timestamp, matching: mask, escape: cancelsOnEscape ? .contact : nil) { [weak window] event in
            switch event.type {
            case .flagsChanged where event.window == nil || event.window === window:
                onModifiers?(event)
                return false
            case .keyDown: return cancel(.escapeKey)
            default: return false
            }
        }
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

        func changing(to modifiers: EventModifiers, at timestamp: TimeInterval) -> Self? {
            timestamp.isFinite && timestamp >= self.timestamp && modifiers != self.modifiers
                ? Self(place: place, timestamp: timestamp, modifiers: modifiers, pressure: pressure, stage: stage, stageTransition: stageTransition, pen: pen) : nil
        }
    }

    @MainActor private final class Press {
        let button: MouseButton
        let number: Int64?
        let clickCount: Int
        let hasStages: Bool
        let start: Reading
        let deadline: TimeInterval
        let maximumTravel: CGFloat
        weak var window: NSWindow?
        weak var scrolled: NSView?
        var interruption: ContactInterruption?
        var proximity: NotificationCenter.ObservationToken?
        var movement: UncoalescedMovement?
        var hold: Task<Void, any Error>?
        var edgeScroll: FramePacer?
        var latest: Reading
        var event: NSEvent
        var unreported: [(reading: Reading, event: NSEvent?)] = []
        var track: (origin: CGPoint, position: (location: CGPoint, local: CGPoint), translation: CGSize, velocity: VelocityEstimator)?
        var isReported = false

        init(_ event: NSEvent, _ start: Reading, button: MouseButton, rule: Contact.Rule) {
            hasStages = start.pen == nil && event.associatedEventsMask.contains(.pressure)
            deadline = start.timestamp + (rule.delay(hasStages: hasStages) ?? .infinity)
            maximumTravel = rule.allowableMovement ?? (deadline > start.timestamp ? Contact.Rule.hold.allowableMovement : nil) ?? .infinity
            (self.start, latest, self.event, self.button) = (start, start, event, button)
            (window, number, clickCount) = (event.window, event.mouseNumber, event.clickCount)
        }

        isolated deinit { hold?.cancel() }

        var wake: SuspendingClock.Instant? { deadline > start.timestamp ? SuspendingClock().instant(atUptime: deadline) : nil }

        func owns(_ next: MouseButton, in event: NSEvent) -> Bool { next == button && event.timestamp >= latest.timestamp && event.continues(number) }

        func travel(to reading: Reading) -> CGFloat { hypot(reading.place.x - start.place.x, reading.place.y - start.place.y) }
    }

    var rule: Contact.Rule { didSet { configure() } }
    var shouldBegin: (@MainActor (Contact) -> Bool)?
    var changed: (@MainActor (Contact) -> Void)?
    var ended: (@MainActor (Contact?) -> Void)?
    var drag: Drag.Configuration?
    var locate: (@MainActor () -> (location: CGPoint, local: CGPoint))?
    weak var alignmentFeedback: NSAlignmentFeedbackFilter?
    var tablet: Tablet?

    private var press: Press?
    private var projected: CGPoint?
    private var standardPressure: NSPressureConfiguration?

    init(_ rule: Contact.Rule, drag: Drag.Configuration? = nil) {
        self.rule = rule
        self.drag = drag
        super.init(target: nil, action: nil)
        standardPressure = pressureConfiguration
        allowedTouchTypes = []
        delegate = self
        configure()
    }

    required init?(coder _: NSCoder) { nil }

    private func configure() {
        isCancellableByScrollGesture = rule.isCancelledByScrolling
        pressureConfiguration = rule.pressureBehavior.map { NSPressureConfiguration(pressureBehavior: $0) } ?? standardPressure ?? pressureConfiguration
    }

    // --- [ARBITRATION]

    override func canPrevent(_ other: NSGestureRecognizer) -> Bool { rule.isExclusive && super.canPrevent(other) }
    override func canBePrevented(by other: NSGestureRecognizer) -> Bool { rule.isExclusive && super.canBePrevented(by: other) }

    func gestureRecognizer(_: NSGestureRecognizer, shouldRecognizeSimultaneouslyWith _: NSGestureRecognizer) -> Bool { !rule.isExclusive }
    func gestureRecognizerShouldBegin(_: NSGestureRecognizer) -> Bool { press.map { shouldBegin?(contact($0.start, of: $0)) != false } == true }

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

    override func flagsChanged(with event: NSEvent) {
        super.flagsChanged(with: event)
        updateModifiers(event, during: press)
    }

    private func updateModifiers(_ event: NSEvent, during active: Press?) {
        let next = active?.latest.changing(to: EventModifiers(appKitFlags: event.modifierFlags), at: event.timestamp)
        switch (state, drag, next) {
        case (.began, .some, let reading?) where active === press, (.changed, .some, let reading?) where active === press:
            active?.latest = reading
            active?.unreported.append((reading, event))
            enter(.changed)
        default: ()
        }
    }

    override func tabletPoint(with event: NSEvent) {
        super.tabletPoint(with: event)
        advance(read(event), on: .dragged, event: event)
    }

    override func pressureChange(with event: NSEvent) {
        super.pressureChange(with: event)
        switch press?.latest {
        case .some where rule.followsPressure && event.phase.contains(.cancelled): cancel()
        case var reading? where rule.followsPressure:
            (reading.timestamp, reading.modifiers, reading.pressure) = (event.timestamp, EventModifiers(appKitFlags: event.modifierFlags), min(max(CGFloat(event.pressure), 0), 1))
            (reading.stage, reading.stageTransition) = (event.stage, event.stageTransition)
            advance(reading, on: event.stage <= 0 || event.phase.contains(.ended) ? .up : .dragged, event: event)
        case .some, nil: ()
        }
    }

    override func location(in view: NSView?) -> NSPoint { (projected ?? press?.latest.place).map { place in view?.convert(place, from: nil) ?? place } ?? super.location(in: view) }

    override func reset() {
        let ending = press
        report()
        super.reset()
        finish(nil, of: ending)
    }

    func cancel() { _ = cancel(press) }

    private func cancel(_ ending: Press?) -> Bool {
        let next: State? =
            switch (state, ending) {
            case (.began, let active?) where active === press, (.changed, let active?) where active === press: .cancelled
            case (.possible, let active?) where active === press: .failed
            default: nil
            }
        enter(next)
        finish(nil, of: ending)
        return next != nil
    }

    // --- [RECOGNITION]

    private func read(_ event: NSEvent) -> Reading? {
        let pen = Contact.Pen(event, on: tablet)
        let sensesPressure = pen != nil || (press?.hasStages ?? event.associatedEventsMask.contains(.pressure))
        let place: CGPoint? =
            event.type == .tabletPoint ? event.cgEvent.flatMap { point in press?.window?.convertPoint(fromScreen: point.unflippedLocation) } ?? press?.latest.place : event.locationInWindow
        let reading = place.map { place in
            Reading(
                place: place, timestamp: event.timestamp, modifiers: EventModifiers(appKitFlags: event.modifierFlags), pressure: sensesPressure ? min(max(CGFloat(event.pressure), 0), 1) : 1,
                stage: press?.latest.stage ?? 1, stageTransition: press?.latest.stageTransition ?? 0, pen: pen)
        }
        return reading.flatMap { $0.place.isFinite && $0.timestamp.isFinite ? $0 : nil }
    }

    private func receive(_ event: NSEvent) {
        switch (MouseButton.Change(event), press) {
        case (.button(let button, .down)?, nil) where state == .possible && rule.buttons.contains(button): begin(event, with: button)
        case (.button(let button, let phase)?, let press?) where press.owns(button, in: event) && event.window === press.window: advance(read(event), on: phase, event: event)
        case (.button(let button, .up)?, let press?) where press.owns(button, in: event): cancel()
        case (.cancelled?, _): cancel()
        default: ()
        }
    }

    private func begin(_ event: NSEvent, with button: MouseButton) {
        let reading = read(event).flatMap { reading in reading.pen.map { rule.tools.contains($0.tool?.deviceType ?? .unknown) } == false || event.window?.isBlockedByModalInput != false ? nil : reading
        }
        let press = reading.map { Press(event, $0, button: button, rule: rule) }
        self.press = press
        press?.scrolled = drag?.scrollsAtEdges == true ? event.hitView : nil
        press?.movement = rule.coalescesMovement ? nil : UncoalescedMovement.acquire()
        let interrupt = { @MainActor [weak self, weak press] in self?.cancel(press) == true }
        press?.interruption = event.window.map { window in
            let modifiers: @MainActor (NSEvent) -> Void = { [weak self, weak press] event in self?.updateModifiers(event, during: press) }
            return ContactInterruption(in: window, since: event.timestamp, cancelsOnEscape: rule.isCancelledByEscape, onModifiers: drag == nil ? nil : modifiers) { _ in interrupt() }
        }
        press?.proximity = reading?.pen.flatMap { pen in tablet?.onExit(of: pen.device) { _ = interrupt() } }
        press?.hold = press?.wake.map { instant in
            Task.queued(at: instant) { [weak self, weak press] in
                switch press {
                case let press? where self?.press === press && self?.state == .possible: self?.repeatReading(of: press, at: press.deadline)
                default: ()
                }
            }
        }
        advance(reading, on: .down, event: event)
    }

    private func repeatReading(of press: Press, at timestamp: TimeInterval) {
        var reading = press.latest
        reading.timestamp = max(reading.timestamp, timestamp)
        advance(reading, on: .dragged)
    }

    private func advance(_ candidate: Reading?, on phase: MouseButton.Phase, event: NSEvent? = nil) {
        switch (press, candidate) {
        case (let press?, let candidate?) where candidate.pen?.device == press.start.pen?.device && candidate.timestamp >= press.latest.timestamp:
            var reading = candidate
            reading.stage = press.hasStages ? reading.stage : max(reading.stage, rule.stage)
            let travel = press.travel(to: reading)
            let isMet = reading.timestamp >= press.deadline && reading.stage >= rule.stage && travel >= drag?.minimumDistance ?? 0
            let isStrayed = state == .possible && travel > press.maximumTravel
            let next = isStrayed ? .failed : state.following(phase, isMet: isMet)
            press.latest = event == nil ? press.latest : candidate
            switch next {
            case .began, .changed, .ended: press.unreported.append((reading, event))
            default: ()
            }
            let hold = next.flatMap { _ in press.hold.take() }
            hold?.cancel()
            let isAdmitted = next != .ended || state != .possible || enter(.began)
            enter(isAdmitted && self.press === press ? next : nil)
            finish(nil, of: state == .failed || state == .cancelled ? press : nil)
            switch event {
            case let event? where self.press === press && phase == .dragged && event.type != .tabletPoint && event.type != .pressure:
                press.event = event
                scroll(press)
            default: ()
            }
        default: ()
        }
    }

    @discardableResult private func enter(_ next: State?) -> Bool {
        next.map { next in
            state = next
            return state == next
        } ?? false
    }

    // --- [SCROLLING]

    @discardableResult private func scroll(_ press: Press) -> Bool {
        let isScrolling = (state == .began || state == .changed) && press.scrolled?.autoscroll(with: press.event) == true
        press.edgeScroll = isScrolling ? press.edgeScroll ?? (view ?? press.scrolled).map { edgePacer(for: press, on: $0) } : nil
        return press.edgeScroll != nil
    }

    private func edgePacer(for press: Press, on host: NSView) -> FramePacer {
        let pacer = FramePacer { [weak self, weak press] tick in
            switch press {
            case let press? where self?.press === press && self?.scroll(press) == true: self?.repeatReading(of: press, at: tick.timestamp)
            default: ()
            }
        }
        pacer.attach(to: host)
        return pacer
    }

    // --- [REPORTS]

    func report() {
        switch (state, press) {
        case (.began, let current?), (.changed, let current?), (.ended, let current?):
            let pending = exchange(&current.unreported, with: [])
            let release = state == .ended ? pending.indices.last : nil
            pending.indices.lazy.prefix { _ in self.press === current }.forEach { index in deliver(pending[index], of: current, isRelease: index == release) }
        case (.cancelled, _), (.failed, _): finish(nil, of: press)
        default: ()
        }
    }

    private func deliver(_ next: (reading: Reading, event: NSEvent?), of press: Press, isRelease: Bool) {
        var value = contact(next.reading, of: press, isRelease: isRelease, isStationary: next.event?.type == .flagsChanged)
        switch (next.event, alignmentFeedback) {
        case (let event?, let filter?) where event.type != .flagsChanged && NSAlignmentFeedbackFilter.inputEventMask.contains(NSEvent.EventTypeMask(type: event.type)):
            filter.update(with: event)
            value.receivedAlignmentInput = true
        default: ()
        }
        let change = isRelease && press.isReported ? nil : changed
        press.isReported = true
        change?(value)
        finish(value, of: isRelease ? press : nil)
    }

    private func finish(_ contact: Contact?, of ending: Press?) {
        let retired = ending != nil && ending === press ? press.take() : nil
        retired?.hold?.cancel()
        retired?.edgeScroll?.stop()
        retired?.interruption = nil
        retired?.proximity = nil
        retired?.movement = nil
        let report = retired?.isReported == true ? ended : nil
        report?(contact)
    }

    private func contact(_ reading: Reading, of press: Press, isRelease: Bool = false, isStationary: Bool = false) -> Contact {
        let last = isStationary ? press.track : nil
        let here = last?.position ?? project(reading)
        let start = last?.origin ?? project(press.start).location
        let origin = press.track?.origin ?? start
        let previous = press.track?.velocity ?? VelocityEstimator(.window()).recording(start, at: .seconds(press.start.timestamp))
        let translation = last?.translation ?? CGSize(width: here.location.x - start.x, height: here.location.y - start.y)
        let point = CGPoint(x: origin.x + translation.width, y: origin.y + translation.height)
        let velocity = isRelease || isStationary ? previous : previous.recording(point, at: .seconds(reading.timestamp))
        press.track = (origin, here, translation, velocity)
        var contact = Contact(
            start: origin, location: here.location, localLocation: here.local, translation: translation,
            velocity: isRelease ? velocity.velocity(releasedAt: point, time: .seconds(reading.timestamp)) ?? .zero : isStationary ? .zero : velocity.velocity, timestamp: reading.timestamp,
            duration: reading.timestamp - press.start.timestamp, button: press.button, modifiers: reading.modifiers, pressure: reading.pressure, stage: reading.stage,
            stageTransition: reading.stageTransition, pen: reading.pen)
        contact.clickCount = press.clickCount
        return contact
    }

    private func project(_ reading: Reading) -> (location: CGPoint, local: CGPoint) {
        projected = reading.place
        defer { projected = nil }
        switch locate {
        case let locate?: return locate()
        case nil:
            let own = location(in: view)
            return (own, own)
        }
    }
}

@MainActor private final class ContactAttachment { var recognizer: ContactRecognizer? }

struct ContactModifier<Space: CoordinateSpaceProtocol>: ViewModifier {
    let rule: Contact.Rule
    var drag: Drag.Configuration? = nil
    let space: Space
    let isEnabled: Bool
    let shouldBegin: (@MainActor (Contact) -> Bool)?
    let changed: @MainActor (Contact) -> Void
    let ended: @MainActor (Contact?) -> Void

    @State fileprivate var attachment = ContactAttachment()

    func body(content: Content) -> some View { content.gesture(ContactGesture(contact: self)).onDisappear { attachment.recognizer?.cancel() } }
}

private struct ContactGesture<Space: CoordinateSpaceProtocol>: NSGestureRecognizerRepresentable {
    let contact: ContactModifier<Space>

    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.alignmentFeedback) private var alignmentFeedback

    func makeNSGestureRecognizer(context: Context) -> ContactRecognizer {
        let recognizer = ContactRecognizer(contact.rule, drag: contact.drag)
        contact.attachment.recognizer = recognizer
        updateNSGestureRecognizer(recognizer, context: context)
        return recognizer
    }

    func updateNSGestureRecognizer(_ recognizer: ContactRecognizer, context: Context) {
        let (isAllowed, converter) = (contact.isEnabled && isEnabled, context.converter)
        switch (recognizer.rule, recognizer.drag) {
        case (contact.rule, contact.drag) where isAllowed: ()
        default:
            recognizer.cancel()
            (recognizer.rule, recognizer.drag) = (contact.rule, contact.drag)
        }
        (recognizer.shouldBegin, recognizer.changed, recognizer.ended) = (contact.shouldBegin, contact.changed, contact.ended)
        recognizer.locate = { [space = contact.space] in (converter.location(in: space), converter.localLocation) }
        recognizer.alignmentFeedback = alignmentFeedback
        recognizer.tablet = isAllowed && !contact.rule.tools.isEmpty ? recognizer.tablet ?? .observing() : nil
        recognizer.isEnabled = isAllowed
    }

    func handleNSGestureRecognizerAction(_ recognizer: ContactRecognizer, context _: Context) { recognizer.report() }
}

private final class ClickRecognizer: NSClickGestureRecognizer, NSGestureRecognizerDelegate {
    var item: AnyHashable?
    private(set) var press: (place: CGPoint, modifiers: EventModifiers, count: Int)?

    func gestureRecognizer(_: NSGestureRecognizer, shouldAttemptToRecognizeWith event: NSEvent) -> Bool {
        let path = (item == nil ? nil : event.hitView)?.ancestry.prefix { $0 !== view }
        let isOwn = path?.contains { $0 is NSControl || $0 is NSTextView } != true && event.window?.isBlockedByModalInput != true
        press = isOwn ? (event.locationInWindow, EventModifiers(appKitFlags: event.modifierFlags), event.type == .gesture ? 1 : event.clickCount) : nil
        return isOwn
    }

    override func mouseDragged(with event: NSEvent) {
        super.mouseDragged(with: event)
        moved(event)
    }

    override func rightMouseDragged(with event: NSEvent) {
        super.rightMouseDragged(with: event)
        moved(event)
    }

    override func otherMouseDragged(with event: NSEvent) {
        super.otherMouseDragged(with: event)
        moved(event)
    }

    override func mouseCancelled(with event: NSEvent) {
        press = nil
        super.mouseCancelled(with: event)
    }

    override func reset() {
        press = nil
        super.reset()
    }

    private func moved(_ event: NSEvent) {
        press = press.flatMap { press in
            let travel = hypot(event.locationInWindow.x - press.place.x, event.locationInWindow.y - press.place.y)
            return travel > Contact.Rule.hold.allowableMovement ?? 0 ? nil : press
        }
    }
}

private struct ClickGesture: NSGestureRecognizerRepresentable {
    var item: AnyHashable? = nil
    let button: MouseButton
    let count: Int
    let perform: @MainActor (EventModifiers, Int) -> Void

    @Environment(\.isEnabled) private var isEnabled

    func makeNSGestureRecognizer(context: Context) -> ClickRecognizer {
        let recognizer = ClickRecognizer(target: nil, action: nil)
        recognizer.allowedTouchTypes = item == nil ? [] : .direct
        recognizer.isCancellableByScrollGesture = true
        recognizer.delegate = recognizer
        updateNSGestureRecognizer(recognizer, context: context)
        return recognizer
    }

    func updateNSGestureRecognizer(_ recognizer: ClickRecognizer, context _: Context) {
        let isAllowed = isEnabled && (item != nil || button.isAuxiliary)
        recognizer.buttonMask = MouseButton.Mask(button).rawValue
        recognizer.numberOfClicksRequired = max(1, count)
        recognizer.delaysPrimaryMouseButtonEvents = false
        recognizer.delaysOtherMouseButtonEvents = false
        recognizer.isEnabled = isAllowed && recognizer.item == item
        recognizer.item = item
        recognizer.isEnabled = isAllowed
    }

    func handleNSGestureRecognizerAction(_ recognizer: ClickRecognizer, context _: Context) {
        switch (recognizer.state, recognizer.press) {
        case (.ended, let press?): perform(press.modifiers, press.count)
        default: ()
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension EnvironmentValues { @Entry package var alignmentFeedback: NSAlignmentFeedbackFilter? }

extension NSGestureRecognizer.State {
    func following(_ phase: MouseButton.Phase, isMet: Bool) -> Self? {
        switch (self, phase) {
        case (.possible, .down) where isMet, (.possible, .dragged) where isMet: .began
        case (.began, .dragged), (.changed, .dragged): .changed
        case (.began, .up), (.changed, .up): .ended
        case (.possible, .up): isMet ? .ended : .failed
        default: nil
        }
    }
}

extension NSEvent {
    var mouseNumber: Int64? { cgEvent?.getIntegerValueField(.mouseEventNumber) }

    func continues(_ press: Int64?) -> Bool { press == nil || mouseNumber == nil || mouseNumber == press }
}

extension View {
    public func onContact(
        _ rule: Contact.Rule = .init(), in space: some CoordinateSpaceProtocol = .local, isEnabled: Bool = true, shouldBegin: (@MainActor (Contact) -> Bool)? = nil,
        changed: @escaping @MainActor (Contact) -> Void, ended: @escaping @MainActor (Contact?) -> Void = { _ in }
    ) -> some View { modifier(ContactModifier(rule: rule, space: space, isEnabled: isEnabled, shouldBegin: shouldBegin, changed: changed, ended: ended)) }

    @MainActor public func onAuxiliaryClick(_ button: MouseButton = .center, count: Int = 1, perform: @escaping @MainActor () -> Void) -> some View {
        gesture(ClickGesture(button: button, count: count) { _, _ in perform() })
    }

    @MainActor func onPrimaryClick(of item: some Hashable, perform: @escaping @MainActor (EventModifiers, Int) -> Void) -> some View {
        gesture(ClickGesture(item: AnyHashable(item), button: .left, count: 1, perform: perform))
    }
}
