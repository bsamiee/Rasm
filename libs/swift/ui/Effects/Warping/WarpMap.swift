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

        var isWhole: Bool {
            switch self {
            case .grid(let texels, let columns): columns > 0 && !texels.isEmpty && texels.count.isMultiple(of: columns)
            case .picture, .light, .field: true
            }
        }

        var authoredColors: [EffectColor] {
            switch self {
            case .picture(let picture): picture.authoredColors
            case .field(let followed, _): followed.authoredColors
            case .grid, .light: []
            }
        }

        var drivers: EffectDriver {
            switch self {
            case .picture(let picture): picture.drivers
            case .field(let followed, _): followed.field.drivers
            case .grid, .light: []
            }
        }
    }

    let record: String
    private let layout: RecordLayout
    private let authored: @Sendable (_ share: Varying, Warp.Border, _ followed: [AuthoredRecord.Member], _ held: (any MTLTexture)?) -> AuthoredRecord
    let rows: Int
    let picture: FieldPicture?
    let needsTexture: Bool
    let measures: PictureWindows.Reach?
    let refusals: [RenderingError.Refusal]
    var held: (any MTLTexture)?
    private var followed: [AuthoredRecord.Member] = []
    private(set) var refusal: RenderingError?
}

extension WarpMap {
    public init<Record: WarpRecord & BitwiseCopyable>(_ record: Record, members: [FieldMember<Record>] = [], refusals: [RenderingError.Refusal] = []) {
        self.init(Record.kind, record, header: \.map, members: members, refusals: refusals)
    }

    public init<Row: WarpRow & BitwiseCopyable>(_ rows: some Collection<Row>, members: [FieldMember<imaging_warp_rows>] = []) {
        let count = rows.count
        let held = count <= Int(imaging_warp_most_rows) ? Array(rows) : []
        self.init(Row.kind, imaging_warp_rows(map: .init(), count: UInt32(held.count)), header: \.map, members: members, rows: count) { head, _ in head.followed(by: RecordRows(held)) }
    }

    public init(_ motion: imaging_warp_motion, in picture: FieldPicture, members: [FieldMember<imaging_warp_motion>] = []) {
        self.init(.motion, motion, header: \.map, members: members, picture: picture, at: \imaging_warp_motion.plane, needsTexture: true, measures: picture.source == .content ? PictureWindows.Reach.whole : nil)
    }

    public init(
        _ plane: Plane, reading: imaging_warp_reading, gain: packed_float4x4 = .identity, farthest: SIMD2<Float> = .zero, sampling: shading_texture_filter = .linear, in frame: EffectFrame,
        members: [FieldMember<imaging_warp_picture>] = []
    ) {
        @Sendable func placed(_ size: SIMD2<UInt32>, _ source: effect_plane_source, _ level: Varying = 0) -> AuthoredRecord {
            AuthoredRecord(effect_plane(width: size.x, height: size.y, source: source, level: Float(level.value)), level.members(at: \.level))
        }
        func cells(_ side: CGFloat) -> SIMD2<UInt32>? {
            let step = simd_max(SIMD2(repeating: Float(side)), frame.pixelSize.extent)
            let size = (frame.bounds.size.extent / step).rounded(.up)
            return switch (UInt32(exactly: size.x), UInt32(exactly: size.y)) {
            case (let x?, let y?) where side.isFinite && x > 0 && y > 0: SIMD2(x, y)
            case (_, _): nil
            }
        }
        let unmeasured = RenderingError.refused(.init(.invalid, at: "texel", stating: "Texels must divide the picture into a finite grid"))
        let record = imaging_warp_picture(reading, gain: gain, farthest: farthest, sampling: sampling)
        switch plane {
        case .grid(let texels, let columns):
            let fits = plane.isWhole && texels.count <= Int(UInt32.max) / MemoryLayout<SIMD4<Float>>.stride
            let size = fits ? SIMD2(UInt32(columns), UInt32(texels.count / columns)) : .zero
            self.init(.picture, record, header: \.map, members: members) { head, _ in head.followed(by: placed(size, .rows)).followed(by: RecordRows(texels)) }
            refusal = fits ? nil : .refused(.init(.unfit, at: "columns", stating: "A grid holds whole rows of its columns, and \(texels.count) texels in \(columns) columns cannot be stored"))
        case .picture(let picture):
            let (isContent, isWhole) = (picture.source == .content, picture.part == nil)
            let measured = isWhole ? PictureWindows.Reach.zero : .whole
            self.init(.picture, record, header: \.map, members: members, picture: picture, at: \imaging_warp_picture.plane, measures: isContent ? measured : nil) { head, isHeld in
                head.followed(by: placed(.zero, isHeld ? isContent && isWhole ? .drawn : .table : .image))
            }
        case .light(let texel):
            let size = cells(texel)
            self.init(.picture, record, header: \.map, members: members, measures: PictureWindows.Reach.zero) { head, _ in head.followed(by: placed(size ?? .zero, .light)) }
            refusal = size == nil ? unmeasured : nil
        case .field(let field, let texel):
            let size = cells(texel)
            self.init(.picture, record, header: \.map, members: members) { head, _ in head.followed(by: placed(size ?? .zero, .level, Varying(1, follows: field))) }
            refusal = size == nil ? unmeasured : nil
        }
    }

    init(moving moves: (any MTLTexture)?, farthest: SIMD2<Float>, measures: PictureWindows.Reach, refusals: [RenderingError.Refusal], in frame: EffectFrame) {
        let share = frame.pixelSize.extent / frame.bounds.size.extent.min()
        let record = imaging_warp_picture(.offsets, gain: .moving(by: share), farthest: farthest * share, sampling: .nearest)
        self.init(.picture, record, header: \.map, picture: moves.map { moves in .texture(moves) }, at: \imaging_warp_picture.plane, needsTexture: true, measures: measures, refusals: refusals) { head, _ in
            head.followed(by: RecordRows([effect_plane(width: 0, height: 0, source: .drawn, level: 0)]))
        }
    }

    private init<Record: BitwiseCopyable & Sendable>(
        _ kind: imaging_warp_map_kind, _ record: Record, header: any WritableKeyPath<Record, imaging_warp_map> & Sendable,
        members: [FieldMember<Record>] = [], rows: Int = 0, picture: FieldPicture? = nil,
        at plane: (any WritableKeyPath<Record, shading_texture_table> & Sendable)? = nil, needsTexture: Bool = false, measures: PictureWindows.Reach? = nil, refusals: [RenderingError.Refusal] = [],
        leading payload: @escaping @Sendable (_ head: AuthoredRecord, _ isHeld: Bool) -> AuthoredRecord = { head, _ in head }
    ) {
        self.init(
            record: String(describing: Record.self), layout: RecordLayout(of: Record.self),
            authored: { share, border, driven, held in
                let shares: [FieldMember<imaging_warp_map>] = share.members(at: \.share)
                let followed = driven + shares.map(\.part)
                var stated = plane.map { plane in Pass.attach(record, [(plane, held)]) } ?? record
                stated[keyPath: header] = imaging_warp_map(kind: kind, share: Float(share.value), across: border.across, down: border.down, fields: members.isEmpty && followed.isEmpty ? 0 : 1)
                return payload(followed.reduce(AuthoredRecord(stated, members)) { record, member in record.adding(member) }, held != nil)
            }, rows: rows, picture: picture?.holding(.data), needsTexture: needsTexture, measures: measures, refusals: refusals)
    }

    func step(share: Varying, border: Warp.Border) throws(RenderingError) -> AuthoredRecord { try .step([authored(share, border, followed, held)]) }

    static func refused(_ error: RenderingError, in frame: EffectFrame) -> Self { Self(.light(texel: 1), reading: .slopes, in: frame).refused(by: error) }

    func refused(by error: RenderingError) -> Self {
        var map = self
        map.refusal = error
        return map
    }

    func driven(by number: EffectNumber) -> Self {
        var map = self
        let member = number.member(of: layout)
        (map.followed, map.refusal) = (followed + [member].compactMap(\.self), refusal ?? (member == nil ? number.absent : nil))
        return record == number.record ? map : self
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension AuthoredRecord {
    static func step(_ parts: some Collection<Self>) throws(RenderingError) -> Self {
        let stride = parts.reduce(MemoryLayout<parameter_step>.stride) { bytes, part in bytes + RecordArena.aligned(part.bytes.count) }
        let count = try UInt32(whole: stride, at: "steps")
        return parts.reduce(Self(parameter_step(stride: count, reserved: (0, 0, 0)))) { chain, part in chain.followed(by: part) }
    }
}

extension packed_float4x4 {
    init(_ matrix: simd_float3x3) {
        let (x, y, z) = matrix.columns
        self.init(rows: (SIMD4(x.x, x.y, 0, x.z), SIMD4(y.x, y.y, 0, y.z), SIMD4(0, 0, 1, 0), SIMD4(z.x, z.y, 0, z.z)))
    }
}
