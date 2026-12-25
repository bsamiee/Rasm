public import CoreGraphics
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

public struct IsolineBands: InlineSurfaceEffect {
    public let interval: Float
    public let origin: Float
    public let indexEvery: Int
    public let lineWidth: Float
    public let indexWidthScale: Float
    public let bandFill: Float
    public let low: Color
    public let high: Color
    public let ink: Color

    public init(interval: Float, indexEvery: Int, lineWidth: Float, bandFill: Float, low: Color, high: Color, ink: Color, origin: Float = 0, indexWidthScale: Float = 1.8) {
        self.interval = interval
        self.origin = origin
        self.indexEvery = indexEvery
        self.lineWidth = lineWidth
        self.indexWidthScale = indexWidthScale
        self.bandFill = bandFill
        self.low = low
        self.high = high
        self.ink = ink
    }

    public func inlinePass(in _: CGSize, context: EffectContext, budget _: EffectBudget) -> InlinePass {
        let pixel = context.pixelLength
        let width = max(lineWidth, 0)
        let function = ShaderFunction(library: EffectLibrary.shaderLibrary, name: "viewport_isolines")
        let shader = Shader(
            function: function,
            arguments: [
                .boundingRect, .float(Float(pixel)), .float(max(interval, 1e-6)), .float(origin), .float(Float(max(1, indexEvery))),
                .float(min(max(0, bandFill), 1)), .float2(width, width * max(indexWidthScale, 0)),
                .color(low), .color(high), .color(ink)
            ])
        return .layer(shader, maxSampleOffset: CGSize(width: pixel, height: pixel))
    }
}
