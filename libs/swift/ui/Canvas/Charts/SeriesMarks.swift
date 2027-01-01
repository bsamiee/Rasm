internal import Algorithms
public import Charts
public import Color
internal import Concurrency
internal import Effects
public import Foundation
public import Interface
internal import MemberwiseInit
@unsafe @preconcurrency internal import Metal
internal import OrderedCollections
internal import Rendering
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

public struct SeriesMarks<Position: Plottable & Sendable>: ChartContent where Position.PrimitivePlottable: Comparable & Hashable & Sendable {
    enum Part { case drawn, printed, captions }

    struct Mark: Equatable, Sendable {
        let observation: ChartData<Position>.Observation
        let name: String
        let across: ClosedRange<Double>
        let along: ClosedRange<Double>
        var isDecoration = false

        var center: Double { across.midpoint }
        var band: ChartBand { ChartBand(Int(observation.offset)) }
        var series: ChartBand { ChartBand(observation.series) }
        var run: ChartBand { ChartBand(observation.run) }
        var startDate: Date { Date(timeIntervalSinceReferenceDate: across.lowerBound) }
        var endDate: Date { Date(timeIntervalSinceReferenceDate: across.upperBound) }
        var centerDate: Date { Date(timeIntervalSinceReferenceDate: center) }
        var middle: Double { along.midpoint }

        subscript(label text: SeriesText<Position>) -> String { LocalizedStringResource("\(text.heading(observation.position)); \(name)", bundle: .module).resolved(in: text.locale) }

        subscript(reading text: SeriesText<Position>) -> String {
            LocalizedStringResource("\(text.values.title.resolved(in: text.locale)): \(text.value(observation.value))", bundle: .module).resolved(in: text.locale)
        }
    }

    struct Slice: Equatable, Sendable {
        private(set) var lines: [Mark] = []
        private(set) var bridges: [Mark] = []
        private(set) var points: [Mark] = []
        private(set) var bars: [Mark] = []
        private(set) var span: ClosedRange<Double>?
        let positionFloor: Double?
        let valueFloor: Double?

        var segments: [Position.PrimitivePlottable: [Mark]] { Dictionary(grouping: bars, by: \.observation.position) }
        var baseline: Double { valueFloor ?? 0 }
        var center: KeyPath<Mark, Double> { positionFloor == nil ? \.center : \.across.logarithmicMidpoint }
        var middle: KeyPath<Mark, Double> { valueFloor == nil ? \.middle : \.along.logarithmicMidpoint }

        init(
            _ data: ChartData<Position>, style: SeriesPlotStyle, visible: ClosedRange<Double>?, columns: Int, size: CGSize, filling: CGFloat, symbolSize: CGFloat = ChartStyle.Marks().symbolSize,
            projection: (@Sendable (Double) -> Double)? = nil, positionFloor: Double? = nil, valueFloor: Double? = nil
        ) {
            func marked(_ rows: [ChartData<Position>.Observation], decoration: Bool = false) -> [Mark] {
                rows.map { row in
                    Mark(
                        observation: row, name: data.series[row.source.series].name, across: row.offset...row.offset, along: row.value...row.value,
                        isDecoration: decoration || visible?.contains(row.offset) == false)
                }
            }
            (self.positionFloor, self.valueFloor) = (positionFloor, valueFloor)
            switch style {
            case .points: points = marked(data.samples(in: visible))
            case .bars(_, let stacking):
                let all = data.bars(inBands: data.isBanded(on: style.positionAxis), stacking: stacking, filling: Double(filling), positionFloor: positionFloor, valueFloor: valueFloor)
                bars = visible.map { range in all.filter { range.overlaps($0.across) } } ?? all
                span = all.lazy.map(\.along).reduce(ClosedRange<Double>?.none) { held, next in
                    let low = min(held?.lowerBound ?? 0, next.lowerBound)
                    return low...max(held?.upperBound ?? 0, next.upperBound)
                }
            case .line(let interpolation, _, _, let shown, let extrema):
                let marks = data.lineMarks(in: visible, columns: columns, neighbors: interpolation == .linear ? 1 : 2, marksExtremes: extrema, projection: projection)
                let decorates =
                    switch shown {
                    case .all: true
                    case .spaced(let minimum): marks.spacing(over: visible ?? data.offsetRange, across: size.width, projection: projection).map { $0 >= (minimum ?? symbolSize) } ?? true
                    case .isolated: false
                    }
                lines = marked(marks.lines)
                bridges = marked(marks.bridges, decoration: true)
                let dots = marked(decorates ? marks.lines : marks.highlights, decoration: true)
                points = decorates ? dots + marked(marks.isolated) : marked(marks.isolated) + dots
            }
        }
    }

    private struct Track<X: Plottable> {
        let place: KeyPath<Mark, X>
        let start: KeyPath<Mark, X>
        let end: KeyPath<Mark, X>
        let plotted: (Double) -> X
    }

    private let data: ChartData<Position>
    private let text: SeriesText<Position>
    private let titles: (position: Text, value: Text, series: Text)
    private let style: SeriesPlotStyle
    private let guides: [(guide: ChartGuide<Position>, place: Double)]
    private let chartStyle: ChartStyle.Marks
    private let theme: Theme
    private let symbols: [Int: ChartSeriesStyle.Symbol]
    private let strokes: [StrokeStyle]
    let rows: Slice

    public init(
        _ data: ChartData<Position>, positions: LocalizedStringResource, values: LocalizedStringResource, series: LocalizedStringResource? = nil, style: SeriesPlotStyle = .line(),
        guides: [ChartGuide<Position>] = [], visible: ClosedRange<Position.PrimitivePlottable>? = nil, columns: Int? = nil, plotSize: CGSize = .zero, differentiatesWithoutColor: Bool = false,
        chartStyle: ChartStyle = ChartStyle(), theme: Theme = .default, projection: (@Sendable (Double) -> Double)? = nil, positionFloor: Double? = nil, valueFloor: Double? = nil
    ) {
        func floor(_ value: Double) -> Double? { value > 0 && value.isFinite ? value : nil }
        let (positionFloor, valueFloor) = (positionFloor.flatMap(floor), valueFloor.flatMap(floor))
        let (data, axes) = data.projected(for: style, positions: .init(positionFloor == nil ? .linear : .logarithmic), values: .init(valueFloor == nil ? .linear : .logarithmic), within: visible)
        let text = SeriesText(
            positions: ChartDimension<Position>(positions), values: ChartDimension<Double>(values), domain: data.positions, locale: .current, calendar: .current, supplied: data.supplied)
        let limits = visible.flatMap { range in [range.lowerBound, range.upperBound].compactMap { end in data.offset(of: end, on: style.positionAxis) }.extent }
        let settings = chartStyle.marks
        let budget = columns ?? settings.columns(for: data.series.count, across: plotSize.width)
        self.init(
            data, text: text, series: series ?? LocalizedStringResource("Series", bundle: .module), style: style, guides: guides,
            rows: Slice(
                data, style: style, visible: limits, columns: budget, size: plotSize, filling: settings.barFillRatio, symbolSize: settings.symbolSize,
                projection: projection ?? axes.position.transform, positionFloor: axes.position.projection == .linear ? nil : positionFloor,
                valueFloor: axes.value.projection == .linear ? nil : valueFloor), differentiatesWithoutColor: differentiatesWithoutColor, chartStyle: settings, theme: theme)
    }

    init(
        _ data: ChartData<Position>, text: SeriesText<Position>, series: LocalizedStringResource, style: SeriesPlotStyle, guides: [ChartGuide<Position>], rows: Slice, differentiatesWithoutColor: Bool,
        chartStyle: ChartStyle.Marks, theme: Theme
    ) {
        (self.data, self.text, self.style, self.rows, self.chartStyle, self.theme) = (data, text, style, rows, chartStyle, theme)
        self.guides = guides.compactMap { guide in
            data.place(of: guide.anchor, on: style.positionAxis).flatMap { place, level in
                let floor = level ? rows.valueFloor : rows.positionFloor
                return floor == nil || place > 0 ? (guide, place) : nil
            }
        }
        titles = (Text(text.positions.title), Text(text.values.title), Text(series))
        symbols = data.symbols(differentiatesWithoutColor: differentiatesWithoutColor)
        let cues = differentiatesWithoutColor && !chartStyle.seriesDashPatterns.isEmpty ? chartStyle.seriesDashPatterns : [[]]
        strokes = zip(data.series, cues.cycled()).map { held, cue in Self.stroke(held.style.lineWidth ?? chartStyle.lineWidth, dash: held.style.dash ?? cue) }
    }

    private var isUpright: Bool { style.positionAxis == .horizontal }
    private var isBanded: Bool { data.isBanded(on: style.positionAxis) }
    private var share: CGFloat { min(1, max(0, chartStyle.barFillRatio)) }
    private var symbolSize: CGSize { CGSize(width: chartStyle.symbolSize, height: chartStyle.symbolSize) }
    private var value: PlottableProjection<Mark, Double> { .value(titles.value, \.observation.value) }
    private var series: PlottableProjection<Mark, ChartBand> { .value(titles.series, \.series) }

    public var body: some ChartContent { content(.drawn) }

    @ChartContentBuilder func content(_ part: Part) -> some ChartContent {
        switch Position.PrimitivePlottable.self {
        case is String.Type: content(part, on: Track(place: \.observation.position, start: \.observation.position, end: \.observation.position) { data.supplied[Int($0)] })
        case _ where !isUpright: content(part, on: Track(place: \.band, start: \.band, end: \.band) { ChartBand(Int($0)) })
        case is Date.Type: content(part, on: Track(place: \.centerDate, start: \.startDate, end: \.endDate, plotted: Date.init(timeIntervalSinceReferenceDate:)))
        default: content(part, on: Track(place: rows.center, start: \.across.lowerBound, end: \.across.upperBound) { $0 })
        }
    }

    @ChartContentBuilder private func content<X: Plottable>(_ part: Part, on track: Track<X>) -> some ChartContent {
        switch (part, style) {
        case (.captions, _): dots([rows.lines.first, rows.bars.first, rows.points.first].compactMap(\.self), at: value, on: track).foregroundStyle(by: series).opacity(0).accessibilityHidden(true)
        case (_, .bars(_, let stacking?)) where style.usesNativeStack: nativeBars(stacking, on: track)
        case (_, .bars(_, let stacking)): bars(grouped: stacking == nil, on: track)
        case (_, .line(let interpolation, let area, _, _, _)):
            lines(interpolation: interpolation.method, area: area, on: track)
            points(on: track)
        case (_, .points): points(on: track)
        }
        ForEach(guides.enumerated(), id: \.offset) { _, entry in rule(for: entry.guide, at: entry.place, in: part, on: track) }
    }

    private func labeled(_ marks: some VectorizedChartContent<Mark>) -> some VectorizedChartContent<Mark> {
        marks.foregroundStyle(by: series).accessibilityLabel(\.[label: text]).accessibilityValue(\.[reading: text]).accessibilityHidden(\.isDecoration)
    }

    private func dots<X: Plottable>(_ marks: [Mark], at level: PlottableProjection<Mark, Double>, on track: Track<X>) -> some VectorizedChartContent<Mark> {
        let place: PlottableProjection<Mark, X> = .value(titles.position, track.place)
        return isUpright ? PointPlot(marks, x: place, y: level) : PointPlot(marks, x: level, y: place)
    }

    // --- [BARS]

    @ChartContentBuilder private func nativeBars<X: Plottable>(_ stacking: MarkStackingMethod, on track: Track<X>) -> some ChartContent {
        if symbols.isEmpty {
            let place: PlottableProjection<Mark, X> = .value(titles.position, track.place)
            let bars = isUpright ? BarPlot(rows.bars, x: place, y: value, width: .ratio(share), stacking: stacking) : BarPlot(rows.bars, x: value, y: place, height: .ratio(share), stacking: stacking)
            labeled(bars).cornerRadius(0)
        } else {
            ForEach(rows.bars, id: \.observation.source) { bar in
                nativeBar(bar, stacking: stacking, on: track).foregroundStyle(by: .value(titles.series, bar.series)).cornerRadius(0).accessibilityLabel(Text(verbatim: bar[label: text]))
                    .accessibilityValue(Text(verbatim: bar[reading: text])).accessibilityHidden(bar.isDecoration).annotation(position: .overlay) {
                        symbols[bar.observation.series].map { symbol in symbol.shape.fill(theme.colors.canvas).frame(width: symbolSize.width, height: symbolSize.height).accessibilityHidden(true) }
                    }
            }
        }
    }

    private func nativeBar<X: Plottable>(_ bar: Mark, stacking: MarkStackingMethod, on track: Track<X>) -> BarMark {
        let place = PlottableValue.value(titles.position, bar[keyPath: track.place])
        let level = PlottableValue.value(titles.value, bar.observation.value)
        return isUpright ? BarMark(x: place, y: level, width: .ratio(share), stacking: stacking) : BarMark(x: level, y: place, height: .ratio(share), stacking: stacking)
    }

    @ChartContentBuilder private func bars<X: Plottable>(grouped: Bool, on track: Track<X>) -> some ChartContent {
        let place: PlottableProjection<Mark, X> = .value(titles.position, track.place)
        let low: PlottableProjection<Mark, Double> = .value(titles.value, \.along.lowerBound)
        let high: PlottableProjection<Mark, Double> = .value(titles.value, \.along.upperBound)
        let marked = (isBanded && grouped) || !symbols.isEmpty ? Dictionary(grouping: rows.bars, by: \.observation.series) : [:]
        if !isBanded {
            labeled(RectanglePlot(rows.bars, xStart: .value(titles.position, track.start), xEnd: .value(titles.position, track.end), yStart: low, yEnd: high)).cornerRadius(0)
        } else {
            let bars = grouped ? data.series.flatMap { held in marked[held.id] ?? [] } : rows.bars
            let width: CGFloat = !grouped || marked.count > 1 ? share : 1
            let bands = isUpright ? BarPlot(bars, x: place, yStart: low, yEnd: high, width: .ratio(width)) : BarPlot(bars, xStart: low, xEnd: high, y: place, height: .ratio(width))
            positioned(labeled(bands), grouped: grouped).cornerRadius(0)
        }
        ForEach(data.series, id: \.id) { held in
            symbols[held.id].map { symbol in
                let marks = dots(marked[held.id] ?? [], at: .value(titles.value, rows.middle), on: track)
                return positioned(marks, grouped: grouped).foregroundStyle(theme.colors.canvas).symbol(symbol.shape).symbolSize(symbolSize).accessibilityHidden(true)
            }
        }
    }

    @ChartContentBuilder private func positioned(_ marks: some VectorizedChartContent<Mark>, grouped: Bool) -> some ChartContent {
        if grouped, isBanded { marks.position(by: series, axis: style.positionAxis, span: .ratio(share)) } else { marks }
    }

    // --- [LINES_AND_POINTS]

    @ChartContentBuilder private func lines<X: Plottable>(interpolation: InterpolationMethod, area: Bool, on track: Track<X>) -> some ChartContent {
        let place: PlottableProjection<Mark, X> = .value(titles.position, track.place)
        let run: PlottableProjection<Mark, ChartBand> = .value(Text("Run", bundle: .module), \.run)
        let baseline: PlottableProjection<Mark, Double> = .value(titles.value, rows.baseline)
        AreaPlot(area ? rows.lines : [], x: place, yStart: baseline, yEnd: value, series: run).foregroundStyle(by: series).interpolationMethod(interpolation).opacity(chartStyle.areaFillOpacity)
            .accessibilityHidden(true)
        LinePlot(rows.bridges, x: place, y: value, series: run).interpolationMethod(.linear).foregroundStyle(theme.colors.secondary).lineStyle(guideStroke()).accessibilityHidden(true)
        ForEach(rows.lines.chunked(on: \.observation.series), id: \.0) { _, marks in
            let index = marks[marks.startIndex].observation.source.series
            labeled(LinePlot(marks, x: place, y: value, series: run)).lineStyle(strokes[index]).interpolationMethod(interpolation)
        }
    }

    @ChartContentBuilder private func points<X: Plottable>(on track: Track<X>) -> some ChartContent {
        if symbols.isEmpty {
            labeled(dots(rows.points, at: value, on: track)).symbol(.circle).symbolSize(symbolSize)
        } else {
            let points = Dictionary(grouping: rows.points, by: \.observation.series)
            ForEach(data.series, id: \.id) { held in labeled(dots(points[held.id] ?? [], at: value, on: track)).symbol(symbols[held.id]?.shape ?? .circle).symbolSize(symbolSize) }
        }
    }

    // --- [GUIDES]

    private static func stroke(_ width: CGFloat, dash: [CGFloat]) -> StrokeStyle { StrokeStyle(lineWidth: width, dash: dash.filter { $0.isFinite && $0 > 0 }) }

    private func guideStroke(_ guide: ChartGuide<Position>? = nil) -> StrokeStyle {
        let dash = guide?.dash ?? chartStyle.guideDashPattern ?? [theme.spacing.xxs, theme.spacing.xxs]
        return Self.stroke(guide?.lineWidth ?? chartStyle.guideLineWidth, dash: dash)
    }

    @ChartContentBuilder private func rule<X: Plottable>(for guide: ChartGuide<Position>, at place: Double, in part: Part, on track: Track<X>) -> some ChartContent {
        let stroke = guideStroke(guide)
        let ink = part == .captions ? AnyShapeStyle(SwiftUI.Color.clear) : AnyShapeStyle(theme.colors[guide.tone])
        let caption = (part == .printed ? nil : guide.label).map { label in Text(label).font(theme.typography.caption2).foregroundStyle(theme.colors[guide.tone]) }
        switch guide.anchor {
        case .after where isBanded:
            let band = PlottableValue.value(titles.position, track.plotted(place))
            (isUpright ? RectangleMark(x: band, width: .ratio(1)) : RectangleMark(y: band, height: .ratio(1))).foregroundStyle(.clear).annotation(
                position: .overlay, alignment: isUpright ? .trailing : .bottom, spacing: 0
            ) { context in
                let end = CGPoint(x: isUpright ? 0 : context.targetSize.width, y: isUpright ? context.targetSize.height : 0)
                Path { path in path.addLines([.zero, end]) }.stroke(ink, style: stroke).frame(width: end.x, height: end.y).overlay(alignment: .topLeading) { caption?.fixedSize() }
            }.accessibilityHidden(true)
        default:
            let line =
                switch (isUpright, guide.anchor.isLevel) {
                case (true, true): RuleMark(y: .value(titles.value, place))
                case (true, false): RuleMark(x: .value(titles.position, track.plotted(place)))
                case (false, true): RuleMark(x: .value(titles.value, place))
                case (false, false): RuleMark(y: .value(titles.position, track.plotted(place)))
                }
            line.foregroundStyle(ink).lineStyle(stroke).annotation(position: .top, alignment: .leading) { caption }.accessibilityHidden(true)
        }
    }
}

extension SeriesMarks {
    struct Trace: Equatable, Sendable {
        let stroke: StrokeStyle
        let ink: EffectColor
        var places: [SIMD2<Double>] = []
    }

    struct Columns: Sendable {
        let values: [[Double]]
        let buffers: [ChartColumn]
    }

    struct Drawing: Equatable, Sendable {
        let frame: ChartFrame
        let scale: SIMD2<Double>
        let rows: Slice
        let style: SeriesPlotStyle
        let settings: ChartStyle.Marks
        let symbols: [Int: ChartSeriesStyle.Symbol]
        let pens: [Trace]
        let bridge: Trace
        let rules: [Trace]
        let canvas: EffectColor

        @concurrent func prepared(on device: any MTLDevice, reusing previous: [Columns]) async throws(RenderingError) -> (layers: [any ChartLayer], columns: [Columns]) {
            let (position, value) = style.positionAxis == .vertical ? (frame.up, frame.across) : (frame.across, frame.up)
            var keys: [Double: Position.PrimitivePlottable] = [:]
            var positions: [Double: Double] = [:]
            var values: [Double: Double] = [:]
            func retains<Key: Equatable>(_ key: Key, at projected: Double?, in slots: inout [Double: Key]) -> Bool { projected.map { (slots.updateValue(key, forKey: $0) ?? key) == key } ?? false }
            func distinct(_ mark: Mark) -> Bool {
                let row = mark.observation
                let slot = position.share(of: row.offset)
                return retains(row.position, at: slot, in: &keys) && retains(row.offset, at: slot, in: &positions) && retains(row.value, at: value.share(of: row.value), in: &values)
            }
            func fits(_ edges: ClosedRange<Double>, on axis: ChartAxis, in slots: inout [Double: Double]) -> Bool {
                retains(edges.lowerBound, at: axis.share(of: edges.lowerBound), in: &slots) && retains(edges.upperBound, at: axis.share(of: edges.upperBound), in: &slots)
            }
            let drawable =
                rows.lines.allSatisfy(distinct) && rows.points.allSatisfy { $0.isDecoration || distinct($0) }
                && rows.bars.allSatisfy { distinct($0) && fits($0.across, on: position, in: &positions) && fits($0.along, on: value, in: &values) }
                && (style.lineOptions?.area != true || retains(rows.baseline, at: value.share(of: rows.baseline), in: &values))
            return drawable ? try uploaded(on: device, reusing: previous) : ([], [])
        }

        private func uploaded(on device: any MTLDevice, reusing previous: [Columns]) throws(RenderingError) -> (layers: [any ChartLayer], columns: [Columns]) {
            let (interpolation, isLevel, inks) = (style.lineOptions?.interpolation ?? .linear, style.positionAxis == .vertical, pens.map(\.ink))
            var cache: [Columns] = []
            func packed(_ groups: [[Double]]) throws(RenderingError) -> [ChartColumn] {
                try RenderingError.checkCancellation()
                let index = cache.count
                let same = previous.indices.contains(index) && previous[index].values == groups
                let columns = same ? previous[index] : Columns(values: groups, buffers: try ChartColumn.packed(groups, on: device))
                cache.append(columns)
                return columns.buffers
            }
            func lines(_ traces: [Trace], bands: [SeriesLayer.Band] = []) throws(RenderingError) -> [any ChartLayer] {
                switch traces {
                case []: return []
                default:
                    let across = try packed(traces.map { $0.places.map(\.x) })
                    let up = try packed(traces.map { $0.places.map(\.y) })
                    let strokes = traces.enumerated().map { index, trace in SeriesLayer.Line(up[index], across: across[index], stroke: trace.stroke, color: trace.ink) }
                    return [SeriesLayer(strokes, bands: bands)]
                }
            }
            func column(_ marks: [Mark], _ value: (Mark) -> Double) throws(RenderingError) -> ChartColumn { try packed([marks.map(value)])[0] }
            func placed(_ marks: [Mark], _ place: KeyPath<Mark, Double>, _ level: KeyPath<Mark, Double>) throws(RenderingError) -> (across: ChartColumn, up: ChartColumn) {
                let place = try column(marks) { $0[keyPath: place] }
                let level = try column(marks) { $0[keyPath: level] }
                return isLevel ? (level, place) : (place, level)
            }
            func colored(_ marks: [Mark]) throws(RenderingError) -> ChartChannel { .colors(try column(marks) { mark in Double(mark.observation.source.series) }, of: inks) }
            func bars() throws(RenderingError) -> BarLayer {
                let (low, high) = (try placed(rows.bars, \.across.lowerBound, \.along.lowerBound), try placed(rows.bars, \.across.upperBound, \.along.upperBound))
                return BarLayer(ChartRows(across: low.across, up: low.up, acrossEnd: high.across, upEnd: high.up, color: try colored(rows.bars)))
            }
            func dots(_ marks: [Mark]) throws(RenderingError) -> MarkLayer {
                let cues = ChartSeriesStyle.Symbol.allCases
                let indices = symbols.mapValues { symbol in Double(cues.firstIndex(of: symbol) ?? 0) }
                let place = try placed(marks, rows.center, rows.middle)
                let kinds = try column(marks) { mark in indices[mark.observation.series, default: 0] }
                let color = try rows.bars.isEmpty ? colored(marks) : .color(canvas)
                return MarkLayer(
                    ChartRows(across: place.across, up: place.up, shape: kinds, radius: .number(Double(settings.symbolSize) / 2), color: color),
                    shapes: cues.map { cue in
                        switch cue {
                        case .circle: .disk
                        case .square: .square
                        case .diamond: .diamond
                        case .triangle: .triangle
                        case .pentagon: .polygon(5)
                        case .plus: .plus
                        case .cross: .cross
                        case .asterisk: .polygon(6, inset: 0.7)
                        }
                    })
            }
            let runs = rows.lines.chunked(on: \.observation.run)
            let gaps = rows.bridges.chunked(on: \.observation.run)
            let limit = min(device.maxBufferLength / MemoryLayout<Double>.stride, Int(UInt32.max) - runs.count)
            let parts = interpolation.maximumParts(in: settings)
            try RenderingError.require([runs.count, gaps.count, rules.count].allSatisfy { UInt16(exactly: $0) != nil }, .parameters)
            try RenderingError.require(parts > 0 && rows.lines.count <= limit / parts && rows.bridges.count <= limit && rows.bars.count <= limit && rows.points.count <= limit, .parameters)
            func points(_ run: ArraySlice<Mark>) -> [SIMD2<Double>] { run.map { mark in SIMD2(mark.observation.offset, mark.observation.value) } }
            let measured = try runs.map { _, run throws(RenderingError) -> Trace in
                try RenderingError.checkCancellation()
                let pen = pens[run[run.startIndex].observation.source.series]
                let vertices = interpolation.vertices(through: points(run), scale: scale, settings: settings)
                try RenderingError.require(vertices.allSatisfy { point in point.x.isFinite && point.y.isFinite }, .parameters)
                return Trace(stroke: pen.stroke, ink: pen.ink, places: vertices)
            }
            let bridges = gaps.map { _, run in Trace(stroke: bridge.stroke, ink: bridge.ink, places: points(run)) }
            let bands = (style.lineOptions?.area == true ? measured : []).enumerated().map { offset, line in
                SeriesLayer.Band(upper: offset, level: rows.baseline, colors: ColorScale(0...1, colors: [line.ink.opacity(settings.areaFillOpacity)]))
            }
            let marks = rows.bars.isEmpty ? rows.points : rows.bars.filter { bar in symbols[bar.observation.series] != nil }
            let shapes: [any ChartLayer] = try (rows.bars.isEmpty ? [] : [bars()]) + (marks.isEmpty ? [] : [dots(marks)])
            let layers = try lines(bridges) + lines(measured, bands: bands) + shapes + lines(rules)
            return (layers, cache)
        }
    }

    func drawing(on plot: ChartFrame, over size: CGSize, widenedBy margin: CGFloat, palette: ResolvedPalette) -> Drawing {
        let frame = plot.widened(by: margin, around: size)
        let ids = data.series.map(\.id)
        let inks = palette.chartColors(for: ids, overrides: data.statedColors).map { EffectColor.stated($0.swiftUIColor) }
        let rules = guides.map { guide, place in
            let ends: [SIMD2<Double>] =
                guide.anchor.isLevel == isUpright ? [SIMD2(frame.across.lowest, place), SIMD2(frame.across.highest, place)] : [SIMD2(place, frame.up.lowest), SIMD2(place, frame.up.highest)]
            return Trace(stroke: guideStroke(guide), ink: EffectColor(palette[guide.tone]), places: ends)
        }
        func factor(_ length: CGFloat, _ axis: ChartAxis) -> Double { axis.highest == axis.lowest ? 0 : Double(length) / (axis.highest - axis.lowest) }
        let scale = SIMD2(factor(size.width, plot.across), factor(size.height, plot.up))
        return Drawing(
            frame: frame, scale: scale, rows: rows, style: style, settings: chartStyle, symbols: symbols, pens: zip(strokes, inks).map { stroke, ink in Trace(stroke: stroke, ink: ink) },
            bridge: Trace(stroke: guideStroke(), ink: EffectColor(palette[.secondary])), rules: rules, canvas: EffectColor(palette[.canvas]))
    }
}

public enum SeriesPlotStyle: Equatable, Sendable {
    public enum Interpolation: Hashable, Sendable {
        case linear, monotone, stepStart, stepCenter, stepEnd
        case cardinal(tension: CGFloat = 0)
        case catmullRom(alpha: CGFloat = 0.5)
    }

    public enum Points: Hashable, Sendable {
        case isolated
        case all
        case spaced(by: CGFloat? = nil)
    }

    case points
    case bars(axis: Axis = .vertical, stacking: MarkStackingMethod? = nil)
    case line(interpolation: Interpolation = .linear, area: Bool = false, minimumPointSpacing: CGFloat? = nil, points: Points = .isolated, showsExtrema: Bool = false)

    var lineOptions: (interpolation: Interpolation, area: Bool, spacing: CGFloat?)? {
        switch self {
        case .bars, .points: nil
        case .line(let interpolation, let area, let spacing, _, _): (interpolation, area, spacing)
        }
    }

    var positionAxis: Axis {
        switch self {
        case .bars(.horizontal, _): .vertical
        case .bars(.vertical, _), .line, .points: .horizontal
        }
    }

    var usesNativeStack: Bool {
        switch self {
        case .bars(_, .center?), .bars(_, .normalized?): true
        default: false
        }
    }
}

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

    fileprivate func maximumParts(in settings: ChartStyle.Marks) -> Int {
        switch self {
        case .linear: 1
        case .stepStart, .stepEnd: 2
        case .stepCenter: 3
        case .monotone, .cardinal, .catmullRom: max(1, settings.maximumCurveSegments)
        }
    }

    fileprivate func vertices(through points: [SIMD2<Double>], scale: SIMD2<Double>, settings: ChartStyle.Marks) -> [SIMD2<Double>] {
        let edges = points.adjacentPairs()
        switch self {
        case .linear: return points
        case .stepStart: return points.prefix(1) + edges.flatMap { from, to in [SIMD2(from.x, to.y), to] }
        case .stepEnd: return points.prefix(1) + edges.flatMap { from, to in [SIMD2(to.x, from.y), to] }
        case .stepCenter:
            return points.prefix(1)
                + edges.flatMap { from, to -> [SIMD2<Double>] in
                    let middle = (min(from.x, to.x)...max(from.x, to.x)).midpoint
                    return [SIMD2(middle, from.y), SIMD2(middle, to.y), to]
                }
        case .monotone, .cardinal, .catmullRom:
            let steps = edges.map { from, to in to - from }
            let handles = handles(between: steps, scale: scale)
            let maximum = maximumParts(in: settings)
            let curve = steps.indices.flatMap { index in
                let step = steps[index]
                let way = step * scale
                let length: Double = (way * way).sum().squareRoot()
                let desired = Int(exactly: (length / settings.curveSegmentLength).rounded(.up)) ?? maximum
                let parts = min(max(desired, 1), maximum)
                let (one, other) = (handles[index].after, step - handles[index + 1].before)
                return (1...parts).lazy.map { part -> SIMD2<Double> in
                    let share = Double(part) / Double(parts)
                    let rest = 1 - share
                    let bend: SIMD2<Double> = (3 * rest * share) * (rest * one + share * other)
                    let delta: SIMD2<Double> = bend + (share * share * share) * step
                    return part == parts ? points[index + 1] : points[index] + delta
                }
            }
            return points.prefix(1) + curve
        }
    }

    private func handles(between steps: [SIMD2<Double>], scale: SIMD2<Double>) -> [(before: SIMD2<Double>, after: SIMD2<Double>)] {
        func span(_ way: SIMD2<Double>, alpha: CGFloat) -> Double { pow((way * scale * way * scale).sum(), Double(alpha) / 2) }
        func rise(_ step: SIMD2<Double>) -> Double { step.x == 0 ? 0 : step.y / step.x }
        func end(_ step: SIMD2<Double>?, beside handle: SIMD2<Double>?) -> SIMD2<Double> {
            let sloped = step.map { step in handle.map { handle in SIMD2(handle.x, (step.y - handle.y) / 2) } ?? step / 3 }
            return self == .monotone ? sloped ?? .zero : .zero
        }
        let inner = steps.adjacentPairs().map { behind, ahead -> (before: SIMD2<Double>, after: SIMD2<Double>) in
            switch self {
            case .cardinal(let tension):
                let reach: SIMD2<Double> = (1 - Double(tension)) / 6 * (behind + ahead)
                return (reach, reach)
            case .catmullRom(let alpha):
                let (former, next) = (span(behind, alpha: alpha), span(ahead, alpha: alpha))
                let turn: SIMD2<Double> = (former * former) * ahead + (next * next) * behind
                return former > 0 && next > 0 ? (turn / (3 * next * (former + next)), turn / (3 * former * (former + next))) : (.zero, .zero)
            case .linear, .stepStart, .stepCenter, .stepEnd, .monotone:
                let (former, next) = (rise(behind), rise(ahead))
                let mean: Double = behind.x + ahead.x == 0 ? 0 : (former * ahead.x + next * behind.x) / (behind.x + ahead.x)
                let slope: Double = former * next <= 0 ? 0 : copysign(2 * min(abs(former), abs(next), abs(mean) / 2), former)
                return (behind.x / 3 * SIMD2(1, slope), ahead.x / 3 * SIMD2(1, slope))
            }
        }
        return [(.zero, end(steps.first, beside: inner.first?.before))] + inner + [(end(steps.last, beside: inner.last?.after), .zero)]
    }
}

@MemberwiseInit(.public, optionalsDefaultNil: true) public struct ChartGuide<Position: Plottable & Sendable>: Sendable {
    public enum Anchor: Sendable {
        case at(Position)
        case after(Position)
        case value(Double)

        var isLevel: Bool {
            switch self {
            case .value: true
            case .at, .after: false
            }
        }
    }

    @Init(label: "_") public let anchor: Anchor
    public var tone: SolvedColorScheme.Role = .secondary
    public var label: LocalizedStringResource?
    public var lineWidth: CGFloat?
    public var dash: [CGFloat]?
}
