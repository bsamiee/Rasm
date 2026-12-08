import Algorithms
internal import AppKit
public import Foundation
public import SwiftUI

// --- [CONSTANTS] ------------------------------------------------------------------------

private let largeAdjustmentStep = 10.0

// --- [MODELS] --------------------------------------------------------------------------

public struct SliderScale: Sendable {
    // --- [DOMAIN]

    private struct Grid: Sendable {
        let step: Double
        let lastIndex: Int

        var indices: Range<Int> { 0..<(lastIndex + 1) }
    }

    public let bounds: ClosedRange<Double>
    private let grid: Grid?

    fileprivate var step: Double? { grid?.step }
    var span: Double { bounds.upperBound - bounds.lowerBound }

    public init?(in bounds: ClosedRange<Double>, step: Double? = nil) {
        let span = bounds.upperBound - bounds.lowerBound
        guard span.isFinite, span > 0 else { return nil }
        if let step {
            let lowerResolution = bounds.lowerBound.nextUp - bounds.lowerBound
            let upperResolution = bounds.upperBound - bounds.upperBound.nextDown
            let intervals = span / step
            guard step.isFinite, step >= max(lowerResolution, upperResolution),
                intervals < 1 / Double.ulpOfOne,
                let estimated = Int(exactly: intervals.rounded(.up))
            else { return nil }
            let lastIndex = (0..<(estimated + 1)).partitioningIndex { index in
                bounds.lowerBound.addingProduct(Double(index), step) >= bounds.upperBound
            }
            grid = Grid(step: step, lastIndex: lastIndex)
        } else {
            grid = nil
        }
        self.bounds = bounds
    }

    // --- [ADJUSTMENT]

    func clamp(_ value: Double) -> Double {
        value.isNaN ? bounds.lowerBound : min(max(value, bounds.lowerBound), bounds.upperBound)
    }

    func snap(_ value: Double, moving sign: FloatingPointSign = .plus) -> Double {
        let bounded = clamp(value)
        let (lower, upper) = neighbors(around: bounded)
        return Self.nearestStop(to: bounded, lower: lower, upper: upper, moving: sign)
    }

    static func nearestStop(to value: Double, lower: Double, upper: Double, moving sign: FloatingPointSign) -> Double {
        let down = abs(value - lower)
        let up = abs(upper - value)
        return down < up || (down == up && sign == .minus) ? lower : upper
    }

    fileprivate func neighbors(around bounded: Double) -> (lower: Double, upper: Double) {
        guard let grid else { return (bounded, bounded) }
        let index = firstStop(after: bounded, in: grid, strict: false)
        let upper = stop(at: Double(index), in: grid)
        let lower = upper == bounded ? upper : stop(at: Double(index - 1), in: grid)
        return (lower, upper)
    }

    func advance(_ value: Double, steps: Double) -> Double {
        let bounded = clamp(value)
        guard steps != 0 else { return bounded }
        guard let grid else {
            let increment = max(span / 100, Double.leastNonzeroMagnitude)
            let next = clamp(bounded.addingProduct(steps, increment))
            return next == bounded ? clamp(steps > 0 ? bounded.nextUp : bounded.nextDown) : next
        }
        let increasing = steps > 0
        let index = firstStop(after: bounded, in: grid, strict: increasing)
        return stop(at: Double(increasing ? index - 1 : index) + steps, in: grid)
    }

    private func firstStop(after value: Double, in grid: Grid, strict: Bool) -> Int {
        grid.indices.partitioningIndex { index in
            let point = stop(at: Double(index), in: grid)
            return point > value || (!strict && point == value)
        }
    }

    func stop(at index: Double) -> Double? {
        guard let grid, let integer = Int(exactly: index), grid.indices.contains(integer) else { return nil }
        return stop(at: index, in: grid)
    }

    private func stop(at index: Double, in grid: Grid) -> Double {
        index >= Double(grid.lastIndex) ? bounds.upperBound : clamp(bounds.lowerBound.addingProduct(index, grid.step))
    }

    // --- [POSITION]

    fileprivate var displayTicks: [Double] {
        guard let grid, grid.indices.count <= 25 else { return [] }
        return Array(grid.indices.lazy.map { stop(at: Double($0), in: grid) }.uniqued())
    }

    func fraction(_ value: Double) -> Double {
        (clamp(value) - bounds.lowerBound) / span
    }

    func value(at fraction: Double) -> Double {
        if fraction >= 1 { return bounds.upperBound }
        return clamp(bounds.lowerBound.addingProduct(max(fraction, 0), span))
    }
}

// --- [OPERATIONS] -----------------------------------------------------------------------

extension View {
    @MainActor
    func onNumericAdjustment(
        along axes: Axis.Set,
        layoutDirection: LayoutDirection,
        adjust: @escaping (Double) -> KeyPress.Result,
    ) -> some View {
        let rightward = layoutDirection == .leftToRight
        let forward: KeyEquivalent = rightward ? .rightArrow : .leftArrow
        let backward: KeyEquivalent = rightward ? .leftArrow : .rightArrow
        let keys: Set<KeyEquivalent> =
            switch axes {
                case .horizontal: [forward, backward]
                case .vertical: [.upArrow, .downArrow]
                default: [forward, backward, .upArrow, .downArrow]
            }
        return onKeyPress(keys: keys, phases: [.down, .repeat]) { press in
            guard press.modifiers.isDisjoint(with: [.control, .command, .option]) else { return .ignored }
            let steps = press.modifiers.contains(.shift) ? largeAdjustmentStep : 1
            return adjust(press.key == forward || press.key == .upArrow ? steps : -steps)
        }
    }

    @MainActor
    func accessibilityNumericAdjustment(_ adjust: @escaping (Double) -> Void) -> some View {
        accessibilityAdjustableAction { direction in
            switch direction {
                case .increment: adjust(1)
                case .decrement: adjust(-1)
                @unknown default: break
            }
        }
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

public struct EditableSlider<Format: ParseableFormatStyle>: View where Format.FormatInput == Double, Format.FormatOutput == String {
    // --- [CONFIGURATION]

    private let label: Text
    private let scale: SliderScale
    private let format: Format
    private let axis: Axis
    private let reversed: Bool
    private let allowsTrackClicks: Bool
    private let showsTicks: Bool
    private let onEditingChanged: (Bool) -> Void
    @Binding private var value: Double
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.layoutDirection) private var layoutDirection
    @Environment(\.locale) private var locale

    public init(
        _ label: Text,
        value: Binding<Double>,
        scale: SliderScale,
        format: Format,
        axis: Axis = .horizontal,
        reversed: Bool = false,
        allowsTrackClicks: Bool = true,
        showsTicks: Bool = false,
        onEditingChanged: @escaping (Bool) -> Void = { _ in },
    ) {
        self.label = label
        _value = value
        self.scale = scale
        self.format = format
        self.axis = axis
        self.reversed = reversed
        self.allowsTrackClicks = allowsTrackClicks
        self.showsTicks = showsTicks
        self.onEditingChanged = onEditingChanged
    }

    // --- [PRESENTATION]

    public var body: some View {
        HStack {
            track
            TextField(value: fieldValue, format: format) {
                label
            }
            .labelsHidden()
            .monospacedDigit()
            .multilineTextAlignment(.trailing)
            .frame(idealWidth: 68, maxWidth: 100)
            .onNumericAdjustment(along: .vertical, layoutDirection: layoutDirection, adjust: nudge)
            .accessibilityNumericAdjustment { _ = nudge($0) }
        }
    }

    @ViewBuilder private var track: some View {
        let minimum = Text(scale.bounds.lowerBound, format: format)
        let maximum = Text(scale.bounds.upperBound, format: format)
        let ticks = showsTicks ? scale.displayTicks : []
        if axis == .horizontal, !reversed, allowsTrackClicks {
            Slider(
                value: Binding(get: { scale.clamp(value) }, set: { value = scale.snap($0) }),
                in: scale.bounds,
                label: { label },
                minimumValueLabel: { minimum },
                maximumValueLabel: { maximum },
                ticks: {
                    SliderTickContentForEach(ticks, id: \.self) { mark in SliderTick(mark) { Text(mark, format: format) } }
                },
                onEditingChanged: onEditingChanged,
            )
            .onKeyPress(keys: [.home, .end]) { press in
                guard isEnabled, press.modifiers.isDisjoint(with: [.shift, .control, .command, .option]) else { return .ignored }
                value = press.key == .home ? scale.bounds.lowerBound : scale.bounds.upperBound
                return .handled
            }
            .onNumericAdjustment(along: [.horizontal, .vertical], layoutDirection: layoutDirection, adjust: nudge)
            .accessibilityNumericAdjustment { _ = nudge($0) }
        } else {
            let vertical = axis == .vertical
            let layout = vertical ? AnyLayout(VStackLayout()) : AnyLayout(HStackLayout())
            let minimumFirst = vertical == reversed
            LabeledContent {
                layout {
                    (minimumFirst ? minimum : maximum).accessibilityHidden(true)
                    SliderTrack(
                        axis: axis,
                        reversed: reversed != (!vertical && layoutDirection == .rightToLeft),
                        scale: scale,
                        value: $value,
                        allowsTrackClicks: allowsTrackClicks,
                        ticks: ticks,
                        format: format.locale(locale).format,
                        onEditingChanged: onEditingChanged,
                    )
                    .accessibilityLabel(label)
                    (minimumFirst ? maximum : minimum).accessibilityHidden(true)
                }
            } label: {
                label
            }
        }
    }

    // --- [ADJUSTMENT]

    private var fieldValue: Binding<Double> {
        Binding(
            get: { scale.clamp(value) },
            set: { newValue in
                if newValue.isFinite { value = scale.clamp(newValue) }
            },
        )
    }

    private func nudge(_ steps: Double) -> KeyPress.Result {
        guard isEnabled else { return .ignored }
        value = scale.advance(value, steps: steps)
        return .handled
    }
}

private struct SliderTrack: NSViewRepresentable {
    // --- [CONFIGURATION]

    let axis: Axis
    let reversed: Bool
    let scale: SliderScale
    let value: Binding<Double>
    let allowsTrackClicks: Bool
    let ticks: [Double]
    let format: (Double) -> String
    let onEditingChanged: (Bool) -> Void

    // --- [HOST]

    func makeNSView(context _: Context) -> Control {
        let control = Control(frame: .zero)
        control.cell = TickCell()
        control.minValue = 0
        control.maxValue = 1
        control.isContinuous = true
        control.target = control
        control.action = #selector(Control.trackChanged)
        control.userInterfaceLayoutDirection = .leftToRight
        return control
    }

    func updateNSView(_ control: Control, context: Context) {
        control.track = self
        control.isEnabled = context.environment.isEnabled
        control.isVertical = axis == .vertical
        control.neutralValue = reversed ? control.maxValue : control.minValue
        let uniform = scale.step.map { scale.span / $0 == Double(ticks.count - 1) } ?? false
        if let cell = control.cell as? TickCell {
            let positions = uniform ? [] : ticks.map { tick in project(scale.fraction(tick)) }
            if positions != cell.positions {
                cell.positions = positions
                control.needsDisplay = true
            }
            control.numberOfTickMarks = positions.isEmpty ? ticks.count : 2
        }
        control.syncValue()
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: Control, context _: Context) -> CGSize? {
        let ideal = nsView.fittingSize
        let offered = axis == .vertical ? proposal.height : proposal.width
        guard let offered, offered.isFinite else { return ideal }
        return axis == .vertical
            ? CGSize(width: ideal.width, height: max(offered, ideal.height))
            : CGSize(width: max(offered, ideal.width), height: ideal.height)
    }

    static func dismantleNSView(_ nsView: Control, coordinator _: ()) {
        nsView.track = nil
    }

    private func project(_ fraction: Double) -> Double {
        reversed ? 1 - fraction : fraction
    }

    // --- [TICKS]

    private final class TickCell: NSSliderCell {
        var positions: [Double] = []

        override func drawTickMarks() {
            guard !positions.isEmpty else {
                super.drawTickMarks()
                return
            }
            let first = rectOfTickMark(at: 0)
            let last = rectOfTickMark(at: 1)
            let radius = min(first.width, first.height) / 2
            let marks = NSBezierPath()
            for fraction in positions {
                let frame = first.offsetBy(dx: (last.minX - first.minX) * fraction, dy: (last.minY - first.minY) * fraction)
                marks.appendRoundedRect(frame, xRadius: radius, yRadius: radius)
            }
            (isEnabled ? NSColor.secondaryLabelColor : NSColor.disabledControlTextColor).setFill()
            marks.fill()
        }
    }

    // --- [CONTROL]

    final class Control: NSSlider {
        // --- [SELECTION]

        var track: SliderTrack?

        func syncValue() {
            guard let track else { return }
            let replacement = track.project(track.scale.fraction(track.value.wrappedValue))
            if doubleValue != replacement { doubleValue = replacement }
        }

        @discardableResult
        private func select(_ value: Double, announce: Bool = true) -> Bool {
            guard isEnabled, let track else { return false }
            let previous = track.value.wrappedValue
            if previous != value { track.value.wrappedValue = value }
            syncValue()
            let changed = track.scale.clamp(track.value.wrappedValue) != track.scale.clamp(previous)
            if changed, announce { unsafe NSAccessibility.post(element: self, notification: .valueChanged) }
            return changed
        }

        @discardableResult
        private func nudge(_ steps: Double) -> Bool {
            guard isEnabled, let track else { return false }
            return select(track.scale.advance(track.value.wrappedValue, steps: steps))
        }

        // --- [INPUT]

        override func mouseDown(with event: NSEvent) {
            guard isEnabled, let track else { return }
            let point = convert(event.locationInWindow, from: nil)
            let knob = (cell as? NSSliderCell)?.knobRect(flipped: isFlipped)
            guard track.allowsTrackClicks || knob?.contains(point) == true else { return }
            let onEditingChanged = track.onEditingChanged
            onEditingChanged(true)
            defer { onEditingChanged(false) }
            guard isEnabled, self.track != nil else { return }
            syncValue()
            super.mouseDown(with: event)
            syncValue()
        }

        @objc func trackChanged() {
            guard let track else { return }
            let fraction = track.project(doubleValue)
            select(track.scale.snap(track.scale.value(at: fraction)), announce: false)
        }

        override func keyDown(with event: NSEvent) {
            let modifiers = event.modifierFlags.intersection([.shift, .control, .command, .option])
            guard isEnabled, let track, modifiers.isSubset(of: .shift) else {
                super.keyDown(with: event)
                return
            }
            let forward = track.reversed ? -1.0 : 1
            let horizontal = track.axis == .horizontal ? forward : 1
            let vertical = track.axis == .vertical ? forward : 1
            let amount = modifiers.contains(.shift) ? largeAdjustmentStep : 1
            switch event.specialKey {
                case .home: select(track.scale.bounds.lowerBound)
                case .end: select(track.scale.bounds.upperBound)
                case .rightArrow: nudge(horizontal * amount)
                case .leftArrow: nudge(-horizontal * amount)
                case .upArrow: nudge(vertical * amount)
                case .downArrow: nudge(-vertical * amount)
                default: super.keyDown(with: event)
            }
        }

        // --- [ACCESSIBILITY]

        override func accessibilityValue() -> Any? {
            guard let track else { return super.accessibilityValue() }
            return NSNumber(value: track.scale.clamp(track.value.wrappedValue))
        }

        override func accessibilityValueDescription() -> String? {
            guard let track else { return super.accessibilityValueDescription() }
            return track.format(track.scale.clamp(track.value.wrappedValue))
        }

        override func accessibilityMinValue() -> Any? {
            track.map { track in NSNumber(value: track.scale.bounds.lowerBound) }
        }

        override func accessibilityMaxValue() -> Any? {
            track.map { track in NSNumber(value: track.scale.bounds.upperBound) }
        }

        override func setAccessibilityValue(_ accessibilityValue: Any?) {
            guard let track, let proposed = (accessibilityValue as? NSNumber)?.doubleValue, proposed.isFinite else { return }
            select(track.scale.snap(proposed))
        }

        override func accessibilityPerformIncrement() -> Bool { nudge(1) }

        override func accessibilityPerformDecrement() -> Bool { nudge(-1) }
    }
}

public struct RangeSlider: View {
    // --- [CONFIGURATION]

    private enum Endpoint: CaseIterable, Hashable {
        case lower
        case upper

        var label: Text {
            switch self {
                case .lower: Text("Lower bound", bundle: .module)
                case .upper: Text("Upper bound", bundle: .module)
            }
        }

        var bound: KeyPath<ClosedRange<Double>, Double> {
            switch self {
                case .lower: \.lowerBound
                case .upper: \.upperBound
            }
        }
    }

    private struct Grip {
        var endpoint: Endpoint?
        var fraction: Double
        var pointerX: CGFloat
        var expectedRange: ClosedRange<Double>
    }

    private enum Drag {
        case tracking(Grip)
        case invalidated
    }

    private let label: Text
    private let scale: SliderScale
    private let minimumDistance: Double
    @Binding private var value: ClosedRange<Double>
    @Environment(\.layoutDirection) private var layoutDirection
    @Environment(\.isEnabled) private var isEnabled
    @FocusState private var focused: Endpoint?
    @State private var dragging: Drag?
    @GestureState private var gestureActive = false
    @ScaledMetric(relativeTo: .body) private var knobDiameter = 16.0

    public init?(
        _ label: Text,
        value: Binding<ClosedRange<Double>>,
        scale: SliderScale,
        minimumDistance: Double = 0,
    ) {
        guard minimumDistance.isFinite, (0...scale.span).contains(minimumDistance) else { return nil }
        self.label = label
        _value = value
        self.scale = scale
        self.minimumDistance = minimumDistance
    }

    // --- [PRESENTATION]

    public var body: some View {
        let displayed = normalized(value)
        VStack(alignment: .leading, spacing: 4) {
            label
                .accessibilityHidden(true)
            GeometryReader { frame in
                let width = max(0, frame.size.width - knobDiameter)
                let middle = frame.size.height / 2
                let track = CGRect(x: knobDiameter / 2, y: 0, width: width, height: frame.size.height)
                let lower = position(displayed.lowerBound, in: track)
                let upper = position(displayed.upperBound, in: track)
                ZStack(alignment: .topLeading) {
                    Capsule().fill(.quaternary)
                        .frame(width: width, height: 4)
                        .position(x: frame.size.width / 2, y: middle)
                        .accessibilityHidden(true)
                    Capsule().fill(.tint)
                        .frame(width: abs(upper - lower), height: 4)
                        .position(x: (upper + lower) / 2, y: middle)
                        .accessibilityHidden(true)
                    ForEach(Endpoint.allCases, id: \.self) { endpoint in
                        knob(endpoint, in: displayed)
                            .position(x: endpoint == .lower ? lower : upper, y: middle)
                    }
                }
                .contentShape(.rect)
                .gesture(drag(in: frame), isEnabled: isEnabled)
                .environment(\.layoutDirection, .leftToRight)
            }
            .frame(minWidth: knobDiameter * 3, minHeight: knobDiameter + 10, maxHeight: knobDiameter + 10)
        }
        .opacity(isEnabled ? 1 : 0.5)
        .onChange(of: gestureActive) { _, active in
            if !active { dragging = nil }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(label)
    }

    private func knob(_ endpoint: Endpoint, in range: ClosedRange<Double>) -> some View {
        let binding = Binding(
            get: { normalized(value)[keyPath: endpoint.bound] },
            set: { set($0, endpoint: endpoint, replacing: value) },
        )
        let feasible = feasibleBounds(for: endpoint, in: range)
        let current = range[keyPath: endpoint.bound]
        let enabledBounds = min(feasible.lowerBound, current)...max(feasible.upperBound, current)
        let held: Endpoint? = if case .tracking(let grip) = dragging { grip.endpoint } else { nil }
        let active = focused == endpoint || held == endpoint
        return Circle()
            .fill(.background)
            .strokeBorder(.tint, lineWidth: active ? 3 : 1.5)
            .frame(width: knobDiameter, height: knobDiameter)
            .focusable(isEnabled, interactions: .edit)
            .focused($focused, equals: endpoint)
            .zIndex(active ? 1 : 0)
            .onNumericAdjustment(along: [.horizontal, .vertical], layoutDirection: layoutDirection) { steps in
                nudge(endpoint, by: steps)
                return .handled
            }
            .onKeyPress(keys: [.home, .end], phases: [.down, .repeat]) { press in
                guard press.modifiers.isDisjoint(with: [.control, .command, .option]) else { return .ignored }
                set(press.key == .home ? scale.bounds.lowerBound : scale.bounds.upperBound, endpoint: endpoint, replacing: value)
                return .handled
            }
            .accessibilityRepresentation {
                Slider(value: binding, in: scale.bounds, enabledBounds: enabledBounds) { endpoint.label }
                    .accessibilityNumericAdjustment { nudge(endpoint, by: $0) }
            }
    }

    private func position(_ value: Double, in track: CGRect) -> CGFloat {
        let fraction = scale.fraction(value)
        return track.minX + track.width * (layoutDirection == .leftToRight ? fraction : 1 - fraction)
    }

    // --- [ADJUSTMENT]

    private func nudge(_ endpoint: Endpoint, by steps: Double) {
        let current = value
        let displayed = normalized(current)[keyPath: endpoint.bound]
        set(scale.advance(displayed, steps: steps), endpoint: endpoint, replacing: current)
    }

    private func normalized(_ range: ClosedRange<Double>) -> ClosedRange<Double> {
        let lower = min(scale.clamp(range.lowerBound), limit(.lower, opposite: scale.bounds.upperBound))
        let upper = max(scale.clamp(range.upperBound), limit(.upper, opposite: lower))
        return lower...upper
    }

    private func limit(_ endpoint: Endpoint, opposite: Double) -> Double {
        switch endpoint {
            case .lower:
                let bound = opposite - minimumDistance
                return scale.clamp(opposite - bound < minimumDistance ? bound.nextDown : bound)
            case .upper:
                let bound = opposite + minimumDistance
                return scale.clamp(bound - opposite < minimumDistance ? bound.nextUp : bound)
        }
    }

    private func feasibleBounds(for endpoint: Endpoint, in range: ClosedRange<Double>) -> ClosedRange<Double> {
        switch endpoint {
            case .lower:
                scale.bounds.lowerBound...scale.neighbors(around: limit(.lower, opposite: range.upperBound)).lower
            case .upper:
                scale.neighbors(around: limit(.upper, opposite: range.lowerBound)).upper...scale.bounds.upperBound
        }
    }

    private func set(_ proposed: Double, endpoint: Endpoint, replacing bound: ClosedRange<Double>) {
        guard isEnabled else { return }
        let range = normalized(bound)
        let feasible = feasibleBounds(for: endpoint, in: range)
        let snapped = scale.snap(proposed)
        let next = min(max(snapped, feasible.lowerBound), feasible.upperBound)
        let current = range[keyPath: endpoint.bound]
        guard proposed <= current || next >= current, proposed >= current || next <= current else { return }
        let nextRange =
            switch endpoint {
                case .lower: next...range.upperBound
                case .upper: range.lowerBound...next
            }
        if nextRange != bound { value = nextRange }
    }

    // --- [DRAG]

    private func drag(in geometry: GeometryProxy) -> some Gesture {
        let bounds = geometry.frame(in: .global)
        let thumb = CGSize(
            width: knobDiameter * (bounds.width / geometry.size.width),
            height: knobDiameter * (bounds.height / geometry.size.height),
        )
        let track = bounds.insetBy(dx: thumb.width / 2, dy: 0)
        return DragGesture(minimumDistance: 0, coordinateSpace: .global)
            .updating($gestureActive) { _, active, _ in active = true }
            .onChanged { sampleDrag($0, in: track, thumb: thumb, ended: false) }
            .onEnded { sampleDrag($0, in: track, thumb: thumb, ended: true) }
    }

    private func sampleDrag(_ gesture: DragGesture.Value, in track: CGRect, thumb: CGSize, ended: Bool) {
        let session = dragging
        if ended { dragging = nil }
        guard isEnabled, !track.isEmpty, track.width.isFinite else { return }
        let current = value
        let previous: Grip?
        switch session {
            case nil where !ended: previous = nil
            case .tracking(let grip) where grip.expectedRange == current: previous = grip
            case .tracking where !ended:
                dragging = .invalidated
                return
            default: return
        }
        var active = previous ?? beginDrag(at: gesture.startLocation, in: track, thumb: thumb, range: current)
        let movement = (gesture.location.x - active.pointerX) / track.width
        guard previous == nil || movement != 0 else { return }
        let change = layoutDirection == .leftToRight ? movement : -movement
        if active.endpoint == nil, change != 0 {
            active.endpoint = change > 0 ? .upper : .lower
        }
        active.fraction += change
        active.pointerX = gesture.location.x
        if let endpoint = active.endpoint, change != 0 {
            set(scale.value(at: active.fraction), endpoint: endpoint, replacing: current)
        }
        if !ended {
            active.expectedRange = value
            dragging = .tracking(active)
        }
        if let endpoint = active.endpoint, previous?.endpoint != endpoint { focused = endpoint }
    }

    private func beginDrag(at start: CGPoint, in track: CGRect, thumb: CGSize, range: ClosedRange<Double>) -> Grip {
        let displayed = normalized(range)
        let lower = position(displayed.lowerBound, in: track)
        let upper = position(displayed.upperBound, in: track)
        let nearest: Endpoint = abs(lower - start.x) <= abs(upper - start.x) ? .lower : .upper
        let center = nearest == .lower ? lower : upper
        let outline = CGRect(x: center - thumb.width / 2, y: track.midY - thumb.height / 2, width: thumb.width, height: thumb.height)
        let grabsThumb = Path(ellipseIn: outline).contains(start)
        let endpoint: Endpoint? =
            if displayed.lowerBound != displayed.upperBound { nearest } else if grabsThumb || start.x == center {
                nil
            } else {
                (start.x > center) == (layoutDirection == .leftToRight) ? .upper : .lower
            }
        return Grip(
            endpoint: endpoint,
            fraction: scale.fraction(displayed[keyPath: (endpoint ?? nearest).bound]),
            pointerX: grabsThumb ? start.x : center,
            expectedRange: range,
        )
    }
}
