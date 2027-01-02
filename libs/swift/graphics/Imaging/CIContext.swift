internal import Concurrency
package import CoreGraphics
package import CoreImage
internal import Dispatch
internal import Encoding
internal import Foundation
package import Rendering
internal import Synchronization
internal import System

// --- [TYPES] ---------------------------------------------------------------------------

final class BitmapStrip: Sendable {
    private let storage: Mutex<[UInt8]>
    private let reservation: Reservation
    private let staging: Reservation
    private let capacity: Int
    private let available: Int

    init(bytes: Int, available: Int, within memory: PixelBudget, staging size: Int128, on disk: PixelBudget) async throws(RenderingError) {
        let shared = disk === memory
        staging = try await disk.reserve(size + Int128(shared ? bytes : 0))
        reservation = try await memory.reserve(bytes, unless: shared ? staging : nil)
        capacity = bytes
        storage = Mutex([])
        self.available = available
    }

    func write(_ image: CIImage, layout: BitmapLayout, space: CGColorSpace, by context: CIContext, to file: FileDescriptor) async throws(RenderingError) {
        let (extent, width, height) = try image.extent.finitePixelExtent()
        let row = try reservation.budget.admit(width: width, height: 1, bytesPerPixel: layout.bytesPerPixel)
        try RenderingError.require(row <= capacity, .capacity(row, limit: capacity))

        func render(_ rows: Range<Int>) async throws(RenderingError) -> Range<Int>? {
            try RenderingError.checkCancellation()
            let size = rows.count * row
            let region = CGRect(x: extent.minX, y: extent.maxY - CGFloat(rows.upperBound), width: extent.width, height: CGFloat(rows.count))
            let shortage = try await ImageResources.bitmaps.run(on: .global(qos: .userInitiated)) { [self] () throws(RenderingError) -> Int? in
                defer { extendLifetime(self) }
                return try RenderingError.bridging(as: RenderingError.renderFailed) {
                    try storage.withLock { data in
                        switch data.count {
                        case ..<size:
                            data.removeAll()
                            data = Array(repeating: 0, count: size)
                        default: break
                        }
                        let (unused, remaining) = (capacity - data.count, available - data.count)
                        return try data.withUnsafeMutableBytes { buffer -> Int? in
                            let target = unsafe CIRenderDestination(bitmapData: buffer.baseAddress.unsafelyUnwrapped, width: width, height: rows.count, bytesPerRow: row, format: layout.ciFormat)
                            target.store(in: space, alpha: layout.isOpaque ? .none : .premultiplied)
                            let estimate = try context.estimateRender(image, from: region, to: target, at: .zero)
                            let peak = Int(clamping: Int128(estimate.plannedPeakMemory) * 1_000_000)
                            let extra: Reservation? =
                                switch peak {
                                case ...unused: reservation
                                case ...remaining: reservation.budget.reserveIfAvailable(peak - unused)
                                default: nil
                                }
                            switch extra {
                            case nil: return peak
                            case let intermediates?:
                                defer { extendLifetime(intermediates) }
                                _ = try context.startTask(toRender: image, from: region, to: target, at: .zero).waitUntilCompleted()
                                return nil
                            }
                        }
                    }
                }
            }
            try RenderingError.checkCancellation()
            switch shortage {
            case nil:
                try await readImage { [self] () throws(RenderingError) in
                    try RenderingError.bridging(as: RenderingError.unwritten) { try storage.withLock { data in _ = try file.writeAll(data.prefix(size)) } }
                }
                return rows.upperBound == height ? nil : (rows.upperBound..<height).prefix(rows.count)
            case let peak?:
                let previous = storage.withLock { data in
                    defer { data.removeAll() }
                    return data.count
                }
                let room = available - row
                try RenderingError.require(previous > row, peak > room ? .capacity(peak, limit: room) : .workingSet(bytes: peak, limit: room))
                return rows.prefix(max(1, rows.count / 2))
            }
        }

        var rows = (0..<height).prefix(capacity / row)
        while let next = try await render(rows) { rows = next }
    }
}

// --- [SIZES] ---------------------------------------------------------------------------

extension CGSize {
    package func fittedPixels(longestSide: Int) throws(RenderingError) -> (width: Int, height: Int) {
        try RenderingError.require(longestSide > 0 && width > 0 && height > 0 && width.isFinite && height.isFinite, .parameters)
        return try scaledPixels(by: min(1, CGFloat(longestSide) / max(width, height)))
    }

    func scaledPixels(by scale: CGFloat) throws(RenderingError) -> (width: Int, height: Int) {
        switch (Int(exactly: (width * scale).rounded()), Int(exactly: (height * scale).rounded())) {
        case (let w?, let h?): (max(1, w), max(1, h))
        default: throw .unmet(.region)
        }
    }
}

extension CGRect {
    var hasFinitePixels: Bool { size.width > 0 && size.height > 0 && !isInfinite && minX.isFinite && minY.isFinite && maxX.isFinite && maxY.isFinite }

    package func finitePixelExtent() throws(RenderingError) -> (integral: CGRect, width: Int, height: Int) {
        try RenderingError.require(hasFinitePixels, .region)
        let rounded = integral
        return switch (Int(exactly: rounded.width), Int(exactly: rounded.height)) {
        case (let width?, let height?) where width > 0 && height > 0 && rounded.hasFinitePixels: (rounded, width, height)
        default: throw .unmet(.region)
        }
    }

    func selecting(_ topLeftRegion: CGRect?) -> CGRect {
        topLeftRegion.map { region in
            let local = region.hasFinitePixels ? region.intersection(CGRect(origin: .zero, size: size)).integral : .null
            return local.hasFinitePixels ? CGRect(x: minX + local.minX, y: maxY - local.maxY, width: local.width, height: local.height) : .null
        } ?? self
    }
}

extension CIImage {
    static func composite(_ images: ArraySlice<CIImage>) -> CIImage {
        let middle = images.startIndex + images.count / 2
        return switch images.count {
        case 0: .empty()
        case 1: images[images.startIndex]
        default: composite(images[..<middle]).composited(over: composite(images[middle...]))
        }
    }

    package func fitted(longestSide: Int) throws(RenderingError) -> (image: CIImage, width: Int, height: Int) {
        let bounds = try extent.finitePixelExtent().integral
        let (width, height) = try bounds.size.fittedPixels(longestSide: longestSide)
        let target = CGRect(x: 0, y: 0, width: width, height: height)
        let transform = CGAffineTransform(translationX: -bounds.minX, y: -bounds.minY)
        let scale = CGAffineTransform(scaleX: target.width / bounds.width, y: target.height / bounds.height)
        let image = extent == target ? self : clampedToExtent().transformed(by: transform.concatenating(scale), highQualityDownsample: target.size != bounds.size).cropped(to: target)
        return (image, width, height)
    }
}

// --- [RENDERING]

extension CIRenderDestination { func store(in space: CGColorSpace?, alpha: CIRenderDestinationAlphaMode) { (colorSpace, alphaMode, isFlipped) = (space, alpha, true) } }

extension CIContext {
    package func floatPixels(
        of image: CIImage, in bounds: CGRect, colorSpace: CGColorSpace? = nil, alphaMode: CIRenderDestinationAlphaMode = .premultiplied, within memory: PixelBudget = .memory
    ) async throws(RenderingError) -> [SIMD4<Float>] {
        try await samples(SIMD4<Float>.self, of: image, in: bounds, format: .RGBAf, within: memory) { destination in destination.store(in: colorSpace, alpha: alphaMode) }
    }

    package func cgImage(
        of image: CIImage, in bounds: CGRect, format: CIFormat, colorSpace: CGColorSpace?, calculatesHDRStats: Bool = false, within memory: PixelBudget = .memory, holding held: Reservation? = nil
    ) async throws(RenderingError) -> CGImage {
        let (_, width, height) = try bounds.finitePixelExtent()
        let bytesPerPixel = try RenderingError.require(format.bytesPerPixel, or: .unmet(.parameters))
        let reservation = try await memory.reserve(memory.admit(width: width, height: height, bytesPerPixel: bytesPerPixel), unless: held)
        return try await ImageResources.bitmaps.run(on: .global(qos: .userInitiated)) { [self] () throws(RenderingError) in
            defer { extendLifetime(reservation) }
            let rendered = createCGImage(image, from: bounds, format: format, colorSpace: colorSpace, deferred: false, calculateHDRStats: calculatesHDRStats)
            return try RenderingError.require(rendered, or: .renderFailed(nil))
        }
    }

    func samples<Sample: BitwiseCopyable & Sendable>(
        _: Sample.Type, perPixel count: Int = 1, of image: CIImage, in bounds: CGRect, format: CIFormat, within memory: PixelBudget = .memory, holding held: Reservation? = nil,
        configure: @escaping @Sendable (CIRenderDestination) throws(RenderingError) -> Void
    ) async throws(RenderingError) -> [Sample] {
        let (region, width, height) = try bounds.finitePixelExtent()
        let stride = try RenderingError.require(format.bytesPerPixel, or: .unmet(.parameters))
        try RenderingError.require(Int128(count) * Int128(MemoryLayout<Sample>.stride) == Int128(stride), .parameters)
        let reservation = try await memory.reserve(memory.admit(width: width, height: height, bytesPerPixel: stride), unless: held)
        return try await ImageResources.bitmaps.run(on: .global(qos: .userInitiated)) { [self] () throws(RenderingError) in
            defer { extendLifetime(reservation) }
            return try RenderingError.bridging(as: RenderingError.renderFailed) {
                try unsafe [Sample](unsafeUninitializedCapacity: width * height * count) { samples, initialized in
                    let destination = unsafe CIRenderDestination(
                        bitmapData: UnsafeMutableRawPointer(samples.baseAddress.unsafelyUnwrapped), width: width, height: height, bytesPerRow: width * stride, format: format)
                    try configure(destination)
                    _ = try startTask(toRender: image, from: region, to: destination, at: .zero).waitUntilCompleted()
                    initialized = width * height * count
                }
            }
        }
    }
}
