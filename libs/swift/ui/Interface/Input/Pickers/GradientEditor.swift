internal import Algorithms
private import CasePathsCore
public import Color
internal import ColorUI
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
    public var meshColumns: Int = 2
    public var meshRows: Int = 2
}

public struct GradientEditor: View {
    private let title: Text

    @Edited private var fill: GradientFill

    private let options: ColorOptions

    @Environment(\.theme) private var theme

    @State private var shapes: [GradientKind: GradientFill.Geometry] = [:]
    @State private var revision: UUID?
    @State private var extent = CGSize.zero
    @State private var selectedStop: ColorGradient.Stop.ID?
    @State private var selectedPoint = 0

    public init(_ title: LocalizedStringResource, fill: some EditSource<GradientFill>, options: ColorOptions = .init()) { (self.title, _fill, self.options) = (Text(title), Edited(fill), options) }

    public var body: some View {
        let geometry = $fill.part(\.geometry)
        let layout = VStack(alignment: .leading, spacing: theme.spacing.sm) {
            switch fill.geometry {
            case .mesh(let mesh):
                let session = editing(mesh)
                header {
                    Picker(LocalizedStringResource.colorSpace, selection: session.part(\.interpolation).binding) {
                        Text("Device", bundle: .module).tag(ColorMesh.Interpolation.device)
                        Text("Perceptual", bundle: .module).tag(ColorMesh.Interpolation.perceptual)
                    }
                }
                preview(fill.shapeStyle()) {
                    ForEach(mesh.points.enumerated(), id: \.offset) { index, vertex in
                        GradientHandle.point(
                            title: Text("Point \(index + 1)", bundle: .module), color: vertex.color, size: extent, isSelected: index == min(selectedPoint, mesh.points.count - 1),
                            session: session.part(\.[index].anchor)
                        ) { selectedPoint = index }
                    }.id([mesh.columns, mesh.rows])
                }
                meshControls(mesh, session: session)
            case .linear, .radial, .angular:
                let samples = fill.gradient.sampledStops()
                header {
                    Picker(LocalizedStringResource.colorSpace, selection: $fill.part(\.gradient.interpolation).binding) {
                        ForEach(PerceptualColor.Interpolation.choices, id: \.self) { space in space.title }
                    }
                }
                preview(fill.geometry.shapeStyle(stops: samples)) {
                    (geometry[case: \.radial, \.center] ?? geometry[case: \.angular, \.center]).map { center in
                        GradientHandle.point(title: Text(.center), color: .white, size: extent, isSelected: true, session: center.part(\.point)) {}
                    }
                }
                (geometry[case: \.linear, \.self] ?? geometry[case: \.angular, \.angleDegrees]).map { amount(.angle(Text(.angle)), $0) }
                fill.geometry.radial.map { radial in
                    let radii = geometry.map(
                        { shape in
                            let values = shape.radial ?? radial
                            return SIMD2(values.startRadiusRatio, values.endRadiusRatio)
                        }, { pair, current in current.radial.map { .radial(center: $0.center, startRadiusRatio: pair.x, endRadiusRatio: pair.y) } ?? current })
                    return Group {
                        radius(.start, radii.part(\.innerRadius))
                        radius(.end, radii.part(\.outerRadius))
                    }
                }
                gradientControls(samples)
            }
        }
        return layout.onChange(of: fill) { shapes = $fill.isActive || $fill.revision != revision ? shapes : [:] }.onChange(of: $fill.revision, initial: true) { _, next in revision = next }.padding(
            theme.spacing.sm
        ).surface(options.surface, in: theme.surfaceShape(options.corners)).accessibilityElement(children: .contain).accessibilityLabel(title)
    }

    private func header(@ContentBuilder spaces: () -> some View) -> some View {
        let kind = Binding<GradientKind>(get: { fill.geometry.kind }, set: reshape)
        return HStack(spacing: theme.spacing.xs) {
            Picker(LocalizedStringResource.gradientType, selection: kind) { ForEach(GradientKind.allCases, id: \.self) { kind in Text(kind.title) } }.labelsHidden().pickerStyle(.segmented)
            spaces().labelsHidden().fixedSize()
        }
    }

    private func reshape(_ kind: GradientKind) {
        let geometry = fill.geometry
        shapes[geometry.kind] = geometry
        func created() -> GradientFill.Geometry {
            let (columns, rows) = (max(2, theme.gradientEditor.meshColumns), max(2, theme.gradientEditor.meshRows))
            switch kind {
            case .linear: return geometry.angular.map { .linear(angleDegrees: $0.angleDegrees) } ?? .linear()
            case .radial: return geometry.angular.map { .radial(center: $0.center) } ?? .radial()
            case .angular: return geometry.linear.map { .angular(angleDegrees: $0) } ?? geometry.radial.map { .angular(center: $0.center) } ?? .angular()
            case .mesh: return ColorMesh(columns: columns, rows: rows) { place in fill.gradient.color(at: place.x) ?? .white }.map(GradientFill.Geometry.mesh) ?? geometry
            }
        }
        $fill.part(\.geometry).set(shapes[kind] ?? created())
    }

    private func editing(_ mesh: ColorMesh) -> EditSession<ColorMesh> {
        func target(_ geometry: GradientFill.Geometry) -> ColorMesh? { geometry.mesh.flatMap { live in (live.columns, live.rows) == (mesh.columns, mesh.rows) ? live : nil } }
        return $fill.part(\.geometry).map({ target($0) ?? mesh }, { next, current in target(current) == nil ? current : .mesh(next) })
    }

    private func preview(_ style: AnyShapeStyle, @ContentBuilder handles: () -> some View) -> some View {
        let shape = theme.surfaceShape(.control)
        return ZStack {
            ColorCheckerboard().overlay(Rectangle().fill(style)).clipShape(shape).hairlineBorder(.theme(.border), in: shape).accessibilityHidden(true)
            handles()
        }.onGeometryChange(for: CGSize.self, of: \.size) { size in extent = size }.frame(height: theme.gradientEditor.previewHeight).environment(\.layoutDirection, .leftToRight)
    }

    @ContentBuilder private func meshControls(_ mesh: ColorMesh, session: EditSession<ColorMesh>) -> some View {
        let index = min(selectedPoint, mesh.points.count - 1)
        HStack(spacing: theme.spacing.xs) {
            Picker(selection: Binding(get: { index }, set: { selectedPoint = $0 })) {
                ForEach(mesh.points.indices, id: \.self) { place in Text("Point \(place + 1)", bundle: .module) }
            } label: {
                Text(.mesh)
            }.labelsHidden().fixedSize()
            Toggle(isOn: session.part(\.smoothsColors).binding) { Text("Smooth Colors", bundle: .module) }
        }
        ColorField(LocalizedStringResource("Background", bundle: .module), color: session.part(\.background), options: options).id([mesh.columns, mesh.rows])
        ColorPanel(title: Text("Point \(index + 1)", bundle: .module), color: Edited(session.part(\.[index].color)), options: options).id([mesh.columns, mesh.rows, index])
    }

    @ContentBuilder private func gradientControls(_ samples: [SwiftUI.Gradient.Stop]) -> some View {
        let stops = fill.gradient.stops
        let stop = selectedStop.flatMap { stops[id: $0] } ?? stops.first
        GradientBar(gradient: $fill.part(\.gradient), samples: samples, selection: Binding(get: { stop?.id }, set: { selectedStop = $0 }))
        stop.map { stop in
            Group {
                amount(.unit(Text(.position)), $fill.part(\.gradient[stop].location))
                ColorPanel(title: Text(.stopColor), color: Edited($fill.part(\.gradient[stop].color)), options: options)
            }.id(stop.id)
        }
    }

    private func radius(_ title: LocalizedStringResource, _ session: EditSession<Double>) -> some View {
        ValueSlider(
            title, selection: .value(session), scale: NumericScale(in: 0...1, snaps: false), limits: 0 ... .infinity,
            format: FloatingPointFormatStyle<Double>.Percent.percent.precision(.fractionLength(0)))
    }

    private func amount(_ axis: AdjustableAxis, _ session: EditSession<Double>) -> some View {
        AdjustableTrack(axis: axis, session: session.part(\.paired)) { theme.surfaceShape(theme.slider.trackShape).fill(.theme(theme.slider.trackColor)) }
    }
}

private enum GradientKind: CaseIterable {
    case linear, radial, angular, mesh

    var title: LocalizedStringResource {
        switch self {
        case .linear: LocalizedStringResource.linear
        case .radial: LocalizedStringResource.radial
        case .angular: LocalizedStringResource.angular
        case .mesh: LocalizedStringResource.mesh
        }
    }
}

extension SIMD2<Double> {

    fileprivate var innerRadius: Double {
        get { x }
        set { self = SIMD2(Swift.max(0, newValue), Swift.max(y, newValue, 0)) }
    }

    fileprivate var outerRadius: Double {
        get { y }
        set { self = SIMD2(Swift.max(0, Swift.min(x, newValue)), Swift.max(0, newValue)) }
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
        zip(lengths, [(Axis.horizontal, "X"), (.vertical, "Y")]).map { length, side in
            let (axis, name) = side
            return AdjustableAxis(lengths.count == 1 ? title : Text("\(title) \(Text(verbatim: name))", bundle: .module), on: NumericScale(in: 0...length, step: 1, snaps: false)) { value, locale in
                Text("\(accessibilityName: color.swiftUIColor), \(Text(value / length, format: .percent.precision(.fractionLength(0)).locale(locale)))", bundle: .module)
            }.along(axis)
        }
    }

    var body: some View {
        let metrics = theme.gradientEditor
        let style: (border: SolvedColorScheme.Role, width: CGFloat, traits: AccessibilityTraits, zIndex: Double) =
            isSelected ? (.accent, metrics.selectedHandleBorder, .isSelected, 1) : (.canvas, metrics.handleBorder, [], 0)
        Circle().fill(color.swiftUIColor).frame(width: metrics.handleDiameter, height: metrics.handleDiameter).hairlineBorder(.theme(style.border), in: Circle(), widthMultiplier: style.width).shadow(
            radius: metrics.handleShadowRadius
        ).contentShape(.focusEffect, Circle()).modifier(Adjusting(session: session, parts: parts, pointer: .steps(every: 1), feedback: theme.slider.feedback, onHold: { _ in onSelect() })).modifier(
            AdjustingElement(session: session, parts: parts, pointer: .steps(every: 1))
        ).simultaneousGesture(TapGesture().onEnded { onSelect() }).accessibilityAddTraits(style.traits).zIndex(style.zIndex)
    }

    static func point(title: Text, color: PerceptualColor, size: CGSize, isSelected: Bool, session: EditSession<SIMD2<Double>>, onSelect: @escaping () -> Void) -> some View {
        let extent = SIMD2(Double(max(size.width, 1)), Double(max(size.height, 1)))
        let place = session.value * extent
        func flip(_ point: SIMD2<Double>) -> SIMD2<Double> { SIMD2(point.x, 1 - point.y) }
        let handle = session.map({ flip($0) * extent }, { point, _ in flip(point / extent) })
        return Self(title: title, color: color, isSelected: isSelected, session: handle, lengths: [extent.x, extent.y], onSelect: onSelect).position(x: place.x, y: place.y)
    }
}

private struct GradientBar: View {
    let gradient: EditSession<ColorGradient>
    let samples: [SwiftUI.Gradient.Stop]

    @Binding var selection: ColorGradient.Stop.ID?

    @Environment(\.theme) private var theme
    @Environment(\.layoutDirection) private var layoutDirection

    @State private var extent = CGSize.zero

    private var stops: IdentifiedArrayOf<ColorGradient.Stop> { gradient.value.stops }

    var body: some View {
        let metrics = theme.gradientEditor
        HStack(spacing: theme.spacing.xs) {
            let inset = min(metrics.handleDiameter, extent.width) / 2
            let area = CGRect(origin: .zero, size: extent).insetBy(dx: inset, dy: 0)
            let line = AdjustmentTrack(in: area, of: extent, along: .horizontal, isReversed: false, layoutDirection: layoutDirection)
            ZStack {
                track.frame(width: line.length, height: metrics.barHeight).onTapGesture { place in insert(at: line.fraction(at: place.x + inset)) }.accessibilityHidden(true)
                ForEach(stops.enumerated(), id: \.element.id) { index, stop in
                    handle(stop, at: index, length: Double(max(line.length, 1))).position(x: line.position(at: stop.location), y: extent.height / 2)
                }
            }.environment(\.layoutDirection, .leftToRight).frame(maxWidth: .infinity).onGeometryChange(for: CGSize.self, of: \.size) { size in extent = size }.frame(
                height: max(metrics.barHeight, metrics.handleDiameter))
            Picker(selection: $selection) {
                ForEach(stops.enumerated(), id: \.element.id) { index, stop in
                    Text("\(name(of: index)), \(Text(stop.location, format: .percent.precision(.fractionLength(0))))", bundle: .module).tag(Optional(stop.id))
                }
            } label: {
                Text(.gradientStop)
            }.labelsHidden().fixedSize()
            IconButton(Text(.addStop), icon: .artwork(.symbol(theme.symbols.add))) { insert(at: gradient.value.openLocation) }
            IconButton(Text(.spaceStopsEvenly), icon: .artwork(.symbol(theme.symbols.distribute))) { gradient.set(gradient.value.distributed()) }
            IconButton(Text(.removeStop), icon: .artwork(.symbol(theme.symbols.delete)), role: .destructive) { remove(selection) }.disabled(stops.count < 3)
        }
    }

    private var track: some View {
        let shape = theme.surfaceShape(.control)
        let (start, end): (UnitPoint, UnitPoint) = layoutDirection == .rightToLeft ? (.trailing, .leading) : (.leading, .trailing)
        return ColorCheckerboard().overlay(LinearGradient(stops: samples, startPoint: start, endPoint: end)).clipShape(shape).hairlineBorder(.theme(.border), in: shape)
    }

    private func name(of index: Int) -> Text { Text("\(Text(.gradientStop)) \(Text(index + 1, format: .number))", bundle: .module) }

    private func handle(_ stop: ColorGradient.Stop, at index: Int, length: Double) -> some View {
        let session = gradient.part(\.[stop].location).map({ SIMD2<Double>($0 * length, 0) }, { place, _ in place.x / length })
        return GradientHandle(title: name(of: index), color: stop.color, isSelected: selection == stop.id, session: session, lengths: [length]) { selection = stop.id }.environment(
            \.layoutDirection, layoutDirection
        ).onDeleteCommand(perform: stops.count < 3 ? nil : { remove(stop.id) })
    }

    private func insert(at location: Double) {
        let stop = ColorGradient.Stop(color: gradient.value.color(at: location) ?? .white, location: location)
        gradient.set(ColorGradient(stops: stops + [stop], interpolation: gradient.value.interpolation))
        selection = gradient.value.stops[id: stop.id] == nil ? selection : stop.id
    }

    private func remove(_ id: ColorGradient.Stop.ID?) {
        let index = id.flatMap(stops.index(id:)) ?? 0
        let remaining = stops.count > 2 ? stops.filter { $0.id != id } : stops
        gradient.set(ColorGradient(stops: remaining, interpolation: gradient.value.interpolation))
        let kept = stops
        selection = kept.isEmpty || id.map(kept.ids.contains) == true ? selection : kept[min(index, kept.count - 1)].id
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
        set { stops[id: stop.id] = stops[id: stop.id].map { _ in newValue } }
    }
}

extension GradientFill.Geometry {
    fileprivate var kind: GradientKind {
        switch self {
        case .linear: .linear
        case .angular: .angular
        case .radial: .radial
        case .mesh: .mesh
        }
    }
}

extension PerceptualColor.Interpolation.Hue {
    fileprivate var title: Text {
        switch self {
        case .shorter: Text("OKLCH", bundle: .module)
        case .longer: Text("OKLCH (Longer)", bundle: .module)
        case .increasing: Text("OKLCH (Increasing)", bundle: .module)
        case .decreasing: Text("OKLCH (Decreasing)", bundle: .module)
        case .unconstrained: Text("OKLCH (Unconstrained)", bundle: .module)
        }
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
        case .oklch(let hue): hue.title
        case .oklab: Text("OKLab", bundle: .module)
        case .linear: Text(.linearLight)
        case .encoded(let gamut): Text(gamut.title)
        }
    }
}
