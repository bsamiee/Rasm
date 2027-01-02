internal import Algorithms
internal import AppKit
private import CasePathsCore
public import Color
internal import ColorUI
public import CoreFoundation
public import Foundation
internal import MemberwiseInit
public import OrderedCollections
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct ColorEditorMetrics: Hashable, Sendable {
    public var planeHeight: CGFloat = 136
    public var planeResolution: SIMD2<Int> = SIMD2(28, 20)
    public var thumbDiameter: CGFloat = 14
    public var thumbBorder: CGFloat = 2
    public var thumbShadowRadius: CGFloat = 2
    public var titleWidth: CGFloat? = nil
    public var controlCorners: CornerRadii.Tier = .control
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
    public var gamuts: OrderedSet<Gamut> = [.displayP3, .sRGB]
    public var hexGamut: Gamut? = .sRGB
    public var surface: SurfaceStyle.Tier? = .panel
    public var corners: CornerRadii.Tier = .card
    public var backdrop: PerceptualColor? = nil
    public var contrast: Contrast = .init(wcag21: Contrast.text.wcag21)

    func admitted(_ color: PerceptualColor, in gamut: Gamut) -> PerceptualColor {
        let color = supportsOpacity ? color : color.withAlpha(1)
        return gamuts.isEmpty ? color : color.gamutMapped(to: gamut)
    }
}

public struct ColorEditor: View {
    private enum Source {
        case color(Edited<PerceptualColor>)
        case selection(Edited<SwiftUI.Color>)
    }

    private let title: Text
    private let source: Source
    private let options: ColorOptions

    @Environment(\.theme) private var theme

    public init(_ title: LocalizedStringResource, color: some EditSource<PerceptualColor>, options: ColorOptions = .init()) {
        (self.title, source, self.options) = (Text(title), .color(Edited(color)), options)
    }

    public init(_ title: LocalizedStringResource, selection: some EditSource<SwiftUI.Color>, options: ColorOptions = .init()) {
        (self.title, source, self.options) = (Text(title), .selection(Edited(selection)), options)
    }

    public var body: some View {
        Group {
            switch source {
            case .color(let color): ColorPanel(title: title, color: color, options: options)
            case .selection(let selection): SelectionPanel(title: title, selection: selection, options: options)
            }
        }.padding(theme.spacing.sm).surface(options.surface, in: theme.surfaceShape(options.corners))
    }
}

private struct SelectionPanel: View {
    let title: Text

    @Edited var selection: SwiftUI.Color

    let options: ColorOptions

    @Environment(\.self) private var environment

    var body: some View { ColorPanel(title: title, color: Edited($selection.perceptual(in: environment)), options: options) }
}

public struct ColorField: View {
    private let title: LocalizedStringResource

    @Edited private var color: PerceptualColor

    private let options: ColorOptions

    @Environment(\.theme) private var theme

    @State private var opening: EditSession<PerceptualColor>?

    public init(_ title: LocalizedStringResource, color: some EditSource<PerceptualColor>, options: ColorOptions = .init()) { (self.title, _color, self.options) = (title, Edited(color), options) }

    public var body: some View {
        let held = opening
        let isShown = Binding<Bool>(get: { opening?.isCurrent(for: $color) == true }, set: { shown in opening = shown || held?.isCurrent(for: $color) != true ? opening : nil })
        LabeledContent {
            HStack(spacing: theme.spacing.xs) {
                HexField(color: $color.binding, options: options, gamut: options.gamuts.first ?? .displayP3)
                Button {
                    opening = $color.claim()
                } label: {
                    ColorChip(color: color)
                }.buttonStyle(.plain).accessibilityLabel(Text("Edit \(Text(title))", bundle: .module)).popover(isPresented: isShown) {
                    held.map { hold in
                        ColorPanel(title: Text(title), color: Edited(nestedIn: hold), options: options).padding(theme.spacing.md).onExitCommand { hold.end(reverting: true) }.onDisappear { hold.end() }
                    }
                }
            }
        } label: {
            Text(title)
        }.onDisappear { opening.take()?.end() }.onChange(of: $color.revision) { opening = opening?.isCurrent(for: $color) == true ? opening : nil }
    }
}

private struct HexField: View {
    @Environment(\.theme.field.compactChrome) private var chrome
    @Binding var color: PerceptualColor

    let options: ColorOptions
    let gamut: Gamut

    var body: some View {
        let format = PerceptualColor.HexFormatStyle(opacity: options.supportsOpacity ? .automatic : .never, gamut: options.hexGamut ?? gamut)
        let selection = Binding(
            get: { color },
            set: { next, transaction in
                let isChanged = format.format(next) != format.format(color)
                $color.transaction(transaction).commit(isChanged ? options.admitted(next, in: gamut) : color)
            })
        return EditableCell(Text("\(Text(.hexColor)) (\(Text(format.gamut.title)))", bundle: .module), value: selection, format: format).fieldFrame(chrome)
    }
}

struct ColorPanel: View {
    @MainActor private final class Cache {
        private var plane: (key: (Double, Gamut, Int, Int), gradient: MeshGradient)?

        func gradient(hue: Double, in gamut: Gamut, columns: Int, rows: Int) -> MeshGradient {
            let key = (hue, gamut, columns, rows)
            let held = plane.flatMap { plane in plane.key == key ? plane.gradient : nil }
            let gradient = held ?? Self.gradient(hue: hue, in: gamut, columns: columns, rows: rows)
            plane = (key, gradient)
            return gradient
        }

        private static func gradient(hue: Double, in gamut: Gamut, columns: Int, rows: Int) -> MeshGradient {
            let points = product(0..<rows, 0..<columns).map { row, column in SIMD2(Double(column) / Double(columns - 1), Double(row) / Double(rows - 1)) }
            let colors = points.map { point in PerceptualColor(oklch: .init(lightness: 1 - point.y, chroma: point.x * gamut.maximumChroma, hue: hue)).gamutMapped(to: gamut).swiftUIColor }
            return MeshGradient(width: columns, height: rows, points: points.map { SIMD2<Float>($0) }, colors: colors)
        }
    }

    private struct SampleContext: Equatable {
        let color: PerceptualColor
        let revision: UUID?
        let gamut: Gamut
        let options: ColorOptions
        let isEnabled: Bool
    }

    let title: Text

    @Edited var color: PerceptualColor

    let options: ColorOptions

    @Environment(\.theme) private var theme
    @Environment(\.locale) private var locale
    @Environment(\.resolvedAppearance) private var appearance
    @Environment(\.self) private var environment
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.displayScale) private var displayScale
    @Environment(\.layoutDirection) private var layoutDirection

    @State private var preferredGamut: Gamut?
    @State private var retainedHue: Double?
    @State private var request: UUID?
    @State private var extent = CGSize.zero
    @State private var cache = Cache()

    private var gamut: Gamut { preferredGamut.flatMap { options.gamuts.contains($0) ? $0 : nil } ?? options.gamuts.first ?? .displayP3 }
    private var fallbackHue: Double { retainedHue ?? theme.colors.accent.color(for: appearance).oklch.hue ?? hueAxis.scale.range.lowerBound }
    private var hueAxis: AdjustableAxis { .angle(Text(.hue)) }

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
        }.onChange(of: color.oklch.hue, initial: true) { _, hue in retainedHue = hue ?? retainedHue }.dropDestination(for: SwiftUI.Color.self) { colors, _ in receive(colors.last) }.onChange(
            of: SampleContext(color: color, revision: $color.revision, gamut: gamut, options: options, isEnabled: isEnabled)
        ) { request = nil }.onDisappear { request = nil }.accessibilityElement(children: .contain).accessibilityLabel(title)
    }

    private var header: some View {
        HStack(spacing: theme.spacing.xs) {
            let selection = Binding(get: { color.swiftUIColor }, set: { @MainActor picked, transaction in withTransaction(transaction) { receive(picked) } })
            ColorPicker(selection: selection, supportsOpacity: options.supportsOpacity) { title }.labelsHidden()
            VStack(alignment: .leading, spacing: theme.spacing.xxs) {
                title.textRole(.headline).foregroundStyle(.theme(.primary))
                let components = color.oklch
                let readings = zip(planeParts + [hueAxis], [components.chroma, components.lightness, components.hue ?? fallbackHue]).map { part, value in part.describe(value, locale) }
                HStack(spacing: theme.spacing.xs) { ForEach(readings.enumerated(), id: \.offset) { _, reading in reading } }.font(theme.typography.caption2).monospacedDigit().foregroundStyle(
                    .theme(.secondary)
                ).modifier(Adjusting(session: point, parts: planeParts, pointer: .steps(), feedback: theme.slider.feedback)).accessibilityHidden(true)
            }
            Spacer(minLength: 0)
            options.backdrop.flatMap { backdrop in color.contrast(against: backdrop).map { ratio in contrastBadge(ratio, against: backdrop) } }
            IconButton(Text(.sampleScreenColor), icon: .artwork(.symbol(theme.symbols.sampleColor))) { request = UUID() }.disabled(request != nil).background {
                request.map { attempt in
                    SwiftUI.Color.clear.task(id: attempt) {
                        let picked = await NSColorSampler().sample()
                        let current = !Task.isCancelled && request == attempt
                        request = current ? nil : request
                        receive(current ? picked.map { SwiftUI.Color(nsColor: $0) } : nil)
                    }
                }
            }
        }
    }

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
            },
            { point, current in
                options.admitted(PerceptualColor(oklch: .init(lightness: point.y, chroma: point.x, hue: current.oklch.hue ?? fallbackHue, alpha: current.alpha), headroom: current.headroom), in: gamut)
            })
    }

    private var plane: some View {
        let shape = theme.surfaceShape(theme.colorEditor.controlCorners)
        let width = density(theme.colorEditor.planeResolution.x, extent.width)
        let height = density(theme.colorEditor.planeResolution.y, extent.height)
        let (columns, rows) = height <= Int.max / MemoryLayout<SwiftUI.Color>.stride / width ? (width, height) : (2, 2)
        let gradient = cache.gradient(hue: hue.value.x, in: gamut, columns: columns, rows: rows)
        let (parts, position, ink) = (planeParts, point.value, color.prefersLightForeground ? PerceptualColor.white : .black)
        let places = zip(parts, [position.x, position.y]).map { part, value in
            AdjustmentTrack(in: CGRect(origin: .zero, size: extent), of: extent, along: part.axis, isReversed: false, layoutDirection: layoutDirection).position(at: part.scale.fraction(of: value))
        }
        return shape.fill(gradient).scaleEffect(x: layoutDirection == .rightToLeft ? -1 : 1).hairlineBorder(.theme(.border), in: shape).overlay {
            Circle().fill(color.withAlpha(1).swiftUIColor).frame(width: theme.colorEditor.thumbDiameter, height: theme.colorEditor.thumbDiameter).hairlineBorder(
                ink.swiftUIColor, in: Circle(), widthMultiplier: theme.colorEditor.thumbBorder
            ).shadow(radius: theme.colorEditor.thumbShadowRadius).position(x: places[0], y: places[1]).allowsHitTesting(false)
        }.environment(\.layoutDirection, .leftToRight).onGeometryChange(for: CGSize.self, of: \.size) { size in extent = size }.frame(height: theme.colorEditor.planeHeight).contentShape(
            .focusEffect, shape
        ).modifier(Adjusting(session: point, parts: parts, pointer: .position(), feedback: theme.slider.feedback)).modifier(AdjustingElement(session: point, parts: parts, pointer: .position()))
            .pasteDestination(for: SwiftUI.Color.self) { colors in receive(colors.last) }.pointerStyle(isEnabled ? .rectSelection : nil)
    }

    private func density(_ count: Int, _ length: CGFloat) -> Int { max(2, min(count, Int(exactly: (length * displayScale).rounded(.down)) ?? 2)) }

    private var hues: [SwiftUI.Color] {
        let scale = hueAxis.scale
        let intervals = max(density(theme.colorEditor.hueDivisions, extent.width), 3)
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
                return options.admitted(PerceptualColor(oklch: .init(lightness: base.lightness, chroma: chroma, hue: hue.x, alpha: current.alpha), headroom: current.headroom), in: gamut)
            })
    }

    private func select(_ next: PerceptualColor) { $color.set(options.admitted(next, in: gamut)) }
    private func receive(_ sample: SwiftUI.Color?) {
        let next = sample.map { options.admitted(PerceptualColor(resolved: $0.resolvedHDR(in: environment)), in: gamut) }
        $color.binding.commit(next ?? color)
    }

    private func contrastBadge(_ ratio: Double, against backdrop: PerceptualColor) -> some View {
        let shown = Text("\(ratio, format: .number.precision(.fractionLength(2)).locale(locale)):1", bundle: .module)
        let requirements = [(name: "WCAG 2.1", minimum: Contrast(wcag21: options.contrast.wcag21)), (name: "APCA", minimum: Contrast(apca: options.contrast.apca))]
        let failed = requirements.filter { !color.meets($0.minimum, against: [backdrop]) }.map(\.name)
        let state: (tone: SolvedColorScheme.Role, symbol: String, verdict: Text) =
            failed.isEmpty
            ? (.success, theme.symbols.selected.name, Text("Contrast \(shown), enough", bundle: .module)) : (.warning, theme.symbols.warning.name, Text("Contrast \(shown), too low", bundle: .module))
        return Badge(shown.monospacedDigit(), tone: state.tone, leading: { Image(systemName: state.symbol).accessibilityHidden(true) }).accessibilityElement(children: .ignore).accessibilityLabel(
            state.verdict
        ).accessibilityValue(Text(verbatim: failed.formatted(.list(type: .and).locale(locale))))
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
            axis.title.frame(minWidth: theme.colorEditor.titleWidth, alignment: .leading).accessibilityHidden(true)
            SliderTrack(session: session, parts: [axis], showsScale: false, track: track) { _, _, _ in EmptyView() }
            axis.describe(session.value.x, locale).monospacedDigit().frame(minWidth: theme.colorEditor.titleWidth, alignment: .trailing).accessibilityHidden(true)
        }.font(theme.typography.caption).foregroundStyle(.theme(.secondary))
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension AdjustableAxis {
    static func unit(_ title: Text) -> Self {
        Self(title, on: NumericScale(in: 0...1, snaps: false), format: FloatingPointFormatStyle<Double>.Percent.percent.precision(.fractionLength(0)), unit: nil)
    }

    static func angle(_ title: Text) -> Self {
        Self(title, on: NumericScale(in: 0...360, step: 1, snaps: false)) { value, locale in
            Text(Measurement(value: value, unit: UnitAngle.degrees), format: .measurement(width: .narrow, usage: .asProvided, numberFormatStyle: .number.precision(.fractionLength(0))).locale(locale))
        }
    }
}

extension EditSession<SwiftUI.Color> {
    func perceptual(in environment: EnvironmentValues) -> EditSession<PerceptualColor> {
        map({ color in PerceptualColor(resolved: color.resolvedHDR(in: environment)) }, { color, _ in color.swiftUIColor })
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
