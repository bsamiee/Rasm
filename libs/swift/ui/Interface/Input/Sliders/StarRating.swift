internal import AppKit
public import Color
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
    public var showsClearButton: Bool = true
    public var labelFont: Typography.Role = .caption
    public var labelColor: SolvedColorScheme.Role = .secondary
    public var emptyColor: SolvedColorScheme.Role = .muted
    public var emptyOpacity: Double = 1
    public var tint: AdaptiveColor? = nil
}

public struct StarRating: View {
    @Edited private var values: SIMD2<Double>

    private let part: AdjustableAxis
    private let maximum: Int
    private let isReadOnly: Bool
    private let showsLabel: Bool

    @Environment(\.theme) private var theme
    @Environment(\.locale) private var locale
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.layoutDirection) private var layoutDirection

    @State private var hovered: Double?

    public init(
        _ title: LocalizedStringResource, rating: some EditSource<Double>, maximum: Int = 5, stepsPerStar: Int = 1, allowsClear: Bool = true, isReadOnly: Bool = false,
        valueLabel: ((Double) -> Text)? = nil
    ) {
        let step = 1 / Double(max(1, stepsPerStar))
        self.maximum = max(maximum, 1)
        let scale = NumericScale(in: (allowsClear ? 0 : step)...Double(self.maximum), step: step)
        _values = Edited(rating).part(\.paired)
        part = AdjustableAxis(Text(title), on: scale) { value, locale in
            valueLabel?(value) ?? Text("\(Text(value, format: .number.locale(locale))) of \(Text(scale.range.upperBound, format: .number.locale(locale)))", bundle: .module)
        }
        (self.isReadOnly, showsLabel) = (isReadOnly, valueLabel != nil)
    }

    private var isEditable: Bool { isEnabled && !isReadOnly && !$values.isActive }
    private var size: CGFloat { theme.rating.symbolSize ?? theme.spacing.lg }
    private var gap: CGFloat { theme.rating.spacing ?? theme.spacing.xxs }

    public var body: some View {
        let rating = part.scale.clamp(values.x)
        let clear: (() -> Void)? = isEditable && part.scale.range.lowerBound == 0 && rating > 0 ? { rate(0) } : nil
        HStack(spacing: theme.spacing.xs) {
            let row = stars(isEditable ? hovered ?? rating : rating)
            if isReadOnly {
                row.accessibilityElement(children: .ignore).accessibilityLabel(part.title).accessibilityValue(part.describe(rating, locale))
            } else {
                adjustable(row).onDeleteCommand(perform: clear).accessibilityActions { clear.map { Button(LocalizedStringResource.clearRating, action: $0) } }
            }
            showsLabel ? part.describe(rating, locale).textRole(theme.rating.labelFont).foregroundStyle(.theme(theme.rating.labelColor)).accessibilityHidden(true) : nil
            isReadOnly || !theme.rating.showsClearButton ? nil : FieldClearButton(LocalizedStringResource.clearRating, isVisible: clear != nil) { rate(0) }.accessibilityHidden(true)
        }.onChange(of: isEditable ? values.x.bitPattern : nil) { hovered = nil }.onChange(of: part.scale) { hovered = nil }.onDisappear { hovered = nil }
    }

    private func rate(_ rating: Double) {
        hovered = nil
        (isEditable ? $values : nil)?.set(SIMD2(rating, 0))
    }

    private func stars(_ rating: Double) -> some View {
        HStack(spacing: gap) {
            ForEach(0..<maximum, id: \.self) { index in
                let fill = min(max(rating - Double(index), 0), 1)
                Image(systemName: theme.rating.emptySymbol).resizable().scaledToFit().foregroundStyle(.theme(isEnabled ? theme.rating.emptyColor : .disabled)).opacity(theme.rating.emptyOpacity)
                    .overlay {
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
            let isPreview = isEditable && sample.isInside && sample.pressedButtons.isEmpty
            hovered = isPreview ? scale.nearestStop(to: scale.value(at: track.fraction(at: sample.location.x))) : nil
        }.modifier(
            Adjusting(
                session: $values, parts: [part], pointer: .position(in: area), feedback: theme.rating.feedback, valueOfSecondClick: scale.range.lowerBound == 0 ? 0 : nil,
                onHold: { _ in hovered = nil })
        ).pointerStyle(isEnabled ? .link : nil).modifier(AdjustingElement(session: $values, parts: [part], pointer: .position(in: area))).onKeyPress(characters: .decimalDigits, phases: .down) {
            press in
            let isTyped = isEditable && press.heldModifiers.isEmpty && !NSTextInputContext.isComposing
            let digit = press.characters.first?.wholeNumberValue.map { Double($0) }.flatMap { isTyped && scale.range ~= $0 ? $0 : nil }
            digit.map(rate)
            return digit == nil ? .ignored : .handled
        }
    }
}
