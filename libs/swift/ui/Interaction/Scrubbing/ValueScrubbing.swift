internal import AppKit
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
                case (true, _): .coarse
                case (false, true): .fine
                case (false, false): .standard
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

@MainActor
public struct EditableField<ID: Hashable, Value> {
    public let id: ID
    private let read: @MainActor (ID) -> Value?
    private let write: @MainActor (ID, Value, Value, Transaction) -> Value?

    public init(
        id: ID,
        read: @escaping @MainActor (_ id: ID) -> Value?,
        commit: @escaping @MainActor (_ id: ID, _ expected: Value, _ proposed: Value, _ transaction: Transaction) -> Value?,
    ) {
        self.id = id
        self.read = read
        self.write = commit
    }

    public var value: Value? { read(id) }

    @discardableResult
    public func commit(
        _ proposed: Value,
        replacing expected: Value,
        transaction: Transaction = .init(),
    ) -> Value? {
        write(id, expected, proposed, transaction)
    }

    public func binding(fallback: @autoclosure @escaping @MainActor () -> Value) -> Binding<Value> {
        Binding(
            get: { read(id) ?? fallback() },
            set: { proposed, transaction in
                _ = write(id, read(id) ?? fallback(), proposed, transaction)
            },
        )
    }
}

public struct ScrubSession<Value: Equatable & Sendable>: Equatable, Sendable {
    public let origin: Value
    public private(set) var current: Value

    public init(origin: Value) {
        self.origin = origin
        self.current = origin
    }

    @discardableResult
    public mutating func update(_ next: Value) -> Value {
        current = next
        return current
    }

    public func revert() -> Value {
        origin
    }
}

public enum ValueScrubbingMath: Sendable {
    private static let defaultPointsPerStep: CGFloat = 16

    private static func resolvedDivisor(pointsPerStep: CGFloat) -> Double {
        Double(max(1, pointsPerStep.isFinite ? pointsPerStep : defaultPointsPerStep))
    }

    public static func directionalSign(axis: Axis, layoutDirection: LayoutDirection) -> Double {
        axis == .horizontal && layoutDirection == .rightToLeft ? -1 : 1
    }

    public static func signedStepDelta(
        translation: CGSize,
        axis: Axis,
        pointsPerStep: CGFloat,
        layoutDirection: LayoutDirection,
        modifiers: EventModifiers,
    ) -> Double {
        let divisor = resolvedDivisor(pointsPerStep: pointsPerStep)
        let axisDistance = axis == .horizontal ? Double(translation.width) : Double(-translation.height)
        let sign = directionalSign(axis: axis, layoutDirection: layoutDirection)
        let precision = ScrubPrecision(modifiers: modifiers).multiplier
        return axisDistance * sign / divisor * precision
    }

    static func wheelStepDelta(
        delta: CGFloat,
        isPrecise: Bool,
        axis: Axis,
        pointsPerStep: CGFloat,
        layoutDirection: LayoutDirection,
        modifiers: EventModifiers,
    ) -> Double {
        let precision = ScrubPrecision(modifiers: modifiers).multiplier
        let sign = directionalSign(axis: axis, layoutDirection: layoutDirection)
        let divisor = resolvedDivisor(pointsPerStep: pointsPerStep)
        return sign * (isPrecise ? Double(delta) / divisor : Double(delta)) * precision
    }

    public static func signedPlanarStepDelta(
        translation: CGSize,
        pointsPerStep: CGFloat,
        layoutDirection: LayoutDirection,
        modifiers: EventModifiers,
    ) -> (x: Double, y: Double) {
        (
            x: signedStepDelta(translation: translation, axis: .horizontal, pointsPerStep: pointsPerStep, layoutDirection: layoutDirection, modifiers: modifiers),
            y: signedStepDelta(translation: translation, axis: .vertical, pointsPerStep: pointsPerStep, layoutDirection: layoutDirection, modifiers: modifiers),
        )
    }

    public static func keyboardDelta(
        key: KeyEquivalent,
        modifiers: EventModifiers,
        axes: Axis.Set,
        layoutDirection: LayoutDirection,
    ) -> (x: Double, y: Double)? {
        guard modifiers.isDisjoint(with: [.control, .command]) else { return nil }
        let precision = ScrubPrecision(modifiers: modifiers).multiplier
        let rightward = layoutDirection == .leftToRight
        let forwardHorizontal: KeyEquivalent = rightward ? .rightArrow : .leftArrow
        let backwardHorizontal: KeyEquivalent = rightward ? .leftArrow : .rightArrow

        return switch key {
            case forwardHorizontal where axes.contains(.horizontal):
                (precision, 0)
            case backwardHorizontal where axes.contains(.horizontal):
                (-precision, 0)
            case .upArrow where axes.contains(.vertical):
                (0, precision)
            case .downArrow where axes.contains(.vertical):
                (0, -precision)
            default:
                nil
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension View {
    public func valueScrubbing(
        _ value: Binding<Double>,
        scale: NumericScale,
        axis: Axis = .horizontal,
        pointsPerStep: CGFloat = 16,
        onEditingChanged: (@MainActor (Bool) -> Void)? = nil,
    ) -> some View {
        modifier(
            ScalarValueScrubbingModifier(
                value: value,
                scale: scale,
                axis: axis,
                pointsPerStep: pointsPerStep,
                onEditingChanged: onEditingChanged,
            )
        )
    }

    public func planarValueScrubbing(
        x: Binding<Double>,
        y: Binding<Double>,
        xScale: NumericScale,
        yScale: NumericScale,
        pointsPerStep: CGFloat = 16,
        onEditingChanged: (@MainActor (Bool) -> Void)? = nil,
    ) -> some View {
        modifier(
            PlanarValueScrubbingModifier(
                x: x,
                y: y,
                xScale: xScale,
                yScale: yScale,
                pointsPerStep: pointsPerStep,
                onEditingChanged: onEditingChanged,
            )
        )
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

private struct ScalarValueScrubbingModifier: ViewModifier {
    private struct WheelAnchor: Equatable {
        let value: Double
        let cursor: Double
    }

    @Binding var value: Double
    let scale: NumericScale
    let axis: Axis
    let pointsPerStep: CGFloat
    let onEditingChanged: (@MainActor (Bool) -> Void)?

    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.layoutDirection) private var layoutDirection
    @State private var session: ScrubSession<Double>?
    @State private var wheel = WheelSequence<WheelAnchor>.idle

    private var cursorStyle: CursorStyle {
        axis == .horizontal ? .columnResize(directions: .all) : .rowResize(directions: .all)
    }

    func body(content: Content) -> some View {
        let axisLock: Drag.AxisLock = axis == .horizontal ? .horizontal : .vertical
        let handoff = wheel.pendingSnap
        content
            .cursorStyle(cursorStyle)
            .pointerDrag(
                Drag.Configuration(minimumDistance: 1, axisLock: axisLock, cancelsOnEscape: true),
                isEnabled: isEnabled,
                onTransition: handleDrag,
            )
            .onWheelScroll(handleScroll)
            .onKeyPress(keys: [.leftArrow, .rightArrow, .upArrow, .downArrow, .escape], phases: [.down, .repeat]) { press in
                handleKeyPress(press)
            }
            .accessibilityAdjustableAction { direction in
                guard isEnabled else { return }
                let steps: Double =
                    switch direction {
                        case .increment: 1
                        case .decrement: -1
                        @unknown default: 0
                    }
                if steps != 0 {
                    value = scale.advance(value, steps: steps)
                }
            }
            .task(id: handoff) {
                guard let handoff else { return }
                do {
                    try await Task.sleep(for: WheelSequence<WheelAnchor>.handoffDelay)
                } catch {
                    return
                }
                if !Task.isCancelled, wheel == handoff { wheel = .idle }
            }
            .onChange(of: isEnabled) { _, enabled in
                if !enabled {
                    cancelActiveSession()
                    wheel = .idle
                }
            }
            .onDisappear {
                cancelActiveSession()
                wheel = .idle
            }
    }

    private func handleKeyPress(_ press: KeyPress) -> KeyPress.Result {
        guard isEnabled else { return .ignored }
        if press.key == .escape {
            guard session != nil else { return .ignored }
            cancelActiveSession()
            return .handled
        }
        guard
            let delta = ValueScrubbingMath.keyboardDelta(
                key: press.key,
                modifiers: press.modifiers,
                axes: axis == .horizontal ? .horizontal : .vertical,
                layoutDirection: layoutDirection,
            )
        else { return .ignored }
        let steps = axis == .horizontal ? delta.x : delta.y
        value = scale.advance(value, steps: 1, scaleMultiplier: steps)
        return .handled
    }

    private func handleDrag(_ transition: Drag.Transition) {
        switch (transition.phase, transition.sample) {
            case (.active, let sample?):
                var active =
                    session
                    ?? {
                        onEditingChanged?(true)
                        return ScrubSession(origin: scale.clamp(value))
                    }()
                let steps = ValueScrubbingMath.signedStepDelta(
                    translation: sample.translation,
                    axis: axis,
                    pointsPerStep: pointsPerStep,
                    layoutDirection: layoutDirection,
                    modifiers: sample.modifiers,
                )
                let next = scale.dragged(from: active.origin, by: steps, precision: ScrubPrecision(modifiers: sample.modifiers)) ?? active.origin
                active.update(next)
                session = active
                value = next
            case (.ended, _):
                if session.take() != nil {
                    onEditingChanged?(false)
                }
            case (.cancelled, _):
                cancelActiveSession()
            case (.idle, _), (.pending, _), (.active, nil):
                break
        }
    }

    private func cancelActiveSession() {
        guard let active = session.take() else { return }
        value = active.revert()
        onEditingChanged?(false)
    }

    private func handleScroll(_ event: NSEvent) -> Bool {
        guard isEnabled, session == nil, let sample = WheelSample(event, axis: axis) else { return false }
        if sample.startsSequence { wheel = .idle }
        let modifiers = EventModifiers(appKitFlags: event.modifierFlags)
        let steps = ValueScrubbingMath.wheelStepDelta(
            delta: sample.delta,
            isPrecise: sample.isPrecise,
            axis: axis,
            pointsPerStep: pointsPerStep,
            layoutDirection: layoutDirection,
            modifiers: modifiers,
        )
        let fresh = WheelAnchor(value: value, cursor: scale.clamp(value))
        let current = wheel.pendingPosition.flatMap { anchor in anchor.value.bitPattern == fresh.value.bitPattern ? anchor : nil } ?? fresh
        guard
            let next = wheel.receiving(
                sample,
                position: current,
                advance: { anchor in
                    scale.scrolled(
                        value: anchor.value,
                        cursor: anchor.cursor,
                        by: steps,
                        isPrecise: sample.isPrecise,
                        precision: ScrubPrecision(modifiers: modifiers),
                    ).map { updated in
                        WheelAnchor(value: updated.value, cursor: updated.cursor)
                    }
                },
                finalize: { anchor in WheelAnchor(value: anchor.value, cursor: scale.clamp(anchor.value)) },
            )
        else { return false }
        if next.position.value.bitPattern != current.value.bitPattern {
            value = next.position.value
        }
        wheel = next.sequence
        return next.consumed
    }
}

private struct PlanarValueScrubbingModifier: ViewModifier {
    private struct Point2D: Equatable, Sendable {
        var x: Double
        var y: Double
    }

    @Binding var x: Double
    @Binding var y: Double
    let xScale: NumericScale
    let yScale: NumericScale
    let pointsPerStep: CGFloat
    let onEditingChanged: (@MainActor (Bool) -> Void)?

    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.layoutDirection) private var layoutDirection
    @State private var session: ScrubSession<Point2D>?

    func body(content: Content) -> some View {
        content
            .cursorStyle(.rectSelection)
            .pointerDrag(
                Drag.Configuration(minimumDistance: 1, axisLock: .free, cancelsOnEscape: true),
                isEnabled: isEnabled,
                onTransition: handleDrag,
            )
            .onKeyPress(keys: [.leftArrow, .rightArrow, .upArrow, .downArrow, .escape], phases: [.down, .repeat]) { press in
                handleKeyPress(press)
            }
            .accessibilityAdjustableAction { direction in
                guard isEnabled else { return }
                let steps: Double =
                    switch direction {
                        case .increment: 1
                        case .decrement: -1
                        @unknown default: 0
                    }
                if steps != 0 {
                    x = xScale.advance(x, steps: steps)
                }
            }
            .onChange(of: isEnabled) { _, enabled in
                if !enabled { cancelActiveSession() }
            }
            .onDisappear(perform: cancelActiveSession)
    }

    private func handleKeyPress(_ press: KeyPress) -> KeyPress.Result {
        guard isEnabled else { return .ignored }
        if press.key == .escape {
            guard session != nil else { return .ignored }
            cancelActiveSession()
            return .handled
        }
        guard
            let delta = ValueScrubbingMath.keyboardDelta(
                key: press.key,
                modifiers: press.modifiers,
                axes: [.horizontal, .vertical],
                layoutDirection: layoutDirection,
            )
        else { return .ignored }
        if delta.x != 0 { x = xScale.advance(x, steps: 1, scaleMultiplier: delta.x) }
        if delta.y != 0 { y = yScale.advance(y, steps: 1, scaleMultiplier: delta.y) }
        return .handled
    }

    private func handleDrag(_ transition: Drag.Transition) {
        switch (transition.phase, transition.sample) {
            case (.active, let sample?):
                var active =
                    session
                    ?? {
                        onEditingChanged?(true)
                        return ScrubSession(origin: Point2D(x: xScale.clamp(x), y: yScale.clamp(y)))
                    }()
                let delta = ValueScrubbingMath.signedPlanarStepDelta(
                    translation: sample.translation,
                    pointsPerStep: pointsPerStep,
                    layoutDirection: layoutDirection,
                    modifiers: sample.modifiers,
                )
                let precision = ScrubPrecision(modifiers: sample.modifiers)
                let nextX = xScale.dragged(from: active.origin.x, by: delta.x, precision: precision) ?? active.origin.x
                let nextY = yScale.dragged(from: active.origin.y, by: delta.y, precision: precision) ?? active.origin.y
                let nextPoint = active.update(Point2D(x: nextX, y: nextY))
                session = active
                x = nextPoint.x
                y = nextPoint.y
            case (.ended, _):
                if session.take() != nil {
                    onEditingChanged?(false)
                }
            case (.cancelled, _):
                cancelActiveSession()
            case (.idle, _), (.pending, _), (.active, nil):
                break
        }
    }

    private func cancelActiveSession() {
        guard let active = session.take() else { return }
        let reverted = active.revert()
        x = reverted.x
        y = reverted.y
        onEditingChanged?(false)
    }
}
