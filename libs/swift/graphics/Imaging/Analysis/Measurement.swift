public import Color
public import ImagingLayout
internal import MemberwiseInit
@unsafe @preconcurrency public import Metal
public import Rendering
public import ShadingLayout
public import simd

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct PictureMeasurement: Sendable {
    @MemberwiseInit(.public) public struct Ranks: Sendable {
        public var shares: [Float]
        public var order: imaging_ranks_order = .ranged
        public var takesLanes = false
    }

    @MemberwiseInit(.public) public struct Scope: Sendable {
        public var drawing: imaging_scope_drawing
        public var marks: [imaging_scope_mark] = []
        public var size: SIMD2<Int> = .zero
    }

    private struct Parts {
        var followed = Imaging_followed()
        var palette = imaging_palette()
        var tiles = imaging_tiles()
        var patches = imaging_patches()
        var sum = imaging_running_sum()
    }

    public var rows: [Imaging_measured]
    public var isSingleColumn = false
    public var followed: Imaging_followed? = nil
    public var ranks: Ranks? = nil
    public var palette: imaging_palette? = nil
    public var scope: Scope? = nil
    public var tiles: imaging_tiles? = nil
    public var patches: imaging_patches? = nil
    public var sum: imaging_running_sum? = nil

    // --- [PLANS]

    public func plan(
        of picture: any MTLTexture, reading: [imaging_measurement_role: Pass.Plan.Resource] = [:], writing: [imaging_measurement_role: Pass.Plan.Resource] = [:],
        making: Set<imaging_measurement_role> = [], stream: Pass.Plan.Stream? = nil
    ) -> Pass.Plan {
        let read = reading.merging([.picture: .texture(picture)]) { _, scene in scene }
        return Pass.Plan(
            size: SIMD2(picture.width, picture.height), reading: read.mapValues(Optional.some), writing: writing, making: making, stream: stream, library: .imaging
        ) { request, storage, size, refusal in
            unsafe withRecord { record in unsafe imaging_measurement_plan(record, request, storage, size, refusal) }
        }
    }

    public static func digest(of picture: any MTLTexture, using renderer: Renderer) async throws(RenderingError) -> SIMD4<UInt32> {
        let words = try renderer.device.buffer(copying: SIMD4<UInt32>.zero)
        _ = try await renderer.run([.plan(Self(rows: [.init()]).plan(of: picture, writing: [.digest: .buffer(words)]))])
        return unsafe words.contents().load(as: SIMD4<UInt32>.self)
    }

    private func withRecord(_ body: (UnsafePointer<imaging_measurement>) -> Int) -> Int {
        let parts = Parts(followed: followed ?? .init(), palette: palette ?? .init(), tiles: tiles ?? .init(), patches: patches ?? .init(), sum: sum ?? .init())
        let (shares, marks) = (ranks?.shares ?? [], scope?.marks ?? [])
        return unsafe rows.withUnsafeBufferPointer { rows in
            unsafe shares.withUnsafeBufferPointer { shares in
                unsafe marks.withUnsafeBufferPointer { marks in
                    unsafe withUnsafePointer(to: parts) { parts in
                        let ranked = unsafe shares.baseAddress.map { first in
                            unsafe imaging_ranks(shares: first, count: shares.count, order: ranks?.order ?? .ranged, lanes: ranks?.takesLanes == true ? 1 : 0)
                        }
                        let view = unsafe imaging_scope_view(
                            drawing: scope?.drawing ?? .init(), marks: marks.baseAddress, mark_count: marks.count, width: UInt32(scope?.size.x ?? 0), height: UInt32(scope?.size.y ?? 0))
                        return unsafe withUnsafePointer(to: view) { view in
                            unsafe [ranked].compactMap(\.self).withUnsafeBufferPointer { ranked in
                                unsafe withUnsafePointer(
                                    to: imaging_measurement(
                                        rows: rows.baseAddress.unsafelyUnwrapped, row_count: rows.count, single: isSingleColumn ? 1 : 0, followed: followed == nil ? nil : parts.pointer(to: \.followed),
                                        ranks: ranks == nil ? nil : ranked.baseAddress, palette: palette == nil ? nil : parts.pointer(to: \.palette), scope: scope == nil ? nil : view,
                                        tiles: tiles == nil ? nil : parts.pointer(to: \.tiles), patches: patches == nil ? nil : parts.pointer(to: \.patches),
                                        sum: sum == nil ? nil : parts.pointer(to: \.sum)), body)
                            }
                        }
                    }
                }
            }
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension imaging_measures {
    public static let channels = Self(x: .red, y: .green, z: .blue, w: .light)
    public static let levels = Self(x: .light, y: .peak, z: .least, w: .spread)
}

extension Imaging_measured {
    public init(_ measures: imaging_measures, of picture: any MTLTexture, light: SIMD3<Float> = Gamut.sRGB.luminanceWeights, alpha: metal_pixel_alpha = .premultiplied) {
        self.init()
        (self.measures, self.light, self.alpha) = (measures, Light_weights(light), alpha)
        region = Sample_region(left: 0, top: 0, right: Int32(picture.width), bottom: Int32(picture.height))
    }
}

extension imaging_scope {
    public static func histogram(of pixels: Imaging_measured, bins: Int, perStop: Float, from start: Float = 1, toe: Float = 1) -> Self {
        Self(
            kind: .histogram, columns: UInt32(bins), rows: 1, planes: UInt32(imaging_scope_planes), levels: .init(stops: 1, start: start, bins: perStop, toe: toe), to_plane: .init(), seed: 0,
            pixels: pixels)
    }

    public static func waveform(of pixels: Imaging_measured, size: SIMD2<Int>) -> Self {
        Self(
            kind: .waveform, columns: UInt32(size.x), rows: UInt32(size.y), planes: UInt32(imaging_scope_planes), levels: .init(stops: 0, start: 0, bins: Float(size.y), toe: 0), to_plane: .init(),
            seed: 0, pixels: pixels)
    }

    public static func vectorscope(of pixels: Imaging_measured, size: SIMD2<Int>, toYPbPr transform: metal_packed_float4x4, magnification: Float) -> Self {
        plane(of: pixels, size: size, placing: transform, by: simd_float4x4(.zero, SIMD4(magnification, 0, 0, 0), SIMD4(0, magnification, 0, 0), SIMD4(0.5, 0.5, 0, 1)))
    }

    public static func chromaticity(of pixels: Imaging_measured, size: SIMD2<Int>, toXYZ transform: metal_packed_float4x4) -> Self {
        plane(of: pixels, size: size, placing: transform, by: simd_float4x4(SIMD4(1, 0, 0, 1), SIMD4(0, 1, 0, 1), SIMD4(0, 0, 0, 1), .zero))
    }

    private static func plane(of pixels: Imaging_measured, size: SIMD2<Int>, placing color: metal_packed_float4x4, by place: simd_float4x4) -> Self {
        let columns = (place * simd_float4x4(color.rows.0, color.rows.1, color.rows.2, color.rows.3)).columns
        return Self(
            kind: .plane, columns: UInt32(size.x), rows: UInt32(size.y), planes: 1, levels: .init(), to_plane: .init(rows: (columns.0, columns.1, columns.2, columns.3)), seed: 0, pixels: pixels)
    }
}
