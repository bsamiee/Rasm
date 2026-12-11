public import Appearance
public import Color
public import Foundation
internal import Interaction
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

public enum GradientGeometryKind: String, CaseIterable, Hashable, Sendable {
    case linear
    case radial
    case angular
    case mesh

    public init(from geometry: GradientGeometry) {
        self =
            switch geometry {
                case .linear: .linear
                case .mesh: .mesh
                case .radial: .radial
                case .angular: .angular
            }
    }

    public var title: LocalizedStringResource {
        switch self {
            case .linear: LocalizedStringResource("Linear", bundle: .module)
            case .radial: LocalizedStringResource("Radial", bundle: .module)
            case .angular: LocalizedStringResource("Angular", bundle: .module)
            case .mesh: LocalizedStringResource("Mesh", bundle: .module)
        }
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

public struct GradientEditor: View {
    // --- [STATE]

    private let title: LocalizedStringResource
    @Binding private var gradient: ColorGradient
    private let supportsOpacity: Bool

    @Environment(\.theme) private var theme
    @Environment(\.isEnabled) private var isEnabled
    @State private var selectedStopID: ColorGradient.Stop.ID?
    @Environment(\.layoutDirection) private var layoutDirection
    @FocusState private var focusedStopID: ColorGradient.Stop.ID?
    @Namespace private var trackSpace
    @State private var drag: (id: ColorGradient.Stop.ID, origin: Double)?
    @State private var retainedGeometries: [GradientGeometryKind: GradientGeometry] = [:]
    @State private var selectedPoint = 0

    public init(
        _ title: LocalizedStringResource,
        gradient: Binding<ColorGradient>,
        supportsOpacity: Bool = true,
    ) {
        self.title = title
        _gradient = gradient
        self.supportsOpacity = supportsOpacity
    }

    private var activeStopID: ColorGradient.Stop.ID? {
        selectedStopID.flatMap { id in gradient[id: id] != nil ? id : nil } ?? gradient.stops.first?.id
    }

    private var angleDegrees: Double {
        switch gradient.geometry {
            case .linear(let degrees), .angular(_, let degrees): degrees
            case .radial, .mesh: 90.0
        }
    }

    // --- [BODY]

    public var body: some View {
        let shape = theme.radii.concentricShape(tier: .card)

        VStack(alignment: .leading, spacing: theme.spacing.sm) {
            geometryAndSpaceControls
            if case .mesh(let grid) = gradient.geometry {
                meshControls(grid)
            } else {
                gradientBarTrack
                if let activeStopID, let stop = gradient[id: activeStopID] {
                    selectedStopControls(stop: stop)
                }
            }
        }
        .padding(theme.spacing.sm)
        .surface(.panel, in: shape)
        .trackFocusModality()
        .accessibilityElement(children: .contain)
        .accessibilityLabel(Text(title))
    }

    // --- [CONTROLS]

    private var geometryAndSpaceControls: some View {
        let geometryBinding = Binding<GradientGeometryKind>(
            get: { GradientGeometryKind(from: gradient.geometry) },
            set: { kind in
                let previousKind = GradientGeometryKind(from: gradient.geometry)
                guard kind != previousKind else { return }
                retainedGeometries[previousKind] = gradient.geometry
                if let retained = retainedGeometries[kind] {
                    gradient.geometry = retained
                    return
                }
                gradient.geometry =
                    switch kind {
                        case .linear: .linear(angleDegrees: angleDegrees)
                        case .radial: .radial(center: CGPoint(x: 0.5, y: 0.5), startRadiusRatio: 0, endRadiusRatio: 1)
                        case .angular: .angular(center: CGPoint(x: 0.5, y: 0.5), angleDegrees: angleDegrees)
                        case .mesh:
                            MeshGrid(
                                rows: 2,
                                columns: 2,
                                points: [0.0, 1.0].flatMap { y in
                                    [0.0, 1.0].map { x in MeshStop(position: SIMD2(x, y), color: gradient.color(at: x) ?? .white) }
                                },
                            ).map(GradientGeometry.mesh) ?? gradient.geometry
                    }
            },
        )
        let interpolationSpaces = HueInterpolation.allCases.map(GradientInterpolationSpace.oklch) + [.oklab, .displayP3Linear, .sRGBLinear]

        return HStack(spacing: theme.spacing.xs) {
            Picker(selection: geometryBinding) {
                ForEach(GradientGeometryKind.allCases, id: \.self) { kind in
                    Text(kind.title).tag(kind)
                }
            } label: {
                Text("Type", bundle: .module)
            }
            .labelsHidden()
            .pickerStyle(.segmented)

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
            }
            .labelsHidden()
            .frame(width: 108)
            .disabled(GradientGeometryKind(from: gradient.geometry) == .mesh)
        }
    }

    private var gradientBarTrack: some View {
        let barShape = theme.radii.concentricShape(tier: .control)
        let reversed = layoutDirection == .rightToLeft

        return VStack(alignment: .leading, spacing: theme.spacing.xs) {
            GeometryReader { proxy in
                let geometry = SliderTrackGeometry(width: proxy.size.width, thumbDiameter: 18, layoutDirection: layoutDirection)
                ZStack {
                    ColorCheckerboard()
                        .overlay(LinearGradient(stops: gradient.sampledStops(), startPoint: reversed ? .trailing : .leading, endPoint: reversed ? .leading : .trailing))
                        .clipShape(barShape)
                        .hairlineBorder(theme.colors.border, in: barShape)
                        .frame(width: geometry.travel, height: 28)
                        .onTapGesture { location in
                            guard isEnabled, geometry.travel > 0 else { return }
                            insertStop(at: geometry.fraction(at: location.x + geometry.thumbDiameter / 2))
                        }
                        .accessibilityAddTraits(.isButton)
                        .accessibilityLabel(Text("Add Stop", bundle: .module))
                        .accessibilityAction { if isEnabled { insertStop(at: 0.5) } }

                    ForEach(gradient.stops) { stop in
                        stopHandle(stop, geometry: geometry)
                            .position(x: geometry.position(at: stop.location), y: proxy.size.height / 2)
                    }
                }
                .coordinateSpace(.named(trackSpace))
                .environment(\.layoutDirection, .leftToRight)
            }
            .frame(height: 36)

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
        let visual = Circle()
            .fill(stop.color.swiftUIColor)
            .frame(width: geometry.thumbDiameter, height: geometry.thumbDiameter)
            .hairlineBorder(borderColor, in: Circle(), widthMultiplier: isSelected ? 2.5 : 2)
            .focusVisibleRing(isFocused: focusedStopID == stop.id, in: Circle())
            .shadow(radius: 2)
        let interactive =
            visual
            .pointerDrag(dragConfig, coordinateSpace: .named(trackSpace), isEnabled: isEnabled) { transition in
                handleStopDrag(stop: stop, transition: transition, geometry: geometry)
            }
            .cursorStyle(.grabIdle)
            .focusable(isEnabled)
            .focused($focusedStopID, equals: stop.id)
            .focusEffectDisabled()
            .onKeyPress(keys: [.leftArrow, .rightArrow, .delete], phases: [.down, .repeat]) { press in
                handleStopKeyPress(press, stop: stop)
            }
        let percentFormat = FloatingPointFormatStyle<Double>.Percent.percent.precision(.fractionLength(0))
        let valueLabel = Text(stop.location, format: percentFormat)
        let traits: AccessibilityTraits = isSelected ? .isSelected : []
        return
            interactive
            .accessibilityLabel(Text("Gradient stop", bundle: .module))
            .accessibilityValue(valueLabel)
            .accessibilityAddTraits(traits)
            .accessibilityAdjustableAction { direction in
                adjustStop(stop, direction: direction)
            }
    }

    private func handleStopKeyPress(_ press: KeyPress, stop: ColorGradient.Stop) -> KeyPress.Result {
        guard isEnabled else { return .ignored }
        if press.key == .delete, gradient.stops.count > 2 {
            removeStop(stop.id)
            return .handled
        }
        guard let delta = ValueScrubbingMath.keyboardDelta(key: press.key, modifiers: press.modifiers, axes: .horizontal, layoutDirection: layoutDirection) else { return .ignored }
        selectedStopID = stop.id
        moveStop(stop.id, to: stop.location + delta.x / 100)
        return .handled
    }

    private func adjustStop(_ stop: ColorGradient.Stop, direction: AccessibilityAdjustmentDirection) {
        guard isEnabled else { return }
        selectedStopID = stop.id
        switch direction {
            case .increment: moveStop(stop.id, to: stop.location + 0.01)
            case .decrement: moveStop(stop.id, to: stop.location - 0.01)
            @unknown default: break
        }
    }

    private var angleSlider: some View {
        let angleBinding = Binding<Double>(
            get: { angleDegrees },
            set: { updated in
                switch gradient.geometry {
                    case .linear:
                        gradient.geometry = .linear(angleDegrees: updated)
                    case .angular(let center, _):
                        gradient.geometry = .angular(center: center, angleDegrees: updated)
                    case .radial, .mesh:
                        break
                }
            },
        )
        return Slider(value: angleBinding, in: 0...360) {
            Text("Angle", bundle: .module)
        } currentValueLabel: {
            Text(verbatim: "\(angleDegrees.formatted(.number.precision(.fractionLength(0))))°")
                .font(theme.typography.caption)
                .monospacedDigit()
                .foregroundStyle(theme.colors.secondary)
        }
    }

    private func selectedStopControls(stop: ColorGradient.Stop) -> some View {
        let stopID = stop.id
        let stopColorBinding = Binding<PerceptualColor>(
            get: { gradient[id: stopID]?.color ?? stop.color },
            set: { updated in gradient[id: stopID] = gradient[id: stopID]?.withColor(updated) },
        )
        let stopLocationBinding = Binding<Double>(
            get: { gradient[id: stopID]?.location ?? stop.location },
            set: { moveStop(stopID, to: $0) },
        )

        return VStack(alignment: .leading, spacing: theme.spacing.xs) {
            HStack(spacing: theme.spacing.xs) {
                Slider(value: stopLocationBinding, in: 0...1) {
                    Text("Stop Position", bundle: .module)
                } currentValueLabel: {
                    Text(stop.location, format: .percent.precision(.fractionLength(0)))
                        .font(theme.typography.caption)
                        .monospacedDigit()
                        .foregroundStyle(theme.colors.secondary)
                }

                if gradient.stops.count > 2 {
                    Button(role: .destructive) {
                        removeStop(stopID)
                    } label: {
                        Image(systemName: "trash")
                            .font(theme.typography.caption)
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(theme.colors.destructive)
                    .accessibilityLabel(Text("Remove Stop", bundle: .module))
                }
            }

            ColorEditor(
                LocalizedStringResource("Stop Color", bundle: .module),
                color: stopColorBinding,
                supportsOpacity: supportsOpacity,
            )
        }
    }

    private func meshControls(_ grid: MeshGrid) -> some View {
        let index = min(selectedPoint, grid.points.count - 1)
        return VStack(alignment: .leading, spacing: theme.spacing.xs) {
            ColorCheckerboard()
                .overlay(
                    Rectangle().fill(
                        MeshGradient(
                            width: grid.columns,
                            height: grid.rows,
                            points: grid.points.map { point in SIMD2(Float(point.position.x), Float(point.position.y)) },
                            colors: grid.points.map(\.color.swiftUIColor),
                        )
                    )
                )
                .clipShape(theme.radii.concentricShape(tier: .control))
                .frame(height: 100)
                .accessibilityHidden(true)
            Picker(selection: Binding(get: { index }, set: { selectedPoint = $0 })) {
                ForEach(Array(grid.points.enumerated()), id: \.offset) { offset, point in
                    Label {
                        Text(offset + 1, format: .number)
                    } icon: {
                        Circle().fill(point.color.swiftUIColor).frame(width: 12, height: 12)
                    }
                    .tag(offset)
                }
            } label: {
                Text("Mesh", bundle: .module)
            }
            ColorEditor(
                LocalizedStringResource("Stop Color", bundle: .module),
                color: Binding(
                    get: {
                        guard case .mesh(let current) = gradient.geometry, current.points.indices.contains(index) else { return grid.points[index].color }
                        return current.points[index].color
                    },
                    set: { color in
                        guard case .mesh(let current) = gradient.geometry, current.points.indices.contains(index) else { return }
                        let points = current.points.enumerated().map { offset, point in offset == index ? MeshStop(position: point.position, color: color) : point }
                        if let updated = MeshGrid(rows: current.rows, columns: current.columns, points: points) {
                            gradient.geometry = .mesh(updated)
                        }
                    },
                ),
                supportsOpacity: supportsOpacity,
            )
        }
    }

    // --- [MUTATIONS]

    private func insertStop(at location: Double) {
        let sampled = gradient.color(at: location) ?? .white
        let inserted = ColorGradient.Stop(color: sampled, location: location)
        gradient[id: inserted.id] = inserted
        selectedStopID = inserted.id
    }

    private func removeStop(_ id: ColorGradient.Stop.ID) {
        guard gradient.stops.count > 2 else { return }
        gradient[id: id] = nil
        if selectedStopID == id {
            selectedStopID = gradient.stops.first?.id
        }
    }

    private func moveStop(_ id: ColorGradient.Stop.ID, to location: Double) {
        gradient[id: id] = gradient[id: id]?.withLocation(location)
    }

    private func handleStopDrag(stop: ColorGradient.Stop, transition: Drag.Transition, geometry: SliderTrackGeometry) {
        switch (transition.phase, transition.sample) {
            case (.active, let sample?), (.ended, let sample?):
                guard geometry.travel > 0 else { return }
                if drag?.id != stop.id {
                    drag = (stop.id, stop.location)
                    selectedStopID = stop.id
                    focusedStopID = stop.id
                }
                guard let origin = drag?.origin else { return }
                let sign = ValueScrubbingMath.directionalSign(axis: .horizontal, layoutDirection: layoutDirection)
                let location = ColorGradient.Stop.normalizedLocation(origin + sign * Double(sample.translation.width / geometry.travel))
                moveStop(stop.id, to: location)
                if transition.phase == .ended { drag = nil }
            case (.ended, nil): drag = nil
            case (.cancelled, _):
                if let active = drag.take() { moveStop(active.id, to: active.origin) }
            case (.idle, _), (.pending, _), (.active, nil): break
        }
    }
}
