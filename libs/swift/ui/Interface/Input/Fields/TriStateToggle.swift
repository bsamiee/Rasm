public import AppKit
internal import Color
public import Foundation
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

public enum ControlTogglePresentation: Hashable, CaseIterable, Sendable {
    case `switch`
    case checkbox
    case pill
    case card
}

public struct ControlToggleStyle: ToggleStyle {
    private let presentation: ControlTogglePresentation

    public init(_ presentation: ControlTogglePresentation = .checkbox) { self.presentation = presentation }

    public func makeBody(configuration: Configuration) -> some View {
        switch presentation {
        case .checkbox: Toggle(configuration).toggleStyle(.checkbox)
        case .switch: Toggle(configuration).toggleStyle(.switch)
        case .pill: PillToggleBody(configuration: configuration)
        case .card: CardToggleBody(configuration: configuration)
        }
    }
}

private struct PillToggleBody: View {
    let configuration: ToggleStyleConfiguration

    @Environment(\.theme) private var theme

    var body: some View {
        let selection = configuration.selection
        ToggleButton(configuration: configuration, tier: .pill) {
            HStack(spacing: theme.spacing.xs) {
                selection == .mixed ? Image(systemName: "minus").accessibilityHidden(true) : nil
                configuration.label
            }.font(theme.typography.callout).foregroundStyle(selection == .unselected ? theme.colors.primary : theme.colors.accent).padding(.horizontal, theme.spacing.md).padding(
                .vertical, theme.spacing.xs
            ).surface(selection == .unselected ? .control() : .wash(.selected), in: theme.surfaceShape(.pill))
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
            .accessibilityValue(Text("Mixed", bundle: .module), isEnabled: selection == .mixed)
    }
}

private struct CardToggleBody: View {
    let configuration: ToggleStyleConfiguration

    @Environment(\.theme) private var theme
    @Environment(\.isEnabled) private var isEnabled

    var body: some View {
        let selection = configuration.selection
        let shape = theme.surfaceShape(.card)
        Toggle(configuration).toggleStyle(.checkbox).frame(maxWidth: .infinity, alignment: .leading).padding(theme.spacing.sm).contentShape(shape).onTapGesture {
            configuration.isOn = selection != .selected
        }.background { Color.clear.surface(selection == .unselected ? .control() : .wash(.selected), in: shape).opacity(isEnabled ? 1 : theme.controls.disabledOpacity) }.motionAnimation(
            .micro, value: selection)
    }
}

private struct ControlToggleButtonStyle: ButtonStyle {
    let selection: SelectionState
    let outline: ConcentricRectangle

    func makeBody(configuration: Configuration) -> some View { configuration.label.interactiveControl(selection: selection, isPressed: configuration.isPressed, in: outline) }
}

public struct TriStateToggle<Label: View>: View {
    private let presentation: ControlTogglePresentation
    private let sources: [Binding<Bool>]
    private let label: Label

    public init(state: Binding<SelectionState>, presentation: ControlTogglePresentation = .checkbox, @ContentBuilder label: () -> Label) {
        self.presentation = presentation
        sources = [state.isAnySelected, state.isAllSelected]
        self.label = label()
    }

    public init(controlState: Binding<NSControl.StateValue>, presentation: ControlTogglePresentation = .checkbox, @ContentBuilder label: () -> Label) {
        let bridged = Binding<SelectionState>(
            get: { SelectionState(controlState: controlState.wrappedValue) }, set: { updated, transaction in controlState.transaction(transaction).wrappedValue = updated.controlState })
        self.init(state: bridged, presentation: presentation, label: label)
    }

    public init<Sources: RandomAccessCollection>(sources: Sources, presentation: ControlTogglePresentation = .checkbox, @ContentBuilder label: () -> Label) where Sources.Element == Binding<Bool> {
        self.presentation = presentation
        self.sources = Array(sources)
        self.label = label()
    }

    public var body: some View { Toggle(sources: sources, isOn: \.self) { label }.toggleStyle(.control(presentation)) }
}

extension TriStateToggle where Label == Text {
    public init(_ title: LocalizedStringResource, state: Binding<SelectionState>, presentation: ControlTogglePresentation = .checkbox) {
        self.init(state: state, presentation: presentation) { Text(title) }
    }

    public init(_ title: LocalizedStringResource, controlState: Binding<NSControl.StateValue>, presentation: ControlTogglePresentation = .checkbox) {
        self.init(controlState: controlState, presentation: presentation) { Text(title) }
    }

    public init<Sources: RandomAccessCollection>(_ title: LocalizedStringResource, sources: Sources, presentation: ControlTogglePresentation = .checkbox) where Sources.Element == Binding<Bool> {
        self.init(sources: sources, presentation: presentation) { Text(title) }
    }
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

    fileprivate var isAnySelected: Bool {
        get { self != .unselected }
        set { self = newValue ? .selected : .unselected }
    }

    fileprivate var isAllSelected: Bool {
        get { self == .selected }
        set { self = newValue ? .selected : .unselected }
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
