internal import Algorithms
internal import AppKit
public import Color
internal import ColorUI
public import CoreFoundation
public import Foundation
internal import MemberwiseInit
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct ColorEditorMetrics: Hashable, Sendable {
    public var planeHeight: CGFloat = 136
    public var planeColumns: Int = 28
    public var planeRows: Int = 20
    public var thumbDiameter: CGFloat = 14
    public var thumbBorder: CGFloat = 2
    public var thumbShadowRadius: CGFloat = 2
    public var titleWidth: CGFloat = 52
    public var swatchSize: CGFloat = 24
    public var selectedBorder: CGFloat = 2
    public var checkerboardTile: CGFloat = 5
    public var hueDivisions: Int = 12
    public var hueLightness: Double = 0.72
    public var hueChroma: Double = 0.22
    public var leastHueChroma: Double = 0.04
}

@MemberwiseInit(.public) public struct ColorOptions: Equatable, Sendable {
    public var supportsOpacity: Bool = true
    public var swatches: [ColorSwatch] = []
    public var gamuts: [Gamut] = [.displayP3, .sRGB]
    public var backdrop: PerceptualColor? = nil
    public var contrast: Contrast = .init(wcag21: Contrast.text.wcag21)

    func admitted(_ color: PerceptualColor, in gamut: Gamut) -> PerceptualColor { (supportsOpacity ? color : color.withAlpha(1)).gamutMapped(to: gamut) }
}

public struct ColorEditor: View {
    private let title: Text
    private let color: @MainActor (ResolvedAppearance) -> Binding<PerceptualColor>
    private let options: ColorOptions
    private let onEditingChanged: (Bool) -> Void

    @Environment(\.theme) private var theme
    @Environment(\.resolvedAppearance) private var appearance

    public init(_ title: LocalizedStringResource, color: Binding<PerceptualColor>, options: ColorOptions = .init(), onEditingChanged: @escaping (Bool) -> Void = { _ in }) {
        (self.title, self.color, self.options, self.onEditingChanged) = (Text(title), { _ in color }, options, onEditingChanged)
    }

    public init(_ title: LocalizedStringResource, selection: Binding<SwiftUI.Color>, options: ColorOptions = .init(), onEditingChanged: @escaping (Bool) -> Void = { _ in }) {
        (self.title, self.color, self.options, self.onEditingChanged) = (Text(title), selection.perceptual, options, onEditingChanged)
    }

    public var body: some View {
        ColorPanel(title: title, color: Edited(color(appearance), onEditingChanged: onEditingChanged), options: options).padding(theme.spacing.sm).surface(.panel, in: theme.surfaceShape(.card))
    }
}

public struct ColorField: View {
    private let title: LocalizedStringResource
    @Edited private var color: PerceptualColor
    private let options: ColorOptions

    @Environment(\.theme) private var theme

    public init(_ title: LocalizedStringResource, color: Binding<PerceptualColor>, options: ColorOptions = .init(), onEditingChanged: @escaping (Bool) -> Void = { _ in }) {
        (self.title, _color, self.options) = (title, Edited(color, onEditingChanged: onEditingChanged), options)
    }

    public var body: some View {
        let presented = Binding(get: { $color.isActive }, set: { visible in (visible ? nil : $color)?.end() })
        return LabeledContent {
            HStack(spacing: theme.spacing.xs) {
                HexField(color: $color.binding, options: options, gamut: options.gamuts.first ?? .displayP3)
                Button(action: $color.begin) { ColorChip(color: color).frame(width: theme.colorEditor.swatchSize, height: theme.colorEditor.swatchSize) }.buttonStyle(.plain).accessibilityLabel(
                    Text("Edit \(Text(title))", bundle: .module)
                ).popover(isPresented: presented) {
                    let preview = Binding(get: { color }, set: { @MainActor value, transaction in withTransaction(transaction) { $color.write(value) } })
                    ColorPanel(title: Text(title), color: Edited(preview), options: options).undoable(nil).padding(theme.spacing.md).onExitCommand { $color.end(reverting: true) }
                }
            }
        } label: {
            Text(title)
        }.onDisappear { $color.end() }
    }
}

private struct HexField: View {
    @Binding var color: PerceptualColor
    let options: ColorOptions
    let gamut: Gamut

    var body: some View {
        let selection = Binding(get: { color }, set: { next, transaction in $color.transaction(transaction).wrappedValue = options.admitted(next, in: gamut) })
        return EditableCell(Text(.hexColor), value: selection, format: .hex).fieldFrame(.inset)
    }
}

struct ColorPanel: View {
    @MainActor private final class Cache {
        private var plane: (key: (Double, Gamut, Int, Int), colors: [SwiftUI.Color])?

        func colors(hue: Double, in gamut: Gamut, columns: Int, rows: Int) -> [SwiftUI.Color] {
            let key = (hue, gamut, columns, rows)
            let held = plane.flatMap { $0.key == key ? $0.colors : nil }
            let colors =
                held
                ?? product(0..<rows, 0..<columns).map { row, column in
                    let (chroma, lightness) = (Double(column) / Double(columns - 1) * gamut.maximumChroma, 1 - Double(row) / Double(rows - 1))
                    return PerceptualColor(oklch: .init(lightness: lightness, chroma: chroma, hue: hue)).gamutMapped(to: gamut).swiftUIColor
                }
            plane = (key, colors)
            return colors
        }
    }

    let title: Text
    @Edited var color: PerceptualColor
    let options: ColorOptions

    @Environment(\.theme) private var theme
    @Environment(\.locale) private var locale
    @Environment(\.resolvedAppearance) private var appearance
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.layoutDirection) private var layoutDirection
    @State private var preferredGamut: Gamut?
    @State private var retainedHue: Double?
    @State private var sampling: UUID?
    @State private var cache = Cache()

    private var gamut: Gamut { preferredGamut.flatMap { options.gamuts.contains($0) ? $0 : nil } ?? options.gamuts.first ?? .displayP3 }
    private var fallbackHue: Double { retainedHue ?? theme.colors.accent.color(for: appearance).oklch.hue ?? hueAxis.scale.range.lowerBound }
    private var hueAxis: AdjustableAxis { .angle(Text(.hue)) }

    private func select(_ next: PerceptualColor) { $color.set(options.admitted(next, in: gamut)) }

    var body: some View {
        VStack(alignment: .leading, spacing: theme.spacing.sm) {
            header
            plane
            AdjustableTrack(axis: hueAxis, session: hue) { Capsule().fill(LinearGradient(colors: hues, startPoint: .leading, endPoint: .trailing)) }
            options.supportsOpacity
                ? AdjustableTrack(axis: .unit(Text(.opacity)), session: $color.map({ color in SIMD2(color.alpha, 0) }, { position, color in color.withAlpha(position.x) })) {
                    ColorCheckerboard().overlay(LinearGradient(colors: [0, 1].map { color.withAlpha($0).swiftUIColor }, startPoint: .leading, endPoint: .trailing)).clipShape(Capsule())
                } : nil
            HStack(spacing: theme.spacing.xs) {
                HexField(color: $color.binding, options: options, gamut: gamut)
                options.gamuts.count > 1
                    ? Picker(selection: Binding(get: { gamut }, set: { preferredGamut = $0 })) {
                        ForEach(options.gamuts, id: \.self) { Text($0.title) }
                    } label: {
                        Text(.gamut)
                    }.labelsHidden().fixedSize() : nil
            }
            options.swatches.isEmpty ? nil : ColorSwatchBar(options.swatches, selection: color) { select($0.color) }
        }.onChange(of: color.oklch.hue, initial: true) { _, hue in retainedHue = hue ?? retainedHue }.dropDestination(for: SwiftUI.Color.self) { colors, _ in receive(colors) }.pasteDestination(
            for: SwiftUI.Color.self, action: receive
        ).onChange(of: isEnabled) { sampling = nil }.onDisappear { sampling = nil }.accessibilityElement(children: .contain).accessibilityLabel(title)
    }

    private func receive(_ colors: [SwiftUI.Color]) {
        switch colors.last {
        case let color?: select(PerceptualColor(resolved: color.resolvedHDR(in: appearance.environmentValues)))
        case nil: break
        }
    }

    // --- [HEADER]

    private var header: some View {
        HStack(spacing: theme.spacing.xs) {
            ColorPicker(selection: $color.binding.swiftUI(in: appearance, supportsOpacity: options.supportsOpacity), supportsOpacity: options.supportsOpacity) { title }.labelsHidden()
            VStack(alignment: .leading, spacing: 1) {
                title.textRole(.headline).foregroundStyle(.theme(.primary))
                let components = color.oklch
                let readings = zip(planeParts + [hueAxis], [components.chroma, components.lightness, components.hue ?? fallbackHue]).map { part, value in part.describe(value, locale) }
                HStack(spacing: theme.spacing.xs) { ForEach(readings.enumerated(), id: \.offset) { _, reading in reading } }.font(theme.typography.caption2).monospacedDigit().foregroundStyle(
                    .theme(.secondary)
                ).modifier(Adjusting(session: point, parts: planeParts, pointer: .steps(), feedback: .ends)).accessibilityHidden(true)
            }
            Spacer(minLength: 0)
            options.backdrop.flatMap { backdrop in color.contrast(against: backdrop).map { (ratio: $0, passes: color.meets(options.contrast, against: [backdrop])) } }.map(contrastBadge)
            IconButton(LocalizedStringResource.sampleScreenColor, systemImage: "eyedropper") { sampling = UUID() }.disabled(sampling != nil).task(id: sampling) {
                let picked = sampling == nil ? nil : await NSColorSampler().sample()
                receive(Task.isCancelled ? [] : [picked].compacted().map { SwiftUI.Color(nsColor: $0) })
                sampling = Task.isCancelled ? sampling : nil
            }
        }
    }

    private func contrastBadge(ratio: Double, passes: Bool) -> some View {
        let shown = Text("\(ratio, format: .number.precision(.fractionLength(2)).locale(locale)):1", bundle: .module)
        let (symbol, role, verdict): (String, SolvedColorScheme.Role, Text) =
            passes ? ("checkmark", .success, Text("Contrast \(shown), enough", bundle: .module)) : ("exclamationmark.triangle", .warning, Text("Contrast \(shown), too low", bundle: .module))
        return Label {
            shown.monospacedDigit()
        } icon: {
            Image(systemName: symbol)
        }.font(theme.typography.caption).foregroundStyle(.theme(role)).padding(.horizontal, theme.spacing.xs).padding(.vertical, theme.spacing.xxs).surface(
            .wash(.hover), in: theme.surfaceShape(.pill)
        ).accessibilityElement(children: .ignore).accessibilityLabel(verdict)
    }

    // --- [PLANE]

    private var planeParts: [AdjustableAxis] {
        [
            AdjustableAxis(Text(.chroma), on: NumericScale(in: 0...gamut.maximumChroma, snaps: false), format: FloatingPointFormatStyle<Double>.number.precision(.fractionLength(3)), unit: nil),
            .unit(Text(.lightness)).along(.vertical)
        ]
    }

    private var point: EditSession<SIMD2<Double>> {
        $color.map(
            { color in
                let components = color.oklch
                return SIMD2(components.chroma, components.lightness)
            }, { point, current in options.admitted(PerceptualColor(oklch: .init(lightness: point.y, chroma: point.x, hue: current.oklch.hue ?? fallbackHue, alpha: current.alpha)), in: gamut) })
    }

    private var plane: some View {
        let shape = theme.surfaceShape(.control)
        let (columns, rows) = (max(theme.colorEditor.planeColumns, 2), max(theme.colorEditor.planeRows, 2))
        let points = product(0..<rows, 0..<columns).map { row, column in SIMD2(Float(column) / Float(columns - 1), Float(row) / Float(rows - 1)) }
        let colors = cache.colors(hue: hue.value.x, in: gamut, columns: columns, rows: rows)
        let (parts, ink) = (planeParts, color.prefersLightForeground ? PerceptualColor.white : .black)
        return GeometryReader { proxy in
            let area = CGRect(origin: .zero, size: proxy.size)
            let position = point.value
            let places = zip(parts, [position.x, position.y]).map { part, value in
                AdjustmentTrack(in: area, of: proxy.size, along: part.axis, isReversed: false, layoutDirection: layoutDirection).position(at: part.scale.fraction(of: value))
            }
            shape.fill(MeshGradient(width: columns, height: rows, points: points, colors: colors)).scaleEffect(x: layoutDirection == .rightToLeft ? -1 : 1).hairlineBorder(.theme(.border), in: shape)
                .overlay {
                    Circle().fill(color.withAlpha(1).swiftUIColor).frame(width: theme.colorEditor.thumbDiameter, height: theme.colorEditor.thumbDiameter).hairlineBorder(
                        ink.swiftUIColor, in: Circle(), widthMultiplier: theme.colorEditor.thumbBorder
                    ).shadow(radius: theme.colorEditor.thumbShadowRadius).position(x: places[0], y: places[1]).allowsHitTesting(false)
                }.environment(\.layoutDirection, .leftToRight)
        }.frame(height: theme.colorEditor.planeHeight).contentShape(.focusEffect, shape).modifier(Adjusting(session: point, parts: parts, pointer: .position(), feedback: .ends)).modifier(
            AdjustingElement(session: point, parts: parts, pointer: .position())
        ).pointerStyle(isEnabled ? .rectSelection : nil)
    }

    // --- [HUE]

    private var hues: [SwiftUI.Color] {
        let scale = hueAxis.scale
        let intervals = max(theme.colorEditor.hueDivisions, 3)
        return (0...intervals).map { index in
            let hue = scale.value(at: Double(index) / Double(intervals))
            return PerceptualColor(oklch: .init(lightness: theme.colorEditor.hueLightness, chroma: theme.colorEditor.hueChroma, hue: hue)).gamutMapped(to: gamut).swiftUIColor
        }
    }

    private var hue: EditSession<SIMD2<Double>> {
        $color.map(
            { SIMD2($0.oklch.hue ?? fallbackHue, 0) },
            { hue, current in
                let base = ($color.origin ?? current).oklch
                let chroma = max(base.chroma, theme.colorEditor.leastHueChroma)
                return options.admitted(PerceptualColor(oklch: .init(lightness: base.lightness, chroma: chroma, hue: hue.x, alpha: current.alpha)), in: gamut)
            })
    }
}

struct AdjustableTrack<Track: View>: View {
    let axis: AdjustableAxis
    let session: EditSession<SIMD2<Double>>
    @ContentBuilder let track: Track

    @Environment(\.theme) private var theme
    @Environment(\.locale) private var locale

    var body: some View {
        HStack(spacing: theme.spacing.xs) {
            axis.title.frame(width: theme.colorEditor.titleWidth, alignment: .leading).accessibilityHidden(true)
            SliderTrack(session: session, parts: [axis], showsScale: false) { track }
            axis.describe(session.value.x, locale).monospacedDigit().frame(width: theme.colorEditor.titleWidth, alignment: .trailing).accessibilityHidden(true)
        }.font(theme.typography.caption).foregroundStyle(.theme(.secondary))
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension AdjustableAxis {
    static func unit(_ title: Text) -> Self {
        Self(title, on: NumericScale(in: 0...1, step: 0.01, snaps: false), format: FloatingPointFormatStyle<Double>.Percent.percent.precision(.fractionLength(0)), unit: nil)
    }

    static func angle(_ title: Text) -> Self {
        Self(title, on: NumericScale(in: 0...360, step: 1, snaps: false)) { value, locale in
            Text(Measurement(value: value, unit: UnitAngle.degrees), format: .measurement(width: .narrow, usage: .asProvided, numberFormatStyle: .number.precision(.fractionLength(0))).locale(locale))
        }
    }
}

extension Binding<SwiftUI.Color> {
    @MainActor fileprivate func perceptual(in appearance: ResolvedAppearance) -> Binding<PerceptualColor> {
        Binding<PerceptualColor>(
            get: { PerceptualColor(resolved: wrappedValue.resolvedHDR(in: appearance.environmentValues)) },
            set: { color, transaction in self.transaction(transaction).wrappedValue = color.swiftUIColor })
    }
}

extension Binding<PerceptualColor> {
    @MainActor fileprivate func swiftUI(in appearance: ResolvedAppearance, supportsOpacity: Bool) -> Binding<SwiftUI.Color> {
        Binding<SwiftUI.Color>(
            get: { wrappedValue.swiftUIColor },
            set: { picked, transaction in
                let color = PerceptualColor(resolved: picked.resolvedHDR(in: appearance.environmentValues))
                self.transaction(transaction).wrappedValue = supportsOpacity ? color : color.withAlpha(1)
            })
    }
}

extension Gamut {
    var title: LocalizedStringResource {
        switch self {
        case .sRGB: LocalizedStringResource("sRGB", bundle: .module)
        case .displayP3: LocalizedStringResource("Display P3", bundle: .module)
        case .rec2020: LocalizedStringResource("Rec. 2020", bundle: .module)
        case .a98RGB: LocalizedStringResource("Adobe RGB", bundle: .module)
        case .proPhoto: LocalizedStringResource("ProPhoto RGB", bundle: .module)
        }
    }
}
