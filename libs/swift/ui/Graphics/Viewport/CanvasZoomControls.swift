internal import Appearance
public import CoreGraphics
public import SwiftUI

// --- [COMPOSITION] ---------------------------------------------------------------------

public struct CanvasZoomControls: View {
    @Binding private var viewport: CanvasViewport
    private let bounds: CGRect
    private let contentBounds: CGRect?

    public init(viewport: Binding<CanvasViewport>, bounds: CGRect, contentBounds: CGRect? = nil) {
        _viewport = viewport
        self.bounds = bounds
        self.contentBounds = contentBounds
    }

    public var body: some View {
        let center = CGPoint(x: bounds.midX, y: bounds.midY)
        let presets = [0.5, 1.0, 2.0].filter(viewport.scaleRange.contains)
        GlassEffectContainer(spacing: 8) {
            ControlGroup {
                Button(.zoomOut, systemImage: "minus.magnifyingglass") {
                    viewport.zoom(by: 0.8, anchoredAt: center)
                }
                .labelStyle(.iconOnly)
                .disabled(viewport.scale <= viewport.scaleRange.lowerBound)

                if contentBounds != nil || !presets.isEmpty {
                    Menu {
                        if let contentBounds {
                            Button(.zoomToFit, systemImage: "arrow.up.left.and.arrow.down.right") {
                                viewport.fit(contentBounds, in: bounds)
                            }
                        }
                        ForEach(presets, id: \.self) { scale in
                            Button {
                                viewport.zoom(to: scale, anchoredAt: center)
                            } label: {
                                Text(Double(scale), format: .percent)
                            }
                        }
                    } label: {
                        level
                    }
                    .accessibilityLabel(Text("Zoom Level", bundle: .module))
                    .accessibilityValue(level)
                } else {
                    level
                }

                Button(.zoomIn, systemImage: "plus.magnifyingglass") {
                    viewport.zoom(by: 1.25, anchoredAt: center)
                }
                .labelStyle(.iconOnly)
                .disabled(viewport.scale >= viewport.scaleRange.upperBound)
            }
            .surface(.control(), in: Capsule())
        }
    }

    private var level: Text {
        let format: FloatingPointFormatStyle<Double>.Percent = .percent.precision(.fractionLength(0))
        return Text(Double(viewport.scale), format: format).monospacedDigit()
    }
}
