internal import EffectsLayout
internal import Foundation
public import ImagingLayout
@unsafe @preconcurrency public import Metal
internal import Rendering
public import ShadingLayout
public import SwiftUI
internal import simd

// --- [TYPES] ---------------------------------------------------------------------------

public protocol WarpRecord: BitwiseCopyable, Sendable {
    static var kind: Warp_map_code { get }
    var map: Warp_map { get set }
}

public protocol WarpRow: BitwiseCopyable, Sendable { static var kind: Warp_map_code { get } }

public struct WarpMap: Sendable {
    public enum Plane: Equatable, Sendable {
        case grid([SIMD4<Float>], columns: Int)
        case image(Image)
        case texture(any MTLTexture)
        case light(texel: CGFloat)
        case coverage(Coverage, texel: CGFloat)

        internal var isWhole: Bool {
            switch self {
            case .grid(let texels, let columns): columns > 0 && !texels.isEmpty && texels.count % columns == 0
            case .image, .texture, .light, .coverage: true
            }
        }

        internal var picture: Picture? {
            switch self {
            case .image(let image): .image(image)
            case .coverage(let coverage, _): coverage.readsPicture ? .coverage(coverage) : nil
            case .grid, .texture, .light: nil
            }
        }

        internal var texture: (any MTLTexture)? {
            switch self {
            case .texture(let texture): texture
            case .grid, .image, .light, .coverage: nil
            }
        }

        public static func == (lhs: Self, rhs: Self) -> Bool {
            switch (lhs, rhs) {
            case (.grid(let left, let across), .grid(let right, let columns)): across == columns && left == right
            case (.image(let left), .image(let right)): left == right
            case (.texture(let left), .texture(let right)): left === right
            case (.light(let left), .light(let right)): left == right
            case (.coverage(let left, let near), .coverage(let right, let far)): left == right && near == far
            case (.grid, _), (.image, _), (.texture, _), (.light, _), (.coverage, _): false
            }
        }
    }

    internal enum Picture: Equatable, Sendable {
        case image(Image)
        case coverage(Coverage)

        func image(in size: CGSize) -> Image? {
            switch self {
            case .image(let image): image
            case .coverage(let coverage): coverage.picture(in: size)?.image
            }
        }
    }

    private let stated: @Sendable (Float, Warp.Border) -> Data
    private let payload: Data
    internal let rows: Int
    internal let picture: Picture?
    internal let texture: (any MTLTexture)?
}

extension WarpMap {
    private init(_ kind: Warp_map_code, payload: Data = Data(), rows: Int = 0, picture: Picture? = nil, texture: (any MTLTexture)? = nil, _ record: @escaping @Sendable (Warp_map) -> Data) {
        self.init(
            stated: { share, border in record(Warp_map(kind: kind, share: share, across: border.across, down: border.down, fields: 0)) }, payload: payload, rows: rows, picture: picture,
            texture: texture)
    }

    public init<Record: WarpRecord>(_ record: Record) {
        self.init(Record.kind) { map in
            var stated = record
            stated.map = map
            return Data(padded: stated)
        }
    }

    public init<Row: WarpRow>(_ rows: some Collection<Row>) {
        let held = Array(rows)
        self.init(Row.kind, payload: Data(elements: held), rows: held.count) { map in Data(padded: Warp_rows(map: map, count: UInt32(clamping: held.count))) }
    }

    public init(_ motion: Warp_motion, in texture: any MTLTexture) {
        self.init(.motion, texture: texture) { map in
            var stated = motion
            stated.map = map
            return Data(padded: stated)
        }
    }

    public init(_ plane: Plane, reading: Warp_reading, gain: metal_packed_float4x4 = .identity, farthest: SIMD2<Float> = .zero, in frame: EffectFrame) {
        let extent = frame.bounds.size.extent
        func measured(_ texel: CGFloat, _ source: effect_plane_source, _ field: Data = Data()) -> Data {
            let count = simd_max(.one, (extent / Float(max(texel, frame.context.pixelLength))).rounded(.up))
            return Data(padded: effect_plane(width: UInt32(count.x), height: UInt32(count.y), source: source, reserved: 0), payload: field)
        }
        let payload =
            switch plane {
            case .grid(let texels, let columns):
                Data(padded: effect_plane(width: UInt32(columns), height: UInt32(texels.count / max(1, columns)), source: .rows, reserved: 0), payload: Data(elements: texels))
            case .image, .texture: Data(padded: effect_plane(width: 0, height: 0, source: .image, reserved: 0))
            case .light(let texel): measured(texel, .light)
            case .coverage(let coverage, let texel): measured(texel, .coverage, Data(elements: [coverage.record(at: frame.context.time)]))
            }
        self.init(.picture, payload: payload, picture: plane.picture, texture: plane.texture) { map in
            Data(padded: Warp_picture(map: map, reading: reading, plane: .init(handle: 0), gain: gain, farthest: farthest, sampling: .linear, reach: 1, carried: 0, reserved: 0))
        }
    }

    internal func step(share: Varying, border: Warp.Border, at time: Double) -> Data {
        var amount = share.record(at: time)
        let record = stated(amount.value, border)
        amount.value = 1
        let body = record + Data(padding: payload) + Data(elements: [amount])
        return Data(elements: [metal_step_header(stride: UInt32(MemoryLayout<metal_step_header>.stride + body.count), reserved: (0, 0, 0))]) + body
    }
}

// --- [RECORDS]

extension Warp_homography: WarpRecord { public static var kind: Warp_map_code { .homography } }
extension Warp_lens: WarpRecord { public static var kind: Warp_map_code { .lens } }
extension Warp_polar: WarpRecord { public static var kind: Warp_map_code { .polar } }
extension Warp_waves: WarpRecord { public static var kind: Warp_map_code { .waves } }
extension Warp_turbulence: WarpRecord { public static var kind: Warp_map_code { .turbulence } }
extension Warp_edges: WarpRecord { public static var kind: Warp_map_code { .edges } }
extension Warp_ripple: WarpRow { public static var kind: Warp_map_code { .ripples } }
extension Warp_pole: WarpRow { public static var kind: Warp_map_code { .poles } }
extension Warp_stroke: WarpRow { public static var kind: Warp_map_code { .strokes } }
extension Warp_face: WarpRow { public static var kind: Warp_map_code { .faces } }

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Data {
    fileprivate init(padding payload: Data) {
        let alignment = MemoryLayout<metal_step_header>.stride
        self = payload + Data(count: (alignment - payload.count % alignment) % alignment)
    }
}

extension metal_packed_float4x4 {
    public static var identity: Self { Self(rows: (SIMD4(1, 0, 0, 0), SIMD4(0, 1, 0, 0), SIMD4(0, 0, 1, 0), SIMD4(0, 0, 0, 1))) }

    internal init(_ matrix: simd_float3x3) {
        let (x, y, z) = matrix.columns
        self.init(rows: (SIMD4(x.x, x.y, 0, x.z), SIMD4(y.x, y.y, 0, y.z), SIMD4(0, 0, 1, 0), SIMD4(z.x, z.y, 0, z.z)))
    }
}
