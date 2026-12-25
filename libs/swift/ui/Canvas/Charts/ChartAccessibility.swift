internal import Accessibility
public import Foundation
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

struct ChartSpeech: AXChartDescriptorRepresentable {
    enum Axis {
        case numeric(range: ClosedRange<Double>, text: @Sendable (Double) -> String)
        case categorical([String])
    }

    enum Place {
        case number(Double)
        case category(String)
    }

    struct Series {
        let name: String
        let isContinuous: Bool
        let points: [(x: Place, y: Double?)]
    }

    let title: String
    let summary: String?
    let axisTitles: (x: String, y: String)
    let valueRange: ClosedRange<Double>
    let valueText: @Sendable (Double) -> String
    let layoutDirection: LayoutDirection
    let content: @Sendable () -> (axis: Axis, series: [Series])

    func makeChartDescriptor() -> AXChartDescriptor {
        let (axis, series) = content()
        let positions: any AXDataAxisDescriptor =
            switch axis {
            case .numeric(let range, let text): AXNumericDataAxisDescriptor(title: axisTitles.x, range: Self.widened(range), gridlinePositions: [], valueDescriptionProvider: text)
            case .categorical(let names): AXCategoricalDataAxisDescriptor(title: axisTitles.x, categoryOrder: names)
            }
        let values = AXNumericDataAxisDescriptor(title: axisTitles.y, range: Self.widened(valueRange), gridlinePositions: [], valueDescriptionProvider: valueText)
        let descriptor = AXChartDescriptor(title: title, summary: summary, xAxis: positions, yAxis: values, additionalAxes: [], series: series.map(Self.descriptor))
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

    private static func descriptor(of series: Series) -> AXDataSeriesDescriptor {
        let points = series.points.map { point in
            switch point.x {
            case .number(let x): AXDataPoint(x: x, y: point.y)
            case .category(let name): AXDataPoint(x: name, y: point.y)
            }
        }
        return AXDataSeriesDescriptor(name: series.name, isContinuous: series.isContinuous, dataPoints: points)
    }

    private static func widened(_ range: ClosedRange<Double>) -> ClosedRange<Double> {
        let limits = -Double.greatestFiniteMagnitude...Double.greatestFiniteMagnitude
        let held = range.clamped(to: limits)
        let step = max(1, abs(held.lowerBound).ulp)
        return held.lowerBound < held.upperBound ? held : (held.lowerBound - step...held.upperBound + step).clamped(to: limits)
    }
}

struct ChartDescription {
    let title: LocalizedStringResource
    let summary: LocalizedStringResource?
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension EnvironmentValues { @Entry var chartDescription: ChartDescription? }

extension View {
    public func chartDescription(_ title: LocalizedStringResource, summary: LocalizedStringResource? = nil) -> some View {
        environment(\.chartDescription, ChartDescription(title: title, summary: summary))
    }
}
