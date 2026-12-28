internal import Effects
internal import Imaging
internal import ImagingLayout
@unsafe @preconcurrency internal import Metal
internal import Rendering
internal import SwiftUI

// --- [FIXTURES] ------------------------------------------------------------------------

private let engraving = HatchedLines.engraving(spacing: 6, ink: .black, paper: .white).with { lines in lines.bend = 0.4 }
private let engraved = changes(light: 0.4...2.1, detail: 0.8...12, touched: 0.95...1, balance: nil)

private let engravings = [
    EffectCase(engraving, ["relief": "light"], answer: engraved),
    EffectCase(
        engraving.with { lines in lines.relief = hatch_relief_height }, ["relief": "height"],
        reading: { surfaces throws(RenderingError) in try scalarR16Texture(device: surfaces.device, width: surfaces.width, height: surfaces.height, frame: 0) }, answer: engraved),
    EffectCase(
        engraving.with { lines in lines.relief = hatch_relief_normal }, ["relief": "encodedNormal"],
        reading: { surfaces throws(RenderingError) in try normalTexture(device: surfaces.device, width: surfaces.width, height: surfaces.height, frame: 0) { normal in (normal + 1) * 0.5 } },
        answer: engraved)
]

private let duotone = unsafe ImagePrint(.risograph, inks: [.risographFluorescentPink, .risographBlue], on: .cotton)

private let folded: ImagePrint = {
    var sheet = unsafe ImagePrint(.photocopy, on: .office)
    sheet.sheet = unsafe .init(.folded)
    return sheet
}()

private let sheets: [EffectCase] = [
    EffectCase(PrintedSheet(steps: [.print(duotone)]), ["steps": "print"], answer: changes(light: 0.3...3, detail: 0.3...12, touched: 0.95...1, balance: nil)),
    EffectCase(PrintedSheet(steps: [.copy(.office, times: 2)]), ["steps": "copies"], answer: changes(light: 0.2...4, detail: 0.05...12, touched: 0.95...1, balance: nil)),
    EffectCase(
        PrintedSheet(steps: [.print(duotone), .copy(.office, times: 3, onto: folded), .scan(.flatbed)], width: 0.31), ["steps": "print, copies, fold, scan"],
        answer: changes(light: 0.2...4, detail: 0.05...12, touched: 0.95...1, balance: nil))
]

// --- [COMPOSITION] ---------------------------------------------------------------------

internal func registerPrint() {
    registerEffects(engravings + sheets)
    registerMetalWorkload(encodeName(HalftonePrint.self), tags: ["press": "newsprint"]) { resolution async throws(RenderingError) in
        let surfaces = try sharedSurfaces(resolution)
        let print = HalftonePrint(screens: try await unsafe ImagePrint(.newsprint).screens(using: Renderer.shared(for: surfaces.device)))
        let (session, frame) = (ComputeEffectSession(device: surfaces.device), EffectFrame(covering: surfaces.output))
        return Workload(from: surfaces.natural, into: surfaces.output, answer: changes(light: 0.3...3, detail: 0.3...12, touched: 0.95...1, balance: nil)) { source, _, graph throws(RenderingError) in
            try print.encode(EffectTextures(source: source, destination: surfaces.output, session: session), in: frame, into: &graph)
        }
    }
}
