internal import Algorithms
public import AppKit
public import Desktop
internal import Foundation
internal import Imaging
internal import Interface
internal import MacOSSPI
internal import MemberwiseInit
public import QuartzCore
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct BackdropConfiguration: Equatable, Sendable {
    public var blurRadius: Double = 30
    public var saturation: Double = 1
    public var brightness: Double = 0
    public var fade: EdgeInsets = EdgeInsets()
    public var material: NSVisualEffectView.Material = .menu
    public var state: NSVisualEffectView.State = .active
    public var blending: NSVisualEffectView.BlendingMode = .behindWindow
    public var maskSamples: Int = 128
    public var maskRows: Int? = nil
    public var fadeExponent: Double = 3
    public var minimumCaptureScale: Double = 0.125
    public var sampledBlurRadius: Double = 4

    var captureScale: Double { sampledBlurRadius > 0 && blurRadius > 2 * sampledBlurRadius ? min(1, max(minimumCaptureScale, sampledBlurRadius / blurRadius)) : 1 }

    fileprivate var fades: Bool { fade != EdgeInsets() }

    func mask(in size: CGSize, isMirrored: Bool = false) -> CGImage? {
        let valid = fadeExponent.isFinite && fadeExponent > 0 && size.isPositiveFinite && fade.top.isFinite && fade.bottom.isFinite && fade.leading.isFinite && fade.trailing.isFinite
        let count = max(2, maskSamples)
        let height = max(2, maskRows ?? count)
        let layout = BitmapLayout.rgba8
        let pixelSize = layout.bytesPerPixel
        let byteCount = valid ? (try? PixelBudget.memory.admit(width: count, height: height, bytesPerPixel: pixelSize)) : nil
        return byteCount.flatMap { length in
            func rise(_ distance: Double, over fade: Double) -> Double { fade > 0 ? min(1, distance / fade) : 1 }
            func strength(_ sample: Int, last: Int, over length: Double, near: Double, far: Double) -> Double {
                let strength = rise(Double(sample) / Double(last) * length, over: near) * rise(Double(last - sample) / Double(last) * length, over: far)
                return pow(strength, fadeExponent)
            }
            let (left, right) = isMirrored ? (fade.trailing, fade.leading) : (fade.leading, fade.trailing)
            let columns = (0..<count).map { strength($0, last: count - 1, over: size.width, near: left, far: right) }
            let rows = (0..<height).lazy.map { strength($0, last: height - 1, over: size.height, near: fade.top, far: fade.bottom) }
            var bytes = Data(capacity: length)
            bytes.append(contentsOf: product(rows, columns).lazy.flatMap { row, column in repeatElement(UInt8((row * column * Double(UInt8.max)).rounded()), count: pixelSize) })
            return CGColorSpace(name: CGColorSpace.sRGB).flatMap { space in
                CGDataProvider(data: bytes as CFData).flatMap { provider in
                    unsafe CGImage(
                        width: count, height: height, bitsPerComponent: layout.bitsPerComponent, bitsPerPixel: UInt8.bitWidth * pixelSize, bytesPerRow: count * pixelSize, space: space,
                        bitmapInfo: layout.bitmapInfo, provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent)
                }
            }
        }
    }
}

public struct BackdropMaterial: NSViewRepresentable {
    private let backdrop: BackdropConfiguration

    public init(_ backdrop: BackdropConfiguration = BackdropConfiguration()) { self.backdrop = backdrop }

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

        init?(layer: CABackdropLayer, replacing previous: Self?, backdrop: BackdropConfiguration, size: CGSize, mirrored: Bool, refitting: Bool) {
            let current = previous.flatMap { $0.layer === layer ? $0 : nil }
            let retained = current?.ownsFilters == true
            let filters = retained ? current?.original.filters : layer.filters
            let scale = layer.captureScale?.doubleValue
            let applied = CATransaction.withoutActions { scale.flatMap { _ in layer.sample(backdrop, in: size, isMirrored: mirrored, isRefitted: refitting || !retained) } }
            switch (scale, applied) {
            case (let scale?, let applied?):
                let restored = current.flatMap { $0.installed.scale == scale ? $0.original.scale : nil } ?? scale
                (self.layer, original, installed) = (layer, (filters, restored), (applied, backdrop.captureScale))
            case (nil, _), (_, nil): return nil
            }
        }

        private var ownsFilters: Bool { (layer.filters as? [CAFilter])?.elementsEqual(installed.filters, by: ===) == true }

        func restore(replacedBy next: Self? = nil) {
            let (isReplaced, scale) = (next?.layer === layer, layer.captureScale?.doubleValue)
            CATransaction.withoutActions {
                layer.filters = ownsFilters && !isReplaced ? original.filters : layer.filters
                _ = layer.setCaptureScale(isReplaced || scale != installed.scale ? scale ?? original.scale : original.scale)
            }
        }
    }

    public var backdrop: BackdropConfiguration { didSet { refit(from: oldValue) } }
    fileprivate var requiresSystemEffect = false { didSet { needsLayout = needsLayout || requiresSystemEffect != oldValue } }
    private var accessibility: NotificationCenter.ObservationToken?
    private var installation: Installation?
    private weak var fadeMask: NSImage?
    private var fitted: (CGSize, Bool, EdgeInsets, Int, Int?, Double)?

    public init(_ backdrop: BackdropConfiguration = BackdropConfiguration()) {
        self.backdrop = backdrop
        super.init(frame: .zero)
        refit()
    }

    public required init?(coder _: NSCoder) { nil }

    isolated deinit { withdraw() }

    public override var userInterfaceLayoutDirection: NSUserInterfaceLayoutDirection { didSet { needsLayout = needsLayout || userInterfaceLayoutDirection != oldValue } }

    public override func layout() {
        super.layout()
        fit()
    }

    public override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        withdraw()
        let workspace = NSWorkspace.shared
        accessibility = unsafe window.map { _ in workspace.notificationCenter.addObserver(of: workspace, for: .accessibilityDisplayOptionsDidChange) { [weak self] _ in self?.fit() } }
        fit()
    }

    public override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        fit()
    }

    fileprivate func withdraw() {
        accessibility = nil
        installation.take()?.restore()
        fitted = nil
        show(fade: nil)
    }

    private func fit() {
        let workspace = NSWorkspace.shared
        let custom = accessibility != nil && !requiresSystemEffect && !workspace.accessibilityDisplayShouldReduceTransparency && !workspace.accessibilityDisplayShouldIncreaseContrast
        let size = bounds.size
        let mirrored = userInterfaceLayoutDirection == .rightToLeft
        let geometry = (size, mirrored, backdrop.fade, backdrop.maskSamples, backdrop.maskRows, backdrop.fadeExponent)
        let refitting = fitted.map { $0 != geometry } ?? true
        fitted = custom ? geometry : nil
        let base = custom && CACapability.backdrop.isAvailable ? layer : nil
        let target = base?.subtree(excluding: Set(subviews.lazy.compactMap { $0.layer.map(ObjectIdentifier.init) })).firstNonNil { $0 as? CABackdropLayer }
        let next = target.flatMap { target in Installation(layer: target, replacing: installation, backdrop: backdrop, size: size, mirrored: mirrored, refitting: refitting) }
        installation?.restore(replacedBy: next)
        installation = next
        let fades = next == nil && custom && backdrop.fades
        show(fade: fades ? (refitting ? nil : fadeMask) ?? backdrop.mask(in: size, isMirrored: mirrored).map { NSImage(cgImage: $0, size: size) } : nil)
    }

    private func refit(from previous: BackdropConfiguration? = nil) {
        switch (material, state, blendingMode) {
        case (backdrop.material, backdrop.state, backdrop.blending): needsLayout = needsLayout || previous != backdrop
        default: (material, state, blendingMode, needsLayout) = (backdrop.material, backdrop.state, backdrop.blending, true)
        }
    }

    private func show(fade: @autoclosure () -> NSImage?) {
        switch maskImage {
        case let mask? where mask !== fadeMask: fadeMask = nil
        case .some, nil:
            let next = fade()
            (maskImage, fadeMask) = (next, next)
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension CALayer {
    fileprivate func subtree(excluding children: Set<ObjectIdentifier> = []) -> some Sequence<CALayer> {
        let included = { (layer: CALayer) in !children.contains(ObjectIdentifier(layer)) }
        return sequence(state: included(self) ? [self] : []) { pending in
            pending.popLast().map { layer in
                pending.append(contentsOf: (layer.sublayers ?? []).reversed().lazy.filter(included))
                return layer
            }
        }
    }

    public func keepBackdropsWithinWindow() { subtree().compactMap { layer in layer as? CABackdropLayer }.forEach { backdrop in backdrop.setWindowServerAware(false) } }
}

extension CABackdropLayer {
    func sample(_ backdrop: BackdropConfiguration, in size: CGSize, isMirrored: Bool = false, isRefitted: Bool = false) -> [CAFilter]? {
        let scale = backdrop.captureScale
        let valid = backdrop.blurRadius.isFinite && backdrop.saturation.isFinite && backdrop.brightness.isFinite && scale.isFinite && scale > 0
        let current = (filters ?? []).lazy.compactMap { $0 as? CAFilter }
        func filter(_ type: CAFilterType, _ numbers: [CAFilterInput: NSNumber], masked: Bool = false) -> CAFilter? {
            let reusable = masked && isRefitted ? nil : current.first { $0.matches(type, numbers: numbers) }
            return reusable ?? CAFilter.make(type, numbers: numbers, mask: masked ? backdrop.mask(in: size, isMirrored: isMirrored) : nil)
        }
        let fades = backdrop.fades
        let blur: [CAFilterInput: NSNumber] = [.radius: NSNumber(value: backdrop.blurRadius), .normalizeEdges: true]
        let stages =
            valid
            ? (
                filter(.colorSaturate, [.amount: NSNumber(value: backdrop.saturation)]), filter(fades ? .variableBlur : .gaussianBlur, blur, masked: fades),
                filter(.colorBrightness, [.amount: NSNumber(value: backdrop.brightness)])
            ) : nil
        switch stages {
        case (let saturation?, let blur?, let brightness?)?:
            let chain = current.filter { $0.matches(.sdrNormalize, numbers: [:]) } + [saturation, blur, brightness]
            let isScaled = setCaptureScale(scale)
            filters = isScaled ? chain : filters
            return isScaled ? chain : nil
        case .some, nil: return nil
        }
    }
}

extension CALayer {
    @discardableResult public func applyRim(cornerRadii radii: BezelRadii, color: CGColor?, width: Double, opacity: Float = 1, softRim: Bool = false) -> Bool {
        let corners = CACornerRadii(top_left: radii.topLeft, top_right: radii.topRight, bottom_right: radii.bottomRight, bottom_left: radii.bottomLeft)
        return setRim(cornerRadii: corners, color: color, width: width, opacity: opacity, soft: softRim)
    }
}
