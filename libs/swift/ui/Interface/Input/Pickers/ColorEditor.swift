internal import Algorithms
internal import AppKit
public import Color
internal import CoreGraphics
public import Foundation
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

extension ColorGamut {
    fileprivate var title: LocalizedStringResource {
        switch self {
        case .sRGB: LocalizedStringResource("sRGB", bundle: .module)
        case .displayP3: LocalizedStringResource("Display P3", bundle: .module)
        case .rec2020: LocalizedStringResource("Rec. 2020", bundle: .module)
        case .a98RGB: LocalizedStringResource("Adobe RGB", bundle: .module)
        case .proPhoto: LocalizedStringResource("ProPhoto RGB", bundle: .module)
        }
    }
}

// --- [MODELS] --------------------------------------------------------------------------

public struct ColorEditorMetrics: Codable, Hashable, Sendable {
    public static let standard = Self()

    public var headerTitleSpacing: CGFloat
    public var contrastBadgeVerticalPadding: CGFloat?
    public var eyedropperButtonSize: CGFloat
    public var planeHeight: CGFloat
    public var planeGridColumns: Int
    public var planeGridRows: Int
    public var planeThumbDiameter: CGFloat
    public var planeThumbBorderMultiplier: CGFloat
    public var planeThumbShadowRadius: CGFloat
    public var channelLabelWidth: CGFloat
    public var editorSwatchSize: CGFloat
    public var swatchBarSize: CGFloat
    public var swatchMinSize: CGFloat
    public var selectedSwatchBorderMultiplier: CGFloat
    public var swatchBorderMultiplier: CGFloat
    public var checkerboardTileSize: CGFloat

    public init(
        headerTitleSpacing: CGFloat = 1, contrastBadgeVerticalPadding: CGFloat? = nil, eyedropperButtonSize: CGFloat = 26, planeHeight: CGFloat = 136, planeGridColumns: Int = 28,
        planeGridRows: Int = 20, planeThumbDiameter: CGFloat = 14, planeThumbBorderMultiplier: CGFloat = 2, planeThumbShadowRadius: CGFloat = 2, channelLabelWidth: CGFloat = 52,
        editorSwatchSize: CGFloat = 20, swatchBarSize: CGFloat = 24, swatchMinSize: CGFloat = 12, selectedSwatchBorderMultiplier: CGFloat = 2, swatchBorderMultiplier: CGFloat = 1,
        checkerboardTileSize: CGFloat = 5
    ) {
        self.headerTitleSpacing = headerTitleSpacing.isFinite && headerTitleSpacing >= 0 ? headerTitleSpacing : 1
        self.contrastBadgeVerticalPadding = contrastBadgeVerticalPadding.flatMap { value in value.isFinite && value >= 0 ? value : nil }
        self.eyedropperButtonSize = eyedropperButtonSize.isFinite && eyedropperButtonSize > 0 ? eyedropperButtonSize : 26
        self.planeHeight = planeHeight.isFinite && planeHeight > 0 ? planeHeight : 136
        self.planeGridColumns = max(2, planeGridColumns)
        self.planeGridRows = max(2, planeGridRows)
        self.planeThumbDiameter = planeThumbDiameter.isFinite && planeThumbDiameter > 0 ? planeThumbDiameter : 14
        self.planeThumbBorderMultiplier = planeThumbBorderMultiplier.isFinite && planeThumbBorderMultiplier >= 0 ? planeThumbBorderMultiplier : 2
        self.planeThumbShadowRadius = planeThumbShadowRadius.isFinite && planeThumbShadowRadius >= 0 ? planeThumbShadowRadius : 2
        self.channelLabelWidth = channelLabelWidth.isFinite && channelLabelWidth >= 0 ? channelLabelWidth : 52
        self.swatchMinSize = swatchMinSize.isFinite && swatchMinSize > 0 ? swatchMinSize : 12
        self.editorSwatchSize = max(self.swatchMinSize, editorSwatchSize.isFinite ? editorSwatchSize : 20)
        self.swatchBarSize = max(self.swatchMinSize, swatchBarSize.isFinite ? swatchBarSize : 24)
        self.selectedSwatchBorderMultiplier = selectedSwatchBorderMultiplier.isFinite && selectedSwatchBorderMultiplier >= 0 ? selectedSwatchBorderMultiplier : 2
        self.swatchBorderMultiplier = swatchBorderMultiplier.isFinite && swatchBorderMultiplier >= 0 ? swatchBorderMultiplier : 1
        self.checkerboardTileSize = checkerboardTileSize.isFinite ? max(2, checkerboardTileSize) : 5
    }
}

public struct ColorSwatch: Equatable, Hashable, Sendable {
    public let color: PerceptualColor
    public let weight: Double?
    public let label: LocalizedStringResource?

    public init(color: PerceptualColor, weight: Double? = nil, label: LocalizedStringResource? = nil) {
        self.color = color
        self.weight = weight.flatMap { value in value.isFinite ? min(max(value, 0), 1) : nil }
        self.label = label
    }

    public func hash(into hasher: inout Hasher) {
        hasher.combine(color)
        hasher.combine(weight)
        hasher.combine(label?.key)
    }

    var encodedSRGBBytes: (red: Int, green: Int, blue: Int) {
        let encoded = ColorGamut.sRGB.encodeTransfer(color.linear(.sRGB))
        let red = Self.quantizedByte(encoded.x)
        let green = Self.quantizedByte(encoded.y)
        let blue = Self.quantizedByte(encoded.z)
        return (red: red, green: green, blue: blue)
    }

    var prefersLightForeground: Bool { PerceptualColor.prefersLightForeground(linearSRGB: color.linear(.sRGB)) }

    private static func quantizedByte(_ channel: Double) -> Int {
        let clamped = min(max(channel, 0), 1)
        return Int((clamped * 255).rounded())
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension EnvironmentValues { @Entry public var colorEditorMetrics = ColorEditorMetrics.standard }

extension View { public func colorEditorMetrics(_ metrics: ColorEditorMetrics) -> some View { environment(\.colorEditorMetrics, metrics) } }

@MainActor private final class ColorEditorMeshCache {
    struct PlaneKey: Equatable {
        let quantizedHue: Int
        let gamut: ColorGamut
        let columns: Int
        let rows: Int
        let isRTL: Bool
    }

    private var plane: (key: PlaneKey, points: [SIMD2<Float>], colors: [SwiftUI.Color])?
    private var hueStops: (gamut: ColorGamut, stops: [SwiftUI.Gradient.Stop])?

    func planeMesh(hue: Double, gamut: ColorGamut, columns: Int, rows: Int, isRTL: Bool) -> (points: [SIMD2<Float>], colors: [SwiftUI.Color]) {
        let key = PlaneKey(quantizedHue: Int((hue * 2).rounded()), gamut: gamut, columns: columns, rows: rows, isRTL: isRTL)
        switch plane {
        case let cached? where cached.key == key: return (cached.points, cached.colors)
        default:
            let points = product(0..<rows, 0..<columns).map { row, column in SIMD2(Float(column) / Float(columns - 1), Float(row) / Float(rows - 1)) }
            let colors = points.map { point in
                let fraction = isRTL ? Double(1 - point.x) : Double(point.x)
                return PerceptualColor(oklchLightness: Double(1 - point.y), chroma: fraction * gamut.oogChroma, hue: hue).gamutMapped(to: gamut).swiftUIColor
            }
            plane = (key, points, colors)
            return (points, colors)
        }
    }

    func hueGradientStops(for gamut: ColorGamut) -> [SwiftUI.Gradient.Stop] {
        switch hueStops {
        case let cached? where cached.gamut == gamut: return cached.stops
        default:
            let stops = (0...12).map { step -> SwiftUI.Gradient.Stop in
                let sample = PerceptualColor(oklchLightness: 0.72, chroma: 0.22, hue: Double(step) * 30).gamutMapped(to: gamut)
                return SwiftUI.Gradient.Stop(color: sample.swiftUIColor, location: CGFloat(step) / 12)
            }
            hueStops = (gamut, stops)
            return stops
        }
    }
}

private enum HexColorFormat: Sendable {
    static func parse(_ raw: String, supportsOpacity: Bool, gamut: ColorGamut) -> PerceptualColor? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return PerceptualColor(hex: trimmed).map { parsed in
            let adjusted = supportsOpacity ? parsed : parsed.withAlpha(1)
            return adjusted.gamutMapped(to: gamut)
        }
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

public struct ColorEditor: View {
    // --- [STATE]

    private let title: LocalizedStringResource
    @Binding private var color: PerceptualColor
    private let supportsOpacity: Bool
    private let swatches: [PerceptualColor]
    private let contrastBackdrop: PerceptualColor?
    private let gamuts: [ColorGamut]

    @Environment(\.theme) private var theme
    @Environment(\.colorEditorMetrics) private var metrics
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.locale) private var locale
    @State private var selectedGamut: ColorGamut = .displayP3
    @State private var retainedHue: Double = 240.0
    @State private var hexDraft: (entered: String, expected: PerceptualColor)?
    @State private var hexValidation: FieldValidation = .valid
    @State private var isHexFocused = false
    @State private var isHexComposing = false
    @State private var sampling: (id: UUID, expected: PerceptualColor)?
    @State private var planeOrigin: PerceptualColor?
    @State private var hueSession: (color: PerceptualColor, hue: Double)?
    @State private var readoutSession: (color: PerceptualColor, point: ScrubSession<SIMD2<Double>>)?
    @State private var meshCache = ColorEditorMeshCache()
    @FocusState private var planeFocused: Bool
    @FocusState private var readoutFocused: Bool
    @FocusState private var isEyedropperFocused: Bool
    @Environment(\.layoutDirection) private var layoutDirection

    public init(
        _ title: LocalizedStringResource, color: Binding<PerceptualColor>, supportsOpacity: Bool = true, swatches: [PerceptualColor] = [], contrastBackdrop: PerceptualColor? = nil,
        gamuts: [ColorGamut] = [.displayP3, .sRGB]
    ) {
        self.title = title
        _color = color
        self.supportsOpacity = supportsOpacity
        self.swatches = swatches
        self.contrastBackdrop = contrastBackdrop
        self.gamuts = gamuts.isEmpty ? [.displayP3] : Array(gamuts.uniqued())
        _selectedGamut = State(initialValue: gamuts.first ?? .displayP3)
    }

    public init(
        _ title: LocalizedStringResource, selection: Binding<SwiftUI.Color>, supportsOpacity: Bool = true, swatches: [PerceptualColor] = [], contrastBackdrop: PerceptualColor? = nil,
        gamuts: [ColorGamut] = [.displayP3, .sRGB]
    ) {
        let bridged = Binding<PerceptualColor>(
            get: {
                let nsColor = NSColor(selection.wrappedValue)
                return PerceptualColor(cgColor: nsColor.cgColor) ?? .black
            }, set: { updated, transaction in selection.transaction(transaction).wrappedValue = updated.swiftUIColor })
        self.init(title, color: bridged, supportsOpacity: supportsOpacity, swatches: swatches, contrastBackdrop: contrastBackdrop, gamuts: gamuts)
    }

    private var oklch: OKLCHColor { color.oklch }

    private var effectiveHue: Double { oklch.hue ?? retainedHue }

    // --- [BODY]

    public var body: some View {
        let shape = theme.surfaceShape(.card)
        let request = sampling
        VStack(alignment: .leading, spacing: theme.spacing.sm) {
            headerRow
            lightnessChromaPlane
            hueSlider
            supportsOpacity ? opacitySlider : nil
            hexAndGamutRow
            swatches.isEmpty ? nil : swatchStrip
        }.padding(theme.spacing.sm).surface(.panel, in: shape).onChange(of: oklch.hue, initial: true) { _, hue in retainedHue = hue ?? retainedHue }.onChange(of: gamuts) { _, choices in
            selectedGamut = choices.contains(selectedGamut) ? selectedGamut : choices.first ?? .displayP3
        }.task(id: request?.id) {
            switch request {
            case let request? where isEnabled:
                let sample = await NSColorSampler().sample()
                switch (!Task.isCancelled && sampling?.id == request.id, sample.flatMap { PerceptualColor(cgColor: $0.cgColor) }) {
                case (true, let resolved?) where color == request.expected:
                    let normalized = supportsOpacity ? resolved : resolved.withAlpha(1)
                    color = normalized.gamutMapped(to: selectedGamut)
                    sampling = nil
                case (true, _): sampling = nil
                case (false, _): ()
                }
            case .some, nil: ()
            }
        }.onChange(of: isEnabled) { _, enabled in sampling = enabled ? sampling : nil }.onDisappear { sampling = nil }.accessibilityElement(children: .contain).accessibilityLabel(Text(title))
    }

    // --- [HEADER]

    private var headerRow: some View {
        HStack(spacing: theme.spacing.xs) {
            let nativeColor = Binding(
                get: { color.swiftUIColor },
                set: { updated, transaction in
                    switch PerceptualColor(cgColor: NSColor(updated).cgColor) {
                    case let resolved?: $color.transaction(transaction).wrappedValue = supportsOpacity ? resolved : resolved.withAlpha(1)
                    case nil: ()
                    }
                })
            ColorPicker(selection: nativeColor, supportsOpacity: supportsOpacity) { Text(title) }.labelsHidden()

            VStack(alignment: .leading, spacing: metrics.headerTitleSpacing) {
                Text(title).font(theme.typography.headline).foregroundStyle(theme.colors.primary)
                Text(verbatim: formattedOKLCH).font(theme.typography.caption2).monospacedDigit().foregroundStyle(theme.colors.secondary).planarValueScrubbing(
                    x: planeBinding(\.x), y: planeBinding(\.y), xScale: chromaScale, yScale: Self.unitScale
                ) { editing in readoutSession = editing ? (color, ScrubSession(origin: SIMD2(chromaScale.clamp(oklch.chroma), oklch.lightness))) : nil }.focusVisibleRing(isFocused: readoutFocused)
                    .focusable(isEnabled).focused($readoutFocused).focusEffectDisabled()
            }

            Spacer(minLength: 0)

            contrastBackdrop.flatMap { color.contrast(against: $0) }.map { ratio in
                Text("\(ratio, format: .number.precision(.fractionLength(2))):1", bundle: .module).font(theme.typography.caption).monospacedDigit().foregroundStyle(
                    ContrastRequirement.text.wcag21.map { ratio >= $0 } == true ? theme.colors.success : theme.colors.warning
                ).padding(.horizontal, theme.spacing.xs).padding(.vertical, metrics.contrastBadgeVerticalPadding ?? theme.spacing.xxs).surface(
                    .selection(strength: .hover), in: theme.surfaceShape(.pill))
            }

            Button {
                sampling = (UUID(), color)
            } label: {
                Image(systemName: "eyedropper").font(theme.typography.callout).frame(width: metrics.eyedropperButtonSize, height: metrics.eyedropperButtonSize)
            }.buttonStyle(.plain).focused($isEyedropperFocused).focusEffectDisabled().focusVisibleRing(isFocused: isEyedropperFocused).surface(.control(), in: theme.surfaceShape(.control)).disabled(
                !isEnabled || sampling != nil
            ).accessibilityLabel(Text("Sample Screen Color", bundle: .module))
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
        switch NumericScale(in: 0...selectedGamut.oogChroma, snaps: false) {
        case let scale?: scale
        case nil: preconditionFailure("Invalid gamut chroma domain")
        }
    }

    private static let unitScale: NumericScale = {
        switch NumericScale(in: 0...1, snaps: false) {
        case let scale?: scale
        case nil: preconditionFailure("Invalid unit domain")
        }
    }()

    private static let hueScale: NumericScale = {
        switch NumericScale(in: 0...360, snaps: false) {
        case let scale?: scale
        case nil: preconditionFailure("Invalid hue domain")
        }
    }()

    private var readoutPoint: SIMD2<Double> { readoutSession?.point.current ?? SIMD2(oklch.chroma, oklch.lightness) }

    private func planeBinding(_ channel: WritableKeyPath<SIMD2<Double>, Double>) -> Binding<Double> {
        Binding(
            get: { readoutPoint[keyPath: channel] },
            set: { updated in
                var point = readoutPoint
                point[keyPath: channel] = updated
                readoutSession?.point.update(point)
                switch readoutSession {
                case let session? where point == session.point.origin: color = session.color
                default: updatePlane(lightness: point.y, chroma: point.x)
                }
            })
    }

    private var lightnessChromaPlane: some View {
        let shape = theme.surfaceShape(.control)
        let hue = effectiveHue
        let gamut = selectedGamut
        let columns = metrics.planeGridColumns
        let rows = metrics.planeGridRows
        let mesh = meshCache.planeMesh(hue: hue, gamut: gamut, columns: columns, rows: rows, isRTL: layoutDirection == .rightToLeft)
        let thumbInk: PerceptualColor = color.luminance > 0.179 ? .black : .white

        return GeometryReader { proxy in
            let size = proxy.size
            let geometry = SliderTrackGeometry(width: size.width, thumbDiameter: 0, layoutDirection: layoutDirection)
            ZStack {
                shape.fill(MeshGradient(width: columns, height: rows, points: mesh.points, colors: mesh.colors)).hairlineBorder(theme.colors.border, in: shape)

                Circle().fill(color.withAlpha(1).swiftUIColor).frame(width: metrics.planeThumbDiameter, height: metrics.planeThumbDiameter).hairlineBorder(
                    AdaptiveColor(uniform: thumbInk), in: Circle(), widthMultiplier: metrics.planeThumbBorderMultiplier
                ).shadow(radius: metrics.planeThumbShadowRadius).position(x: geometry.position(at: chromaScale.fraction(oklch.chroma) ?? 0), y: CGFloat(1 - oklch.lightness) * size.height)
                    .allowsHitTesting(false)
            }.contentShape(.rect).pointerDrag(Drag.Configuration(minimumDistance: 0, axisLock: .free, cancelsOnEscape: true), isEnabled: isEnabled) { transition in
                switch (transition.phase, transition.sample) {
                case (.active, let sample?) where size.width > 0 && size.height > 0, (.ended, let sample?) where size.width > 0 && size.height > 0:
                    switch planeOrigin {
                    case nil:
                        planeOrigin = color
                        planeFocused = true
                    case .some: ()
                    }
                    updatePlane(lightness: Self.unitScale.clamp(1 - Double(sample.location.y / size.height)), chroma: geometry.fraction(at: sample.location.x) * gamut.oogChroma)
                    planeOrigin = transition.phase == .ended ? nil : planeOrigin
                case (.cancelled, _):
                    switch planeOrigin.take() {
                    case let origin?: color = origin
                    case nil: ()
                    }
                case (.ended, _): planeOrigin = nil
                case (.idle, _), (.pending, _), (.active, _): ()
                }
            }.pointerStyle(isEnabled ? .rectSelection : nil).focusVisibleRing(isFocused: planeFocused, in: shape).focusable(isEnabled).focused($planeFocused).focusEffectDisabled().onKeyPress(
                keys: [.leftArrow, .rightArrow, .upArrow, .downArrow, .home, .end], phases: [.down, .repeat]
            ) { press in
                switch (isEnabled, press.key, press.modifiers.isDisjoint(with: [.command, .control, .option])) {
                case (true, .home, true):
                    updatePlane(lightness: 0, chroma: 0)
                    return .handled
                case (true, .end, true):
                    updatePlane(lightness: 1, chroma: gamut.oogChroma)
                    return .handled
                default:
                    let move = isEnabled ? ValueScrubbingMath.keyboardDelta(key: press.key, modifiers: press.modifiers, axes: [.horizontal, .vertical], layoutDirection: layoutDirection) : nil
                    switch move {
                    case let delta?:
                        updatePlane(lightness: Self.unitScale.advance(oklch.lightness, steps: delta.y), chroma: chromaScale.advance(oklch.chroma, steps: delta.x))
                        return .handled
                    case nil: return .ignored
                    }
                }
            }.accessibilityElement(children: .contain).accessibilityLabel(Text("Lightness and chroma", bundle: .module)).accessibilityChildren {
                Text("Lightness", bundle: .module).accessibilityValue(Text(oklch.lightness, format: .percent.precision(.fractionLength(0)).locale(locale))).accessibilityRespondsToUserInteraction(
                    isEnabled
                ).accessibilityAdjustableAction { direction in
                    switch (isEnabled, direction) {
                    case (true, .increment): updatePlane(lightness: Self.unitScale.advance(oklch.lightness, steps: 1), chroma: oklch.chroma)
                    case (true, .decrement): updatePlane(lightness: Self.unitScale.advance(oklch.lightness, steps: -1), chroma: oklch.chroma)
                    default: ()
                    }
                }
                Text("Chroma", bundle: .module).accessibilityValue(Text(oklch.chroma, format: .number.precision(.fractionLength(3)).locale(locale))).accessibilityRespondsToUserInteraction(isEnabled)
                    .accessibilityAdjustableAction { direction in
                        switch (isEnabled, direction) {
                        case (true, .increment): updatePlane(lightness: oklch.lightness, chroma: chromaScale.advance(oklch.chroma, steps: 1))
                        case (true, .decrement): updatePlane(lightness: oklch.lightness, chroma: chromaScale.advance(oklch.chroma, steps: -1))
                        default: ()
                        }
                    }
            }.environment(\.layoutDirection, .leftToRight)
        }.frame(height: metrics.planeHeight)
    }

    private var hueSlider: some View {
        let hueBinding = Binding<Double>(
            get: { effectiveHue },
            set: { updated in
                retainedHue = updated
                switch hueSession {
                case let session? where session.hue == updated: color = session.color
                default:
                    let origin = hueSession?.color.oklch ?? oklch
                    color = PerceptualColor(oklchLightness: origin.lightness, chroma: max(origin.chroma, 0.04), hue: updated, alpha: supportsOpacity ? color.alpha : 1).gamutMapped(to: selectedGamut)
                }
            })
        let hueStops = meshCache.hueGradientStops(for: selectedGamut)
        return channelSlider(
            Text("Hue", bundle: .module), value: hueBinding, scale: Self.hueScale, onEditingChanged: { editing in hueSession = editing ? (color, effectiveHue) : nil },
            track: {
                Capsule().fill(LinearGradient(stops: hueStops, startPoint: layoutDirection == .rightToLeft ? .trailing : .leading, endPoint: layoutDirection == .rightToLeft ? .leading : .trailing))
            })
    }

    private var opacitySlider: some View {
        channelSlider(Text("Opacity", bundle: .module), value: Binding(get: { color.alpha }, set: { color = color.withAlpha($0) }), scale: Self.unitScale) {
            ColorCheckerboard().overlay(
                LinearGradient(
                    colors: [color.withAlpha(0).swiftUIColor, color.withAlpha(1).swiftUIColor], startPoint: layoutDirection == .rightToLeft ? .trailing : .leading,
                    endPoint: layoutDirection == .rightToLeft ? .leading : .trailing)
            ).clipShape(Capsule())
        }
    }

    private func channelSlider<Track: View>(
        _ label: Text, value: Binding<Double>, scale: NumericScale, onEditingChanged: (@MainActor (Bool) -> Void)? = nil, @ContentBuilder track: () -> Track
    ) -> some View {
        HStack(spacing: theme.spacing.xs) {
            label.font(theme.typography.caption).foregroundStyle(theme.colors.secondary).frame(width: metrics.channelLabelWidth, alignment: .leading)
            TrackSlider(mode: .single(value), scale: scale, track: track(), title: label, onEditingChanged: onEditingChanged)
        }
    }

    private var hexAndGamutRow: some View {
        HStack(spacing: theme.spacing.xs) {
            let entry = Binding(
                get: { hexDraft?.entered ?? color.hexString },
                set: { entered in
                    hexDraft = (entered, hexDraft?.expected ?? color)
                    hexValidation = .valid
                })
            FieldControl(LocalizedStringResource("Hex Color", bundle: .module), mode: .plain(entry, prompt: Text(verbatim: "#RRGGBB")), validation: hexValidation, chrome: .inset, focus: $isHexFocused)
                .fieldComposing($isHexComposing).fieldCommands(
                    NativeFieldCommands(
                        onSubmit: { _ in
                            commitHexDraft()
                            return true
                        },
                        onCancel: {
                            switch hexDraft {
                            case .some:
                                hexDraft = nil
                                hexValidation = .valid
                                return true
                            case nil: return false
                            }
                        })
                ).onChange(of: isHexFocused) { previous, current in
                    switch (previous, current, hexDraft) {
                    case (true, false, .some): commitHexDraft()
                    default: ()
                    }
                }.onChange(of: color) { _, current in
                    switch hexDraft {
                    case let draft? where draft.expected != current:
                        hexDraft = nil
                        hexValidation = .valid
                    default: ()
                    }
                }

            Picker(selection: $selectedGamut) {
                ForEach(gamuts, id: \.self) { gamut in Text(gamut.title).tag(gamut) }
            } label: {
                Text("Gamut", bundle: .module)
            }.labelsHidden().fixedSize()
        }
    }

    private var swatchStrip: some View {
        ColorSwatchBar(colors: supportsOpacity ? swatches : swatches.map { swatch in swatch.withAlpha(1) }, selectedColor: color, swatchSize: metrics.editorSwatchSize) { swatch in
            color = (supportsOpacity ? swatch : swatch.withAlpha(1)).gamutMapped(to: selectedGamut)
        }
    }

    // --- [ACTIONS]

    private func updatePlane(lightness: Double, chroma: Double) {
        color = PerceptualColor(oklchLightness: lightness, chroma: chroma, hue: effectiveHue, alpha: supportsOpacity ? color.alpha : 1).gamutMapped(to: selectedGamut)
    }

    private func commitHexDraft() {
        switch (isEnabled && !isHexComposing, hexDraft) {
        case (true, let draft?) where draft.expected != color:
            hexDraft = nil
            hexValidation = .valid
        case (true, let draft?):
            switch HexColorFormat.parse(draft.entered, supportsOpacity: supportsOpacity, gamut: selectedGamut) {
            case let resolved?:
                color = resolved
                hexDraft = nil
                hexValidation = .valid
            case nil: hexValidation = .invalid(Text("Enter a hexadecimal color.", bundle: .module))
            }
        case (false, _), (true, nil): ()
        }
    }
}

struct ColorCheckerboard: View {
    let requestedTileSize: CGFloat?
    @Environment(\.theme) private var theme
    @Environment(\.colorEditorMetrics) private var metrics
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.effectiveColorSchemeContrast) private var contrast

    init(tileSize: CGFloat? = nil) { requestedTileSize = tileSize.flatMap { value in value.isFinite ? max(2, value) : nil } }

    private var tileSize: CGFloat { requestedTileSize ?? metrics.checkerboardTileSize }

    var body: some View {
        let palette = theme.colors.resolved(for: colorScheme, contrast: contrast)
        let tile = tileSize
        Canvas { context, size in
            let cols = Int(ceil(max(0, size.width) / tile))
            let rows = Int(ceil(max(0, size.height) / tile))
            let light = palette[.canvas].swiftUIColor
            let dark = palette[.border].swiftUIColor
            product(0..<rows, 0..<cols).forEach { row, col in
                let rect = CGRect(x: CGFloat(col) * tile, y: CGFloat(row) * tile, width: tile, height: tile)
                context.fill(Path(rect), with: .color((row + col).isMultiple(of: 2) ? light : dark))
            }
        }.accessibilityHidden(true)
    }
}

public struct ColorSwatchBar: View {
    private static let weightFormat: FloatingPointFormatStyle<Double>.Percent = .percent.precision(.fractionLength(0))

    private let swatches: [ColorSwatch]
    private let selectedSwatch: ColorSwatch?
    private let requestedSwatchSize: CGFloat?
    private let showsWeights: Bool
    private let onSelect: (@MainActor (ColorSwatch) -> Void)?

    @Environment(\.theme) private var theme
    @Environment(\.colorEditorMetrics) private var metrics
    @FocusState private var focusedSwatch: Int?

    public init(swatches: [ColorSwatch], selectedSwatch: ColorSwatch? = nil, swatchSize: CGFloat? = nil, showsWeights: Bool = false, onSelect: (@MainActor (ColorSwatch) -> Void)? = nil) {
        self.swatches = swatches
        self.selectedSwatch = selectedSwatch
        requestedSwatchSize = swatchSize.flatMap { value in value.isFinite && value > 0 ? value : nil }
        self.showsWeights = showsWeights
        self.onSelect = onSelect
    }

    public init(colors: [PerceptualColor], selectedColor: PerceptualColor? = nil, swatchSize: CGFloat? = nil, onSelect: (@MainActor (PerceptualColor) -> Void)? = nil) {
        self.init(
            swatches: colors.map { color in ColorSwatch(color: color) }, selectedSwatch: selectedColor.map { color in ColorSwatch(color: color) }, swatchSize: swatchSize, showsWeights: false,
            onSelect: onSelect.map { select in { @MainActor swatch in select(swatch.color) } })
    }

    public var body: some View { HStack(spacing: theme.spacing.xs) { ForEach(swatches.enumerated(), id: \.offset) { index, swatch in swatchTile(swatch, index: index) } } }

    private func swatchTile(_ swatch: ColorSwatch, index: Int) -> some View {
        let isSelected = selectedSwatch == swatch
        let shape = theme.surfaceShape(.control)
        let fillColor = swatch.color.swiftUIColor
        let glyphColor = swatch.prefersLightForeground ? PerceptualColor.white.swiftUIColor : PerceptualColor.black.swiftUIColor
        let size = max(metrics.swatchMinSize, requestedSwatchSize ?? metrics.swatchBarSize)

        let tile = VStack(spacing: theme.spacing.xs) {
            ZStack {
                ColorCheckerboard().overlay(fillColor).clipShape(shape).frame(width: size, height: size).hairlineBorder(
                    isSelected ? theme.colors.accent : theme.colors.borderSubtle, in: shape, widthMultiplier: isSelected ? metrics.selectedSwatchBorderMultiplier : metrics.swatchBorderMultiplier)
                (isSelected ? "checkmark" : nil).map { Image(systemName: $0).font(theme.typography.caption2.weight(.bold)).foregroundStyle(glyphColor).accessibilityHidden(true) }
            }
            (showsWeights ? swatch.weight : nil).map { Text($0, format: Self.weightFormat).font(theme.typography.caption2.monospacedDigit()).foregroundStyle(theme.colors.secondary) }
        }.accessibilityElement(children: .ignore).accessibilityLabel(swatchLabel(swatch)).accessibilityAddTraits(isSelected ? .isSelected : [])

        return Group {
            switch onSelect {
            case let onSelect?:
                Button {
                    onSelect(swatch)
                } label: {
                    tile.focusVisibleRing(isFocused: focusedSwatch == index, in: shape)
                }.buttonStyle(.plain).focused($focusedSwatch, equals: index).focusEffectDisabled()
            case nil: tile
            }
        }
    }

    private func swatchLabel(_ swatch: ColorSwatch) -> Text {
        let base: Text
        switch swatch.label {
        case let label?: base = Text(label)
        case nil:
            let bytes = swatch.encodedSRGBBytes
            base = Text("RGB(\(bytes.red), \(bytes.green), \(bytes.blue))", bundle: .module)
        }
        return swatch.weight.map { Text("\(base) \($0, format: Self.weightFormat)", bundle: .module) } ?? base
    }
}
