internal import Canvas
internal import Charts
internal import Color
internal import Foundation
internal import Interface
internal import Pointer
internal import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

struct ResponseChart: View {
    let plot: ResponsePlot
    let entry: FocusState<PointerBar.Parameter?>.Binding
    @Binding var highlight: PointerBar.Parameter?
    @Binding var selected: PointerBar.Parameter?
    @Environment(\.chartStyle) private var style
    @Environment(\.locale) private var locale
    @Environment(\.theme) private var theme
    @Environment(\.hairlineWidth) private var hairline

    @Binding var active: PointerBar.Parameter?

    var body: some View {
        let readings = SampledChartReadings(plot.data.values, position: \.input, series: [(\.value, AnyShapeStyle(.theme(.primary)))], reading: plot.reading)
        let (x, y, axisInset, height) = layout
        let value = ChartDimension<Double>(plot.response, text: { [quantity = plot.quantity] reading, locale in quantity.text(reading, in: locale) })
        let inset = style.inspection.markSize / 2 + style.inspection.ringWidth
        let inspect = active == nil && highlight == nil
        Chart {
            guides
            curves
        }.chartXScale(domain: plot.domain, range: .plotDimension(padding: inset), type: x.type).chartYScale(
            domain: plot.range, range: .plotDimension(startPadding: axisInset + inset, endPadding: inset), type: y.type
        ).chartXAxis {
            switch x.ticks {
            case let ticks?:
                AxisMarks(values: ticks) { _ in
                    AxisGridLine(stroke: .init(lineWidth: hairline))
                    AxisValueLabel()
                }
            case nil: AxisMarks(values: .automatic) { mark in AxisValueLabel { mark.as(Double.self).map { value in Text("\(value, format: .number) \(Text(plot.unit))") } } }
            }
        }.chartYAxis {
            AxisMarks(position: .leading, values: y.ticks ?? [plot.range.lowerBound, plot.range.upperBound]) { mark in
                AxisValueLabel { mark.as(Double.self).map { Text(verbatim: plot.quantity.text($0, in: locale)) } }
            }
            let pixels = plot.guides.filter { $0.pixels != nil && plot.range.contains($0.position) }
            AxisMarks(position: .trailing, values: pixels.map(\.position)) { mark in AxisValueLabel { pixels.first { $0.position == mark.as(Double.self) }?.pixels.map(pixelLabel) } }
        }.chartLegend(.hidden).chartPlotStyle { $0.clipped() }.chartAudioGraph(
            for: plot.data.audio, positions: ChartDimension(plot.unit), values: value, positionScale: x, valueScale: y, positionDomain: plot.domain, valueDomain: plot.range
        ).chartDescription(plot.response, summary: summary).chartPlotBackground { context, area, proxy in
            let band = area.divided(atDistance: theme.spacing.lg, from: .maxYEdge).slice
            func x(_ value: Double) -> CGFloat? { proxy.position(forX: value) }
            context.drawHistogram(
                plot.ridge, in: band, domain: plot.domain, range: \.speeds, height: \.height, spacing: hairline, fill: .color(.secondary.opacity(style.marks.areaFillOpacity)),
                emphasis: .color(.secondary.opacity(theme.controls.disabledOpacity)), highlighted: { bin in plot.zones.contains { $0.overlaps(bin.speeds) } }, project: x)
            context.drawTicks(plot.data.reportTicks, from: band.minY, width: hairline, with: .color(.secondary), position: { x($0.speed) }) { tick in
                tick.count.nonzeroBitCount == 1 ? theme.spacing.md : theme.spacing.xs
            }
            let limit = x(plot.domain.lowerBound) ?? area.minX
            let floor = plot.floor.flatMap(x) ?? limit
            let region = CGRect(x: min(limit, floor), y: area.minY, width: abs(limit - floor), height: area.height)
            context.hatch(region, spacing: theme.spacing.sm, lineWidth: hairline, color: .secondary.opacity(theme.controls.disabledOpacity))
        }.chartInspection(readings, pinsOnTap: false, showsCallout: true).chartHandles(plot.handles, selection: $selected, hovered: hover, active: $active, onEdit: { entry.wrappedValue = $0 })
            .chartStyle { [theme] style in
                style.inspection.handleColor = theme.colors.primary
                style.inspection.handleFill = theme.colors.primary
                style.inspection.showsHover = inspect
            }.frame(height: height).padding(.horizontal, theme.spacing.contentPadding).padding(.vertical, theme.spacing.sm)
    }

    private var layout: (x: ChartScale<Double>, y: ChartScale<Double>, axisInset: CGFloat, height: CGFloat) {
        switch plot.quantity {
        case .gain, .points: (.logarithmic(in: plot.domain), .logarithmic(in: plot.range), theme.spacing.lg + theme.spacing.md, style.plotHeight)
        case .share: (ChartScale(), ChartScale(ticks: [plot.range.upperBound]), 0, style.compactPlotHeight)
        }
    }

    private func pixelLabel(_ number: Double) -> some View {
        func label(_ pixels: Double) -> Text { pixels < 1 ? Text("1/\((1 / pixels).rounded(), format: .number)") : Text(pixels, format: .number) }
        return ZStack(alignment: .leading) {
            ForEach(plot.guides.compactMap(\.pixels), id: \.self) { label($0).hidden().accessibilityHidden(true) }
            label(number).foregroundStyle(.theme(number == 1 ? .primary : .muted))
        }.monospacedDigit().help(Text("\(number, format: .number) pixels per count"))
    }

    private var summary: LocalizedStringResource? {
        switch plot.quantity {
        case .gain where plot.data.runs.contains(where: { $0.first?.skips == true }): "Dashed sections skip pixels. Orange marks skips in your precision range."
        case .points where plot.cliff != nil: "The band spans the second step and steady scrolling. The horizontal line marks the first step."
        case .gain, .points, .share: plot.data.values.first?.system.map { _ in "The dotted line shows the System response." }
        }
    }

    private var hover: Binding<PointerBar.Parameter?> {
        Binding(
            get: {
                let focused = active ?? highlight ?? entry.wrappedValue
                return plot.rise != nil && focused == .acceleration ? .knee : focused
            }, set: { highlight = $0 })
    }

    @ChartContentBuilder private var guides: some ChartContent {
        ForEach(plot.guides, id: \.position) { guide in
            RuleMark(y: .value("Gain", guide.position)).lineStyle(StrokeStyle(lineWidth: hairline)).foregroundStyle(.theme(guide.pixels == 1 ? .secondary : .borderSubtle))
        }
        ForEach(Array(Set(plot.rules)).sorted(), id: \.self) { value in RuleMark(x: .value("Input", value)).lineStyle(StrokeStyle(lineWidth: hairline)).foregroundStyle(.theme(.muted)) }
        plot.cliff.map { cliff in RuleMark(x: .value("Acceleration starts", cliff)).lineStyle(StrokeStyle(lineWidth: hairline)).foregroundStyle(.theme(.secondary)) }
        plot.ceiling.map { ceiling in
            RuleMark(xStart: .value("Knee", ceiling.from), xEnd: .value("Roll-off", ceiling.to), y: .value("Limit", ceiling.value)).lineStyle(StrokeStyle(lineWidth: hairline)).foregroundStyle(
                .theme(.secondary))
        }
    }

    @ChartContentBuilder private var curves: some ChartContent {
        plot.data.values.first?.system.map { _ in
            LinePlot(plot.data.values, x: .value("Input", \.input), y: .value("System", \.reference)).foregroundStyle(.theme(.muted)).lineStyle(
                StrokeStyle(lineWidth: style.marks.guideLineWidth, lineCap: .round, dash: [hairline, theme.spacing.xs]))
        }
        plot.data.values.first?.second.map { _ in
            AreaPlot(plot.data.values, x: .value("Input", \.input), yStart: .value("Second step", \.lower), yEnd: .value("Steady", \.upper)).foregroundStyle(
                .theme(.highlight).opacity(style.marks.areaFillOpacity))
        }
        ForEach(plot.data.runs, id: \.startIndex) { run in
            let samples = plot.data.values[run.startIndex..<min(plot.data.values.endIndex, run.endIndex + 1)]
            LinePlot(samples, x: .value("Input", \.input), y: .value(plot.response, \.value)).foregroundStyle(.theme(run.first?.warning == true ? .info : .primary)).lineStyle(
                StrokeStyle(lineWidth: style.marks.lineWidth, dash: run.first?.skips == true ? [theme.spacing.xs, theme.spacing.xxs] : []))
        }
        PointPlot(plot.data.dots, x: .value("Input", \.input), y: .value("Whole counts", \.value)).symbolSize(style.marks.symbolSize).foregroundStyle(.theme(.primary))
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension ResponsePlot {
    fileprivate func reading(_ sample: ResponsePlot.Sample, in locale: Locale) -> ChartReading {
        let format = FloatingPointFormatStyle<Double>.number.locale(locale).precision(.fractionLength(0...2))
        let counts = sample.counts.map { ChartReading.Entry(name: String(localized: "Counts", locale: locale), text: format.format($0)) }
        let turns = sample.turns.map { ChartReading.Entry(name: String(localized: "Turns/s", locale: locale), text: format.format($0)) }
        let output = sample.points.map { ChartReading.Entry(name: String(localized: "Points", locale: locale), text: format.format($0)) }
        let system = sample.system.map { ChartReading.Entry(name: String(localized: "System", locale: locale), text: quantity.text($0, in: locale)) }
        let second = sample.second.map { ChartReading.Entry(name: String(localized: "Second step", locale: locale), text: quantity.text($0, in: locale)) }
        let value = ChartReading.Entry(text: quantity.text(sample.value, in: locale))
        let skip = sample.skips ? ChartReading.Entry(text: String(localized: "Skips pixels", locale: locale)) : nil
        let entries = [counts, turns, output, value, system, second, skip].compactMap(\.self)
        return ChartReading(heading: String(localized: "\(format.format(sample.input)) \(String(localized: unit))", locale: locale), entries: entries)
    }
}
