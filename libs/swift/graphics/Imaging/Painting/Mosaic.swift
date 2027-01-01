public import ImagingLayout
@unsafe @preconcurrency public import Metal
public import Rendering

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [TESSERAE]

extension imaging_mosaic_role: @retroactive CodingKeyRepresentable {}

extension imaging_mosaic {
    public func plan(
        of picture: any MTLTexture, led guides: [imaging_guide: any MTLTexture] = [:], reading laid: [imaging_mosaic_role: any MTLTexture] = [:], into shown: (any MTLTexture)? = nil,
        writing results: [imaging_mosaic_role: any MTLTexture] = [:], making made: Set<imaging_mosaic_role> = [], on stream: Pass.Plan.Stream? = nil, step: Int? = nil
    ) -> Pass.Plan {
        var record = self
        let (table, margins): ((any MTLTexture)?, Int) =
            switch arrangement {
            case .lattice: (laid[.colors], 2 * Int(imaging_mosaic_margin))
            case .rows: (laid[.tesserae], 0)
            case .points: (laid[.tesserae] ?? laid[.points], 0)
            case .drawing: (laid[.drawing], 0)
            }
        record.texels = table.map { .init(x: UInt32(clamping: $0.width - margins), y: UInt32(clamping: $0.height - margins)) } ?? texels
        var written = results
        written[.shown] = shown ?? results[.shown]
        var read = guides.roles(from: imaging_mosaic_role.guides).merging(laid) { guide, _ in guide }
        read[.picture] = picture
        return Pass.Plan(unsafe imaging_mosaic_plan, record, size: picture.extent, sampling: read, writing: written, making: made, stream: stream, step: step)
    }
}

// --- [CHARACTERS]

extension imaging_glyph_role: @retroactive CodingKeyRepresentable {}

extension imaging_glyph_page {
    public func plan(
        of picture: any MTLTexture, from sheet: any MTLTexture, led guides: [imaging_guide: any MTLTexture] = [:], reading laid: [imaging_glyph_role: any MTLTexture] = [:],
        into shown: (any MTLTexture)? = nil, writing results: [imaging_glyph_role: any MTLTexture] = [:], making made: Set<imaging_glyph_role> = [], on stream: Pass.Plan.Stream? = nil,
        step: Int? = nil
    ) -> Pass.Plan {
        var record = self
        record.texels = (laid[.cells] ?? laid[.choices]).map { .init(x: UInt32($0.width), y: UInt32($0.height)) } ?? texels
        var written = results
        written[.shown] = shown ?? results[.shown]
        var read = guides.roles(from: imaging_glyph_role.guides).merging(laid) { guide, _ in guide }
        (read[.picture], read[.sheet]) = (picture, sheet)
        return Pass.Plan(unsafe imaging_glyph_plan, record, size: picture.extent, sampling: read, writing: written, making: made, stream: stream, step: step)
    }
}
