public import CoreGraphics
internal import Pointer
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

public enum ScrubPrecision: Equatable, Hashable, Sendable {
    case standard
    case coarse
    case fine

    public init(modifiers: EventModifiers) {
        self =
            switch (modifiers.contains(.shift), modifiers.contains(.option)) {
            case (true, false): .coarse
            case (false, true): .fine
            case (true, true), (false, false): .standard
            }
    }

    public var multiplier: Double {
        switch self {
        case .standard: 1.0
        case .coarse: 10.0
        case .fine: 0.1
        }
    }
}

// --- [MODELS] --------------------------------------------------------------------------

@MainActor public struct EditableField<ID: Hashable, Value> {
    public let id: ID
    private let read: @MainActor (ID) -> Value?
    private let write: @MainActor (ID, Value, Value, Transaction) -> Value?

    public init(id: ID, read: @escaping @MainActor (_ id: ID) -> Value?, commit: @escaping @MainActor (_ id: ID, _ expected: Value, _ proposed: Value, _ transaction: Transaction) -> Value?) {
        self.id = id
        self.read = read
        self.write = commit
    }

    public var value: Value? { read(id) }

    @discardableResult public func commit(_ proposed: Value, replacing expected: Value, transaction: Transaction = .init()) -> Value? { write(id, expected, proposed, transaction) }

    public func binding(fallback: @autoclosure @escaping @MainActor () -> Value) -> Binding<Value> {
        Binding(get: { read(id) ?? fallback() }, set: { proposed, transaction in _ = write(id, read(id) ?? fallback(), proposed, transaction) })
    }
}

public struct ScrubSession<Value: Equatable & Sendable>: Equatable, Sendable {
    public let origin: Value
    public private(set) var current: Value

    public init(origin: Value) {
        self.origin = origin
        self.current = origin
    }

    @discardableResult public mutating func update(_ next: Value) -> Value {
        self = updating(next)
        return current
    }

    func updating(_ next: Value) -> Self { Self(origin: origin, current: next) }

    private init(origin: Value, current: Value) { (self.origin, self.current) = (origin, current) }

    public func revert() -> Value { origin }
}

public enum ValueScrubbingMath: Sendable {
    private static func resolvedDivisor(pointsPerStep: CGFloat) -> Double { Double(pointsPerStep.isFinite && pointsPerStep > 0 ? pointsPerStep : 1) }

    public static func directionalSign(axis: Axis, layoutDirection: LayoutDirection) -> Double { axis == .horizontal && layoutDirection == .rightToLeft ? -1 : 1 }

    public static func signedStepDelta(translation: CGSize, axis: Axis, pointsPerStep: CGFloat, layoutDirection: LayoutDirection, modifiers: EventModifiers) -> Double {
        let divisor = resolvedDivisor(pointsPerStep: pointsPerStep)
        let axisDistance = axis == .horizontal ? Double(translation.width) : Double(-translation.height)
        let sign = directionalSign(axis: axis, layoutDirection: layoutDirection)
        let precision = ScrubPrecision(modifiers: modifiers).multiplier
        return axisDistance * sign / divisor * precision
    }

    static func wheelStepDelta(_ sample: WheelSample, axis: Axis, pointsPerStep: CGFloat, layoutDirection: LayoutDirection, precision: ScrubPrecision) -> Double {
        let sign = directionalSign(axis: axis, layoutDirection: layoutDirection)
        let divisor = resolvedDivisor(pointsPerStep: pointsPerStep)
        return sign * (sample.isPrecise ? Double(sample.delta) / divisor : Double(sample.delta)) * precision.multiplier
    }

    public static func signedPlanarStepDelta(translation: CGSize, pointsPerStep: CGFloat, layoutDirection: LayoutDirection, modifiers: EventModifiers) -> (x: Double, y: Double) {
        (
            x: signedStepDelta(translation: translation, axis: .horizontal, pointsPerStep: pointsPerStep, layoutDirection: layoutDirection, modifiers: modifiers),
            y: signedStepDelta(translation: translation, axis: .vertical, pointsPerStep: pointsPerStep, layoutDirection: layoutDirection, modifiers: modifiers)
        )
    }

    public static func keyboardDelta(key: KeyEquivalent, modifiers: EventModifiers, axes: Axis.Set, layoutDirection: LayoutDirection) -> (x: Double, y: Double)? {
        let precision = ScrubPrecision(modifiers: modifiers).multiplier
        let horizontalStep = precision * directionalSign(axis: .horizontal, layoutDirection: layoutDirection)
        return switch (modifiers.isDisjoint(with: [.control, .command]), key) {
        case (true, .rightArrow) where axes.contains(.horizontal): (horizontalStep, 0)
        case (true, .leftArrow) where axes.contains(.horizontal): (-horizontalStep, 0)
        case (true, .upArrow) where axes.contains(.vertical): (0, precision)
        case (true, .downArrow) where axes.contains(.vertical): (0, -precision)
        default: nil
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension View {
    public func valueScrubbing(
        _ value: Binding<Double>, scale: NumericScale, axis: Axis = .horizontal, pointsPerStep: CGFloat? = nil, onEditingChanged: (@MainActor (Bool) -> Void)? = nil
    ) -> some View {
        let channels = [axis: ValueScrubbingModifier.Channel(value: value, scale: scale)]
        return modifier(ValueScrubbingModifier(channels: channels, wheelAxis: axis, pointsPerStep: pointsPerStep, onEditingChanged: onEditingChanged))
    }

    public func planarValueScrubbing(
        x: Binding<Double>, y: Binding<Double>, xScale: NumericScale, yScale: NumericScale, pointsPerStep: CGFloat? = nil, xLabel: Text? = nil, yLabel: Text? = nil,
        onEditingChanged: (@MainActor (Bool) -> Void)? = nil
    ) -> some View {
        let channels: [Axis: ValueScrubbingModifier.Channel] = [
            .horizontal: .init(value: x, scale: xScale, label: xLabel ?? Text("Horizontal value", bundle: .module)),
            .vertical: .init(value: y, scale: yScale, label: yLabel ?? Text("Vertical value", bundle: .module))
        ]
        return modifier(ValueScrubbingModifier(channels: channels, wheelAxis: nil, pointsPerStep: pointsPerStep, onEditingChanged: onEditingChanged))
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

private struct ValueScrubbingModifier: ViewModifier {
    // --- [MODELS]

    struct Channel {
        let value: Binding<Double>
        let scale: NumericScale
        var label: Text?

        @MainActor var current: Double { value.wrappedValue }

        @MainActor func write(_ next: Double) {
            switch next.bitPattern == current.bitPattern ? nil : next {
            case let updated?: value.wrappedValue = updated
            case nil: break
            }
        }
    }

    private struct WheelAnchor: Equatable {
        let value: Double
        let cursor: Double

        static func == (lhs: Self, rhs: Self) -> Bool { lhs.value.bitPattern == rhs.value.bitPattern && lhs.cursor.bitPattern == rhs.cursor.bitPattern }
    }

    private struct WheelEdit {
        let sequence: WheelSequence<WheelAnchor>
        let precision: ScrubPrecision
    }

    private struct DragEdit {
        let values: ScrubSession<[Axis: Double]>
        let base: [Axis: Double]
        let translation: CGSize
        let precision: ScrubPrecision
    }

    // --- [STATE]

    let channels: [Axis: Channel]
    let wheelAxis: Axis?
    let pointsPerStep: CGFloat?
    let onEditingChanged: (@MainActor (Bool) -> Void)?

    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.layoutDirection) private var layoutDirection
    @Environment(\.theme) private var theme
    @Environment(\.pixelLength) private var pixelLength
    @State private var session: DragEdit?
    @State private var wheel: WheelEdit?

    private var axes: Axis.Set { (channels[.horizontal] == nil ? [] : Axis.Set.horizontal).union(channels[.vertical] == nil ? [] : .vertical) }
    private var values: [Axis: Double] { channels.mapValues(\.current) }
    private var stepDistance: CGFloat { max(pixelLength, pointsPerStep.flatMap { $0.isFinite && $0 > 0 ? $0 : nil } ?? theme.spacing.lg + theme.spacing.xs) }

    // --- [BODY]

    func body(content: Content) -> some View {
        let axisLock: Drag.AxisLock =
            switch wheelAxis {
            case .horizontal: .horizontal
            case .vertical: .vertical
            case nil: .free
            }
        let pointerStyle: PointerStyle =
            switch wheelAxis {
            case .horizontal: .columnResize(directions: .all)
            case .vertical: .rowResize(directions: .all)
            case nil: .rectSelection
            }
        let interactive = content.pointerStyle(isEnabled ? pointerStyle : nil).pointerDrag(Drag.Configuration(axisLock: axisLock), isEnabled: isEnabled, onTransition: handleDrag).onKeyPress(
            keys: [.leftArrow, .rightArrow, .upArrow, .downArrow, .home, .end], phases: [.down, .repeat], action: handleKeyPress
        ).onChange(of: isEnabled) { _, enabled in (enabled ? nil : reset)?() }.onChange(of: channels.mapValues(\.scale)) { _, _ in finishWheel() }.onDisappear(perform: reset)
        switch (wheelAxis, wheelAxis.flatMap { channels[$0] }) {
        case (let axis?, let channel?):
            let handoff = wheel?.sequence.pendingSnap
            interactive.onRoutedWheel { delivery in handleScroll(delivery, on: axis, through: channel) }.accessibilityRespondsToUserInteraction(isEnabled).accessibilityAdjustableAction { direction in
                adjust(channel, direction: direction)
            }.task(id: handoff) {
                switch handoff {
                case let expected?:
                    let delay = await Result(catching: { () async throws(any Error) in try await Task.sleep(for: WheelSequence<WheelAnchor>.handoffDelay) })
                    switch delay {
                    case .success where !Task.isCancelled && wheel?.sequence == expected: finishWheel()
                    case .success, .failure: break
                    }
                case nil: break
                }
            }
        default:
            interactive.accessibilityActions {
                ForEach(Axis.allCases, id: \.self) { axis in
                    channels[axis].map { channel in
                        Group {
                            Button {
                                adjust(channel, direction: .increment)
                            } label: {
                                Text("Increase \(channel.label ?? Text(axis == .horizontal ? "Horizontal value" : "Vertical value", bundle: .module))", bundle: .module)
                            }
                            Button {
                                adjust(channel, direction: .decrement)
                            } label: {
                                Text("Decrease \(channel.label ?? Text(axis == .horizontal ? "Horizontal value" : "Vertical value", bundle: .module))", bundle: .module)
                            }
                        }
                    }
                }
            }
        }
    }

    // --- [INPUT]

    private func adjust(_ channel: Channel, direction: AccessibilityAdjustmentDirection) {
        switch (isEnabled, session, direction) {
        case (true, nil, .increment): adjust(channel, by: 1)
        case (true, nil, .decrement): adjust(channel, by: -1)
        default: break
        }
    }

    private func adjust(_ channel: Channel, by offset: Double) {
        finishWheel()
        let current = channel.current
        let next = channel.scale.advance(current, steps: 1, scaleMultiplier: offset)
        switch next.bitPattern == current.bitPattern ? nil : next {
        case let next?:
            onEditingChanged?(true)
            switch channel.current.bitPattern == current.bitPattern ? next : nil {
            case let value?: channel.write(value)
            case nil: break
            }
            onEditingChanged?(false)
        case nil: break
        }
    }

    private func handleKeyPress(_ press: KeyPress) -> KeyPress.Result {
        switch (isEnabled, session, press.key, press.modifiers.isDisjoint(with: [.control, .command, .option, .shift])) {
        case (true, nil, .home, true), (true, nil, .end, true):
            let toMaximum = press.key == .end
            let updated = Axis.allCases.compactMap { axis -> (Channel, Double)? in
                channels[axis].flatMap { channel in
                    switch (channel.scale.hasBoundedDomain, channel.scale.boundedRange) {
                    case (true, let range?):
                        let target = channel.scale.snap(toMaximum ? range.upperBound : range.lowerBound)
                        return target.bitPattern == channel.current.bitPattern ? nil : (channel, target)
                    default: return nil
                    }
                }
            }
            switch updated.isEmpty {
            case true: return .ignored
            case false:
                finishWheel()
                onEditingChanged?(true)
                updated.forEach { channel, value in channel.write(value) }
                onEditingChanged?(false)
                return .handled
            }
        default: break
        }
        let steps = ValueScrubbingMath.keyboardDelta(key: press.key, modifiers: press.modifiers, axes: axes, layoutDirection: layoutDirection)
        switch (isEnabled, session, steps) {
        case (true, nil, let steps?) where steps.x != 0:
            switch channels[.horizontal] {
            case let channel?: adjust(channel, by: steps.x)
            case nil: break
            }
            return .handled
        case (true, nil, let steps?):
            switch channels[.vertical] {
            case let channel?: adjust(channel, by: steps.y)
            case nil: break
            }
            return .handled
        default: return .ignored
        }
    }

    private func handleDrag(_ transition: Drag.Transition) {
        switch (transition.phase, transition.sample) {
        case (.active, let sample?) where isEnabled:
            switch session {
            case nil:
                finishWheel()
                onEditingChanged?(true)
                let origin = values
                let active = DragEdit(values: ScrubSession(origin: origin), base: origin, translation: .zero, precision: ScrubPrecision(modifiers: sample.modifiers))
                updateDrag(active, from: sample)
            case let active?: updateDrag(active, from: sample)
            }
        case (.ended, let sample?) where isEnabled:
            switch session {
            case let active?: updateDrag(active, from: sample)
            case nil: break
            }
            finishDrag(reverts: false)
        case (.ended, _): finishDrag(reverts: false)
        case (.cancelled, _): finishDrag(reverts: true)
        case (.idle, _), (.pending, _), (.active, _): break
        }
    }

    private func updateDrag(_ active: DragEdit, from sample: Drag.Sample) {
        let displayed = values
        let stillEditing = active.values.current.mapValues(\.bitPattern) == displayed.mapValues(\.bitPattern)
        switch stillEditing ? active : nil {
        case let active?:
            let precision = ScrubPrecision(modifiers: sample.modifiers)
            let samePrecision = active.precision == precision
            let base = samePrecision ? active.base : displayed
            let anchor = samePrecision ? active.translation : CGSize(width: sample.translation.width - sample.delta.width, height: sample.translation.height - sample.delta.height)
            let movement = CGSize(width: sample.translation.width - anchor.width, height: sample.translation.height - anchor.height)
            Axis.allCases.forEach { axis in
                switch (channels[axis], base[axis]) {
                case (let channel?, let start?):
                    let steps = ValueScrubbingMath.signedStepDelta(translation: movement, axis: axis, pointsPerStep: stepDistance, layoutDirection: layoutDirection, modifiers: sample.modifiers)
                    switch channel.scale.dragged(from: channel.scale.clamp(start), by: steps, precision: precision) {
                    case let updated?: channel.write(updated)
                    case nil: break
                    }
                default: break
                }
            }
            session = DragEdit(values: active.values.updating(values), base: base, translation: anchor, precision: precision)
        case nil: break
        }
    }

    private func finishDrag(reverts: Bool) {
        switch session.take() {
        case let active?:
            let origin = reverts && active.values.current.mapValues(\.bitPattern) == values.mapValues(\.bitPattern) ? active.values.origin : nil
            switch origin {
            case let origin?:
                Axis.allCases.forEach { axis in
                    switch (channels[axis], origin[axis]) {
                    case (let channel?, let value?): channel.write(value)
                    default: break
                    }
                }
            case nil: break
            }
            onEditingChanged?(false)
        case nil: break
        }
    }

    private func reset() {
        finishDrag(reverts: true)
        finishWheel()
    }

    private func finishWheel() {
        switch wheel.take() {
        case .some: onEditingChanged?(false)
        case nil: break
        }
    }

    private func handleScroll(_ delivery: WheelDelivery, on axis: Axis, through channel: Channel) -> Bool {
        switch delivery {
        case .packet(let event, _, _, let onset) where isEnabled && session == nil:
            let sample = WheelSample(event, axis: axis, startsSequence: onset != nil)
            let impulse = event.timing.stage == .impulse
            let previous = impulse ? nil : wheel
            let precision = onset.map { ScrubPrecision(modifiers: EventModifiers(appKitFlags: $0.modifiers)) } ?? previous?.precision
            switch (precision, sample.startsSequence || previous != nil) {
            case (let precision?, true): return scroll(sample, on: axis, through: channel, precision: precision, impulse: impulse)
            default: return false
            }
        case .interrupted, .packet:
            finishWheel()
            return false
        }
    }

    private func scroll(_ sample: WheelSample, on axis: Axis, through channel: Channel, precision: ScrubPrecision, impulse: Bool) -> Bool {
        let previous = impulse ? nil : wheel
        let sequence = previous?.sequence ?? .idle
        let fresh = WheelAnchor(value: channel.current, cursor: channel.scale.clamp(channel.current))
        let current = sequence.pendingPosition.flatMap { anchor in anchor.value.bitPattern == fresh.value.bitPattern ? anchor : nil } ?? fresh
        let outcome = sequence.receiving(
            sample, position: current,
            advance: { anchor in
                let steps = ValueScrubbingMath.wheelStepDelta(sample, axis: axis, pointsPerStep: stepDistance, layoutDirection: layoutDirection, precision: precision)
                return channel.scale.scrolled(value: anchor.value, cursor: anchor.cursor, by: steps, isPrecise: sample.isPrecise, precision: precision).map { updated in
                    WheelAnchor(value: updated.value, cursor: updated.cursor)
                }
            }, finalize: { anchor in WheelAnchor(value: anchor.value, cursor: channel.scale.clamp(anchor.value)) })
        return outcome.map { next in
            let beganEditing = next.consumed && wheel == nil
            (beganEditing ? onEditingChanged : nil)?(true)
            switch next.position.value.bitPattern != fresh.value.bitPattern && channel.current.bitPattern == fresh.value.bitPattern ? next.position.value : nil {
            case let value?: channel.write(value)
            case nil: break
            }
            let accepted = channel.current.bitPattern == next.position.value.bitPattern
            let updated = accepted ? next.sequence : next.sequence.rejectingWrite(for: sample, committed: channel.current.bitPattern != fresh.value.bitPattern)
            switch (impulse, updated == .idle) {
            case (true, _): (beganEditing ? onEditingChanged : nil)?(false)
            case (false, true):
                wheel = nil
                (beganEditing || previous != nil ? onEditingChanged : nil)?(false)
            case (false, false): wheel = .init(sequence: updated, precision: precision)
            }
            return next.consumed && (accepted || !sample.startsSequence || channel.current.bitPattern != fresh.value.bitPattern)
        } ?? false
    }
}
