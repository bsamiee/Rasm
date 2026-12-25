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

    private static let maskSamples = 128

    fileprivate var fades: Bool { fade != EdgeInsets() }

    var captureScale: Double { blurRadius > 8 ? max(0.125, 4 / blurRadius) : 1 }

    var stages: [Stage] {
        [
            Stage(type: "colorSaturate", values: ["inputAmount": NSNumber(value: saturation)]),
            Stage(type: fades ? "variableBlur" : "gaussianBlur", values: ["inputRadius": NSNumber(value: blurRadius), "inputNormalizeEdges": true]),
            Stage(type: "colorBrightness", values: ["inputAmount": NSNumber(value: brightness)])
        ]
    }

    func mask(in size: CGSize, isMirrored: Bool = false) -> CGImage? {
        let (left, right) = isMirrored ? (fade.trailing, fade.leading) : (fade.leading, fade.trailing)
        let columns = Self.strengths(over: size.width, near: left, far: right)
        let rows = Self.strengths(over: size.height, near: fade.top, far: fade.bottom)
        let line = { (row: Double) -> [UInt8] in columns.flatMap { column in [UInt8](repeating: UInt8((row * column * 255).rounded()), count: 4) } }
        return CGDataProvider(data: Data(rows.flatMap(line)) as CFData).flatMap { provider in
            unsafe CGImage(
                width: columns.count, height: rows.count, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: columns.count * 4, space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue), provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent)
        }
    }

    private static func strengths(over length: Double, near: Double, far: Double) -> [Double] {
        let rise = { (distance: Double, fade: Double) -> Double in fade > 0 ? min(1, distance / fade) : 1 }
        return (0..<maskSamples).map { sample in
            let place = Double(sample) / Double(maskSamples - 1) * length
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
    public var backdrop: Backdrop {
        didSet {
            switch backdrop == oldValue {
            case true: ()
            case false: adjustLater()
            }
        }
    }
    private var fittedSize: CGSize?

    public init(_ backdrop: Backdrop = Backdrop()) {
        self.backdrop = backdrop
        super.init(frame: .zero)
        (material, state) = (.menu, .active)
        blendingMode = backdrop.blending
    }

    public required init?(coder _: NSCoder) { nil }

    public override var userInterfaceLayoutDirection: NSUserInterfaceLayoutDirection {
        didSet {
            switch userInterfaceLayoutDirection == oldValue {
            case true: ()
            case false: adjustLater()
            }
        }
    }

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

    private func adjustLater() {
        Task { [weak self] in
            self?.fittedSize = nil
            self?.fit()
        }
    }

    private func fit() {
        let (isMirrored, isRefitted) = (userInterfaceLayoutDirection == .rightToLeft, fittedSize != bounds.size)
        fittedSize = bounds.size
        layer?.show(backdrop, isMirrored: isMirrored, isRefitted: isRefitted)
        switch isRefitted {
        case true:
            blendingMode = backdrop.blending
            maskImage =
                backdrop.fades && !OverlaySurface.capabilities.contains(.backdrop)
                ? backdrop.mask(in: bounds.size, isMirrored: isMirrored).map { mask in NSImage(cgImage: mask, size: bounds.size) } : nil
        case false: ()
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension CALayer {
    func show(_ backdrop: Backdrop, isMirrored: Bool = false, isRefitted: Bool = false) {
        CATransaction.withoutActions { backdrops.first?.sample(backdrop, in: bounds.size, isMirrored: isMirrored, isRefitted: isRefitted) }
    }
}

extension CABackdropLayer {
    fileprivate func sample(_ backdrop: Backdrop, in size: CGSize, isMirrored: Bool, isRefitted: Bool) {
        let current = (filters ?? []).compactMap { filter in filter as? CAFilter }
        let normalizing = current.filter { filter in filter.type == "sdrNormalize" }
        let (shown, stages) = (current.dropFirst(normalizing.count), backdrop.stages)
        let isShown = !(isRefitted && backdrop.fades) && shown.count == stages.count && zip(shown, stages).allSatisfy { filter, stage in stage.describes(filter) }
        switch isShown {
        case true: ()
        case false:
            let next = stages.compactMap(\.filter)
            next.first { filter in filter.type == "variableBlur" }?.setValue(backdrop.mask(in: size, isMirrored: isMirrored), forKey: "inputMaskImage")
            filters = normalizing + next
        }
        scale = backdrop.captureScale
        superlayer?.sublayers?.filter { layer in layer !== self }.forEach { layer in layer.isHidden = true }
    }
}
