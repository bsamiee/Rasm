public import AppKit
internal import Appearance
public import Foundation
public import Interaction
internal import Motion
internal import Pointer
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

    public var nextToggled: Self {
        switch self {
            case .unselected, .mixed: .selected
            case .selected: .unselected
        }
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

public struct ControlToggleStyle: ToggleStyle {
    private let presentation: ControlTogglePresentation

    public init(_ presentation: ControlTogglePresentation = .checkbox) {
        self.presentation = presentation
    }

    public func makeBody(configuration: Configuration) -> some View {
        ControlToggleBody(configuration: configuration, presentation: presentation)
    }
}

extension ToggleStyle where Self == ControlToggleStyle {
    public static func control(_ presentation: ControlTogglePresentation = .checkbox) -> ControlToggleStyle {
        ControlToggleStyle(presentation)
    }
}

private struct ControlToggleBody: View {
    let configuration: ToggleStyleConfiguration
    let presentation: ControlTogglePresentation

    @Environment(\.theme) private var theme
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.motionPolicy) private var motionPolicy

    private var selectionState: SelectionState {
        switch (configuration.isMixed, configuration.isOn) {
            case (true, _): .mixed
            case (false, true): .selected
            case (false, false): .unselected
        }
    }

    var body: some View {
        Button {
            configuration.isOn.toggle()
        } label: {
            content
        }
        .buttonStyle(.plain)
        .interactiveControl(
            selection: selectionState,
            cursor: .link,
            in: controlShape,
        )
        .motionAnimation(theme.motion.animation(for: .micro, policy: motionPolicy), value: selectionState)
        .accessibilityAddTraits(.isButton)
        .accessibilityValue(accessibilityValueText)
    }

    private var controlShape: ConcentricRectangle {
        switch presentation {
            case .pill: theme.radii.concentricShape(tier: .pill)
            case .card: theme.radii.concentricShape(tier: .card)
            case .switch, .checkbox, .radio: theme.radii.concentricShape(tier: .control)
        }
    }

    private var accessibilityValueText: Text {
        switch selectionState {
            case .selected: Text("On", bundle: .module)
            case .mixed: Text("Mixed", bundle: .module)
            case .unselected: Text("Off", bundle: .module)
        }
    }

    @ViewBuilder
    private var content: some View {
        switch presentation {
            case .checkbox:
                HStack(spacing: theme.spacing.xs) {
                    indicatorBox
                    configuration.label
                        .foregroundStyle(isEnabled ? theme.colors.primary : theme.colors.disabled)
                }

            case .radio:
                HStack(spacing: theme.spacing.xs) {
                    radioCircle
                    configuration.label
                        .foregroundStyle(isEnabled ? theme.colors.primary : theme.colors.disabled)
                }

            case .switch:
                HStack(spacing: theme.spacing.sm) {
                    configuration.label
                        .foregroundStyle(isEnabled ? theme.colors.primary : theme.colors.disabled)
                    Spacer(minLength: theme.spacing.xs)
                    switchTrack
                }

            case .pill:
                let pillShape = theme.radii.concentricShape(tier: .pill)
                configuration.label
                    .font(theme.typography.callout)
                    .foregroundStyle(selectionState == .unselected ? theme.colors.primary : theme.colors.accent)
                    .padding(.horizontal, theme.spacing.md)
                    .padding(.vertical, theme.spacing.xs)
                    .surface(selectionState == .unselected ? .control() : .selection(strength: .selected), in: pillShape)

            case .card:
                let cardShape = theme.radii.concentricShape(tier: .card)
                HStack(spacing: theme.spacing.sm) {
                    indicatorBox
                    configuration.label
                        .foregroundStyle(isEnabled ? theme.colors.primary : theme.colors.disabled)
                    Spacer(minLength: 0)
                }
                .padding(theme.spacing.sm)
                .surface(selectionState == .unselected ? .control() : .selection(strength: .selected), in: cardShape)
        }
    }

    private var indicatorBox: some View {
        let boxShape = RoundedRectangle(cornerRadius: 4, style: .continuous)
        let isFilled = selectionState != .unselected
        let glyphInk = theme.colors.foreground(theme.colors.primary, on: theme.colors.accent)
        let symbol: String? =
            switch selectionState {
                case .selected: "checkmark"
                case .mixed: "minus"
                case .unselected: nil
            }
        return ZStack {
            boxShape
                .fill(isFilled ? theme.colors.accent : theme.colors.surface)
                .frame(width: 16, height: 16)
                .hairlineBorder(isFilled ? theme.colors.accent : theme.colors.border, in: boxShape)

            if let symbol {
                Image(systemName: symbol)
                    .font(.system(size: 10, weight: .bold))
                    .foregroundStyle(glyphInk)
                    .accessibilityHidden(true)
            }
        }
    }

    private var radioCircle: some View {
        let glyphInk = theme.colors.foreground(theme.colors.primary, on: theme.colors.accent)
        return ZStack {
            Circle()
                .fill(selectionState != .unselected ? theme.colors.accent : theme.colors.surface)
                .frame(width: 16, height: 16)
                .hairlineBorder(selectionState != .unselected ? theme.colors.accent : theme.colors.border, in: Circle())

            switch selectionState {
                case .selected:
                    Circle()
                        .fill(glyphInk)
                        .frame(width: 6, height: 6)
                case .mixed:
                    Capsule()
                        .fill(glyphInk)
                        .frame(width: 8, height: 2)
                case .unselected:
                    EmptyView()
            }
        }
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
                .frame(width: 32, height: 18)

            Circle()
                .fill(theme.colors.canvas)
                .frame(width: 14, height: 14)
                .padding(2)
        }
    }
}

public struct TriStateToggle<Label: View>: View {
    private let presentation: ControlTogglePresentation
    private let sources: [Binding<Bool>]
    private let label: Label

    public init(
        state: Binding<SelectionState>,
        presentation: ControlTogglePresentation = .checkbox,
        @ContentBuilder label: () -> Label,
    ) {
        self.presentation = presentation
        self.label = label()
        let first = Binding<Bool>(
            get: { state.wrappedValue != .unselected },
            set: { updated in state.wrappedValue = updated ? .selected : .unselected },
        )
        let second = Binding<Bool>(
            get: { state.wrappedValue == .selected },
            set: { updated in state.wrappedValue = updated ? .selected : .unselected },
        )
        sources = [first, second]
    }

    public init(
        controlState: Binding<NSControl.StateValue>,
        presentation: ControlTogglePresentation = .checkbox,
        @ContentBuilder label: () -> Label,
    ) {
        let bridged = Binding<SelectionState>(
            get: { SelectionState(controlState: controlState.wrappedValue) },
            set: { updated in controlState.wrappedValue = updated.controlState },
        )
        self.init(state: bridged, presentation: presentation, label: label)
    }

    public init<Sources: RandomAccessCollection>(
        sources: Sources,
        presentation: ControlTogglePresentation = .checkbox,
        @ContentBuilder label: () -> Label,
    ) where Sources.Element == Binding<Bool> {
        self.presentation = presentation
        self.sources = Array(sources)
        self.label = label()
    }

    public var body: some View {
        Toggle(sources: sources, isOn: \.self) {
            label
        }
        .toggleStyle(.control(presentation))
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
