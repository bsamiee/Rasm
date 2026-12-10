internal import Appearance
public import Foundation
internal import Interaction
internal import Motion
internal import Pointer
public import SwiftUI

// --- [MODELS] --------------------------------------------------------------------------

public struct StarRatingScale: Equatable, Hashable, Sendable {
    public let maximum: Int
    public let allowsHalfSteps: Bool
    public let allowsClear: Bool

    public init(
        maximum: Int = 5,
        allowsHalfSteps: Bool = false,
        allowsClear: Bool = true,
    ) {
        self.maximum = max(1, maximum)
        self.allowsHalfSteps = allowsHalfSteps
        self.allowsClear = allowsClear
    }

    public var step: Double {
        allowsHalfSteps ? 0.5 : 1.0
    }

    public func clamped(_ value: Double) -> Double {
        guard value.isFinite else { return 0 }
        let bounded = min(max(value, 0), Double(maximum))
        let quantized = (bounded / step).rounded() * step
        return allowsClear ? quantized : max(step, quantized)
    }

    public func value(atNormalizedX x: Double, layoutDirection: LayoutDirection) -> Double {
        let clampedX = min(max(x, 0), 1)
        let directed = layoutDirection == .rightToLeft ? 1 - clampedX : clampedX
        if allowsClear, directed <= 0.04 { return 0 }
        let raw = directed * Double(maximum)
        let stepped = (raw / step).rounded(.up) * step
        return clamped(stepped)
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

public struct StarRating: View {
    // --- [STATE]

    private let title: LocalizedStringResource
    @Binding private var rating: Double
    private let scale: StarRatingScale
    private let symbolSize: CGFloat

    @Environment(\.theme) private var theme
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.layoutDirection) private var layoutDirection
    @Environment(\.motionPolicy) private var motionPolicy
    @State private var stripWidth: CGFloat = 120
    @State private var hoveredRating: Double?
    @State private var dragOriginRating: Double?

    public init(
        _ title: LocalizedStringResource,
        rating: Binding<Double>,
        scale: StarRatingScale = StarRatingScale(),
        symbolSize: CGFloat = 18,
    ) {
        self.title = title
        _rating = rating
        self.scale = scale
        self.symbolSize = symbolSize.isFinite ? max(12, symbolSize) : 18
    }

    private var displayedRating: Double {
        hoveredRating ?? scale.clamped(rating)
    }

    // --- [BODY]

    public var body: some View {
        let current = scale.clamped(rating)
        let stars = Array(1...scale.maximum)

        HStack(spacing: theme.spacing.xs) {
            HStack(spacing: 4) {
                ForEach(stars, id: \.self) { index in
                    starGlyph(for: index, displayed: displayedRating)
                }
            }
            .onGeometryChange(for: CGFloat.self) { proxy in
                proxy.size.width
            } action: { width in
                if width > 0 { stripWidth = width }
            }
            .onAdmittedHover { admitted in
                if !admitted { hoveredRating = nil }
            }
            .onPointerSample { sample in
                guard isEnabled, sample.isInside, dragOriginRating == nil, stripWidth > 0 else { return }
                hoveredRating = scale.value(atNormalizedX: Double(sample.location.x / stripWidth), layoutDirection: layoutDirection)
            }
            .pointerDrag(
                Drag.Configuration(minimumDistance: 0, axisLock: .horizontal, cancelsOnEscape: true),
                isEnabled: isEnabled,
            ) { transition in
                handleDrag(transition)
            }
            .cursorStyle(.link)
            .focusable(isEnabled)
            .onKeyPress(keys: [.leftArrow, .rightArrow, .delete], phases: [.down, .repeat]) { press in
                handleKeyPress(press)
            }
            .motionSensoryFeedback(.selection, trigger: current)

            if scale.allowsClear, current > 0, isEnabled {
                Button {
                    rating = 0
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(theme.typography.caption)
                        .foregroundStyle(theme.colors.muted)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(Text("Clear rating", bundle: .module))
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(Text(title))
        .accessibilityValue(
            Text("\(Text(current, format: .number)) of \(Text(scale.maximum, format: .number))", bundle: .module)
        )
        .accessibilityAdjustableAction { direction in
            guard isEnabled else { return }
            switch direction {
                case .increment: rating = scale.clamped(current + scale.step)
                case .decrement: rating = scale.clamped(current - scale.step)
                @unknown default: break
            }
        }
    }

    // --- [RENDERING]

    private func starGlyph(for index: Int, displayed: Double) -> some View {
        let threshold = Double(index)
        let glyph: (symbol: String, isLit: Bool) =
            switch (displayed >= threshold, scale.allowsHalfSteps && displayed >= threshold - 0.5) {
                case (true, _): ("star.fill", true)
                case (false, true): ("star.leadinghalf.filled", true)
                case (false, false): ("star", false)
            }

        return Image(systemName: glyph.symbol)
            .font(.system(size: symbolSize, weight: .medium))
            .foregroundStyle(glyph.isLit ? theme.colors.warning : theme.colors.muted)
            .accessibilityHidden(true)
            .motionAnimation(theme.motion.animation(for: .micro, policy: motionPolicy), value: glyph.symbol)
    }

    // --- [EVENTS]

    private func handleDrag(_ transition: Drag.Transition) {
        guard stripWidth > 0 else { return }
        switch (transition.phase, transition.sample) {
            case (.active, let sample?):
                if dragOriginRating == nil {
                    dragOriginRating = scale.clamped(rating)
                }
                let candidate = scale.value(atNormalizedX: Double(sample.location.x / stripWidth), layoutDirection: layoutDirection)
                hoveredRating = nil
                rating = candidate
            case (.ended, let sample?):
                let candidate = scale.value(atNormalizedX: Double(sample.location.x / stripWidth), layoutDirection: layoutDirection)
                let wasTapOnCurrent = sample.translation.width.magnitude < 2 && dragOriginRating == candidate && scale.allowsClear
                rating = wasTapOnCurrent ? 0 : candidate
                dragOriginRating = nil
                hoveredRating = nil
            case (.ended, nil):
                dragOriginRating = nil
                hoveredRating = nil
            case (.cancelled, _):
                if let origin = dragOriginRating.take() {
                    rating = origin
                }
                hoveredRating = nil
            case (.idle, _), (.pending, _), (.active, nil):
                break
        }
    }

    private func handleKeyPress(_ press: KeyPress) -> KeyPress.Result {
        guard isEnabled else { return .ignored }
        let current = scale.clamped(rating)
        let sign = ValueScrubbingMath.directionalSign(axis: .horizontal, layoutDirection: layoutDirection)
        switch press.key {
            case .rightArrow:
                rating = scale.clamped(current + scale.step * sign)
                return .handled
            case .leftArrow:
                rating = scale.clamped(current - scale.step * sign)
                return .handled
            case .delete where scale.allowsClear:
                rating = 0
                return .handled
            default:
                return .ignored
        }
    }
}
