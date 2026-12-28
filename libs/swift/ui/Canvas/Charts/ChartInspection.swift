public import Charts
public import Foundation
internal import Interface
internal import MemberwiseInit
internal import Observation
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

public struct ChartDimension<Value: Sendable>: Sendable {
    public let title: LocalizedStringResource
    let text: (@Sendable (Value, Locale) -> String)?

    public init(_ title: LocalizedStringResource) {
        self.title = title
        text = nil
    }

    public init(_ title: LocalizedStringResource, text: @escaping @Sendable (Value, Locale) -> String) {
        self.title = title
        self.text = text
    }

    public init<Format: FormatStyle & Sendable>(_ title: LocalizedStringResource, format: Format) where Format.FormatInput == Value, Format.FormatOutput == String {
        self.init(title) { value, locale in format.locale(locale).format(value) }
    }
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

public protocol ChartReadings {
    associatedtype Positions: BidirectionalCollection where Positions.Element: Hashable

    var axes: Axis.Set { get }
    var positions: Positions { get }
    func position(at point: CGPoint, in proxy: ChartProxy) -> Positions.Element?
    func coordinate(of position: Positions.Element, in proxy: ChartProxy) -> CGFloat?
    func reading(of position: Positions.Element, in locale: Locale) -> ChartReading?
    func neighbor(of position: Positions.Element, toward direction: MoveCommandDirection) -> Positions.Element?
    func marks(of position: Positions.Element, in proxy: ChartProxy) -> [(coordinate: CGFloat, style: AnyShapeStyle)]
}

extension ChartReadings {
    public var axes: Axis.Set { .horizontal }

    public func neighbor(of position: Positions.Element, toward direction: MoveCommandDirection) -> Positions.Element? {
        let positions = positions
        return positions.firstIndex(of: position).flatMap { index in
            switch direction {
            case .left, .up: positions[..<index].last
            case .right, .down: positions[index...].dropFirst().first
            @unknown default: nil
            }
        }
    }

    public func marks(of _: Positions.Element, in _: ChartProxy) -> [(coordinate: CGFloat, style: AnyShapeStyle)] { [] }
}

struct ChartPlotFrames: Equatable {
    let plot: CGRect
    let container: CGRect

    init?(_ proxy: ChartProxy, in geometry: GeometryProxy) {
        switch proxy.plotFrame {
        case let frame?:
            plot = geometry[frame]
            container = geometry[proxy.plotContainerFrame ?? frame]
        case nil: return nil
        }
    }

    func plotPoint(at location: CGPoint) -> CGPoint { CGPoint(x: location.x - plot.minX, y: location.y - plot.minY) }
}

@MainActor @Observable private final class ChartPointer<Position> {
    var location: CGPoint?
    @ObservationIgnored var position: Position?
}

private struct ChartInspection<Readings: ChartReadings>: ViewModifier {
    @Environment(\.chartStyle.showsHover) private var showsHover
    @Environment(\.appearsActive) private var appearsActive
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.layoutDirection) private var layoutDirection
    @Environment(\.locale) private var locale
    @State private var pointer = ChartPointer<Readings.Positions.Element>()
    @State private var pinned: Readings.Positions.Element?

    let readings: Readings
    let selection: Binding<Readings.Positions.Element?>?

    private var selected: Binding<Readings.Positions.Element?> { selection ?? $pinned }

    private var keys: Set<KeyEquivalent> {
        let horizontal: Set<KeyEquivalent> = readings.axes.contains(.horizontal) ? [.leftArrow, .rightArrow] : []
        let vertical: Set<KeyEquivalent> = readings.axes.contains(.vertical) ? [.upArrow, .downArrow] : []
        return horizontal.union(vertical).union([.home, .end, .escape])
    }

    func body(content: Content) -> some View {
        let spoken = selected.wrappedValue.flatMap { position in readings.reading(of: position, in: locale) }?.spoken(in: locale)
        return content.chartGesture { proxy in SpatialTapGesture().onEnded { tap in toggle(readings.position(at: tap.location, in: proxy)) } }.chartOverlay { proxy in
            ChartInspectionOverlay(proxy: proxy, readings: readings, pointer: pointer, selected: selected.wrappedValue)
        }.onPointerSample(isEnabled: showsHover && appearsActive) { sample in pointer.location = sample.isInside ? sample.location : nil }.focusable(isEnabled).accessibilityValue(
            Text(verbatim: spoken ?? ""), isEnabled: spoken != nil
        ).onKeyPress(keys: keys, phases: [.down, .repeat]) { press in move(press) }.accessibilityAdjustableAction { direction in
            switch (direction, isEnabled) {
            case (.increment, true): step(.right)
            case (.decrement, true): step(.left)
            default: ()
            }
        }
    }

    private func toggle(_ position: Readings.Positions.Element?) {
        switch position {
        case _ where !isEnabled: return
        case selected.wrappedValue: selected.wrappedValue = nil
        default: selected.wrappedValue = position
        }
    }

    private func move(_ press: KeyPress) -> KeyPress.Result {
        let isForward = (press.key == .rightArrow) == (layoutDirection == .leftToRight)
        switch (press.key, press.heldModifiers.isEmpty && isEnabled) {
        case (_, false): return .ignored
        case (.escape, true) where selected.wrappedValue == nil: return .ignored
        case (.escape, true): selected.wrappedValue = nil
        case (.home, true): selected.wrappedValue = readings.positions.first
        case (.end, true): selected.wrappedValue = readings.positions.last
        case (.upArrow, true): step(.up)
        case (.downArrow, true): step(.down)
        case (_, true): step(isForward ? .right : .left)
        }
        return .handled
    }

    private func step(_ direction: MoveCommandDirection) {
        switch selected.wrappedValue ?? pointer.position {
        case let position?: selected.wrappedValue = readings.neighbor(of: position, toward: direction) ?? position
        case nil: selected.wrappedValue = direction == .right || direction == .down ? readings.positions.first : readings.positions.last
        }
    }
}

private struct ChartInspectionOverlay<Readings: ChartReadings>: View {
    @Environment(\.chartStyle) private var chartStyle
    @Environment(\.displayScale) private var displayScale
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.locale) private var locale
    @Environment(\.suppressesPointerHover) private var suppressesPointerHover
    @Environment(\.theme) private var theme

    let proxy: ChartProxy
    let readings: Readings
    let pointer: ChartPointer<Readings.Positions.Element>
    let selected: Readings.Positions.Element?

    var body: some View {
        GeometryReader { geometry in
            let frames = ChartPlotFrames(proxy, in: geometry)
            let hovered = suppressesPointerHover ? nil : pointer.location.flatMap { location in frames.flatMap { frames in hit(location, in: frames) } }
            let inspected = isEnabled ? selected ?? hovered : nil
            ZStack {
                Color.clear.onChange(of: hovered, initial: true) { pointer.position = hovered }
                frames.map { frames in inspected.map { position in callout(for: position, in: frames) } }
            }
        }.allowsHitTesting(false).accessibilityHidden(true)
    }

    private func hit(_ location: CGPoint, in frames: ChartPlotFrames) -> Readings.Positions.Element? {
        frames.container.contains(location) ? readings.position(at: frames.plotPoint(at: location), in: proxy) : nil
    }

    private func point(of position: Readings.Positions.Element, in frames: ChartPlotFrames) -> CGPoint? {
        let bounds = frames.container
        let point = readings.coordinate(of: position, in: proxy).map { coordinate in
            readings.axes.contains(.horizontal) ? CGPoint(x: frames.plot.minX + coordinate, y: bounds.midY) : CGPoint(x: bounds.midX, y: frames.plot.minY + coordinate)
        }
        return point.flatMap { point in !bounds.isEmpty && bounds.contains(point) ? point : nil }
    }

    @ContentBuilder private func callout(for position: Readings.Positions.Element, in frames: ChartPlotFrames) -> some View {
        switch (point(of: position, in: frames), readings.reading(of: position, in: locale)) {
        case (let point?, let reading?):
            line(at: point, in: frames.container)
            marks(of: position, at: point, in: frames)
            label(reading, at: point, in: frames.container)
        default: EmptyView()
        }
    }

    private func line(at point: CGPoint, in bounds: CGRect) -> some View {
        let isHorizontal = readings.axes.contains(.horizontal)
        return Rectangle().fill(theme.colors.secondary).frame(width: isHorizontal ? 1 / displayScale : bounds.width, height: isHorizontal ? bounds.height : 1 / displayScale).position(point)
    }

    private func marks(of position: Readings.Positions.Element, at point: CGPoint, in frames: ChartPlotFrames) -> some View {
        let isHorizontal = readings.axes.contains(.horizontal)
        return ForEach(readings.marks(of: position, in: proxy).enumerated(), id: \.offset) { _, mark in
            Circle().fill(mark.style).stroke(theme.colors.canvas, lineWidth: chartStyle.inspectionRingWidth).frame(width: chartStyle.inspectionMarkSize, height: chartStyle.inspectionMarkSize)
                .position(x: isHorizontal ? point.x : frames.plot.minX + mark.coordinate, y: isHorizontal ? frames.plot.minY + mark.coordinate : point.y)
        }
    }

    private func label(_ reading: ChartReading, at point: CGPoint, in bounds: CGRect) -> some View {
        let isHorizontal = readings.axes.contains(.horizontal)
        let padding = theme.spacing.xs
        return VStack(alignment: .leading, spacing: theme.spacing.xs) {
            Text(verbatim: reading.heading).fontWeight(.semibold).foregroundStyle(theme.colors.primary)
            ForEach(reading.entries.enumerated(), id: \.offset) { _, entry in Text(verbatim: entry.line(in: locale)).foregroundStyle(theme.colors.secondary) }
        }.font(theme.typography.caption.monospacedDigit()).padding(theme.spacing.sm).surface(.panel, in: theme.surfaceShape(.control)).fixedSize().visualEffect { content, geometry in
            let dx = max(0, (bounds.width - geometry.size.width) / 2 - padding)
            let dy = max(0, (bounds.height - geometry.size.height) / 2 - padding)
            return content.offset(x: isHorizontal ? min(max(point.x - bounds.midX, -dx), dx) : dx, y: isHorizontal ? -dy : min(max(point.y - bounds.midY, -dy), dy))
        }.position(x: bounds.midX, y: bounds.midY)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension View {
    public func chartInspection<Readings: ChartReadings>(_ readings: Readings, selection: Binding<Readings.Positions.Element?>? = nil) -> some View {
        modifier(ChartInspection(readings: readings, selection: selection))
    }
}
