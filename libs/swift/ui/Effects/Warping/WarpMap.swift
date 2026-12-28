internal import EffectsLayout
internal import Foundation
public import Imaging
public import ImagingLayout
@unsafe @preconcurrency public import Metal
public import Rendering
public import ShadingLayout
public import SwiftUI
internal import simd

// --- [TYPES] ---------------------------------------------------------------------------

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

        internal var image: Image? {
            switch self {
            case .image(let image): image
            case .grid, .texture, .light, .coverage: nil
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

    private let authored: @Sendable (_ share: Double, Following?, _ level: EffectAmount?, Warp.Border) -> AuthoredRecord
    private let level: Varying?
    internal let rows: Int
    internal let image: Image?
    internal let texture: (any MTLTexture)?
}

extension Warp {
    public struct Driven<Record: WarpRecord>: WarpStep {
        public let record: Record
        public let following: [FieldMember<Record>]
        public let border: Border
        public let share: Varying
        public let drivers: EffectDriver

        public init(_ record: Record, following: [FieldMember<Record>], border: Border = .open, share: Varying = 1, drivers: EffectDriver = []) {
            (self.record, self.following, self.border, self.share, self.drivers) = (record, following, border, share, drivers)
        }

        public func maps(in _: EffectFrame) -> [WarpMap] { [WarpMap(record, following: following)] }

        public static func == (lhs: Self, rhs: Self) -> Bool {
            AuthoredRecord(lhs.record, lhs.following) == AuthoredRecord(rhs.record, rhs.following) && (lhs.border, lhs.share, lhs.drivers) == (rhs.border, rhs.share, rhs.drivers)
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension WarpMap {
    private init<Record: BitwiseCopyable & Sendable>(
        _ kind: Warp_map_code, _ record: Record, following members: [FieldMember<Record>] = [], level: Varying? = nil, rows: Int = 0, image: Image? = nil, texture: (any MTLTexture)? = nil,
        leading payload: @escaping @Sendable (AuthoredRecord, EffectAmount?) -> AuthoredRecord = { head, _ in head }
    ) {
        self.init(
            authored: { share, following, level, border in
                let controls = members + (following.map { following in [.control(FieldControl(\Warp_map.share, following: following))] } ?? [])
                var stated = record
                withUnsafeMutableBytes(of: &stated) { bytes in
                    let map = Warp_map(kind: kind, share: Float(share), across: border.across, down: border.down, fields: controls.isEmpty ? 0 : 1)
                    unsafe bytes.storeBytes(of: map, as: Warp_map.self)
                }
                return payload(AuthoredRecord(stated, controls), level)
            }, level: level, rows: rows, image: image, texture: texture)
    }

    public init<Record: WarpRecord>(_ record: Record, following members: [FieldMember<Record>] = []) { self.init(Record.kind, record, following: members) }

    public init<Row: WarpRow>(_ rows: some Collection<Row>, following members: [FieldMember<Warp_rows>] = []) {
        let held = Array(rows)
        self.init(Row.kind, Warp_rows(map: .init(), count: UInt32(clamping: held.count)), following: members, rows: held.count) { head, _ in head.followed(by: Data(elements: held)) }
    }

    public init(_ motion: Warp_motion, in texture: any MTLTexture, following members: [FieldMember<Warp_motion>] = []) {
        self.init(.motion, Pass.attach(motion, [(\.plane, texture)]), following: members, texture: texture)
    }

    public init(
        _ plane: Plane, reading: Warp_reading, gain: metal_packed_float4x4 = .identity, farthest: SIMD2<Float> = .zero, sampling: metal_sampling_code = .linear, in frame: EffectFrame,
        following members: [FieldMember<Warp_picture>] = []
    ) {
        @Sendable func placed(_ size: SIMD2<Float>, _ source: effect_plane_source, _ level: EffectAmount? = nil) -> AuthoredRecord {
            let (level, following) = level?.control ?? (0, nil)
            let record = effect_plane(width: UInt32(size.x), height: UInt32(size.y), source: source, level: Float(level))
            return AuthoredRecord(record, following.map { following in [.varying(\.level, following: following)] } ?? [])
        }
        func cells(_ side: CGFloat) -> SIMD2<Float> { simd_max(.one, (frame.bounds.size.extent / Float(max(side, frame.context.pixelLength))).rounded(.up)) }
        let record = Pass.attach(Warp_picture(reading, gain: gain, farthest: farthest, sampling: sampling), [(\.plane, plane.texture)])
        switch plane {
        case .grid(let texels, let columns):
            let size = SIMD2(Float(columns), Float(texels.count / max(1, columns)))
            self.init(.picture, record, following: members) { head, _ in head.followed(by: placed(size, .rows)).followed(by: Data(elements: texels)) }
        case .image(let image): self.init(.picture, record, following: members, image: image) { head, _ in head.followed(by: placed(.zero, .image)) }
        case .texture(let texture): self.init(.picture, record, following: members, texture: texture) { head, _ in head.followed(by: placed(.zero, .table)) }
        case .light(let texel):
            let size = cells(texel)
            self.init(.picture, record, following: members) { head, _ in head.followed(by: placed(size, .light)) }
        case .coverage(let coverage, let texel):
            let size = cells(texel)
            self.init(.picture, record, following: members, level: Varying(1, follows: coverage)) { head, level in head.followed(by: placed(size, .level, level)) }
        }
    }

    internal func step<Failure: Error>(share: Varying, border: Warp.Border, _ amount: (Varying) throws(Failure) -> EffectAmount) throws(Failure) -> AuthoredRecord {
        let (value, following) = try amount(share).control
        let level = try level.map { level throws(Failure) in try amount(level) }
        return .step([authored(following == nil ? value : share.value, following, level, border)])
    }
}

extension AuthoredRecord {
    internal static func step(_ parts: [Self]) -> Self {
        let stride = parts.reduce(MemoryLayout<metal_step_header>.stride) { bytes, part in bytes + RecordArena.aligned(part.bytes.count) }
        return parts.reduce(Self(metal_step_header(stride: UInt32(stride), reserved: (0, 0, 0)))) { chain, part in chain.followed(by: part) }
    }
}

extension metal_packed_float4x4 {
    internal init(_ matrix: simd_float3x3) {
        let (x, y, z) = matrix.columns
        self.init(rows: (SIMD4(x.x, x.y, 0, x.z), SIMD4(y.x, y.y, 0, y.z), SIMD4(0, 0, 1, 0), SIMD4(z.x, z.y, 0, z.z)))
    }
}
