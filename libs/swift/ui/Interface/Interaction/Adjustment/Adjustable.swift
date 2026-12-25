internal import MemberwiseInit
internal import Pointer
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

struct Adjusting: ViewModifier {
    private enum Hand {
        case drag(Adjustment.Hold)
        case wheel(Adjustment.Hold, factor: Double, isCoasting: Bool)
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
    var valueOfSecondClick: Double?
    var onHold: (Int) -> Void = { _ in }

    @Environment(\.theme) private var theme
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.layoutDirection) private var layoutDirection
    @Environment(\.motionPolicy) private var motionPolicy
    @State private var size: CGSize = .zero
    @State private var hand: Hand?
    @State private var touch = Touch()

    private var adjustment: Adjustment { Adjustment(parts, pointer: pointer, theme: theme, size: size, layoutDirection: layoutDirection, thumbRadius: thumbRadius) }

    private var isCoasting: Bool {
        switch hand {
        case .wheel(_, _, let isCoasting): isCoasting
        case .drag, nil: false
        }
    }

    func body(content: Content) -> some View {
        let (lock, resizing): (Drag.AxisLock, PointerStyle) =
            switch Set(parts.map(\.axis)) {
            case [.horizontal]: (.horizontal, .columnResize)
            case [.vertical]: (.vertical, .rowResize)
            default: (.free, .rectSelection)
            }
        let (distance, style): (CGFloat, PointerStyle?) =
            switch pointer {
            case .position: (0, nil)
            case .steps(_, movesScale: false): (Drag.Configuration().minimumDistance, resizing)
            case .steps(_, movesScale: true): (Drag.Configuration().minimumDistance, hand == nil ? .grabIdle : .grabActive)
            }
        content.contentShape(.interaction, .rect).onGeometryChange(for: CGSize.self) { geometry in
            geometry.size
        } action: { measured in
            size = measured
        }.pointerStyle(isEnabled ? style : nil).pointerDrag(
            Drag.Configuration(minimumDistance: distance, axisLock: lock), shouldBegin: { !needsThumb || adjustment.thumb(near: $0, values: session.value) != nil }, onTransition: drag
        ).onRoutedWheel(scroll).sensoryFeedback(trigger: touch) { old, new in motionPolicy.permitsCrossfade && new.isFelt(after: old) ? .alignment : nil }.task(id: isCoasting) {
            let rest: Result<Void, any Error>? = isCoasting ? await Result(catching: { () async throws(any Error) in try await Task.sleep(for: WheelRoutingPolicy().momentumHandoff) }) : nil
            switch rest {
            case .success?: release()
            case .failure?, nil: break
            }
        }.onChange(of: isEnabled) { release(reverting: true) }.onDisappear { release(reverting: true) }
    }

    private func release(reverting: Bool = false) {
        switch hand.take() {
        case .some: session.end(reverting: reverting)
        case nil: break
        }
    }

    private func apply(_ moved: (hold: Adjustment.Hold, values: SIMD2<Double>), isLanding: Bool) {
        session.write(moved.values)
        touch = Touch(marks: moved.hold.parts.map { feedback.mark(at: session.value[$0], on: parts[$0].admitted) }, isLanding: isLanding)
        moved.hold.parts.forEach(onHold)
    }

    // --- [DRAG]

    private func drag(_ transition: Drag.Transition) {
        switch (transition.phase, transition.sample, hand) {
        case (.active, let sample?, .drag(let hold)): move(hold, with: sample, isLanding: false)
        case (.active, let sample?, _):
            session.begin()
            move(adjustment.hold(at: sample.startLocation, values: session.value), with: sample, isLanding: true)
        case (.ended, let sample?, .drag(let hold)):
            let last = adjustment.move(hold, with: sample, values: session.value)
            let isSecondClick = last.hold.isStill && last.values == session.origin
            apply((last.hold, valueOfSecondClick.flatMap { isSecondClick ? SIMD2(repeating: $0) : nil } ?? last.values), isLanding: last.hold.isStill)
            release()
        case (.ended, _, _): release()
        case (.cancelled, _, _): release(reverting: true)
        case (.idle, _, _), (.pending, _, _), (.active, nil, _): break
        }
    }

    private func move(_ hold: Adjustment.Hold, with sample: Drag.Sample, isLanding: Bool) {
        let moved = adjustment.move(hold, with: sample, values: session.value)
        hand = .drag(moved.hold)
        apply(moved, isLanding: isLanding)
    }

    // --- [WHEEL]

    private func scroll(_ delivery: WheelDelivery) -> Bool {
        switch (delivery, hand) {
        case (.packet, .drag): return false
        case (.packet(let event, _, let location, let onset?), _):
            let hold = adjustment.hold(at: location, values: session.value)
            let factor = theme.adjustment.factor(for: EventModifiers(appKitFlags: onset.modifiers))
            let turns = theme.adjustment.respondsToScroll && adjustment.runsAlong(event.delta)
            let moved: (hold: Adjustment.Hold, values: SIMD2<Double>) = turns ? adjustment.scroll(hold, by: event, factor: factor, values: session.value) : (hold, session.value)
            switch moved.hold.cursor {
            case hold.cursor: return false
            default:
                session.begin()
                turn(moved, factor: factor, stage: event.timing.stage)
                return true
            }
        case (.packet(let event, _, _, nil), .wheel(let hold, let factor, _)):
            turn(adjustment.scroll(hold, by: event, factor: factor, values: session.value), factor: factor, stage: event.timing.stage)
            return true
        case (.interrupted, .wheel):
            release()
            return false
        case (.interrupted, _), (.packet(_, _, _, nil), nil): return false
        }
    }

    private func turn(_ moved: (hold: Adjustment.Hold, values: SIMD2<Double>), factor: Double, stage: WheelEvent.Timing.Stage) {
        hand = .wheel(moved.hold, factor: factor, isCoasting: stage == .gesture(.ended))
        apply(moved, isLanding: false)
        switch stage {
        case .impulse, .gesture(.cancelled), .momentum(.ended), .momentum(.cancelled): release()
        case .gesture, .momentum, .preview, .ignored: break
        }
    }
}

struct AdjustingByKey: ViewModifier {
    let session: EditSession<SIMD2<Double>>
    let parts: [AdjustableAxis]
    let pointer: AdjustmentPointer
    var part: Int?

    @Environment(\.theme) private var theme
    @Environment(\.layoutDirection) private var layoutDirection

    func body(content: Content) -> some View {
        content.onKeyPress(keys: RovingDelta.keys, phases: [.down, .repeat]) { press in
            let isPlain = press.modifiers.isDisjoint(with: [.command, .control])
            let key = isPlain ? RovingDelta.movement(for: press.key, axes: [.horizontal, .vertical], layoutDirection: layoutDirection) : nil
            let adjustment = Adjustment(parts, pointer: pointer, theme: theme, size: .zero, layoutDirection: layoutDirection)
            switch key.flatMap({ adjustment.press($0, factor: theme.adjustment.factor(for: press.modifiers), only: part, values: session.value) }) {
            case let values?:
                session.set(values)
                return .handled
            case nil: return .ignored
            }
        }
    }
}

struct AdjustingElement: ViewModifier {
    let session: EditSession<SIMD2<Double>>
    let parts: [AdjustableAxis]
    let pointer: AdjustmentPointer
    var part: Int?

    func body(content: Content) -> some View {
        content.focusable().modifier(AdjustingByKey(session: session, parts: parts, pointer: pointer, part: part)).accessibilityRepresentation {
            ForEach(parts.indices.filter { index in (part ?? index) == index }, id: \.self) { index in AdjustableElement(values: parts[index], value: session.binding[index]) }
        }
    }
}

private struct AdjustableElement: View {
    let values: AdjustableAxis
    @Binding var value: Double

    @Environment(\.locale) private var locale

    var body: some View {
        let scale = values.admitted
        Group {
            switch scale.isBounded && scale.range.lowerBound < scale.range.upperBound {
            case true: Slider(value: Binding(get: { scale.clamp(value) }, set: { value = scale.snap($0) }), in: scale.range) { values.title }
            case false: values.title
            }
        }.accessibilityValue(values.describe(value, locale)).accessibilityAdjustableAction { direction in value = scale.advance(value, by: direction == .increment ? 1 : -1) }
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
        let standard = theme.adjustment.distance.map { distance in max(distance, 1) } ?? theme.spacing.lg + theme.spacing.xs
        let distance: CGFloat =
            switch pointer {
            case .steps(let every?, _) where every > 0: every
            case .steps, .position: standard
            }
        self.init(parts: parts, pointer: pointer, metrics: theme.adjustment, distance: distance, size: size, layoutDirection: layoutDirection, thumbRadius: thumbRadius)
    }
}

extension Double {
    var paired: SIMD2<Double> {
        get { SIMD2(self, 0) }
        set { self = newValue.x }
    }
}

extension FixedWidthInteger {
    fileprivate var real: Double {
        get { Double(self) }
        set { self = newValue.isNaN ? self : Self(clamping: Int128(Swift.min(Swift.max(newValue.rounded(), -0x1p126), 0x1p126))) }
    }
}

extension Binding where Value: FixedWidthInteger { public var real: Binding<Double> { self[dynamicMember: \.real] } }

extension View {
    public func adjustable(
        _ value: Binding<Double>, _ values: AdjustableAxis, along axis: Axis = .horizontal, pointer: AdjustmentPointer = .steps(), feedback: AdjustmentFeedback = .off,
        onEditingChanged: @escaping (Bool) -> Void = { _ in }
    ) -> some View { modifier(AdjustableModifier(value: Edited(value.paired, onEditingChanged: onEditingChanged), parts: [values.along(axis)], pointer: pointer, feedback: feedback)) }

    public func adjustable(
        _ point: Binding<SIMD2<Double>>, x: AdjustableAxis, y: AdjustableAxis, pointer: AdjustmentPointer = .steps(), feedback: AdjustmentFeedback = .off,
        onEditingChanged: @escaping (Bool) -> Void = { _ in }
    ) -> some View { modifier(AdjustableModifier(value: Edited(point, onEditingChanged: onEditingChanged), parts: [x, y.along(.vertical)], pointer: pointer, feedback: feedback)) }
}
