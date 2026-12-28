public import ImagingLayout
@unsafe @preconcurrency public import Metal
public import Rendering

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [TESSERAE]

extension imaging_mosaic {
    public func plan(
        of picture: any MTLTexture, led guides: [imaging_guide: any MTLTexture] = [:], reading laid: [imaging_mosaic_role: any MTLTexture] = [:], into shown: (any MTLTexture)? = nil,
        writing results: [imaging_mosaic_role: any MTLTexture] = [:], on stream: Pass.Plan.Stream? = nil, step: Int? = nil
    ) -> Pass.Plan {
        var record = self
        let margins = arrangement == .lattice ? 2 * Int(imaging_mosaic_margin) : 0
        let table = arrangement == .lattice ? laid[.colors] : laid[.tesserae] ?? laid[.points] ?? laid[.drawing]
        table.map { table in record.texels = .init(x: UInt32(clamping: table.width - margins), y: UInt32(clamping: table.height - margins)) }
        let written = shown.map { target in results.merging([.shown: target]) { _, target in target } } ?? results
        let read = guides.roles(from: imaging_mosaic_role.guides).merging(laid) { guide, _ in guide }.merging([.picture: picture]) { _, picture in picture }
        return Pass.Plan(
            unsafe imaging_mosaic_plan, record, size: SIMD2(picture.width, picture.height), reading: read.mapValues { .texture($0) }, writing: written.mapValues { .texture($0) }, stream: stream,
            step: step, library: .imaging)
    }
}

// --- [CHARACTERS]

extension imaging_glyph_page {
    public func plan(
        of picture: any MTLTexture, from sheet: any MTLTexture, led guides: [imaging_guide: any MTLTexture] = [:], reading laid: [imaging_glyph_role: any MTLTexture] = [:],
        into shown: (any MTLTexture)? = nil, writing results: [imaging_glyph_role: any MTLTexture] = [:], on stream: Pass.Plan.Stream? = nil, step: Int? = nil
    ) -> Pass.Plan {
        var record = self
        (laid[.cells] ?? laid[.choices]).map { table in record.texels = .init(x: UInt32(table.width), y: UInt32(table.height)) }
        let written = shown.map { target in results.merging([.shown: target]) { _, target in target } } ?? results
        let read = guides.roles(from: imaging_glyph_role.guides).merging(laid) { guide, _ in guide }.merging([.picture: picture, .sheet: sheet]) { _, given in given }
        return Pass.Plan(
            unsafe imaging_glyph_plan, record, size: SIMD2(picture.width, picture.height), reading: read.mapValues { .texture($0) }, writing: written.mapValues { .texture($0) }, stream: stream,
            step: step, library: .imaging)
    }
}
