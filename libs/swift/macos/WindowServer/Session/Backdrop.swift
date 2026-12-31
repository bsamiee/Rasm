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

        func describes(_ filter: CAFilter) -> Bool {
            filter.type == type && values.allSatisfy { key, value in layerFilterNumber(filter, for: key) == value }
                && (type != ca_filter_variable_blur() || layerFilterHasMask(filter))
        }

        func filter(reusing current: CAFilter?, refitting: Bool, mask: () -> CGImage?) -> CAFilter? {
            let isMasked = type == ca_filter_variable_blur()
            let reusable = current.flatMap { current in !(refitting && isMasked) && describes(current) ? current : nil }
            return reusable ?? makeLayerFilter(type, numbers: values, mask: isMasked ? mask() : nil)
        }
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
        let valid = size.width > 0 && size.height > 0 && [size.width, size.height, fade.top, fade.bottom, fade.leading, fade.trailing].allSatisfy(\.isFinite)
        let count = max(2, maskSamples)
        let components = SIMD4<UInt8>.scalarCount
        let (stride, wide) = count.multipliedReportingOverflow(by: components)
        let (length, large) = count.multipliedReportingOverflow(by: stride)
        let byteCount = valid && !wide && !large ? length : nil
        return byteCount.flatMap { length in
            let (left, right) = isMirrored ? (fade.trailing, fade.leading) : (fade.leading, fade.trailing)
            let columns = strengths(over: size.width, near: left, far: right)
            var bytes = Data(capacity: length)
            strengths(over: size.height, near: fade.top, far: fade.bottom).forEach { row in
                columns.forEach { column in
                    let level = UInt8((row * column * Double(UInt8.max)).rounded())
                    bytes.append(contentsOf: repeatElement(level, count: components))
                }
            }
            return CGDataProvider(data: bytes as CFData).flatMap { provider in
                unsafe CGImage(
                    width: count, height: count, bitsPerComponent: UInt8.bitWidth, bitsPerPixel: UInt8.bitWidth * components, bytesPerRow: stride,
                    space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue), provider: provider, decode: nil, shouldInterpolate: true,
                    intent: .defaultIntent)
            }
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

    public func makeNSView(context: Context) -> BackdropView {
        let view = BackdropView(backdrop)
        updateNSView(view, context: context)
        return view
    }

    public func updateNSView(_ view: BackdropView, context: Context) {
        let environment = context.environment
        view.userInterfaceLayoutDirection = environment.layoutDirection == .rightToLeft ? .rightToLeft : .leftToRight
        view.backdrop = backdrop
        view.requiresSystemEffect = environment.accessibilityReduceTransparency || environment.colorSchemeContrast == .increased
    }

    public static func dismantleNSView(_ view: BackdropView, coordinator _: ()) { view.withdraw() }
}

public final class BackdropView: NSVisualEffectView {
    private struct Installation {
        let layer: CABackdropLayer
        private let original: (filters: [Any]?, scale: Double)
        private let installed: (filters: [CAFilter], scale: Double)

        private var ownsFilters: Bool { (layer.filters as? [CAFilter])?.elementsEqual(installed.filters, by: { shown, own in shown === own }) == true }

        private var ownsScale: Bool { layer.scale == installed.scale }

        init?(layer: CABackdropLayer, replacing previous: Self?, backdrop: Backdrop, size: CGSize, mirrored: Bool, refitting: Bool) {
            let current = previous.flatMap { $0.layer === layer ? $0 : nil }
            let filters = current?.ownsFilters == true ? current?.original.filters : layer.filters
            let scale = current.flatMap { $0.ownsScale ? $0.original.scale : nil } ?? layer.scale
            let applied = CATransaction.withoutActions { layer.sample(backdrop, in: size, isMirrored: mirrored, isRefitted: refitting || current == nil) }
            switch applied {
            case let applied?: (self.layer, original, installed) = (layer, (filters, scale), (applied, layer.scale))
            case nil: return nil
            }
        }

        func restore() {
            CATransaction.withoutActions { (layer.filters, layer.scale) = (ownsFilters ? original.filters : layer.filters, ownsScale ? original.scale : layer.scale) }
        }
    }

    public var backdrop: Backdrop { didSet { refit(when: backdrop != oldValue) } }
    fileprivate var requiresSystemEffect = false { didSet { refit(when: requiresSystemEffect != oldValue) } }
    private var accessibility: NotificationCenter.ObservationToken?
    private var installation: Installation?
    private weak var fadeMask: NSImage?
    private var fittedSize: CGSize?

    public init(_ backdrop: Backdrop = Backdrop()) {
        self.backdrop = backdrop
        super.init(frame: .zero)
        (material, state) = (.menu, .active)
        blendingMode = backdrop.blending
    }

    public required init?(coder _: NSCoder) { nil }

    isolated deinit { withdraw() }

    public override var userInterfaceLayoutDirection: NSUserInterfaceLayoutDirection { didSet { refit(when: userInterfaceLayoutDirection != oldValue) } }

    public override func layout() {
        super.layout()
        fit()
    }

    public override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        withdraw()
        let workspace = NSWorkspace.shared
        accessibility = unsafe window.map { _ in
            workspace.notificationCenter.addObserver(of: workspace, for: .accessibilityDisplayOptionsDidChange) { [weak self] _ in
                self?.fittedSize = nil
                self?.fit()
            }
        }
        fit()
    }

    public override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        fittedSize = nil
        fit()
    }

    fileprivate func withdraw() {
        accessibility = nil
        installation.take()?.restore()
        fittedSize = nil
        show(fade: nil)
    }

    private func show(fade: NSImage?) {
        maskImage = maskImage == nil || maskImage === fadeMask ? fade : maskImage
        fadeMask = fade.flatMap { fade in maskImage === fade ? fade : nil }
    }

    private func refit(when changed: Bool) {
        fittedSize = changed ? nil : fittedSize
        needsLayout = needsLayout || changed
    }

    private func fit() {
        let workspace = NSWorkspace.shared
        let custom = accessibility != nil && !requiresSystemEffect && !workspace.accessibilityDisplayShouldReduceTransparency && !workspace.accessibilityDisplayShouldIncreaseContrast
        let mirrored = userInterfaceLayoutDirection == .rightToLeft
        let refitting = fittedSize != bounds.size
        fittedSize = custom ? bounds.size : nil
        blendingMode = backdrop.blending
        let base = custom && OverlaySurface.capabilities.contains(.backdrop) ? layer : nil
        let target = base?.backdrop(excluding: Set(subviews.compactMap { $0.layer.map(ObjectIdentifier.init) }))
        let next = target.flatMap { target in
            Installation(layer: target, replacing: installation, backdrop: backdrop, size: bounds.size, mirrored: mirrored, refitting: refitting)
        }
        (installation?.layer === next?.layer ? nil : installation)?.restore()
        installation = next
        let fades = next == nil && custom && backdrop.fades
        let isFitted = !refitting && fadeMask != nil
        show(fade: fades && !isFitted ? backdrop.mask(in: bounds.size, isMirrored: mirrored).map { mask in NSImage(cgImage: mask, size: bounds.size) } : fades ? fadeMask : nil)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension CALayer {
    fileprivate func backdrop(excluding children: Set<ObjectIdentifier>) -> CABackdropLayer? {
        children.contains(ObjectIdentifier(self)) ? nil : (self as? CABackdropLayer) ?? sublayers?.firstNonNil { $0.backdrop(excluding: children) }
    }
}

extension CABackdropLayer {
    func sample(_ backdrop: Backdrop, in size: CGSize, isMirrored: Bool = false, isRefitted: Bool = false) -> [CAFilter]? {
        let scale = backdrop.captureScale
        let valid = [backdrop.blurRadius, backdrop.saturation, backdrop.brightness, scale].allSatisfy(\.isFinite) && scale > 0
        let current = (filters ?? []).compactMap { $0 as? CAFilter }
        let (shown, normalizing) = current.partitioned { [type = ca_filter_sdr_normalize()] in $0.type == type }
        let stages = valid ? backdrop.stages : []
        let next = stages.compactMap { stage in
            stage.filter(reusing: shown.first { $0.type == stage.type }, refitting: isRefitted) { backdrop.mask(in: size, isMirrored: isMirrored) }
        }
        let chain = valid && next.count == stages.count ? normalizing + next : nil
        (filters, self.scale) = (chain ?? filters, chain == nil ? self.scale : scale)
        return chain
    }
}
