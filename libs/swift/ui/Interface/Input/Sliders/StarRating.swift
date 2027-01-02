internal import AppKit
public import Color
public import CoreFoundation
public import Foundation
internal import MemberwiseInit
public import OrderedCollections
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct RatingMetrics: Hashable, Sendable {
    public var feedback: AdjustmentFeedback = .stops
    public var symbolSize: CGFloat? = nil
    public var spacing: CGFloat? = nil
    public var symbol: StateValue<SystemSymbol> = StateValue(.init("star"), [.selected: .init("star.fill")])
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

    private struct Preview: Equatable {
        let value: UInt64?
        let scale: NumericScale
    }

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
        let clear: (@MainActor () -> Void)? = isEditable && part.scale.range.lowerBound == 0 && rating > 0 ? { @MainActor in rate(0) } : nil
        HStack(spacing: theme.spacing.xs) {
            let row = stars(isEditable ? hovered ?? rating : rating)
            if isReadOnly {
                row.accessibilityElement(children: .ignore).accessibilityLabel(part.title).accessibilityValue(part.describe(rating, locale))
            } else {
                adjustable(row).onDeleteCommand(perform: clear.map { action in { action() } }).accessibilityActions { clear.map { Button(LocalizedStringResource.clearRating, action: $0) } }
            }
            showsLabel ? part.describe(rating, locale).textRole(theme.rating.labelFont).foregroundStyle(.theme(theme.rating.labelColor)).accessibilityHidden(true) : nil
            theme.rating.showsClearButton ? clear.map { FieldClearButton(LocalizedStringResource.clearRating, isVisible: true, action: $0).accessibilityHidden(true) } : nil
        }.onChange(of: Preview(value: isEditable ? values.x.bitPattern : nil, scale: part.scale)) { hovered = nil }.onDisappear { hovered = nil }
    }

    private func rate(_ rating: Double) {
        hovered = nil
        $values.set(SIMD2(rating, 0))
    }

    private func stars(_ rating: Double) -> some View {
        let state = ControlState(isEnabled: isEnabled)
        let (emptyStyle, filledStyle): (SolvedColorScheme.Role, AdaptiveColor) = isEnabled ? (theme.rating.emptyColor, theme.rating.tint ?? theme.colors.warning) : (.disabled, theme.colors.disabled)
        return HStack(spacing: gap) {
            ForEach(0..<maximum, id: \.self) { index in
                let fill = (rating - Double(index))[within: 0...1]
                theme.rating.symbol[state].resolved.image.resizable().scaledToFit().foregroundStyle(.theme(emptyStyle)).opacity(theme.rating.emptyOpacity).overlay {
                    theme.rating.symbol[state.union(.selected)].resolved.image.resizable().scaledToFit().foregroundStyle(filledStyle).mask(alignment: .leading) {
                        Rectangle().frame(width: size * fill)
                    }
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
            switch press.characters.first?.wholeNumberValue.map(Double.init) {
            case let value? where isTyped && scale.range.contains(value):
                rate(value)
                return .handled
            default: return .ignored
            }
        }
    }
}
