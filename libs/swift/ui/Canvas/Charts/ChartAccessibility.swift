internal import Accessibility
public import Foundation
internal import Interface
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

struct ChartDescription: Equatable, Sendable {
    let title: LocalizedStringResource
    let summary: LocalizedStringResource?
}

struct ChartAccessibilityProjection: AXChartDescriptorRepresentable {
    enum XAxis: Sendable {
        case numeric(title: String, range: ClosedRange<Double>, format: @Sendable (Double) -> String)
        case categorical(title: String, categories: [String])
    }

    enum XValue: Sendable {
        case numeric(Double)
        case category(String)
    }

    struct Point: Sendable {
        let x: XValue
        let y: Double?
    }

    struct Series: Sendable {
        let name: String
        let isContinuous: Bool
        let points: [Point]
    }

    var title: String
    var summary: String?
    let yAxisTitle: String
    let yRange: ClosedRange<Double>
    let locale: Locale
    let layoutDirection: LayoutDirection
    let data: () -> (axis: XAxis, series: [Series])

    func makeChartDescriptor() -> AXChartDescriptor {
        func extent(_ range: ClosedRange<Double>) -> ClosedRange<Double> {
            let lower = range.lowerBound.isFinite ? range.lowerBound : 0
            let upper = range.upperBound.isFinite ? range.upperBound : max(lower, 1)
            return lower < upper ? lower...upper : lower < Double.greatestFiniteMagnitude ? lower...max(lower.nextUp, lower + 1) : lower.nextDown...lower
        }
        let (xAxis, series) = data()
        let yAxis = AXNumericDataAxisDescriptor(title: yAxisTitle, range: extent(yRange), gridlinePositions: []) { [locale] value in value.formatted(.number.locale(locale)) }
        let resolvedXAxis: any AXDataAxisDescriptor =
            switch xAxis {
            case .numeric(let axisTitle, let range, let format): AXNumericDataAxisDescriptor(title: axisTitle, range: extent(range), gridlinePositions: [], valueDescriptionProvider: format)
            case .categorical(let axisTitle, let categories): AXCategoricalDataAxisDescriptor(title: axisTitle, categoryOrder: categories)
            }
        let descriptors = series.map { entry in
            AXDataSeriesDescriptor(
                name: entry.name, isContinuous: entry.isContinuous,
                dataPoints: entry.points.map { point in
                    switch point.x {
                    case .numeric(let x): AXDataPoint(x: x, y: point.y)
                    case .category(let category): AXDataPoint(x: category, y: point.y)
                    }
                })
        }
        let descriptor = AXChartDescriptor(title: title, summary: summary, xAxis: resolvedXAxis, yAxis: yAxis, additionalAxes: [], series: descriptors)
        descriptor.contentDirection = layoutDirection == .rightToLeft ? .rightToLeft : .leftToRight
        return descriptor
    }

    func updateChartDescriptor(_ descriptor: AXChartDescriptor) {
        let next = makeChartDescriptor()
        descriptor.title = next.title
        descriptor.summary = next.summary
        descriptor.xAxis = next.xAxis
        descriptor.yAxis = next.yAxis
        descriptor.series = next.series
        descriptor.contentDirection = next.contentDirection
    }
}

private struct SpokenChart: ViewModifier {
    @Environment(\.chartDescription) private var description
    @Environment(\.locale) private var locale
    let projection: ChartAccessibilityProjection

    func body(content: Content) -> some View {
        var spoken = projection
        spoken.title = description?.title.resolved(in: locale) ?? projection.title
        spoken.summary = description?.summary?.resolved(in: locale)
        return content.accessibilityChartDescriptor(spoken)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension EnvironmentValues { @Entry var chartDescription: ChartDescription? }

extension View {
    public func chartDescription(_ title: LocalizedStringResource, summary: LocalizedStringResource? = nil) -> some View {
        environment(\.chartDescription, ChartDescription(title: title, summary: summary))
    }

    func spokenChart(_ projection: ChartAccessibilityProjection) -> some View { modifier(SpokenChart(projection: projection)) }
}
