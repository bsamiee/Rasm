public import Color
public import Foundation
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

private enum GradientGeometryKind: String, CaseIterable, Hashable, Sendable {
    case linear
    case radial
    case angular
    case mesh

    init(from geometry: GradientGeometry) {
        self =
            switch geometry {
            case .linear: .linear
            case .mesh: .mesh
            case .radial: .radial
            case .angular: .angular
            }
    }

    var title: LocalizedStringResource {
        switch self {
        case .linear: LocalizedStringResource("Linear", bundle: .module)
        case .radial: LocalizedStringResource("Radial", bundle: .module)
        case .angular: LocalizedStringResource("Angular", bundle: .module)
        case .mesh: LocalizedStringResource("Mesh", bundle: .module)
        }
    }
}

// --- [MODELS] --------------------------------------------------------------------------

public struct GradientEditorMetrics: Codable, Hashable, Sendable {
    public static let standard = Self()

    public var colorSpacePickerWidth: CGFloat
    public var stopHandleDiameter: CGFloat
    public var barHeight: CGFloat
    public var trackHeight: CGFloat
    public var selectedStopBorderMultiplier: CGFloat
    public var stopBorderMultiplier: CGFloat
    public var stopShadowRadius: CGFloat
    public var meshPreviewHeight: CGFloat
    public var meshPointSwatchSize: CGFloat
    public var contentPadding: CGFloat?
    public var sectionSpacing: CGFloat?
    public var controlSpacing: CGFloat?

    public init(
        colorSpacePickerWidth: CGFloat = 108, stopHandleDiameter: CGFloat = 18, barHeight: CGFloat = 28, trackHeight: CGFloat = 36, selectedStopBorderMultiplier: CGFloat = 2.5,
        stopBorderMultiplier: CGFloat = 2, stopShadowRadius: CGFloat = 2, meshPreviewHeight: CGFloat = 100, meshPointSwatchSize: CGFloat = 12, contentPadding: CGFloat? = nil,
        sectionSpacing: CGFloat? = nil, controlSpacing: CGFloat? = nil
    ) {
        self.colorSpacePickerWidth = colorSpacePickerWidth.isFinite && colorSpacePickerWidth > 0 ? colorSpacePickerWidth : 108
        self.stopHandleDiameter = stopHandleDiameter.isFinite && stopHandleDiameter > 0 ? stopHandleDiameter : 18
        self.barHeight = barHeight.isFinite && barHeight > 0 ? barHeight : 28
        self.trackHeight = trackHeight.isFinite && trackHeight > 0 ? trackHeight : 36
        self.selectedStopBorderMultiplier = selectedStopBorderMultiplier.isFinite && selectedStopBorderMultiplier >= 0 ? selectedStopBorderMultiplier : 2.5
        self.stopBorderMultiplier = stopBorderMultiplier.isFinite && stopBorderMultiplier >= 0 ? stopBorderMultiplier : 2
        self.stopShadowRadius = stopShadowRadius.isFinite && stopShadowRadius >= 0 ? stopShadowRadius : 2
        self.meshPreviewHeight = meshPreviewHeight.isFinite && meshPreviewHeight > 0 ? meshPreviewHeight : 100
        self.meshPointSwatchSize = meshPointSwatchSize.isFinite && meshPointSwatchSize > 0 ? meshPointSwatchSize : 12
        self.contentPadding = contentPadding.flatMap { value in value.isFinite && value >= 0 ? value : nil }
        self.sectionSpacing = sectionSpacing.flatMap { value in value.isFinite && value >= 0 ? value : nil }
        self.controlSpacing = controlSpacing.flatMap { value in value.isFinite && value >= 0 ? value : nil }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension EnvironmentValues { @Entry public var gradientEditorMetrics = GradientEditorMetrics.standard }

extension View { public func gradientEditorMetrics(_ metrics: GradientEditorMetrics) -> some View { environment(\.gradientEditorMetrics, metrics) } }

@MainActor private final class GradientStopsCache {
    struct Key: Equatable {
        let stops: [ColorGradient.Stop]
        let interpolation: GradientInterpolationSpace
    }

    private var cached: (key: Key, sampled: [SwiftUI.Gradient.Stop])?

    func sampledStops(for gradient: ColorGradient) -> [SwiftUI.Gradient.Stop] {
        let key = Key(stops: gradient.stops, interpolation: gradient.interpolation)
        switch cached {
        case let hit? where hit.key == key: return hit.sampled
        default:
            let sampled = gradient.sampledStops()
            cached = (key, sampled)
            return sampled
        }
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

public struct GradientEditor: View {
    // --- [STATE]

    private enum ToolbarFocus: Hashable {
        case distribute
        case remove
    }

    private static let angleScale: NumericScale = {
        switch NumericScale(in: 0...360, snaps: false) {
        case let scale?: scale
        case nil: preconditionFailure("Invalid angle domain")
        }
    }()

    private static let locationScale: NumericScale = {
        switch NumericScale(in: 0...1, snaps: false) {
        case let scale?: scale
        case nil: preconditionFailure("Invalid stop location domain")
        }
    }()

    private let title: LocalizedStringResource
    @Binding private var gradient: ColorGradient
    private let supportsOpacity: Bool

    @Environment(\.theme) private var theme
    @Environment(\.gradientEditorMetrics) private var metrics
    @Environment(\.isEnabled) private var isEnabled
    @State private var selectedStopID: ColorGradient.Stop.ID?
    @Environment(\.layoutDirection) private var layoutDirection
    @FocusState private var focusedStopID: ColorGradient.Stop.ID?
    @FocusState private var focusedToolbar: ToolbarFocus?
    @Namespace private var trackSpace
    @State private var drag: (id: ColorGradient.Stop.ID, origin: Double, written: Double)?
    @State private var retainedGeometries: [GradientGeometryKind: GradientGeometry] = [:]
    @State private var selectedPoint = 0
    @State private var stopsCache = GradientStopsCache()

    public init(_ title: LocalizedStringResource, gradient: Binding<ColorGradient>, supportsOpacity: Bool = true) {
        self.title = title
        _gradient = gradient
        self.supportsOpacity = supportsOpacity
    }

    private var activeStopID: ColorGradient.Stop.ID? { selectedStopID.flatMap { id in gradient[id: id] != nil ? id : nil } ?? gradient.stops.first?.id }

    private var angleDegrees: Double {
        switch gradient.geometry {
        case .linear(let degrees), .angular(_, let degrees): degrees
        case .radial, .mesh: 90.0
        }
    }

    // --- [BODY]

    public var body: some View {
        let shape = theme.surfaceShape(.card)

        VStack(alignment: .leading, spacing: metrics.sectionSpacing ?? theme.spacing.sm) {
            geometryAndSpaceControls
            switch gradient.geometry {
            case .mesh(let grid): meshControls(grid)
            case .linear, .radial, .angular:
                gradientBarTrack
                activeStopID.flatMap { gradient[id: $0] }.map { selectedStopControls(stop: $0) }
            }
        }.padding(metrics.contentPadding ?? theme.spacing.sm).surface(.panel, in: shape).accessibilityElement(children: .contain).accessibilityLabel(Text(title))
    }

    // --- [CONTROLS]

    private func defaultGeometry(for kind: GradientGeometryKind, fallback: GradientGeometry) -> GradientGeometry {
        switch kind {
        case .linear: .linear(angleDegrees: angleDegrees)
        case .radial: .radial(center: CGPoint(x: 0.5, y: 0.5), startRadiusRatio: 0, endRadiusRatio: 1)
        case .angular: .angular(center: CGPoint(x: 0.5, y: 0.5), angleDegrees: angleDegrees)
        case .mesh:
            MeshGrid.uniform(rows: 2, columns: 2, color: .white).flatMap { grid in grid.withPoints(grid.points.map { point in point.withColor(gradient.color(at: point.position.x) ?? point.color) }) }
                .map(GradientGeometry.mesh) ?? fallback
        }
    }

    private var geometryAndSpaceControls: some View {
        let geometryBinding = Binding<GradientGeometryKind>(
            get: { GradientGeometryKind(from: gradient.geometry) },
            set: { kind, transaction in
                let previous = gradient.geometry
                let previousKind = GradientGeometryKind(from: previous)
                switch kind == previousKind ? nil : kind {
                case let nextKind?:
                    retainedGeometries[previousKind] = previous
                    let restored = retainedGeometries[nextKind] ?? defaultGeometry(for: nextKind, fallback: previous)
                    $gradient.transaction(transaction).wrappedValue.geometry = restored
                case nil: ()
                }
            })
        let interpolationSpaces = HueInterpolation.allCases.map(GradientInterpolationSpace.oklch) + [.oklab, .displayP3Linear, .sRGBLinear]

        return HStack(spacing: metrics.controlSpacing ?? theme.spacing.xs) {
            Picker(selection: geometryBinding) {
                ForEach(GradientGeometryKind.allCases, id: \.self) { kind in Text(kind.title).tag(kind) }
            } label: {
                Text("Type", bundle: .module)
            }.labelsHidden().pickerStyle(.segmented)

            Picker(selection: $gradient.interpolation) {
                ForEach(interpolationSpaces, id: \.self) { space in
                    let label: Text =
                        switch space {
                        case .oklch(.shorter): Text("OKLCH", bundle: .module)
                        case .oklch(.longer): Text("OKLCH (Longer)", bundle: .module)
                        case .oklch(.increasing): Text("OKLCH (Increasing)", bundle: .module)
                        case .oklch(.decreasing): Text("OKLCH (Decreasing)", bundle: .module)
                        case .oklch(.unconstrained): Text("OKLCH (Unconstrained)", bundle: .module)
                        case .oklab: Text("OKLab", bundle: .module)
                        case .displayP3Linear: Text("Display P3", bundle: .module)
                        case .sRGBLinear: Text("sRGB Linear", bundle: .module)
                        }
                    label.tag(space)
                }
            } label: {
                Text("Color Space", bundle: .module)
            }.labelsHidden().frame(width: metrics.colorSpacePickerWidth).disabled(GradientGeometryKind(from: gradient.geometry) == .mesh)
        }
    }

    private var gradientBarTrack: some View {
        let barShape = theme.surfaceShape(.control)
        let reversed = layoutDirection == .rightToLeft

        return VStack(alignment: .leading, spacing: metrics.controlSpacing ?? theme.spacing.xs) {
            GeometryReader { proxy in
                let geometry = SliderTrackGeometry(width: proxy.size.width, thumbDiameter: metrics.stopHandleDiameter, layoutDirection: layoutDirection)
                ZStack {
                    ColorCheckerboard().overlay(LinearGradient(stops: stopsCache.sampledStops(for: gradient), startPoint: reversed ? .trailing : .leading, endPoint: reversed ? .leading : .trailing))
                        .clipShape(barShape).hairlineBorder(theme.colors.border, in: barShape).frame(width: geometry.travel, height: metrics.barHeight).onTapGesture { location in
                            switch isEnabled && geometry.travel > 0 ? location : nil {
                            case let point?: insertStop(at: geometry.fraction(at: point.x + geometry.thumbDiameter / 2))
                            case nil: ()
                            }
                        }.accessibilityAddTraits(.isButton).accessibilityLabel(Text("Add Stop", bundle: .module)).accessibilityAction { (isEnabled ? insertStop : nil)?(0.5) }

                    ForEach(gradient.stops) { stop in
                        stopHandle(stop, geometry: geometry).position(x: geometry.position(at: stop.location), y: proxy.size.height / 2).zIndex(activeStopID == stop.id ? 1 : 0)
                    }
                }.coordinateSpace(.named(trackSpace)).environment(\.layoutDirection, .leftToRight)
            }.frame(height: metrics.trackHeight)

            switch gradient.geometry {
            case .linear, .angular: angleSlider
            case .radial, .mesh: EmptyView()
            }
        }
    }

    private func stopHandle(_ stop: ColorGradient.Stop, geometry: SliderTrackGeometry) -> some View {
        let isSelected = activeStopID == stop.id
        let borderColor = isSelected ? theme.colors.accent : theme.colors.canvas
        let dragConfig = Drag.Configuration(minimumDistance: 0, axisLock: .horizontal, cancelsOnEscape: true)
        let visual = Circle().fill(stop.color.swiftUIColor).frame(width: geometry.thumbDiameter, height: geometry.thumbDiameter).hairlineBorder(
            borderColor, in: Circle(), widthMultiplier: isSelected ? metrics.selectedStopBorderMultiplier : metrics.stopBorderMultiplier
        ).focusVisibleRing(isFocused: focusedStopID == stop.id, in: Circle()).shadow(radius: metrics.stopShadowRadius)
        let interactive = visual.pointerDrag(dragConfig, coordinateSpace: .named(trackSpace), isEnabled: isEnabled) { transition in
            handleStopDrag(stop: stop, transition: transition, geometry: geometry)
        }.pointerStyle(isEnabled ? (drag?.id == stop.id ? .grabActive : .grabIdle) : nil).focusable(isEnabled).focused($focusedStopID, equals: stop.id).focusEffectDisabled().onKeyPress(
            keys: [.leftArrow, .rightArrow, .delete, .space, .return], phases: [.down, .repeat]
        ) { press in handleStopKeyPress(press, stop: stop) }
        let percentFormat = FloatingPointFormatStyle<Double>.Percent.percent.precision(.fractionLength(0))
        let valueLabel = Text(stop.location, format: percentFormat)
        let traits: AccessibilityTraits = isSelected ? .isSelected : []
        return interactive.accessibilityLabel(Text("Gradient stop", bundle: .module)).accessibilityValue(valueLabel).accessibilityAddTraits(traits).accessibilityAdjustableAction { direction in
            adjustStop(stop, direction: direction)
        }
    }

    private func handleStopKeyPress(_ press: KeyPress, stop: ColorGradient.Stop) -> KeyPress.Result {
        switch (isEnabled, press.key, press.modifiers.isDisjoint(with: [.command, .control])) {
        case (false, _, _), (_, _, false): return .ignored
        case (true, .delete, true) where gradient.stops.count > 2:
            removeStop(stop.id)
            return .handled
        case (true, .space, true), (true, .return, true):
            selectedStopID = stop.id
            return .handled
        default:
            switch ValueScrubbingMath.keyboardDelta(key: press.key, modifiers: press.modifiers, axes: .horizontal, layoutDirection: layoutDirection) {
            case let delta?:
                selectedStopID = stop.id
                moveStop(stop.id, to: stop.location + delta.x / 100)
                return .handled
            case nil: return .ignored
            }
        }
    }

    private func adjustStop(_ stop: ColorGradient.Stop, direction: AccessibilityAdjustmentDirection) {
        switch (isEnabled, direction) {
        case (true, .increment):
            selectedStopID = stop.id
            moveStop(stop.id, to: stop.location + 0.01)
        case (true, .decrement):
            selectedStopID = stop.id
            moveStop(stop.id, to: stop.location - 0.01)
        default: ()
        }
    }

    private var angleSlider: some View {
        let angleBinding = Binding<Double>(
            get: { angleDegrees },
            set: { updated in
                switch gradient.geometry {
                case .linear: gradient.geometry = .linear(angleDegrees: updated)
                case .angular(let center, _): gradient.geometry = .angular(center: center, angleDegrees: updated)
                case .radial, .mesh: ()
                }
            })
        return HStack(spacing: metrics.controlSpacing ?? theme.spacing.xs) {
            Text("Angle", bundle: .module).font(theme.typography.caption).foregroundStyle(theme.colors.secondary)
            TrackSlider(
                mode: .single(angleBinding), scale: Self.angleScale, track: Capsule().fill(theme.colors.border), format: .number.precision(.fractionLength(0)), unit: Text(verbatim: "°"),
                title: Text("Angle", bundle: .module), hapticPolicy: .endpoints, showsFill: true)
            Text(verbatim: "\(angleDegrees.formatted(.number.precision(.fractionLength(0))))°").font(theme.typography.caption).monospacedDigit().foregroundStyle(theme.colors.secondary)
        }
    }

    private func selectedStopControls(stop: ColorGradient.Stop) -> some View {
        let stopID = stop.id
        let stopColorBinding = Binding<PerceptualColor>(get: { gradient[id: stopID]?.color ?? stop.color }, set: { updated in gradient[id: stopID] = gradient[id: stopID]?.withColor(updated) })
        let stopLocationBinding = Binding<Double>(get: { gradient[id: stopID]?.location ?? stop.location }, set: { moveStop(stopID, to: $0) })

        return VStack(alignment: .leading, spacing: metrics.controlSpacing ?? theme.spacing.xs) {
            HStack(spacing: metrics.controlSpacing ?? theme.spacing.xs) {
                Text("Stop Position", bundle: .module).font(theme.typography.caption).foregroundStyle(theme.colors.secondary)
                TrackSlider(
                    mode: .single(stopLocationBinding), scale: Self.locationScale, track: Capsule().fill(theme.colors.border), format: .number.precision(.fractionLength(2)),
                    title: Text("Stop Position", bundle: .module), hapticPolicy: .endpoints, showsFill: true)
                Text(stop.location, format: .percent.precision(.fractionLength(0))).font(theme.typography.caption).monospacedDigit().foregroundStyle(theme.colors.secondary)

                Button {
                    let last = max(1, gradient.stops.count - 1)
                    let stops = gradient.stops.enumerated().map { index, stop in stop.withLocation(Double(index) / Double(last)) }
                    gradient = ColorGradient(stops: stops, geometry: gradient.geometry, interpolation: gradient.interpolation)
                } label: {
                    Image(systemName: "distribute.horizontal.center").font(theme.typography.caption)
                }.buttonStyle(.plain).focused($focusedToolbar, equals: .distribute).focusEffectDisabled().focusVisibleRing(isFocused: focusedToolbar == .distribute).disabled(gradient.stops.count < 2)
                    .accessibilityLabel(Text("Space stops evenly", bundle: .module))

                (gradient.stops.count > 2 ? stopID : nil).map { id in
                    Button(role: .destructive) {
                        removeStop(id)
                    } label: {
                        Image(systemName: "trash").font(theme.typography.caption)
                    }.buttonStyle(.plain).focused($focusedToolbar, equals: .remove).focusEffectDisabled().focusVisibleRing(isFocused: focusedToolbar == .remove).foregroundStyle(
                        theme.colors.destructive
                    ).accessibilityLabel(Text("Remove Stop", bundle: .module))
                }
            }

            ColorEditor(LocalizedStringResource("Stop Color", bundle: .module), color: stopColorBinding, supportsOpacity: supportsOpacity).id(stopID)
        }
    }

    private func meshControls(_ grid: MeshGrid) -> some View {
        let index = min(max(0, selectedPoint), grid.points.count - 1)
        let points = grid.points.map { point in SIMD2(Float(point.position.x), Float(point.position.y)) }
        let colors = grid.points.map(\.color.swiftUIColor)
        return VStack(alignment: .leading, spacing: metrics.controlSpacing ?? theme.spacing.xs) {
            ColorCheckerboard().overlay(MeshGradient(width: grid.columns, height: grid.rows, points: points, colors: colors)).clipShape(theme.surfaceShape(.control)).frame(
                height: metrics.meshPreviewHeight
            ).accessibilityHidden(true)
            Picker(selection: Binding(get: { index }, set: { selectedPoint = $0 })) {
                ForEach(Array(grid.points.enumerated()), id: \.offset) { offset, point in
                    Label {
                        Text(offset + 1, format: .number)
                    } icon: {
                        Circle().fill(point.color.swiftUIColor).frame(width: metrics.meshPointSwatchSize, height: metrics.meshPointSwatchSize)
                    }.tag(offset)
                }
            } label: {
                Text("Mesh", bundle: .module)
            }
            ColorEditor(
                LocalizedStringResource("Stop Color", bundle: .module),
                color: Binding(
                    get: {
                        switch gradient.geometry {
                        case .mesh(let current) where current.points.indices.contains(index): current.points[index].color
                        default: grid.points[index].color
                        }
                    },
                    set: { color in
                        switch gradient.geometry {
                        case .mesh(let current) where current.points.indices.contains(index):
                            let updatedPoints = current.points.enumerated().map { offset, point in offset == index ? point.withColor(color) : point }
                            switch current.withPoints(updatedPoints) {
                            case let updated?: gradient.geometry = .mesh(updated)
                            case nil: ()
                            }
                        case .linear, .radial, .angular, .mesh: ()
                        }
                    }), supportsOpacity: supportsOpacity
            ).id([grid.rows, grid.columns, index])
        }
    }

    // --- [MUTATIONS]

    private func insertStop(at location: Double) {
        let sampled = gradient.color(at: location) ?? .white
        let inserted = ColorGradient.Stop(color: sampled, location: location)
        gradient[id: inserted.id] = inserted
        selectedStopID = inserted.id
        focusedStopID = inserted.id
    }

    private func removeStop(_ id: ColorGradient.Stop.ID) {
        switch (gradient.stops.count > 2, gradient.stops.firstIndex { stop in stop.id == id }) {
        case (true, let index?):
            gradient[id: id] = nil
            let next = gradient.stops[min(index, gradient.stops.count - 1)].id
            selectedStopID = selectedStopID == id ? next : selectedStopID
            focusedStopID = focusedStopID == id ? next : focusedStopID
        case (false, _), (true, nil): ()
        }
    }

    private func moveStop(_ id: ColorGradient.Stop.ID, to location: Double) { gradient[id: id] = gradient[id: id]?.withLocation(location) }

    private func handleStopDrag(stop: ColorGradient.Stop, transition: Drag.Transition, geometry: SliderTrackGeometry) {
        switch (transition.phase, transition.sample) {
        case (.active, let sample?) where geometry.travel > 0, (.ended, let sample?) where geometry.travel > 0:
            switch drag {
            case let active? where active.id == stop.id: ()
            default:
                drag = gradient[id: stop.id].map { current in (stop.id, current.location, current.location) }
                selectedStopID = stop.id
                focusedStopID = stop.id
            }
            switch drag.flatMap({ active in gradient[id: active.id]?.location == active.written ? active : nil }) {
            case let active?:
                let sign = ValueScrubbingMath.directionalSign(axis: .horizontal, layoutDirection: layoutDirection)
                let location = ColorGradient.Stop.normalizedLocation(active.origin + sign * Double(sample.translation.width / geometry.travel))
                moveStop(active.id, to: location)
                drag?.written = location
            case nil: ()
            }
            drag = transition.phase == .ended ? nil : drag
        case (.ended, _): drag = nil
        case (.cancelled, _):
            switch drag.take().flatMap({ active in gradient[id: active.id]?.location == active.written ? active : nil }) {
            case let active?: moveStop(active.id, to: active.origin)
            case nil: ()
            }
        case (.idle, _), (.pending, _), (.active, _): ()
        }
    }
}
