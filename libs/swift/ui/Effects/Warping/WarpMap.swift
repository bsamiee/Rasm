public import CoreGraphics
internal import EffectsLayout
internal import Encoding
internal import Foundation
public import Imaging
public import ImagingLayout
@unsafe @preconcurrency internal import Metal
public import ParametersLayout
public import Rendering
public import ShadingLayout
internal import simd

// --- [TYPES] ---------------------------------------------------------------------------

public struct WarpMap: Sendable {
    @TaggedCodable(tag: "kind") public enum Plane: Equatable, Sendable {
        case grid(_ texels: [SIMD4<Float>], columns: Int)
        case picture(_ picture: FieldPicture)
        case light(texel: CGFloat)
        case field(_ height: Following, texel: CGFloat)

        internal var isWhole: Bool {
            switch self {
            case .grid(let texels, let columns): columns > 0 && !texels.isEmpty && texels.count % columns == 0
            case .picture, .light, .field: true
            }
        }

        internal var drivers: EffectDriver {
            switch self {
            case .picture(let picture): picture.drivers
            case .field(let followed, _): Varying(1, follows: followed).drivers
            case .grid, .light: []
            }
        }
    }

    private let record: String
    private let layout: RecordLayout
    private let authored: @Sendable (_ share: Varying, Warp.Border, _ followed: [AuthoredRecord.Member], _ held: (any MTLTexture)?) -> AuthoredRecord
    internal let rows: Int
    internal let picture: FieldPicture?
    internal let needsTexture: Bool
    internal let measures: PictureWindows.Reach?
    internal let refusals: [RenderingError.Refusal]
    private var followed: [AuthoredRecord.Member] = []
    internal private(set) var refusal: RenderingError?
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension WarpMap {
    private init<Record: BitwiseCopyable & Sendable>(
        _ kind: imaging_warp_map_kind, _ record: Record, members: [FieldMember<Record>] = [], rows: Int = 0, picture: FieldPicture? = nil,
        at plane: (WritableKeyPath<Record, shading_texture_table> & Sendable)? = nil, needsTexture: Bool = false, measures: PictureWindows.Reach? = nil,
        refusals: [RenderingError.Refusal] = [],
        leading payload: @escaping @Sendable (_ head: AuthoredRecord, _ isHeld: Bool) -> AuthoredRecord = { head, _ in head }
    ) {
        self.init(
            record: String(describing: Record.self), layout: RecordLayout(of: Record.self),
            authored: { share, border, driven, held in
                let shares: [FieldMember<imaging_warp_map>] = share.members(at: \.share)
                let followed = driven + shares.map(\.part)
                var stated = plane.map { plane in Pass.attach(record, [(plane, held)]) } ?? record
                withUnsafeMutableBytes(of: &stated) { bytes in
                    let map = imaging_warp_map(kind: kind, share: Float(share.value), across: border.across, down: border.down, fields: members.isEmpty && followed.isEmpty ? 0 : 1)
                    unsafe bytes.storeBytes(of: map, as: imaging_warp_map.self)
                }
                return payload(followed.reduce(AuthoredRecord(stated, members)) { record, member in record.adding(member) }, held != nil)
            }, rows: rows, picture: picture?.holding(.data), needsTexture: needsTexture, measures: measures, refusals: refusals)
    }

    public init<Record: WarpRecord & BitwiseCopyable>(_ record: Record, members: [FieldMember<Record>] = [], refusals: [RenderingError.Refusal] = []) {
        self.init(Record.kind, record, members: members, refusals: refusals)
    }

    public init<Row: WarpRow & BitwiseCopyable>(_ rows: some Collection<Row>, members: [FieldMember<imaging_warp_rows>] = []) {
        let held = Array(rows)
        self.init(Row.kind, imaging_warp_rows(map: .init(), count: UInt32(clamping: held.count)), members: members, rows: held.count) { head, _ in head.followed(by: RecordRows(held)) }
    }

    public init(_ motion: imaging_warp_motion, in picture: FieldPicture, members: [FieldMember<imaging_warp_motion>] = []) {
        self.init(.motion, motion, members: members, picture: picture, at: \.plane, needsTexture: true, measures: picture.source == .content ? PictureWindows.Reach.whole : nil)
    }

    internal init(moving moves: (any MTLTexture)?, farthest: SIMD2<Float>, measures: PictureWindows.Reach, refusals: [RenderingError.Refusal], in frame: EffectFrame) {
        let share = Float(frame.context.pixelLength) / frame.bounds.size.extent.min()
        let record = imaging_warp_picture(.offsets, gain: .moving(by: SIMD2(repeating: share)), farthest: farthest * share, sampling: .nearest)
        self.init(
            .picture, record, picture: moves.map { moves in .texture(moves) }, at: \.plane, needsTexture: true, measures: measures, refusals: refusals
        ) { head, _ in head.followed(by: RecordRows([effect_plane(width: 0, height: 0, source: .drawn, level: 0)])) }
    }

    public init(
        _ plane: Plane, reading: imaging_warp_reading, gain: packed_float4x4 = .identity, farthest: SIMD2<Float> = .zero, sampling: shading_texture_filter = .linear, in frame: EffectFrame,
        members: [FieldMember<imaging_warp_picture>] = []
    ) {
        @Sendable func placed(_ size: SIMD2<Float>, _ source: effect_plane_source, _ level: Varying = 0) -> AuthoredRecord {
            AuthoredRecord(effect_plane(width: UInt32(size.x), height: UInt32(size.y), source: source, level: Float(level.value)), level.members(at: \.level))
        }
        func cells(_ side: CGFloat) -> SIMD2<Float> { simd_max(.one, (frame.bounds.size.extent / Float(max(side, frame.context.pixelLength))).rounded(.up)) }
        let record = imaging_warp_picture(reading, gain: gain, farthest: farthest, sampling: sampling)
        switch plane {
        case .grid(let texels, let columns):
            let size = SIMD2(Float(columns), Float(texels.count / max(1, columns)))
            self.init(.picture, record, members: members) { head, _ in head.followed(by: placed(size, .rows)).followed(by: RecordRows(texels)) }
        case .picture(let picture):
            let (isContent, isWhole) = (picture.source == .content, picture.part == nil)
            let measured = isWhole ? PictureWindows.Reach.none : .whole
            self.init(.picture, record, members: members, picture: picture, at: \.plane, measures: isContent ? measured : nil) { head, isHeld in
                head.followed(by: placed(.zero, isHeld ? isContent && isWhole ? .drawn : .table : .image))
            }
        case .light(let texel):
            let size = cells(texel)
            self.init(.picture, record, members: members, measures: PictureWindows.Reach.none) { head, _ in head.followed(by: placed(size, .light)) }
        case .field(let field, let texel):
            let size = cells(texel)
            self.init(.picture, record, members: members) { head, _ in head.followed(by: placed(size, .level, Varying(1, follows: field))) }
        }
    }

    internal func layout(of record: String) -> RecordLayout? { self.record == record ? layout : nil }

    internal func step(share: Varying, border: Warp.Border, holding held: [FieldPicture: any MTLTexture]) -> AuthoredRecord {
        .step([authored(share, border, followed, picture.flatMap { picture in held[picture] })])
    }

    internal func refused(by error: RenderingError) -> Self {
        var map = self
        map.refusal = error
        return map
    }

    internal func driven(by member: AuthoredRecord.Member, of record: String) -> Self {
        let isNamed = self.record == record
        var map = self
        map.followed += isNamed ? [member] : []
        map.refusal = isNamed ? refusal : .refused(.init(.unknown, at: record, stating: "This warp moves a picture by \(self.record) in place of the record named"))
        return map
    }
}

extension AuthoredRecord {
    internal static func step(_ parts: [Self]) -> Self {
        let stride = parts.reduce(MemoryLayout<parameter_step>.stride) { bytes, part in bytes + RecordArena.aligned(part.bytes.count) }
        return parts.reduce(Self(parameter_step(stride: UInt32(stride), reserved: (0, 0, 0)))) { chain, part in chain.followed(by: part) }
    }
}

extension packed_float4x4 {
    internal init(_ matrix: simd_float3x3) {
        let (x, y, z) = matrix.columns
        self.init(rows: (SIMD4(x.x, x.y, 0, x.z), SIMD4(y.x, y.y, 0, y.z), SIMD4(0, 0, 1, 0), SIMD4(z.x, z.y, 0, z.z)))
    }
}
