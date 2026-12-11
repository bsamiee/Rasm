public import AppKit
internal import Appearance
public import Foundation
public import Interaction
internal import Motion
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

public enum ControlTogglePresentation: Hashable, CaseIterable, Sendable {
    case `switch`
    case checkbox
    case radio
    case pill
    case card
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension SelectionState {
    public init(controlState: NSControl.StateValue) {
        self =
            switch controlState {
                case .on: .selected
                case .mixed: .mixed
                default: .unselected
            }
    }

    public var controlState: NSControl.StateValue {
        switch self {
            case .selected: .on
            case .mixed: .mixed
            case .unselected: .off
        }
    }
}

extension ToggleStyle where Self == ControlToggleStyle {
    public static func control(_ presentation: ControlTogglePresentation = .checkbox) -> ControlToggleStyle {
        ControlToggleStyle(presentation)
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

public struct ControlToggleStyle: ToggleStyle {
    private let presentation: ControlTogglePresentation

    public init(_ presentation: ControlTogglePresentation = .checkbox) {
        self.presentation = presentation
    }

    public func makeBody(configuration: Configuration) -> some View {
        let selection: SelectionState =
            switch (configuration.isMixed, configuration.isOn) {
                case (true, _): .mixed
                case (false, true): .selected
                case (false, false): .unselected
            }
        ControlToggleBody(label: configuration.label, presentation: presentation, selectionState: selection) {
            configuration.isOn = selection != .selected
        }
    }
}

private struct ControlToggleBody<Label: View>: View {
    let label: Label
    let presentation: ControlTogglePresentation
    let selectionState: SelectionState
    let action: @MainActor () -> Void

    @Environment(\.theme) private var theme
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.motionPolicy) private var motionPolicy

    @Environment(\.controlSize) private var controlSize
    @Environment(\.accessibilityDifferentiateWithoutColor) private var differentiateWithoutColor
    @FocusState private var isFocused: Bool

    var body: some View {
        Button(action: action) {
            content
        }
        .buttonStyle(.plain)
        .focused($isFocused)
        .focusEffectDisabled()
        .focusVisibleRing(isFocused: isFocused, tier: controlTier)
        .interactiveControl(
            selection: presentation == .card || presentation == .pill ? selectionState : .unselected,
            in: theme.radii.concentricShape(tier: controlTier),
        )
        .opacity(isEnabled ? 1 : 0.45)
        .motionAnimation(theme.motion.animation(for: .micro, policy: motionPolicy), value: selectionState)
        .accessibilityValue(accessibilityValueText)
        .trackFocusModality()
    }

    private var indicatorSize: CGFloat {
        let scale: CGFloat =
            switch controlSize {
                case .mini: 0.75
                case .small: 0.875
                case .regular: 1
                case .large: 1.25
                case .extraLarge: 1.5
                @unknown default: 1
            }
        return theme.spacing.lg * scale
    }

    private var controlTier: SurfaceRadiusTier {
        switch presentation {
            case .pill: .pill
            case .card: .card
            case .switch, .checkbox, .radio: .control
        }
    }

    private var accessibilityValueText: Text {
        switch selectionState {
            case .selected: Text("On", bundle: .module)
            case .mixed: Text("Mixed", bundle: .module)
            case .unselected: Text("Off", bundle: .module)
        }
    }

    @ContentBuilder
    private var content: some View {
        switch presentation {
            case .checkbox, .radio:
                HStack(spacing: theme.spacing.xs) {
                    if presentation == .radio {
                        indicator(in: Circle())
                    } else {
                        indicator(in: RoundedRectangle(cornerRadius: indicatorSize / 4, style: .continuous))
                    }
                    label
                        .foregroundStyle(isEnabled ? theme.colors.primary : theme.colors.disabled)
                }

            case .switch:
                HStack(spacing: theme.spacing.sm) {
                    label
                        .foregroundStyle(isEnabled ? theme.colors.primary : theme.colors.disabled)
                    Spacer(minLength: theme.spacing.xs)
                    switchTrack
                }

            case .pill:
                let pillShape = theme.radii.concentricShape(tier: .pill)
                label
                    .font(theme.typography.callout)
                    .foregroundStyle(selectionState == .unselected ? theme.colors.primary : theme.colors.accent)
                    .padding(.horizontal, theme.spacing.md)
                    .padding(.vertical, theme.spacing.xs)
                    .surface(selectionState == .unselected ? .control() : .selection(strength: .selected), in: pillShape)

            case .card:
                let cardShape = theme.radii.concentricShape(tier: .card)
                HStack(spacing: theme.spacing.sm) {
                    indicator(in: RoundedRectangle(cornerRadius: indicatorSize / 4, style: .continuous))
                    label
                        .foregroundStyle(isEnabled ? theme.colors.primary : theme.colors.disabled)
                    Spacer(minLength: 0)
                }
                .padding(theme.spacing.sm)
                .surface(selectionState == .unselected ? .control() : .selection(strength: .selected), in: cardShape)
        }
    }

    private func indicator(in shape: some InsettableShape) -> some View {
        let isFilled = selectionState != .unselected
        let glyphInk = theme.colors.foreground(theme.colors.primary, on: theme.colors.accent)
        return ZStack {
            shape
                .fill(isFilled ? theme.colors.accent : theme.colors.surface)
                .frame(width: indicatorSize, height: indicatorSize)
                .hairlineBorder(isFilled ? theme.colors.accent : theme.colors.border, in: shape)

            switch (presentation, selectionState) {
                case (.radio, .selected):
                    Circle()
                        .fill(glyphInk)
                        .frame(width: indicatorSize * 0.375, height: indicatorSize * 0.375)
                case (.radio, .mixed):
                    Capsule()
                        .fill(glyphInk)
                        .frame(width: indicatorSize / 2, height: indicatorSize / 8)
                case (_, .selected), (_, .mixed):
                    Image(systemName: selectionState == .selected ? "checkmark" : "minus")
                        .font(.system(size: indicatorSize * 0.625, weight: .bold))
                        .foregroundStyle(glyphInk)
                case (_, .unselected):
                    EmptyView()
            }
        }
        .accessibilityHidden(true)
    }

    private var switchTrack: some View {
        let alignment: Alignment =
            switch selectionState {
                case .unselected: .leading
                case .mixed: .center
                case .selected: .trailing
            }
        return ZStack(alignment: alignment) {
            Capsule()
                .fill(selectionState == .unselected ? theme.colors.border : theme.colors.accent)
                .frame(width: indicatorSize * 2, height: indicatorSize * 1.125)

            ZStack {
                Circle().fill(theme.colors.canvas)
                if differentiateWithoutColor {
                    let symbol: String =
                        switch selectionState {
                            case .selected: "I"
                            case .mixed: "–"
                            case .unselected: "O"
                        }
                    Text(verbatim: symbol)
                        .font(.system(size: indicatorSize * 0.5, weight: .semibold))
                        .foregroundStyle(theme.colors.primary)
                        .accessibilityHidden(true)
                }
            }
            .frame(width: indicatorSize * 0.875, height: indicatorSize * 0.875)
            .padding(indicatorSize / 8)
        }
    }
}

public struct TriStateToggle<Label: View>: View {
    private let presentation: ControlTogglePresentation
    private enum Storage {
        case state(Binding<SelectionState>)
        case sources([Binding<Bool>])
    }

    private let storage: Storage
    private let label: Label

    public init(
        state: Binding<SelectionState>,
        presentation: ControlTogglePresentation = .checkbox,
        @ContentBuilder label: () -> Label,
    ) {
        self.presentation = presentation
        self.label = label()
        storage = .state(state)
    }

    public init(
        controlState: Binding<NSControl.StateValue>,
        presentation: ControlTogglePresentation = .checkbox,
        @ContentBuilder label: () -> Label,
    ) {
        let bridged = Binding<SelectionState>(
            get: { SelectionState(controlState: controlState.wrappedValue) },
            set: { updated, transaction in controlState.transaction(transaction).wrappedValue = updated.controlState },
        )
        self.init(state: bridged, presentation: presentation, label: label)
    }

    public init<Sources: RandomAccessCollection>(
        sources: Sources,
        presentation: ControlTogglePresentation = .checkbox,
        @ContentBuilder label: () -> Label,
    ) where Sources.Element == Binding<Bool> {
        self.presentation = presentation
        self.storage = .sources(Array(sources))
        self.label = label()
    }

    public var body: some View {
        switch storage {
            case .state(let state):
                ControlToggleBody(label: label, presentation: presentation, selectionState: state.wrappedValue) {
                    state.wrappedValue = state.wrappedValue == .selected ? .unselected : .selected
                }
            case .sources(let sources):
                Toggle(sources: sources, isOn: \.self) { label }
                    .toggleStyle(.control(presentation))
        }
    }
}

extension TriStateToggle where Label == Text {
    public init(
        _ title: LocalizedStringResource,
        state: Binding<SelectionState>,
        presentation: ControlTogglePresentation = .checkbox,
    ) {
        self.init(state: state, presentation: presentation) { Text(title) }
    }

    public init(
        _ title: LocalizedStringResource,
        controlState: Binding<NSControl.StateValue>,
        presentation: ControlTogglePresentation = .checkbox,
    ) {
        self.init(controlState: controlState, presentation: presentation) { Text(title) }
    }

    public init<Sources: RandomAccessCollection>(
        _ title: LocalizedStringResource,
        sources: Sources,
        presentation: ControlTogglePresentation = .checkbox,
    ) where Sources.Element == Binding<Bool> {
        self.init(sources: sources, presentation: presentation) { Text(title) }
    }
}
