public import Appearance
public import Foundation
internal import Pointer
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

public enum GradientGeometryKind: String, CaseIterable, Hashable, Sendable {
    case linear
    case radial
    case angular

    public init(from geometry: GradientGeometry) {
        self =
            switch geometry {
                case .linear, .mesh: .linear
                case .radial: .radial
                case .angular: .angular
            }
    }

    public var title: LocalizedStringResource {
        switch self {
            case .linear: LocalizedStringResource("Linear", bundle: #bundle)
            case .radial: LocalizedStringResource("Radial", bundle: #bundle)
            case .angular: LocalizedStringResource("Angular", bundle: #bundle)
        }
    }
}

public enum GradientSpaceOption: String, CaseIterable, Hashable, Sendable {
    case oklchShorter
    case oklchLonger
    case oklab
    case displayP3Linear
    case sRGBLinear

    public init(from space: GradientInterpolationSpace) {
        self =
            switch space {
                case .oklch(.longer): .oklchLonger
                case .oklch: .oklchShorter
                case .oklab: .oklab
                case .displayP3Linear: .displayP3Linear
                case .sRGBLinear: .sRGBLinear
            }
    }

    private var traits: (space: GradientInterpolationSpace, label: String) {
        switch self {
            case .oklchShorter: (.oklch(.shorter), "OKLCH")
            case .oklchLonger: (.oklch(.longer), "OKLCH (Long)")
            case .oklab: (.oklab, "OKLab")
            case .displayP3Linear: (.displayP3Linear, "Display P3")
            case .sRGBLinear: (.sRGBLinear, "sRGB Linear")
        }
    }

    public var space: GradientInterpolationSpace { traits.space }
    public var label: String { traits.label }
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
    @State private var trackWidth: CGFloat = 240
    @State private var dragStartLocations: [ColorGradient.Stop.ID: Double] = [:]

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
            gradientBarTrack
            if let activeStopID, let stop = gradient[id: activeStopID] {
                selectedStopControls(stopID: activeStopID, stop: stop)
            }
        }
        .padding(theme.spacing.sm)
        .surface(.panel, in: shape)
        .onAppear {
            if selectedStopID == nil {
                selectedStopID = gradient.stops.first?.id
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(Text(title))
    }

    // --- [CONTROLS]

    private var geometryAndSpaceControls: some View {
        let geometryBinding = Binding<GradientGeometryKind>(
            get: { GradientGeometryKind(from: gradient.geometry) },
            set: { kind in
                gradient.geometry =
                    switch kind {
                        case .linear: .linear(angleDegrees: angleDegrees)
                        case .radial: .radial(center: CGPoint(x: 0.5, y: 0.5), startRadiusRatio: 0, endRadiusRatio: 1)
                        case .angular: .angular(center: CGPoint(x: 0.5, y: 0.5), angleDegrees: angleDegrees)
                    }
            },
        )
        let spaceBinding = Binding<GradientSpaceOption>(
            get: { GradientSpaceOption(from: gradient.interpolation) },
            set: { option in gradient.interpolation = option.space },
        )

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

            Picker(selection: spaceBinding) {
                ForEach(GradientSpaceOption.allCases, id: \.self) { option in
                    Text(verbatim: option.label).tag(option)
                }
            } label: {
                Text("Color Space", bundle: .module)
            }
            .labelsHidden()
            .frame(width: 108)
        }
    }

    private var gradientBarTrack: some View {
        let barShape = theme.radii.concentricShape(tier: .control)
        let linearPreview = ColorGradient(
            stops: gradient.stops,
            geometry: .linear(angleDegrees: 90),
            interpolation: gradient.interpolation,
        )

        return VStack(alignment: .leading, spacing: theme.spacing.xs) {
            ZStack(alignment: .leading) {
                ColorCheckerboard()
                    .overlay(Rectangle().fill(linearPreview.shapeStyle()))
                    .clipShape(barShape)
                    .hairlineBorder(theme.colors.border, in: barShape)
                    .frame(height: 28)
                    .onTapGesture { location in
                        guard isEnabled, trackWidth > 0 else { return }
                        let position = min(max(Double(location.x / trackWidth), 0), 1)
                        insertStop(at: position)
                    }
                    .accessibilityAddTraits(.isButton)
                    .accessibilityLabel(Text("Add Stop", bundle: .module))

                ForEach(gradient.stops) { stop in
                    stopHandle(stop)
                }
            }
            .frame(height: 36)
            .onGeometryChange(for: CGFloat.self) { proxy in
                proxy.size.width
            } action: { width in
                if width > 0 { trackWidth = width }
            }

            switch gradient.geometry {
                case .linear, .angular: angleSlider
                case .radial, .mesh: EmptyView()
            }
        }
    }

    private func stopHandle(_ stop: ColorGradient.Stop) -> some View {
        let isSelected = activeStopID == stop.id
        let xPosition = CGFloat(stop.location) * trackWidth
        let clampedX = min(max(xPosition, 9), max(9, trackWidth - 9))
        let borderColor = isSelected ? theme.colors.accent : theme.colors.canvas
        let borderWidth: CGFloat = isSelected ? 2.5 : 2

        let swatch = Circle()
            .fill(stop.color.swiftUIColor)
            .frame(width: 18, height: 18)
            .overlay {
                Circle()
                    .strokeBorder(borderColor, lineWidth: borderWidth)
            }
            .shadow(radius: 2)
            .position(x: clampedX, y: 18)

        let percentText = Text(stop.location, format: FloatingPointFormatStyle<Double>.Percent().precision(.fractionLength(0)))
        let draggable =
            swatch
            .pointerDrag(
                Drag.Configuration(minimumDistance: 0, axisLock: .horizontal, cancelsOnEscape: true),
                isEnabled: isEnabled,
            ) { transition in
                handleStopDrag(stop: stop, transition: transition)
            }

        return
            draggable
            .cursorStyle(.grabIdle)
            .accessibilityLabel(Text("Gradient stop", bundle: .module))
            .accessibilityValue(percentText)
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
        return HStack(spacing: theme.spacing.xs) {
            Text("Angle", bundle: .module)
                .font(theme.typography.caption)
                .foregroundStyle(theme.colors.secondary)
                .frame(width: 44, alignment: .leading)
            Slider(value: angleBinding, in: 0...360)
            Text(verbatim: "\(angleDegrees.formatted(.number.precision(.fractionLength(0))))°")
                .font(theme.typography.caption)
                .monospacedDigit()
                .foregroundStyle(theme.colors.secondary)
                .frame(width: 36, alignment: .trailing)
        }
    }

    private func selectedStopControls(stopID: ColorGradient.Stop.ID, stop: ColorGradient.Stop) -> some View {
        let stopColorBinding = Binding<PerceptualColor>(
            get: { gradient[id: stopID]?.color ?? stop.color },
            set: { updated in
                guard var current = gradient[id: stopID] else { return }
                current.color = updated
                gradient[id: stopID] = current
            },
        )
        let stopLocationBinding = Binding<Double>(
            get: { (gradient[id: stopID]?.location ?? stop.location) * 100 },
            set: { percent in
                guard var current = gradient[id: stopID] else { return }
                current.location = percent / 100
                gradient[id: stopID] = current
            },
        )

        return VStack(alignment: .leading, spacing: theme.spacing.xs) {
            HStack(spacing: theme.spacing.xs) {
                Text("Stop Position", bundle: .module)
                    .font(theme.typography.caption)
                    .foregroundStyle(theme.colors.secondary)
                Slider(value: stopLocationBinding, in: 0...100)
                Text(stop.location, format: FloatingPointFormatStyle<Double>.Percent().precision(.fractionLength(0)))
                    .font(theme.typography.caption)
                    .monospacedDigit()
                    .foregroundStyle(theme.colors.secondary)
                    .frame(width: 36, alignment: .trailing)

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
                LocalizedStringResource("Stop Color", bundle: #bundle),
                color: stopColorBinding,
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

    private func handleStopDrag(stop: ColorGradient.Stop, transition: Drag.Transition) {
        switch (transition.phase, transition.sample) {
            case (.active, let sample?):
                selectedStopID = stop.id
                let origin =
                    dragStartLocations[stop.id]
                    ?? {
                        dragStartLocations[stop.id] = stop.location
                        return stop.location
                    }()
                guard trackWidth > 0 else { return }
                let updatedLocation = min(max(origin + Double(sample.translation.width / trackWidth), 0), 1)
                var updated = stop
                updated.location = updatedLocation
                gradient[id: stop.id] = updated
            case (.ended, _):
                dragStartLocations.removeValue(forKey: stop.id)
            case (.cancelled, _):
                if let origin = dragStartLocations.removeValue(forKey: stop.id) {
                    var reverted = stop
                    reverted.location = origin
                    gradient[id: stop.id] = reverted
                }
            case (.idle, _), (.pending, _), (.active, nil):
                break
        }
    }
}
