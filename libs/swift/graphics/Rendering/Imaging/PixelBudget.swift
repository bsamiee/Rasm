public import Foundation

// --- [TYPES] ---------------------------------------------------------------------------

public struct PixelBudget: Equatable, Sendable {
    public static let memory = Self(bytes: Int(clamping: ProcessInfo.processInfo.physicalMemory / 4))

    public var bytes: Int

    public init(bytes: Int) { self.bytes = bytes }

    public init(ofVolumeHolding url: URL, share: Double = 0.5) throws(RenderingError) {
        let free = try RenderingError.bridging(as: RenderingError.exportFailed) { try url.resourceValues(forKeys: [.volumeAvailableCapacityKey]).volumeAvailableCapacity ?? 0 }
        self.init(bytes: Int(Double(free) * min(max(share, 0), 1)))
    }

    public func admit(width: Int, height: Int, bytesPerPixel: Int) throws(RenderingError) {
        try RenderingError.require(width > 0 && height > 0 && bytesPerPixel > 0, .parameters)
        let (pixels, limit) = (Int128(width) * Int128(height), bytes / bytesPerPixel)
        try RenderingError.require(pixels <= Int128(limit), .capacity(Int(clamping: pixels), limit: limit))
    }
}
