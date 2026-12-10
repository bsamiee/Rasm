internal import AppKit
public import Appearance
public import Foundation
internal import Pointer
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

public enum ColorEditorGamut: String, CaseIterable, Hashable, Sendable {
    case displayP3
    case sRGB

    private var traits: (gamut: ColorGamut, label: String, maxChroma: Double) {
        switch self {
            case .displayP3: (.displayP3, "Display P3", 0.40)
            case .sRGB: (.sRGB, "sRGB", 0.33)
        }
    }

    public var gamut: ColorGamut { traits.gamut }
    public var label: String { traits.label }
    var maxChroma: Double { traits.maxChroma }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

public struct ColorEditor: View {
    // --- [STATE]

    private let title: LocalizedStringResource
    @Binding private var color: PerceptualColor
    private let supportsOpacity: Bool
    private let swatches: [PerceptualColor]
    private let contrastBackdrop: PerceptualColor?

    @Environment(\.theme) private var theme
    @Environment(\.isEnabled) private var isEnabled
    @State private var selectedGamut: ColorEditorGamut = .displayP3
    @State private var retainedHue: Double = 240.0
    @State private var hexDraft = ""
    @State private var hexValidation: FieldValidation = .valid
    @State private var isSampling = false
    @State private var planeSize = CGSize(width: 200, height: 140)

    public init(
        _ title: LocalizedStringResource,
        color: Binding<PerceptualColor>,
        supportsOpacity: Bool = true,
        swatches: [PerceptualColor] = [],
        contrastBackdrop: PerceptualColor? = nil,
    ) {
        self.title = title
        _color = color
        self.supportsOpacity = supportsOpacity
        self.swatches = swatches
        self.contrastBackdrop = contrastBackdrop
    }

    public init(
        _ title: LocalizedStringResource,
        selection: Binding<Color>,
        supportsOpacity: Bool = true,
        swatches: [PerceptualColor] = [],
        contrastBackdrop: PerceptualColor? = nil,
    ) {
        let bridged = Binding<PerceptualColor>(
            get: {
                let nsColor = NSColor(selection.wrappedValue)
                return PerceptualColor(cgColor: nsColor.cgColor) ?? .black
            },
            set: { updated in
                selection.wrappedValue = updated.swiftUIColor
            },
        )
        self.init(title, color: bridged, supportsOpacity: supportsOpacity, swatches: swatches, contrastBackdrop: contrastBackdrop)
    }

    private var oklch: OKLCHColor { color.oklch }

    private var effectiveHue: Double {
        oklch.hue ?? retainedHue
    }

    private var maxChroma: Double {
        selectedGamut.maxChroma
    }

    // --- [BODY]

    public var body: some View {
        let shape = theme.radii.concentricShape(tier: .card)
        VStack(alignment: .leading, spacing: theme.spacing.sm) {
            headerRow
            lightnessChromaPlane
            hueSlider
            if supportsOpacity {
                opacitySlider
            }
            hexAndGamutRow
            if !swatches.isEmpty {
                swatchStrip
            }
        }
        .padding(theme.spacing.sm)
        .surface(.panel, in: shape)
        .onAppear {
            if let hue = oklch.hue { retainedHue = hue }
            hexDraft = color.hexString
        }
        .onChange(of: color) { _, updated in
            if let hue = updated.oklch.hue { retainedHue = hue }
            hexDraft = updated.hexString
            hexValidation = .valid
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(Text(title))
    }

    // --- [HEADER]

    private var headerRow: some View {
        HStack(spacing: theme.spacing.xs) {
            swatchPreview(color: color)
                .frame(width: 28, height: 28)

            VStack(alignment: .leading, spacing: 1) {
                Text(title)
                    .font(theme.typography.headline)
                    .foregroundStyle(theme.colors.primary)
                Text(verbatim: formattedOKLCH)
                    .font(theme.typography.caption2)
                    .monospacedDigit()
                    .foregroundStyle(theme.colors.secondary)
            }

            Spacer(minLength: 0)

            if let contrastBackdrop {
                let ratio = color.contrast(against: contrastBackdrop, algorithm: .wcag21)
                Text(verbatim: "\(ratio.formatted(.number.precision(.fractionLength(2))))×")
                    .font(theme.typography.caption)
                    .monospacedDigit()
                    .foregroundStyle(ratio >= 4.5 ? theme.colors.success : theme.colors.warning)
                    .padding(.horizontal, theme.spacing.xs)
                    .padding(.vertical, 2)
                    .surface(.selection(strength: .hover), in: theme.radii.concentricShape(tier: .pill))
            }

            Button {
                sampleScreenColor()
            } label: {
                Image(systemName: "eyedropper")
                    .font(theme.typography.callout)
                    .frame(width: 26, height: 26)
            }
            .buttonStyle(.plain)
            .surface(.control(), in: theme.radii.concentricShape(tier: .control))
            .disabled(!isEnabled || isSampling)
            .accessibilityLabel(Text("Sample Screen Color", bundle: .module))
        }
    }

    private var formattedOKLCH: String {
        let l = (oklch.lightness * 100).formatted(.number.precision(.fractionLength(0)))
        let c = oklch.chroma.formatted(.number.precision(.fractionLength(3)))
        let h = effectiveHue.formatted(.number.precision(.fractionLength(0)))
        return "L \(l)%  C \(c)  H \(h)°"
    }

    // --- [PLANE_AND_SLIDERS]

    private var lightnessChromaPlane: some View {
        let planeShape = theme.radii.concentricShape(tier: .control)
        let hue = effectiveHue
        let gamut = selectedGamut.gamut
        let normalizedX = min(max(oklch.chroma / maxChroma, 0), 1)
        let normalizedY = min(max(1 - oklch.lightness, 0), 1)

        return ZStack(alignment: .topLeading) {
            Canvas { context, size in
                let cols = 28
                let rows = 20
                let cellWidth = size.width / CGFloat(cols)
                let cellHeight = size.height / CGFloat(rows)
                for row in 0..<rows {
                    let lightness = 1.0 - (Double(row) + 0.5) / Double(rows)
                    for col in 0..<cols {
                        let chroma = ((Double(col) + 0.5) / Double(cols)) * maxChroma
                        let sample = PerceptualColor(oklchLightness: lightness, chroma: chroma, hue: hue).gamutMapped(to: gamut)
                        let rect = CGRect(
                            x: CGFloat(col) * cellWidth,
                            y: CGFloat(row) * cellHeight,
                            width: cellWidth + 0.5,
                            height: cellHeight + 0.5,
                        )
                        context.fill(Path(rect), with: .color(sample.swiftUIColor))
                    }
                }
            }
            .clipShape(planeShape)
            .hairlineBorder(theme.colors.border, in: planeShape)

            Circle()
                .fill(color.withAlpha(1).swiftUIColor)
                .frame(width: 14, height: 14)
                .overlay {
                    Circle().strokeBorder(Color.white, lineWidth: 2)
                }
                .shadow(radius: 2)
                .position(x: CGFloat(normalizedX) * planeSize.width, y: CGFloat(normalizedY) * planeSize.height)
                .allowsHitTesting(false)
        }
        .frame(height: 136)
        .onGeometryChange(for: CGSize.self) { proxy in
            proxy.size
        } action: { size in
            if size.width > 0, size.height > 0 {
                planeSize = size
            }
        }
        .pointerDrag(
            Drag.Configuration(minimumDistance: 0, axisLock: .free, cancelsOnEscape: true),
            isEnabled: isEnabled,
        ) { transition in
            guard case .active = transition.phase, let sample = transition.sample else { return }
            updateLightnessChroma(at: sample.location)
        }
        .cursorStyle(.rectSelection)
    }

    private var hueSlider: some View {
        let hueBinding = Binding<Double>(
            get: { effectiveHue },
            set: { updated in
                retainedHue = updated
                color = PerceptualColor(
                    oklchLightness: oklch.lightness,
                    chroma: max(oklch.chroma, 0.04),
                    hue: updated,
                    alpha: color.alpha,
                ).gamutMapped(to: selectedGamut.gamut)
            },
        )
        let hueStops = (0...12).map { step -> SwiftUI.Gradient.Stop in
            let angle = Double(step) * 30.0
            let sample = PerceptualColor(oklchLightness: 0.72, chroma: 0.22, hue: angle).gamutMapped(to: selectedGamut.gamut)
            return SwiftUI.Gradient.Stop(color: sample.swiftUIColor, location: CGFloat(step) / 12.0)
        }

        return HStack(spacing: theme.spacing.xs) {
            Text("Hue", bundle: .module)
                .font(theme.typography.caption)
                .foregroundStyle(theme.colors.secondary)
                .frame(width: 52, alignment: .leading)

            Slider(value: hueBinding, in: 0...360)
                .background {
                    Capsule()
                        .fill(LinearGradient(stops: hueStops, startPoint: .leading, endPoint: .trailing))
                        .frame(height: 6)
                }
                .accessibilityLabel(Text("Hue", bundle: .module))
        }
    }

    private var opacitySlider: some View {
        let opacityBinding = Binding<Double>(
            get: { color.alpha },
            set: { updated in color = color.withAlpha(updated) },
        )
        return HStack(spacing: theme.spacing.xs) {
            Text("Opacity", bundle: .module)
                .font(theme.typography.caption)
                .foregroundStyle(theme.colors.secondary)
                .frame(width: 52, alignment: .leading)

            Slider(value: opacityBinding, in: 0...1)
                .background {
                    ColorCheckerboard()
                        .overlay {
                            LinearGradient(
                                colors: [color.withAlpha(0).swiftUIColor, color.withAlpha(1).swiftUIColor],
                                startPoint: .leading,
                                endPoint: .trailing,
                            )
                        }
                        .clipShape(Capsule())
                        .frame(height: 6)
                }
                .accessibilityLabel(Text("Opacity", bundle: .module))
        }
    }

    private var hexAndGamutRow: some View {
        HStack(spacing: theme.spacing.xs) {
            FieldControl(
                LocalizedStringResource("Hex Color", bundle: #bundle),
                text: $hexDraft,
                mode: .plain(prompt: Text(verbatim: "#RRGGBB")),
                validation: hexValidation,
                chrome: .inset,
            )
            .onSubmit(commitHexDraft)

            Picker(selection: $selectedGamut) {
                ForEach(ColorEditorGamut.allCases, id: \.self) { gamut in
                    Text(verbatim: gamut.label).tag(gamut)
                }
            } label: {
                Text("Gamut", bundle: .module)
            }
            .labelsHidden()
            .frame(width: 96)
        }
    }

    private var swatchStrip: some View {
        HStack(spacing: theme.spacing.xs) {
            ForEach(Array(swatches.enumerated()), id: \.offset) { _, swatch in
                let isCurrent = color == swatch
                Button {
                    color = supportsOpacity ? swatch : swatch.withAlpha(1)
                } label: {
                    swatchPreview(color: swatch)
                        .frame(width: 20, height: 20)
                        .hairlineBorder(
                            isCurrent ? theme.colors.accent : theme.colors.border,
                            in: theme.radii.concentricShape(tier: .control),
                            widthMultiplier: isCurrent ? 2 : 1,
                        )
                }
                .buttonStyle(.plain)
                .accessibilityLabel(Text(verbatim: swatch.hexString))
                .accessibilityAddTraits(isCurrent ? .isSelected : [])
            }
        }
    }

    private func swatchPreview(color: PerceptualColor) -> some View {
        let swatchShape = theme.radii.concentricShape(tier: .control)
        return ColorCheckerboard()
            .overlay(color.swiftUIColor)
            .clipShape(swatchShape)
            .hairlineBorder(theme.colors.border, in: swatchShape)
    }

    // --- [ACTIONS]

    private func updateLightnessChroma(at location: CGPoint) {
        guard planeSize.width > 0, planeSize.height > 0 else { return }
        let normalizedX = min(max(Double(location.x / planeSize.width), 0), 1)
        let normalizedY = min(max(Double(location.y / planeSize.height), 0), 1)
        let lightness = 1.0 - normalizedY
        let chroma = normalizedX * maxChroma
        color = PerceptualColor(
            oklchLightness: lightness,
            chroma: chroma,
            hue: effectiveHue,
            alpha: supportsOpacity ? color.alpha : 1,
        ).gamutMapped(to: selectedGamut.gamut)
    }

    private func commitHexDraft() {
        guard let parsed = PerceptualColor(hex: hexDraft) else {
            hexValidation = .invalid(
                supportsOpacity
                    ? Text("Enter six or eight hexadecimal digits.", bundle: .module)
                    : Text("Enter six hexadecimal digits.", bundle: .module)
            )
            return
        }
        hexValidation = .valid
        color = supportsOpacity ? parsed : parsed.withAlpha(1)
    }

    private func sampleScreenColor() {
        guard !isSampling else { return }
        isSampling = true
        Task { @MainActor in
            defer { isSampling = false }
            let sampler = NSColorSampler()
            guard let sampled = await sampler.sample(),
                let perceptual = PerceptualColor(cgColor: sampled.cgColor)
            else { return }
            color = supportsOpacity ? perceptual : perceptual.withAlpha(1)
        }
    }
}

public struct ColorCheckerboard: View {
    public let tileSize: CGFloat

    public init(tileSize: CGFloat = 5) {
        self.tileSize = max(2, tileSize)
    }

    public var body: some View {
        Canvas { context, size in
            let cols = Int(ceil(size.width / tileSize))
            let rows = Int(ceil(size.height / tileSize))
            let light = Color(white: 0.88)
            let dark = Color(white: 0.68)
            for row in 0..<rows {
                for col in 0..<cols {
                    let rect = CGRect(
                        x: CGFloat(col) * tileSize,
                        y: CGFloat(row) * tileSize,
                        width: tileSize,
                        height: tileSize,
                    )
                    context.fill(Path(rect), with: .color((row + col).isMultiple(of: 2) ? light : dark))
                }
            }
        }
        .accessibilityHidden(true)
    }
}
