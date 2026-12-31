internal import Algorithms
public import CoreGraphics
internal import Interface
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

public struct CanvasZoomControls: View {
    @Environment(\.canvasStyle) private var canvasStyle
    @Environment(\.theme) private var theme
    @Environment(\.canvasExtent) private var inheritedExtent

    @Binding private var viewport: CanvasViewport

    private let bounds: CGRect?
    private let requestedExtent: CanvasExtent?

    public init(viewport: Binding<CanvasViewport>, in bounds: CGRect? = nil, within extent: CanvasExtent? = nil) {
        _viewport = viewport
        self.bounds = bounds
        requestedExtent = extent
    }

    private var extent: CanvasExtent { requestedExtent ?? inheritedExtent }
    private var destination: CanvasViewport { viewport.destination ?? viewport }

    private var level: Text {
        let format: FloatingPointFormatStyle<Double>.Percent = .percent.precision(.fractionLength(0))
        return Text(Double(viewport.scale), format: format).monospacedDigit()
    }

    public var body: some View {
        let bounds = bounds ?? viewport.bounds
        let center = CGPoint(x: bounds.midX, y: bounds.midY)
        let presets = Array(canvasStyle.zoomPresets.filter(viewport.scaleRange.contains).uniqued())
        GlassEffectContainer(spacing: theme.spacing.sm) {
            ControlGroup {
                button(.zoomOut).labelStyle(.iconOnly)

                switch (extent.content, presets) {
                case (nil, []): level
                default:
                    Menu {
                        extent.content.map { _ in button(.fit) }
                        ForEach(presets, id: \.self) { scale in
                            let target = destination.transformed(to: scale, anchoredAt: center).constrained(to: extent.region, in: bounds)
                            Toggle(isOn: Binding(get: { destination.scale == target.scale }, set: { _ in viewport = viewport.flying(to: target) })) {
                                Text(Double(scale), format: .percent.precision(.fractionLength(0...1)))
                            }
                        }
                    } label: {
                        level
                    }.accessibilityLabel(Text("Zoom Level", bundle: .module)).accessibilityValue(level)
                }

                button(.zoomIn).labelStyle(.iconOnly)

                viewport.rotation == .zero ? nil : button(.resetRotation).labelStyle(.iconOnly)
            }.surface(.control(), in: Capsule())
        }
    }

    private func button(_ action: CanvasZoomAction) -> some View {
        let controls = action.controls
        let target = action.applying(to: destination, in: bounds, within: extent, step: canvasStyle.zoomStepFactor)
        return Button(controls.title, systemImage: controls.symbol) { viewport = viewport.flying(to: target) }.disabled(target == destination)
    }
}
