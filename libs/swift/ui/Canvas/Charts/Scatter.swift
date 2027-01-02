internal import Algorithms
public import Charts
internal import Desktop
public import Foundation
internal import Interface
internal import OrderedCollections
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

public struct ChartPoint<ID: Hashable>: Identifiable, ~Sendable {
    public let id: ID
    let place: SIMD2<Double>
    let style: ChartSeriesStyle
    let size: CGFloat?
    let annotation: Text?
    fileprivate(set) var suggestion: (place: SIMD2<Double>, label: Text, apply: @MainActor (ID) -> Void)?
    let read: (Locale) -> ChartReading

    public init(
        id: ID, at place: SIMD2<Double>, style: ChartSeriesStyle = .init(), size: CGFloat? = nil, annotation: Text? = nil,
        suggestion: (place: SIMD2<Double>, label: Text, apply: @MainActor (ID) -> Void)? = nil, reading: @escaping (Locale) -> ChartReading
    ) { (self.id, self.place, self.style, self.size, self.annotation, self.suggestion, read) = (id, place, style, size.flatMap { $0.isFinite && $0 > 0 ? $0 : nil }, annotation, suggestion, reading) }

    @MainActor func accept(ifSelected selection: ID?) { (selection == id ? suggestion : nil)?.apply(id) }
}

struct ScatterReadings<ID: Hashable>: ChartReadings {
    let x: ChartScale<Double>
    let y: ChartScale<Double>
    let horizontal: ClosedRange<Double>
    let vertical: ClosedRange<Double>
    let strip: [ChartPoint<ID>]
    let points: OrderedDictionary<ID, ChartPoint<ID>>

    var axes: Axis.Set { [.horizontal, .vertical] }
    var positions: OrderedSet<ID> { points.keys }
    var plotted: OrderedDictionary<ID, ChartPoint<ID>>.Values { points.values }

    init(_ data: [ChartPoint<ID>], x: ChartScale<Double>, y: ChartScale<Double>, horizontal: ClosedRange<Double>? = nil, vertical: ClosedRange<Double>? = nil) {
        (self.x, self.y) = (x, y)
        let width = x.limits(horizontal)
        let height = y.limits(vertical)
        func admitted(_ place: SIMD2<Double>) -> Bool { x.admits(place.x) && y.admits(place.y) && width?.contains(place.x) != false && height?.contains(place.y) != false }
        let (outside, inside) = data.uniqued(on: \.id).partitioned { admitted($0.place) }
        strip = outside
        points = OrderedDictionary(
            uniqueKeysWithValues: inside.sorted { left, right in left.place.x < right.place.x }.lazy.map { item in
                var point = item
                point.suggestion = item.suggestion.flatMap { admitted($0.place) ? $0 : nil }
                return (point.id, point)
            })
        let places = chain(points.values.lazy.map(\.place), points.values.lazy.compactMap { $0.suggestion?.place })
        self.horizontal = width.map { x.domain($0, covering: nil) } ?? x.domain(nil, covering: places.lazy.map(\.x).extent)
        self.vertical = height.map { y.domain($0, covering: nil) } ?? y.domain(nil, covering: places.lazy.map(\.y).extent)
    }

    func coincident(with id: ID) -> [ChartPoint<ID>] { points[id].map { point in plotted.filter { $0.place == point.place } } ?? [] }

    func position(at point: CGPoint, in proxy: ChartProxy) -> ID? { nearest { place in proxy.position(for: (place.x, place.y)).map { SIMD2(Double($0.x - point.x), Double($0.y - point.y)) } } }

    func coordinate(of id: ID, in proxy: ChartProxy) -> CGFloat? { points[id].flatMap { proxy.position(forX: $0.place.x) } }

    func reading(of id: ID, in locale: Locale) -> ChartReading? { points[id]?.read(locale) }

    func neighbor(of id: ID, toward direction: MoveCommandDirection) -> ID? {
        switch direction {
        case .left: adjacent(to: id, direction: .decrement)
        case .right: adjacent(to: id, direction: .increment)
        case .up, .down:
            points[id].flatMap { point in
                let across = NumericScale(in: horizontal, position: x.projection)
                let up = NumericScale(in: vertical, position: y.projection)
                func projected(_ value: SIMD2<Double>) -> SIMD2<Double> { SIMD2(across?.fraction(of: value.x) ?? 0, up?.fraction(of: value.y) ?? 0) }
                let origin = projected(point.place)
                return nearest { candidate in
                    let beyond = direction == .up ? candidate.y > point.place.y : candidate.y < point.place.y
                    return beyond ? projected(candidate) - origin : nil
                }
            }
        @unknown default: nil
        }
    }

    private func nearest(_ delta: @escaping (SIMD2<Double>) -> SIMD2<Double>?) -> ID? {
        let candidates = plotted.lazy.compactMap { item in delta(item.place).map { (id: item.id, distance: ($0 * $0).sum()) } }
        return candidates.min { left, right in left.distance < right.distance }?.id
    }
}

private struct Scatter<ID: Hashable>: View {
    @Environment(\.chartStyle) private var style
    @Environment(\.hairlineWidth) private var hairline
    @Environment(\.locale) private var locale
    @Environment(\.theme) private var theme

    let readings: ScatterReadings<ID>
    let positions: ChartDimension<Double>
    let values: ChartDimension<Double>
    let selection: Binding<ID?>
    let strip: Text
    let stripEdge: Edge
    let hatch: (gradient: Gradient, stride: CGSize)?
    let layers: ChartLayers?

    var body: some View {
        let (x, y) = (readings.horizontal, readings.vertical)
        let selected = selection.wrappedValue
        let appearance = ChartAppearance(
            series: [Int](), category: ChartBand.init, xLabel: positions.axisLabel(in: locale), yLabel: values.axisLabel(in: locale), xTicks: readings.x.ticks(in: x).map { .numbers($0) },
            yTicks: readings.y.ticks(in: y).map { .numbers($0) })
        let side = stripEdge == .leading || stripEdge == .trailing
        let first = stripEdge == .leading || stripEdge == .top
        let layout = side ? AnyLayout(HStackLayout(spacing: theme.spacing.xs)) : AnyLayout(VStackLayout(alignment: .leading, spacing: theme.spacing.xs))
        VStack(alignment: .leading, spacing: theme.spacing.xs) {
            layout {
                if first, !readings.strip.isEmpty { outliers(compact: side) }
                ChartLayers.chart(layers) {
                    ForEach(readings.plotted) { point in
                        let size = diameter(of: point)
                        let reading = point.read(locale)
                        PointMark(x: .value(Text(positions.title), point.place.x), y: .value(Text(values.title), point.place.y)).symbol(point.style.symbol?.shape ?? .circle).symbolSize(
                            CGSize(width: size, height: size)
                        ).foregroundStyle(point.style.color.map { AnyShapeStyle($0) } ?? AnyShapeStyle(selected == point.id ? theme.colors.accent : theme.colors.primary)).accessibilityLabel(
                            Text(verbatim: reading.spoken(in: locale))
                        ).annotation(position: .top) { point.annotation }
                        if let proposal = point.suggestion, selected != point.id {
                            PointMark(x: .value(Text(positions.title), proposal.place.x), y: .value(Text(values.title), proposal.place.y)).symbol {
                                marker(for: point, size: size).foregroundStyle(theme.colors.secondary)
                            }.accessibilityLabel(proposal.label)
                        }
                    }
                }.chartXScale(domain: x, type: readings.x.type).chartYScale(domain: y, type: readings.y.type).chartXAxisLabel(positions.title).chartYAxisLabel(values.title).modifier(appearance)
                    .chartInspection(
                        readings, selection: selection, showsCallout: true,
                        overlay: { _, pin, proxy, plot, container in if let pin, pin == selected, let point = readings.points[pin] { proposal(for: point, in: proxy, plot: plot, container: container) }
                        })
                if !first, !readings.strip.isEmpty { outliers(compact: side) }
            }
            if let selected, case let choices = readings.coincident(with: selected), choices.count > 1 { buttons(choices) }
        }
    }

    private func diameter(of point: ChartPoint<ID>) -> CGFloat {
        let size = point.size ?? style.marks.symbolSize
        return point.id == selection.wrappedValue ? max(style.inspection.markSize, size) : size
    }

    private func marker(for point: ChartPoint<ID>, size: CGFloat) -> some View {
        (point.style.symbol?.shape ?? .circle).strokeBorder(lineWidth: style.marks.guideLineWidth).frame(width: size, height: size)
    }

    private func outliers(compact: Bool) -> some View {
        Group {
            if compact {
                Menu {
                    choices(readings.strip)
                } label: {
                    Text(readings.strip.count, format: .number).monospacedDigit().frame(maxHeight: .infinity).contentShape(.rect)
                }.menuStyle(.accessory(title: .titleOnly, fitting: .horizontal)).accessibilityLabel(strip).help(strip)
            } else {
                HStack {
                    strip
                    buttons(readings.strip)
                }
            }
        }.padding(theme.spacing.xs).background {
            let step = hatch?.stride ?? CGSize(width: theme.spacing.sm, height: theme.spacing.sm)
            let gradient = hatch?.gradient ?? Gradient(colors: [.clear, .clear, .secondary])
            SwiftUI.Canvas { context, size in
                let fill = GraphicsContext.Shading.linearGradient(gradient, startPoint: .zero, endPoint: CGPoint(x: step.width, y: step.height), options: .repeat)
                context.fill(Path(CGRect(origin: .zero, size: size)), with: fill)
            }.accessibilityHidden(true)
        }
    }

    private func buttons(_ points: [ChartPoint<ID>]) -> some View { ScrollView(.horizontal) { HStack { choices(points) } }.fixedSize(horizontal: false, vertical: true) }

    private func choices(_ points: [ChartPoint<ID>]) -> some View {
        ForEach(points) { point in
            let reading = point.read(locale)
            let selected = selection.wrappedValue == point.id
            Button {
                selection.commit(selected ? nil : point.id)
            } label: {
                Text(verbatim: reading.heading)
            }.accessibilityLabel(Text(verbatim: reading.spoken(in: locale))).accessibilityAddTraits(selected ? .isSelected : [])
        }
    }

    @ContentBuilder private func proposal(for point: ChartPoint<ID>, in proxy: ChartProxy, plot: CGRect, container: CGRect) -> some View {
        let location: (SIMD2<Double>) -> CGPoint? = { value in proxy.position(for: (value.x, value.y)).map { CGPoint(x: plot.minX + $0.x, y: plot.minY + $0.y) } }
        if let proposal = point.suggestion, let start = location(point.place), let end = location(proposal.place), container.contains(end) {
            let size = diameter(of: point)
            let width = point.style.lineWidth.flatMap { $0.isFinite && $0 > 0 ? $0 : nil } ?? hairline
            let link = StrokeStyle(lineWidth: width, dash: (point.style.dash ?? []).filter { $0.isFinite && $0 > 0 })
            Path { $0.addLines([start, end]) }.stroke(theme.colors.accent, style: link).allowsHitTesting(false).accessibilityHidden(true)
            Button {
                point.accept(ifSelected: selection.wrappedValue)
            } label: {
                marker(for: point, size: size).foregroundStyle(theme.colors.accent).contentShape(.rect)
            }.buttonStyle(.plain).accessibilityLabel(proposal.label).position(end)
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension SeriesChart where Position == Double {
    public static func scatter<ID: Hashable>(
        _ data: [ChartPoint<ID>], positions: ChartDimension<Double>, values: ChartDimension<Double>, positionScale: ChartScale<Double> = .init(), valueScale: ChartScale<Double> = .init(),
        selection: Binding<ID?>, strip: Text, stripEdge: Edge = .bottom, hatch: (gradient: Gradient, stride: CGSize)? = nil, layers: ChartLayers? = nil
    ) -> some View {
        let pattern = hatch.flatMap { pattern in pattern.stride.isPositiveFinite ? pattern : nil }
        let readings = ScatterReadings(data, x: positionScale, y: valueScale, horizontal: positions.span, vertical: values.span)
        return Scatter(readings: readings, positions: positions, values: values, selection: selection, strip: strip, stripEdge: stripEdge, hatch: pattern, layers: layers)
    }
}
