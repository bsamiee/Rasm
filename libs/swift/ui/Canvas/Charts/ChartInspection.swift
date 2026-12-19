internal import Charts
internal import Foundation
internal import Interface
internal import Observation
internal import SwiftUI

// --- [MODELS] --------------------------------------------------------------------------

struct ChartPlotFrames: Equatable {
    let plot: CGRect
    let container: CGRect

    func plotPoint(at location: CGPoint) -> CGPoint { CGPoint(x: location.x + container.minX - plot.minX, y: location.y + container.minY - plot.minY) }
}

// --- [SERVICES] ------------------------------------------------------------------------

@MainActor @Observable final class ChartPlotPointer { var location: CGPoint? }

// --- [OPERATIONS] ----------------------------------------------------------------------

extension EnvironmentValues { @Entry var chartPlotPointer: ChartPlotPointer? }

extension View { func chartPlotHover(_ isInteractive: Bool) -> some View { modifier(ChartPlotHover(isInteractive: isInteractive)) } }

// --- [COMPOSITION] ---------------------------------------------------------------------

struct ChartInspectionCallout<Body: View>: View {
    @Environment(\.theme) private var theme
    let heading: Text
    let content: Body

    init(heading: Text, @ViewBuilder content: () -> Body) {
        self.heading = heading
        self.content = content()
    }

    var body: some View {
        let shape = theme.surfaceShape(.control)
        VStack(alignment: .leading, spacing: theme.spacing.xs) {
            heading.fontWeight(.semibold).foregroundStyle(theme.colors.primary)
            content.foregroundStyle(theme.colors.secondary)
        }.font(theme.typography.caption.monospacedDigit()).padding(theme.spacing.sm).surface(.panel, in: shape).allowsHitTesting(false).accessibilityHidden(true)
    }
}

struct ChartInspectionRuleOverlay<Callout: View>: View {
    @Environment(\.theme) private var theme
    let axis: Axis
    let plotCoordinate: CGFloat?
    let frames: ChartPlotFrames?
    let callout: () -> Callout

    @Environment(\.displayScale) private var displayScale

    private var placement: (bounds: CGRect, point: CGPoint)? {
        frames.flatMap { frames in
            plotCoordinate.flatMap { coordinate in
                let bounds = frames.container
                let x = axis == .horizontal ? frames.plot.minX + coordinate : bounds.midX
                let y = axis == .vertical ? frames.plot.minY + coordinate : bounds.midY
                let visible = !bounds.isEmpty && x >= bounds.minX && x <= bounds.maxX && y >= bounds.minY && y <= bounds.maxY
                return visible ? (bounds, CGPoint(x: x, y: y)) : nil
            }
        }
    }

    var body: some View {
        placement.map { bounds, point in
            let horizontal = axis == .horizontal
            let pixel = 1 / displayScale
            let padding = theme.spacing.xs
            return ZStack {
                Rectangle().fill(theme.colors.secondary).frame(width: horizontal ? pixel : bounds.width, height: horizontal ? bounds.height : pixel).position(point)
                callout().fixedSize().visualEffect { content, geometry in
                    let dx = max(0, (bounds.width - geometry.size.width) / 2 - padding)
                    let dy = max(0, (bounds.height - geometry.size.height) / 2 - padding)
                    return content.offset(x: horizontal ? min(max(point.x - bounds.midX, -dx), dx) : dx, y: horizontal ? -dy : min(max(point.y - bounds.midY, -dy), dy))
                }.position(x: bounds.midX, y: bounds.midY)
            }.allowsHitTesting(false).accessibilityHidden(true)
        }
    }
}

struct ChartPlotHoverOverlay<Revision: Equatable>: View {
    let proxy: ChartProxy
    let revision: Revision
    let onFramesChange: (ChartPlotFrames?) -> Void
    let onHover: (CGPoint?, ChartPlotFrames?) -> Void

    @Environment(\.chartPlotPointer) private var pointer

    private struct Projection: Equatable {
        let location: CGPoint?
        let frames: ChartPlotFrames?
        let revision: Revision
    }

    var body: some View {
        GeometryReader { geometry in
            let frames = proxy.plotFrame.map { anchor in ChartPlotFrames(plot: geometry[anchor], container: geometry[proxy.plotContainerFrame ?? anchor]) }
            let container = frames?.container ?? .zero
            let location = pointer?.location.map { point in CGPoint(x: point.x - container.minX, y: point.y - container.minY) }
            Color.clear.onChange(of: frames, initial: true) { onFramesChange(frames) }.onChange(of: Projection(location: location, frames: frames, revision: revision), initial: true) { _, current in
                let point = current.location.flatMap { CGRect(origin: .zero, size: container.size).contains($0) ? $0 : nil }
                onHover(point, current.frames)
            }
        }.allowsHitTesting(false).accessibilityHidden(true)
    }
}

private struct ChartPlotHover: ViewModifier {
    let isInteractive: Bool

    @Environment(\.appearsActive) private var appearsActive
    @State private var pointer = ChartPlotPointer()

    func body(content: Content) -> some View {
        content.environment(\.chartPlotPointer, pointer).onPointerSample(isEnabled: isInteractive && appearsActive) { sample in pointer.location = sample.isInside ? sample.location : nil }
    }
}
