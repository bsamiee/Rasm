public import CasePaths
internal import MemberwiseInit
public import OrderedCollections
internal import Pointer
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

@CasePathable public enum SelectionState: Hashable, CaseIterable, Sendable {
    case unselected
    case mixed
    case selected

    var controlState: ControlState {
        switch self {
        case .unselected: []
        case .mixed: .mixed
        case .selected: .selected
        }
    }
}

@CasePathable public enum ExecutionState<Failure>: Sendable where Failure: Sendable {
    case idle
    case running(progress: Double? = nil)
    case succeeded
    case failed(Failure)

    var controlState: ControlState {
        switch self {
        case .idle, .succeeded: []
        case .running: .running
        case .failed: .failed
        }
    }

    func mapFailure<Other: Sendable>(_ transform: (Failure) -> Other) -> ExecutionState<Other> {
        switch self {
        case .idle: .idle
        case .running(let progress): .running(progress: progress)
        case .succeeded: .succeeded
        case .failed(let error): .failed(transform(error))
        }
    }
}

extension ExecutionState: Equatable where Failure: Equatable {}
extension ExecutionState: Hashable where Failure: Hashable {}

public enum ValidationStatus: Hashable, CaseIterable, Sendable {
    case valid
    case warning
    case invalid
}

@MemberwiseInit(.public) public struct InteractionState<Failure: Sendable>: Sendable {
    public var isEnabled: Bool = true
    public var appearsActive: Bool = true
    public var pointer: SurfaceInteraction.Phase = .idle
    public var focus: FocusModality? = nil
    public var selection: SelectionState = .unselected
    public var execution: ExecutionState<Failure> = .idle
    public var validation: ValidationStatus = .valid

    public var controlState: ControlState {
        [pointer.controlState, execution.controlState, ControlState(isEnabled: isEnabled, isFocused: focus?.showsFocusRing(isFocused: true) == true, selection: selection)]
    }

    fileprivate var outcome: InteractionState<Never?> {
        InteractionState<Never?>(
            isEnabled: isEnabled, appearsActive: appearsActive, pointer: pointer, focus: focus, selection: selection, execution: execution.mapFailure { _ in nil }, validation: validation)
    }
}

extension InteractionState: Equatable where Failure: Equatable {}
extension InteractionState: Hashable where Failure: Hashable {}

public enum SelectionCueProminence: Equatable, Hashable, Sendable {
    case automatic
    case always
}

private struct InteractiveControlModifier<Failure: Sendable, Outline: Shape>: ViewModifier {
    let stated: InteractionState<Failure>
    let pointerStyle: PointerStyle?
    let dwell: HoverDwell
    let isPressed: Bool?
    let isDragging: Bool
    let shape: Outline
    let onStateChange: (@MainActor (InteractionState<Failure>) -> Void)?

    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.suppressesPointerHover) private var isSuppressed

    private var assistive = AssistiveFocus()

    @State private var isHovered = false
    @State private var sampledPress = false
    @FocusState private var isFocused: Bool

    func body(content: Content) -> some View {
        let held: SurfaceInteraction.Phase =
            switch (isEnabled, isDragging, isPressed ?? sampledPress) {
            case (false, _, _), (true, false, false): .idle
            case (true, true, _): .dragging
            case (true, false, true): .pressed
            }
        let isPointed = isEnabled && !isSuppressed
        let hover: @MainActor (Bool) -> Void = { isInside in $isHovered.commit(isInside) }
        let press: @MainActor (Bool) -> Void = { isDown in $sampledPress.commit(isDown) }
        let isRead = onStateChange != nil
        var state = stated
        (state.pointer, state.focus) = (isPointed && isHovered && held == .idle ? .hovered : held, assistive.modality(isFocused: false))
        return assistive.observe(content.focused($isFocused)).modifier(
            SurfaceInteractionScope(shape: shape, phase: held, dwell: dwell, followsPress: isPressed == nil, onHover: isRead ? hover : nil, onPress: isRead && isPressed == nil ? press : nil)
        ).pointerStyle(isPointed ? pointerStyle : nil).selectionCue(stated.selection == .selected, in: shape).background { [state] in
            onStateChange.map { InteractionStateReporter(stated: state, hasFocus: isFocused, report: $0).windowFocusScope() }
        }
    }
}

private struct InteractionStateReporter<Failure: Sendable>: View {
    let stated: InteractionState<Failure>
    let hasFocus: Bool
    let report: @MainActor (InteractionState<Failure>) -> Void

    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.appearsActive) private var appearsActive
    @Environment(\.isFocused) private var isFocused
    @Environment(\.resolvedFocusModality) private var focusModality

    var body: some View {
        var state = stated
        (state.isEnabled, state.appearsActive, state.focus) = (isEnabled, appearsActive, stated.focus ?? (hasFocus || isFocused ? focusModality : nil))
        return Color.clear.onChange(of: state.outcome, initial: true) { [state] in report(state) }.allowsHitTesting(false).accessibilityHidden(true)
    }
}

private struct SurfaceInteractionDemand: PreferenceKey {
    static let defaultValue = false

    static func reduce(value: inout Bool, nextValue: () -> Bool) { value = value || nextValue() }
}

private struct SurfaceInteractionScope<Outline: Shape>: ViewModifier {
    let shape: Outline
    let phase: SurfaceInteraction.Phase
    let dwell: HoverDwell
    let followsPress: Bool
    let onHover: (@MainActor (Bool) -> Void)?
    var onPress: (@MainActor (Bool) -> Void)? = nil

    @State private var channel: SurfaceInteractionChannel?

    func body(content: Content) -> some View {
        content.modifier(
            PointerSampling(
                outline: shape, space: .local, channel: channel, isEnabled: channel != nil || onPress != nil, press: followsPress ? .init(isCancelledByEscape: false) : nil, dwell: dwell,
                onHover: onHover
            ) { sample in onPress?(sample.pressedButtons.contains(MouseButton.left)) }
        ).transformEnvironment(\.surfaceInteractionChannel) { inherited in inherited = channel ?? inherited }.onPreferenceChange(SurfaceInteractionDemand.self) { isDemanded in
            channel = isDemanded ? channel ?? SurfaceInteractionChannel(initial: SurfaceInteraction(phase: phase)) : nil
        }.transformPreference(SurfaceInteractionDemand.self) { isDemanded in isDemanded = false }.onChange(of: phase) { _, held in
            channel?.update(SurfaceInteraction(phase: held, normalizedLocation: channel?.current.normalizedLocation ?? .zero, velocity: channel?.current.velocity ?? .zero))
        }
    }
}

private struct SelectionCue<Outline: View>: View {
    let prominence: SelectionCueProminence
    let outline: @MainActor (AdaptiveColor, CGFloat) -> Outline

    @Environment(\.accessibilityDifferentiateWithoutColor) private var differentiateWithoutColor
    @Environment(\.appearsActive) private var appearsActive
    @Environment(\.focusRingWidth) private var focusRingWidth
    @Environment(\.theme.colors) private var colors

    var body: some View {
        (prominence == .always || differentiateWithoutColor ? appearsActive ? colors.accent : colors.muted : nil).map { color in
            outline(color, focusRingWidth).allowsHitTesting(false).accessibilityHidden(true)
        }
    }
}

public struct ControlState: OptionSet, Hashable, Sendable {
    public static let hovered = Self(rawValue: 1)
    public static let focused = Self(rawValue: 2)
    public static let pressed = Self(rawValue: 4)
    public static let dragged = Self(rawValue: 8)
    public static let mixed = Self(rawValue: 16)
    public static let selected = Self(rawValue: 32)
    public static let filled = Self(rawValue: 64)
    public static let running = Self(rawValue: 128)
    public static let failed = Self(rawValue: 256)
    public static let disabled = Self(rawValue: 512)

    public let rawValue: Int

    public init(rawValue: Int) { self.rawValue = rawValue }

    public init(isEnabled: Bool = true, isHovered: Bool = false, isFocused: Bool = false, isPressed: Bool = false, isDragged: Bool = false, selection: SelectionState = .unselected) {
        self = [isEnabled ? [] : .disabled, isHovered ? .hovered : [], isFocused ? .focused : [], isPressed ? .pressed : [], isDragged ? .dragged : [], selection.controlState]
    }
}

@MemberwiseInit(.public) public struct StateValue<Value> {
    @Init(label: "_") public var rest: Value
    @Init(label: "_") public var overrides: OrderedDictionary<ControlState, Value> = [:]

    public subscript(state: ControlState) -> Value { overrides.elements.last { held, _ in state.isSuperset(of: held) }?.value ?? rest }
}

extension StateValue: Equatable where Value: Equatable {}
extension StateValue: Hashable where Value: Hashable {}
extension StateValue: Sendable where Value: Sendable {}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension View {
    public func interactiveControl<Failure: Sendable>(
        execution: ExecutionState<Failure>, selection: SelectionState = .unselected, validation: ValidationStatus = .valid, pointerStyle: PointerStyle? = nil, dwell: HoverDwell = .immediate,
        isPressed: Bool? = nil, isDragging: Bool = false, in shape: some Shape = ConcentricRectangle(), onStateChange: (@MainActor (InteractionState<Failure>) -> Void)? = nil
    ) -> some View {
        modifier(
            InteractiveControlModifier(
                stated: InteractionState(selection: selection, execution: execution, validation: validation), pointerStyle: pointerStyle, dwell: dwell, isPressed: isPressed, isDragging: isDragging,
                shape: shape, onStateChange: onStateChange))
    }

    public func interactiveControl(
        selection: SelectionState = .unselected, validation: ValidationStatus = .valid, pointerStyle: PointerStyle? = nil, dwell: HoverDwell = .immediate, isPressed: Bool? = nil,
        isDragging: Bool = false, in shape: some Shape = ConcentricRectangle(), onStateChange: (@MainActor (InteractionState<Never>) -> Void)? = nil
    ) -> some View {
        interactiveControl(
            execution: ExecutionState<Never>.idle, selection: selection, validation: validation, pointerStyle: pointerStyle, dwell: dwell, isPressed: isPressed, isDragging: isDragging, in: shape,
            onStateChange: onStateChange)
    }

    public func surfaceInteractionScope(
        in shape: some Shape = Rectangle(), phase: SurfaceInteraction.Phase = .idle, followsPress: Bool = true, dwell: HoverDwell = .immediate, onHover: (@MainActor (Bool) -> Void)? = nil
    ) -> some View { modifier(SurfaceInteractionScope(shape: shape, phase: phase, dwell: dwell, followsPress: followsPress, onHover: onHover)) }

    public func surfaceInteractionDemand(_ isDemanded: Bool = true) -> some View { preference(key: SurfaceInteractionDemand.self, value: isDemanded) }

    public func selectionCue<S: InsettableShape>(_ isSelected: Bool, in shape: S, prominence: SelectionCueProminence = .automatic) -> some View {
        selectionCue(isSelected, prominence) { color, width in shape.strokeBorder(color, lineWidth: width) }
    }

    public func selectionCue<S: Shape>(_ isSelected: Bool, in shape: S, prominence: SelectionCueProminence = .automatic) -> some View {
        selectionCue(isSelected, prominence) { color, width in shape.stroke(color, lineWidth: width) }
    }

    private func selectionCue<Outline: View>(_ isSelected: Bool, _ prominence: SelectionCueProminence, outline: @escaping @MainActor (AdaptiveColor, CGFloat) -> Outline) -> some View {
        overlay { isSelected ? SelectionCue(prominence: prominence, outline: outline) : nil }.accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}
