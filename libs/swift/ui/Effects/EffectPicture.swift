internal import Algorithms
internal import ConcurrencyExtras
internal import CoreGraphics
internal import EffectsLayout
internal import Foundation
internal import Imaging
@unsafe @preconcurrency internal import Metal
public import Rendering
internal import ShadingLayout
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

internal struct DrawnPicture: PictureSource {
    private struct Drawing: Equatable, Sendable {
        let id: ConcurrencyExtras.AnyHashableSendable
        let content: @Sendable (inout GraphicsContext, CGSize) -> Void

        static func == (lhs: Self, rhs: Self) -> Bool { lhs.id == rhs.id }
    }

    private enum Content: Equatable {
        case image(Image)
        case drawing(Drawing)
    }

    private let content: Content

    init(_ image: Image) { content = .image(image) }

    init(id: some Hashable & Sendable, _ content: @escaping @Sendable (inout GraphicsContext, CGSize) -> Void) {
        self.content = .drawing(Drawing(id: ConcurrencyExtras.AnyHashableSendable(id), content: content))
    }

    func hash(into _: inout Hasher) {}

    fileprivate func image(in size: CGSize) -> Image {
        switch content {
        case .image(let image): image
        case .drawing(let drawing): Image(size: size) { context in drawing.content(&context, size) }
        }
    }

    fileprivate func draw(in context: inout GraphicsContext, _ rect: CGRect) {
        switch content {
        case .image(let image): context.draw(image, in: rect)
        case .drawing(let drawing):
            context.drawLayer { layer in
                layer.translateBy(x: rect.minX, y: rect.minY)
                drawing.content(&layer, rect.size)
            }
        }
    }
}

internal enum PictureUse {
    case picture(_ encoding: shading_color_pixel? = nil)
    case swatch(_ encoding: shading_color_pixel? = nil)
    case map(atAnySize: Bool = false)
    case labels
    case integers
    case table
}

internal struct PicturePart: Sendable {
    var area = SIMD4<Float>(0, 0, 1, 1)
    var texels = Data()
    var width = 0
    var height = 0
    var lanes = 4
}

internal struct PackedPictures: Sendable {
    private static let gap: CGFloat = 2
    fileprivate static let mostTexels = (4 << 20) / MemoryLayout<SIMD4<Float>>.stride

    let image: Image?
    let parts: [PicturePart]

    init(_ pictures: [FieldPicture], in frame: EffectFrame) throws(RenderingError) {
        let size = frame.bounds.size
        let drawn = try pictures.map { picture throws(RenderingError) -> DrawnPicture? in
            switch (picture.source, picture.holds) {
            case (.made(let source as DrawnPicture), _):
                try RenderingError.require(picture.region == nil, .region)
                return source
            case (.made(is FieldReading), _) where frame.grids != nil: return nil
            case (.image, .data), (.file, .data): return nil
            case (.image, .color), (.file, .color): return try picture.opened().map { image in DrawnPicture(Image(decorative: image, scale: 1)) }
            case (.content, _), (.texture, _), (.made, _): throw .textureInputs
            }
        }
        let shown = drawn.compactMap(\.self)
        let (width, height) = (max(size.width, 1), max(size.height, 1))
        let across = CGFloat(shown.count) * (width + Self.gap) - Self.gap
        let cells = shown.indices.map { index in CGRect(x: CGFloat(index) * (width + Self.gap), y: 0, width: width, height: height) }
        image =
            switch shown.count {
            case 0: nil
            case 1: shown[0].image(in: size)
            default: Image(size: CGSize(width: across, height: height), colorMode: .extendedLinear) { context in zip(shown, cells).forEach { picture, cell in picture.draw(in: &context, cell) } }
            }
        var places = cells.map { cell in SIMD4(Float(cell.minX / across), 0, Float(cell.width / across), 1) }[...]
        parts = try zip(pictures, drawn).map { picture, drawn throws(RenderingError) in
            switch (drawn, try drawn == nil ? picture.numbers(in: frame) : nil) {
            case (.some, _): return places.popFirst().map { cell in PicturePart(area: cell) } ?? PicturePart()
            case (nil, let (texels, width, height)?) where width * height <= Self.mostTexels:
                return PicturePart(area: PicturePart.area(of: picture.part, in: SIMD2(width, height)), texels: texels, width: width, height: height)
            case (nil, _): throw .textureInputs
            }
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension PicturePart {
    static func area(of region: CGRect?, in size: SIMD2<Int>) -> SIMD4<Float> {
        let size = SIMD2<Float>(size)
        return region.map { region in SIMD4(lowHalf: SIMD2(Float(region.minX), Float(region.minY)) / size, highHalf: SIMD2(Float(region.width), Float(region.height)) / size) } ?? Self().area
    }

    init(of texture: any MTLTexture, in region: CGRect?) { area = Self.area(of: region, in: SIMD2(texture.width, texture.height)) }
}

extension effect_placement {
    internal func laid(_ parts: [PicturePart], chain: Data) -> Data {
        let start = RecordArena.aligned(MemoryLayout<Self>.size + parts.count * MemoryLayout<effect_picture_part>.stride)
        let grids = parts.reductions(start + chain.count) { place, part in place + part.texels.count }
        let rows = zip(parts, grids).map { part, place in
            effect_picture_part(area: part.area, texels: part.texels.isEmpty ? 0 : UInt32(place), width: UInt32(part.width), height: UInt32(part.height), lanes: UInt32(part.lanes))
        }
        var placement = self
        placement.chain = chain.isEmpty ? 0 : UInt32(start)
        let head = RecordRows([placement]).bytes + RecordRows(rows).bytes
        return parts.reduce(head + Data(count: start - head.count) + chain) { bytes, part in bytes + part.texels }
    }
}

extension FieldPicture {
    public static func image(_ image: Image) -> Self { .made(DrawnPicture(image)) }

    internal var held: (any MTLTexture)? {
        switch source {
        case .texture(let texture): texture
        case .content, .file, .image, .made: nil
        }
    }

    internal var drivers: EffectDriver {
        switch source {
        case .made(let reading as FieldReading): reading.drivers
        case .content, .texture, .file, .image, .made: []
        }
    }

    internal func rows(in frame: EffectFrame) throws(RenderingError) -> (texels: [SIMD4<Float>], columns: Int)? {
        try frame.grids.flatMap { _ throws(RenderingError) in try numbers(in: frame, within: 1 << 14) }.map { held in
            (texels: unsafe held.texels.withUnsafeBytes { bytes in unsafe Array(bytes.bindMemory(to: SIMD4<Float>.self)) }, columns: held.width)
        }
    }

    fileprivate func numbers(in frame: EffectFrame, within most: Int = PackedPictures.mostTexels) throws(RenderingError) -> (texels: Data, width: Int, height: Int)? {
        switch (source, frame.grids) {
        case (.made(let reading as FieldReading), let grids?):
            let grid = try grids.grid(of: reading, in: frame)
            return (grid.texels, grid.width, grid.height)
        case (.made, _), (.content, _), (.texture, _), (.file, _), (.image, _): return try numbers(within: most)
        }
    }
}

extension Sequence<FieldPicture> { internal var drivers: EffectDriver { EffectDriver(map(\.drivers)) } }

extension [FieldPicture?] {
    internal var shared: (picture: FieldPicture?, refusal: RenderingError?) {
        let shown = compactMap(\.self)
        return (shown.first, shown.allSatisfy { picture in picture == shown.first } ? nil : .distinctImages)
    }
}

extension Field { internal func image(in frame: EffectFrame) throws(RenderingError) -> Image { try FieldPreview(Following(self)).draw(in: frame).image(in: frame) } }

extension MTLTexture {
    internal func planes() throws(RenderingError) -> any MTLTexture {
        let planes: (any MTLTexture)? =
            textureType == .type2DArray ? self : makeTextureView(pixelFormat: pixelFormat, textureType: .type2DArray, levels: 0..<mipmapLevelCount, slices: 0..<1)
        switch planes {
        case let planes?: return planes
        case nil: throw .unmet(.textureType(.type2DArray))
        }
    }
}

extension MTLPixelFormat {
    fileprivate var laid: Self? {
        switch self {
        case .r8Uint, .r16Uint, .r32Uint: nil
        case .r32Float, .depth32Float: .r32Float
        default: working
        }
    }
}

// --- [FIELDS]

extension Following {
    fileprivate func stored(like texture: any MTLTexture, in frame: EffectFrame) -> (any MTLTexture)? {
        switch field.record.pictures.first?.source {
        case .texture(let held)? where self == .picture(.texture(held), lane: .x) && (held.width, held.height) == (texture.width, texture.height) && frame.margin == .zero: held
        case .content, .texture, .file, .image, .made, nil: nil
        }
    }
}

extension PassGraph {
    internal mutating func picture(of mask: Following, over textures: EffectTextures, in frame: EffectFrame) throws(RenderingError) -> any MTLTexture {
        switch mask.stored(like: textures.destination, in: frame) {
        case let held?: return held
        case nil: return try picture(of: mask.answered, over: textures, format: .r16Float, in: frame)
        }
    }

    internal mutating func opened(
        _ picture: FieldPicture, as encoding: shading_color_pixel? = nil, over textures: EffectTextures, in frame: EffectFrame
    ) throws(RenderingError) -> any MTLTexture {
        let whole =
            try picture.source == .content
            ? textures.content() : picture.texture(on: textures.destination.device) { made throws(RenderingError) in try standing(for: made, in: textures, of: frame) }
        let held = try picture.part.map { part throws(RenderingError) in try cut(whole, to: MTLRegionMake2D(Int(part.minX), Int(part.minY), Int(part.width), Int(part.height))) } ?? whole
        let given = shading_color_pixel(space: picture.source == .content ? frame.context.destination.stored(in: held.pixelFormat) : .extendedLinearSRGB)
        switch encoding {
        case let wanted? where picture.holds == .color && (given.encoding != wanted.encoding || given.alpha != wanted.alpha):
            let colored = try effectTexture(like: held, format: held.pixelFormat.working, label: "Effects.Picture")
            try encode(ImagePresentation.copy(held, into: colored, color: .init(from: given, to: wanted)))
            return colored
        case .some, nil: return held
        }
    }

    internal mutating func texture(
        of picture: FieldPicture?, as encoding: shading_color_pixel? = nil, over textures: EffectTextures, in frame: EffectFrame
    ) throws(RenderingError) -> (any MTLTexture)? { try picture.map { picture throws(RenderingError) in try opened(picture, as: encoding, over: textures, in: frame) } }

    internal mutating func texture(
        laying picture: FieldPicture?, as encoding: shading_color_pixel? = nil, atAnySize isFree: Bool = false, sampling: field_sampling = .linear, over textures: EffectTextures,
        in frame: EffectFrame
    ) throws(RenderingError) -> (any MTLTexture)? {
        let light = shading_color_pixel(space: frame.context.working(for: textures.source ?? textures.destination))
        return try texture(of: picture, as: encoding ?? light, over: textures, in: frame).map { held throws(RenderingError) in
            let isWhole = picture?.source == .content && picture?.part == nil
            let isAligned = frame.margin == .zero && (isFree || (held.width, held.height) == (textures.destination.width, textures.destination.height))
            switch held.pixelFormat.laid {
            case let format? where !isWhole && !isAligned && held.textureType == .type2D:
                let place = field_placement(basis: .site, origin: .init(), turn: .init())
                return try self.picture(of: .picture(.texture(held), at: place, extent: SIMD3(frame.bounds.size.extent, 0), sampling: sampling), over: textures, format: format, in: frame)
            case .some, nil: return held
            }
        }
    }

    internal mutating func motion(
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
            return (try self.picture(of: content, over: textures, format: held.pixelFormat.working, in: frame), placed)
        }
        return try frame.margin == .zero || picture.source == .content && picture.part == nil ? (picture: held, field: field) : laid()
    }

    internal mutating func textures<Role: Hashable>(
        of pictures: [Role: FieldPicture?], over textures: EffectTextures, in frame: EffectFrame, as use: (Role) -> PictureUse = { _ in .picture() }
    ) throws(RenderingError) -> [Role: any MTLTexture] {
        try pictures.compactMapKeyedValues { role, picture throws(RenderingError) -> (any MTLTexture)? in
            switch use(role) {
            case .picture(let encoding): try texture(laying: picture, as: encoding, over: textures, in: frame)
            case .swatch(let encoding): try texture(of: picture, as: encoding, over: textures, in: frame)
            case .map(let isFree): try texture(laying: picture?.holding(.data), atAnySize: isFree, over: textures, in: frame)
            case .labels: try texture(laying: picture?.holding(.data), sampling: .nearest, over: textures, in: frame)
            case .integers: try integers(of: picture, over: textures, in: frame)
            case .table: try texture(of: picture?.holding(.data), over: textures, in: frame)
            }
        }
    }

    private mutating func integers(of picture: FieldPicture?, over textures: EffectTextures, in frame: EffectFrame) throws(RenderingError) -> (any MTLTexture)? {
        let held = try texture(of: picture?.holding(.data), over: textures, in: frame)
        try RenderingError.require(held?.pixelFormat.laid == nil, .pixelFormat(.r32Uint))
        return held
    }

    internal mutating func cut(_ picture: any MTLTexture, to region: MTLRegion) throws(RenderingError) -> any MTLTexture {
        let (first, size) = (SIMD2(region.origin.x, region.origin.y), SIMD2(region.size.width, region.size.height))
        let (end, whole) = (first &+ size, SIMD2(picture.width, picture.height))
        try RenderingError.require(first.min() >= 0 && size.min() > 0 && all(end .<= whole), .region)
        let target = try effectTexture(like: picture, size: size, label: "Effects.Picture", usage: .shaderRead)
        try encode(.copy(from: picture, region: region, to: target))
        return target
    }

    internal mutating func picture(of field: Field, over textures: EffectTextures, format: MTLPixelFormat, in frame: EffectFrame) throws(RenderingError) -> any MTLTexture {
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

    internal mutating func lightened(_ source: any MTLTexture, in context: EffectContext) throws(RenderingError) -> any MTLTexture {
        let light = try effectTexture(like: source, format: .rgba16Float, label: "Effects.Field.Content")
        let stored = shading_color_pixel(space: context.destination.stored(in: source.pixelFormat))
        try encode(ImagePresentation.copy(source, into: light, color: .init(from: stored, to: shading_color_pixel(space: .extendedLinearSRGB, alpha: .straight))))
        return light
    }
}
