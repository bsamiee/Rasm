internal import Algorithms
internal import AppKit
public import Appearance
public import Color
public import CoreGraphics
public import Foundation
internal import Interaction
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

public enum ColorEditorGamut: String, CaseIterable, Hashable, Sendable {
    case displayP3
    case sRGB

    private var traits: (gamut: ColorGamut, label: String) {
        switch self {
            case .displayP3: (.displayP3, "Display P3")
            case .sRGB: (.sRGB, "sRGB")
        }
    }

    public var gamut: ColorGamut { traits.gamut }
    public var label: String { traits.label }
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
    @State private var planeOrigin: PerceptualColor?
    @State private var hueSession: (color: PerceptualColor, hue: Double)?
    @State private var readoutSession: (color: PerceptualColor, point: ScrubSession<SIMD2<Double>>)?
    @FocusState private var planeFocused: Bool
    @FocusState private var readoutFocused: Bool
    @Environment(\.layoutDirection) private var layoutDirection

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
        selection: Binding<SwiftUI.Color>,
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
        .task(id: isSampling) {
            guard isSampling else { return }
            let sampler = NSColorSampler()
            let sampled = await sampler.sample()
            guard !Task.isCancelled else { return }
            isSampling = false
            if let sampled, let perceptual = PerceptualColor(cgColor: sampled.cgColor) {
                color = supportsOpacity ? perceptual : perceptual.withAlpha(1)
            }
        }
        .onChange(of: isEnabled) { _, enabled in
            if !enabled { isSampling = false }
        }
        .onDisappear { isSampling = false }
        .trackFocusModality()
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
                    .planarValueScrubbing(x: planeBinding(\.x), y: planeBinding(\.y), xScale: chromaScale, yScale: Self.unitScale) { editing in
                        readoutSession = editing ? (color, ScrubSession(origin: SIMD2(chromaScale.clamp(oklch.chroma), oklch.lightness))) : nil
                    }
                    .focusVisibleRing(isFocused: readoutFocused)
                    .focusable(isEnabled)
                    .focused($readoutFocused)
                    .focusEffectDisabled()
            }

            Spacer(minLength: 0)

            if let contrastBackdrop {
                let ratio = color.contrast(against: contrastBackdrop, algorithm: .wcag21)
                Text("\(ratio, format: .number.precision(.fractionLength(2))):1", bundle: .module)
                    .font(theme.typography.caption)
                    .monospacedDigit()
                    .foregroundStyle(ContrastRequirement.text.wcag21.map { ratio >= $0 } == true ? theme.colors.success : theme.colors.warning)
                    .padding(.horizontal, theme.spacing.xs)
                    .padding(.vertical, 2)
                    .surface(.selection(strength: .hover), in: theme.radii.concentricShape(tier: .pill))
            }

            Button {
                isSampling = true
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

    private var chromaScale: NumericScale {
        guard let scale = NumericScale(in: 0...selectedGamut.gamut.oogChroma, snaps: false) else { preconditionFailure("Invalid gamut chroma domain") }
        return scale
    }

    private static let unitScale: NumericScale = {
        guard let scale = NumericScale(in: 0...1, snaps: false) else { preconditionFailure("Invalid unit domain") }
        return scale
    }()

    private static let hueScale: NumericScale = {
        guard let scale = NumericScale(in: 0...360, snaps: false) else { preconditionFailure("Invalid hue domain") }
        return scale
    }()

    private var readoutPoint: SIMD2<Double> {
        readoutSession?.point.current ?? SIMD2(oklch.chroma, oklch.lightness)
    }

    private func planeBinding(_ channel: WritableKeyPath<SIMD2<Double>, Double>) -> Binding<Double> {
        Binding(
            get: { readoutPoint[keyPath: channel] },
            set: { updated in
                var point = readoutPoint
                point[keyPath: channel] = updated
                readoutSession?.point.update(point)
                if let session = readoutSession, point == session.point.origin {
                    color = session.color
                } else {
                    updatePlane(lightness: point.y, chroma: point.x)
                }
            },
        )
    }

    private var lightnessChromaPlane: some View {
        let shape = theme.radii.concentricShape(tier: .control)
        let hue = effectiveHue
        let gamut = selectedGamut.gamut
        let columns = 28
        let rows = 20
        let points = product(0..<rows, 0..<columns).map { row, column in
            SIMD2(Float(column) / Float(columns - 1), Float(row) / Float(rows - 1))
        }
        let colors = points.map { point in
            let fraction = layoutDirection == .rightToLeft ? Double(1 - point.x) : Double(point.x)
            return PerceptualColor(oklchLightness: Double(1 - point.y), chroma: fraction * gamut.oogChroma, hue: hue).gamutMapped(to: gamut).swiftUIColor
        }

        return GeometryReader { proxy in
            let size = proxy.size
            let geometry = SliderTrackGeometry(width: size.width, thumbDiameter: 0, layoutDirection: layoutDirection)
            ZStack {
                shape.fill(MeshGradient(width: columns, height: rows, points: points, colors: colors))
                    .hairlineBorder(theme.colors.border, in: shape)

                Circle()
                    .fill(color.withAlpha(1).swiftUIColor)
                    .frame(width: 14, height: 14)
                    .hairlineBorder(theme.colors.foreground(theme.colors.primary, on: AdaptiveColor(uniform: color.withAlpha(1))), in: Circle(), widthMultiplier: 2)
                    .shadow(radius: 2)
                    .position(x: geometry.position(at: chromaScale.fraction(oklch.chroma) ?? 0), y: CGFloat(1 - oklch.lightness) * size.height)
                    .allowsHitTesting(false)
            }
            .contentShape(.rect)
            .pointerDrag(Drag.Configuration(minimumDistance: 0, axisLock: .free, cancelsOnEscape: true), isEnabled: isEnabled) { transition in
                switch (transition.phase, transition.sample) {
                    case (.active, let sample?), (.ended, let sample?):
                        guard size.width > 0, size.height > 0 else { return }
                        if planeOrigin == nil {
                            planeOrigin = color
                            planeFocused = true
                        }
                        updatePlane(
                            lightness: Self.unitScale.clamp(1 - Double(sample.location.y / size.height)),
                            chroma: geometry.fraction(at: sample.location.x) * gamut.oogChroma,
                        )
                        if transition.phase == .ended { planeOrigin = nil }
                    case (.cancelled, _):
                        if let origin = planeOrigin.take() { color = origin }
                    case (.ended, nil): planeOrigin = nil
                    case (.idle, _), (.pending, _), (.active, nil): break
                }
            }
            .cursorStyle(.rectSelection)
            .focusVisibleRing(isFocused: planeFocused)
            .focusable(isEnabled)
            .focused($planeFocused)
            .focusEffectDisabled()
            .onKeyPress(keys: [.leftArrow, .rightArrow, .upArrow, .downArrow], phases: [.down, .repeat]) { press in
                guard isEnabled, let delta = ValueScrubbingMath.keyboardDelta(key: press.key, modifiers: press.modifiers, axes: [.horizontal, .vertical], layoutDirection: layoutDirection) else {
                    return .ignored
                }
                updatePlane(lightness: Self.unitScale.advance(oklch.lightness, steps: delta.y), chroma: chromaScale.advance(oklch.chroma, steps: delta.x))
                return .handled
            }
            .accessibilityLabel(Text("Lightness and chroma", bundle: .module))
            .accessibilityValue(Text(verbatim: formattedOKLCH))
            .accessibilityAdjustableAction { direction in
                guard isEnabled else { return }
                switch direction {
                    case .increment: updatePlane(lightness: Self.unitScale.advance(oklch.lightness, steps: 1), chroma: oklch.chroma)
                    case .decrement: updatePlane(lightness: Self.unitScale.advance(oklch.lightness, steps: -1), chroma: oklch.chroma)
                    @unknown default: break
                }
            }
            .environment(\.layoutDirection, .leftToRight)
        }
        .frame(height: 136)
    }

    private var hueSlider: some View {
        let hueBinding = Binding<Double>(
            get: { effectiveHue },
            set: { updated in
                retainedHue = updated
                if let session = hueSession, session.hue == updated {
                    color = session.color
                } else {
                    let origin = hueSession?.color.oklch ?? oklch
                    color = PerceptualColor(oklchLightness: origin.lightness, chroma: max(origin.chroma, 0.04), hue: updated, alpha: supportsOpacity ? color.alpha : 1).gamutMapped(
                        to: selectedGamut.gamut
                    )
                }
            },
        )
        let hueStops = (0...12).map { step -> SwiftUI.Gradient.Stop in
            let sample = PerceptualColor(oklchLightness: 0.72, chroma: 0.22, hue: Double(step) * 30).gamutMapped(to: selectedGamut.gamut)
            return SwiftUI.Gradient.Stop(color: sample.swiftUIColor, location: CGFloat(step) / 12)
        }
        return channelSlider(
            Text("Hue", bundle: .module),
            value: hueBinding,
            scale: Self.hueScale,
            onEditingChanged: { editing in
                hueSession = editing ? (color, effectiveHue) : nil
            },
        ) {
            Capsule().fill(LinearGradient(stops: hueStops, startPoint: layoutDirection == .rightToLeft ? .trailing : .leading, endPoint: layoutDirection == .rightToLeft ? .leading : .trailing))
        }
    }

    private var opacitySlider: some View {
        channelSlider(Text("Opacity", bundle: .module), value: Binding(get: { color.alpha }, set: { color = color.withAlpha($0) }), scale: Self.unitScale) {
            ColorCheckerboard()
                .overlay(
                    LinearGradient(
                        colors: [color.withAlpha(0).swiftUIColor, color.withAlpha(1).swiftUIColor],
                        startPoint: layoutDirection == .rightToLeft ? .trailing : .leading,
                        endPoint: layoutDirection == .rightToLeft ? .leading : .trailing,
                    )
                )
                .clipShape(Capsule())
        }
    }

    private func channelSlider<Track: View>(
        _ label: Text,
        value: Binding<Double>,
        scale: NumericScale,
        onEditingChanged: (@MainActor (Bool) -> Void)? = nil,
        @ContentBuilder track: () -> Track,
    ) -> some View {
        HStack(spacing: theme.spacing.xs) {
            label
                .font(theme.typography.caption)
                .foregroundStyle(theme.colors.secondary)
                .frame(width: 52, alignment: .leading)
            TrackSlider(mode: .single(value), scale: scale, track: track(), title: label, onEditingChanged: onEditingChanged)
        }
    }

    private var hexAndGamutRow: some View {
        HStack(spacing: theme.spacing.xs) {
            FieldControl(
                LocalizedStringResource("Hex Color", bundle: .module),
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
        ColorSwatchStrip(swatches: swatches.map { swatch in .init(color: supportsOpacity ? swatch : swatch.withAlpha(1)) }, selected: .init(color: color), swatchSize: 20) { swatch in
            color = supportsOpacity ? swatch.color : swatch.color.withAlpha(1)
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

    private func updatePlane(lightness: Double, chroma: Double) {
        color = PerceptualColor(oklchLightness: lightness, chroma: chroma, hue: effectiveHue, alpha: supportsOpacity ? color.alpha : 1)
            .gamutMapped(to: selectedGamut.gamut)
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
}

public struct ColorCheckerboard: View {
    public let tileSize: CGFloat
    @Environment(\.theme) private var theme
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var contrast

    public init(tileSize: CGFloat = 5) {
        self.tileSize = max(2, tileSize)
    }

    public var body: some View {
        Canvas { context, size in
            let cols = Int(ceil(size.width / tileSize))
            let rows = Int(ceil(size.height / tileSize))
            let palette = theme.colors.resolved(for: colorScheme, contrast: contrast)
            let light = palette[.canvas].swiftUIColor
            let dark = palette[.border].swiftUIColor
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

public struct ColorSwatchStrip: View {
    public struct Swatch: Hashable, Sendable {
        public let color: PerceptualColor
        public let weight: Double?

        public init(color: PerceptualColor, weight: Double? = nil) {
            self.color = color
            self.weight = weight
        }
    }

    private let swatches: [Swatch]
    private let selected: Swatch?
    private let swatchSize: CGFloat
    private let showsWeights: Bool
    private let onSelect: (@MainActor (Swatch) -> Void)?

    @Environment(\.theme) private var theme
    @FocusState private var focusedSwatch: Int?

    public init(swatches: [Swatch], selected: Swatch? = nil, swatchSize: CGFloat = 24, showsWeights: Bool = false, onSelect: (@MainActor (Swatch) -> Void)? = nil) {
        self.swatches = swatches
        self.selected = selected
        self.swatchSize = swatchSize.isFinite ? max(12, swatchSize) : 24
        self.showsWeights = showsWeights
        self.onSelect = onSelect
    }

    public var body: some View {
        HStack(spacing: theme.spacing.xs) {
            ForEach(swatches.enumerated(), id: \.offset) { index, swatch in
                if let onSelect {
                    Button {
                        onSelect(swatch)
                    } label: {
                        tile(swatch)
                            .focusVisibleRing(isFocused: focusedSwatch == index)
                    }
                    .buttonStyle(.plain)
                    .focused($focusedSwatch, equals: index)
                    .focusEffectDisabled()
                } else {
                    tile(swatch)
                }
            }
        }
        .trackFocusModality()
    }

    private func tile(_ swatch: Swatch) -> some View {
        let isSelected = selected == swatch
        let shape = theme.radii.concentricShape(tier: .control)
        let format = FloatingPointFormatStyle<Double>.Percent().precision(.fractionLength(0))
        return VStack(spacing: theme.spacing.xs) {
            ColorCheckerboard()
                .overlay(swatch.color.swiftUIColor)
                .overlay {
                    if isSelected {
                        Image(systemName: "checkmark")
                            .font(theme.typography.caption2.weight(.bold))
                            .foregroundStyle(theme.colors.foreground(theme.colors.primary, on: AdaptiveColor(uniform: swatch.color)))
                            .accessibilityHidden(true)
                    }
                }
                .frame(width: swatchSize, height: swatchSize)
                .clipShape(shape)
                .hairlineBorder(isSelected ? theme.colors.accent : theme.colors.border, in: shape, widthMultiplier: isSelected ? 2 : 1)
            if showsWeights, let weight = swatch.weight {
                Text(weight, format: format)
                    .font(theme.typography.caption2.monospacedDigit())
                    .foregroundStyle(theme.colors.secondary)
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(verbatim: swatch.color.hexString))
        .accessibilityValue(swatch.weight.map { Text($0, format: format) } ?? Text(verbatim: ""))
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}

public struct ColorSwatch: Equatable, Hashable, Sendable {
    public let color: PerceptualColor
    public let weight: Double?
    public let label: String?

    public init(color: PerceptualColor, weight: Double? = nil, label: String? = nil) {
        self.color = color
        self.weight = weight.flatMap { value in value.isFinite ? min(max(value, 0), 1) : nil }
        self.label = label
    }

    public var encodedSRGBBytes: (red: Int, green: Int, blue: Int) {
        let encoded = ColorGamut.sRGB.encodeTransfer(color.linear(.sRGB))
        let red = Self.quantizedByte(encoded.x)
        let green = Self.quantizedByte(encoded.y)
        let blue = Self.quantizedByte(encoded.z)
        return (red: red, green: green, blue: blue)
    }

    public var prefersLightForeground: Bool {
        PerceptualColor.prefersLightForeground(linearSRGB: color.linear(.sRGB))
    }

    private static func quantizedByte(_ channel: Double) -> Int {
        let clamped = min(max(channel, 0), 1)
        return Int((clamped * 255).rounded())
    }
}

public struct ColorSwatchBar: View {
    private static let weightFormat: FloatingPointFormatStyle<Double>.Percent = .percent.precision(.fractionLength(0))

    private let swatches: [ColorSwatch]
    private let selectedSwatch: ColorSwatch?
    private let swatchSize: CGFloat
    private let showsWeights: Bool
    private let onSelect: (@MainActor @Sendable (ColorSwatch) -> Void)?

    @Environment(\.theme) private var theme

    public init(
        swatches: [ColorSwatch],
        selectedSwatch: ColorSwatch? = nil,
        swatchSize: CGFloat = 24,
        showsWeights: Bool = false,
        onSelect: (@MainActor @Sendable (ColorSwatch) -> Void)? = nil,
    ) {
        self.swatches = swatches
        self.selectedSwatch = selectedSwatch
        self.swatchSize = max(12, swatchSize.isFinite ? swatchSize : 24)
        self.showsWeights = showsWeights
        self.onSelect = onSelect
    }

    public init(
        colors: [PerceptualColor],
        selectedColor: PerceptualColor? = nil,
        swatchSize: CGFloat = 24,
        onSelect: (@MainActor @Sendable (PerceptualColor) -> Void)? = nil,
    ) {
        self.init(
            swatches: colors.map { color in ColorSwatch(color: color) },
            selectedSwatch: selectedColor.map { color in ColorSwatch(color: color) },
            swatchSize: swatchSize,
            showsWeights: false,
            onSelect: onSelect.map { select in { @MainActor swatch in select(swatch.color) } },
        )
    }

    public var body: some View {
        HStack(spacing: theme.spacing.xs) {
            ForEach(swatches.enumerated(), id: \.offset) { _, swatch in
                swatchTile(swatch)
            }
        }
    }

    private func swatchTile(_ swatch: ColorSwatch) -> some View {
        let isSelected = selectedSwatch == swatch
        let shape = RoundedRectangle(cornerRadius: theme.radii.control, style: .continuous)
        let fillColor = swatch.color.swiftUIColor
        let glyphColor = swatch.prefersLightForeground ? PerceptualColor.white.swiftUIColor : PerceptualColor.black.swiftUIColor

        let tile = VStack(spacing: theme.spacing.xs) {
            ZStack {
                shape.fill(fillColor)
                    .frame(width: swatchSize, height: swatchSize)
                    .hairlineBorder(
                        isSelected ? theme.colors.accent : theme.colors.borderSubtle,
                        in: shape,
                        widthMultiplier: isSelected ? 2 : 1,
                    )
                if isSelected {
                    Image(systemName: "checkmark")
                        .font(.caption2.weight(.bold))
                        .foregroundStyle(glyphColor)
                        .accessibilityHidden(true)
                }
            }
            if showsWeights, let weight = swatch.weight {
                Text(weight, format: Self.weightFormat)
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(theme.colors.secondary)
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(swatchLabel(swatch))
        .accessibilityAddTraits(isSelected ? .isSelected : [])

        return Group {
            if let onSelect {
                Button {
                    onSelect(swatch)
                } label: {
                    tile
                }
                .buttonStyle(.plain)
            } else {
                tile
            }
        }
    }

    private func swatchLabel(_ swatch: ColorSwatch) -> Text {
        let base: Text =
            if let label = swatch.label {
                Text(verbatim: label)
            } else {
                {
                    let bytes = swatch.encodedSRGBBytes
                    return Text("RGB(\(bytes.red), \(bytes.green), \(bytes.blue))", bundle: .module)
                }()
            }
        guard let weight = swatch.weight else { return base }
        return Text("\(base) \(weight, format: Self.weightFormat)", bundle: .module)
    }
}
