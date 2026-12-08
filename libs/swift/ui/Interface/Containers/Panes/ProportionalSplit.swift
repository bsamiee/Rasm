public import CoreFoundation
import Foundation
public import SwiftUI

// --- [CONSTANTS] -------------------------------------------------------------------------

private let balancedSplitFraction = 0.5
private let splitResizeTarget: CGFloat = 10

// --- [MODELS] ----------------------------------------------------------------------------

private struct SplitAllocation {
    let extent: CGFloat
    let range: ClosedRange<CGFloat>

    init(extent: CGFloat, minima: (first: CGFloat, second: CGFloat)) {
        self.extent = extent.isFinite ? max(extent, 0) : 0
        let first = minima.first.isFinite ? max(minima.first, 0) : 0
        let second = minima.second.isFinite ? max(minima.second, 0) : 0
        if first <= self.extent - second {
            range = first...(self.extent - second)
        } else {
            let largest = max(first, second)
            let share = (first / largest) / (first / largest + second / largest)
            let point = self.extent * share
            range = point...point
        }
    }

    var isResizable: Bool { range.lowerBound < range.upperBound }

    static func boundedFraction(_ fraction: Double) -> Double {
        fraction.isFinite ? min(max(fraction, 0), 1) : balancedSplitFraction
    }

    func position(at fraction: Double) -> CGFloat {
        clamped(extent * Self.boundedFraction(fraction))
    }

    func canExpand(at fraction: Double) -> Bool {
        range.upperBound == 0 ? Self.boundedFraction(fraction) > 0 : position(at: fraction) > 0
    }

    func clamped(_ position: CGFloat) -> CGFloat {
        min(max(position, range.lowerBound), range.upperBound)
    }
}

public struct ProportionalSplitState: Equatable, Sendable {
    public var fraction: Double
    public var firstCollapsed: Bool?

    public init(fraction: Double, firstCollapsed: Bool? = nil) {
        self.fraction = fraction
        self.firstCollapsed = firstCollapsed
    }

    fileprivate var isCollapsed: Bool { firstCollapsed == true }

    fileprivate func displayed(in allocation: SplitAllocation) -> CGFloat {
        isCollapsed ? 0 : allocation.position(at: fraction)
    }

    public static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.fraction.bitPattern == rhs.fraction.bitPattern && lhs.firstCollapsed == rhs.firstCollapsed
    }
}

private struct SplitDragInput: Equatable {
    let state: ProportionalSplitState
    let axis: Axis
    let direction: CGFloat
    let isEnabled: Bool
}

private enum SplitDrag {
    case tracking(origin: CGFloat, input: SplitDragInput)
    case invalidated

    func origin(matching current: SplitDragInput) -> CGFloat? {
        guard case .tracking(let origin, let expected) = self, expected == current else { return nil }
        return origin
    }
}

private enum SplitChange {
    case collapse
    case restoreOrReset
    case resize(CGFloat?)
}

// --- [COMPOSITION] -----------------------------------------------------------------------

public struct ProportionalSplit<First: View, Second: View>: View {
    // --- [CONTENT]

    @Binding private var state: ProportionalSplitState
    @Environment(\.layoutDirection) private var direction
    @Environment(\.pixelLength) private var pixelLength
    @Environment(\.isEnabled) private var isEnabled
    @GestureState private var dragOffset: CGFloat?
    @State private var drag: SplitDrag?

    private let axis: Axis
    private let minima: (first: CGFloat, second: CGFloat)
    private let resetFraction: Double
    private let dividerLabel: Text
    private let first: First
    private let second: Second

    public init(
        fraction: Binding<Double>,
        minimumFirst: CGFloat,
        minimumSecond: CGFloat,
        dividerLabel: Text,
        axis: Axis = .horizontal,
        resetFraction: Double = 0.5,
        @ViewBuilder first: () -> First,
        @ViewBuilder second: () -> Second,
    ) {
        self.init(
            state: Binding(
                get: { ProportionalSplitState(fraction: fraction.wrappedValue) },
                set: { value, transaction in fraction.transaction(transaction).wrappedValue = value.fraction },
            ).transaction(fraction.transaction),
            minimumFirst: minimumFirst,
            minimumSecond: minimumSecond,
            dividerLabel: dividerLabel,
            axis: axis,
            resetFraction: resetFraction,
            first: first,
            second: second,
        )
    }

    public init(
        state: Binding<ProportionalSplitState>,
        minimumFirst: CGFloat,
        minimumSecond: CGFloat,
        dividerLabel: Text,
        axis: Axis = .horizontal,
        resetFraction: Double = 0.5,
        @ViewBuilder first: () -> First,
        @ViewBuilder second: () -> Second,
    ) {
        _state = state
        self.axis = axis
        minima = (minimumFirst, minimumSecond)
        self.resetFraction = SplitAllocation.boundedFraction(resetFraction)
        self.dividerLabel = dividerLabel
        self.first = first()
        self.second = second()
    }

    public var body: some View {
        GeometryReader { geometry in
            let extent = axis == .horizontal ? geometry.size.width : geometry.size.height
            let thickness = min(extent, pixelLength)
            let allocation = SplitAllocation(extent: extent - thickness, minima: minima)
            let input = dragInput
            let state = input.state
            let firstExtent: CGFloat =
                if let dragOffset, let origin = drag?.origin(matching: input) {
                    dragRequest(origin + dragOffset, in: allocation, from: state).map(allocation.clamped) ?? 0
                } else {
                    state.displayed(in: allocation)
                }
            let layout = axis == .horizontal ? AnyLayout(HStackLayout(spacing: 0)) : AnyLayout(VStackLayout(spacing: 0))

            layout {
                pane(first, extent: firstExtent)
                divider(allocation, displayed: firstExtent, thickness: thickness, state: state)
                    .zIndex(1)
                pane(second, extent: allocation.extent - firstExtent)
            }
            .onChange(of: dragOffset != nil) { _, active in
                if !active { drag = nil }
            }
            .onChange(of: input) { _, current in
                invalidateDrag(for: current)
            }
        }
    }

    private func pane(_ content: some View, extent: CGFloat) -> some View {
        content
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .frame(width: axis == .horizontal ? extent : nil, height: axis == .vertical ? extent : nil)
            .contentShape(.interaction, .rect)
            .clipped()
            .disabled(extent == 0)
            .allowsHitTesting(extent > 0)
            .accessibilityHidden(extent == 0)
    }

    // --- [RESIZING]

    private var dragInput: SplitDragInput {
        SplitDragInput(state: state, axis: axis, direction: visualDirection, isEnabled: isEnabled)
    }

    private var visualDirection: CGFloat {
        axis == .horizontal && direction == .rightToLeft ? -1 : 1
    }

    private func divider(
        _ allocation: SplitAllocation,
        displayed: CGFloat,
        thickness: CGFloat,
        state: ProportionalSplitState,
    ) -> some View {
        let target = min(splitResizeTarget, allocation.extent + thickness)
        let overlap = target - thickness
        let outset = min(displayed, max(overlap / 2, overlap - (allocation.extent - displayed)))
        let horizontal = axis == .horizontal

        return Rectangle()
            .fill(.separator)
            .frame(width: horizontal ? thickness : nil, height: horizontal ? nil : thickness)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
            .overlay(alignment: .topLeading) {
                grip(allocation, displayed: displayed, state: state, target: target)
                    .alignmentGuide(.leading) { _ in horizontal ? outset : 0 }
                    .alignmentGuide(.top) { _ in horizontal ? 0 : outset }
            }
    }

    private func grip(
        _ allocation: SplitAllocation,
        displayed: CGFloat,
        state: ProportionalSplitState,
        target: CGFloat,
    ) -> some View {
        let backward: KeyEquivalent = axis == .horizontal ? .leftArrow : .upArrow
        let forward: KeyEquivalent = axis == .horizontal ? .rightArrow : .downArrow
        let step = allocation.extent / 20
        let canCollapse = state.firstCollapsed != nil
        let adjustable = isEnabled && allocation.extent > 0 && (canCollapse || allocation.isResizable)
        let canDrag = adjustable || (isEnabled && dragOffset != nil)
        let displayedFraction = allocation.extent > 0 ? Double(displayed / allocation.extent) : 0
        let format: FloatingPointFormatStyle<Double>.Percent = .percent.precision(.fractionLength(0))

        let pointer =
            Color.clear
            .frame(width: axis == .horizontal ? target : nil, height: axis == .vertical ? target : nil)
            .contentShape([.interaction, .focusEffect, .accessibility], .rect)
            .pointerStyle(axis == .horizontal ? .columnResize : .rowResize)
            .gesture(resizeGesture(in: allocation), isEnabled: canDrag)
        let movementKeys: Set<KeyEquivalent> = [backward, forward, .home, .end]
        let keyboard =
            pointer
            .onTapGesture(count: 2) {
                if adjustable { commit(.restoreOrReset, in: allocation) }
            }
            .focusable(adjustable, interactions: .edit)
            .onKeyPress(keys: movementKeys) { press -> KeyPress.Result in
                guard adjustable, press.modifiers.isEmpty || press.modifiers == .shift else { return .ignored }
                let multiplier: CGFloat = press.modifiers == .shift ? 4 : 1
                let increment = multiplier * step * visualDirection
                switch press.key {
                    case .home: commit(.resize(allocation.range.lowerBound), in: allocation)
                    case .end: commit(.resize(allocation.range.upperBound), in: allocation)
                    case backward: nudge(-increment, in: allocation)
                    case forward: nudge(increment, in: allocation)
                    default: return .ignored
                }
                return .handled
            }
            .onKeyPress(.space, phases: .down) { press in
                guard adjustable, canCollapse, press.modifiers.isEmpty else { return .ignored }
                commit(self.state.isCollapsed ? .restoreOrReset : .collapse, in: allocation)
                return .handled
            }
            .onKeyPress(.return, phases: .down) { press in
                guard adjustable, press.modifiers.isEmpty else { return .ignored }
                commit(.restoreOrReset, in: allocation)
                return .handled
            }

        return
            keyboard
            .allowsHitTesting(canDrag)
            .accessibilityElement()
            .accessibilityLabel(dividerLabel)
            .accessibilityValue(Text(displayedFraction, format: format))
            .accessibilityNumericAdjustment { steps in
                if adjustable { nudge(steps * step, in: allocation) }
            }
            .accessibilityActions {
                if canCollapse, !state.isCollapsed {
                    Button {
                        commit(.collapse, in: allocation)
                    } label: {
                        Text("Collapse first pane", bundle: .module)
                    }
                }
                Button {
                    commit(.restoreOrReset, in: allocation)
                } label: {
                    if state.isCollapsed {
                        Text("Restore first pane", bundle: .module)
                    } else {
                        Text("Reset split", bundle: .module)
                    }
                }
            }
            .accessibilityHidden(!adjustable)
    }

    private func resizeGesture(in allocation: SplitAllocation) -> some Gesture {
        DragGesture(minimumDistance: 1, coordinateSpace: .global)
            .updating($dragOffset) { value, offset, _ in offset = displacement(value.translation) }
            .onChanged { _ in
                let current = dragInput
                if drag == nil, current.isEnabled {
                    drag = .tracking(origin: current.state.displayed(in: allocation), input: current)
                } else {
                    invalidateDrag(for: current)
                }
            }
            .onEnded { value in
                defer { drag = nil }
                let current = dragInput
                guard let origin = drag?.origin(matching: current) else { return }
                let position = dragRequest(origin + displacement(value.translation), in: allocation, from: current.state)
                commit(.resize(position), in: allocation)
            }
    }

    private func invalidateDrag(for current: SplitDragInput) {
        if case .tracking(_, let expected) = drag, expected != current { drag = .invalidated }
    }

    private func displacement(_ translation: CGSize) -> CGFloat {
        (axis == .horizontal ? translation.width : translation.height) * visualDirection
    }

    private func dragRequest(_ requested: CGFloat, in allocation: SplitAllocation, from state: ProportionalSplitState) -> CGFloat? {
        if state.firstCollapsed != nil,
            requested <= 0 || (!state.isCollapsed && requested < allocation.range.lowerBound - splitResizeTarget)
        {
            return nil
        }
        return requested
    }

    private func nudge(_ delta: CGFloat, in allocation: SplitAllocation) {
        let current = state
        if !current.isCollapsed {
            commit(.resize(current.displayed(in: allocation) + delta), in: allocation)
        } else if delta > 0 {
            commit(.restoreOrReset, in: allocation)
        }
    }

    private func commit(_ change: SplitChange, in allocation: SplitAllocation) {
        let current = state
        let position = allocation.position(at: current.fraction)
        let next: (fraction: Double?, collapsed: Bool)
        switch change {
            case .collapse, .resize(nil):
                next = (nil, true)
            case .restoreOrReset where current.isCollapsed:
                let replacement = allocation.canExpand(at: current.fraction) ? nil : [resetFraction, balancedSplitFraction, 1].first(where: allocation.canExpand)
                next = (replacement, false)
            case .restoreOrReset where current.firstCollapsed != nil && resetFraction == 0 && allocation.range.lowerBound == 0:
                guard allocation.isResizable else { return }
                next = (nil, true)
            case .restoreOrReset:
                next = (resetFraction, false)
            case .resize(let requested?):
                let displayed = allocation.clamped(requested)
                let collapses = displayed == 0 && (current.isCollapsed || (current.firstCollapsed != nil && allocation.isResizable))
                let ratio: Double? = allocation.isResizable && displayed.isFinite && displayed != position && !collapses ? displayed / allocation.extent : nil
                next = (ratio, collapses)
        }
        let proposed = ProportionalSplitState(fraction: next.fraction ?? current.fraction, firstCollapsed: current.firstCollapsed.map { _ in next.collapsed })
        guard proposed != current else { return }
        if current.isCollapsed, !proposed.isCollapsed, !allocation.canExpand(at: proposed.fraction) { return }
        state = proposed
    }
}
