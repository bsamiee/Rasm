public import AppKit
private import CasePathsCore
internal import Color
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

public enum ControlToggleStyle: ToggleStyle, Hashable, CaseIterable, Sendable {
    case `switch`, checkbox, capsule, card, icon

    public func makeBody(configuration: Configuration) -> some View {
        switch self {
        case .checkbox: Toggle(configuration).toggleStyle(.checkbox)
        case .switch: Toggle(configuration).toggleStyle(.switch)
        case .card:
            ToggleButton(configuration: configuration, tier: .card) { theme, state, shape in
                let metrics = theme.symbolToggle
                HStack(spacing: metrics.spacing ?? theme.spacing.sm) {
                    let symbol = metrics.symbol?[state] ?? (state.contains(.mixed) ? metrics.mixedSymbol : state.contains(.selected) ? theme.symbols.checked : theme.symbols.unchecked)
                    symbol.resolved.image.foregroundStyle(.theme(metrics.ink[state])).accessibilityHidden(true)
                    configuration.label
                }.frame(maxWidth: .infinity, alignment: .leading).padding(theme.spacing.sm).surface(metrics.surface[state], in: shape)
            }
        case .icon:
            ToggleButton(configuration: configuration, tier: .control) { theme, state, shape in
                let metrics = theme.symbolToggle
                configuration.label.labelStyle(.iconOnly).foregroundStyle(.theme(metrics.ink[state])).background { configuration.selection == .unselected ? nil : shape.fill(.theme(metrics.iconFill)) }
            }
        case .capsule:
            ToggleButton(configuration: configuration, tier: .capsule) { theme, state, shape in
                let metrics = theme.symbolToggle
                HStack(spacing: metrics.spacing ?? theme.spacing.xs) {
                    state.contains(.mixed) ? metrics.mixedIndicator.resolved.image.accessibilityHidden(true) : nil
                    configuration.label
                }.font(theme.typography.callout).foregroundStyle(.theme(configuration.selection == .unselected ? .primary : metrics.ink[state])).padding(.horizontal, theme.spacing.md).padding(
                    .vertical, theme.spacing.xs
                ).surface(metrics.surface[state], in: shape)
            }
        }
    }
}

struct ToggleButton<Label: View>: View {
    let configuration: ToggleStyleConfiguration
    let tier: CornerRadii.Tier
    @ContentBuilder let label: (Theme, ControlState, ConcentricRectangle) -> Label

    @Environment(\.theme) private var theme
    @Environment(\.isEnabled) private var isEnabled

    @FocusState private var isFocused: Bool

    var body: some View {
        let selection = configuration.selection
        let shape = theme.surfaceShape(tier)
        let state = ControlState(isEnabled: isEnabled, isFocused: isFocused, selection: selection)
        Button {
            configuration.isOn = selection != .selected
        } label: {
            label(theme, state, shape)
        }.buttonStyle(ControlToggleButtonStyle(selection: selection, outline: shape)).focused($isFocused).focusEffectDisabled().focusVisibleRing(isFocused: isFocused, in: shape).opacity(
            isEnabled ? 1 : theme.controls.disabledOpacity
        ).motionAnimation(.micro, value: selection).accessibilityRepresentation { Toggle(configuration).toggleStyle(.checkbox) }
    }
}

private struct ControlToggleButtonStyle: ButtonStyle {
    let selection: SelectionState
    let outline: ConcentricRectangle

    func makeBody(configuration: Configuration) -> some View { configuration.label.interactiveControl(selection: selection, isPressed: configuration.isPressed, in: outline) }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension SelectionState {
    fileprivate subscript(mixed value: Bool) -> Bool {
        get { self == .mixed ? value : self == .selected }
        set { self = newValue ? .selected : .unselected }
    }
}

extension NSControl.StateValue {
    public var selection: SelectionState {
        get {
            switch self {
            case .on: .selected
            case .mixed: .mixed
            default: .unselected
            }
        }
        set {
            self =
                switch newValue {
                case .selected: .on
                case .mixed: .mixed
                case .unselected: .off
                }
        }
    }
}

extension Binding<SelectionState> { @MainActor public var sources: [Binding<Bool>] { [self[mixed: true], self[mixed: false]] } }

extension ToggleStyleConfiguration {
    var selection: SelectionState {
        switch (isMixed, isOn) {
        case (true, _): .mixed
        case (false, true): .selected
        case (false, false): .unselected
        }
    }
}
