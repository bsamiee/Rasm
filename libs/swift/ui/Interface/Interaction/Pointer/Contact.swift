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
        var proximity: Tablet.ExitObservation?
        var movement: UncoalescedMovement?
        var hold: Task<Void, any Error>?
        var edgeScroll: FramePacer?
        var latest: Reading
        var event: NSEvent
        var unreported: [(reading: Reading, event: NSEvent?)] = []
        var track: (origin: CGPoint, position: (location: CGPoint, local: CGPoint), translation: CGSize, velocity: VelocityEstimator<CGPoint.AnimatableData>)?
        var pendingEnd: (@MainActor (Contact?) -> Void)?

        init(_ event: NSEvent, _ start: Reading, button: MouseButton, rule: Contact.Rule) {
            hasStages = start.pen == nil && event.associatedEventsMask.contains(.pressure)
            deadline = start.timestamp + (rule.delay(hasStages: hasStages) ?? .infinity)
            maximumTravel = rule.allowableMovement ?? (deadline > start.timestamp ? Contact.Rule.hold.allowableMovement : nil) ?? .infinity
            (self.start, latest, self.event, self.button) = (start, start, event, button)
            (window, number, clickCount) = (event.window, event.mouseNumber, event.clickCount)
        }

        isolated deinit { stop() }

        func stop() {
            hold.take()?.cancel()
            edgeScroll.take()?.stop()
            (interruption, proximity, movement) = (nil, nil, nil)
        }

        func complete(with contact: Contact?) {
            stop()
            pendingEnd.take()?(contact)
        }

        func recordModifierChange(_ event: NSEvent) -> NSGestureRecognizer.State? {
            latest.changing(to: EventModifiers(appKitFlags: event.modifierFlags), at: event.timestamp).map { reading in
                latest = reading
                unreported.append((reading, event))
                return .changed
            }
        }

        func repeatedReading(at timestamp: TimeInterval? = nil) -> Reading {
            var reading = latest
            reading.timestamp = max(latest.timestamp, timestamp ?? deadline)
            return reading
        }

        func step(_ candidate: Reading?, on phase: MouseButton.Phase, event: NSEvent?, state: NSGestureRecognizer.State, rule: Contact.Rule, drag: Drag.Configuration?) -> [Effect] {
            switch candidate {
            case var reading? where reading.pen?.device == start.pen?.device && reading.timestamp >= latest.timestamp:
                latest = event == nil ? latest : reading
                reading.stage = hasStages ? reading.stage : max(reading.stage, rule.stage)
                let distance = travel(to: reading)
                let met = reading.timestamp >= deadline && reading.stage >= rule.stage && distance >= (drag?.minimumDistance ?? 0)
                let next = state == .possible && distance > maximumTravel ? NSGestureRecognizer.State.failed : state.following(phase, isMet: met)
                return next.map { next -> [Effect] in
                    hold.take()?.cancel()
                    switch next {
                    case .failed, .cancelled: return [.enter(next), .finish]
                    case .began, .changed, .ended:
                        unreported.append((reading, event))
                        let scroll = event.flatMap { phase == .dragged && $0.type != .tabletPoint && $0.type != .pressure ? Effect.scroll($0) : nil }
                        return [.enter(next)] + (scroll.map { [$0] } ?? [])
                    case .possible: return []
                    @unknown default: return []
                    }
                } ?? []
            case .some, nil: return []
            }
        }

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

    func configure(rule: Contact.Rule, drag: Drag.Configuration?, isAllowed: Bool) {
        switch (self.rule, self.drag) {
        case (rule, drag) where isAllowed: return
        case (_, _):
            cancel()
            (self.rule, self.drag) = (rule, drag)
        }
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

    private func updateModifiers(_ event: NSEvent, during active: Press?) { enter(drag.flatMap { _ in current(active, recognizing: true) }?.recordModifierChange(event)) }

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
        case .some, nil: return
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

    private func current(_ candidate: Press?, recognizing: Bool = false) -> Press? { candidate.flatMap { $0 === press && (!recognizing || state.isRecognizing) ? $0 : nil } }

    private func cancel(_ ending: Press?) -> Bool {
        let next = current(ending).flatMap { _ in state.cancellation }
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
        case (.button, _), (nil, _): return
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
                let active = self?.current(press)
                self?.advance(self?.state == .possible ? active?.repeatedReading() : nil, on: .dragged)
            }
        }
        advance(reading, on: .down, event: event)
    }

    private enum Effect {
        case enter(NSGestureRecognizer.State)
        case finish
        case scroll(NSEvent)
    }

    private func advance(_ candidate: Reading?, on phase: MouseButton.Phase, event: NSEvent? = nil) {
        let active = press
        let effects = active?.step(candidate, on: phase, event: event, state: state, rule: rule, drag: drag) ?? []
        effects.lazy.prefix { _ in self.press === active }.forEach { effect in
            switch effect {
            case .enter(let next):
                let admitted = next != .ended || state != .possible || enter(.began)
                enter(admitted && active === press ? next : nil)
            case .finish: finish(nil, of: active)
            case .scroll(let event):
                let tracking = current(active, recognizing: true)
                tracking?.event = event
                scroll(tracking)
            }
        }
    }

    @discardableResult private func enter(_ next: State?) -> Bool {
        next.map { next in
            state = next
            return state == next
        } ?? false
    }

    // --- [SCROLLING]

    @discardableResult private func scroll(_ press: Press?) -> Reading? {
        press.flatMap { press in
            let scrolling = press.scrolled?.autoscroll(with: press.event) == true
            press.edgeScroll = scrolling ? press.edgeScroll ?? (view ?? press.scrolled).map { edgePacer(for: press, on: $0) } : nil
            return press.edgeScroll == nil ? nil : press.latest
        }
    }

    private func edgePacer(for press: Press, on host: NSView) -> FramePacer {
        let pacer = FramePacer { [weak self, weak press] tick in
            let active = self?.current(press, recognizing: true)
            let reading = self?.scroll(active).flatMap { _ in active?.repeatedReading(at: tick.timestamp) }
            self?.advance(reading, on: .dragged)
        }
        pacer.attach(to: .view(host))
        return pacer
    }

    // --- [REPORTS]

    private enum SampleKind { case moving, stationary, released }

    func report() {
        switch (state, press) {
        case (.began, let active?), (.changed, let active?), (.ended, let active?):
            let pending = active.unreported
            active.unreported.removeAll()
            let release = state == .ended ? pending.indices.last : nil
            pending.indices.lazy.prefix { _ in self.press === active }.forEach { index in
                let next = pending[index]
                let kind: SampleKind = index == release ? .released : next.event?.type == .flagsChanged ? .stationary : .moving
                var value = contact(next.reading, of: active, kind: kind)
                value.receivedAlignmentInput = next.event.flatMap { alignmentFeedback?.record($0) } == true
                let change = kind == .released && active.pendingEnd != nil ? nil : changed
                active.pendingEnd = ended
                change?(value)
                finish(value, of: kind == .released ? active : nil)
            }
        case (.cancelled, _), (.failed, _): finish(nil, of: press)
        case (.possible, _), (_, nil): return
        @unknown default: return
        }
    }

    private func finish(_ contact: Contact?, of ending: Press?) {
        let retired = ending != nil && ending === press ? press.take() : nil
        retired?.complete(with: contact)
    }

    private func contact(_ reading: Reading, of press: Press, kind: SampleKind = .moving) -> Contact {
        let last = kind == .stationary ? press.track : nil
        let here = last?.position ?? project(reading)
        let start = last?.origin ?? project(press.start).location
        let origin = press.track?.origin ?? start
        let previous = press.track?.velocity ?? VelocityEstimator<CGPoint.AnimatableData>(.window()).recording(start, at: .seconds(press.start.timestamp))
        let translation = last?.translation ?? CGSize(width: here.location.x - start.x, height: here.location.y - start.y)
        let point = CGPoint(x: origin.x + translation.width, y: origin.y + translation.height)
        let (velocity, speed): (VelocityEstimator<CGPoint.AnimatableData>, CGVector)
        switch kind {
        case .stationary: (velocity, speed) = (previous, .zero)
        case .released: (velocity, speed) = (previous, previous.velocity(releasedAt: point, time: .seconds(reading.timestamp)) ?? .zero)
        case .moving:
            velocity = previous.recording(point, at: .seconds(reading.timestamp))
            speed = velocity.velocity
        }
        press.track = (origin, here, translation, velocity)
        var contact = Contact(
            start: origin, location: here.location, localLocation: here.local, translation: translation, velocity: speed, timestamp: reading.timestamp,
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
        recognizer.configure(rule: contact.rule, drag: contact.drag, isAllowed: isAllowed)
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

    func report(to action: @MainActor (EventModifiers, Int) -> Void) {
        switch (state, press) {
        case (.ended, let value?): action(value.modifiers, value.count)
        case (_, _): return
        }
    }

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

    func handleNSGestureRecognizerAction(_ recognizer: ClickRecognizer, context _: Context) { recognizer.report(to: perform) }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension EnvironmentValues { @Entry package var alignmentFeedback: NSAlignmentFeedbackFilter? }

extension NSAlignmentFeedbackFilter {
    @MainActor fileprivate func record(_ event: NSEvent) -> Bool {
        switch event.type {
        case .flagsChanged: return false
        case let type where NSAlignmentFeedbackFilter.inputEventMask.contains(NSEvent.EventTypeMask(type: type)):
            update(with: event)
            return true
        default: return false
        }
    }
}

extension NSGestureRecognizer.State {
    fileprivate var isRecognizing: Bool { self == .began || self == .changed }

    fileprivate var cancellation: Self? {
        switch self {
        case .began, .changed: .cancelled
        case .possible: .failed
        case .cancelled, .failed, .ended: nil
        @unknown default: nil
        }
    }

    func following(_ phase: MouseButton.Phase, isMet: Bool) -> Self? {
        switch (self, phase) {
        case (.possible, .down) where isMet, (.possible, .dragged) where isMet: .began
        case (.began, .dragged), (.changed, .dragged): .changed
        case (.began, .up), (.changed, .up): .ended
        case (.possible, .up): isMet ? .ended : .failed
        case (.possible, .down), (.possible, .dragged), (.began, .down), (.changed, .down), (.ended, _), (.cancelled, _), (.failed, _): nil
        @unknown default: nil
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
