internal import AppKit
public import Foundation
public import SwiftUI

// --- [MODELS] ----------------------------------------------------------------------------

private struct WheelPosition: Equatable {
    let value: Double
    let cursor: Double

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.value.bitPattern == rhs.value.bitPattern && lhs.cursor == rhs.cursor
    }
}

private struct RulerScale {
    let step: Double
    let bounded: SliderScale?
    let snaps: Bool

    // --- [GRID]

    private var origin: Double { bounded?.bounds.lowerBound ?? 0 }

    func display(_ value: Double) -> Double {
        if let bounded { return bounded.clamp(value) }
        return value.isNaN ? 0 : min(max(value, -.greatestFiniteMagnitude), .greatestFiniteMagnitude)
    }

    func coordinate(of value: Double) -> Double? {
        let index = (value - origin) / step
        let resolution = min(value.nextUp - value, value - value.nextDown)
        return abs(index) <= 2 / Double.ulpOfOne && step >= resolution ? index : nil
    }

    func tick(at index: Double) -> Double? {
        if let bounded { return bounded.stop(at: index) }
        let value = index * step
        return coordinate(of: value)?.rounded() == index ? value : nil
    }

    func nearestTick(to value: Double, moving sign: FloatingPointSign = .plus) -> Double? {
        if let bounded { return bounded.snap(value, moving: sign) }
        guard let coordinate = coordinate(of: value) else { return nil }
        let index = coordinate.rounded(.down)
        let lower = tick(at: index)
        let upper = tick(at: index + 1)
        guard let lower, let upper else { return lower ?? upper }
        return SliderScale.nearestStop(to: value, lower: lower, upper: upper, moving: sign)
    }

    // --- [ADJUSTMENT]

    private func shifted(from start: Double, by steps: Double) -> Double? {
        guard steps.isFinite else { return nil }
        let next = start.addingProduct(steps, step)
        if let bounded { return bounded.clamp(next) }
        return next.isFinite ? next : nil
    }

    func dragged(from start: Double, by steps: Double) -> Double? {
        guard let cursor = shifted(from: start, by: steps) else { return nil }
        return cursor == start ? start : selection(at: cursor, from: start, moving: steps.sign)
    }

    func nudged(from start: Double, by steps: Double) -> Double? {
        guard snaps else { return shifted(from: start, by: steps) }
        if let bounded { return bounded.advance(start, steps: steps) }
        guard let index = coordinate(of: start)?.rounded() else { return nil }
        let anchor =
            switch tick(at: index) {
                case let mark? where steps > 0 && mark > start: index - 1
                case let mark? where steps < 0 && mark < start: index + 1
                default: index
            }
        return tick(at: anchor + steps)
    }

    func scrolled(_ position: WheelPosition, by steps: Double, isPrecise: Bool) -> WheelPosition? {
        let current = display(position.value)
        if let bounds = bounded?.bounds,
            (steps > 0 && current == bounds.upperBound) || (steps < 0 && current == bounds.lowerBound)
        {
            return nil
        }
        if !isPrecise, steps == steps.rounded(.towardZero) {
            guard let next = nudged(from: current, by: steps), next != current else { return nil }
            return WheelPosition(value: next, cursor: next)
        }
        guard let cursor = shifted(from: position.cursor, by: steps), cursor != position.cursor,
            let next = selection(at: cursor, from: current, moving: steps.sign)
        else { return nil }
        return WheelPosition(value: next == current ? position.value : next, cursor: cursor)
    }

    private func selection(at cursor: Double, from start: Double, moving sign: FloatingPointSign) -> Double? {
        guard snaps else { return cursor }
        guard coordinate(of: start) != nil, let mark = nearestTick(to: cursor, moving: sign) else { return nil }
        return sign == .plus ? max(start, mark) : min(start, mark)
    }
}

// --- [COMPOSITION] -----------------------------------------------------------------------

public struct RulerStepper<Format: FormatStyle>: View where Format.FormatInput == Double, Format.FormatOutput == String {
    // --- [CONFIGURATION]

    private let label: Text
    private let scale: RulerScale
    private let format: Format
    private let axis: Axis
    private let prominentTicks: Set<Double>

    @Binding private var value: Double
    @Environment(\.layoutDirection) private var layoutDirection
    @Environment(\.isEnabled) private var isEnabled
    @FocusState private var isFocused: Bool
    @ScaledMetric private var tickSpacing = 16.0
    @State private var dragSession: (origin: Double, expectedValue: UInt64)?
    @State private var wheel = WheelSequence<WheelPosition>.idle
    @State private var alignment = 0

    public init?(
        _ label: Text,
        value: Binding<Double>,
        step: Double,
        format: Format,
        in bounds: ClosedRange<Double>? = nil,
        axis: Axis = .horizontal,
        snaps: Bool = true,
        prominent: Set<Double> = [],
    ) {
        guard step.isFinite, step > 0 else { return nil }
        let bounded = bounds.flatMap { SliderScale(in: $0, step: step) }
        guard bounds == nil || bounded != nil else { return nil }
        let scale = RulerScale(step: step, bounded: bounded, snaps: snaps)
        self.label = label
        _value = value
        self.scale = scale
        self.format = format
        self.axis = axis
        prominentTicks = Set(
            prominent.compactMap { mark in
                bounded?.bounds.contains(mark) == false ? nil : scale.nearestTick(to: mark)
            }
        )
    }

    // --- [PRESENTATION]

    public var body: some View {
        let displayed = scale.display(value)
        let handoff = wheel.pendingSnap
        return LabeledContent {
            VStack(spacing: 4) {
                ruler(displayed)
                Text(displayed, format: format)
                    .monospacedDigit()
            }
            .focusable(isEnabled)
            .focused($isFocused)
            .onNumericAdjustment(along: axis == .vertical ? .vertical : .horizontal, layoutDirection: layoutDirection) { steps in
                nudge(steps) ? .handled : .ignored
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(label)
            .accessibilityValue(Text(displayed, format: format))
            .accessibilityNumericAdjustment { _ = nudge($0) }
            .sensoryFeedback(.alignment, trigger: alignment)
            .onChange(of: value.bitPattern) { _, bits in
                if let dragSession, dragSession.expectedValue != bits { self.dragSession = nil }
            }
            .onChange(of: isEnabled) { _, enabled in
                if !enabled {
                    dragSession = nil
                    wheel = .idle
                }
            }
            .onDisappear {
                dragSession = nil
                wheel = .idle
            }
            .task(id: handoff) {
                guard let handoff else { return }
                do {
                    try await Task.sleep(for: WheelSequence<WheelPosition>.handoffDelay)
                } catch {
                    return
                }
                if wheel == handoff { wheel = .idle }
            }
        } label: {
            label.accessibilityHidden(true)
        }
    }

    private func ruler(_ displayed: Double) -> some View {
        let shape = RoundedRectangle(cornerRadius: 8)
        return Canvas { context, size in
            drawRuler(context, size: size, value: displayed)
        }
        .frame(
            minWidth: axis == .horizontal ? tickSpacing * 5 : nil,
            idealWidth: axis == .vertical ? 38 : 180,
            maxWidth: axis == .vertical ? 38 : .infinity,
            minHeight: axis == .vertical ? tickSpacing * 5 : nil,
            idealHeight: axis == .horizontal ? 34 : 160,
            maxHeight: axis == .horizontal ? 34 : 240,
        )
        .background(.quaternary, in: shape)
        .clipShape(shape)
        .overlay { shape.strokeBorder(.tint, lineWidth: isFocused ? 2 : 0) }
        .overlay { RulerPointer(axis: axis, drag: drag, scroll: scroll) }
    }

    private var direction: Double {
        axis == .horizontal && layoutDirection == .leftToRight ? 1 : -1
    }

    private func drawRuler(_ context: GraphicsContext, size: CGSize, value: Double) {
        let length = axis == .horizontal ? size.width : size.height
        let breadth = axis == .horizontal ? size.height : size.width
        let center = length / 2
        if let position = scale.coordinate(of: value), let radius = Int(exactly: min(256, ceil(center / tickSpacing))) {
            let nearest = position.rounded()
            var previous: Double?
            for slot in -radius...(radius + 1) {
                let index = nearest + Double(slot)
                guard index - nearest == Double(slot), let mark = scale.tick(at: index), mark != previous,
                    let location = scale.coordinate(of: mark)
                else { continue }
                previous = mark
                let major =
                    prominentTicks.contains(mark) || index.truncatingRemainder(dividingBy: 5) == 0
                    || (mark == scale.bounded?.bounds.upperBound && location != index)
                drawTick(context, at: center + (location - position) * direction * tickSpacing, breadth: breadth, major: major)
            }
        }
        let pointer =
            axis == .horizontal
            ? CGRect(x: center - 1, y: 3, width: 2, height: max(breadth - 6, 0))
            : CGRect(x: 3, y: center - 1, width: max(breadth - 6, 0), height: 2)
        context.fill(Path(pointer), with: .style(.tint))
    }

    private func drawTick(_ context: GraphicsContext, at distance: Double, breadth: Double, major: Bool) {
        let height = breadth * (major ? 0.55 : 0.32)
        let rect =
            axis == .horizontal
            ? CGRect(x: distance, y: (breadth - height) / 2, width: 1, height: height)
            : CGRect(x: (breadth - height) / 2, y: distance, width: height, height: 1)
        context.fill(Path(rect), with: .foreground)
    }

    // --- [ADJUSTMENT]

    @discardableResult
    private func commit(_ next: Double) -> Bool {
        let previous = scale.display(value)
        guard next != previous else { return false }
        value = next
        let updated = scale.display(value)
        guard updated != previous else { return false }
        if let oldTick = scale.nearestTick(to: previous), let newTick = scale.nearestTick(to: updated), oldTick != newTick {
            alignment &+= 1
        }
        return true
    }

    private func nudge(_ steps: Double) -> Bool {
        guard isEnabled, dragSession == nil else { return false }
        guard let next = scale.nudged(from: scale.display(value), by: steps) else { return false }
        return commit(next)
    }

    private func drag(_ input: RulerPointer.Drag) {
        switch input {
            case .began:
                isFocused = true
                dragSession = (scale.display(value), value.bitPattern)
            case .moved(let distance):
                guard var session = dragSession, session.expectedValue == value.bitPattern else {
                    dragSession = nil
                    return
                }
                let steps = -distance * direction / tickSpacing
                guard let next = scale.dragged(from: session.origin, by: steps) else { return }
                commit(next)
                session.expectedValue = value.bitPattern
                dragSession = session
            case .ended:
                dragSession = nil
        }
    }

    private func scroll(_ event: NSEvent) -> Bool {
        guard isEnabled, let sample = WheelSample(event, axis: axis) else { return false }
        if sample.startsSequence { wheel = .idle }
        let steps = -direction * (sample.isPrecise ? Double(sample.delta) / tickSpacing : Double(sample.delta))
        let fresh = WheelPosition(value: value, cursor: scale.display(value))
        let current =
            wheel.unsettledPosition.flatMap { position in
                position.value.bitPattern == fresh.value.bitPattern ? position : nil
            } ?? fresh
        guard
            let next = wheel.receiving(
                sample,
                position: current,
                advance: { position in
                    dragSession == nil ? scale.scrolled(position, by: steps, isPrecise: sample.isPrecise) : nil
                },
                settle: { position in WheelPosition(value: position.value, cursor: scale.display(position.value)) },
            )
        else { return false }
        if next.position.value.bitPattern != current.value.bitPattern {
            let committed = commit(next.position.value)
            if value.bitPattern != next.position.value.bitPattern {
                wheel = next.sequence.rejectingWrite(for: sample, committed: committed)
                return next.consumed && (!sample.startsSequence || committed)
            }
        }
        wheel = next.sequence
        return next.consumed
    }
}

private struct RulerPointer: NSViewRepresentable {
    enum Drag {
        case began
        case moved(Double)
        case ended
    }

    let axis: Axis
    let drag: @MainActor (Drag) -> Void
    let scroll: @MainActor (NSEvent) -> Bool

    func makeNSView(context _: Context) -> Receiver { Receiver() }

    func updateNSView(_ receiver: Receiver, context: Context) {
        receiver.input = context.environment.isEnabled ? self : nil
        receiver.onScroll = receiver.input?.scroll
    }

    static func dismantleNSView(_ receiver: Receiver, coordinator _: Void) {
        receiver.onScroll = nil
        receiver.input = nil
    }

    final class Receiver: WheelReceiver {
        var input: RulerPointer?
        private var downPoint: NSPoint?

        override var isFlipped: Bool { true }

        override func mouseDown(with event: NSEvent) {
            guard let input else {
                super.mouseDown(with: event)
                return
            }
            downPoint = event.locationInWindow
            input.drag(.began)
        }

        override func mouseDragged(with event: NSEvent) {
            if !moveDrag(to: event.locationInWindow) { super.mouseDragged(with: event) }
        }

        override func mouseUp(with event: NSEvent) {
            _ = moveDrag(to: event.locationInWindow)
            if !endDrag() { super.mouseUp(with: event) }
        }

        override func mouseCancelled(with event: NSEvent) {
            if !endDrag() { super.mouseCancelled(with: event) }
        }

        private func moveDrag(to location: NSPoint) -> Bool {
            guard let input, let downPoint else { return false }
            let start = convert(downPoint, from: nil)
            let point = convert(location, from: nil)
            input.drag(.moved(input.axis == .horizontal ? point.x - start.x : point.y - start.y))
            return true
        }

        private func endDrag() -> Bool {
            guard downPoint != nil else { return false }
            downPoint = nil
            input?.drag(.ended)
            return true
        }
    }
}
