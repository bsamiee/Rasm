internal import Algorithms
public import AppKit
internal import Foundation
internal import MacOSSPI
internal import MemberwiseInit
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct Backdrop: Equatable, Sendable {
    struct Stage: Equatable {
        let type: String
        let values: [String: NSNumber]

        var filter: CAFilter? {
            let filter = CAFilter(type: type)
            filter?.setValuesForKeys(values)
            return filter
        }

        func describes(_ filter: CAFilter) -> Bool { filter.type == type && values.allSatisfy { key, value in filter.value(forKey: key) as? NSNumber == value } }
    }

    public var blurRadius: Double = 30
    public var saturation: Double = 1
    public var brightness: Double = 0
    public var fade: EdgeInsets = EdgeInsets()
    public var blending: NSVisualEffectView.BlendingMode = .behindWindow

    public var maskSamples: Int = 128
    public var minimumCaptureScale: Double = 0.125
    public var sampledBlurRadius: Double = 4

    fileprivate var fades: Bool { fade != EdgeInsets() }

    var captureScale: Double { sampledBlurRadius > 0 && blurRadius > 2 * sampledBlurRadius ? min(1, max(minimumCaptureScale, sampledBlurRadius / blurRadius)) : 1 }

    var stages: [Stage] {
        let amount = ca_filter_input_amount()
        return [
            Stage(type: ca_filter_color_saturate(), values: [amount: NSNumber(value: saturation)]),
            Stage(type: fades ? ca_filter_variable_blur() : ca_filter_gaussian_blur(), values: [ca_filter_input_radius(): NSNumber(value: blurRadius), ca_filter_input_normalize_edges(): true]),
            Stage(type: ca_filter_color_brightness(), values: [amount: NSNumber(value: brightness)])
        ]
    }

    func mask(in size: CGSize, isMirrored: Bool = false) -> CGImage? {
        let (left, right) = isMirrored ? (fade.trailing, fade.leading) : (fade.leading, fade.trailing)
        let columns = strengths(over: size.width, near: left, far: right)
        let rows = strengths(over: size.height, near: fade.top, far: fade.bottom)
        let components = SIMD4<UInt8>.scalarCount
        let pixels = product(rows, columns).lazy.map { row, column -> Repeated<UInt8> in
            let intensity: Double = row * column * Double(UInt8.max)
            return repeatElement(UInt8(intensity.rounded()), count: components)
        }
        let bytes = Data(pixels.joined())
        return CGDataProvider(data: bytes as CFData).flatMap { provider in
            unsafe CGImage(
                width: columns.count, height: rows.count, bitsPerComponent: UInt8.bitWidth, bitsPerPixel: UInt8.bitWidth * components, bytesPerRow: columns.count * components,
                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue), provider: provider, decode: nil, shouldInterpolate: true,
                intent: .defaultIntent)
        }
    }

    private func strengths(over length: Double, near: Double, far: Double) -> [Double] {
        let rise = { (distance: Double, fade: Double) -> Double in fade > 0 ? min(1, distance / fade) : 1 }
        let last = max(2, maskSamples) - 1
        return (0...last).map { sample in
            let place = Double(sample) / Double(last) * length
            let strength = rise(place, near) * rise(length - place, far)
            return strength * strength * strength
        }
    }
}

public struct BackdropMaterial: NSViewRepresentable {
    private let backdrop: Backdrop

    public init(_ backdrop: Backdrop = Backdrop()) { self.backdrop = backdrop }

    public func makeNSView(context _: Context) -> BackdropView { BackdropView(backdrop) }

    public func updateNSView(_ view: BackdropView, context: Context) {
        view.userInterfaceLayoutDirection = context.environment.layoutDirection == .rightToLeft ? .rightToLeft : .leftToRight
        view.backdrop = backdrop
    }
}

public final class BackdropView: NSVisualEffectView {
    public var backdrop: Backdrop { didSet { refit(when: backdrop != oldValue) } }
    private var fittedSize: CGSize?

    public init(_ backdrop: Backdrop = Backdrop()) {
        self.backdrop = backdrop
        super.init(frame: .zero)
        (material, state) = (.menu, .active)
        blendingMode = backdrop.blending
    }

    public required init?(coder _: NSCoder) { nil }

    public override var userInterfaceLayoutDirection: NSUserInterfaceLayoutDirection { didSet { refit(when: userInterfaceLayoutDirection != oldValue) } }

    public override func layout() {
        super.layout()
        fit()
    }

    public override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        fit()
    }

    public override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        fit()
    }

    private func refit(when changed: Bool) {
        switch changed {
        case true: (fittedSize, needsLayout) = (nil, true)
        case false: ()
        }
    }

    private func fit() {
        let (isMirrored, isRefitted) = (userInterfaceLayoutDirection == .rightToLeft, fittedSize != bounds.size)
        fittedSize = bounds.size
        switch isRefitted {
        case true: blendingMode = backdrop.blending
        case false: ()
        }
        let usesBackdrop = layer?.show(backdrop, isMirrored: isMirrored, isRefitted: isRefitted) == true
        switch (backdrop.fades && !usesBackdrop, isRefitted || maskImage == nil) {
        case (true, true): maskImage = backdrop.mask(in: bounds.size, isMirrored: isMirrored).map { mask in NSImage(cgImage: mask, size: bounds.size) }
        case (true, false): ()
        case (false, _): maskImage = nil
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension CALayer {
    func show(_ backdrop: Backdrop, isMirrored: Bool = false, isRefitted: Bool = false) -> Bool {
        CATransaction.withoutActions { backdrops.first?.sample(backdrop, in: bounds.size, isMirrored: isMirrored, isRefitted: isRefitted) == true }
    }
}

extension CABackdropLayer {
    fileprivate func sample(_ backdrop: Backdrop, in size: CGSize, isMirrored: Bool, isRefitted: Bool) -> Bool {
        let current = (filters ?? []).compactMap { filter in filter as? CAFilter }
        let (shown, normalizing) = current.partitioned { [type = ca_filter_sdr_normalize()] in $0.type == type }
        let stages = backdrop.stages
        let isShown = !(isRefitted && backdrop.fades) && shown.count == stages.count && zip(shown, stages).allSatisfy { filter, stage in stage.describes(filter) }
        switch isShown {
        case true: ()
        case false:
            let next = stages.compactMap(\.filter)
            let mask = backdrop.fades ? backdrop.mask(in: size, isMirrored: isMirrored) : nil
            switch (next.count, mask) {
            case (stages.count, let mask?): next.first { [type = ca_filter_variable_blur()] filter in filter.type == type }?.setValue(mask, forKey: ca_filter_input_mask_image())
            case (stages.count, nil) where !backdrop.fades: ()
            default: return false
            }
            filters = normalizing + next
        }
        scale = backdrop.captureScale
        superlayer?.sublayers?.filter { layer in layer !== self }.forEach { layer in layer.isHidden = true }
        return true
    }
}
