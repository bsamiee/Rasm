internal import Algorithms
internal import CoreGraphics
public import Foundation
public import Rendering

// --- [TYPES] ---------------------------------------------------------------------------

public struct PixelBudget: Equatable, Sendable {
    public static let memory = Self(bytes: Int(clamping: ProcessInfo.processInfo.physicalMemory / 4))

    public var bytes: Int

    public init(bytes: Int) { self.bytes = bytes }

    public init(ofVolumeHolding url: URL, share: Double = 0.5) throws(RenderingError) {
        let free = try RenderingError.bridging(as: RenderingError.exportFailed) { try url.resourceValues(forKeys: [.volumeAvailableCapacityKey]).volumeAvailableCapacity ?? 0 }
        let budget: Int? =
            switch share {
            case ...0: 0
            case 1...: free
            default: Int(exactly: (Double(free) * share).rounded(.towardZero))
            }
        switch budget {
        case let bytes?: self.init(bytes: bytes)
        case nil: throw .unmet(.parameters)
        }
    }

    public func admit(width: Int, height: Int, bytesPerPixel: Int) throws(RenderingError) { try admit(CollectionOfOne((width: width, height: height, bytesPerPixel: bytesPerPixel))) }

    func admit(_ image: CGImage, as layout: StreamingPixelLayout? = nil) throws(RenderingError) {
        let stored = 1 + (image.bitsPerPixel - 1) / UInt8.bitWidth
        try admit(width: image.width, height: image.height, bytesPerPixel: max(stored, layout?.bytesPerPixel ?? 0))
    }

    func admit(_ alternatives: some Sequence<(width: Int, height: Int, bytesPerPixel: Int)>) throws(RenderingError) {
        let refusal = alternatives.firstNonNil { width, height, depth -> RenderingError.Requirement? in
            let pixels = Int128(width) * Int128(height)
            let limit = width > 0 && height > 0 && depth > 0 ? bytes / depth : nil
            return switch limit {
            case nil: .parameters
            case let limit? where pixels > Int128(limit): .capacity(Int(clamping: pixels), limit: limit)
            default: nil
            }
        }
        switch refusal {
        case let requirement?: throw .unmet(requirement)
        case nil: break
        }
    }
}
