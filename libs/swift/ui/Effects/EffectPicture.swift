internal import Algorithms
internal import CoreGraphics
internal import EffectsLayout
internal import Encoding
internal import Foundation
internal import Imaging
@unsafe @preconcurrency internal import Metal
public import Rendering
internal import ShadingLayout
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

enum DrawnPicture: PictureSource {
    case image(Image)
    case drawing(ComputeEffectSession.Identity, @Sendable (inout GraphicsContext, CGSize) -> Void)

    static func == (lhs: Self, rhs: Self) -> Bool {
        switch (lhs, rhs) {
        case (.image(let left), .image(let right)): left == right
        case (.drawing(let left, _), .drawing(let right, _)): left == right
        case (.image, .drawing), (.drawing, .image): false
        }
    }

    func hash(into hasher: inout Hasher) {
        switch self {
        case .image: break
        case .drawing(let id, _): hasher.combine(id)
        }
    }

    func image(in size: CGSize) -> Image {
        switch self {
        case .image(let image): image
        case .drawing(_, let content): Image(size: size, colorMode: .extendedLinear) { context in content(&context, size) }
        }
    }
}

enum PictureUse {
    case picture(_ encoding: shading_color_pixel? = nil)
    case swatch(_ encoding: shading_color_pixel? = nil)
    case map(atAnySize: Bool = false)
    case labels
    case integers
    case table
}

struct PicturePart: Sendable {
    var area = SIMD4<Float>(0, 0, 1, 1)
    var samples: FieldPicture.Samples?

    static func area(of region: CGRect?, in size: SIMD2<Int>) throws(RenderingError) -> SIMD4<Float> {
        try region.map { rect throws(RenderingError) in
            let crop = try rect.region(in: size)
            let extent = SIMD2<Float>(size)
            return SIMD4(lowHalf: SIMD2(Float(crop.origin.x), Float(crop.origin.y)) / extent, highHalf: SIMD2(Float(crop.size.width), Float(crop.size.height)) / extent)
        } ?? Self().area
    }
}

extension [FieldPicture] {
    func packed(in frame: EffectFrame) throws(RenderingError) -> (image: Image?, parts: [PicturePart]) {
        let size = frame.bounds.size
        let drawn = try map { picture throws(RenderingError) -> DrawnPicture? in
            switch (picture.source, picture.holds) {
            case (.made(is FieldReading), _), (.image, .data), (.file, .data): nil
            default: try picture.drawn()
            }
        }
        let shown = drawn.compactMap { $0?.image(in: size) }
        let (width, height) = (Swift.max(size.width, 1), Swift.max(size.height, 1))
        let pitch = width + 2 * frame.pixelSize.width
        @Sendable func cell(_ index: Int) -> CGRect { CGRect(x: CGFloat(index) * pitch, y: 0, width: width, height: height) }
        let across = shown.indices.last.map { cell($0).maxX } ?? width
        let image: Image? =
            switch shown.count {
            case 0: nil
            case 1: shown[0]
            default:
                Image(size: CGSize(width: across, height: height), colorMode: .extendedLinear) { context in shown.enumerated().forEach { index, picture in context.draw(picture, in: cell(index)) } }
            }
        let places = drawn.lazy.reductions(0) { count, picture in picture == nil ? count : count + 1 }
        let parts = try zip(indices, places).map { index, place throws(RenderingError) in
            try drawn[index] == nil
                ? PicturePart(samples: RenderingError.require(self[index].numbers(in: frame, within: frame.budget.pictureTexels), or: .textureInputs))
                : PicturePart(area: SIMD4(Float(cell(place).minX / across), 0, Float(width / across), 1))
        }
        return (image, parts)
    }
}

// --- [PICTURES] ------------------------------------------------------------------------

extension effect_placement {
    func laid(_ parts: [PicturePart], chain: Data, limit: Int = Int(Int32.max)) throws(RenderingError) -> Data {
        let count = try RenderingError.require(UInt32(exactly: parts.count), or: .unmet(.parameters))
        let start = Self.chainOffset(pictures: count)
        let capacity = min(limit, Int(UInt32.max))
        try RenderingError.require(start != 0, .parameters)
        let first = Int128(start) + Int128(chain.count)
        let sizes = parts.lazy.map { $0.samples?.byteCount ?? 0 }
        let length = sizes.reduce(first) { length, size in length + Int128(size) }
        try RenderingError.require(length <= capacity, .capacity(Int(clamping: length), limit: capacity))
        var placement = self
        placement.chain = chain.isEmpty ? 0 : start
        var bytes = Data(count: Int(length))
        func copy(_ source: RawSpan, at offset: Int) {
            var destination = bytes.mutableBytes
            destination.updateSubrange(offset..<(offset + source.byteCount), copying: source)
        }
        bytes.store(placement, at: 0)
        copy(chain.bytes, at: Int(start))
        let offsets = sizes.reductions(Int(first), +)
        try zip(parts.indices, offsets).forEach { index, offset throws(RenderingError) in
            let part = parts[index]
            let width = try RenderingError.require(UInt32(exactly: part.samples?.width ?? 0), or: .unmet(.parameters))
            let height = try RenderingError.require(UInt32(exactly: part.samples?.height ?? 0), or: .unmet(.parameters))
            let row = effect_picture_part(area: part.area, texels: part.samples == nil ? 0 : UInt32(offset), width: width, height: height, lanes: UInt32(SIMD4<Float>.scalarCount))
            bytes.store(row, at: Int(Self.chainOffset(pictures: UInt32(index))))
            let texels = part.samples?.texels ?? []
            copy(texels.span.bytes, at: offset)
        }
        return bytes
    }
}

protocol EffectInput {
    var drivers: EffectDriver { get }
    var authoredColors: [EffectColor] { get }
}

extension FieldPicture: EffectInput {
    var authoredColors: [EffectColor] {
        switch source {
        case .made(let reading as FieldReading): reading.source.authoredColors
        case .made(let effect as any Effect): effect.authoredColors
        case .content, .texture, .file, .image, .made: []
        }
    }

    var drivers: EffectDriver {
        switch source {
        case .made(let reading as FieldReading): reading.drivers
        case .made(let source): source.isMoving ? .clock : []
        case .content, .texture, .file, .image: []
        }
    }

    public static func image(_ image: Image) -> Self { .made(DrawnPicture.image(image)) }

    func drawn() throws(RenderingError) -> DrawnPicture {
        switch source {
        case .made(let picture as DrawnPicture):
            try RenderingError.require(region == nil, .region)
            return picture
        case .image, .file: return .image(Image(decorative: try RenderingError.require(opened(), or: .textureInputs), scale: 1))
        case .content, .texture, .made: throw .textureInputs
        }
    }

    func rows(in frame: EffectFrame) throws(RenderingError) -> Samples? { try frame.grids == nil ? nil : numbers(in: frame, within: frame.budget.warpTexels) }

    fileprivate func numbers(in frame: EffectFrame, within most: Int) throws(RenderingError) -> Samples? {
        switch (source, frame.grids) {
        case (.made(let reading as FieldReading), let grids?):
            let whole = try grids.grid(of: reading, in: frame, within: most)
            return try part.map { rect throws(RenderingError) in
                let crop = try rect.region(in: SIMD2(whole.width, whole.height))
                let rows = (0..<crop.size.height).flatMap { row in
                    let first = (crop.origin.y + row) * whole.width + crop.origin.x
                    return whole.texels[first..<(first + crop.size.width)]
                }
                return Samples(texels: rows, width: crop.size.width)
            } ?? whole
        case (.made, _), (.content, _), (.texture, _), (.file, _), (.image, _): return try numbers(within: most)
        }
    }
}

extension Sequence where Element: EffectInput {
    var authoredColors: [EffectColor] { flatMap(\.authoredColors) }
    var drivers: EffectDriver { EffectDriver(lazy.map(\.drivers)) }
}

extension Sequence<FieldPicture> { var readsContent: Bool { contains { picture in picture.source == .content } } }

extension [FieldPicture?] {
    var shared: (picture: FieldPicture?, refusal: RenderingError?) {
        let shown = compacted()
        let first = shown.first
        return (first, shown.dropFirst().allSatisfy { $0 == first } ? nil : .distinctImages)
    }
}

extension Field { func image(in frame: EffectFrame) throws(RenderingError) -> Image { try FieldPreview(Following(self)).draw(in: frame).image(in: frame) } }

// --- [TEXTURES] ------------------------------------------------------------------------

extension MTLTexture {
    func planes() throws(RenderingError) -> any MTLTexture {
        let planes: (any MTLTexture)? = textureType == .type2DArray ? self : makeTextureView(pixelFormat: pixelFormat, textureType: .type2DArray, levels: 0..<mipmapLevelCount, slices: 0..<1)
        return try RenderingError.require(planes, or: .unmet(.textureType(.type2DArray)))
    }
}

extension PassGraph {
    mutating func picture(of mask: Following, over textures: EffectTextures, in frame: EffectFrame) throws(RenderingError) -> any MTLTexture {
        let target = textures.destination
        switch mask.field.record.pictures.first?.source {
        case .texture(let held)? where mask == .picture(.texture(held), lane: .x) && held.extent == target.extent && frame.margin == .zero && !StorageIdentity.overlaps(held, target):
            try RenderingError.requireMatchingExtent([held], target)
            try RenderingError.require(held.allows(.shaderRead), .textureUsage(.shaderRead))
            return held
        default: return try picture(of: mask.answered, over: textures, format: .r16Float, in: frame)
        }
    }

    mutating func whole(_ picture: FieldPicture, over textures: EffectTextures, in frame: EffectFrame) throws(RenderingError) -> any MTLTexture {
        try RenderingError.require(textures.destination.device === commandQueue.device, .sameDevice)
        let source = try picture.source == .content ? FieldPicture.Source.texture(textures.content()) : picture.source
        let full = FieldPicture(source, holds: picture.holds, page: picture.page, region: picture.part == nil ? picture.region : nil)
        return try full.texture(on: textures.destination.device) { made throws(RenderingError) in try standing(for: made, in: textures, of: frame) }
    }

    mutating func opened(_ picture: FieldPicture, as encoding: shading_color_pixel? = nil, over textures: EffectTextures, in frame: EffectFrame) throws(RenderingError) -> any MTLTexture {
        let full = try whole(picture, over: textures, in: frame)
        let held = try picture.part.map { part throws(RenderingError) in try cut(full, to: part.region(in: full.extent)) } ?? full
        let given = shading_color_pixel(space: picture.source == .content ? frame.context.destination : .extendedLinearSRGB)
        let color = picture.holds == .color && held.textureType == .type2D
        let light = try color ? sampled(held, from: given, to: encoding ?? given.stored(in: held.pixelFormat)) : held
        let overlaps = StorageIdentity.overlaps(light, textures.destination)
        try RenderingError.require(!overlaps || light.textureType == .type2D, .disjointStorage)
        return try overlaps ? cut(light, to: MTLRegionMake2D(0, 0, light.width, light.height)) : light
    }

    mutating func texture(of picture: FieldPicture?, as encoding: shading_color_pixel? = nil, over textures: EffectTextures, in frame: EffectFrame) throws(RenderingError) -> (any MTLTexture)? {
        try picture.map { picture throws(RenderingError) in try opened(picture, as: encoding, over: textures, in: frame) }
    }

    mutating func texture(
        laying picture: FieldPicture?, as encoding: shading_color_pixel? = nil, atAnySize isFree: Bool = false, sampling: field_sampling = .linear, over textures: EffectTextures, in frame: EffectFrame
    ) throws(RenderingError) -> (any MTLTexture)? {
        let light = shading_color_pixel(space: frame.context.working(for: textures.source ?? textures.destination))
        return try texture(of: picture, as: encoding ?? light, over: textures, in: frame).map { held throws(RenderingError) in
            try RenderingError.requireCompatible([held], textures.destination)
            let aligned = picture?.source == .content && picture?.part == nil || frame.margin == .zero && (isFree || held.extent == textures.destination.extent)
            let format = held.pixelFormat
            switch format.layout.sampled {
            case .uint: return try aligned ? held : labels(held, over: textures.destination, in: frame)
            case .float where aligned: return held
            case .float:
                let output = format == .r32Float ? (format.canFilter(on: held.device) ? format : .r16Float) : format.working(on: held.device)
                let place = field_placement(basis: .site, origin: .init(), turn: .init())
                return try self.picture(of: .picture(.texture(held), at: place, extent: SIMD3(frame.bounds.size.extent, 0), sampling: sampling), over: textures, format: output, in: frame)
            default: throw .unmet(.pixelFormat(.r32Float))
            }
        }
    }

    private mutating func labels(_ source: any MTLTexture, over target: any MTLTexture, in frame: EffectFrame) throws(RenderingError) -> any MTLTexture {
        try RenderingError.require(frame.isMeasured, .parameters)
        func placed(_ scene: SIMD4<Float>) throws(RenderingError) -> any MTLTexture {
            try RenderingError.require(scene.isFinite && scene.highHalf.min() > 0, .parameters)
            let output = try effectTexture(like: target, format: source.pixelFormat, label: "Effects.Labels")
            try encode(EffectLibrary.pass("effect_labels_placed", textures: [output, source], buffers: [.value(scene)]))
            return output
        }
        let pitch = frame.pixelSize.extent
        return switch frame.part {
        case let part? where Int(part.whole.x) == source.width && Int(part.whole.y) == source.height:
            try cut(source, to: MTLRegionMake2D(Int(part.origin.x), Int(part.origin.y), target.width, target.height))
        case let part?: try placed(SIMD4(Float(part.origin.x), Float(part.origin.y), Float(part.whole.x), Float(part.whole.y)))
        case nil where frame.margin == .zero: try placed(SIMD4(lowHalf: .zero, highHalf: SIMD2<Float>(target.extent)))
        case nil: try placed(SIMD4(lowHalf: -frame.margin.lowHalf / pitch, highHalf: frame.bounds.size.extent / pitch))
        }
    }

    mutating func motion(
        laying picture: FieldPicture, by field: shading_motion_field, over textures: EffectTextures, in frame: EffectFrame
    ) throws(RenderingError) -> (picture: any MTLTexture, field: shading_motion_field) {
        let held = try opened(picture.holding(.data), over: textures, in: frame)
        func laid() throws(RenderingError) -> (picture: any MTLTexture, field: shading_motion_field) {
            let (size, whole) = (SIMD2(Float(held.width), Float(held.height)), SIMD2<Float>(frame.pixels))
            let scale = shading_picture_fitted_scale(field.fit, whole, size) * size / whole
            let content = Field.picture(
                .texture(held), at: field_placement(basis: .site, origin: .init(), turn: .init()), extent: SIMD3(frame.bounds.size.extent, 0), fit: field.fit, across: .transparent_black,
                down: .transparent_black)
            var placed = field
            (placed.across, placed.down, placed.fit) = (field.across / scale, field.down / scale, .stretched)
            return (try self.picture(of: content, over: textures, format: held.pixelFormat.working(on: held.device), in: frame), placed)
        }
        return try frame.margin == .zero || picture.source == .content && picture.part == nil ? (picture: held, field: field) : laid()
    }

    mutating func textures<Role: Hashable>(
        of pictures: [Role: FieldPicture?], over textures: EffectTextures, in frame: EffectFrame, as use: (Role) -> PictureUse = { _ in .picture() }
    ) throws(RenderingError) -> [Role: any MTLTexture] {
        try pictures.compactMapKeyedValues { role, picture throws(RenderingError) -> (any MTLTexture)? in
            switch use(role) {
            case .picture(let encoding): try texture(laying: picture, as: encoding, over: textures, in: frame)
            case .swatch(let encoding): try texture(of: picture, as: encoding, over: textures, in: frame)
            case .map(let isFree): try texture(laying: picture?.holding(.data), atAnySize: isFree, over: textures, in: frame)
            case .labels: try texture(laying: picture?.holding(.data), sampling: .nearest, over: textures, in: frame)
            case .integers:
                try texture(of: picture?.holding(.data), over: textures, in: frame).map { held throws(RenderingError) in
                    try RenderingError.requireCompatible([held], textures.destination)
                    try RenderingError.require(held.pixelFormat.layout.sampled == .uint, .pixelFormat(.r32Uint))
                    return held
                }
            case .table: try texture(of: picture?.holding(.data), over: textures, in: frame)
            }
        }
    }

    mutating func cut(_ picture: any MTLTexture, to region: MTLRegion) throws(RenderingError) -> any MTLTexture {
        let first = SIMD2(region.origin.x, region.origin.y)
        let size = SIMD2(region.size.width, region.size.height)
        try RenderingError.require(picture.textureType == .type2D && region.origin.z == 0 && region.size.depth == 1, .region)
        try RenderingError.require(first.min() >= 0 && size.min() > 0 && all(size .<= (picture.extent &- first)), .region)
        try RenderingError.require(picture.device === commandQueue.device, .sameDevice)
        let target = try effectTexture(like: picture, size: size, label: "Effects.Picture", usage: .shaderRead)
        try encode(.copy(from: picture, region: region, to: target))
        return target
    }

    mutating func picture(of field: Field, over textures: EffectTextures, format: MTLPixelFormat, in frame: EffectFrame) throws(RenderingError) -> any MTLTexture {
        let target = try effectTexture(like: textures.destination, format: format, label: "Effects.Field")
        let read = field.readsContent ? textures.source : nil
        let content = try read.map { source throws(RenderingError) in try FieldPicture.texture(lightened(source, in: frame.context), holds: .color) }
        let (size, margin) = (frame.bounds.size.extent, frame.margin)
        let box = FieldBox(size + margin.lowHalf + margin.highHalf, at: -margin.lowHalf)
        let passes = try Pass.fields([FieldTarget(field, into: target)], over: box, extent: size, time: frame.context.looped(frame.context.time), content: content) { made throws(RenderingError) in
            try standing(for: made, in: textures, of: frame)
        }.passes
        try EffectLibrary.encode(passes, into: &self, label: "Effects.Field")
        return target
    }

    mutating func lightened(_ source: any MTLTexture, in context: EffectContext) throws(RenderingError) -> any MTLTexture {
        try sampled(source, from: .init(space: context.destination), to: .init(space: .extendedLinearSRGB, alpha: .straight))
    }
}
