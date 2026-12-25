public import AppKit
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
    public var blending: NSVisualEffectView.BlendingMode = .behindWindow

    var captureScale: Double { blurRadius > 8 ? max(0.125, 4 / blurRadius) : 1 }

    var stages: [Stage] {
        [
            Stage(type: "colorSaturate", values: ["inputAmount": NSNumber(value: saturation)]),
            Stage(type: "gaussianBlur", values: ["inputRadius": NSNumber(value: blurRadius), "inputNormalizeEdges": true]),
            Stage(type: "colorBrightness", values: ["inputAmount": NSNumber(value: brightness)])
        ]
    }
}

public struct BackdropMaterial: NSViewRepresentable {
    private let backdrop: Backdrop

    public init(_ backdrop: Backdrop = Backdrop()) { self.backdrop = backdrop }

    public func makeNSView(context _: Context) -> BackdropView { BackdropView(backdrop) }

    public func updateNSView(_ view: BackdropView, context _: Context) { view.backdrop = backdrop }
}

public final class BackdropView: NSVisualEffectView {
    public var backdrop: Backdrop {
        didSet {
            switch backdrop == oldValue {
            case true: ()
            case false: Task { [weak self] in self?.adjust() }
            }
        }
    }

    public init(_ backdrop: Backdrop = Backdrop()) {
        self.backdrop = backdrop
        super.init(frame: .zero)
        (material, state) = (.menu, .active)
        blendingMode = backdrop.blending
    }

    public required init?(coder _: NSCoder) { nil }

    public override func layout() {
        super.layout()
        layer?.show(backdrop)
    }

    public override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        layer?.show(backdrop)
    }

    public override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        layer?.show(backdrop)
    }

    private func adjust() {
        blendingMode = backdrop.blending
        layer?.show(backdrop)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension CALayer { func show(_ backdrop: Backdrop) { CATransaction.withoutActions { backdrops.first?.sample(backdrop) } } }

extension CABackdropLayer {
    fileprivate func sample(_ backdrop: Backdrop) {
        let current = (filters ?? []).compactMap { filter in filter as? CAFilter }
        let normalizing = current.filter { filter in filter.type == "sdrNormalize" }
        let (shown, stages) = (current.dropFirst(normalizing.count), backdrop.stages)
        let isShown = shown.count == stages.count && zip(shown, stages).allSatisfy { filter, stage in stage.describes(filter) }
        switch isShown {
        case true: ()
        case false: filters = normalizing + stages.compactMap(\.filter)
        }
        scale = backdrop.captureScale
        superlayer?.sublayers?.filter { layer in layer !== self }.forEach { layer in layer.isHidden = true }
    }
}
