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
        case field(Following, texel: CGFloat)

        internal var isWhole: Bool {
            switch self {
            case .grid(let texels, let columns): columns > 0 && !texels.isEmpty && texels.count % columns == 0
            case .image, .texture, .light, .field: true
            }
        }

        internal var image: Image? {
            switch self {
            case .image(let image): image
            case .grid, .texture, .light, .field: nil
            }
        }

        internal var texture: (any MTLTexture)? {
            switch self {
            case .texture(let texture): texture
            case .grid, .image, .light, .field: nil
            }
        }

        public static func == (lhs: Self, rhs: Self) -> Bool {
            switch (lhs, rhs) {
            case (.grid(let left, let across), .grid(let right, let columns)): across == columns && left == right
            case (.image(let left), .image(let right)): left == right
            case (.texture(let left), .texture(let right)): left === right
            case (.light(let left), .light(let right)): left == right
            case (.field(let left, let near), .field(let right, let far)): left == right && near == far
            case (.grid, _), (.image, _), (.texture, _), (.light, _), (.field, _): false
            }
        }
    }

    private let record: String
    private let layout: RecordLayout
    private let authored: @Sendable (_ share: Varying, Warp.Border, _ controls: [FieldControl]) -> AuthoredRecord
    internal let rows: Int
    internal let image: Image?
    internal let texture: (any MTLTexture)?
    internal let refusals: [RenderingError.Refusal]
    private var controls: [FieldControl] = []
    internal private(set) var refusal: RenderingError?
}

extension Warp {
    public struct Driven<Base: WarpStep>: WarpStep {
        public let base: Base
        public let control: FieldControl
        private let record: String
        private let layout: RecordLayout

        internal init(base: Base, control: FieldControl, of record: String, in layout: RecordLayout) { (self.base, self.control, self.record, self.layout) = (base, control, record, layout) }

        public var share: Varying { base.share }
        public var border: Border { base.border }
        public var edges: Edges { base.edges }
        public var drivers: EffectDriver { base.drivers.union(control.following.field.drivers) }

        public func maps(in frame: EffectFrame) -> [WarpMap] { base.maps(in: frame).map { map in map.driven(by: control, of: record) } }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension WarpStep {
    public func varying<Record: BitwiseCopyable>(_ member: KeyPath<Record, some FieldNumber>, following: Following) -> Warp.Driven<Self> {
        Warp.Driven(base: self, control: FieldControl(member, following: following), of: String(describing: Record.self), in: RecordLayout(of: Record.self))
    }
}

extension Warp.Driven: WrappedEffect { internal var layer: EffectLayer { .control(control, of: record, place: layout.place(of: control) ?? "") } }

extension WarpMap {
    private init<Record: BitwiseCopyable & Sendable>(
        _ kind: warp_map_code, _ record: Record, members: [FieldMember<Record>] = [], rows: Int = 0, image: Image? = nil, texture: (any MTLTexture)? = nil, refusals: [RenderingError.Refusal] = [],
        leading payload: @escaping @Sendable (AuthoredRecord) -> AuthoredRecord = { head in head }
    ) {
        self.init(
            record: String(describing: Record.self), layout: RecordLayout(of: Record.self),
            authored: { share, border, driven in
                let shares = share.control.map { following in [FieldControl(\Warp_map.share, following: following)] } ?? []
                let controls = members + (driven + shares).map(FieldMember<Record>.control)
                var stated = record
                withUnsafeMutableBytes(of: &stated) { bytes in
                    let map = Warp_map(kind: kind, share: Float(share.value), across: border.across, down: border.down, fields: controls.isEmpty ? 0 : 1)
                    unsafe bytes.storeBytes(of: map, as: Warp_map.self)
                }
                return payload(AuthoredRecord(stated, controls))
            }, rows: rows, image: image, texture: texture, refusals: refusals)
    }

    public init<Record: WarpRecord & BitwiseCopyable>(_ record: Record, members: [FieldMember<Record>] = [], refusals: [RenderingError.Refusal] = []) {
        self.init(Record.kind, record, members: members, refusals: refusals)
    }

    public init<Row: WarpRow & BitwiseCopyable>(_ rows: some Collection<Row>, members: [FieldMember<Warp_rows>] = []) {
        let held = Array(rows)
        self.init(Row.kind, Warp_rows(map: .init(), count: UInt32(clamping: held.count)), members: members, rows: held.count) { head in head.followed(by: RecordRows(held)) }
    }

    public init(_ motion: Warp_motion, in texture: any MTLTexture, members: [FieldMember<Warp_motion>] = []) {
        self.init(.motion, Pass.attach(motion, [(\.plane, texture)]), members: members, texture: texture)
    }

    public init(
        _ plane: Plane, reading: warp_reading, gain: metal_packed_float4x4 = .identity, farthest: SIMD2<Float> = .zero, sampling: metal_sampling_code = .linear, in frame: EffectFrame,
        members: [FieldMember<Warp_picture>] = []
    ) {
        @Sendable func placed(_ size: SIMD2<Float>, _ source: effect_plane_source, _ level: Varying = 0) -> AuthoredRecord {
            AuthoredRecord(effect_plane(width: UInt32(size.x), height: UInt32(size.y), source: source, level: Float(level.value)), level.members(at: \.level))
        }
        func cells(_ side: CGFloat) -> SIMD2<Float> { simd_max(.one, (frame.bounds.size.extent / Float(max(side, frame.context.pixelLength))).rounded(.up)) }
        let record = Pass.attach(Warp_picture(reading, gain: gain, farthest: farthest, sampling: sampling), [(\.plane, plane.texture)])
        switch plane {
        case .grid(let texels, let columns):
            let size = SIMD2(Float(columns), Float(texels.count / max(1, columns)))
            self.init(.picture, record, members: members) { head in head.followed(by: placed(size, .rows)).followed(by: RecordRows(texels)) }
        case .image(let image): self.init(.picture, record, members: members, image: image) { head in head.followed(by: placed(.zero, .image)) }
        case .texture(let texture): self.init(.picture, record, members: members, texture: texture) { head in head.followed(by: placed(.zero, .table)) }
        case .light(let texel):
            let size = cells(texel)
            self.init(.picture, record, members: members) { head in head.followed(by: placed(size, .light)) }
        case .field(let field, let texel):
            let size = cells(texel)
            self.init(.picture, record, members: members) { head in head.followed(by: placed(size, .level, Varying(1, follows: field))) }
        }
    }

    internal func layout(of record: String) -> RecordLayout? { self.record == record ? layout : nil }

    internal func step(share: Varying, border: Warp.Border) -> AuthoredRecord { .step([authored(share, border, controls)]) }

    fileprivate func driven(by control: FieldControl, of record: String) -> Self {
        let isNamed = self.record == record
        var map = self
        map.controls += isNamed ? [control] : []
        map.refusal = isNamed ? refusal : .refused(.init(.unknown, at: record, stating: "This warp moves a picture by \(self.record) in place of the record named"))
        return map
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
