internal import Algorithms
internal import Metal
internal import Rendering

// --- [MODELS] --------------------------------------------------------------------------

/// Bitonic order over runs of key and index pairs, each run descending and its length a power of two.
internal enum DescendingKeySort: Sendable {
    case blocks
    case exchange(bits: Int)

    private static let blockStages = 10
    private static let exchangedBits = 4

    internal static let minimumLength = 1 << blockStages

    internal var function: String {
        switch self {
        case .blocks: "descending_key_blocks"
        case .exchange(let bits): "descending_key_exchange_\(bits)"
        }
    }

    // --- [ENCODING]

    internal static func passes(_ keys: any MTLBuffer, runs: Int = 1, length: Int, encoded: (Self, [Pass.Argument], Pass.Grid) -> Pass) -> [Pass] {
        let pass = { (kernel: Self, stage: Int, step: Int) in
            let bits =
                switch kernel {
                case .blocks: 1
                case .exchange(let bits): bits
                }
            return encoded(kernel, [.buffer(keys), .value(SIMD4(UInt32(stage), UInt32(step), UInt32(length - 1), 0))], .threads(MTLSize(width: (runs * length) >> bits, height: 1, depth: 1)))
        }
        let merges = (blockStages..<max(blockStages, length.trailingZeroBitCount)).flatMap { stage in
            stride(from: stage, through: blockStages, by: -exchangedBits).map { step in pass(.exchange(bits: min(exchangedBits, step - blockStages + 1)), stage, step) }
                + [pass(.blocks, stage, blockStages - 1)]
        }
        return [pass(.blocks, 0, 0)] + merges
    }
}
