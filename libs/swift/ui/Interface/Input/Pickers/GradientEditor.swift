internal import Algorithms
public import Color
public import CoreFoundation
public import Foundation
internal import IdentifiedCollections
internal import MemberwiseInit
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct GradientEditorMetrics: Hashable, Sendable {
    public var previewHeight: CGFloat = 120
    public var barHeight: CGFloat = 28
    public var handleDiameter: CGFloat = 18
    public var handleBorder: CGFloat = 2
    public var selectedHandleBorder: CGFloat = 2.5
    public var handleShadowRadius: CGFloat = 2
}

private enum GradientKind: CaseIterable {
    case linear, radial, angular, mesh

    var title: LocalizedStringResource {
        switch self {
        case .linear: LocalizedStringResource("Linear", bundle: .module)
        case .radial: LocalizedStringResource("Radial", bundle: .module)
        case .angular: LocalizedStringResource("Angular", bundle: .module)
        case .mesh: LocalizedStringResource("Mesh", bundle: .module)
        }
    }
}

public struct GradientEditor: View {
    private let title: Text
    @Edited private var fill: GradientFill
    private let options: ColorOptions

    @Environment(\.theme) private var theme
    @State private var shapes: [GradientKind: GradientFill.Geometry] = [:]
    @State private var selectedStop: ColorGradient.Stop.ID?
    @State private var selectedPoint = 0

    public init(_ title: LocalizedStringResource, fill: Binding<GradientFill>, options: ColorOptions = .init(), onEditingChanged: @escaping (Bool) -> Void = { _ in }) {
        (self.title, self.options) = (Text(title), options)
        _fill = Edited(fill, onEditingChanged: onEditingChanged)
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: theme.spacing.sm) {
            HStack(spacing: theme.spacing.xs) {
                Picker(selection: Binding(get: { fill.geometry.kind }, set: { reshape($0) })) {
                    ForEach(GradientKind.allCases, id: \.self) { kind in Text(kind.title) }
                } label: {
                    Text("Type", bundle: .module)
                }.labelsHidden().pickerStyle(.segmented)
                Picker(selection: $fill.part(\.gradient.interpolation).binding) {
                    ForEach(PerceptualColor.Interpolation.choices, id: \.self) { space in space.title }
                } label: {
                    Text("Color Space", bundle: .module)
                }.labelsHidden().fixedSize().disabled(fill.geometry.kind == .mesh)
            }
            preview
            switch fill.geometry {
            case .mesh(let mesh): meshControls(mesh)
            case .linear, .radial, .angular: gradientControls
            }
        }.padding(theme.spacing.sm).surface(.panel, in: theme.surfaceShape(.card)).accessibilityElement(children: .contain).accessibilityLabel(title)
    }

    private func reshape(_ kind: GradientKind) {
        let geometry = fill.geometry
        let standard: GradientFill.Geometry? =
            switch kind {
            case .linear: .linear(angleDegrees: geometry.angle)
            case .radial: .radial(center: geometry.center)
            case .angular: .angular(center: geometry.center, angleDegrees: geometry.angle)
            case .mesh: ColorMesh(columns: 2, rows: 2) { place in fill.gradient.color(at: place.x) ?? .white }.map(GradientFill.Geometry.mesh)
            }
        shapes[geometry.kind] = geometry
        $fill.set(GradientFill(gradient: fill.gradient, geometry: shapes[kind] ?? standard ?? geometry))
    }

    // --- [PREVIEW]

    private var preview: some View {
        let shape = theme.surfaceShape(.control)
        return GeometryReader { proxy in
            ZStack {
                ColorCheckerboard().overlay(Rectangle().fill(fill.shapeStyle())).clipShape(shape).hairlineBorder(.theme(.border), in: shape).accessibilityHidden(true)
                switch fill.geometry {
                case .linear: EmptyView()
                case .radial, .angular: GradientPoint(title: Text("Center", bundle: .module), color: .white, size: proxy.size, isSelected: true, session: $fill.part(\.geometry.center.point)) {}
                case .mesh(let mesh):
                    ForEach(mesh.points.enumerated(), id: \.offset) { index, vertex in
                        GradientPoint(
                            title: Text("Point \(index + 1)", bundle: .module), color: vertex.color, size: proxy.size, isSelected: index == selectedPoint,
                            session: point(index, of: mesh).part(\.anchor)
                        ) { selectedPoint = index }
                    }
                }
            }
        }.frame(height: theme.gradientEditor.previewHeight).environment(\.layoutDirection, .leftToRight)
    }

    private func point(_ index: Int, of mesh: ColorMesh) -> EditSession<ColorMesh.Point> {
        $fill.map(
            { fill in fill.geometry.mesh.flatMap { $0.points.indices.contains(index) ? $0.points[index] : nil } ?? mesh.points[index] },
            { point, current in
                var next = current
                next.geometry.mesh?[index] = point
                return next
            })
    }

    // --- [CONTROLS]

    @ContentBuilder private func meshControls(_ mesh: ColorMesh) -> some View {
        let index = min(max(selectedPoint, 0), mesh.points.count - 1)
        ColorPanel(title: Text("Point \(index + 1)", bundle: .module), color: Edited(point(index, of: mesh).part(\.color)), options: options).id(index)
    }

    @ContentBuilder private var gradientControls: some View {
        let stops = fill.gradient.stops
        let stop = selectedStop.flatMap { stops[id: $0] } ?? stops.first
        switch fill.geometry {
        case .linear, .angular: amount(.angle(Text("Angle", bundle: .module)), $fill.part(\.geometry.angle))
        case .radial:
            amount(.unit(Text("Start", bundle: .module)), $fill.part(\.geometry.radii.x))
            amount(.unit(Text("End", bundle: .module)), $fill.part(\.geometry.radii.y))
        case .mesh: EmptyView()
        }
        GradientBar(gradient: $fill.part(\.gradient), selection: Binding(get: { stop?.id }, set: { selectedStop = $0 }))
        stop.map { stop in
            Group {
                amount(.unit(Text("Position", bundle: .module)), $fill.part(\.gradient[stop].location))
                ColorPanel(title: Text("Stop Color", bundle: .module), color: Edited($fill.part(\.gradient[stop].color)), options: options)
            }.id(stop.id)
        }
    }

    private func amount(_ axis: AdjustableAxis, _ session: EditSession<Double>) -> some View {
        AdjustableTrack(axis: axis, session: session.part(\.paired)) { Capsule().fill(.theme(theme.slider.trackColor)) }
    }
}

private struct GradientPoint: View {
    let title: Text
    let color: PerceptualColor
    let size: CGSize
    let isSelected: Bool
    let session: EditSession<SIMD2<Double>>
    let onSelect: () -> Void

    private var extent: SIMD2<Double> { SIMD2(Double(max(size.width, 1)), Double(max(size.height, 1))) }

    var body: some View {
        let place = session.value * extent
        GradientHandle(title: title, color: color, isSelected: isSelected, session: session.map(raised) { place, _ in lowered(place) }, lengths: [extent.x, extent.y], onSelect: onSelect).position(
            x: CGFloat(place.x), y: CGFloat(place.y))
    }

    private func raised(_ point: SIMD2<Double>) -> SIMD2<Double> { SIMD2<Double>(point.x, 1 - point.y) * extent }

    private func lowered(_ place: SIMD2<Double>) -> SIMD2<Double> {
        let point = place / extent
        return SIMD2<Double>(point.x, 1 - point.y)
    }
}

private struct GradientHandle: View {
    let title: Text
    let color: PerceptualColor
    let isSelected: Bool
    let session: EditSession<SIMD2<Double>>
    let lengths: [Double]
    let onSelect: () -> Void

    @Environment(\.theme) private var theme

    private var parts: [AdjustableAxis] {
        zip(lengths, [Axis.horizontal, .vertical]).map { length, axis in
            AdjustableAxis(title, on: NumericScale(in: 0...length, step: 1, snaps: false)) { value, locale in
                Text("\(accessibilityName: color.swiftUIColor), \(Text(value / length, format: .percent.precision(.fractionLength(0)).locale(locale)))", bundle: .module)
            }.along(axis)
        }
    }

    var body: some View {
        let metrics = theme.gradientEditor
        let (border, width): (SolvedColorScheme.Role, CGFloat) = isSelected ? (.accent, metrics.selectedHandleBorder) : (.canvas, metrics.handleBorder)
        Circle().fill(color.swiftUIColor).frame(width: metrics.handleDiameter, height: metrics.handleDiameter).hairlineBorder(.theme(border), in: Circle(), widthMultiplier: width).shadow(
            radius: metrics.handleShadowRadius
        ).contentShape(.focusEffect, Circle()).modifier(Adjusting(session: session, parts: parts, pointer: .steps(every: 1), feedback: .ends, onHold: { _ in onSelect() })).modifier(
            AdjustingElement(session: session, parts: parts, pointer: .steps(every: 1))
        ).simultaneousGesture(TapGesture().onEnded { onSelect() }).accessibilityAddTraits(isSelected ? .isSelected : []).zIndex(isSelected ? 1 : 0)
    }
}

private struct GradientBar: View {
    let gradient: EditSession<ColorGradient>
    @Binding var selection: ColorGradient.Stop.ID?

    @Environment(\.theme) private var theme
    @Environment(\.layoutDirection) private var layoutDirection

    private var stops: IdentifiedArrayOf<ColorGradient.Stop> { gradient.value.stops }

    var body: some View {
        let metrics = theme.gradientEditor
        HStack(spacing: theme.spacing.xs) {
            GeometryReader { proxy in
                let inset = min(metrics.handleDiameter, proxy.size.width) / 2
                let area = CGRect(origin: .zero, size: proxy.size).insetBy(dx: inset, dy: 0)
                let line = AdjustmentTrack(in: area, of: proxy.size, along: .horizontal, isReversed: false, layoutDirection: layoutDirection)
                ZStack {
                    track.frame(width: line.length, height: metrics.barHeight).onTapGesture { place in insert(at: line.fraction(at: place.x + inset)) }.accessibilityHidden(true)
                    ForEach(stops) { stop in handle(stop, length: Double(max(line.length, 1))).position(x: line.position(at: stop.location), y: proxy.size.height / 2) }
                }.environment(\.layoutDirection, .leftToRight)
            }.frame(height: max(metrics.barHeight, metrics.handleDiameter))
            IconButton(LocalizedStringResource("Add Stop", bundle: .module), systemImage: "plus") { insert(at: gradient.value.openLocation) }
            IconButton(LocalizedStringResource("Space stops evenly", bundle: .module), systemImage: "distribute.horizontal.center") { gradient.set(gradient.value.distributed()) }
            IconButton(LocalizedStringResource("Remove Stop", bundle: .module), systemImage: "trash", role: .destructive) { remove(selection) }.disabled(stops.count < 3)
        }
    }

    private var track: some View {
        let shape = theme.surfaceShape(.control)
        let (start, end): (UnitPoint, UnitPoint) = layoutDirection == .rightToLeft ? (.trailing, .leading) : (.leading, .trailing)
        return ColorCheckerboard().overlay(LinearGradient(stops: gradient.value.sampledStops(), startPoint: start, endPoint: end)).clipShape(shape).hairlineBorder(.theme(.border), in: shape)
    }

    private func handle(_ stop: ColorGradient.Stop, length: Double) -> some View {
        let session = gradient.map(
            { gradient in SIMD2<Double>(gradient[stop].location * length, 0) },
            { place, current in
                var next = current
                next[stop].location = place.x / length
                return next
            })
        return GradientHandle(title: Text("Gradient stop", bundle: .module), color: stop.color, isSelected: selection == stop.id, session: session, lengths: [length]) { selection = stop.id }
            .environment(\.layoutDirection, layoutDirection).onDeleteCommand(perform: stops.count < 3 ? nil : { remove(stop.id) })
    }

    private func insert(at location: Double) {
        let stop = ColorGradient.Stop(color: gradient.value.color(at: location) ?? .white, location: location)
        gradient.set(ColorGradient(stops: stops + [stop], interpolation: gradient.value.interpolation))
        selection = stop.id
    }

    private func remove(_ id: ColorGradient.Stop.ID?) {
        let index = stops.firstIndex { $0.id == id } ?? 0
        let remaining = stops.filter { $0.id != id }
        gradient.set(ColorGradient(stops: remaining, interpolation: gradient.value.interpolation))
        selection = remaining.isEmpty ? nil : remaining[min(index, remaining.count - 1)].id
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension ColorGradient {
    var openLocation: Double {
        let edges: [[Double]] = [[0], stops.map(\.location), [1]]
        let widest = edges.joined().adjacentPairs().max { left, right in left.1 - left.0 < right.1 - right.0 }
        return widest.map { gap in (gap.0 + gap.1) / 2 } ?? 0.5
    }

    fileprivate subscript(stop: Stop) -> Stop {
        get { stops[id: stop.id] ?? stop }
        set { stops = IdentifiedArray(uniqueElements: stops.map { $0.id == stop.id ? newValue : $0 }) }
    }
}

extension GradientFill.Geometry {
    fileprivate var kind: GradientKind {
        switch self {
        case .linear: .linear
        case .radial: .radial
        case .angular: .angular
        case .mesh: .mesh
        }
    }

    fileprivate var angle: Double {
        get {
            switch self {
            case .linear(let angle), .angular(_, let angle): angle
            case .radial, .mesh: 90
            }
        }
        set {
            self =
                switch self {
                case .linear: .linear(angleDegrees: newValue)
                case .angular(let center, _): .angular(center: center, angleDegrees: newValue)
                case .radial, .mesh: self
                }
        }
    }

    fileprivate var center: CGPoint {
        get {
            switch self {
            case .radial(let center, _, _), .angular(let center, _): center
            case .linear, .mesh: CGPoint(x: 0.5, y: 0.5)
            }
        }
        set {
            self =
                switch self {
                case .radial(_, let start, let end): .radial(center: newValue, startRadiusRatio: start, endRadiusRatio: end)
                case .angular(_, let angle): .angular(center: newValue, angleDegrees: angle)
                case .linear, .mesh: self
                }
        }
    }

    fileprivate var radii: SIMD2<Double> {
        get {
            switch self {
            case .radial(_, let start, let end): SIMD2(start, end)
            case .linear, .angular, .mesh: SIMD2(0, 1)
            }
        }
        set {
            self =
                switch self {
                case .radial(let center, _, _): .radial(center: center, startRadiusRatio: newValue.x, endRadiusRatio: newValue.y)
                case .linear, .angular, .mesh: self
                }
        }
    }

    fileprivate var mesh: ColorMesh? {
        get {
            switch self {
            case .mesh(let mesh): mesh
            case .linear, .radial, .angular: nil
            }
        }
        set { self = newValue.map(Self.mesh) ?? self }
    }
}

extension CGPoint {
    fileprivate var point: SIMD2<Double> {
        get { SIMD2(Double(x), Double(y)) }
        set { self = CGPoint(x: newValue.x, y: newValue.y) }
    }
}

extension ColorMesh.Point {
    fileprivate var anchor: SIMD2<Double> {
        get { position }
        set {
            let shift = newValue - position
            func moved(_ point: SIMD2<Double>) -> SIMD2<Double> { point + shift }
            let curves = handles.map { handles in Handles(leading: moved(handles.leading), top: moved(handles.top), trailing: moved(handles.trailing), bottom: moved(handles.bottom)) }
            self = Self(position: newValue, color: color, handles: curves)
        }
    }
}

extension PerceptualColor.Interpolation {
    fileprivate static var choices: [Self] { [Hue.allCases.map(Self.oklch), [.oklab, .linear], Gamut.allCases.map(Self.encoded)].flatMap(\.self) }

    fileprivate var title: Text {
        switch self {
        case .oklch(.shorter): Text("OKLCH", bundle: .module)
        case .oklch(.longer): Text("OKLCH (Longer)", bundle: .module)
        case .oklch(.increasing): Text("OKLCH (Increasing)", bundle: .module)
        case .oklch(.decreasing): Text("OKLCH (Decreasing)", bundle: .module)
        case .oklch(.unconstrained): Text("OKLCH (Unconstrained)", bundle: .module)
        case .oklab: Text("OKLab", bundle: .module)
        case .linear: Text("Linear Light", bundle: .module)
        case .encoded(let gamut): Text(gamut.title)
        }
    }
}
