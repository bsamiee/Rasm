public import ImagingLayout
@unsafe @preconcurrency public import Metal
public import Rendering
internal import ShadingLayout

// --- [TYPES] ---------------------------------------------------------------------------

public struct ImageRows: Sendable {
    public let sizes: [SIMD2<Int>]
    private let record: Stripes
    private let steps: [(stage: Stripes_stage, level: Int)]

    public init(_ rows: Stripes, over size: SIMD2<Int>) {
        let texelsPerRow: Float = 4
        let ratio = min(texelsPerRow / rows.spacing, 1)
        func scaled(_ side: Int) -> Int { max(1, Int((ratio * Float(side)).rounded(.up))) }
        let grid = SIMD2(scaled(size.x), scaled(size.y))
        let levels = Int.bitWidth - (grid.max() - 1).leadingZeroBitCount + 1
        let rounds = repeatElement(stripes_stage_round, count: Int(stripes_rounds))
        let settling = (0..<levels).reversed().flatMap { level in ([stripes_stage_descent] + rounds).map { stage in (stage: stage, level: level) } }
        var record = rows
        record.spacing *= Float(grid.x) / Float(size.x)
        self.record = record
        steps = [(stripes_stage_waves, 0)] + settling + [(stripes_stage_finish, 0)]
        sizes = steps.map { step in SIMD2((grid.x + (1 << step.level) - 1) >> step.level, (grid.y + (1 << step.level) - 1) >> step.level) }
    }

    public func passes(into textures: [any MTLTexture], following form: (any MTLTexture)?, tone: (any MTLTexture)? = nil) throws(RenderingError) -> (
        stripes: any MTLTexture, waves: any MTLTexture, passes: [Pass]
    ) {
        try RenderingError.require(textures.map { SIMD2($0.width, $0.height) } == sizes, .matchingExtent)
        let passes = steps.enumerated().map { index, step in
            var leveled = record
            leveled.level = UInt32(step.level)
            let read: [(any MTLTexture)?] =
                switch index {
                case 0: [form, tone]
                case 1: [textures[0], nil]
                default: [textures[0], textures[index - 1]]
                }
            return Pass(
                "imaging_stripes", bindings: Pass.bindings([textures[index]] + read, buffers: [.value(leveled)]), library: .rendering,
                constants: [Int(stripes_constant_stage): .uint32(step.stage.rawValue)])
        }
        return (textures[textures.endIndex - 1], textures[0], passes)
    }
}
