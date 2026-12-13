public import CasePaths
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

@CasePathable public enum PointerInteraction: Hashable, CaseIterable, Sendable {
    case idle
    case hovered
    case pressed
    case dragging

    var surfacePhase: SurfaceInteraction.Phase {
        switch self {
        case .idle: .idle
        case .hovered: .hovered
        case .pressed: .pressed
        case .dragging: .dragging
        }
    }
}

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
    public var pointer: PointerInteraction
    public var focus: FocusModality?
    public var selection: SelectionState
    public var execution: ExecutionState<Failure>
    public var validation: ValidationStatus

    public init(
        isEnabled: Bool = true, appearsActive: Bool = true, pointer: PointerInteraction = .idle, focus: FocusModality? = nil, selection: SelectionState = .unselected,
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

    public var surfacePhase: SurfaceInteraction.Phase { pointer.surfacePhase }
}

extension InteractionState: Equatable where Failure: Equatable {}
extension InteractionState: Hashable where Failure: Hashable {}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension View {
    public func interactiveControl<Failure: Sendable, Outline: Shape>(
        execution: ExecutionState<Failure>, selection: SelectionState = .unselected, validation: ValidationStatus = .valid, pointerStyle: PointerStyle? = nil, dwell: HoverDwell = .immediate,
        isPressed: Bool? = nil, isDragging: Bool = false, in shape: Outline = RoundedRectangle(cornerRadius: CornerRadii.regular.control),
        onStateChange: (@MainActor (InteractionState<Failure>) -> Void)? = nil
    ) -> some View {
        modifier(
            InteractiveSurfaceModifier(
                selection: selection, execution: execution, validation: validation, pointerStyle: pointerStyle, dwell: dwell, isPressed: isPressed, isDragging: isDragging, shape: shape,
                onStateChange: onStateChange)
        ).windowFocusScope()
    }

    public func interactiveControl<Outline: Shape>(
        selection: SelectionState = .unselected, validation: ValidationStatus = .valid, pointerStyle: PointerStyle? = nil, dwell: HoverDwell = .immediate, isPressed: Bool? = nil,
        isDragging: Bool = false, in shape: Outline = RoundedRectangle(cornerRadius: CornerRadii.regular.control), onStateChange: (@MainActor (InteractionState<Never>) -> Void)? = nil
    ) -> some View {
        let execution: ExecutionState<Never> = .idle
        return interactiveControl(
            execution: execution, selection: selection, validation: validation, pointerStyle: pointerStyle, dwell: dwell, isPressed: isPressed, isDragging: isDragging, in: shape,
            onStateChange: onStateChange)
    }

    public func interactiveSurface<Outline: Shape>(
        selection: SelectionState = .unselected, pointerStyle: PointerStyle? = nil, dwell: HoverDwell = .immediate, isPressed: Bool? = nil, isDragging: Bool = false,
        in shape: Outline = RoundedRectangle(cornerRadius: CornerRadii.regular.control), onStateChange: (@MainActor (InteractionState<Never>) -> Void)? = nil
    ) -> some View { interactiveControl(selection: selection, pointerStyle: pointerStyle, dwell: dwell, isPressed: isPressed, isDragging: isDragging, in: shape, onStateChange: onStateChange) }
}

extension View {
    public func selectionCue<S: InsettableShape>(_ isSelected: Bool, in shape: S, prominence: SelectionCueProminence = .automatic) -> some View {
        modifier(SelectionCueModifier(isSelected: isSelected, prominence: prominence) { color, width in shape.strokeBorder(color, lineWidth: width) })
    }

    public func selectionCue<S: Shape>(_ isSelected: Bool, in shape: S, prominence: SelectionCueProminence = .automatic) -> some View {
        modifier(SelectionCueModifier(isSelected: isSelected, prominence: prominence) { color, width in shape.stroke(color, lineWidth: width) })
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

private struct InteractiveSurfaceModifier<Failure: Sendable, Outline: Shape>: ViewModifier {
    @MainActor private final class ChannelRelay {
        let channel = SurfaceInteractionChannel()
        var boundsSize: CGSize = .zero
        var lastSample: PointerSample = .idle
        var phase: SurfaceInteraction.Phase = .idle

        func sync(phase nextPhase: SurfaceInteraction.Phase? = nil, sample nextSample: PointerSample? = nil) {
            phase = nextPhase ?? phase
            lastSample = nextSample ?? lastSample
            channel.update(phase == .idle ? .idle : lastSample.surfaceInteraction(in: boundsSize, phase: phase))
        }

        func reset() {
            lastSample = .idle
            phase = .idle
            channel.reset()
        }
    }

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
    @Environment(\.appearsActive) private var appearsActive
    @Environment(\.isFocused) private var isFocused
    @Environment(\.resolvedFocusModality) private var focusModality

    @State private var isHovered = false
    @State private var sampledPress = false
    @State private var channelRelay = ChannelRelay()

    private func pointerState(hovered: Bool, pressed: Bool) -> PointerInteraction {
        switch (isEnabled && !isSuppressed, isDragging, isPressed ?? pressed, hovered) {
        case (false, _, _, _): .idle
        case (true, true, _, _): .dragging
        case (true, false, true, _): .pressed
        case (true, false, false, true): .hovered
        case (true, false, false, false): .idle
        }
    }

    func body(content: Content) -> some View {
        let resolvedState = InteractionState(
            isEnabled: isEnabled, appearsActive: appearsActive, pointer: pointerState(hovered: isHovered, pressed: sampledPress), focus: isFocused ? focusModality : nil, selection: selection,
            execution: execution, validation: validation)
        let executionKey: ExecutionState<Never?> =
            switch execution {
            case .idle: .idle
            case .running(let progress): .running(progress: progress)
            case .succeeded: .succeeded
            case .failed: .failed(nil)
            }
        let key = InteractionState(
            isEnabled: resolvedState.isEnabled, appearsActive: resolvedState.appearsActive, pointer: resolvedState.pointer, focus: resolvedState.focus, selection: resolvedState.selection,
            execution: executionKey, validation: resolvedState.validation)
        let phase = resolvedState.surfacePhase
        let pressChanged: (@MainActor (Bool) -> Void)? =
            switch isPressed {
            case nil:
                { pressed in
                    sampledPress = pressed
                    channelRelay.sync(phase: pointerState(hovered: isHovered, pressed: pressed).surfacePhase)
                }
            case .some: nil
            }
        content.onGeometryChange(for: CGSize.self) { proxy in
            proxy.size
        } action: { size in
            channelRelay.boundsSize = size
            channelRelay.sync()
        }.modifier(
            PointerHoverModifier(
                coordinateSpace: .local, dwell: dwell, shape: shape,
                engagementChanged: { engaged in
                    isHovered = engaged
                    channelRelay.sync(phase: pointerState(hovered: engaged, pressed: sampledPress).surfacePhase)
                }, perform: { sample in channelRelay.sync(sample: sample) }, pressChanged: pressChanged)
        ).pointerStyle(isEnabled && !isSuppressed ? pointerStyle : nil).selectionCue(selection == .selected, in: shape).environment(\.surfaceInteractionChannel, channelRelay.channel).onChange(
            of: key, initial: true
        ) { _, _ in onStateChange?(resolvedState) }.onChange(of: phase, initial: true) { _, updatedPhase in channelRelay.sync(phase: updatedPhase) }.onChange(of: isPressed == nil) {
            sampledPress = false
        }.onDisappear {
            isHovered = false
            sampledPress = false
            channelRelay.reset()
        }
    }
}

private struct SelectionCueModifier<Outline: View>: ViewModifier {
    let isSelected: Bool
    let prominence: SelectionCueProminence
    let outline: @MainActor (AdaptiveColor, CGFloat) -> Outline

    @Environment(\.accessibilityDifferentiateWithoutColor) private var differentiateWithoutColor
    @Environment(\.appearsActive) private var appearsActive
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast
    @Environment(\.theme) private var theme

    func body(content: Content) -> some View {
        let showsCue = isSelected && (prominence == .always || differentiateWithoutColor)
        let color = appearsActive ? theme.colors.accent : theme.colors.muted
        let width = theme.controls.focusRingWidth(for: colorSchemeContrast)
        content.overlay { (showsCue ? color : nil).map { color in outline(color, width).allowsHitTesting(false).accessibilityHidden(true) } }.accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}
