internal import AppKit
internal import CasePaths
internal import Foundation
internal import MemberwiseInit
internal import Pointer
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

struct Adjusting: ViewModifier {
    fileprivate struct Press {
        let id = UUID()
        let contact: Contact
        let revision: UUID?
        let values: SIMD2<Double>
        let hold: Adjustment.Hold
        let isRepeat: Bool

        var part: Int { hold.parts.first ?? 0 }
    }

    fileprivate struct Grip {
        let session: EditSession<SIMD2<Double>>
        let hold: Adjustment.Hold

        @MainActor func end(reverting: Bool, clearing cursor: ((Int, Double?) -> Void)?) {
            hold.parts.forEach { cursor?($0, nil) }
            session.end(reverting: reverting)
        }
    }

    @CasePathable @dynamicMemberLookup fileprivate enum Hand {
        case idle
        case press(Press)
        case pending(press: Press, deadline: SuspendingClock.Instant)
        case dragging(Grip)
        case scrolling(Grip, EventModifiers)

        var grip: Grip? { self[case: \.dragging] ?? self[case: \.scrolling]?.0 }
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
    var movesWithThumb = false
    var receivesPointer = true
    var valueOfSecondClick: Double?
    var onHold: (Int) -> Void = { _ in }
    var onEdit: (@MainActor (Int) -> Void)?
    var onReset: (@MainActor () -> Void)?
    var onCursor: ((Int, Double?) -> Void)?

    @Environment(\.configuredTheme) private var theme
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.layoutDirection) private var layoutDirection
    @Environment(\.motionPolicy) private var motionPolicy

    @State private var size: CGSize = .zero
    @State private var hand = Hand.idle
    @State private var touch = Touch()

    private var adjustment: Adjustment { Adjustment(parts, pointer: pointer, theme: theme, size: size, layoutDirection: layoutDirection, thumbRadius: thumbRadius) }
    private var isAvailable: Bool { isEnabled && parts.contains { $0.admitted.canMove } }

    func body(content: Content) -> some View {
        let style = adjustment.pointerStyle(isActive: !hand.is(\.idle))
        let value = session.value
        let subject = Subject(isAvailable: isAvailable, scales: parts.map(\.admitted), revision: session.revision, value: SIMD2(value.x.bitPattern, value.y.bitPattern))
        let activation: @MainActor (Contact) -> Void = click
        let onClick = pointer.is(\.position) ? activation : nil
        let target = content.contentShape(movesWithThumb ? [] : .interaction, .rect).onGeometryChange(for: CGSize.self, of: \.size) { size = $0 }
        let styled = target.pointerStyle(isAvailable ? style : nil)
        let tracked = styled.pointerDrag(theme.adjustment.drag, isEnabled: isAvailable && receivesPointer, shouldBegin: admit, onClick: onClick, onTransition: drag)
        let held = tracked.onRoutedWheel(scroll)
        let felt = held.sensoryFeedback(trigger: touch) { old, new -> SensoryFeedback? in motionPolicy.permitsCrossfade && new.isFelt(after: old) ? .alignment : nil }
        return felt.background {
            hand.pending.map { due in
                SwiftUI.Color.clear.allowsHitTesting(false).task(id: due.press.id) {
                    let elapsed = (try? await SuspendingClock().sleep(until: due.deadline)) != nil
                    step(due.press, elapsed: elapsed)
                }
            }
        }.onHoverIntent { isInside in hand = isInside || hand.pending == nil ? hand : .idle }.onAdjustmentCancel(isEnabled: !hand.is(\.idle), cancel).onChange(of: subject) { old, new in
            reconcile(from: old, to: new)
        }.onDisappear { cancel() }
    }

    // --- [OWNERSHIP]

    private func matches(_ press: Press) -> Bool { isAvailable && press.revision == session.revision && !session.isActive && Edit.matches(press.values, session.value) }
    private func matches(_ grip: Grip) -> Bool { isAvailable && grip.session.isCurrent(for: session) && grip.session.isUndisturbed }

    private func reconcile(from old: Subject, to new: Subject) {
        let next: Hand =
            switch hand {
            case .idle: .idle
            case .press(let press), .pending(let press, _): old.scales == new.scales && matches(press) ? hand : .idle
            case .dragging(let grip), .scrolling(let grip, _): matches(grip) && old.scales.count == new.scales.count && grip.hold.parts.allSatisfy { old.scales[$0] == new.scales[$0] } ? hand : .idle
            }
        let retired = next.is(\.idle) ? hand.grip : nil
        hand = next
        retired?.end(reverting: true, clearing: onCursor)
    }

    @discardableResult private func begin(_ hold: Adjustment.Hold, moving moved: (hold: Adjustment.Hold, values: SIMD2<Double>), wheel: EventModifiers? = nil, ending: Bool = false) -> Bool {
        hand = .idle
        switch session.claim() {
        case let claim?:
            advance(Grip(session: claim, hold: hold), to: moved, wheel: wheel, isLanding: true, ending: ending)
            return true
        case nil: return false
        }
    }

    private func advance(_ grip: Grip, to moved: (hold: Adjustment.Hold, values: SIMD2<Double>), wheel: EventModifiers? = nil, isLanding: Bool = false, ending: Bool = false) {
        let next = Grip(session: grip.session, hold: moved.hold)
        hand = wheel.map { .scrolling(next, $0) } ?? .dragging(next)
        grip.session.adjust(to: moved.values)
        let accepted = grip.session.value
        touch = Touch(marks: moved.hold.parts.map { feedback.mark(at: accepted[$0], on: parts[$0].admitted) }, isLanding: isLanding)
        moved.hold.parts.forEach { onCursor?($0, moved.hold.cursor[$0]) }
        moved.hold.parts.lazy.filter { isLanding || !grip.hold.parts.contains($0) }.forEach(onHold)
        let finished = ending && grip.session.isCurrent(for: session)
        let retired = finished ? hand.grip : nil
        hand = finished ? .idle : hand
        retired?.end(reverting: false, clearing: onCursor)
    }

    @discardableResult private func cancel() -> Bool {
        let previous = hand
        hand = .idle
        previous.grip?.end(reverting: true, clearing: onCursor)
        return !previous.is(\.idle)
    }

    // --- [PRESS]

    private func admit(_ contact: Contact) -> Bool {
        let first = hand.pending?.press
        let values = session.value
        let canPress = isAvailable && !session.isActive && (!needsThumb || adjustment.thumb(near: contact.start, values: values) != nil)
        switch hand {
        case .dragging, .scrolling: return false
        case .press, .pending, .idle:
            let hold = canPress ? adjustment.hold(at: contact.start, values: values, movesWithThumb: movesWithThumb) : nil
            let isRepeat = contact.clickCount == 2 && first.map { matches($0) && $0.hold.parts == hold?.parts && $0.contact.modifiers == contact.modifiers } == true
            hand = hold.map { .press(Press(contact: contact, revision: session.revision, values: values, hold: $0, isRepeat: isRepeat)) } ?? .idle
            return canPress
        }
    }

    private func drag(_ transition: Drag.Transition) {
        switch (hand, transition.phase, transition.sample) {
        case (.press(let press), .active, let sample?) where matches(press) && adjustment.runsAlong(sample.translation):
            begin(press.hold, moving: adjustment.move(press.hold, by: sample.translation, modifiers: sample.modifiers, values: press.values))
        case (.dragging(let grip), _, _) where !matches(grip): cancel()
        case (.dragging(let grip), .active, let sample?), (.dragging(let grip), .ended, let sample?):
            advance(grip, to: adjustment.move(grip.hold, by: sample.delta, modifiers: sample.modifiers, values: grip.session.value), ending: transition.phase == .ended)
        case (.press, .cancelled, _), (.press, .ended, _): hand = .idle
        case (.dragging, .cancelled, _): cancel()
        case (.idle, _, _), (.press, _, _), (.pending, _, _), (.dragging, _, _), (.scrolling, _, _): return
        }
    }

    // --- [ACTIVATION]

    private func click(_ contact: Contact) {
        let press = hand.press.flatMap { $0.contact == contact ? $0 : nil }
        let activation = press.flatMap { press in
            matches(press)
                ? theme.adjustment.activation(for: contact, isRepeat: press.isRepeat, canEdit: onEdit != nil, canReset: onReset != nil, doubleClickInterval: NSEvent.doubleClickInterval) : nil
        }
        let (next, action): (Hand, (@MainActor () -> Void)?) =
            switch (press, activation) {
            case (nil, _): (hand, nil)
            case (.some, nil): (.idle, nil)
            case (.some, .reset): (.idle, onReset)
            case (let press?, .edit): (.idle, { @MainActor in onEdit?(press.part) })
            case (let press?, .place): (.idle, { @MainActor in place(press) })
            case (let press?, .step(let deadline)): (SuspendingClock().instant(atUptime: deadline).map { .pending(press: press, deadline: $0) } ?? .idle, nil)
            }
        hand = next
        action?()
    }

    private func place(_ press: Press) {
        let moved = adjustment.move(press.hold, by: .zero, modifiers: press.contact.modifiers, values: press.values).values
        press.hold.parts.forEach(onHold)
        let next = Edit.matches(press.values, moved) ? valueOfSecondClick?.paired : moved
        session.adjust(to: next)
    }

    private func step(_ press: Press, elapsed: Bool) {
        let due = hand.pending.flatMap { pending in elapsed && !Task.isCancelled && pending.press.id == press.id && matches(press) ? pending.press : nil }
        hand = due == nil ? hand : .idle
        let proposal = due.flatMap { press in
            let (factor, bypass) = theme.adjustment.response(to: press.contact.modifiers)
            return adjustment.step(press.part, toward: press.contact.start, factor: factor, bypass: bypass, values: press.values)
        }
        session.adjust(to: proposal)
    }

    // --- [WHEEL]

    private func scroll(_ delivery: WheelDelivery) -> Bool {
        switch (delivery, hand) {
        case (.packet(let event, _, let location, let onset?), .press), (.packet(let event, _, let location, let onset?), .idle), (.packet(let event, _, let location, let onset?), .pending):
            let modifiers = EventModifiers(appKitFlags: onset.modifiers)
            let values = session.value
            let stage = event.timing.stage.traits
            let accepts = isAvailable && !session.isActive && theme.adjustment.respondsToScroll && stage.begins && event.hasMotion
            let move = accepts ? adjustment.scroll(at: location, by: event, modifiers: modifiers, values: values) : nil
            return move.map { begin($0.hold, moving: $0, wheel: modifiers, ending: stage.ends) } ?? false
        case (.packet(let event, _, _, _), .scrolling) where event.timing.phase.contains(.cancelled):
            cancel()
            return true
        case (.packet(let event, _, _, nil), .scrolling(let grip, let held)) where event.timing.stage != .impulse && matches(grip):
            let stage = event.timing.stage.traits
            let modifiers = event.timing.isMomentum ? held : EventModifiers(appKitFlags: event.modifiers)
            let moved = stage.moves ? adjustment.scroll(grip.hold, by: event, modifiers: modifiers, values: grip.session.value) : (grip.hold, grip.session.value)
            advance(grip, to: moved, wheel: modifiers, ending: stage.ends)
            return true
        case (.interrupted, .scrolling(let grip, _)):
            hand = .idle
            grip.end(reverting: false, clearing: onCursor)
            return false
        default: return false
        }
    }

}

struct AdjustingByKey: ViewModifier {
    let session: EditSession<SIMD2<Double>>
    let parts: [AdjustableAxis]
    let pointer: AdjustmentPointer
    var part: Int?
    var reversedAxes: Axis.Set = []

    @Environment(\.configuredTheme) private var theme
    @Environment(\.layoutDirection) private var layoutDirection
    @Environment(\.appearsActive) private var appearsActive
    @Environment(\.isEnabled) private var isEnabled

    private struct Hold {
        let key: KeyEquivalent
        let session: EditSession<SIMD2<Double>>
    }

    @FocusState private var focused: Bool
    @State private var held: Hold?

    private var isAvailable: Bool { isEnabled && appearsActive && held.map { $0.session.isCurrent(for: session) && $0.session.isUndisturbed } != false }

    var selection: [Int] { parts.indices.filter { part == nil || part == $0 } }

    func body(content: Content) -> some View {
        let scales: [NumericScale]? = isAvailable ? selection.map { parts[$0].admitted } : nil
        let keys: Set<KeyEquivalent> = RovingDelta.keys.union([.escape])
        let input = content.focused($focused).onFieldKey(keys, phases: .all) { press in receive(press) }
        let escape: (@MainActor () -> Bool)? = held.map { _ in cancel }
        return input.escapeAction(escape).onChange(of: focused ? scales : nil) { _, next in end(reverting: next != nil || !isAvailable) }.onDisappear { end(reverting: true) }
    }

    @discardableResult private func end(reverting: Bool = false) -> Bool { held.take()?.session.end(reverting: reverting) != nil }

    private func cancel() -> Bool { end(reverting: true) }

    private func receive(_ press: KeyPress) -> Bool {
        let adjustment = Adjustment(parts, pointer: pointer, theme: theme, size: .zero, layoutDirection: layoutDirection)
        let movement = isAvailable ? adjustment.movement(for: press) : nil
        func proposal(_ movement: (key: RovingDelta, factor: Double, bypass: Bool)) -> SIMD2<Double>? {
            adjustment.press(movement.key, factor: movement.factor, bypass: movement.bypass, only: part, values: session.value, reversedAxes: reversedAxes)
        }
        switch (press.phase, movement, held) {
        case (.up, _, let active?) where active.key == press.key:
            end()
            return true
        case (.up, _, _): return false
        case (_, _, _) where press.key == .escape && press.heldModifiers.isEmpty: return cancel()
        case (.repeat, let movement?, let active?) where active.key == press.key:
            active.session.adjust(to: proposal(movement))
            return true
        case (.down, let movement?, _):
            end()
            let next = proposal(movement)
            held = next.flatMap { _ in session.claim() }.map { Hold(key: press.key, session: $0) }
            held?.session.adjust(to: next)
            return held != nil
        default: return false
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
        let input = AdjustingByKey(session: session, parts: parts, pointer: pointer, part: part, reversedAxes: reversedAxes)
        let selected = input.selection
        content.focusable(selected.contains { parts[$0].admitted.canMove }, interactions: .edit).modifier(input).accessibilityRepresentation {
            ForEach(selected, id: \.self) { index in AdjustableElement(axis: parts[index], session: session.part(\.[index]), actions: actions) }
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
        let reading = axis.describe(value, locale)
        let step: @MainActor (Double) -> Void = { steps in session.adjust(to: isOpen() ? scale.neighbor(of: session.value, by: steps) : nil) }
        let bounds = scale.movementBounds
        Group {
            switch bounds {
            case let bounds? where scale.isBounded:
                let track = axis.scale.isBounded ? axis.scale : scale
                let position = Binding<Double>(
                    get: { @MainActor in track.clamp(session.value) },
                    set: { @MainActor next, transaction in
                        let proposal = isOpen() && next != track.clamp(session.value) ? scale.snap(next) : nil
                        session.adjust(to: proposal, transaction: transaction)
                    })
                Slider(value: position, in: track.range, neutralValue: scale.neutral, enabledBounds: bounds) {
                    axis.title
                } currentValueLabel: {
                    reading
                } minimumValueLabel: {
                    axis.describe(bounds.lowerBound, locale)
                } maximumValueLabel: {
                    axis.describe(bounds.upperBound, locale)
                }.accessibilityAdjustableAction { direction in step(direction == .increment ? 1 : -1) }
            case .some:
                let increment: (() -> Void)? = scale.neighbor(of: value, by: 1) == nil ? nil : { step(1) }
                let decrement: (() -> Void)? = scale.neighbor(of: value, by: -1) == nil ? nil : { step(-1) }
                Stepper(onIncrement: increment, onDecrement: decrement) { axis.title }
            case nil: axis.title
            }
        }.accessibilityValue(reading).accessibilityActions {
            ForEach(actions.enumerated().filter { _ in isOpen() }, id: \.offset) { _, choice in
                Button {
                    session.perform(choice.action, at: revision, isEnabled: isEnabled)
                } label: {
                    choice.title
                }
            }
        }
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

private struct AdjustmentMarker<Marker: View>: View {
    @Edited var value: SIMD2<Double>
    let axis: AdjustableAxis
    let isReversed: Bool
    let marker: Marker

    @Environment(\.layoutDirection) private var layoutDirection
    @Environment(\.configuredTheme.slider.feedback) private var feedback

    var body: some View {
        GeometryReader { geometry in
            let area = CGRect(origin: .zero, size: geometry.size)
            let track = AdjustmentTrack(in: area, of: geometry.size, along: axis.axis, isReversed: isReversed, layoutDirection: layoutDirection)
            let place = track.position(at: axis.scale.fraction(of: value.x))
            let center = axis.axis == .horizontal ? CGPoint(x: place, y: area.midY) : CGPoint(x: area.midX, y: place)
            let pointer = AdjustmentPointer.position(in: area, isReversed: isReversed)
            marker.modifier(Adjusting(session: $value, parts: [axis], pointer: pointer, feedback: feedback, movesWithThumb: true)).modifier(
                AdjustingElement(session: $value, parts: [axis], pointer: pointer)
            ).environment(\.layoutDirection, layoutDirection).position(center)
        }.environment(\.layoutDirection, .leftToRight)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension EditSession {
    @discardableResult fileprivate func adjust(to proposed: Value?, transaction: Transaction? = nil) -> Value? {
        switch proposed {
        case let next? where !Edit.matches(next, value): return (transaction.map { binding.transaction($0) } ?? binding).commit(next)
        default: return nil
        }
    }
}

extension Adjustment {
    init(_ parts: [AdjustableAxis], pointer: AdjustmentPointer, theme: Theme, size: CGSize, layoutDirection: LayoutDirection, thumbRadius: CGFloat = 0) {
        let standard = theme.adjustment.distance.map { distance in max(distance.positiveFinite ?? 1, 1) } ?? (theme.spacing.lg + theme.spacing.xs).positiveFinite ?? 1
        let distance = pointer.steps?.every?.positiveFinite ?? standard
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
    func onAdjustmentCancel(isEnabled: Bool, _ cancel: @escaping @MainActor () -> Bool) -> some View {
        let action = isEnabled ? cancel : nil
        let exit: (() -> Void)? = action.map { perform in { _ = perform() } }
        return escapeAction(action).onExitCommand(perform: exit)
    }

    public func adjustmentMarker<Marker: View>(value: some EditSource<Double>, axis: AdjustableAxis, isReversed: Bool = false, @ContentBuilder marker: () -> Marker) -> some View {
        overlay { AdjustmentMarker(value: Edited(value).part(\.paired), axis: axis, isReversed: isReversed, marker: marker()) }
    }

    public func adjustable(
        _ value: some EditSource<Double>, _ values: AdjustableAxis, along axis: Axis = .horizontal, pointer: AdjustmentPointer = .steps(), feedback: AdjustmentFeedback = .off
    ) -> some View { modifier(AdjustableModifier(value: Edited(value).part(\.paired), parts: [values.along(axis)], pointer: pointer, feedback: feedback)) }

    public func adjustable(_ point: some EditSource<SIMD2<Double>>, x: AdjustableAxis, y: AdjustableAxis, pointer: AdjustmentPointer = .steps(), feedback: AdjustmentFeedback = .off) -> some View {
        modifier(AdjustableModifier(value: Edited(point), parts: [x.along(.horizontal), y.along(.vertical)], pointer: pointer, feedback: feedback))
    }
}
