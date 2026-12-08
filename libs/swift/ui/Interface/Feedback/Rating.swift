import Foundation
public import SwiftUI

// --- [MODELS] ----------------------------------------------------------------------------

private struct RatingScale: Equatable {
    let maximum: Int
    let step: Double
    let allowsClear: Bool

    var minimumSelection: Double { allowsClear ? 0 : step }
    var singleSelection: Double? { minimumSelection == Double(maximum) ? minimumSelection : nil }

    func bounded(_ value: Double) -> Double {
        value.isFinite ? min(Double(maximum), max(0, value)) : 0
    }

    func snapped(_ value: Double) -> Double {
        (bounded(value) / step).rounded() * step
    }

    func rating(_ value: Double) -> Double? {
        let value = snapped(value)
        return value > 0 ? value : nil
    }

    func selection(at position: Double) -> Double {
        min(Double(maximum), max(step, (bounded(position) / step).rounded(.up) * step))
    }
}

public struct StarRating: View {
    // --- [VALUE]

    public enum Value: Sendable {
        case editable(Binding<Double>)
        case readOnly(Double)
    }

    public enum Increment: Sendable {
        case halfStar, wholeStar

        var size: Double {
            switch self {
                case .halfStar: 0.5
                case .wholeStar: 1
            }
        }
    }

    // --- [PRESENTATION]

    private struct PointerGeometry: Equatable {
        let cellWidth: CGFloat
        let layoutDirection: LayoutDirection
        let scale: RatingScale

        func selection(at x: CGFloat) -> Double {
            let position = layoutDirection == .rightToLeft ? cellWidth * CGFloat(scale.maximum) - x : x
            return scale.selection(at: Double(position / cellWidth))
        }
    }

    private struct Preview: Equatable {
        let geometry: PointerGeometry
        let selection: Double
    }

    private let title: Text
    private let value: Value
    private let scale: RatingScale
    private let showsValue: Bool
    @Environment(\.interfaceTheme) private var theme
    @Environment(\.appearsActive) private var appearsActive
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.layoutDirection) private var layoutDirection
    @Environment(\.suppressesPointerHover) private var suppressesPointerHover
    @FocusState private var isFocused: Bool
    @State private var preview: Preview?
    @ScaledMetric(relativeTo: .body) private var cellWidth: CGFloat = 24

    public init(
        _ title: Text,
        value: Value,
        maximum: UInt8 = 5,
        increment: Increment = .halfStar,
        allowsClear: Bool = true,
        showsValue: Bool = false,
    ) {
        self.title = title
        self.value = value
        self.scale = RatingScale(maximum: max(1, Int(maximum)), step: increment.size, allowsClear: allowsClear)
        self.showsValue = showsValue
    }

    public var body: some View {
        switch value {
            case .readOnly(let value):
                let current = scale.bounded(value)
                HStack(spacing: 4) {
                    stars(for: scale.snapped(current))
                    if showsValue { readout(current) }
                }
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(title)
                .accessibilityValue(valueLabel(current))
            case .editable(let binding):
                let current = scale.rating(binding.wrappedValue)
                HStack(spacing: 4) {
                    editableStars(current, binding: binding)
                    if showsValue { readout(current ?? 0) }
                }
                .opacity(isEnabled ? 1 : 0.5)
        }
    }

    private func editableStars(_ current: Double?, binding: Binding<Double>) -> some View {
        let geometry = PointerGeometry(cellWidth: cellWidth, layoutDirection: layoutDirection, scale: scale)
        let eligible = isEnabled && appearsActive && !suppressesPointerHover ? geometry : nil
        let displayed = (preview?.geometry == eligible ? preview?.selection : nil) ?? current ?? 0
        return stars(for: displayed)
            .contentShape(.rect)
            .focusable(isEnabled, interactions: .edit)
            .focused($isFocused)
            .onContinuousHover { phase in
                let next: Preview? =
                    if case .active(let location) = phase, let eligible {
                        Preview(geometry: eligible, selection: eligible.selection(at: location.x))
                    } else {
                        nil
                    }
                if preview != next { preview = next }
            }
            .onChange(of: eligible) { _, eligible in
                if preview?.geometry != eligible { preview = nil }
            }
            .gesture(
                SpatialTapGesture()
                    .onEnded { tap in
                        guard isEnabled else { return }
                        let proposal = geometry.selection(at: tap.location.x)
                        isFocused = true
                        set(proposal == scale.snapped(binding.wrappedValue) && scale.allowsClear ? 0 : proposal, on: binding)
                    }
            )
            .onKeyPress(keys: [.leftArrow, .rightArrow, .upArrow, .downArrow, .home, .end, .delete, .deleteForward, .space]) { press in
                guard isEnabled, press.modifiers.isDisjoint(with: [.shift, .control, .option, .command]),
                    let proposal = adjustment(for: press.key, current: scale.snapped(binding.wrappedValue))
                else { return .ignored }
                set(proposal, on: binding)
                return .handled
            }
            .onDisappear { preview = nil }
            .accessibilityRepresentation {
                if let selection = scale.singleSelection {
                    Button {
                        set(selection, on: binding)
                    } label: {
                        title
                    }
                    .accessibilityValue(valueLabel(current ?? 0))
                    .disabled(!isEnabled)
                } else {
                    let selection = Binding(
                        get: { scale.snapped(binding.wrappedValue) },
                        set: { value, transaction in set(value, on: binding.transaction(transaction)) },
                    )
                    .transaction(binding.transaction)
                    let minimum = current == nil ? 0 : scale.minimumSelection
                    Slider(value: selection, in: minimum...Double(scale.maximum), step: scale.step) {
                        title
                    }
                    .accessibilityValue(valueLabel(current ?? 0))
                    .accessibilityActions {
                        if isEnabled, scale.allowsClear {
                            Button {
                                set(0, on: binding)
                            } label: {
                                Text("Clear rating", bundle: .module)
                            }
                        }
                    }
                    .disabled(!isEnabled)
                }
            }
    }

    private func stars(for value: Double) -> some View {
        HStack(spacing: 0) {
            ForEach(0..<scale.maximum, id: \.self) { index in
                let fraction = value - Double(index)
                let symbol = if fraction >= 1 { "star.fill" } else if fraction >= 0.5 { "star.leadinghalf.filled" } else { "star" }
                Image(systemName: symbol)
                    .foregroundStyle(fraction > 0 ? theme.colors[.warning] : theme.colors.secondary)
                    .frame(width: cellWidth, height: cellWidth)
                    .accessibilityHidden(true)
            }
        }
    }

    private func readout(_ value: Double) -> some View {
        valueLabel(value)
            .font(.caption)
            .foregroundStyle(.secondary)
            .accessibilityHidden(true)
    }

    private func valueLabel(_ value: Double) -> Text {
        Text("\(Text(value, format: .number)) of \(Text(scale.maximum, format: .number))", bundle: .module)
    }

    private func adjustment(for key: KeyEquivalent, current: Double) -> Double? {
        let direction = layoutDirection == .rightToLeft ? -scale.step : scale.step
        return switch key {
            case .leftArrow: current - direction
            case .rightArrow: current + direction
            case .upArrow: current + scale.step
            case .downArrow: current - scale.step
            case .home: scale.minimumSelection
            case .end: Double(scale.maximum)
            case .delete, .deleteForward: scale.allowsClear ? 0 : nil
            case .space: scale.singleSelection
            default: nil
        }
    }

    private func set(_ value: Double, on binding: Binding<Double>) {
        preview = nil
        let proposed = scale.snapped(value)
        if proposed >= scale.minimumSelection, proposed != binding.wrappedValue { binding.wrappedValue = proposed }
    }
}
