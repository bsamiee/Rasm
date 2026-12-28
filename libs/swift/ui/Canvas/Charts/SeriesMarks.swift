internal import Algorithms
public import Charts
public import Color
internal import Effects
public import Foundation
public import Interface
internal import MemberwiseInit
@unsafe @preconcurrency internal import Metal
internal import OrderedCollections
internal import Rendering
public import SwiftUI
internal import Vector
internal import VectorLayout

// --- [TYPES] ---------------------------------------------------------------------------

public enum SeriesPlotStyle: Sendable {
    public enum Interpolation: Hashable, Sendable {
        case linear, monotone, stepStart, stepCenter, stepEnd
        case cardinal(tension: CGFloat = 0)
        case catmullRom(alpha: CGFloat = 0.5)
    }

    public enum Points: Hashable, Sendable {
        case isolated
        case all
        case spaced(by: CGFloat = 7)
    }

    case bars(axis: Axis = .vertical, stacking: MarkStackingMethod? = nil)
    case line(interpolation: Interpolation = .linear, area: Bool = false, minimumPointSpacing: CGFloat? = nil, points: Points = .isolated, showsExtrema: Bool = false)

    var lineOptions: (area: Bool, spacing: CGFloat?)? {
        switch self {
        case .bars: nil
        case .line(_, let area, let spacing, _, _): (area, spacing)
        }
    }

    var isLine: Bool { lineOptions != nil }

    var isVertical: Bool {
        switch self {
        case .bars(let axis, _): axis == .horizontal
        case .line: false
        }
    }
}

@MemberwiseInit(.public) public struct ChartGuide<Position: Plottable & Sendable>: Sendable {
    public enum Anchor: Sendable {
        case at(Position)
        case after(Position)
        case value(Double)
    }

    @Init(label: "_") public let anchor: Anchor
    public var tone: SolvedColorScheme.Role = .secondary
    @Init(default: nil) public var label: LocalizedStringResource?
}

@MemberwiseInit(.internal) public struct SeriesMarks<Position: Plottable & Sendable>: ChartContent where Position.PrimitivePlottable: Comparable & Hashable & Sendable {
    @Init(.internal, label: "_") private let data: ChartData<Position>
    @Init(.internal) private let titles: (position: Text, value: Text, series: Text)
    @Init(.internal) private let style: SeriesPlotStyle
    @Init(.internal) private let guides: [ChartGuide<Position>]
    @Init(.internal) private let visible: ClosedRange<Double>?
    @Init(.internal) private let columns: Int
    @Init(.internal) private let plotSize: CGSize
    @Init(.internal) private let differentiatesWithoutColor: Bool
    @Init(.internal) private let chartStyle: ChartStyle
    @Init(.internal) private let theme: Theme

    public init(
        _ data: ChartData<Position>, positions: LocalizedStringResource, values: LocalizedStringResource, series: LocalizedStringResource? = nil, style: SeriesPlotStyle = .line(),
        guides: [ChartGuide<Position>] = [], visible: ClosedRange<Position.PrimitivePlottable>? = nil, columns: Int? = nil, plotSize: CGSize = .zero, differentiatesWithoutColor: Bool = false,
        chartStyle: ChartStyle = ChartStyle(), theme: Theme = .default
    ) {
        let ends = visible.map { visible in [visible.lowerBound, visible.upperBound].compactMap(data.offset(of:)) }?.minAndMax()
        let series = series ?? LocalizedStringResource("Series", bundle: .module)
        self.init(
            data, titles: (Text(positions), Text(values), Text(series)), style: style, guides: guides, visible: ends.map { ends in ends.min...ends.max },
            columns: columns ?? chartStyle.columns(for: data.series.count, across: plotSize.width), plotSize: plotSize, differentiatesWithoutColor: differentiatesWithoutColor, chartStyle: chartStyle,
            theme: theme)
    }

    // --- [ROWS]

    private var isBanded: Bool { style.isVertical || ChartData<Position>.isCategorical }
    private var symbols: [Int: ChartSeriesStyle.Symbol] { data.symbols(differentiatesWithoutColor: differentiatesWithoutColor) }
    private var guideStroke: StrokeStyle { StrokeStyle(lineWidth: chartStyle.guideLineWidth, dash: chartStyle.guideDashPattern?.visible ?? [theme.spacing.xxs, theme.spacing.xxs]) }

    private var strokes: [(series: ChartData<Position>.Series, stroke: StrokeStyle)] {
        let cues = differentiatesWithoutColor && !chartStyle.seriesDashPatterns.isEmpty ? chartStyle.seriesDashPatterns : [[]]
        return zip(data.series, cues.cycled()).map { held, cue in
            (series: held, stroke: StrokeStyle(lineWidth: held.style.lineWidth ?? chartStyle.lineWidth, dash: (held.style.dash ?? cue).visible))
        }
    }

    var bars: [ChartData<Position>.Bar] {
        switch style {
        case .bars(_, let stacking): data.bars(inBands: isBanded, stacking: stacking, filling: Double(chartStyle.barFillRatio))
        case .line: []
        }
    }

    private var lineMarks: ChartData<Position>.LineMarks {
        switch style {
        case .bars: return ChartData<Position>.LineMarks(lines: [], bridges: [], points: [])
        case .line(let interpolation, _, _, let points, let showsExtrema):
            let marks = data.lineMarks(in: visible, columns: columns, neighbors: interpolation == .linear ? 1 : 2, marksExtremes: showsExtrema)
            return marksEverySample(points, in: marks) ? ChartData<Position>.LineMarks(lines: marks.lines, bridges: marks.bridges, points: marks.lines + marks.points) : marks
        }
    }

    private func marksEverySample(_ points: SeriesPlotStyle.Points, in marks: ChartData<Position>.LineMarks) -> Bool {
        switch points {
        case .isolated: false
        case .all: true
        case .spaced(let minimum): marks.spacing(over: visible, across: plotSize.width).map { spacing in spacing >= minimum } ?? true
        }
    }

    // --- [PAPER]

    private var x: PlottableProjection<ChartData<Position>.Observation, Position.PrimitivePlottable> { .value(titles.position, \.position) }
    private var y: PlottableProjection<ChartData<Position>.Observation, Double> { .value(titles.value, \.value) }
    private var series: PlottableProjection<ChartData<Position>.Observation, Int> { .value(titles.series, \.series) }
    private var run: PlottableProjection<ChartData<Position>.Observation, Int> { .value(Text("Run", bundle: .module), \.run) }

    public var body: some ChartContent { content(isSpoken: false) }

    var spoken: some ChartContent { content(isSpoken: true) }

    @ChartContentBuilder private func content(isSpoken: Bool) -> some ChartContent {
        switch style {
        case .bars(_, let stacking):
            let bars = bars
            plot(bars, stacking: stacking, isSpoken: isSpoken)
            ForEach(data.series, id: \.id) { held in symbols[held.id].map { symbol in cue(symbol, on: bars.filter { bar in bar.observation.series == held.id }) } }
        case .line(let interpolation, let area, _, _, _):
            let marks = lineMarks
            lines(marks, interpolation: interpolation.method, area: area)
            dots(marks.points)
        }
        ForEach(guides.enumerated(), id: \.offset) { _, guide in rule(for: guide, isDrawn: true) }
    }

    @ChartContentBuilder var captions: some ChartContent {
        let first = data.series.compactMap(\.observations.first)
        let anchors = style.isVertical ? PointPlot(first, x: y, y: x) : PointPlot(first, x: x, y: y)
        anchors.foregroundStyle(by: series).opacity(0).accessibilityHidden(true)
        ForEach(guides.enumerated(), id: \.offset) { _, guide in rule(for: guide, isDrawn: false) }
    }

    @ChartContentBuilder private func plot(_ bars: [ChartData<Position>.Bar], stacking: MarkStackingMethod?, isSpoken: Bool) -> some ChartContent {
        let share = chartStyle.barFillRatio
        let low: PlottableProjection<ChartData<Position>.Bar, Double> = .value(titles.value, \.low)
        let high: PlottableProjection<ChartData<Position>.Bar, Double> = .value(titles.value, \.high)
        let held: PlottableProjection<ChartData<Position>.Bar, Int> = .value(titles.series, \.observation.series)
        switch (isBanded || isSpoken, stacking, ChartData<Position>.isDated) {
        case (true, nil, _):
            banded(filling: data.names.count > 1 ? share : 1, stacking: .unstacked).position(by: series, axis: style.isVertical ? .vertical : .horizontal, span: .ratio(share))
                .foregroundStyle(by: series).cornerRadius(0)
        case (true, let stacking?, _): banded(filling: share, stacking: stacking).foregroundStyle(by: series).cornerRadius(0)
        case (false, _, true):
            RectanglePlot(bars, xStart: .value(titles.position, \.startDate), xEnd: .value(titles.position, \.endDate), yStart: low, yEnd: high).foregroundStyle(by: held).cornerRadius(0)
        case (false, _, false):
            RectanglePlot(bars, xStart: .value(titles.position, \.start), xEnd: .value(titles.position, \.end), yStart: low, yEnd: high).foregroundStyle(by: held).cornerRadius(0)
        }
    }

    private func banded(filling share: CGFloat, stacking: MarkStackingMethod) -> some VectorizedChartContent<ChartData<Position>.Observation> {
        style.isVertical
            ? BarPlot(data.observations, x: y, y: x, height: .ratio(share), stacking: stacking) : BarPlot(data.observations, x: x, y: y, width: .ratio(share), stacking: stacking)
    }

    @ChartContentBuilder private func cue(_ symbol: ChartSeriesStyle.Symbol, on bars: [ChartData<Position>.Bar]) -> some ChartContent {
        let (span, size): (MarkDimension, CGSize) = (.ratio(chartStyle.barFillRatio), CGSize(width: chartStyle.symbolSize, height: chartStyle.symbolSize))
        let middle: PlottableProjection<ChartData<Position>.Bar, Double> = .value(titles.value, \.middle)
        let band: PlottableProjection<ChartData<Position>.Bar, Position.PrimitivePlottable> = .value(titles.position, \.observation.position)
        let slot: PlottableProjection<ChartData<Position>.Bar, Int> = .value(titles.series, \.slot)
        let canvas = theme.colors.canvas
        switch (style.isVertical, isBanded) {
        case (true, _):
            PointPlot(bars, x: middle, y: band).position(by: slot, axis: .vertical, span: span).foregroundStyle(canvas).symbol(symbol.shape).symbolSize(size).accessibilityHidden(true)
        case (false, true):
            PointPlot(bars, x: band, y: middle).position(by: slot, axis: .horizontal, span: span).foregroundStyle(canvas).symbol(symbol.shape).symbolSize(size).accessibilityHidden(true)
        case (false, false):
            switch ChartData<Position>.isDated {
            case true: PointPlot(bars, x: .value(titles.position, \.centerDate), y: middle).foregroundStyle(canvas).symbol(symbol.shape).symbolSize(size).accessibilityHidden(true)
            case false: PointPlot(bars, x: .value(titles.position, \.center), y: middle).foregroundStyle(canvas).symbol(symbol.shape).symbolSize(size).accessibilityHidden(true)
            }
        }
    }

    @ChartContentBuilder private func lines(_ marks: ChartData<Position>.LineMarks, interpolation: InterpolationMethod, area: Bool) -> some ChartContent {
        let samples = Dictionary(grouping: marks.lines, by: \.series)
        AreaPlot(area ? marks.lines : [], x: x, y: y, series: run, stacking: .unstacked).foregroundStyle(by: series).interpolationMethod(interpolation).opacity(chartStyle.areaFillOpacity)
            .accessibilityHidden(true)
        LinePlot(marks.bridges, x: x, y: y, series: run).interpolationMethod(.linear).foregroundStyle(theme.colors.secondary).lineStyle(guideStroke).accessibilityHidden(true)
        ForEach(strokes, id: \.series.id) { held, stroke in
            LinePlot(samples[held.id] ?? [], x: x, y: y, series: run).foregroundStyle(by: series).lineStyle(stroke).interpolationMethod(interpolation)
        }
    }

    private func dots(_ points: [ChartData<Position>.Observation]) -> some ChartContent {
        let points = Dictionary(grouping: points, by: \.series)
        let (symbols, size) = (symbols, CGSize(width: chartStyle.symbolSize, height: chartStyle.symbolSize))
        return ForEach(data.series, id: \.id) { held in
            PointPlot(points[held.id] ?? [], x: x, y: y).foregroundStyle(by: series).symbol(symbols[held.id]?.shape ?? .circle).symbolSize(size).accessibilityHidden(true)
        }
    }

    // --- [GUIDES]

    private var categoryLength: CGFloat {
        let scrolled = style.lineOptions?.spacing.flatMap { data.scrollWidth(spacing: $0, limit: chartStyle.maximumScrollWidth) }
        return (style.isVertical ? plotSize.height : max(plotSize.width, scrolled ?? 0)) / CGFloat(max(1, data.positions.count))
    }

    private func rule(for guide: ChartGuide<Position>, isDrawn: Bool) -> some ChartContent {
        let shift: CGFloat =
            switch (guide.anchor, ChartData<Position>.isCategorical) {
            case (.after, true): categoryLength / 2
            case (.after, false), (.at, _), (.value, _): 0
            }
        let mark: RuleMark? =
            switch guide.anchor {
            case .at(let position): rule(at: position.primitivePlottable)
            case .after(let position): data.boundary(after: position.primitivePlottable).map { position in rule(at: position) }
            case .value(let value): style.isVertical ? RuleMark(x: .value(titles.value, value)) : RuleMark(y: .value(titles.value, value))
            }
        let ink = isDrawn ? AnyShapeStyle(theme.colors[guide.tone]) : AnyShapeStyle(.clear)
        return mark.map { mark in
            mark.foregroundStyle(ink).lineStyle(guideStroke).offset(x: style.isVertical ? 0 : shift, y: style.isVertical ? shift : 0)
                .annotation(position: .top, alignment: .leading) { guide.label.map { label in Text(label).font(theme.typography.caption2).foregroundStyle(theme.colors[guide.tone]) } }
                .accessibilityHidden(guide.label == nil)
        }
    }

    private func rule(at position: Position.PrimitivePlottable) -> RuleMark { style.isVertical ? RuleMark(y: .value(titles.position, position)) : RuleMark(x: .value(titles.position, position)) }
}

// --- [SCREEN] --------------------------------------------------------------------------

extension SeriesMarks {
    func layers(on frame: ChartFrame, over size: CGSize) throws(RenderingError) -> [any ChartLayer] {
        let device = try Renderer.shared.device
        let drawn: [any ChartLayer] =
            switch style {
            case .bars: try barLayers(on: device)
            case .line(let interpolation, let area, _, _, _):
                try lineLayers(
                    interpolation, area: area,
                    scale: SIMD2(Double(size.width) / (frame.across.highest - frame.across.lowest), Double(size.height) / (frame.up.highest - frame.up.lowest)), on: device)
            }
        let ruled = guides.compactMap { guide in ends(of: guide, on: frame).map { ends in (tone: guide.tone, ends: ends) } }
        let rules = try ruled.map { rule throws(RenderingError) in try line(through: [rule.ends], stroke: guideStroke, color: .stated(theme.colors[rule.tone].swiftUIColor), on: device) }
        return drawn + [SeriesLayer(rules)]
    }

    private var colors: [EffectColor] { theme.chartColors(for: data.names.keys.elements, overrides: data.statedColors).map { color in .stated(color.swiftUIColor) } }

    private func barLayers(on device: any MTLDevice) throws(RenderingError) -> [any ChartLayer] {
        let bars = bars
        func column(_ value: (ChartData<Position>.Bar) -> Double) throws(RenderingError) -> ChartColumn { try ChartColumn(bars.map(value), on: device) }
        let (start, end) = (try column { bar in bar.across.lowerBound }, try column { bar in bar.across.upperBound })
        let (low, high) = (try column(\.low), try column(\.high))
        let color = try channel(of: bars.map(\.observation.series), on: device)
        let rows = style.isVertical ? ChartRows(across: low, up: start, acrossEnd: high, upEnd: end, color: color) : ChartRows(across: start, up: low, acrossEnd: end, upEnd: high, color: color)
        let marked = symbols.isEmpty ? [] : bars
        let places = marked.map { bar in SIMD2((bar.across.lowerBound + bar.across.upperBound) / 2, bar.middle) }
        let cues = try dots(
            at: style.isVertical ? places.map { place in SIMD2(place.y, place.x) } : places, of: marked.map(\.observation.series), color: .color(.stated(theme.colors.canvas.swiftUIColor)), on: device)
        return [BarLayer(rows)] + cues
    }

    private func lineLayers(_ interpolation: SeriesPlotStyle.Interpolation, area: Bool, scale: SIMD2<Double>, on device: any MTLDevice) throws(RenderingError) -> [any ChartLayer] {
        let (marks, names) = (lineMarks, data.names.keys)
        let (samples, bridges) = (Dictionary(grouping: marks.lines, by: \.series), Dictionary(grouping: marks.bridges, by: \.series))
        func curves(_ rows: [ChartData<Position>.Observation], _ interpolation: SeriesPlotStyle.Interpolation) -> [[SIMD2<Double>]] {
            let isFalling = rows.first.flatMap { first in rows.last.map { last in last.offset < first.offset } } ?? false
            return (isFalling ? Array(rows.reversed()) : rows).chunked(on: \.run).map { _, run in interpolation.curve(through: run.map { row in SIMD2(row.offset, row.value) }, scale: scale) }
        }
        let parting = try data.series.compactMap { held in bridges[held.id] }.map { rows throws(RenderingError) in
            try line(through: curves(rows, .linear), stroke: guideStroke, color: .stated(theme.colors.secondary.swiftUIColor), on: device)
        }
        let shown = zip(names, colors).compactMap { id, color in samples[id].map { rows in (id: id, rows: rows, color: color) } }
        let pens = Dictionary(uniqueKeysWithValues: strokes.map { held, stroke in (held.id, stroke) })
        let lines = try shown.map { held throws(RenderingError) in
            try line(through: curves(held.rows, interpolation), stroke: pens[held.id] ?? StrokeStyle(lineWidth: chartStyle.lineWidth), color: held.color, on: device)
        }
        let bands = area
            ? shown.enumerated().map { index, held in SeriesLayer.Band(upper: index, colors: ColorScale(0...1, colors: [held.color.opacity(chartStyle.areaFillOpacity)])) } : []
        let points = marks.points
        let ink: ChartChannel = try points.isEmpty ? .number(0) : channel(of: points.map(\.series), on: device)
        let dots = try dots(at: points.map { row in SIMD2(row.offset, row.value) }, of: points.map(\.series), color: ink, on: device)
        return [SeriesLayer(parting), SeriesLayer(lines, bands: bands)] + dots
    }

    private func channel(of series: [Int], on device: any MTLDevice) throws(RenderingError) -> ChartChannel {
        let names = data.names.keys
        return .colors(try ChartColumn(series.map { id in Double(names.firstIndex(of: id) ?? 0) }, on: device), of: colors)
    }

    private func dots(at places: [SIMD2<Double>], of series: [Int], color: ChartChannel, on device: any MTLDevice) throws(RenderingError) -> [any ChartLayer] {
        let symbols = symbols
        let kinds = series.map { id in Double(ChartSeriesStyle.Symbol.allCases.firstIndex(of: symbols[id] ?? .circle) ?? 0) }
        func rows() throws(RenderingError) -> ChartRows {
            ChartRows(
                across: try ChartColumn(places.map(\.x), on: device), up: try ChartColumn(places.map(\.y), on: device), shape: try ChartColumn(kinds, on: device),
                radius: .number(Double(chartStyle.symbolSize) / 2), color: color)
        }
        return places.isEmpty ? [] : [MarkLayer(try rows(), shapes: [.disk, .square, .diamond, .triangle, .polygon(5), .plus, .cross, .polygon(6, inset: 0.7)])]
    }

    private func line(through runs: [[SIMD2<Double>]], stroke: StrokeStyle, color: EffectColor, on device: any MTLDevice) throws(RenderingError) -> SeriesLayer.Line {
        let parted = runs.adjacentPairs().flatMap { former, next in zip(former.suffix(1), next.prefix(1)).map { end, start in SIMD2((end.x + start.x) / 2, .nan) } + next }
        let points = (runs.first ?? []) + parted
        let dashes = (stroke.dash.count.isMultiple(of: 2) ? stroke.dash : stroke.dash + stroke.dash).map { length in Float(length) }
        return SeriesLayer.Line(
            try ChartColumn(points.map(\.y), on: device), across: try ChartColumn(points.map(\.x), on: device), width: Float(stroke.lineWidth),
            style: VectorStrokeStyle(start: .butt, end: .butt, join: .miter, miterLimit: Float(stroke.miterLimit), dashes: dashes), color: color)
    }

    private func ends(of guide: ChartGuide<Position>, on frame: ChartFrame) -> [SIMD2<Double>]? {
        func crossing(_ place: Double, isUpright: Bool) -> [SIMD2<Double>] {
            isUpright ? [SIMD2(place, frame.up.lowest), SIMD2(place, frame.up.highest)] : [SIMD2(frame.across.lowest, place), SIMD2(frame.across.highest, place)]
        }
        let place: Double? =
            switch guide.anchor {
            case .value(let value): value.isFinite ? value : nil
            case .at(let position): data.place(of: position.primitivePlottable, inBands: isBanded)
            case .after(let position) where isBanded: data.place(of: position.primitivePlottable, inBands: true).map { place in place + 0.5 }
            case .after(let position): data.boundary(after: position.primitivePlottable).flatMap(data.offset(of:))
            }
        let isValue =
            switch guide.anchor {
            case .value: true
            case .at, .after: false
            }
        return place.map { place in crossing(place, isUpright: isValue == style.isVertical) }
    }
}

// --- [CURVES] --------------------------------------------------------------------------

extension SeriesPlotStyle.Interpolation {
    fileprivate var method: InterpolationMethod {
        switch self {
        case .linear: .linear
        case .monotone: .monotone
        case .stepStart: .stepStart
        case .stepCenter: .stepCenter
        case .stepEnd: .stepEnd
        case .cardinal(let tension): .cardinal(tension: tension)
        case .catmullRom(let alpha): .catmullRom(alpha: alpha)
        }
    }

    fileprivate func curve(through points: [SIMD2<Double>], scale: SIMD2<Double>) -> [SIMD2<Double>] {
        func stepped(_ share: Double) -> [SIMD2<Double>] {
            Array(points.prefix(1))
                + points.adjacentPairs().flatMap { from, to in
                    let middle = from.x + share * (to.x - from.x)
                    return [SIMD2(middle, from.y), SIMD2(middle, to.y), to]
                }
        }
        switch self {
        case .linear: return points
        case .stepStart: return stepped(0)
        case .stepCenter: return stepped(0.5)
        case .stepEnd: return stepped(1)
        case .monotone, .cardinal, .catmullRom:
            let handles = points.indices.map { index in handles(at: index, of: points, scale: scale) }
            let drawn = points.indices.dropLast().flatMap { index -> [SIMD2<Double>] in
                let (start, end) = (points[index], points[index + 1])
                let (one, other) = (start + handles[index].after, end - handles[index + 1].before)
                let parts = Int(min(max(((end.x - start.x) * scale.x / 2).rounded(.up), 1), 64))
                return (1...parts).map { part in
                    let share = Double(part) / Double(parts)
                    let rest = 1 - share
                    let weights = SIMD4(rest * rest * rest, 3 * rest * rest * share, 3 * rest * share * share, share * share * share)
                    return weights.x * start + weights.y * one + (weights.z * other + weights.w * end)
                }
            }
            return (Array(points.prefix(1)) + drawn).reductions { former, next in SIMD2(max(former.x, next.x), next.y) }
        }
    }

    private func handles(at index: Int, of points: [SIMD2<Double>], scale: SIMD2<Double>) -> (before: SIMD2<Double>, after: SIMD2<Double>) {
        let (from, to) = (points[index] - points[max(index - 1, 0)], points[min(index + 1, points.count - 1)] - points[index])
        let isInner = index > 0 && index < points.count - 1
        switch self {
        case .cardinal(let tension) where isInner:
            let share = (1 - Double(tension)) / 6
            let reach: SIMD2<Double> = share * (from + to)
            return (reach, reach)
        case .catmullRom(let alpha) where isInner:
            func span(_ way: SIMD2<Double>) -> Double { pow((way * scale * way * scale).sum(), Double(alpha) / 2) }
            let (behind, ahead) = (span(from), span(to))
            let turn: SIMD2<Double> = (behind * behind) * to + (ahead * ahead) * from
            return behind > 0 && ahead > 0 ? (turn / (3 * ahead * (behind + ahead)), turn / (3 * behind * (behind + ahead))) : (.zero, .zero)
        case .monotone:
            let slope = Self.slope(at: index, of: points)
            return (from.x / 3 * SIMD2(1, slope), to.x / 3 * SIMD2(1, slope))
        case .linear, .stepStart, .stepCenter, .stepEnd, .cardinal, .catmullRom: return (.zero, .zero)
        }
    }

    private static func slope(at index: Int, of points: [SIMD2<Double>]) -> Double {
        func rise(from first: Int) -> Double {
            let way = points[first + 1] - points[first]
            return way.x == 0 ? 0 : way.y / way.x
        }
        switch (index, points.count) {
        case (_, ...1): return 0
        case (_, 2): return rise(from: 0)
        case (0, _): return (3 * rise(from: 0) - slope(at: 1, of: points)) / 2
        case (points.count - 1, _): return (3 * rise(from: index - 1) - slope(at: index - 1, of: points)) / 2
        default:
            let (before, after) = (rise(from: index - 1), rise(from: index))
            let (behind, ahead) = (points[index].x - points[index - 1].x, points[index + 1].x - points[index].x)
            let mean = behind + ahead == 0 ? 0 : (before * ahead + after * behind) / (behind + ahead)
            return before * after <= 0 ? 0 : (before < 0 ? -2 : 2) * min(abs(before), abs(after), abs(mean) / 2)
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension ChartStyle {
    func columns(for series: Int, across pixels: CGFloat?) -> Int {
        let drawn = pixels.flatMap { pixels in Int(exactly: pixels.rounded(.up)) }.flatMap { count in count > 0 ? count : nil }
        return max(1, maximumVisibleMarks.map { marks in marks / (4 * max(1, series)) } ?? drawn ?? defaultMarkBudget / 4)
    }
}

extension ChartData {
    func boundary(after position: Position.PrimitivePlottable) -> Position.PrimitivePlottable? {
        let next = positions.firstIndex(of: position).flatMap { index in positions[index...].dropFirst().first }
        let middle = next.flatMap(offset(of:)).flatMap { next in offset(of: position).flatMap { offset in self.position(at: (offset + next) / 2) } }
        return Self.isCategorical ? position : middle
    }
}
