internal import AppKit
internal import Foundation
internal import MemberwiseInit
internal import Pointer
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

struct Adjusting: ViewModifier {
    private struct Press {
        let id = UUID()
        let contact: Contact
        let revision: UUID?
        let values: SIMD2<Double>
        let hold: Adjustment.Hold
        let isRepeat: Bool

        var part: Int { hold.parts.first ?? 0 }
    }

    private struct Grip {
        let session: EditSession<SIMD2<Double>>
        var hold: Adjustment.Hold
        var wheel: EventModifiers?
    }

    private enum Hand {
        case press(Press)
        case grip(Grip)
    }

    private struct Subject: Equatable {
        let isAvailable: Bool
        let scales: [NumericScale]
        let revision: UUID?
        let value: SIMD2<UInt64>
    }

    private struct Touch: Equatable {
        var marks: [Double?] = []
        var isLanding = true

        func isFelt(after old: Self) -> Bool { !isLanding && zip(marks, old.marks).contains { mark, old in mark != nil && mark != old } }
    }

    let session: EditSession<SIMD2<Double>>
    let parts: [AdjustableAxis]
    let pointer: AdjustmentPointer
    let feedback: AdjustmentFeedback
    var thumbRadius: CGFloat = 0
    var needsThumb = false
    var receivesPointer = true
    var valueOfSecondClick: Double?
    var onHold: (Int) -> Void = { _ in }
    var onEdit: (@MainActor (Int) -> Void)?
    var onReset: (@MainActor () -> Void)?
    var onCursor: ((Int, Double?) -> Void)?

    @Environment(\.theme) private var theme
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.layoutDirection) private var layoutDirection
    @Environment(\.motionPolicy) private var motionPolicy

    @State private var size: CGSize = .zero
    @State private var hand: Hand?
    @State private var awaited: (press: Press, deadline: SuspendingClock.Instant)?
    @State private var touch = Touch()

    private var adjustment: Adjustment { Adjustment(parts, pointer: pointer, theme: theme, size: size, layoutDirection: layoutDirection, thumbRadius: thumbRadius) }
    private var isAvailable: Bool { isEnabled && parts.contains { $0.admitted.canMove } }

    func body(content: Content) -> some View {
        let axes = Set(parts.map(\.axis))
        let style: PointerStyle? =
            switch pointer {
            case .position: nil
            case .steps(_, movesScale: true): hand == nil ? .grabIdle : .grabActive
            case .steps: axes == [.horizontal] ? .columnResize : axes == [.vertical] ? .rowResize : .rectSelection
            }
        let value = session.value
        let subject = Subject(isAvailable: isAvailable, scales: parts.map(\.admitted), revision: session.revision, value: SIMD2(value.x.bitPattern, value.y.bitPattern))
        let escape: (() -> Void)? = hand == nil && awaited == nil ? nil : { cancel() }
        let held = content.contentShape(.interaction, .rect).onGeometryChange(for: CGSize.self, of: \.size) { size = $0 }.pointerStyle(isAvailable ? style : nil).pointerDrag(
            isEnabled: isAvailable && receivesPointer, shouldBegin: admit, onClick: pointer.isPositional ? click : nil, onTransition: drag
        ).onRoutedWheel(scroll)
        let felt = held.sensoryFeedback(trigger: touch) { old, new -> SensoryFeedback? in motionPolicy.permitsCrossfade && new.isFelt(after: old) ? .alignment : nil }
        return felt.task(id: awaited?.press.id) { [awaited] in
            switch awaited {
            case let due? where (try? await SuspendingClock().sleep(until: due.deadline)) != nil: step(due.press)
            default: ()
            }
        }.onHoverIntent { isInside in awaited = isInside ? awaited : nil }.onExitCommand(perform: escape).onChange(of: subject) { old, new in reconcile(from: old, to: new) }.onDisappear(
            perform: cancel)
    }

    // --- [OWNERSHIP]

    private func matches(_ press: Press) -> Bool { isAvailable && press.revision == session.revision && !session.isActive && Edit.matches(press.values, session.value) }
    private func matches(_ grip: Grip) -> Bool { isAvailable && grip.session.isCurrent(for: session) }

    private func reconcile(from old: Subject, to new: Subject) {
        awaited = awaited.flatMap { old.scales == new.scales && matches($0.press) ? $0 : nil }
        switch hand {
        case .press(let press) where old.scales != new.scales || !matches(press): hand = nil
        case .grip(let grip) where !matches(grip) || old.scales.count != new.scales.count || grip.hold.parts.contains(where: { old.scales[$0] != new.scales[$0] }): cancel()
        default: ()
        }
    }

    private func grab(_ hold: Adjustment.Hold, wheel: EventModifiers? = nil) -> Grip? {
        (hand, awaited) = (nil, nil)
        return session.claim().map { Grip(session: $0, hold: hold, wheel: wheel) }
    }

    private func advance(_ grip: Grip, to moved: (hold: Adjustment.Hold, values: SIMD2<Double>), isLanding: Bool = false) {
        hand = .grip(Grip(session: grip.session, hold: moved.hold, wheel: grip.wheel))
        (Edit.matches(moved.values, grip.session.value) ? nil : grip.session)?.set(moved.values)
        let accepted = grip.session.value
        touch = Touch(marks: moved.hold.parts.map { feedback.mark(at: accepted[$0], on: parts[$0].admitted) }, isLanding: isLanding)
        (isLanding ? moved.hold.parts : []).forEach(onHold)
        moved.hold.parts.forEach { onCursor?($0, moved.hold.cursor[$0]) }
    }

    private func release(reverting: Bool = false) {
        switch hand.take() {
        case .grip(let grip)?:
            grip.hold.parts.forEach { onCursor?($0, nil) }
            grip.session.end(reverting: reverting)
        case .press?, nil: ()
        }
    }

    private func cancel() {
        awaited = nil
        release(reverting: true)
    }

    // --- [PRESS]

    private func admit(_ contact: Contact) -> Bool {
        let (first, values) = (awaited?.press, session.value)
        let hold = adjustment.hold(at: contact.start, values: values)
        let isRepeat = contact.clickCount == 2 && first.map { matches($0) && $0.part == hold.parts.first ?? 0 && $0.contact.modifiers == contact.modifiers } == true
        let isReached = !needsThumb || adjustment.thumb(near: contact.start, values: values) != nil
        awaited = nil
        switch hand {
        case .grip?: return false
        case _ where !isAvailable || session.isActive || !isReached: return false
        case .press?, nil:
            hand = .press(Press(contact: contact, revision: session.revision, values: values, hold: hold, isRepeat: isRepeat))
            return true
        }
    }

    private func drag(_ transition: Drag.Transition) {
        switch (hand, transition.phase, transition.sample) {
        case (.press(let press)?, .active, let sample?) where matches(press) && adjustment.runsAlong(sample.translation):
            grab(press.hold).map { grip in advance(grip, to: adjustment.move(grip.hold, by: sample.translation, modifiers: sample.modifiers, values: grip.session.value), isLanding: true) }
        case (.grip(let grip)?, .active, let sample?) where grip.wheel == nil: advance(grip, to: move(grip, with: sample))
        case (.grip(let grip)?, .ended, let sample?) where grip.wheel == nil:
            advance(grip, to: move(grip, with: sample))
            release()
        case (.press?, .cancelled, _), (.press?, .ended, _): hand = nil
        case (.grip(let grip)?, .cancelled, _) where grip.wheel == nil: cancel()
        default: ()
        }
    }

    private func move(_ grip: Grip, with sample: Drag.Sample) -> (hold: Adjustment.Hold, values: SIMD2<Double>) {
        adjustment.move(grip.hold, by: sample.delta, modifiers: sample.modifiers, values: grip.session.value)
    }

    // --- [ACTIVATION]

    private func click(_: Contact) {
        switch hand.take() {
        case .press(let press)? where matches(press):
            switch theme.adjustment.activation(for: press.contact, isRepeat: press.isRepeat, canEdit: onEdit != nil, canReset: onReset != nil, doubleClickInterval: NSEvent.doubleClickInterval) {
            case .reset: onReset?()
            case .edit: onEdit?(press.part)
            case .place: place(press)
            case .step(let deadline): awaited = SuspendingClock().instant(atUptime: deadline).map { (press, $0) }
            case nil: ()
            }
        default: ()
        }
    }

    private func place(_ press: Press) {
        let moved = adjustment.move(press.hold, by: .zero, modifiers: press.contact.modifiers, values: press.values).values
        let cleared = Edit.matches(press.values, moved) ? valueOfSecondClick.map { SIMD2($0, 0) } : nil
        press.hold.parts.forEach(onHold)
        session.set(cleared ?? moved)
    }

    private func step(_ press: Press) {
        switch awaited?.press.id {
        case let id? where id == press.id && !Task.isCancelled && matches(press):
            awaited = nil
            let next = adjustment.step(press.part, toward: press.contact.start, factor: theme.adjustment.factor(for: press.contact.modifiers), values: press.values)
            (Edit.matches(next, press.values) ? nil : session)?.set(next)
        default: ()
        }
    }

    // --- [WHEEL]

    private func scroll(_ delivery: WheelDelivery) -> Bool {
        switch (delivery, hand) {
        case (.packet(let event, _, let location, let onset?), .press?), (.packet(let event, _, let location, let onset?), nil):
            return begin(event, at: location, modifiers: EventModifiers(appKitFlags: onset.modifiers))
        case (.packet(let event, _, _, nil), .grip(let grip)?) where event.timing.stage != .impulse && grip.wheel != nil && matches(grip):
            let stage = event.timing.stage.traits
            advance(grip, to: stage.moves ? adjustment.scroll(grip.hold, by: event, modifiers: grip.wheel ?? [], values: grip.session.value) : (grip.hold, grip.session.value))
            settle(after: stage)
            return true
        case (.interrupted, .grip(let grip)?) where grip.wheel != nil:
            release()
            return false
        default: return false
        }
    }

    private func begin(_ event: WheelEvent, at location: CGPoint, modifiers: EventModifiers) -> Bool {
        let (values, stage) = (session.value, event.timing.stage.traits)
        let hold = Adjustment.Hold(parts: adjustment.hold(at: location, values: values).parts, cursor: values)
        let moved = adjustment.scroll(hold, by: event, modifiers: modifiers, values: values)
        let isWanted = isAvailable && theme.adjustment.respondsToScroll && stage.begins && event.hasMotion && adjustment.runsAlong(CGSize(width: event.delta.dx, height: event.delta.dy))
        let grip = isWanted && !session.isActive && !Edit.matches(moved.hold.cursor, values) ? grab(hold, wheel: modifiers) : nil
        grip.map { advance($0, to: moved, isLanding: true) }
        settle(after: stage)
        return grip != nil
    }

    private func settle(after stage: (begins: Bool, moves: Bool, ends: Bool)) {
        switch hand {
        case .grip(let grip)? where stage.ends && grip.wheel != nil: release()
        default: ()
        }
    }
}

struct AdjustingByKey: ViewModifier {
    let session: EditSession<SIMD2<Double>>
    let parts: [AdjustableAxis]
    let pointer: AdjustmentPointer
    var part: Int?
    var reversedAxes: Axis.Set = []

    @Environment(\.theme) private var theme
    @Environment(\.layoutDirection) private var layoutDirection
    @Environment(\.isEnabled) private var isEnabled

    func body(content: Content) -> some View {
        content.onFieldKey(RovingDelta.keys) { press in
            let isAdmitted = isEnabled && !session.isActive && press.modifiers.isDisjoint(with: [.command, .control])
            let key = isAdmitted ? RovingDelta.movement(for: press.key, axes: [.horizontal, .vertical], layoutDirection: layoutDirection) : nil
            let adjustment = Adjustment(parts, pointer: pointer, theme: theme, size: .zero, layoutDirection: layoutDirection)
            let proposal = key.flatMap { key in adjustment.press(key, factor: theme.adjustment.factor(for: press.modifiers), only: part, values: session.value, reversedAxes: reversedAxes) }
            proposal.map { session.set($0) }
            return proposal != nil
        }
    }
}

@MemberwiseInit(.package) package struct AdjustingElement: ViewModifier {
    package let session: EditSession<SIMD2<Double>>
    package let parts: [AdjustableAxis]
    package let pointer: AdjustmentPointer
    package var part: Int? = nil
    package var reversedAxes: Axis.Set = []
    package var actions: [(title: Text, action: @MainActor () -> Void)] = []

    package func body(content: Content) -> some View {
        let selected = parts.indices.filter { (part ?? $0) == $0 }
        content.focusable(selected.contains { parts[$0].admitted.canMove }, interactions: .edit).modifier(
            AdjustingByKey(session: session, parts: parts, pointer: pointer, part: part, reversedAxes: reversedAxes)
        ).accessibilityRepresentation {
            ForEach(selected, id: \.self) { index in AdjustableElement(axis: parts[index], session: session.part(\.[index]), actions: index == selected.first ? actions : []) }
        }
    }
}

struct AdjustableElement: View {
    let axis: AdjustableAxis
    let session: EditSession<Double>
    var actions: [(title: Text, action: @MainActor () -> Void)] = []

    @Environment(\.locale) private var locale
    @Environment(\.isEnabled) private var isEnabled

    var body: some View {
        let (scale, value, revision) = (axis.admitted, session.value, session.revision)
        let isOpen: @MainActor () -> Bool = { isEnabled && !session.isActive && revision == session.revision }
        let position = Binding<Double>(
            get: { @MainActor in scale.clamp(session.value) },
            set: { @MainActor next, transaction in
                let proposed = scale.snap(next)
                (isOpen() && proposed != session.value ? session : nil)?.binding.transaction(transaction).wrappedValue = proposed
            })
        Group {
            if scale.isBounded, scale.canMove {
                Slider(value: position, in: scale.range) {
                    axis.title
                } minimumValueLabel: {
                    axis.describe(scale.advance(value, by: -.infinity), locale)
                } maximumValueLabel: {
                    axis.describe(scale.advance(value, by: .infinity), locale)
                }
            } else {
                axis.title
            }
        }.accessibilityValue(axis.describe(value, locale)).accessibilityAdjustableAction { direction in
            (isOpen() ? scale.neighbor(of: session.value, by: direction == .increment ? 1 : -1) : nil).map(session.set)
        }.accessibilityActions { ForEach(actions.enumerated(), id: \.offset) { _, choice in Button(action: choice.action) { choice.title } } }
    }
}

private struct AdjustableModifier: ViewModifier {
    @Edited var value: SIMD2<Double>

    let parts: [AdjustableAxis]
    let pointer: AdjustmentPointer
    let feedback: AdjustmentFeedback

    func body(content: Content) -> some View {
        content.modifier(Adjusting(session: $value, parts: parts, pointer: pointer, feedback: feedback)).modifier(AdjustingElement(session: $value, parts: parts, pointer: pointer))
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Adjustment {
    init(_ parts: [AdjustableAxis], pointer: AdjustmentPointer, theme: Theme, size: CGSize, layoutDirection: LayoutDirection, thumbRadius: CGFloat = 0) {
        let standard = theme.adjustment.distance.map { distance in max(distance.positiveFinite ?? 1, 1) } ?? (theme.spacing.lg + theme.spacing.xs).positiveFinite ?? 1
        let distance: CGFloat =
            switch pointer {
            case .steps(let every?, _) where every.positiveFinite != nil: every
            case .steps, .position: standard
            }
        self.init(parts: parts, pointer: pointer, metrics: theme.adjustment, distance: distance, size: size, layoutDirection: layoutDirection, thumbRadius: thumbRadius)
    }
}

extension WheelEvent.Timing.Stage {
    fileprivate var traits: (begins: Bool, moves: Bool, ends: Bool) {
        switch self {
        case .impulse: (true, true, true)
        case .gesture(.began), .gesture(.changed): (true, true, false)
        case .gesture(.ended), .momentum(.began), .momentum(.changed): (false, true, false)
        case .momentum(.ended): (false, true, true)
        case .gesture(.cancelled), .momentum(.cancelled): (false, false, true)
        case .ignored, .preview: (false, false, false)
        }
    }
}

extension Double {
    var paired: SIMD2<Double> {
        get { SIMD2(self, 0) }
        set { self = newValue.x }
    }
}

extension View {
    public func adjustable(
        _ value: some EditSource<Double>, _ values: AdjustableAxis, along axis: Axis = .horizontal, pointer: AdjustmentPointer = .steps(), feedback: AdjustmentFeedback = .off
    ) -> some View { modifier(AdjustableModifier(value: Edited(value).part(\.paired), parts: [values.along(axis)], pointer: pointer, feedback: feedback)) }

    public func adjustable(_ point: some EditSource<SIMD2<Double>>, x: AdjustableAxis, y: AdjustableAxis, pointer: AdjustmentPointer = .steps(), feedback: AdjustmentFeedback = .off) -> some View {
        modifier(AdjustableModifier(value: Edited(point), parts: [x, y.along(.vertical)], pointer: pointer, feedback: feedback))
    }
}
