import Algorithms
import AppKit
public import CoreGraphics
import Foundation
import Observation
public import SwiftUI

// --- [MODELS] --------------------------------------------------------------------------

private enum SRGB {
    static let byteScale = Double(UInt8.max)

    static func components(of color: CGColor) -> SIMD3<Double>? {
        guard let rgb = NSColor(cgColor: color)?.usingColorSpace(.sRGB) else { return nil }
        let values = SIMD3(Double(rgb.redComponent), Double(rgb.greenComponent), Double(rgb.blueComponent))
        guard values.x.isFinite, values.y.isFinite, values.z.isFinite else { return nil }
        return SIMD3(unitInterval(values.x), unitInterval(values.y), unitInterval(values.z))
    }

    static func color(_ rgb: SIMD3<Double>, alpha: CGFloat) -> CGColor {
        CGColor(srgbRed: CGFloat(rgb.x), green: CGFloat(rgb.y), blue: CGFloat(rgb.z), alpha: alpha)
    }

    static func parse(_ text: String, supportsOpacity: Bool) -> (rgb: SIMD3<Double>, alpha: CGFloat?)? {
        let input = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let digits = input.hasPrefix("#") ? input.dropFirst() : input[...]
        let containsAlpha = digits.count == 8
        guard digits.count == 6 || (containsAlpha && supportsOpacity),
            digits.allSatisfy({ digit in digit.isASCII && digit.isHexDigit }),
            let number = UInt32(digits, radix: 16)
        else { return nil }
        let rgba = containsAlpha ? number : number << 8
        func channel(shift: Int) -> Double { Double(UInt8(truncatingIfNeeded: rgba >> shift)) / byteScale }
        return (SIMD3(channel(shift: 24), channel(shift: 16), channel(shift: 8)), containsAlpha ? CGFloat(channel(shift: 0)) : nil)
    }

    static func format(_ rgb: SIMD3<Double>?, alpha opacity: CGFloat) -> String? {
        guard let rgb, opacity.isFinite else { return nil }
        let rgbValue = packed(rgb)
        let alpha = byte(unitInterval(Double(opacity)))
        let includesAlpha = alpha < UInt32(UInt8.max)
        let value = includesAlpha ? (rgbValue << 8) | alpha : rgbValue
        let digits = String(value, radix: 16, uppercase: true)
        let digitCount = includesAlpha ? 8 : 6
        return "#" + String(repeating: "0", count: digitCount - digits.utf8.count) + digits
    }

    static func packed(_ rgb: SIMD3<Double>) -> UInt32 { (byte(rgb.x) << 16) | (byte(rgb.y) << 8) | byte(rgb.z) }

    private static func byte(_ component: Double) -> UInt32 { UInt32((component * byteScale).rounded()) }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

private func unitInterval(_ value: Double) -> Double { min(max(value, 0), 1) }

extension CGColor {
    fileprivate func respectingOpacity(_ supportsOpacity: Bool) -> CGColor {
        supportsOpacity || alpha == 1 ? self : copy(alpha: 1) ?? self
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

public struct StagedColorPicker: View {
    // --- [SELECTION]

    public enum Selection: Sendable {
        case color(Binding<CGColor>)
        case inherited(Binding<CGColor?>, defaultColor: CGColor)
    }

    public struct Swatch: Sendable {
        fileprivate let title: Text
        fileprivate let color: CGColor

        public init(title: Text, color: CGColor) {
            self.title = title
            self.color = color
        }
    }

    fileprivate struct Source: Equatable {
        enum Value: Equatable {
            case color(CGColor)
            case inherited(CGColor?, defaultColor: CGColor)

            var colors: (selection: CGColor?, fallback: CGColor) {
                switch self {
                    case .color(let color): (color, color)
                    case .inherited(let color, let defaultColor): (color, defaultColor)
                }
            }
        }

        let id: AnyHashable
        let value: Value
        let supportsOpacity: Bool
    }

    // --- [DRAFT]

    fileprivate struct HSB: Equatable {
        let space: NSColorSpace
        var hue: Double
        var saturation: Double
        var brightness: Double

        init?(_ color: CGColor, preservingHue hue: Double) {
            guard let native = NSColor(cgColor: color) else { return nil }
            let sdr = native.standardDynamicRange
            let profile = sdr.type == .componentBased ? sdr.colorSpace : nil
            let workingSpace: NSColorSpace
            let rgb: NSColor?
            if let profile, profile != .deviceRGB, profile.colorSpaceModel == .rgb,
                let space = profile.cgColorSpace, space.supportsOutput, !CGColorSpaceUsesITUR_2100TF(space)
            {
                workingSpace = profile
                rgb =
                    CGColorSpaceUsesExtendedRange(space)
                    ? NSColorSpace(cgColorSpace: CGColorSpaceCreateCopyWithStandardRange(space)).flatMap { sdr.usingColorSpace($0) }
                    : sdr
            } else {
                workingSpace = .sRGB
                rgb = sdr.usingColorSpace(.sRGB)
            }
            guard let rgb else { return nil }
            let saturation = Double(rgb.saturationComponent)
            let brightness = Double(rgb.brightnessComponent)
            let selectedHue = saturation == 0 || brightness == 0 ? hue : Double(rgb.hueComponent)
            guard saturation.isFinite, brightness.isFinite, selectedHue.isFinite else { return nil }
            space = workingSpace
            self.saturation = unitInterval(saturation)
            self.brightness = unitInterval(brightness)
            self.hue = unitInterval(selectedHue)
        }

        func color(alpha: CGFloat, saturation: Double? = nil, brightness: Double? = nil) -> NSColor {
            NSColor(colorSpace: space, hue: hue, saturation: saturation ?? self.saturation, brightness: brightness ?? self.brightness, alpha: alpha)
        }

        func selecting(_ position: CGPoint) -> Self {
            var channels = self
            channels.saturation = Double(position.x)
            channels.brightness = Double(position.y)
            return channels
        }

        func changesColor(from original: Self) -> Bool {
            brightness != original.brightness
                || (brightness != 0 && (saturation != original.saturation || (saturation != 0 && hue != original.hue)))
        }
    }

    @MainActor @Observable fileprivate final class Draft: Identifiable {
        let source: Source
        private(set) var selection: CGColor?
        private(set) var channels: HSB?
        private(set) var hexEdit: (text: String, valid: Bool)?

        init(source: Source) {
            self.source = source
            selection = source.value.colors.selection
            channels = HSB(color, preservingHue: 0)
        }

        var supportsOpacity: Bool { source.supportsOpacity }
        var color: CGColor { (selection ?? source.value.colors.fallback).respectingOpacity(supportsOpacity) }
        var hasInvalidHex: Bool { hexEdit?.valid == false }

        func setHex(_ text: String) {
            let decoded = SRGB.parse(text, supportsOpacity: supportsOpacity)
            if let (rgb, alpha) = decoded {
                let current = color
                if SRGB.packed(rgb) != SRGB.components(of: current).map(SRGB.packed) {
                    setColor(SRGB.color(rgb, alpha: alpha ?? current.alpha))
                } else if let alpha {
                    opacity = Double(alpha)
                }
            }
            hexEdit = (text, decoded != nil)
        }

        func channel(_ path: WritableKeyPath<HSB, Double>) -> Binding<Double> {
            Binding {
                self.channels?[keyPath: path] ?? 0
            } set: { value in
                guard value.isFinite else { return }
                self.editChannels { $0[keyPath: path] = unitInterval(value) }
            }
        }

        func editChannels(_ edit: (inout HSB) -> Void) {
            guard let channels else { return }
            var updated = channels
            edit(&updated)
            guard updated != channels else { return }
            self.channels = updated
            let current = color
            guard updated.changesColor(from: channels) else { return }
            let edited = updated.color(alpha: current.alpha).cgColor
            guard edited != current else { return }
            selection = edited
            hexEdit = nil
        }

        func channel(_ path: WritableKeyPath<SIMD3<Double>, Double>, displaying rgb: SIMD3<Double>) -> Binding<Double> {
            Binding {
                rgb[keyPath: path] * SRGB.byteScale
            } set: { value in
                let current = self.color
                guard value.isFinite, var rgb = SRGB.components(of: current) else { return }
                let adjusted = unitInterval(value / SRGB.byteScale)
                guard rgb[keyPath: path] != adjusted else { return }
                rgb[keyPath: path] = adjusted
                self.setColor(SRGB.color(rgb, alpha: current.alpha))
            }
        }

        var opacity: Double {
            get { Double(color.alpha) }
            set {
                guard newValue.isFinite else { return }
                let alpha = CGFloat(unitInterval(newValue))
                let current = color
                guard alpha != current.alpha, let edited = current.copy(alpha: alpha) else { return }
                selection = edited
                hexEdit = nil
            }
        }

        func setColor(_ color: CGColor?) {
            selection = color?.respectingOpacity(supportsOpacity)
            channels = HSB(self.color, preservingHue: channels?.hue ?? 0)
            hexEdit = nil
        }
    }

    // --- [PRESENTATION]

    private let title: Text
    private let selection: Selection
    private let swatches: [Swatch]
    private let supportsOpacity: Bool

    private let sourceID: () -> AnyHashable
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.layoutDirection) private var layoutDirection
    @State private var draft: Draft?
    @State private var isSampling = false
    @GestureState private var planeSample: CGPoint?
    @FocusState private var planeFocused: Bool

    public init<ID: Hashable>(
        _ title: Text,
        selection: Selection,
        sourceID: @escaping () -> ID,
        swatches: [Swatch] = [],
        supportsOpacity: Bool = true,
    ) {
        self.title = title
        self.selection = selection
        self.sourceID = { AnyHashable(sourceID()) }
        self.swatches = swatches.lazy.map { swatch in
            Swatch(title: swatch.title, color: swatch.color.respectingOpacity(supportsOpacity))
        }.uniqued(on: \.color)
        self.supportsOpacity = supportsOpacity
    }

    public var body: some View {
        let source = source
        let current = source.value.colors
        let color = (current.selection ?? current.fallback).respectingOpacity(supportsOpacity)
        let defaultLabel = Text("Default", bundle: .module)
        let value = current.selection == nil ? defaultLabel : Text("\(accessibilityName: Color(cgColor: color))")
        return Button {
            if draft == nil { draft = Draft(source: self.source) }
        } label: {
            HStack(spacing: 6) {
                colorTile(color)
                    .frame(width: 24, height: 15)
                if current.selection == nil {
                    defaultLabel
                } else if let hex = SRGB.format(SRGB.components(of: color), alpha: color.alpha) {
                    Text(verbatim: hex)
                        .monospacedDigit()
                } else {
                    title
                }
            }
        }
        .accessibilityLabel(title)
        .accessibilityValue(value)
        .popover(item: presentation) { opened in editor(opened) }
        .onChange(of: source) { _, current in
            if let draft, draft.source != current { self.draft = nil }
        }
        .onDisappear { draft = nil }
    }

    private var source: Source {
        let value: Source.Value =
            switch selection {
                case .color(let binding): .color(binding.wrappedValue)
                case .inherited(let binding, let defaultColor): .inherited(binding.wrappedValue, defaultColor: defaultColor)
            }
        return Source(id: sourceID(), value: value, supportsOpacity: supportsOpacity)
    }

    private var presentation: Binding<Draft?> {
        let opened = draft
        return Binding(
            get: { draft?.source == source ? draft : nil },
            set: { value in
                if value == nil, draft === opened { draft = nil }
            },
        )
    }

    private func apply(_ opened: Draft) {
        guard draft === opened, !opened.hasInvalidHex, !isSampling, planeSample == nil else { return }
        draft = nil
        guard opened.selection != opened.source.value.colors.selection, opened.source == source else { return }
        switch selection {
            case .color(let binding):
                if let color = opened.selection { binding.wrappedValue = color }
            case .inherited(let binding, _): binding.wrappedValue = opened.selection
        }
    }

    private func sample(into opened: Draft) {
        guard draft === opened, opened.source == source, !isSampling else { return }
        isSampling = true
        NSColorSampler().show { [weak opened] color in
            MainActor.assumeIsolated {
                isSampling = false
                if let opened, draft === opened, opened.source == source, let color { opened.setColor(color.cgColor) }
            }
        }
    }

    // --- [EDITOR]

    private func editor(_ draft: Draft) -> some View {
        @Bindable var current = draft
        let sampleLabel = LocalizedStringResource("Sample Screen Color", bundle: .module)
        let color = current.color
        let preview: CGColor? = current.channels.flatMap { channels in
            guard let planeSample else { return nil }
            let edited = channels.selecting(planeSample)
            return edited.changesColor(from: channels) ? edited.color(alpha: color.alpha).cgColor : nil
        }
        let displayed = preview ?? color
        let rgb = SRGB.components(of: displayed)
        let displayHex = SRGB.format(rgb, alpha: displayed.alpha) ?? ""
        let hex = Binding {
            if preview != nil, !current.hasInvalidHex { displayHex } else { current.hexEdit?.text ?? displayHex }
        } set: { text in
            current.setHex(text)
        }
        return VStack(alignment: .leading, spacing: 10) {
            colorTile(displayed)
                .frame(height: 38)
                .accessibilityHidden(true)
            HStack {
                TextField(
                    text: hex,
                    prompt: Text(verbatim: current.supportsOpacity ? "#RRGGBBAA" : "#RRGGBB"),
                    label: { Text("Hex Color", bundle: .module) },
                )
                .font(.system(.body, design: .monospaced))
                .autocorrectionDisabled()
                .writingToolsBehavior(.disabled)
                .submitScope()
                Button(sampleLabel, systemImage: "eyedropper") {
                    sample(into: current)
                }
                .labelStyle(.iconOnly)
                .help(Text(sampleLabel))
                .disabled(isSampling)
            }
            if current.hasInvalidHex {
                let message =
                    current.supportsOpacity
                    ? Text("Enter six or eight hexadecimal digits.", bundle: .module)
                    : Text("Enter six hexadecimal digits.", bundle: .module)
                message
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .accessibilityAddTraits(.updatesFrequently)
            }

            if let channels = current.channels {
                colorPlane(in: current, channels: channels)
                channel(Text("Hue", bundle: .module), value: current.channel(\.hue))
            }
            if let rgb { rgbInputs(in: current, displaying: rgb) }
            if current.supportsOpacity {
                channel(Text("Opacity", bundle: .module), value: $current.opacity)
            }

            if !swatches.isEmpty {
                FlowLayout(spacing: 5) {
                    ForEach(swatches, id: \.color) { swatch in
                        let color = swatch.color
                        let matches = current.selection == color
                        Button {
                            current.setColor(color)
                        } label: {
                            colorTile(color, selected: matches)
                                .frame(width: 25, height: 25)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(swatch.title)
                        .accessibilityAddTraits(matches ? .isSelected : [])
                        .help(swatch.title)
                    }
                }
            }

            Divider()
            HStack {
                if case .inherited = current.source.value {
                    Button(LocalizedStringResource("Use Default", bundle: .module)) {
                        current.setColor(nil)
                    }
                    .disabled(current.selection == nil && !current.hasInvalidHex)
                }
                Spacer(minLength: 10)
                Button(LocalizedStringResource("Cancel", bundle: .module), role: .cancel) {
                    if self.draft === current { self.draft = nil }
                }
                .keyboardShortcut(.cancelAction)
                Button(LocalizedStringResource("Apply", bundle: .module)) {
                    apply(current)
                }
                .keyboardShortcut(.defaultAction)
                .disabled(current.hasInvalidHex || isSampling || planeSample != nil)
            }
        }
        .padding()
        .frame(minWidth: 270)
    }

    private func colorPlane(in current: Draft, channels: HSB) -> some View {
        let saturationLabel = Text("Saturation", bundle: .module)
        let brightnessLabel = Text("Brightness", bundle: .module)
        let saturation = current.channel(\.saturation)
        let brightness = current.channel(\.brightness)
        let step = 0.01
        let percent = FloatingPointFormatStyle<Double>.Percent().precision(.fractionLength(0))
        let mirrored = layoutDirection == .rightToLeft
        let hue = Color(nsColor: channels.color(alpha: 1, saturation: 1, brightness: 1))
        let fill = LinearGradient.linearGradient(
            Gradient(colors: [.white, hue]).colorSpace(.device),
            startPoint: mirrored ? .trailing : .leading,
            endPoint: mirrored ? .leading : .trailing,
        )
        let shade = LinearGradient(colors: [.black.opacity(0), .black], startPoint: .top, endPoint: .bottom)
        let shape = RoundedRectangle(cornerRadius: 4)
        let displayed = planeSample ?? CGPoint(x: channels.saturation, y: channels.brightness)
        let x = mirrored ? 1 - displayed.x : displayed.x
        let y = 1 - displayed.y
        let nudge: (Binding<Double>, Double) -> KeyPress.Result = { channel, count in
            guard planeSample == nil else { return .ignored }
            channel.wrappedValue = unitInterval(channel.wrappedValue.addingProduct(step, count))
            return .handled
        }

        return VStack {
            GeometryReader { geometry in
                let size = geometry.size
                let position: (DragGesture.Value) -> CGPoint? = { sample in
                    guard size.width.isFinite, size.height.isFinite, size.width > 0, size.height > 0,
                        sample.location.x.isFinite, sample.location.y.isFinite
                    else { return nil }
                    let horizontal = Double(sample.location.x / size.width)
                    let vertical = Double(sample.location.y / size.height)
                    return CGPoint(x: unitInterval(mirrored ? 1 - horizontal : horizontal), y: unitInterval(1 - vertical))
                }
                Rectangle().fill(fill)
                    .overlay { shade }
                    .clipShape(shape)
                    .overlay { shape.strokeBorder(.primary.opacity(0.45)) }
                    .overlay {
                        Circle().strokeBorder(.white, lineWidth: 2)
                            .padding(1)
                            .overlay { Circle().strokeBorder(.black) }
                            .frame(width: 14, height: 14)
                            .position(x: size.width * x, y: size.height * y)
                            .allowsHitTesting(false)
                    }
                    .contentShape([.interaction, .focusEffect], Rectangle())
                    .gesture(
                        DragGesture(minimumDistance: 0)
                            .updating($planeSample) { event, sample, _ in sample = position(event) }
                            .onEnded { event in
                                guard isEnabled, draft === current, current.source == source, let next = position(event) else { return }
                                planeFocused = true
                                current.editChannels { channels in channels = channels.selecting(next) }
                            },
                        isEnabled: isEnabled,
                    )
            }
            .environment(\.layoutDirection, .leftToRight)
            .frame(height: 112)
            .focusable(isEnabled, interactions: .edit)
            .focused($planeFocused)
            .onNumericAdjustment(along: .horizontal, layoutDirection: layoutDirection) { nudge(saturation, $0) }
            .onNumericAdjustment(along: .vertical, layoutDirection: layoutDirection) { nudge(brightness, $0) }
            .accessibilityRepresentation {
                Slider(value: saturation, in: 0...1, step: step) {
                    saturationLabel
                } currentValueLabel: {
                    Text(saturation.wrappedValue, format: percent)
                }
                .accessibilityNumericAdjustment { _ = nudge(saturation, $0) }
                Slider(value: brightness, in: 0...1, step: step) {
                    brightnessLabel
                } currentValueLabel: {
                    Text(brightness.wrappedValue, format: percent)
                }
                .accessibilityNumericAdjustment { _ = nudge(brightness, $0) }
            }

            HStack {
                LabeledContent {
                    percentageField(saturationLabel, value: saturation)
                } label: {
                    saturationLabel
                }
                LabeledContent {
                    percentageField(brightnessLabel, value: brightness)
                } label: {
                    brightnessLabel
                }
            }
        }
    }

    private func colorTile(_ color: CGColor, selected: Bool = false) -> some View {
        let shape = RoundedRectangle(cornerRadius: 4)
        return shape.fill(Color(cgColor: color))
            .background(.background, in: shape)
            .overlay { shape.strokeBorder(.primary.opacity(0.45)) }
            .overlay {
                if selected {
                    shape.strokeBorder(.tint, lineWidth: 3)
                    Image(systemName: "checkmark")
                        .font(.caption.weight(.semibold))
                        .padding(3)
                        .background(.background, in: Circle())
                        .accessibilityHidden(true)
                }
            }
            .contentShape([.interaction, .focusEffect], shape)
    }

    private func rgbInputs(in current: Draft, displaying rgb: SIMD3<Double>) -> some View {
        let channels: [(path: WritableKeyPath<SIMD3<Double>, Double>, label: Text)] = [
            (\.x, Text("Red", bundle: .module)),
            (\.y, Text("Green", bundle: .module)),
            (\.z, Text("Blue", bundle: .module)),
        ]
        return LabeledContent {
            HStack {
                ForEach(channels, id: \.path) { path, label in
                    VStack(alignment: .leading, spacing: 2) {
                        label.font(.caption).accessibilityHidden(true)
                        TextField(value: current.channel(path, displaying: rgb), format: .number.precision(.fractionLength(0...2))) { label }
                            .labelsHidden()
                    }
                }
            }
            .monospacedDigit()
            .submitScope()
        } label: {
            Text(verbatim: "sRGB")
        }
    }

    private func channel(_ label: Text, value: Binding<Double>) -> some View {
        HStack {
            Slider(value: value) { label }
            percentageField(label, value: value)
        }
    }

    private func percentageField(_ label: Text, value: Binding<Double>) -> some View {
        TextField(value: value, format: .percent.precision(.fractionLength(0))) { label }
            .labelsHidden()
            .monospacedDigit()
            .multilineTextAlignment(.trailing)
            .frame(idealWidth: 56, maxWidth: 72)
            .submitScope()
    }
}
