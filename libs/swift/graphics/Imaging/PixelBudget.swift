internal import Algorithms
internal import Concurrency
internal import CoreGraphics
public import Foundation
public import Rendering
internal import Synchronization

// --- [TYPES] ---------------------------------------------------------------------------

public final class PixelBudget: Sendable {
    public static let memory = PixelBudget(bytes: Int(clamping: ProcessInfo.processInfo.physicalMemory / 4))

    public let bytes: Int
    private let queue = Mutex<[(share: Int, turn: Deferred<Void, Never>)]>([])

    public init(bytes: Int) { self.bytes = bytes }

    public convenience init(ofVolumeHolding url: URL, share: Double = 0.5) throws(RenderingError) {
        try RenderingError.require(!share.isNaN, .parameters)
        let free = try RenderingError.bridging(as: RenderingError.unwritten) { try url.resourceValues(forKeys: [.volumeAvailableCapacityKey]).volumeAvailableCapacity ?? 0 }
        let held: Double = Double(free) * min(max(share, 0), 1)
        self.init(bytes: Int(held))
    }

    // --- [ADMISSION]

    @discardableResult public func admit(width: Int, height: Int, bytesPerPixel: Int) throws(RenderingError) -> Int {
        try admit(CollectionOfOne((width: width, height: height, bytesPerPixel: bytesPerPixel)))
    }

    @discardableResult func admit(_ image: CGImage, as layout: BitmapLayout? = nil) throws(RenderingError) -> Int {
        let stored = 1 + (image.bitsPerPixel - 1) / UInt8.bitWidth
        return try admit(width: image.width, height: image.height, bytesPerPixel: max(stored, layout?.bytesPerPixel ?? 0))
    }

    @discardableResult func admit(_ alternatives: some Sequence<(width: Int, height: Int, bytesPerPixel: Int)>) throws(RenderingError) -> Int {
        try alternatives.map { width, height, depth throws(RenderingError) -> Int in
            try RenderingError.require(width > 0 && height > 0 && depth > 0, .parameters)
            let (pixels, limit) = (Int128(width) * Int128(height), bytes / depth)
            try RenderingError.require(pixels <= Int128(limit), .capacity(Int(clamping: pixels), limit: limit))
            return Int(pixels) * depth
        }.max() ?? 0
    }

    // --- [SHARING]

    public func holding<Value>(_ share: Int, _ work: () async throws(RenderingError) -> Value) async throws(RenderingError) -> Value {
        try RenderingError.require(share <= bytes, .capacity(share, limit: bytes))
        let turn = Deferred<Void, Never>()
        advance { queue in queue.append((share, turn)) }
        defer { advance { queue in queue.removeAll { entry in entry.turn === turn } } }
        _ = await turn.outcome()
        try RenderingError.checkCancellation()
        return try await work()
    }

    private func advance(_ change: (inout [(share: Int, turn: Deferred<Void, Never>)]) -> Void) {
        queue.withLock { [bytes] queue in
            change(&queue)
            let totals = queue.lazy.map { entry in Int128(entry.share) }.reductions { total, share in total + share }
            return zip(queue, totals).prefix { _, total in total <= Int128(bytes) }.map { entry, _ in entry.turn }
        }.forEach { turn in turn.resolve() }
    }
}
