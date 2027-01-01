internal import Algorithms
internal import Canvas
internal import Charts
internal import Color
internal import Encoding
internal import Foundation
internal import Interface
internal import Pointer
internal import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

struct ResponsePlot {
    nonisolated struct Sample: Sendable {
        let input: Double
        let value: Double
        var counts: Double?
        var turns: Double?
        var points: Double?
        var system: Double?
        var second: Double?
        var skips = false
        var warning = false

        var reference: Double { system ?? value }
        var lower: Double { min(second ?? value, value) }
        var upper: Double { max(second ?? value, value) }
    }

    nonisolated enum Quantity: Sendable {
        case gain, points, share

        func text(_ value: Double, in locale: Locale) -> String {
            let precision = FloatingPointFormatStyle<Double>.number.locale(locale).precision(.fractionLength(0...2))
            return switch self {
            case .gain: String(localized: "×\(precision.format(value))", locale: locale)
            case .points: String(localized: "\(precision.format(value)) pt", locale: locale)
            case .share: value.formatted(.percent.locale(locale).precision(.fractionLength(0...1)))
            }
        }
    }

    nonisolated enum Transfer: Equatable, Sendable {
        case tracking(PointerCalibration, PointerTransfer, comparison: PointerTransfer?, skips: Bool, dots: Bool)
        case scroll(PointerCalibration, WheelTransfer, ParametricCurve, comparison: ParametricCurve?)
        case wheel(WheelTransfer, thumb: ParametricCurve?, reference: Double?, comparison: WheelTransfer?, band: Bool, incrementRate: Double?, stepsPerTurn: Double?)
        case glide(Duration, comparison: Duration?)
        case smoothing(WheelSmoothing)
    }

    nonisolated struct Measurement: Equatable, Sendable {
        let transfer: Transfer
        let domain: ClosedRange<Double>
        let knots: [Double]
        let precision: ClosedRange<Double>?
        let resolution: Int
    }

    final class Cache {
        var response: (Measurement, Samples)?
        var timing: (Measurement, Samples)?
        private var distribution: (speeds: SpeedDistribution, step: Double, divisions: Int?, bins: [SpeedDistribution.Bin])?

        func bins(_ speeds: SpeedDistribution, step: Double, divisions: Int? = nil) throws(PointerError) -> [SpeedDistribution.Bin] {
            switch distribution {
            case let prior? where step == prior.step && divisions == prior.divisions && speeds == prior.speeds: return prior.bins
            default:
                let bins =
                    switch divisions {
                    case let count?: try speeds.bins(countSpeed: step, wholeCounts: count)
                    case nil: try speeds.bins(countSpeed: step)
                    }
                distribution = (speeds, step, divisions, bins)
                return bins
            }
        }
    }

    nonisolated struct Samples: Sendable {
        var values: [Sample] = []
        var lane: [(count: Int, speed: Double)] = []
        var dots: [Sample] = []
        var runs: [ArraySlice<Sample>] = []
        var audio: ChartData<Double> = []
    }

    var domain: ClosedRange<Double>
    var range: ClosedRange<Double>
    let unit: String
    let response: LocalizedStringResource
    var quantity = Quantity.gain
    var timing: Bool { quantity == .share }
    var data = Samples()
    var ridge: [SpeedDistribution.Bin] = []
    var needsMotion = false
    var cliff: Double?
    var guides: [(position: Double, pixels: Double?)] = []
    var rules: [Double] = []
    var floor: Double?
    var zones: [ClosedRange<Double>] = []
    var ceiling: (from: Double, to: Double, value: Double)?
    var handles: [ChartHandle<PointerBar.Parameter>] = []
    var bars: [PointerBar] = []
    var rise: PointerField<CurveCalibration.Rise>?

    mutating func measure(_ transfer: Transfer, rates: SpeedDistribution? = nil, step: Double? = nil, editor: PointerEditor, including breaks: [Double] = []) throws(PointerError) {
        switch (rates, step) {
        case (let speeds?, let step?) where editor.resolution > 0: ridge = try editor.cache.bins(speeds, step: step)
        default: break
        }
        let edges = zones.flatMap { [$0.lowerBound, $0.upperBound] }
        let knots = breaks + edges + [floor, ceiling?.from, ceiling?.to].compactMap(\.self)
        let request = Measurement(transfer: transfer, domain: domain, knots: knots, precision: zones.first, resolution: editor.resolution)
        let prior = timing ? editor.cache.timing : editor.cache.response
        switch prior {
        case _ where editor.resolution == 0: break
        case (let key, let samples)? where key == request: data = samples
        default:
            data = try request.samples(for: response, timing: timing)
            switch transfer {
            case .glide, .smoothing: editor.cache.timing = (request, data)
            default: editor.cache.response = (request, data)
            }
        }
    }

    mutating func speed(_ bar: PointerBar?, at input: Double) {
        switch bar {
        case let speed? where speed.scale.canMove:
            bars.append(speed)
            point(speed, at: input)
        default: needsMotion = true
        }
    }

    mutating func point(_ bar: PointerBar, at input: Double) {
        domain = min(input, domain.lowerBound)...max(input, domain.upperBound)
        let initial = bar.field.edit.origin ?? bar.field.edit.value
        let low = min(range.lowerBound, bar.scale.range.lowerBound, initial)
        range = low...max(range.upperBound, bar.scale.range.upperBound, initial)
        let point = bar.field.edit.map({ SIMD2(input, $0) }, { next, _ in next.y })
        let x = AdjustableAxis("Input", on: NumericScale(in: input...input))
        handles.append(ChartHandle(id: bar.id, point: point, x: x, y: bar.axis, reset: Text("Reset"), recommendation: bar.suggested.map { (SIMD2(input, $0), bar.reason, bar.recommend) }))
    }

    mutating func grip(_ bar: PointerBar, along edge: Edge = .top, position: @escaping @MainActor (Double) -> Double? = { $0 }, value: @escaping @MainActor (Double) -> Double? = { $0 }) {
        handles.append(
            ChartHandle(
                id: bar.id, value: bar.field.edit, axis: bar.axis, along: edge, conversion: (position: position, value: value), reset: Text("Reset"),
                recommendation: bar.suggested.map { ($0, bar.reason, bar.recommend) }))
        rules += [position(bar.field.edit.value)].compactMap(\.self)
    }
}

extension ResponsePlot.Measurement {
    func samples(for response: LocalizedStringResource, timing: Bool) throws(PointerError) -> ResponsePlot.Samples {
        let scale = timing ? NumericScale(in: domain) : NumericScale.logarithmic(domain)
        let inputs = (0...resolution).map { scale.value(at: Double($0) / Double(resolution)) }
        let lane: [(count: Int, speed: Double)]
        let marks: Set<Double>
        let reading: (Double) throws(PointerError) -> ResponsePlot.Sample
        switch transfer {
        case .tracking(let sensor, let transfer, let comparison, let skips, let dots):
            let first = try sensor.countSpeed
            lane = try ticks(unit: first, sensor: sensor)
            marks = dots ? Set(lane.lazy.filter { $0.count <= 24 || $0.count.nonzeroBitCount == 1 }.map(\.speed)) : []
            reading = { speed throws(PointerError) in
                let result = try sensor.reading(at: speed, using: transfer)
                let gain = try PointerError.require(result.gain, or: .missingDensity)
                let skipped = skips && result.skipsPixels == true
                let reference = try comparison.flatMap { system throws(PointerError) in try sensor.reading(at: speed, using: system).gain }
                return .init(
                    input: speed, value: gain, counts: Double(result.wholeCount), points: result.wholePoints, system: reference, skips: skipped, warning: skipped && precision?.contains(speed) == true)
            }
        case .scroll(let sensor, let transfer, let parameters, let comparison):
            let calibration = try CurveCalibration(scroll: sensor, through: transfer, pointsPerLine: Motion.pointsPerLine)
            let first = try sensor.countSpeed
            (lane, marks) = ([], [])
            reading = { speed throws(PointerError) in
                let gain = try calibration.value(at: speed, using: parameters)
                let counts = speed / first
                let reference = try comparison.map { curve throws(PointerError) in try calibration.value(at: speed, using: curve) }
                return .init(input: speed, value: gain, counts: counts, points: sensor.pointsPerCount(forGain: gain).map { $0 * counts }, system: reference)
            }
        case .wheel(let transfer, let thumb, let reference, let comparison, let band, let increment, let stepsPerTurn):
            lane = try increment.map { unit throws(PointerError) in try ticks(unit: unit) } ?? []
            marks = []
            let calibration = try reference.map { speed throws(PointerError) in try CurveCalibration(thumbReference: speed) }
            reading = { rate throws(PointerError) in
                let distance: Double
                let second: Double?
                switch (thumb, calibration) {
                case (let curve?, let calibration?):
                    distance = try calibration.value(at: rate, using: curve)
                    second = nil
                default:
                    let output = try transfer.reading(at: rate)
                    distance = try output.steady.distance
                    second = try band ? output.second.distance : nil
                }
                let system = try comparison?.reading(at: rate).steady.distance
                let count = increment.map { max(1, (rate / $0).rounded(.down)) }
                return .init(input: rate, value: distance, counts: count, turns: stepsPerTurn.map { rate / $0 }, system: system, second: second)
            }
        case .glide(let duration, let comparison):
            (lane, marks) = ([], [])
            reading = { elapsed throws(PointerError) in
                let time = Duration.milliseconds(elapsed)
                let system = try comparison.map { baseline throws(PointerError) in try ScrollSynthesis.normalizedSpeed(at: time, timeToOneThird: baseline) }
                return .init(input: elapsed, value: try ScrollSynthesis.normalizedSpeed(at: time, timeToOneThird: duration), system: system)
            }
        case .smoothing(let smoothing):
            (lane, marks) = ([], [])
            reading = { .init(input: $0, value: smoothing.fraction(at: .milliseconds($0))) }
        }
        let stops = Set(inputs).union(knots.filter(domain.contains)).union(lane.map(\.speed))
        let samples = try stops.sorted().map(reading)
        func series(_ name: LocalizedStringResource, _ key: KeyPath<ResponsePlot.Sample, Double?>) -> ChartSeries<Double>? {
            samples.first.flatMap { $0[keyPath: key] }.map { _ in ChartSeries(String(localized: name), samples: samples.map { .init($0.input, $0[keyPath: key]) }) }
        }
        let delivered = ChartSeries<Double>(String(localized: response), samples: samples.map { .init($0.input, $0.value) })
        let audio = ChartData([delivered, series("System", \.system), series("Second step", \.second)].compactMap(\.self))
        let runs = samples.chunked { a, b in a.skips == b.skips && a.warning == b.warning }
        return .init(values: samples, lane: lane, dots: marks.isEmpty ? [] : samples.filter { marks.contains($0.input) }, runs: runs, audio: audio)
    }

    private func ticks(unit: Double, sensor: PointerCalibration? = nil) throws(PointerError) -> [(count: Int, speed: Double)] {
        let limit = domain.upperBound / unit
        let end = try PointerError.require(Int(exactly: limit.rounded(.down)), or: .unrepresentable(limit))
        let crowded = 1 / expm1(log(domain.upperBound / domain.lowerBound) / Double(resolution))
        let last = min(end, max(24, Int(crowded.rounded(.up))))
        let visible = try sensor?.ticks(in: 0...(Double(last) * unit)) ?? (0..<last).map { ($0 + 1, Double($0 + 1) * unit) }
        let firstPower = Int.bitWidth - last.leadingZeroBitCount
        let endPower = Int.bitWidth - end.leadingZeroBitCount
        let major = (firstPower..<endPower).map { (count: 1 << $0, speed: Double(1 << $0) * unit) }
        return (visible + major).filter { domain.contains($0.1) }
    }
}

private nonisolated struct SampleReadings: ChartReadings, Sendable {
    let samples: [ResponsePlot.Sample]
    let unit: String
    let quantity: ResponsePlot.Quantity
    var positions: Range<Int> { samples.indices }

    func position(at point: CGPoint, in proxy: ChartProxy) -> Int? {
        proxy.value(atX: point.x, as: Double.self).flatMap { value in
            let index = samples.partitioningIndex { $0.input >= value }
            func distance(_ index: Int) -> CGFloat { proxy.position(forX: samples[index].input).map { abs($0 - point.x) } ?? .infinity }
            return ((index - 1)..<(index + 1)).clamped(to: positions).min { left, right in distance(left) < distance(right) }
        }
    }

    func coordinate(of position: Int, in proxy: ChartProxy) -> CGFloat? { positions.contains(position) ? proxy.position(forX: samples[position].input) : nil }

    func marks(of position: Int, in proxy: ChartProxy) -> [(coordinate: CGFloat, style: AnyShapeStyle)] {
        positions.contains(position) ? proxy.position(forY: samples[position].value).map { [($0, AnyShapeStyle(.theme(.primary)))] } ?? [] : []
    }

    func reading(of position: Int, in locale: Locale) -> ChartReading? { positions.contains(position) ? reading(samples[position], in: locale) : nil }

    private func reading(_ sample: ResponsePlot.Sample, in locale: Locale) -> ChartReading {
        let format = FloatingPointFormatStyle<Double>.number.locale(locale).precision(.fractionLength(0...2))
        let counts = sample.counts.map { ChartReading.Entry(name: String(localized: "Counts", locale: locale), text: format.format($0)) }
        let turns = sample.turns.map { ChartReading.Entry(name: String(localized: "Turns/s", locale: locale), text: format.format($0)) }
        let output = sample.points.map { ChartReading.Entry(name: String(localized: "Points", locale: locale), text: format.format($0)) }
        let system = sample.system.map { ChartReading.Entry(name: String(localized: "System", locale: locale), text: quantity.text($0, in: locale)) }
        let second = sample.second.map { ChartReading.Entry(name: String(localized: "Second step", locale: locale), text: quantity.text($0, in: locale)) }
        let value = ChartReading.Entry(text: quantity.text(sample.value, in: locale))
        let skip = sample.skips ? ChartReading.Entry(text: String(localized: "Skips pixels", locale: locale)) : nil
        let entries = [counts, turns, output, value, system, second, skip].compactMap(\.self)
        return ChartReading(heading: format.format(sample.input) + " " + unit, entries: entries)
    }
}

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
        let readings = SampleReadings(samples: plot.data.values, unit: plot.unit, quantity: plot.quantity)
        let ticks = plot.quantity == .points ? [1.0, 100] : [1.0, 10]
        let x = ChartScale<Double>(plot.timing ? .linear : .logarithmic, ticks: plot.timing ? nil : ticks)
        let y = ChartScale<Double>(plot.timing ? .linear : .logarithmic, ticks: plot.timing ? [1] : ticks)
        let value = ChartDimension<Double>(plot.response, text: { [quantity = plot.quantity] reading, locale in quantity.text(reading, in: locale) })
        let inset = style.inspection.markSize / 2 + style.inspection.ringWidth
        let lane = plot.timing ? 0 : theme.spacing.lg + theme.spacing.md
        let inspect = active == nil && highlight == nil
        Chart {
            guides
            curves
        }.chartXScale(domain: plot.domain, range: .plotDimension(padding: inset), type: x.type).chartYScale(
            domain: plot.range, range: .plotDimension(startPadding: lane + inset, endPadding: inset), type: y.type
        ).chartXAxis {
            switch x.ticks {
            case let ticks?:
                AxisMarks(values: ticks) { _ in
                    AxisGridLine(stroke: .init(lineWidth: hairline))
                    AxisValueLabel()
                }
            case nil: AxisMarks(values: .automatic(desiredCount: 4)) { mark in AxisValueLabel { mark.as(Double.self).map { time in Text("\(time, format: .number) ms") } } }
            }
        }.chartYAxis {
            AxisMarks(position: .leading, values: y.ticks ?? []) { mark in AxisValueLabel { mark.as(Double.self).map { Text(verbatim: plot.quantity.text($0, in: locale)) } } }
            let pixels = plot.guides.filter { $0.pixels != nil && plot.range.contains($0.position) }
            AxisMarks(position: .trailing, values: pixels.map(\.position)) { mark in AxisValueLabel { pixels.first { $0.position == mark.as(Double.self) }?.pixels.map(pixelLabel) } }
        }.chartLegend(.hidden).chartPlotStyle { $0.clipped() }.chartAudioGraph(
            for: plot.data.audio, positions: ChartDimension("\(plot.unit)"), values: value, positionScale: x, valueScale: y, positionDomain: plot.domain, valueDomain: plot.range
        ).chartDescription(plot.response, summary: summary).chartBackground { proxy in plot.timing ? nil : backdrop(proxy) }.chartInspection(readings, pinsOnTap: false, showsCallout: true) {
            _, _, _, _, _ in EmptyView()
        }.chartHandles(plot.handles, selection: $selected, hovered: hover, active: $active, onEdit: { entry.wrappedValue = $0 }, onClick: clicked).chartStyle { [theme] style in
            style.inspection.handleColor = theme.colors.primary
            style.inspection.handleFill = theme.colors.primary
            style.inspection.showsHover = inspect
        }.frame(height: plot.timing ? 96 : 184).padding(.horizontal, theme.spacing.contentPadding).padding(.vertical, theme.spacing.sm)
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
        case _ where plot.data.values.first?.system != nil: "The dotted line shows the System response."
        default: nil
        }
    }

    private var hover: Binding<PointerBar.Parameter?> {
        Binding(
            get: {
                let focused = active ?? highlight ?? entry.wrappedValue
                return plot.rise != nil && focused == .acceleration ? .knee : focused
            }, set: { highlight = $0 })
    }

    private func clicked(_ id: PointerBar.Parameter, modifiers: EventModifiers, count: Int) {
        (modifiers.contains(theme.adjustment.reset) && count == 1 ? plot.bars.first { $0.id == id } : nil)?.reset()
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

    private func backdrop(_ proxy: ChartProxy) -> some View {
        GeometryReader { geometry in
            proxy.plotFrame.map { frame in
                let area = geometry[frame]
                let horizontal = plot.domain
                return SwiftUI.Canvas { [hairline] context, _ in
                    context.clip(to: Path(area))
                    let baseline = area.maxY
                    let height = theme.spacing.lg
                    let lane = baseline - height
                    func x(_ input: Double) -> CGFloat? { proxy.position(forX: input).map { $0 + area.minX } }
                    func bar(_ bin: SpeedDistribution.Bin) -> CGRect? {
                        let start = x(max(bin.speeds.lowerBound, horizontal.lowerBound))
                        let end = x(min(bin.speeds.upperBound, horizontal.upperBound))
                        return switch (start, end) {
                        case (let start?, let end?) where end > start: CGRect(x: start, y: baseline - height * bin.height, width: max(hairline, end - start - hairline), height: height * bin.height)
                        default: nil
                        }
                    }
                    let bars = plot.ridge.compactMap(bar)
                    let emphasized = plot.ridge.filter { bin in plot.zones.contains { $0.overlaps(bin.speeds) } }.compactMap(bar)
                    context.fill(Path { $0.addRects(bars) }, with: .color(.secondary.opacity(0.2)))
                    context.fill(Path { $0.addRects(emphasized) }, with: .color(.secondary.opacity(0.3)))
                    let marks = plot.data.lane.compactMap { count, speed in
                        let length = count.nonzeroBitCount == 1 ? theme.spacing.md : theme.spacing.xs
                        return x(speed).map { CGRect(x: $0, y: lane - length, width: hairline, height: length) }
                    }
                    context.fill(Path { $0.addRects(marks) }, with: .color(.secondary))
                    switch plot.floor.flatMap(x) {
                    case let floor? where floor > area.minX:
                        let width = floor - area.minX
                        context.clip(to: Path(CGRect(origin: area.origin, size: CGSize(width: width, height: area.height))))
                        let hatch = stride(from: area.minX, through: floor + area.height, by: theme.spacing.sm).map { CGRect(x: $0 + area.minY, y: area.minY, width: hairline, height: area.height) }
                        context.fill(Path { $0.addRects(hatch, transform: .init(a: 1, b: 0, c: -1, d: 1, tx: 0, ty: 0)) }, with: .color(.secondary.opacity(0.35)))
                    default: break
                    }
                }.allowsHitTesting(false).accessibilityHidden(true)
            }
        }
    }
}
