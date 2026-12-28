public import ImagingLayout
@unsafe @preconcurrency public import Metal
public import Rendering
public import ShadingLayout

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [TESSERAE]

extension imaging_mosaic {
    public func plan(
        of picture: any MTLTexture, reading laid: [imaging_mosaic_role: any MTLTexture] = [:], into shown: (any MTLTexture)? = nil, writing results: [imaging_mosaic_role: any MTLTexture] = [:]
    ) -> Pass.Plan {
        var record = self
        (laid[.tesserae] ?? laid[.points]).map { table in record.texels = .init(x: UInt32(table.width), y: UInt32(table.height)) }
        let written = shown.map { target in results.merging([.shown: target]) { _, target in target } } ?? results
        return Pass.Plan(
            imaging_mosaic_plan, record, size: SIMD2(picture.width, picture.height), reading: laid.merging([.picture: picture]) { _, picture in picture }.mapValues { .texture($0) },
            writing: written.mapValues { .texture($0) }, library: .imaging)
    }
}

// --- [CHARACTERS]

extension imaging_glyph_page {
    public func plan(
        of picture: any MTLTexture, from sheet: any MTLTexture, reading laid: [imaging_glyph_role: any MTLTexture] = [:], into shown: (any MTLTexture)? = nil,
        writing results: [imaging_glyph_role: any MTLTexture] = [:]
    ) -> Pass.Plan {
        let written = shown.map { target in results.merging([.shown: target]) { _, target in target } } ?? results
        return Pass.Plan(
            imaging_glyph_plan, self, size: SIMD2(picture.width, picture.height), reading: laid.merging([.picture: picture, .sheet: sheet]) { _, given in given }.mapValues { .texture($0) },
            writing: written.mapValues { .texture($0) }, library: .imaging)
    }
}
