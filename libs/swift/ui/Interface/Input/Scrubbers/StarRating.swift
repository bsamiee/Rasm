public import Foundation
public import SwiftUI

// --- [MODELS] --------------------------------------------------------------------------

public struct StarRatingScale: Equatable, Hashable, Sendable {
    public let maximum: Int
    public let allowsHalfSteps: Bool
    public let allowsClear: Bool

    public init(maximum: Int = 5, allowsHalfSteps: Bool = false, allowsClear: Bool = true) {
        self.maximum = max(1, maximum)
        self.allowsHalfSteps = allowsHalfSteps
        self.allowsClear = allowsClear
    }

    public var step: Double { allowsHalfSteps ? 0.5 : 1.0 }
    public var minimum: Double { allowsClear ? 0 : step }

    public func clamped(_ value: Double) -> Double {
        let bounded = min(max(value.isNaN ? minimum : value, minimum), Double(maximum))
        let quantized = (bounded / step).rounded() * step
        return min(max(quantized, minimum), Double(maximum))
    }

    public func value(atNormalizedX x: Double, layoutDirection: LayoutDirection) -> Double {
        let clampedX = min(max(x, 0), 1)
        let directed = layoutDirection == .rightToLeft ? 1 - clampedX : clampedX
        let continuous = directed * Double(maximum)
        let stepped = (continuous / step).rounded(.up) * step
        return x.isNaN || allowsClear && continuous <= step / 2 ? minimum : clamped(stepped)
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

public struct StarRating: View {
    // --- [STATE]

    private enum Access {
        case editable
        case readOnly
        case disabled
    }

    private let title: LocalizedStringResource
    @Binding private var rating: Double
    private let scale: StarRatingScale
    private let requestedSize: CGFloat?
    private let symbols: (empty: String, filled: String)
    private let tint: AdaptiveColor?
    private let isReadOnly: Bool
    private let valueLabel: ((Double) -> Text)?

    @Environment(\.theme) private var theme
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.layoutDirection) private var layoutDirection
    @Environment(\.pixelLength) private var pixelLength
    @FocusState private var isFocused: Bool
    @State private var stripWidth: CGFloat = 0
    @State private var hoveredRating: Double?
    @State private var drag: (values: ScrubSession<Double>, moved: Bool)?
    @State private var feedback = 0

    public init(
        _ title: LocalizedStringResource, rating: Binding<Double>, scale: StarRatingScale = StarRatingScale(), symbolSize: CGFloat? = nil,
        symbols: (empty: String, filled: String) = ("star", "star.fill"), tint: AdaptiveColor? = nil, isReadOnly: Bool = false, valueLabel: ((Double) -> Text)? = nil
    ) {
        self.title = title
        _rating = rating
        self.scale = scale
        requestedSize = symbolSize.flatMap { $0.isFinite && $0 > 0 ? $0 : nil }
        self.symbols = symbols
        self.tint = tint
        self.isReadOnly = isReadOnly
        self.valueLabel = valueLabel
    }

    private var symbolSize: CGFloat { max(pixelLength, requestedSize ?? theme.spacing.lg) }
    private var access: Access { isEnabled ? (isReadOnly ? .readOnly : .editable) : .disabled }
    private var isInteractive: Bool { access == .editable }
    private var displayedRating: Double { hoveredRating ?? scale.clamped(rating) }

    private func rating(at location: CGFloat) -> Double {
        let spacing = theme.spacing.xxs
        let stride = symbolSize + spacing
        let x = layoutDirection == .rightToLeft ? stripWidth - location : location
        let index = max(0, (x + spacing / 2) / stride)
        let cell = index.rounded(.down)
        let offset = min(max((x - cell * stride) / symbolSize, 0), 1)
        return scale.value(atNormalizedX: Double(cell + offset) / Double(scale.maximum), layoutDirection: .leftToRight)
    }

    // --- [BODY]

    @ViewBuilder public var body: some View {
        let current = scale.clamped(rating)

        let clearLabel = LocalizedStringResource("Clear rating", bundle: .module)
        let canClear = isInteractive && scale.allowsClear && current > 0
        let readout = valueLabel?(current)
        let control = HStack(spacing: theme.spacing.xs) {
            HStack(spacing: theme.spacing.xxs) { ForEach(1...scale.maximum, id: \.self) { index in starGlyph(for: index) } }.contentShape(.rect).onGeometryChange(for: CGFloat.self) { proxy in
                proxy.size.width
            } action: { width in
                stripWidth = width
            }.onHoverIntent(onSample: { sample in hoveredRating = isInteractive && sample.isInside && drag == nil && stripWidth > 0 ? rating(at: sample.location.x) : nil }) { hovering in
                hoveredRating = hovering ? hoveredRating : nil
            }.pointerDrag(Drag.Configuration(minimumDistance: 0, axisLock: .horizontal), isEnabled: isInteractive, onTransition: handleDrag).pointerStyle(isInteractive ? .link : nil).focusVisibleRing(
                isFocused: isFocused
            ).focusable(isInteractive).focused($isFocused).focusEffectDisabled().onKeyPress(
                keys: [.leftArrow, .rightArrow, .downArrow, .delete, .home, .end], phases: [.down, .repeat], action: handleKeyPress)
            readout?.font(theme.typography.caption).foregroundStyle(theme.colors.secondary)
            (canClear ? clearLabel : nil).map { label in FieldClearButton(label: label) { write(0) } }
        }.onChange(of: isInteractive) { _, interactive in (interactive ? nil : cancelDrag)?() }.onChange(of: scale) { _, _ in cancelDrag() }.onChange(of: layoutDirection) { _, _ in cancelDrag() }
            .onDisappear(perform: cancelDrag).motionSensoryFeedback(.selection, trigger: feedback).accessibilityElement(children: .ignore).accessibilityLabel(Text(title)).accessibilityValue(
                readout ?? Text("\(Text(current, format: .number)) of \(Text(scale.maximum, format: .number))", bundle: .module)
            ).accessibilityRespondsToUserInteraction(isInteractive).accessibilityActions { (canClear ? clearLabel : nil).map { label in Button(label) { write(0) } } }
        switch access {
        case .editable:
            control.accessibilityAdjustableAction { direction in
                switch (drag, direction) {
                case (nil, .increment): write(scale.clamped(current + scale.step))
                case (nil, .decrement): write(scale.clamped(current - scale.step))
                default: ()
                }
            }
        case .readOnly, .disabled: control
        }
    }

    // --- [RENDERING]

    private func starGlyph(for index: Int) -> some View {
        let fill = min(max(displayedRating - Double(index - 1), 0), 1)
        return Image(systemName: symbols.empty).resizable().scaledToFit().foregroundStyle(theme.colors[isEnabled ? .muted : .disabled]).accessibilityHidden(true).overlay {
            Image(systemName: symbols.filled).resizable().scaledToFit().foregroundStyle(isEnabled ? tint ?? theme.colors.warning : theme.colors.disabled).mask(alignment: .leading) {
                Rectangle().frame(width: symbolSize * fill)
            }.accessibilityHidden(true)
        }.frame(width: symbolSize, height: symbolSize).motionAnimation(.micro, value: fill)
    }

    // --- [EVENTS]

    private func handleDrag(_ transition: Drag.Transition) {
        switch (transition.phase, transition.sample) {
        case (.active, let sample?) where isInteractive && stripWidth > 0:
            switch drag {
            case nil:
                drag = (ScrubSession(origin: rating), false)
                isFocused = true
            case .some: ()
            }
            hoveredRating = nil
            switch drag {
            case let state? where state.values.current.bitPattern == rating.bitPattern:
                write(rating(at: sample.location.x))
                let moved = state.moved || abs(sample.translation.width) >= Drag.Configuration().minimumDistance
                drag = (state.values.updating(rating), moved)
            case .some, nil: ()
            }
        case (.ended, let sample?) where isInteractive && stripWidth > 0:
            switch drag.take() {
            case let state? where state.values.current.bitPattern == rating.bitPattern:
                let candidate = rating(at: sample.location.x)
                let tapped = !state.moved && abs(sample.translation.width) < Drag.Configuration().minimumDistance
                write(tapped && scale.allowsClear && scale.clamped(state.values.origin) == candidate ? 0 : candidate)
            case .some, nil: ()
            }
            hoveredRating = nil
        case (.ended, _):
            drag = nil
            hoveredRating = nil
        case (.cancelled, _): cancelDrag()
        case (.idle, _), (.pending, _), (.active, _): ()
        }
    }

    private func cancelDrag() {
        switch drag.take() {
        case let state? where state.values.current.bitPattern == rating.bitPattern: rating = state.values.origin
        case .some, nil: ()
        }
        hoveredRating = nil
    }

    private func write(_ next: Double) {
        let previous = rating.bitPattern
        switch next.bitPattern == previous ? nil : next {
        case let updated?:
            rating = updated
            feedback &+= rating.bitPattern == previous ? 0 : 1
        case nil: ()
        }
    }

    private func handleKeyPress(_ press: KeyPress) -> KeyPress.Result {
        let current = scale.clamped(rating)
        let canAdjust = isInteractive && drag == nil && press.modifiers.isDisjoint(with: [.command, .control])
        switch (canAdjust, press.key, scale.allowsClear) {
        case (true, .delete, true), (true, .downArrow, true):
            write(0)
            return .handled
        case (true, .home, _), (true, .end, _):
            write(press.key == .home ? scale.minimum : Double(scale.maximum))
            return .handled
        case (true, _, _):
            switch ValueScrubbingMath.keyboardDelta(key: press.key, modifiers: press.modifiers, axes: .horizontal, layoutDirection: layoutDirection) {
            case let delta?:
                let ticks = delta.x.sign == .minus ? min(-1, delta.x) : max(1, delta.x)
                write(scale.clamped(current + scale.step * ticks))
                return .handled
            case nil: return .ignored
            }
        default: return .ignored
        }
    }
}
