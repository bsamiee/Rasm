public import AppKit
internal import Color
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

public enum ControlTogglePresentation: Hashable, CaseIterable, Sendable {
    case `switch`
    case checkbox
    case pill
    case card
    case icon
}

public struct ControlToggleStyle: ToggleStyle {
    private let presentation: ControlTogglePresentation

    public init(_ presentation: ControlTogglePresentation = .checkbox) { self.presentation = presentation }

    public func makeBody(configuration: Configuration) -> some View {
        switch presentation {
        case .checkbox: Toggle(configuration).toggleStyle(.checkbox)
        case .switch: Toggle(configuration).toggleStyle(.switch)
        case .pill, .card, .icon: DrawnToggle(configuration: configuration, presentation: presentation)
        }
    }
}

struct ToggleButton<Label: View>: View {
    let configuration: ToggleStyleConfiguration
    let tier: CornerRadii.Tier
    @ContentBuilder let label: Label

    @Environment(\.theme) private var theme
    @Environment(\.isEnabled) private var isEnabled

    @FocusState private var isFocused: Bool

    var body: some View {
        let selection = configuration.selection
        Button {
            configuration.isOn = selection != .selected
        } label: {
            label
        }.buttonStyle(ControlToggleButtonStyle(selection: selection, outline: theme.surfaceShape(tier))).focused($isFocused).focusEffectDisabled().focusVisibleRing(isFocused: isFocused, tier: tier)
            .opacity(isEnabled ? 1 : theme.controls.disabledOpacity).motionAnimation(.micro, value: selection).accessibilityAddTraits(selection == .selected ? [.isToggle, .isSelected] : .isToggle)
            .accessibilityValue(Text(.mixed), isEnabled: selection == .mixed)
    }
}

private struct DrawnToggle: View {
    let configuration: ToggleStyleConfiguration
    let presentation: ControlTogglePresentation

    @Environment(\.theme) private var theme

    var body: some View {
        let selection = configuration.selection
        let isOn = selection != .unselected
        let metrics = theme.symbolToggle
        let surface = isOn ? metrics.selectedSurface : metrics.idleSurface
        let tier: CornerRadii.Tier = presentation == .pill ? .pill : presentation == .card ? .card : .control
        ToggleButton(configuration: configuration, tier: tier) {
            switch presentation {
            case .card:
                HStack(spacing: theme.spacing.sm) {
                    Image(systemName: selection == .mixed ? metrics.mixedSymbol : isOn ? metrics.selectedSymbol : metrics.emptySymbol).foregroundStyle(
                        isOn ? theme.colors.accent : theme.colors.secondary
                    ).accessibilityHidden(true)
                    configuration.label
                }.frame(maxWidth: .infinity, alignment: .leading).padding(theme.spacing.sm).surface(surface, in: theme.surfaceShape(tier))
            case .icon:
                configuration.label.labelStyle(.iconOnly).foregroundStyle(isOn ? theme.colors.accent : theme.colors.secondary).background(
                    isOn ? theme.colors[.selected].swiftUIColor : .clear, in: theme.surfaceShape(tier))
            case .switch, .checkbox, .pill:
                HStack(spacing: theme.spacing.xs) {
                    selection == .mixed ? Image(systemName: "minus").accessibilityHidden(true) : nil
                    configuration.label
                }.font(theme.typography.callout).foregroundStyle(isOn ? theme.colors.accent : theme.colors.primary).padding(.horizontal, theme.spacing.md).padding(.vertical, theme.spacing.xs).surface(
                    surface, in: theme.surfaceShape(tier))
            }
        }
    }
}

private struct ControlToggleButtonStyle: ButtonStyle {
    let selection: SelectionState
    let outline: ConcentricRectangle

    func makeBody(configuration: Configuration) -> some View { configuration.label.interactiveControl(selection: selection, isPressed: configuration.isPressed, in: outline) }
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

    fileprivate var isAnySelected: Bool { self != .unselected }
    fileprivate var isAllSelected: Bool { self == .selected }
}

extension NSControl.StateValue {
    public var selection: SelectionState {
        get { SelectionState(controlState: self) }
        set { self = newValue.controlState }
    }
}

extension Binding<SelectionState> {
    @MainActor public var sources: [Binding<Bool>] {
        let projections: [any KeyPath<SelectionState, Bool> & Sendable] = [\.isAnySelected, \.isAllSelected]
        return projections.map { isOn in
            Binding<Bool>(get: { wrappedValue[keyPath: isOn] }, set: { isSelected, transaction in self.transaction(transaction).commit(isSelected ? .selected : .unselected) })
        }
    }
}

extension ToggleStyleConfiguration {
    var selection: SelectionState {
        switch (isMixed, isOn) {
        case (true, _): .mixed
        case (false, true): .selected
        case (false, false): .unselected
        }
    }
}

extension ToggleStyle where Self == ControlToggleStyle { public static func control(_ presentation: ControlTogglePresentation = .checkbox) -> ControlToggleStyle { ControlToggleStyle(presentation) } }
