public import ImagingLayout
@unsafe @preconcurrency public import Metal
public import Rendering
public import ShadingLayout

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [TESSERAE]

extension imaging_mosaic_setting {
    public init(grout: SIMD4<Float> = SIMD4(0, 0, 0, 1), joint: Float = 0, bevel: Float = 0, incline: Float = 0.5, from light: SIMD2<Float> = .zero) {
        self.init()
        (self.grout, covering) = (.init(x: grout.x, y: grout.y, z: grout.z), grout.w)
        (self.joint, self.bevel, self.incline) = (joint, bevel, incline)
        (joint_roughness, stone.roughness, gold.roughness) = (1, 1, 1)
        lamp = Sheet_light(toward: .init(x: light.x, y: light.y, z: 1), ambient: 0.2, spread: 0, polarized: 1, behind: 0)
    }
}

extension imaging_mosaic {
    public init(size: Float, proportion: Float = 1, cuts: imaging_mosaic_cuts = .init(), setting: imaging_mosaic_setting = .init()) {
        self.init()
        (arrangement, self.size, self.proportion, self.cuts, self.setting) = (.lattice, size, proportion, cuts, setting)
    }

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
    public init(
        text: SIMD4<Float> = .one, paper: SIMD4<Float> = SIMD4(0, 0, 0, 1), luminance: packed_float3, coloring: Glyph_coloring_code = .glyph_coloring_code_input, size: Float, aspect: Float = 1, areas: UInt32 = 4,
        shaping: Float = 1, evenness: Float = 0, follow: Float = 0
    ) {
        self.init()
        (self.text, inking) = (.init(x: text.x, y: text.y, z: text.z), text.w)
        (self.paper, covering) = (.init(x: paper.x, y: paper.y, z: paper.z), paper.w)
        (self.luminance, self.coloring, self.size, self.aspect) = (luminance, coloring, size, aspect)
        (self.areas, self.shaping, self.evenness, self.follow) = (areas, shaping, evenness, follow)
    }

    public func plan(
        of picture: any MTLTexture, setting count: Int, from sheet: any MTLTexture, side: Int, reading laid: [imaging_glyph_role: any MTLTexture] = [:], into shown: (any MTLTexture)? = nil,
        writing results: [imaging_glyph_role: any MTLTexture] = [:]
    ) -> Pass.Plan {
        var record = self
        (record.count, record.side) = (UInt32(clamping: count), UInt32(clamping: side))
        let written = shown.map { target in results.merging([.shown: target]) { _, target in target } } ?? results
        return Pass.Plan(
            imaging_glyph_plan, record, size: SIMD2(picture.width, picture.height), reading: laid.merging([.picture: picture, .sheet: sheet]) { _, given in given }.mapValues { .texture($0) },
            writing: written.mapValues { .texture($0) }, library: .imaging)
    }
}
