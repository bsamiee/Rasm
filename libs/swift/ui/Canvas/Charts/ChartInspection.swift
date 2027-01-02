internal import Algorithms
public import Charts
internal import Desktop
public import Foundation
internal import Interface
internal import MemberwiseInit
internal import Observation
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

public protocol ChartReadings {
    associatedtype Positions: BidirectionalCollection where Positions.Element: Hashable

    var axes: Axis.Set { get }
    var positions: Positions { get }

    func position(at point: CGPoint, in proxy: ChartProxy) -> Positions.Element?
    func coordinate(of position: Positions.Element, in proxy: ChartProxy) -> CGFloat?
    func reading(of position: Positions.Element, in locale: Locale) -> ChartReading?
    func adjacent(to position: Positions.Element, direction: AccessibilityAdjustmentDirection) -> Positions.Element?
    func neighbor(of position: Positions.Element, toward direction: MoveCommandDirection) -> Positions.Element?
    func marks(of position: Positions.Element, in proxy: ChartProxy) -> [(coordinate: CGFloat, style: AnyShapeStyle)]
}

extension ChartReadings {
    public var axes: Axis.Set { .horizontal }

    public func adjacent(to position: Positions.Element, direction: AccessibilityAdjustmentDirection) -> Positions.Element? { adjacent(to: position, direction: direction) { _ in nil } }

    private func adjacent(to position: Positions.Element, direction: AccessibilityAdjustmentDirection, between: (Positions) -> Positions.Element?) -> Positions.Element? {
        let stops = positions
        switch (stops.firstIndex(of: position), direction) {
        case (let index?, .increment): return stops[index...].dropFirst().first
        case (let index?, .decrement): return stops[..<index].last
        case (nil, _): return between(stops)
        @unknown default: return nil
        }
    }

    public func neighbor(of position: Positions.Element, toward direction: MoveCommandDirection) -> Positions.Element? {
        switch direction {
        case .left, .up: adjacent(to: position, direction: .decrement)
        case .right, .down: adjacent(to: position, direction: .increment)
        @unknown default: nil
        }
    }

    public func marks(of _: Positions.Element, in _: ChartProxy) -> [(coordinate: CGFloat, style: AnyShapeStyle)] { [] }
}

extension ChartReadings where Positions.Element: Comparable & Numeric {
    public func adjacent(to position: Positions.Element, direction: AccessibilityAdjustmentDirection) -> Positions.Element? {
        adjacent(to: position, direction: direction) { stops in stops.adjacentPairs().first { left, right in (left < position) != (right < position) }.map { direction == .increment ? $0.1 : $0.0 } }
    }
}

public struct SampledChartReadings<Sample>: ChartReadings, ~Sendable {
    private let samples: [Sample]
    private let position: KeyPath<Sample, Double>
    private let axis: Axis
    private let series: [(value: KeyPath<Sample, Double>, style: AnyShapeStyle)]
    private let read: (Sample, Locale) -> ChartReading

    public init(
        _ sorted: [Sample], position: KeyPath<Sample, Double>, along axis: Axis = .horizontal, series: [(value: KeyPath<Sample, Double>, style: AnyShapeStyle)] = [],
        reading: @escaping (Sample, Locale) -> ChartReading
    ) { (samples, self.position, self.axis, self.series, read) = (sorted, position, axis, series, reading) }

    public var axes: Axis.Set { axis.dimensions.axes }
    public var positions: Range<Int> { samples.indices }

    public func nearest(to value: Double, preferUpperOnTie: Bool = false) -> Int? { nearest(to: value, preferUpperOnTie: preferUpperOnTie) { abs($0 - value) } }

    private func nearest(to value: Double, preferUpperOnTie: Bool, distance: (Double) -> Double?) -> Int? {
        let upper = samples.partitioningIndex { $0[keyPath: position] >= value }
        func separation(_ index: Int) -> Double? { positions.contains(index) ? distance(samples[index][keyPath: position]) : nil }
        return switch (value.isFinite, separation(upper - 1), separation(upper)) {
        case (true, let a?, let b?): a < b || a == b && !preferUpperOnTie ? upper - 1 : upper
        case (true, .some, nil): upper - 1
        case (true, nil, .some): upper
        default: nil
        }
    }

    public func position(at point: CGPoint, in proxy: ChartProxy) -> Int? {
        let coordinate = axis == .horizontal ? point.x : point.y
        return proxy.value(at: coordinate, on: axis, as: Double.self).flatMap { input in
            nearest(to: input, preferUpperOnTie: false) { value in proxy.coordinate(of: value, on: axis).map { Double(abs($0 - coordinate)) } }
        }
    }

    public func coordinate(of index: Int, in proxy: ChartProxy) -> CGFloat? { positions.contains(index) ? proxy.coordinate(of: samples[index][keyPath: position], on: axis) : nil }

    public func marks(of index: Int, in proxy: ChartProxy) -> [(coordinate: CGFloat, style: AnyShapeStyle)] {
        let cross: Axis = axis.dimensions.cross
        return positions.contains(index) ? series.compactMap { value, style in proxy.coordinate(of: samples[index][keyPath: value], on: cross).map { ($0, style) } } : []
    }

    public func reading(of position: Int, in locale: Locale) -> ChartReading? { positions.contains(position) ? read(samples[position], locale) : nil }
}

public struct ChartDimension<Value: Sendable>: Sendable {
    public let title: LocalizedStringResource
    public var span: ClosedRange<Double>?
    let text: (@Sendable (Value, Locale) -> String)?

    public init(_ title: LocalizedStringResource, span: ClosedRange<Double>? = nil, text: (@Sendable (Value, Locale) -> String)? = nil) { (self.title, self.span, self.text) = (title, span, text) }

    public init<Format: FormatStyle & Sendable>(_ title: LocalizedStringResource, span: ClosedRange<Double>? = nil, format: Format) where Format.FormatInput == Value, Format.FormatOutput == String {
        self.init(title, span: span) { value, locale in format.locale(locale).format(value) }
    }

    func axisLabel(in locale: Locale) -> ((AxisValue) -> String?)? where Value: Plottable { text.map { text in { tick in tick.as(Value.self).map { value in text(value, locale) } } } }
}

@MemberwiseInit(.public) public struct ChartReading: Equatable, Sendable {
    @MemberwiseInit(.public) public struct Entry: Equatable, Sendable {
        @Init(default: nil) public let name: String?
        public let text: String
    }

    public let heading: String
    public let entries: [Entry]

    func spoken(in locale: Locale) -> String { entries.reduce(heading) { spoken, entry in LocalizedStringResource("\(spoken); \(entry.line(in: locale))", bundle: .module).resolved(in: locale) } }
}

extension ChartReading.Entry { func line(in locale: Locale) -> String { name.map { name in LocalizedStringResource("\(name): \(text)", bundle: .module).resolved(in: locale) } ?? text } }

struct ChartPlotFrames: Equatable, Sendable {
    let plot: CGRect
    let container: CGRect
}

extension ChartPlotFrames {
    init?(_ proxy: ChartProxy, in geometry: GeometryProxy) {
        func rect(_ anchor: Anchor<CGRect>) -> CGRect? {
            let frame = geometry[anchor]
            return frame.isFiniteNonEmpty ? frame : nil
        }
        let frames = proxy.plotFrame.flatMap(rect).flatMap { plot in proxy.plotContainerFrame.flatMap(rect).map { (plot: plot, container: plot.intersection($0)) } }
        switch frames {
        case (let plot, let container)? where !container.isEmpty: (self.plot, self.container) = (plot, container)
        default: return nil
        }
    }

    var visible: CGRect { CGRect(origin: plotPoint(at: container.origin), size: container.size) }

    func plotPoint(at location: CGPoint) -> CGPoint { CGPoint(x: location.x - plot.minX, y: location.y - plot.minY) }
    func location(of point: CGPoint) -> CGPoint { CGPoint(x: plot.minX + point.x, y: plot.minY + point.y) }

    func interval(on axis: Axis) -> ClosedRange<CGFloat> {
        let rect = visible
        return axis == .horizontal ? rect.minX...rect.maxX : rect.minY...rect.maxY
    }

    func includes(_ point: CGPoint) -> Bool { point.x >= container.minX && point.x <= container.maxX && point.y >= container.minY && point.y <= container.maxY }

    func anchor(_ coordinate: CGFloat, on axis: Axis, inset: CGFloat = 0, at edge: Edge? = nil, direction: LayoutDirection = .leftToRight) -> CGPoint {
        let side = edge?.physical(in: direction)
        return switch side {
        case .top, .bottom: CGPoint(x: plot.minX + coordinate, y: side == .top ? container.minY + inset : container.maxY - inset)
        case .leading, .trailing: CGPoint(x: side == .leading ? container.minX + inset : container.maxX - inset, y: plot.minY + coordinate)
        case nil: axis == .horizontal ? CGPoint(x: plot.minX + coordinate, y: container.midY) : CGPoint(x: container.midX, y: plot.minY + coordinate)
        }
    }
}

@MainActor @Observable private final class ChartPointer<Position> {
    let domains = ChartDomains()
    var location: CGPoint?

    @ObservationIgnored var frames: ChartPlotFrames?
    @ObservationIgnored var position: Position?
    @ObservationIgnored var reversed: Axis.Set = []
}

private struct ChartInspection<Readings: ChartReadings, Overlay: View>: ViewModifier {
    @Environment(\.chartDomains) private var inherited
    @Environment(\.chartStyle.inspection) private var style
    @Environment(\.appearsActive) private var appearsActive
    @Environment(\.hairlineWidth) private var hairline
    @Environment(\.layoutDirection) private var layoutDirection
    @Environment(\.theme) private var theme
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.locale) private var locale
    @Environment(\.suppressesPointerHover) private var suppressesPointerHover

    @Namespace private var space
    @FocusState private var focused: Bool

    @State private var pointer = ChartPointer<Readings.Positions.Element>()
    @State private var pinned: Readings.Positions.Element?

    let readings: Readings
    let selection: Binding<Readings.Positions.Element?>?
    var pinsOnTap = true
    var showsCallout = true
    var regions: @MainActor (CGRect, CGRect) -> [CGRect] = { _, _ in [] }
    let overlay: @MainActor (Readings.Positions.Element?, Readings.Positions.Element?, ChartProxy, ChartPlotFrames?) -> Overlay

    private var selected: Binding<Readings.Positions.Element?> { selection ?? $pinned }
    private var pin: (position: Readings.Positions.Element, reading: ChartReading)? { selected.wrappedValue.flatMap { position in readings.reading(of: position, in: locale).map { (position, $0) } } }
    private var canHover: Bool { style.showsHover && appearsActive && isEnabled && !suppressesPointerHover }
    private var domains: ChartDomains { inherited ?? pointer.domains }
    private var canInspect: Bool { isEnabled && !domains.isEditing }
    private var hasFocus: Bool { focused || domains.targets?.isFocused == true }

    func body(content: Content) -> some View {
        let pin = pin
        let spoken = pin?.reading.spoken(in: locale)
        let isTappable = pinsOnTap && style.pinsOnTap && isEnabled
        content.environment(\.chartDomains, domains).chartGesture { proxy in
            isTappable
                ? SpatialTapGesture().onEnded { tap in
                    let position = pointer.frames.flatMap { frames in
                        let location = frames.location(of: tap.location)
                        return frames.includes(location) && domains.targets?.path.contains(location) != true ? readings.position(at: tap.location, in: proxy) : nil
                    }
                    select(position, toggling: true)
                } : nil
        }.chartOverlay { proxy in GeometryReader { geometry in drawing(on: proxy, in: ChartPlotFrames(proxy, in: geometry), pin: pin) } }.onContinuousHover(coordinateSpace: .named(space)) { phase in
            pointer.location =
                switch phase {
                case .active(let location): canHover ? location : nil
                case .ended: nil
                }
        }.coordinateSpace(.named(space)).onChange(of: canHover) { (pointer.location, pointer.position) = (nil, nil) }.onDisappear {
            (pointer.location, pointer.position, pointer.frames, pointer.reversed) = (nil, nil, nil, [])
        }.focusable(isEnabled, interactions: .edit).focused($focused).accessibilityValue(Text(verbatim: spoken ?? ""), isEnabled: spoken != nil).onFieldKey(
            KeyEquivalent.arrows.union([.home, .end, .escape]), perform: move
        ).accessibilityAdjustableAction { direction in step(forward: direction == .increment) { readings.adjacent(to: $0, direction: direction) } }.escapeAction(
            hasFocus && canInspect && pin != nil ? clear : nil)
    }

    private func select(_ position: Readings.Positions.Element?, toggling: Bool = false) {
        switch position {
        case let next? where canInspect && pointer.frames != nil:
            focused = toggling || focused
            selected.commit(toggling && next == selected.wrappedValue ? nil : next)
        case .some, nil: ()
        }
    }

    private func clear() -> Bool {
        switch pin {
        case .some where hasFocus && canInspect:
            selected.wrappedValue = nil
            return selected.wrappedValue == nil
        default: return false
        }
    }

    private func move(_ press: KeyPress) -> Bool {
        let key = canInspect && pointer.frames != nil && press.heldModifiers.isEmpty ? press.key : nil
        let command = focused && domains.targets?.isFocused != true ? key : nil
        switch (key, command, command?.edge(in: .leftToRight)) {
        case (.escape, _, _): return clear()
        case (_, .home, _): select(readings.positions.first)
        case (_, .end, _): select(readings.positions.last)
        case (_, _, let edge?) where readings.axes.contains(edge.isHorizontal ? .horizontal : .vertical):
            let axis: Axis.Set = edge.isHorizontal ? .horizontal : .vertical
            let forward = (edge == .trailing || edge == .bottom) != pointer.reversed.contains(axis)
            let direction: MoveCommandDirection = edge.isHorizontal ? (forward ? .right : .left) : (forward ? .down : .up)
            step(forward: forward) { readings.neighbor(of: $0, toward: direction) }
        default: return false
        }
        return true
    }

    private func step(forward: Bool, next: (Readings.Positions.Element) -> Readings.Positions.Element?) {
        let current = pin?.position ?? pointer.position
        select(current.map(next) ?? (forward ? readings.positions.first : readings.positions.last))
    }

    // --- [OVERLAY] ---------------------------------------------------------------------

    private func drawing(on proxy: ChartProxy, in frames: ChartPlotFrames?, pin: (position: Readings.Positions.Element, reading: ChartReading)?) -> some View {
        let covered = domains.isEditing || pointer.location.flatMap { domains.targets?.path.contains($0) } == true
        let hovered = (canHover && !covered ? frames : nil).flatMap { frames in
            pointer.location.flatMap { point in
                let inside = frames.includes(point) || regions(frames.plot, frames.container).contains { $0.contains(point) }
                return inside ? readings.position(at: frames.plotPoint(at: point), in: proxy) : nil
            }
        }
        return ZStack {
            overlay(hovered, pin?.position, proxy, frames)
            if showsCallout, style.showsCallout, isEnabled, !covered, let frames, let position = pin?.position ?? hovered {
                callout(for: position, reading: pin?.reading, on: proxy, in: frames).allowsHitTesting(false).accessibilityHidden(true)
            }
        }.frame(maxWidth: .infinity, maxHeight: .infinity).onChange(of: frames, initial: true) { pointer.frames = frames }.onChange(of: hovered, initial: true) { pointer.position = hovered }.onChange(
            of: reversed(in: proxy), initial: true
        ) { _, value in pointer.reversed = value }
    }

    private var isHorizontal: Bool { readings.axes.contains(.horizontal) }

    private func reversed(in proxy: ChartProxy) -> Axis.Set {
        let ends = [readings.positions.first, readings.positions.last].compactMap { $0.flatMap { readings.coordinate(of: $0, in: proxy) } }
        let isReversed = ends.count == 2 && ends[0] != ends[1] ? ends[0] > ends[1] : layoutDirection == .rightToLeft && isHorizontal
        return isReversed ? (isHorizontal ? .horizontal : .vertical) : []
    }

    @ContentBuilder private func callout(for position: Readings.Positions.Element, reading: ChartReading?, on proxy: ChartProxy, in frames: ChartPlotFrames) -> some View {
        let anchor = readings.coordinate(of: position, in: proxy).map { coordinate in frames.anchor(coordinate, on: isHorizontal ? .horizontal : .vertical) }
        switch (anchor, reading ?? readings.reading(of: position, in: locale)) {
        case (let point?, let reading?) where frames.includes(point):
            let bounds = frames.container
            let width = style.lineWidth ?? hairline
            Rectangle().fill(style.color ?? theme.colors.secondary).frame(width: isHorizontal ? width : bounds.width, height: isHorizontal ? bounds.height : width).position(point)
            ZStack { marks(of: position, at: point, on: proxy, in: frames) }.mask { Path(bounds) }
            label(reading, at: point, in: bounds)
        default: EmptyView()
        }
    }

    private func marks(of position: Readings.Positions.Element, at point: CGPoint, on proxy: ChartProxy, in frames: ChartPlotFrames) -> some View {
        ForEach(readings.marks(of: position, in: proxy).enumerated(), id: \.offset) { _, mark in
            Circle().fill(mark.style).stroke(style.ringColor ?? theme.colors.canvas, lineWidth: style.ringWidth).frame(width: style.markSize, height: style.markSize).position(
                x: isHorizontal ? point.x : frames.plot.minX + mark.coordinate, y: isHorizontal ? frames.plot.minY + mark.coordinate : point.y)
        }
    }

    private func label(_ reading: ChartReading, at point: CGPoint, in bounds: CGRect) -> some View {
        let padding = max(0, style.calloutInset ?? theme.spacing.xs)
        let anchor = style.calloutAnchor
        return VStack(alignment: .leading, spacing: theme.spacing.xs) {
            Text(verbatim: reading.heading).fontWeight(.semibold).foregroundStyle(theme.colors.primary)
            ForEach(reading.entries.enumerated(), id: \.offset) { _, entry in Text(verbatim: entry.line(in: locale)).foregroundStyle(theme.colors.secondary) }
        }.font(theme.typography.caption.monospacedDigit()).padding(theme.spacing.sm).surface(style.surface, in: theme.surfaceShape(.control)).fixedSize(horizontal: false, vertical: true).frame(
            maxWidth: bounds.width, maxHeight: bounds.height, alignment: .topLeading
        ).fixedSize().clipped().visualEffect { [isHorizontal] content, geometry in
            let dx = max(0, (bounds.width - geometry.size.width) / 2 - padding)
            let dy = max(0, (bounds.height - geometry.size.height) / 2 - padding)
            let x = anchor.map { (2 * $0.x - 1) * dx } ?? (isHorizontal ? point.x - bounds.midX : dx)
            let y = anchor.map { (2 * $0.y - 1) * dy } ?? (isHorizontal ? -dy : point.y - bounds.midY)
            return content.offset(x: x[within: -dx...dx], y: y[within: -dy...dy])
        }.position(x: bounds.midX, y: bounds.midY)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Binding {
    func chartPosition<Stored: Sendable, Position: Sendable>(reading: @escaping @Sendable (Stored) -> Position?, storing: @escaping @Sendable (Position) -> Stored?) -> Binding<Position?>
    where Value == Stored? {
        Binding<Position?>(
            get: { wrappedValue.flatMap(reading) },
            set: { position, transaction in
                switch position.map(storing) {
                case .some(nil): ()
                case .some(let value): self.transaction(transaction).wrappedValue = value
                case nil: self.transaction(transaction).wrappedValue = nil
                }
            })
    }
}

extension GraphicsContext {
    public func drawTicks<Tick>(
        _ ticks: some Sequence<Tick>, from baseline: CGFloat, toward edge: Edge = .top, width: CGFloat, with shading: Shading, position: @escaping (Tick) -> CGFloat?,
        length: @escaping (Tick) -> CGFloat
    ) {
        let normal = edge.physical(in: environment.layoutDirection).outwardNormal
        fill(
            Path { path in
                ticks.lazy.compactMap { tick in position(tick).map { ($0, length(tick)) } }.forEach { x, height in
                    let rect = edge.isHorizontal ? CGRect(x: baseline, y: x, width: normal.dx * height, height: width) : CGRect(x: x, y: baseline, width: width, height: normal.dy * height)
                    path.addRect(rect.standardized)
                }
            }, with: shading)
    }

    public func hatch(_ rect: CGRect, spacing: CGFloat, lineWidth: CGFloat, color: Color, angle: Angle = .degrees(45)) {
        let period = max(lineWidth, spacing, .leastNonzeroMagnitude)
        let end = CGPoint(x: rect.minX + period * cos(angle.radians), y: rect.minY + period * sin(angle.radians))
        let stop = lineWidth / period
        let gradient = Gradient(stops: [.init(color: color, location: 0), .init(color: color, location: stop), .init(color: .clear, location: stop), .init(color: .clear, location: 1)])
        fill(Path(rect), with: .linearGradient(gradient, startPoint: rect.origin, endPoint: end, options: .repeat))
    }
}

private struct ChartChoice: View {
    @Environment(\.chartStyle.inspection) private var style
    @Environment(\.theme.spacing) private var spacing
    @Environment(\.layoutDirection) private var direction
    let title: Text
    let value: Text
    let frames: ChartPlotFrames
    let position: CGFloat
    let edge: Edge
    let inset: CGFloat?
    let symbol: BasicChartSymbolShape
    let selected: Bool
    let action: @MainActor () -> Void

    var body: some View {
        let size = style.markSize
        let center = frames.anchor(position, on: edge.isHorizontal ? .vertical : .horizontal, inset: inset ?? size / 2, at: edge, direction: direction)
        if frames.includes(center) {
            Button(action: action) {
                symbol.fill(.primary.opacity(selected ? 1 : 0)).overlay { symbol.strokeBorder(lineWidth: style.ringWidth) }.frame(width: size, height: size).padding(style.handlePadding ?? spacing.xs)
                    .contentShape(.rect)
            }.buttonStyle(.plain).help(Text("\(title) · \(value)", bundle: .module)).accessibilityLabel(title).accessibilityValue(value).accessibilityAddTraits(selected ? .isSelected : []).position(
                center)
        }
    }
}

extension ChartProxy {
    @MainActor public func choice<Value: Plottable>(
        _ title: Text, value: Value, label: Text, in plot: CGRect, visible: CGRect? = nil, along edge: Edge, inset: CGFloat? = nil, symbol: BasicChartSymbolShape = .square, isSelected: Bool,
        action: @escaping @MainActor () -> Void
    ) -> some View {
        coordinate(of: value, on: edge.isHorizontal ? .vertical : .horizontal).map { position in
            ChartChoice(
                title: title, value: label, frames: .init(plot: plot, container: visible ?? plot), position: position, edge: edge, inset: inset, symbol: symbol, selected: isSelected, action: action)
        }
    }

    func coordinate<Value: Plottable>(of value: Value, on axis: Axis) -> CGFloat? { axis == .horizontal ? position(forX: value) : position(forY: value) }
    func interval<Value: Plottable>(of value: Value, on axis: Axis) -> ClosedRange<CGFloat>? { axis == .horizontal ? positionRange(forX: value) : positionRange(forY: value) }
    func value<Value: Plottable>(at coordinate: CGFloat, on axis: Axis, as type: Value.Type) -> Value? { axis == .horizontal ? value(atX: coordinate, as: type) : value(atY: coordinate, as: type) }
}

extension View {
    @MainActor public func chartPlotBackground(clip: Bool = true, draw: @escaping (inout GraphicsContext, CGRect, ChartProxy) -> Void) -> some View {
        chartBackground { proxy in
            GeometryReader { geometry in
                if let frames = ChartPlotFrames(proxy, in: geometry) {
                    SwiftUI.Canvas { context, _ in
                        context.translateBy(x: frames.plot.minX, y: frames.plot.minY)
                        if clip { context.clip(to: Path(frames.visible)) }
                        draw(&context, frames.visible, proxy)
                    }.allowsHitTesting(false).accessibilityHidden(true)
                }
            }
        }
    }

    @MainActor public func chartInspection<Readings: ChartReadings>(
        _ readings: Readings, selection: Binding<Readings.Positions.Element?>? = nil, pinsOnTap: Bool = true, showsCallout: Bool = false,
        regions: @escaping @MainActor (_ plot: CGRect, _ container: CGRect) -> [CGRect] = { _, _ in [] }
    ) -> some View { chartInspection(readings, selection: selection, pinsOnTap: pinsOnTap, showsCallout: showsCallout, regions: regions, overlay: { _, _, _, _, _ in EmptyView() }) }

    @MainActor public func chartInspection<Readings: ChartReadings, Overlay: View>(
        _ readings: Readings, selection: Binding<Readings.Positions.Element?>? = nil, pinsOnTap: Bool = true, showsCallout: Bool = false,
        regions: @escaping @MainActor (_ plot: CGRect, _ container: CGRect) -> [CGRect] = { _, _ in [] },
        @ContentBuilder overlay: @escaping @MainActor (_ hover: Readings.Positions.Element?, _ pin: Readings.Positions.Element?, _ proxy: ChartProxy, _ plot: CGRect, _ container: CGRect) -> Overlay
    ) -> some View {
        modifier(
            ChartInspection(readings: readings, selection: selection, pinsOnTap: pinsOnTap, showsCallout: showsCallout, regions: regions) { hover, pin, proxy, frames in
                frames.map { frames in overlay(hover, pin, proxy, frames.plot, frames.container) }
            })
    }

    @MainActor func chartInspection<Readings: ChartReadings, Drawing: View>(
        _ readings: Readings, selection: Binding<Readings.Positions.Element?>?, @ContentBuilder drawing: @escaping @MainActor (ChartProxy, ChartPlotFrames?) -> Drawing
    ) -> some View { modifier(ChartInspection(readings: readings, selection: selection) { _, _, proxy, frames in drawing(proxy, frames).allowsHitTesting(false).accessibilityHidden(true) }) }
}
