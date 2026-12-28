public import CoreGraphics
internal import MemberwiseInit

// --- [TYPES] ---------------------------------------------------------------------------

public struct Raster<Value> {
    public let width: Int
    public let height: Int
    public let values: [Value]

    public init(width: Int, height: Int, values: [Value]) {
        precondition(values.count == Self.area(width, height), "\(values.count) values fill no raster of \(width) by \(height)")
        (self.width, self.height, self.values) = (width, height, values)
    }

    public init(width: Int, height: Int, _ value: (_ x: Int, _ y: Int) -> Value) {
        (self.width, self.height) = (width, height)
        values = (0..<Self.area(width, height)).map { index in
            let (y, x) = index.quotientAndRemainder(dividingBy: width)
            return value(x, y)
        }
    }

    private static func area(_ width: Int, _ height: Int) -> Int {
        let (area, overflow) = width.multipliedReportingOverflow(by: height)
        precondition(width >= 0 && height >= 0 && !overflow, "Invalid raster extent \(width) by \(height)")
        return area
    }

    public subscript(x: Int, y: Int) -> Value {
        precondition(0..<width ~= x && 0..<height ~= y, "(\(x), \(y)) is outside \(width) by \(height)")
        return values[y * width + x]
    }

    public func map<Output>(_ transform: (Value) -> Output) -> Raster<Output> { Raster<Output>(width: width, height: height, values: values.map(transform)) }

    private func paired(with reference: Self) -> Zip2Sequence<[Value], [Value]> {
        precondition(width == reference.width && height == reference.height, "Raster extents differ, \(width) by \(height) and \(reference.width) by \(reference.height)")
        return zip(values, reference.values)
    }
}

extension Raster: Sendable where Value: Sendable {}
extension Raster: Equatable where Value: Equatable {}

// --- [TOLERANCE] -----------------------------------------------------------------------

extension SIMD where Scalar: FixedWidthInteger & UnsignedInteger {
    public func maximumDifference(from other: Self) -> Scalar { (pointwiseMax(self, other) &- pointwiseMin(self, other)).max() }
    public func snapped(to reference: Self, within tolerance: Scalar) -> Self { maximumDifference(from: reference) > tolerance ? self : reference }
}

extension SIMD where Scalar: FloatingPoint {
    public func snapped(to reference: Self, within tolerance: Scalar) -> Self { all(((self - reference) .<= tolerance) .& ((reference - self) .<= tolerance)) ? reference : self }
}

extension Raster where Value: SIMD, Value.Scalar: FixedWidthInteger & UnsignedInteger {
    public func snapped(to reference: Self, within tolerance: Value.Scalar) -> Self {
        Self(width: width, height: height, values: paired(with: reference).map { value, target in value.snapped(to: target, within: tolerance) })
    }
}

extension Raster where Value: SIMD, Value.Scalar: FloatingPoint {
    public func snapped(to reference: Self, within tolerance: Value.Scalar) -> Self {
        Self(width: width, height: height, values: paired(with: reference).map { value, target in value.snapped(to: target, within: tolerance) })
    }
}

// --- [DIFFERENCE] ----------------------------------------------------------------------

@MemberwiseInit(.public) public struct RasterDifference: Equatable, Sendable {
    public let share: Double
    public let densestPatch: Double
}

extension Raster where Value: SIMD, Value.Scalar: FixedWidthInteger & UnsignedInteger {
    public func difference(from reference: Self, within tolerance: Value.Scalar, patch: Int = 32) -> RasterDifference {
        let changed: [UInt8] = paired(with: reference).map { value, target in value.maximumDifference(from: target) > tolerance ? 1 : 0 }
        let differing = changed.count { $0 != 0 }
        let (width, height) = changed.isEmpty ? (0, 0) : (self.width, self.height)
        let side = max(1, patch)
        let (across, down) = (min(width, side), min(height, side))
        func peak(_ columns: [Int]) -> Int {
            let first = columns.prefix(across).reduce(0, +)
            return (across..<width).reduce((sum: first, peak: first)) { window, x in
                let sum = window.sum - columns[x - across] + columns[x]
                return (sum, max(window.peak, sum))
            }.peak
        }
        let first = (0..<width).map { x in (0..<down).reduce(0) { sum, y in sum + Int(changed[y * width + x]) } }
        let densest = (down..<height).reduce((columns: first, peak: peak(first))) { band, y in
            let columns = band.columns.indices.map { x in band.columns[x] - Int(changed[(y - down) * width + x]) + Int(changed[y * width + x]) }
            return (columns, max(band.peak, peak(columns)))
        }.peak
        return RasterDifference(share: Double(differing) / Double(max(1, values.count)), densestPatch: Double(densest) / Double(max(1, across * down)))
    }
}

// --- [IMAGES] --------------------------------------------------------------------------

extension CGImage {
    public static func drawn(
        width: Int, height: Int, space: CFString = CGColorSpace.sRGB, layout: CGBitmapInfo = .rgba8, bitsPerComponent: Int = 8, fill: CGColor = .clear, _ draw: (CGContext) -> Void = { _ in }
    ) throws(AllocationError) -> CGImage {
        let context = try CGContext.bitmap(width, height, space, layout, bitsPerComponent: bitsPerComponent)
        context.saveGState()
        context.contentToneMappingInfo = .none
        context.setBlendMode(.copy)
        context.setFillColor(fill)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        context.restoreGState()
        draw(context)
        return try context.image()
    }
}

extension CGBitmapInfo { public static let rgba8 = CGBitmapInfo(alpha: .premultipliedLast, byteOrder: .order32Big) }

extension Raster<SIMD4<UInt8>> {
    public init(_ image: CGImage, in space: CFString = CGColorSpace.sRGB) throws(AllocationError) {
        let (width, height) = (image.width, image.height)
        let pixels = try unsafe Self.withBitmap(width, height, space) { context, bytes in
            context.contentToneMappingInfo = .none
            context.setBlendMode(.copy)
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            return unsafe [Value](unsafeUninitializedCapacity: width * height) { pixels, initialized in
                unsafe UnsafeMutableRawBufferPointer(pixels).copyMemory(from: UnsafeRawBufferPointer(bytes))
                initialized = width * height
            }
        }
        self.init(width: width, height: height, values: pixels)
    }

    public func image(in space: CFString = CGColorSpace.sRGB) throws(AllocationError) -> CGImage {
        try unsafe Self.withBitmap(width, height, space) { context, destination throws(AllocationError) in
            values.withUnsafeBytes { bytes in unsafe destination.copyMemory(from: bytes) }
            return try context.image()
        }
    }

    @unsafe private static func withBitmap<Output>(
        _ width: Int, _ height: Int, _ space: CFString, _ body: (CGContext, UnsafeMutableRawBufferPointer) throws(AllocationError) -> Output
    ) throws(AllocationError) -> Output {
        let stride = MemoryLayout<Value>.stride
        let context = try CGContext.bitmap(width, height, space, .rgba8, bitsPerComponent: UInt8.bitWidth, pixelStride: stride)
        defer { withExtendedLifetime(context) {} }
        return switch unsafe context.data {
        case let start? where context.bitsPerPixel == stride * UInt8.bitWidth && context.bytesPerRow == width * stride:
            try unsafe body(context, UnsafeMutableRawBufferPointer(start: start, count: context.bytesPerRow * height))
        default: throw .image(width: width, height: height)
        }
    }
}

extension CGContext {
    fileprivate func image() throws(AllocationError) -> CGImage {
        switch makeImage() {
        case let image?: image
        case nil: throw .image(width: width, height: height)
        }
    }

    fileprivate static func bitmap(_ width: Int, _ height: Int, _ space: CFString, _ layout: CGBitmapInfo, bitsPerComponent: Int, pixelStride: Int = 0) throws(AllocationError) -> CGContext {
        let bytesPerRow =
            switch (width, height, bitsPerComponent) {
            case (1..., 1..., 1...) where pixelStride <= Int.max / width / height: width * pixelStride
            default: throw AllocationError.image(width: width, height: height)
            }
        let context = CGColorSpace(name: space).flatMap { space in
            unsafe CGContext(data: nil, width: width, height: height, bitsPerComponent: bitsPerComponent, bytesPerRow: bytesPerRow, space: space, bitmapInfo: layout)
        }
        return switch context {
        case let context?: context
        case nil: throw .image(width: width, height: height)
        }
    }
}
