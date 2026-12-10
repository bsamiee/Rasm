internal import Appearance
public import CoreGraphics
public import Imaging
public import SwiftUI

// --- [COMPOSITION] ---------------------------------------------------------------------

public struct ColorSwatchBar: View {
    private static let weightFormat: FloatingPointFormatStyle<Double>.Percent = .percent.precision(.fractionLength(0))

    private let swatches: [ImagePalette.Swatch]
    private let selectedSwatch: ImagePalette.Swatch?
    private let swatchSize: CGFloat
    private let showsWeights: Bool
    private let onSelect: (@MainActor (ImagePalette.Swatch) -> Void)?

    @Environment(\.theme) private var theme

    public init(
        palette: ImagePalette,
        selectedSwatch: ImagePalette.Swatch? = nil,
        swatchSize: CGFloat = 24,
        showsWeights: Bool = false,
        onSelect: (@MainActor (ImagePalette.Swatch) -> Void)? = nil,
    ) {
        self.swatches = palette.swatches
        self.selectedSwatch = selectedSwatch
        self.swatchSize = max(12, swatchSize.isFinite ? swatchSize : 24)
        self.showsWeights = showsWeights
        self.onSelect = onSelect
    }

    public init(
        swatches: [ImagePalette.Swatch],
        selectedSwatch: ImagePalette.Swatch? = nil,
        swatchSize: CGFloat = 24,
        showsWeights: Bool = false,
        onSelect: (@MainActor (ImagePalette.Swatch) -> Void)? = nil,
    ) {
        self.swatches = swatches
        self.selectedSwatch = selectedSwatch
        self.swatchSize = max(12, swatchSize.isFinite ? swatchSize : 24)
        self.showsWeights = showsWeights
        self.onSelect = onSelect
    }

    public var body: some View {
        HStack(spacing: theme.spacing.xs) {
            ForEach(swatches.enumerated(), id: \.offset) { _, swatch in
                swatchTile(swatch)
            }
        }
    }

    @ViewBuilder
    private func swatchTile(_ swatch: ImagePalette.Swatch) -> some View {
        let isSelected = selectedSwatch == swatch
        let shape = RoundedRectangle(cornerRadius: theme.radii.control, style: .continuous)
        let fillColor = swatchColor(swatch)
        let glyphColor: Color = swatch.prefersLightForeground ? .white : .black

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
            if showsWeights {
                Text(Double(swatch.weight), format: Self.weightFormat)
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(theme.colors.secondary)
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(swatchLabel(swatch))
        .accessibilityAddTraits(isSelected ? .isSelected : [])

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

    private func swatchColor(_ swatch: ImagePalette.Swatch) -> Color {
        swatch.cgColor.map(Color.init(cgColor:))
            ?? Color(.sRGBLinear, red: Double(swatch.linearRGB.x), green: Double(swatch.linearRGB.y), blue: Double(swatch.linearRGB.z))
    }

    private func swatchLabel(_ swatch: ImagePalette.Swatch) -> Text {
        let percent = Double(swatch.weight).formatted(Self.weightFormat)
        let rgb = "RGB(\(Int((swatch.linearRGB.x * 255).rounded())), \(Int((swatch.linearRGB.y * 255).rounded())), \(Int((swatch.linearRGB.z * 255).rounded())))"
        return Text(verbatim: "\(rgb) \(percent)")
    }
}
