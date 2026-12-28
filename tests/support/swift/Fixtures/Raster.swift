public import CoreGraphics
internal import MemberwiseInit

// --- [TYPES] ---------------------------------------------------------------------------

public struct Raster<Value> {
    public let width: Int
    public let height: Int
    public let values: [Value]

    public init(width: Int, height: Int, values: [Value]) {
        precondition(values.count == width * height, "\(values.count) values fill no raster of \(width) by \(height)")
        (self.width, self.height, self.values) = (width, height, values)
    }

    public init(width: Int, height: Int, _ value: (_ x: Int, _ y: Int) -> Value) {
        let values = (0..<(width * height)).map { index in
            let (y, x) = index.quotientAndRemainder(dividingBy: width)
            return value(x, y)
        }
        self.init(width: width, height: height, values: values)
    }

    public subscript(x: Int, y: Int) -> Value {
        precondition(0..<width ~= x && 0..<height ~= y, "(\(x), \(y)) is outside \(width) by \(height)")
        return values[y * width + x]
    }

    public func map<Output>(_ transform: (Value) -> Output) -> Raster<Output> { Raster<Output>(width: width, height: height, values: values.map(transform)) }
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
        Self(width: width, height: height, values: zip(values, reference.values).map { value, target in value.snapped(to: target, within: tolerance) })
    }
}

extension Raster where Value: SIMD, Value.Scalar: FloatingPoint {
    public func snapped(to reference: Self, within tolerance: Value.Scalar) -> Self {
        Self(width: width, height: height, values: zip(values, reference.values).map { value, target in value.snapped(to: target, within: tolerance) })
    }
}

// --- [DIFFERENCE] ----------------------------------------------------------------------

@MemberwiseInit(.public) public struct RasterDifference: Equatable, Sendable {
    public let share: Double
    public let densestPatch: Double
}

extension Raster where Value: SIMD, Value.Scalar: FixedWidthInteger & UnsignedInteger {
    public func difference(from reference: Self, within tolerance: Value.Scalar, patch: Int = 32) -> RasterDifference {
        precondition(width == reference.width && height == reference.height, "\(width) by \(height) and \(reference.width) by \(reference.height) share no pixels")
        let changed: [UInt8] = zip(values, reference.values).map { value, target in value.maximumDifference(from: target) > tolerance ? 1 : 0 }
        let differing = changed.count { $0 != 0 }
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
        let context = try CGContext.bitmap(width, height, space, layout, bitsPerComponent: bitsPerComponent, bytesPerRow: 0)
        context.setFillColor(fill)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        draw(context)
        return try context.image()
    }
}

extension CGBitmapInfo { public static let rgba8 = CGBitmapInfo(alpha: .premultipliedLast, byteOrder: .order32Big) }

extension Raster<SIMD4<UInt8>> {
    public init(_ image: CGImage, in space: CFString = CGColorSpace.sRGB) throws(AllocationError) {
        let (width, height) = (image.width, image.height)
        let context = try CGContext.bitmap(width, height, space, .rgba8, bitsPerComponent: 8, bytesPerRow: width * MemoryLayout<SIMD4<UInt8>>.stride)
        context.contentToneMappingInfo = .none
        context.setBlendMode(.copy)
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        let bytes = unsafe UnsafeRawBufferPointer(start: context.data, count: width * height * MemoryLayout<SIMD4<UInt8>>.stride)
        self.init(width: width, height: height, values: withExtendedLifetime(context) { unsafe Array(bytes.bindMemory(to: SIMD4<UInt8>.self)) })
    }

    public func image(in space: CFString = CGColorSpace.sRGB) throws(AllocationError) -> CGImage {
        let context = try CGContext.bitmap(width, height, space, .rgba8, bitsPerComponent: 8, bytesPerRow: width * MemoryLayout<SIMD4<UInt8>>.stride)
        values.withUnsafeBytes { bytes in unsafe context.data.map { start in unsafe UnsafeMutableRawBufferPointer(start: start, count: bytes.count).copyMemory(from: bytes) } }
        return try context.image()
    }
}

extension CGContext {
    fileprivate func image() throws(AllocationError) -> CGImage {
        switch makeImage() {
        case let image?: image
        case nil: throw .image(width: width, height: height)
        }
    }

    fileprivate static func bitmap(_ width: Int, _ height: Int, _ space: CFString, _ layout: CGBitmapInfo, bitsPerComponent: Int, bytesPerRow: Int) throws(AllocationError) -> CGContext {
        let context = CGColorSpace(name: space).flatMap { space in
            unsafe CGContext(data: nil, width: width, height: height, bitsPerComponent: bitsPerComponent, bytesPerRow: bytesPerRow, space: space, bitmapInfo: layout)
        }
        return switch context {
        case let context?: context
        case nil: throw .image(width: width, height: height)
        }
    }
}
