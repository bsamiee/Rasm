@unsafe @preconcurrency internal import Metal
internal import Rendering
internal import simd

// --- [TYPES] ---------------------------------------------------------------------------

struct PointRows: Sendable {
    private static let cells = 256

    let places: [SIMD3<Double>]
    var radii: [Float] = []
    var colors: [SIMD3<Float>] = []

    fileprivate func radius(within bounds: BoundingBox) -> Float {
        let step = max((bounds.maximum - bounds.minimum).max() / Double(Self.cells), .leastNormalMagnitude)
        let taken = places.reduce(into: Set<SIMD3<Int32>>()) { taken, place in taken.insert(SIMD3<Int32>((place - bounds.minimum) / step, rounding: .down)) }
        let share = Double(taken.count) / Double(max(places.count, 1))
        return Float(0.6 * step * share.squareRoot())
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension ModelFile {
    func cloud(_ rows: PointRows, named name: String, in group: ModelGroup.ID, isHidden: Bool = false) async throws(RenderingError) -> ModelCloud {
        let (bounds, count) = (BoundingBox(rows.places), rows.places.count)
        switch count > 0 && rows.places.allSatisfy({ place in place.sum().isFinite }) {
        case false: throw refusal(at: name, "holds no points in \(name), or a point that is no number")
        case true: ()
        }
        let (origin, radius) = (bounds.center, rows.radii.first ?? rows.radius(within: bounds))
        let cloud = try await splats(count, degree: .constant, from: origin, within: bounds) { range in
            (
                range.map { row in
                    let size = rows.radii.count == count ? rows.radii[row] : radius
                    return SplatCloud.Splat(center: SIMD3<Float>(rows.places[row] - origin), opacity: 1, axes: simd_float3x3(diagonal: SIMD3(repeating: size / 2)))
                }, range.map { row in SplatCloud.Harmonic(even: rows.colors.count == count ? rows.colors[row] : rows.colors.first ?? SIMD3(repeating: 0.8)) }
            )
        }
        return ModelCloud(cloud, name: name, group: group, isHidden: isHidden)
    }

    func splats(
        _ count: Int, degree: SplatCloud.Degree, from origin: SIMD3<Double>, within bounds: BoundingBox, over shares: ClosedRange<Double> = 0.5...ModelFile.share,
        making rows: @escaping @Sendable (Range<Int>) -> (splats: [SplatCloud.Splat], harmonics: [SplatCloud.Harmonic])
    ) async throws(RenderingError) -> SplatCloud {
        let splats = try device.buffer(of: SplatCloud.Splat.self, count: count, options: .storageModeShared, label: "Viewport.Splats")
        let harmonics = try device.buffer(of: SplatCloud.Harmonic.self, count: count * degree.coefficients, options: .storageModeShared, label: "Viewport.SplatHarmonics")
        try await slices(of: count, over: shares) { range in
            let made = rows(range)
            splats.write(made.splats, at: range.lowerBound)
            harmonics.write(made.harmonics, at: range.lowerBound * degree.coefficients)
        }
        return try SplatCloud(splats: splats, harmonics: harmonics, count: count, degree: degree, from: origin, within: bounds)
    }
}

extension SplatCloud.Harmonic {
    static let evenShare: Float = 0.282_094_8

    init(even color: SIMD3<Float>) { self.init((color - 0.5) / Self.evenShare) }
}

extension Float { var decodedSRGB: Float { self <= 0.040_45 ? self / 12.92 : powf((self + 0.055) / 1.055, 2.4) } }

extension SIMD3<Float> { var decodedSRGB: Self { Self(x.decodedSRGB, y.decodedSRGB, z.decodedSRGB) } }
