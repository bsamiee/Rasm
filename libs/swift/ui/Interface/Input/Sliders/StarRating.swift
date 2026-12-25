internal import Color
public import CoreFoundation
public import Foundation
internal import MemberwiseInit
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct RatingMetrics: Hashable, Sendable {
    public var feedback: AdjustmentFeedback = .stops
    public var symbolSize: CGFloat? = nil
    public var spacing: CGFloat? = nil
    public var emptySymbol: String = "star"
    public var filledSymbol: String = "star.fill"
    public var tint: AdaptiveColor? = nil
}

public struct StarRating: View {
    @Edited private var values: SIMD2<Double>
    private let part: AdjustableAxis
    private let isReadOnly: Bool
    private let showsLabel: Bool

    @Environment(\.theme) private var theme
    @Environment(\.locale) private var locale
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.layoutDirection) private var layoutDirection
    @State private var hovered: Double?

    public init(
        _ title: LocalizedStringResource, rating: Binding<Double>, maximum: Int = 5, allowsHalfSteps: Bool = false, allowsClear: Bool = true, isReadOnly: Bool = false,
        valueLabel: ((Double) -> Text)? = nil, onEditingChanged: @escaping (Bool) -> Void = { _ in }
    ) {
        let step = allowsHalfSteps ? 0.5 : 1
        let scale = NumericScale(in: (allowsClear ? 0 : step)...Double(max(maximum, 1)), step: step)
        _values = Edited(rating.paired, onEditingChanged: onEditingChanged)
        part = AdjustableAxis(Text(title), on: scale) { value, locale in
            valueLabel?(value) ?? Text("\(Text(value, format: .number.locale(locale))) of \(Text(scale.range.upperBound, format: .number.locale(locale)))", bundle: .module)
        }
        (self.isReadOnly, showsLabel) = (isReadOnly, valueLabel != nil)
    }

    public var body: some View {
        let (scale, rating) = (part.scale, part.scale.clamp(values.x))
        let isInteractive = isEnabled && !isReadOnly
        let canClear = isInteractive && scale.range.lowerBound == 0 && rating > 0
        let clearLabel = LocalizedStringResource.clearRating
        HStack(spacing: theme.spacing.xs) {
            Group {
                switch isReadOnly {
                case true: stars(rating).accessibilityElement(children: .ignore).accessibilityLabel(part.title).accessibilityValue(part.describe(rating, locale))
                case false: adjustable(stars(hovered ?? rating)).onDeleteCommand(perform: canClear ? { clear() } : nil).accessibilityActions { canClear ? Button(clearLabel, action: clear) : nil }
                }
            }
            showsLabel ? part.describe(rating, locale).font(theme.typography.caption).foregroundStyle(.theme(.secondary)).accessibilityHidden(true) : nil
            FieldClearButton(clearLabel, isVisible: canClear, action: clear).accessibilityHidden(true)
        }
    }

    private func clear() { $values.set(.zero) }

    // --- [STARS]

    private var size: CGFloat { theme.rating.symbolSize ?? theme.spacing.lg }
    private var gap: CGFloat { theme.rating.spacing ?? theme.spacing.xxs }

    private func stars(_ rating: Double) -> some View {
        HStack(spacing: gap) {
            ForEach(0..<Int(part.scale.range.upperBound), id: \.self) { index in
                let fill = min(max(rating - Double(index), 0), 1)
                Image(systemName: theme.rating.emptySymbol).resizable().scaledToFit().foregroundStyle(.theme(isEnabled ? .muted : .disabled)).overlay {
                    Image(systemName: theme.rating.filledSymbol).resizable().scaledToFit().foregroundStyle(isEnabled ? theme.rating.tint ?? theme.colors.warning : theme.colors.disabled).mask(
                        alignment: .leading
                    ) { Rectangle().frame(width: size * fill) }
                }.frame(width: size, height: size).motionAnimation(.micro, value: fill).accessibilityHidden(true)
            }
        }
    }

    private func adjustable(_ stars: some View) -> some View {
        let (scale, stride) = (part.scale, size + gap)
        let whole = CGSize(width: scale.range.upperBound * stride - gap, height: size)
        let area = CGRect(x: (scale.range.lowerBound - scale.increment / 2) * stride, y: 0, width: (scale.range.upperBound - scale.range.lowerBound) * stride, height: size)
        let track = AdjustmentTrack(in: area, of: whole, along: .horizontal, isReversed: false, layoutDirection: layoutDirection)
        return stars.contentShape(.rect).onPointerSample { sample in
            hovered = isEnabled && sample.isInside && !$values.isActive ? scale.nearestStop(to: scale.value(at: track.fraction(at: sample.location.x))) : nil
        }.modifier(
            Adjusting(
                session: $values, parts: [part], pointer: .position(in: area), feedback: theme.rating.feedback, valueOfSecondClick: scale.range.lowerBound == 0 ? 0 : nil,
                onHold: { _ in hovered = nil })
        ).pointerStyle(isEnabled ? .link : nil).modifier(AdjustingElement(session: $values, parts: [part], pointer: .position(in: area))).onKeyPress(characters: .decimalDigits) { press in
            switch press.characters.first?.wholeNumberValue.map({ digit in Double(digit) }) {
            case let digit? where scale.range ~= digit:
                $values.set(SIMD2(digit, 0))
                return .handled
            case .some, nil: return .ignored
            }
        }
    }
}
