internal import Accessibility
internal import Algorithms
internal import Charts
internal import Color
public import Foundation
internal import Interface
internal import OrderedCollections
public import SwiftUI

// --- [COMPOSITION] ---------------------------------------------------------------------

public struct ActivityHeatmap: View {
    // --- [DATA]

    private let days: [ActivityDay]
    private let range: ClosedRange<Date>
    private let calendarOverride: Calendar?
    private let customColors: [SwiftUI.Color]?
    private let showsHover: Bool
    private let showsLegend: Bool
    private let selection: Binding<Date?>?
    private let scroll: Binding<Double>?

    @Environment(\.calendar) private var environmentCalendar
    @Environment(\.locale) private var locale
    @Environment(\.timeZone) private var timeZone
    @Environment(\.layoutDirection) private var layoutDirection
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.suppressesPointerHover) private var suppressesPointerHover
    @Environment(\.chartStyle) private var chartStyle
    @Environment(\.theme) private var theme
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.effectiveColorSchemeContrast) private var contrast
    @ScaledMetric(relativeTo: .caption2) private var dynamicTypeScale: CGFloat = 1
    @State private var visibleWeekCount = 1
    @State private var scrollWeek = 0.0
    @State private var pinned: Date?
    @State private var hovered: Date?
    @State private var plotFrames: ChartPlotFrames?

    public init(
        _ days: [ActivityDay], range: ClosedRange<Date>, calendar: Calendar? = nil, colors: [SwiftUI.Color]? = nil, showsHover: Bool = true, showsLegend: Bool = true, selection: Binding<Date?>? = nil,
        scroll: Binding<Double>? = nil
    ) {
        self.days = days
        self.range = range
        calendarOverride = calendar
        customColors = colors.flatMap { palette in palette.isEmpty ? nil : palette }
        self.showsHover = showsHover
        self.showsLegend = showsLegend
        self.selection = selection
        self.scroll = scroll
    }

    private var calendar: Calendar {
        switch calendarOverride {
        case let supplied?: return supplied
        case nil:
            var calendar = environmentCalendar
            calendar.locale = locale
            calendar.timeZone = timeZone
            return calendar
        }
    }

    private var cellMetric: CGFloat { chartStyle.heatmap.cellSize * dynamicTypeScale }

    private var selected: Binding<Date?> { selection ?? $pinned }
    private var scrollPosition: Binding<Double> { scroll ?? $scrollWeek }

    private var intensityRamp: [SwiftUI.Color] { customColors ?? Self.defaultRamp(theme: theme, colorScheme: colorScheme, contrast: contrast, stops: chartStyle.heatmap.intensityStops) }

    private static func defaultRamp(theme: Theme, colorScheme: ColorScheme, contrast: ColorSchemeContrast, stops: [Double]) -> [SwiftUI.Color] {
        let resolved = theme.colors.resolved(for: colorScheme, contrast: contrast)
        let base = resolved[.surface]
        let accent = resolved[.accent]
        return stops.map { ratio in base.mixed(with: accent, ratio: ratio, in: .oklab).swiftUIColor }
    }

    // --- [VIEW]

    public var body: some View {
        switch ActivityHeatmapModel(days: days, range: range, calendar: calendar) {
        case let model?:
            let colors = intensityRamp
            let accessibility = model.accessibilityProjection(locale: locale, layoutDirection: layoutDirection)
            let spoken: Text? = selected.wrappedValue.flatMap { date in
                let outcome = model.probe(date: date)
                return switch outcome {
                case .hit(let day, _), .missing(let day):
                    Text("\(model.label(for: day, locale: locale)): \(model.valueLabel(for: outcome, locale: locale))", bundle: .module)
                case .outOfRange: nil
                }
            }
            chart(model, colors: colors)
                .accessibilityChartDescriptor(ChartAccessibilityDescriptorBridge(projection: accessibility))
                .accessibilityValue(spoken ?? Text(verbatim: ""), isEnabled: spoken != nil)
                .chartLegend(position: .bottom, alignment: .trailing) { (showsLegend ? colors : nil).map(legend(colors:)) }
                .focusable(isEnabled)
                .onKeyPress(keys: [.upArrow, .downArrow, .leftArrow, .rightArrow, .home, .end, .escape], phases: [.down, .repeat]) { press in
                    switch press.modifiers {
                    case [] where isEnabled:
                        let forward = (press.key == .rightArrow) == (layoutDirection == .leftToRight)
                        switch press.key {
                        case .escape: selected.wrappedValue = nil
                        case .home: setSelection(model.dates.days.lowerBound, in: model.dates)
                        case .end:
                            switch model.dates.calendar.date(byAdding: .day, value: -1, to: model.dates.days.upperBound) {
                            case let date?: setSelection(date, in: model.dates)
                            case nil: break
                            }
                        case .upArrow: step(-1, in: model.dates)
                        case .downArrow: step(1, in: model.dates)
                        default: step(forward ? 7 : -7, in: model.dates)
                        }
                        return .handled
                    default: return .ignored
                    }
                }.accessibilityAdjustableAction { direction in
                    switch direction {
                    case .increment where isEnabled: step(1, in: model.dates)
                    case .decrement where isEnabled: step(-1, in: model.dates)
                    default: break
                    }
                }
        case nil: ContentUnavailableView(LocalizedStringResource("No Chart Data", bundle: .module), systemImage: "calendar")
        }
    }

    private func chart(_ model: ActivityHeatmapModel, colors: [SwiftUI.Color]) -> some View {
        let dates = model.dates
        let count = min(visibleWeekCount, dates.weekCount)
        let lastScrollWeek = dates.weekCount - count
        let rawScroll = scrollPosition.wrappedValue
        let left = min(max(0, rawScroll.isFinite ? rawScroll : 0), Double(lastScrollWeek))
        let first = Int(exactly: left.rounded(.down)) ?? 0
        let weeks = max(0, first - 1)...(first + min(count, dates.weekCount - 1 - first))
        let dateFormat = Date.FormatStyle(locale: dates.calendar.locale ?? locale, calendar: dates.calendar, timeZone: dates.calendar.timeZone)
        let weekdays = dates.calendar.shortStandaloneWeekdaySymbols
        let (cells, months) = model.visibleProjection(weeks: weeks, colors: colors, fillRatio: chartStyle.heatmap.cellFillRatio, locale: locale)
        let pin = selected.wrappedValue.flatMap { dates.days.contains($0) ? dates.calendar.startOfDay(for: $0) : nil }
        let inspectedDate = isEnabled ? (pin ?? (showsHover && !suppressesPointerHover ? hovered : nil)) : nil
        let inspectedOutcome = inspectedDate.map { model.probe(date: $0) }
        let weekDomain: ClosedRange<Double> = 0...Double(dates.weekCount)
        let weekdayDomain: [Int] = model.weekdayOrder.reversed()
        let axes: Axis.Set = lastScrollWeek > 0 ? .horizontal : []

        return ActivityHeatmapMarksView(cells: cells, fillRatio: chartStyle.heatmap.cellFillRatio)
            .chartXScale(domain: weekDomain, range: .plotDimension(padding: 0), type: .linear)
            .chartYScale(domain: weekdayDomain, type: .category)
            .chartScrollableAxes(axes)
            .chartXVisibleDomain(length: Double(count))
            .chartScrollPosition(x: Binding(get: { left }, set: { scrollPosition.wrappedValue = $0 }))
            .chartGesture { proxy in
                SpatialTapGesture().onEnded { tap in
                    switch probedDate(at: tap.location, in: model, using: proxy) {
                    case let day? where isEnabled: setSelection(day, in: dates)
                    default: break
                    }
                }
            }.chartOverlay { proxy in
                ZStack {
                    ChartPlotHoverOverlay(
                        proxy: proxy, revision: dates,
                        onFramesChange: { frames in
                            plotFrames = frames
                            let weekWidth = max(theme.spacing.sm, cellMetric)
                            let width = frames?.container.width ?? 0
                            visibleWeekCount = max(1, Int(exactly: (width / weekWidth).rounded(.down)) ?? 1)
                        },
                        onHover: { point, frames in
                            hovered = point.flatMap { location in frames.flatMap { probedDate(at: $0.plotPoint(at: location), in: model, using: proxy) } }
                        })
                    switch inspectedOutcome {
                    case .hit(let day, _)?, .missing(let day)?:
                        let coordinate = dates.weekIndex(containing: day).flatMap { proxy.position(forX: Double($0) + 0.5) }
                        ChartInspectionRuleOverlay(axis: .horizontal, plotCoordinate: coordinate, frames: plotFrames) {
                            ChartInspectionCallout(heading: Text(verbatim: model.label(for: day, locale: locale))) {
                                Text(verbatim: model.valueLabel(for: inspectedOutcome ?? .outOfRange, locale: locale))
                            }
                        }
                    case .outOfRange?, nil: EmptyView()
                    }
                }
            }.chartPlotHover(showsHover).chartXAxis {
                AxisMarks(values: months.keys.elements) { tick in
                    switch tick.as(Double.self).flatMap({ months[$0] }) {
                    case let date?: AxisValueLabel { Text(date, format: dateFormat.month(.abbreviated)).font(theme.typography.caption) }.foregroundStyle(theme.colors.secondary)
                    case nil: AxisMarkBuilder.buildBlock()
                    }
                }
            }.chartYAxis {
                AxisMarks(position: .leading, values: model.weekdayOrder) { tick in
                    switch tick.as(Int.self) {
                    case let weekday? where weekdays.indices.contains(weekday - 1):
                        AxisValueLabel { Text(verbatim: weekdays[weekday - 1]).font(theme.typography.caption) }.foregroundStyle(theme.colors.secondary)
                    default: AxisMarkBuilder.buildBlock()
                    }
                }
            }.background(theme.colors.canvas)
    }

    private func probedDate(at point: CGPoint, in model: ActivityHeatmapModel, using proxy: ChartProxy) -> Date? {
        proxy.value(at: point, as: (Double, Int).self).flatMap { week, weekday in
            switch model.probe(week: week, weekday: weekday) {
            case .hit(let date, _), .missing(let date): date
            case .outOfRange: nil
            }
        }
    }

    private func step(_ days: Int, in dates: ActivityCalendar) {
        let current = (selected.wrappedValue ?? hovered).flatMap { date in dates.days.contains(date) ? date : nil }
        let initial = days < 0 ? dates.calendar.date(byAdding: .day, value: -1, to: dates.days.upperBound) : dates.days.lowerBound
        let next = current.flatMap { dates.calendar.date(byAdding: .day, value: days, to: $0) } ?? initial
        switch next {
        case let date?: setSelection(date, in: dates)
        case nil: break
        }
    }

    private func setSelection(_ date: Date, in dates: ActivityCalendar) {
        let day = dates.calendar.startOfDay(for: date)
        switch dates.weekIndex(containing: day) {
        case let week?:
            selected.wrappedValue = day
            let capacity = min(visibleWeekCount, dates.weekCount)
            let scroll = scrollPosition
            let raw = scroll.wrappedValue
            let left = min(max(0, raw.isFinite ? raw : 0), Double(dates.weekCount - capacity))
            switch Double(week) {
            case let week where !(left..<(left + Double(capacity))).contains(week): scroll.wrappedValue = min(week, Double(dates.weekCount - capacity))
            default: break
            }
        case nil: break
        }
    }

    private func legend(colors: [SwiftUI.Color]) -> some View {
        let heatmap = chartStyle.heatmap
        let swatchSide = max(theme.spacing.sm, cellMetric * heatmap.legendSwatchScale)
        let corner = min(theme.radii.control, swatchSide * heatmap.legendSwatchCornerRatio)
        return HStack(spacing: theme.spacing.xxs) {
            Text("Less", bundle: .module)
            ForEach(colors.enumerated(), id: \.offset) { _, color in RoundedRectangle(cornerRadius: corner, style: .continuous).fill(color).frame(width: swatchSide, height: swatchSide) }
            Text("More", bundle: .module)
        }.font(theme.typography.caption2).accessibilityHidden(true)
    }
}

private struct ActivityHeatmapMarksView: View, Equatable {
    let cells: [ActivityCell]
    let fillRatio: Double

    var body: some View {
        let weekLabel = Text("Week", bundle: .module)
        Chart {
            RectanglePlot(
                cells, xStart: .value(weekLabel, \.start), xEnd: .value(weekLabel, \.end), y: .value(Text("Weekday", bundle: .module), \.weekday),
                height: .ratio(CGFloat(fillRatio))
            ).foregroundStyle(\.color).accessibilityLabel(\.labelText).accessibilityValue(\.valueText)
        }
    }
}
