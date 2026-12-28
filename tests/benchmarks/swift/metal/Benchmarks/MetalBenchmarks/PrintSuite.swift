internal import Effects
@unsafe @preconcurrency internal import Metal
internal import Rendering
internal import SwiftUI

// --- [FIXTURES] ------------------------------------------------------------------------

private let engraving = FinishingEffect.LineEngraving(spacing: 6, bend: 0.4, ink: .black, paper: .white)
private let engraved = changes(light: 0.4...2.1, detail: 0.8...12, touched: 0.95...1, balance: nil)

private let engravings = [
    EffectCase(engraving, ["relief": "light"], answer: engraved),
    EffectCase(
        engraving.with { lines in lines.relief = .height }, ["relief": "height"],
        reading: { surfaces throws(RenderingError) in try scalarR16Texture(device: surfaces.device, width: surfaces.width, height: surfaces.height, frame: 0) }, answer: engraved),
    EffectCase(
        engraving.with { lines in lines.relief = .encodedNormal }, ["relief": "encodedNormal"],
        reading: { surfaces throws(RenderingError) in try normalTexture(device: surfaces.device, width: surfaces.width, height: surfaces.height, frame: 0) { normal in (normal + 1) * 0.5 } },
        answer: engraved)
]

// --- [COMPOSITION] ---------------------------------------------------------------------

internal func registerPrint() { registerEffects(engravings) }
