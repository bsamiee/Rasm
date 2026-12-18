public import CasePaths
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

@CasePathable public enum SelectionState: Hashable, CaseIterable, Sendable {
    case unselected
    case mixed
    case selected
}

@CasePathable public enum ExecutionState<Failure>: Sendable where Failure: Sendable {
    case idle
    case running(progress: Double? = nil)
    case succeeded
    case failed(Failure)
}

extension ExecutionState: Equatable where Failure: Equatable {}
extension ExecutionState: Hashable where Failure: Hashable {}

public enum ValidationStatus: Hashable, CaseIterable, Sendable {
    case valid
    case warning
    case invalid
}

@CasePathable public enum VisualPhase: Hashable, CaseIterable, Sendable {
    case disabled
    case loading
    case failed
    case dragging
    case pressed
    case hovered
    case focused
    case selected
    case idle
}

public enum SelectionCueProminence: Equatable, Hashable, Sendable {
    case automatic
    case always
}

// --- [MODELS] --------------------------------------------------------------------------

public struct InteractionState<Failure: Sendable>: Sendable {
    public var isEnabled: Bool
    public var appearsActive: Bool
    public var pointer: SurfaceInteraction.Phase
    public var focus: FocusModality?
    public var selection: SelectionState
    public var execution: ExecutionState<Failure>
    public var validation: ValidationStatus

    public init(
        isEnabled: Bool = true, appearsActive: Bool = true, pointer: SurfaceInteraction.Phase = .idle, focus: FocusModality? = nil, selection: SelectionState = .unselected,
        execution: ExecutionState<Failure> = .idle, validation: ValidationStatus = .valid
    ) {
        self.isEnabled = isEnabled
        self.appearsActive = appearsActive
        self.pointer = pointer
        self.focus = focus
        self.selection = selection
        self.execution = execution
        self.validation = validation
    }

    public var visualPhase: VisualPhase {
        switch (isEnabled, pointer, execution, focus, selection) {
        case (false, _, _, _, _): .disabled
        case (true, _, .running, _, _): .loading
        case (true, _, .failed, _, _): .failed
        case (true, .dragging, _, _, _): .dragging
        case (true, .pressed, _, _, _): .pressed
        case (true, .hovered, _, _, _): .hovered
        case (true, .idle, _, .keyboard, _), (true, .idle, _, .accessibility, _): .focused
        case (true, .idle, _, _, .selected): .selected
        case (true, .idle, _, _, _): .idle
        }
    }
}

extension InteractionState: Equatable where Failure: Equatable {}
extension InteractionState: Hashable where Failure: Hashable {}

private struct SurfaceInteractionDemand: PreferenceKey {
    static let defaultValue = false

    static func reduce(value: inout Bool, nextValue: () -> Bool) { value = value || nextValue() }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension View {
    public func interactiveControl<Failure: Sendable>(
        execution: ExecutionState<Failure>, selection: SelectionState = .unselected, validation: ValidationStatus = .valid, pointerStyle: PointerStyle? = nil, dwell: HoverDwell = .immediate,
        isPressed: Bool? = nil, isDragging: Bool = false, in shape: some Shape = RoundedRectangle(cornerRadius: CornerRadii.regular.control),
        onStateChange: (@MainActor (InteractionState<Failure>) -> Void)? = nil
    ) -> some View {
        modifier(
            InteractiveControlModifier(
                selection: selection, execution: execution, validation: validation, pointerStyle: pointerStyle, dwell: dwell, isPressed: isPressed, isDragging: isDragging, shape: shape,
                onStateChange: onStateChange))
    }

    public func interactiveControl(
        selection: SelectionState = .unselected, validation: ValidationStatus = .valid, pointerStyle: PointerStyle? = nil, dwell: HoverDwell = .immediate, isPressed: Bool? = nil,
        isDragging: Bool = false, in shape: some Shape = RoundedRectangle(cornerRadius: CornerRadii.regular.control), onStateChange: (@MainActor (InteractionState<Never>) -> Void)? = nil
    ) -> some View {
        interactiveControl(
            execution: ExecutionState<Never>.idle, selection: selection, validation: validation, pointerStyle: pointerStyle, dwell: dwell, isPressed: isPressed, isDragging: isDragging, in: shape,
            onStateChange: onStateChange)
    }

    public func surfaceInteractionScope(
        in shape: some Shape = Rectangle(), phase: SurfaceInteraction.Phase = .idle, followsPress: Bool = true, dwell: HoverDwell = .immediate, onHover: (@MainActor (Bool) -> Void)? = nil
    ) -> some View {
        modifier(
            SurfaceInteractionScope(
                shape: shape, phase: phase, intent: onHover.map { PointerHoverResponse.Intent(dwell: dwell, action: $0) }, press: followsPress ? PointerHoverResponse.Press(changed: nil) : nil))
    }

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

// --- [COMPOSITION] ---------------------------------------------------------------------

private struct SurfaceInteractionScope<Outline: Shape>: ViewModifier {
    let shape: Outline
    let phase: SurfaceInteraction.Phase
    var intent: PointerHoverResponse.Intent?
    var press: PointerHoverResponse.Press?

    @State private var channel: SurfaceInteractionChannel?

    func body(content: Content) -> some View {
        let response = PointerHoverResponse(intent: intent, sampling: channel.map { PointerHoverResponse.Sampling(channel: $0) { _ in } }, press: press)
        return content.modifier(PointerHoverModifier(shape: shape, coordinateSpace: .local, response: response)).transformEnvironment(\.surfaceInteractionChannel) { inherited in
            inherited = channel ?? inherited
        }.onPreferenceChange(SurfaceInteractionDemand.self) { isDemanded in channel = isDemanded ? channel ?? SurfaceInteractionChannel(initial: SurfaceInteraction(phase: phase)) : nil }
            .transformPreference(SurfaceInteractionDemand.self) { isDemanded in isDemanded = false }.onChange(of: phase) { _, held in
                switch channel {
                case let channel?: channel.update(SurfaceInteraction(phase: held, normalizedLocation: channel.current.normalizedLocation, velocity: channel.current.velocity))
                case nil: break
                }
            }
    }
}

private struct InteractiveControlModifier<Failure: Sendable, Outline: Shape>: ViewModifier {
    let selection: SelectionState
    let execution: ExecutionState<Failure>
    let validation: ValidationStatus
    let pointerStyle: PointerStyle?
    let dwell: HoverDwell
    let isPressed: Bool?
    let isDragging: Bool
    let shape: Outline
    let onStateChange: (@MainActor (InteractionState<Failure>) -> Void)?

    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.suppressesPointerHover) private var isSuppressed
    @State private var isHovered = false
    @State private var sampledPress = false

    func body(content: Content) -> some View {
        let allowed = isEnabled && !isSuppressed
        let held: SurfaceInteraction.Phase =
            switch (allowed, isDragging, isPressed ?? sampledPress) {
            case (false, _, _), (true, false, false): .idle
            case (true, true, _): .dragging
            case (true, false, true): .pressed
            }
        let pointer: SurfaceInteraction.Phase = allowed && isHovered && held == .idle ? .hovered : held
        let hover = onStateChange.map { _ in PointerHoverResponse.Intent(dwell: dwell) { isHovered = $0 } }
        let press: PointerHoverResponse.Press? = isPressed == nil ? PointerHoverResponse.Press(changed: onStateChange == nil ? nil : .some({ sampledPress = $0 })) : nil
        return content.modifier(SurfaceInteractionScope(shape: shape, phase: held, intent: hover, press: press)).pointerStyle(allowed ? pointerStyle : nil).selectionCue(
            selection == .selected, in: shape
        ).background {
            onStateChange.map { report in InteractionStateReporter(pointer: pointer, selection: selection, execution: execution, validation: validation, report: report).windowFocusScope() }
        }
    }
}

private struct InteractionStateReporter<Failure: Sendable>: View {
    let pointer: SurfaceInteraction.Phase
    let selection: SelectionState
    let execution: ExecutionState<Failure>
    let validation: ValidationStatus
    let report: @MainActor (InteractionState<Failure>) -> Void

    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.appearsActive) private var appearsActive
    @Environment(\.isFocused) private var isFocused
    @Environment(\.resolvedFocusModality) private var focusModality

    var body: some View {
        let focus: FocusModality? = isFocused ? focusModality : nil
        let outcome: ExecutionState<Never?> =
            switch execution {
            case .idle: .idle
            case .running(let progress): .running(progress: progress)
            case .succeeded: .succeeded
            case .failed: .failed(nil)
            }
        let key = InteractionState(isEnabled: isEnabled, appearsActive: appearsActive, pointer: pointer, focus: focus, selection: selection, execution: outcome, validation: validation)
        Color.clear.onChange(of: key, initial: true) {
            report(InteractionState(isEnabled: isEnabled, appearsActive: appearsActive, pointer: pointer, focus: focus, selection: selection, execution: execution, validation: validation))
        }.allowsHitTesting(false).accessibilityHidden(true)
    }
}

private struct SelectionCue<Outline: View>: View {
    let prominence: SelectionCueProminence
    let outline: @MainActor (AdaptiveColor, CGFloat) -> Outline

    @Environment(\.accessibilityDifferentiateWithoutColor) private var differentiateWithoutColor
    @Environment(\.appearsActive) private var appearsActive
    @Environment(\.effectiveColorSchemeContrast) private var contrast
    @Environment(\.theme.colors) private var colors
    @Environment(\.configuredTheme.controls) private var controls

    var body: some View {
        (prominence == .always || differentiateWithoutColor ? appearsActive ? colors.accent : colors.muted : nil).map { color in
            outline(color, controls.focusRingWidth(for: contrast)).allowsHitTesting(false).accessibilityHidden(true)
        }
    }
}
