internal import EffectsLayout
internal import Metal
internal import Rendering

// --- [MODELS] --------------------------------------------------------------------------

internal enum DescendingKeySort: Sendable {
    case blocks
    case exchange(bits: Int)

    private static let blockStages = Int(shader_key_block_stages)
    static let exchanges = (1...4).map { Self.exchange(bits: $0) }

    static func paddedLength(for count: Int) -> Int { 1 << max(blockStages, Int.bitWidth - (max(1, count) - 1).leadingZeroBitCount) }

    internal var function: String {
        switch self {
        case .blocks: "descending_key_blocks"
        case .exchange(let bits): "descending_key_exchange_\(bits)"
        }
    }

    // --- [ENCODING]

    internal static func passes(_ keys: any MTLBuffer, length: Int, runs: Int = 1, encoded: (Self, [Pass.Argument], Pass.Grid) -> Pass) -> [Pass] {
        func pass(_ kernel: Self, _ stage: Int, _ step: Int) -> Pass {
            let grid: Pass.Grid =
                switch kernel {
                case .blocks: .threadgroups(MTLSize(width: (runs * length) >> blockStages, height: 1, depth: 1), threadsPerThreadgroup: MTLSize(width: 1 << (blockStages - 1), height: 1, depth: 1))
                case .exchange(let bits): .threads(MTLSize(width: (runs * length) >> bits, height: 1, depth: 1))
                }
            let settings = shader_key_step(stage: UInt32(stage), step: UInt32(step), direction_mask: UInt32(length - 1))
            return encoded(kernel, [.buffer(keys), .value(settings)], grid)
        }
        let merges = (blockStages..<length.trailingZeroBitCount).flatMap { stage in
            stride(from: stage, through: blockStages, by: -exchanges.count).map { step in pass(exchanges[min(exchanges.count - 1, step - blockStages)], stage, step) } + [
                pass(.blocks, stage, blockStages - 1)
            ]
        }
        return [pass(.blocks, 0, 0)] + merges
    }
}
