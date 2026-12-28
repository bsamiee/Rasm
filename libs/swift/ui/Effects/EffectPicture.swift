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

internal struct PicturePart: Sendable {
    static let whole = SIMD4<Float>(0, 0, 1, 1)

    var area = PicturePart.whole
    var texels = Data()
    var width = 0
    var height = 0
    var lanes = 4
}

internal struct PackedPictures: Sendable {
    private static let gap: CGFloat = 2
    private static let mostTexels = 4 << 20

    let image: Image?
    let parts: [PicturePart]

    init(_ pictures: [FieldPicture], in frame: EffectFrame) throws(RenderingError) {
        let size = frame.bounds.size
        let drawn = try pictures.map { picture throws(RenderingError) -> (picture: DrawnPicture, area: SIMD4<Float>)? in
            switch (picture.source, picture.holds) {
            case (.made(let source as DrawnPicture), _): return (source, PicturePart.whole)
            case (.made(is FieldReading), _) where frame.grids != nil: return nil
            case (.image, .data), (.file, .data): return nil
            case (.image, .color), (.file, .color):
                return try picture.opened().map { image in (DrawnPicture(Image(decorative: image, scale: 1)), PicturePart.area(of: picture.region, in: SIMD2(image.width, image.height))) }
            case (.content, _), (.texture, _), (.made, _): throw .textureInputs
            }
        }
        let shown = drawn.compactMap { drawn in drawn?.picture }
        let (width, height) = (max(size.width, 1), max(size.height, 1))
        let across = CGFloat(shown.count) * (width + Self.gap) - Self.gap
        let cells = shown.indices.map { index in CGRect(x: CGFloat(index) * (width + Self.gap), y: 0, width: width, height: height) }
        image =
            switch shown.count {
            case 0: nil
            case 1: shown[0].image(in: size)
            default: Image(size: CGSize(width: across, height: height), colorMode: .extendedLinear) { context in zip(shown, cells).forEach { picture, cell in picture.draw(in: &context, cell) } }
            }
        let areas = cells.map { cell in shown.count == 1 ? PicturePart.whole : SIMD4(Float(cell.minX / across), 0, Float(cell.width / across), 1) }
        var places = areas[...]
        parts = try zip(pictures, drawn).map { picture, drawn throws(RenderingError) in
            switch (drawn, try drawn == nil ? picture.numbers(in: frame) : nil) {
            case (let (_, area)?, _):
                let cell = places.popFirst() ?? PicturePart.whole
                return PicturePart(area: SIMD4(lowHalf: cell.lowHalf + area.lowHalf * cell.highHalf, highHalf: area.highHalf * cell.highHalf))
            case (nil, let (texels, width, height)?) where texels.count <= Self.mostTexels:
                return PicturePart(area: PicturePart.area(of: picture.region, in: SIMD2(width, height)), texels: texels, width: width, height: height)
            case (nil, _): throw .textureInputs
            }
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension PicturePart {
    static func area(of region: CGRect?, in size: SIMD2<Int>) -> SIMD4<Float> {
        let size = SIMD2<Float>(size)
        return region.map { region in SIMD4(lowHalf: SIMD2(Float(region.minX), Float(region.minY)) / size, highHalf: SIMD2(Float(region.width), Float(region.height)) / size) } ?? whole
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

    fileprivate func numbers(in frame: EffectFrame) throws(RenderingError) -> (texels: Data, width: Int, height: Int)? {
        switch (source, frame.grids) {
        case (.made(let reading as FieldReading), let grids?):
            let grid = try grids.grid(of: reading, in: frame)
            return (grid.texels, grid.width, grid.height)
        case (.made, _), (.content, _), (.texture, _), (.file, _), (.image, _): return try numbers()
        }
    }
}

extension [FieldPicture?] {
    internal var shared: (picture: FieldPicture?, refusal: RenderingError?) {
        let shown = compactMap(\.self)
        return (shown.first, shown.allSatisfy { picture in picture == shown.first } ? nil : .distinctImages)
    }
}

extension Field { internal func image(in frame: EffectFrame) throws(RenderingError) -> Image { try FieldPreview(Following(self)).draw(in: frame).image(in: frame) } }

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

    internal mutating func texture(of picture: FieldPicture?, over textures: EffectTextures, in frame: EffectFrame) throws(RenderingError) -> (any MTLTexture)? {
        switch (picture, picture?.source) {
        case (nil, _), (_, nil): return nil
        case (let picture?, _) where picture.region != nil:
            return try self.picture(of: .picture(picture, at: .init(basis: .site, origin: .init(), turn: .init()), extent: SIMD3(frame.bounds.size.extent, 0)), over: textures, format: .rgba16Float, in: frame)
        case (_, .content?): return try textures.content()
        case (let picture?, _):
            return try picture.texture(on: textures.destination.device) { made throws(RenderingError) in try standing(for: made, in: textures, of: frame) }
        }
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
        let stored = metal_pixel_encoding(space: context.destination.stored(in: source.pixelFormat))
        try encode(ImagePresentation.copy(source, into: light, color: .init(from: stored, to: metal_pixel_encoding(space: .extendedLinearSRGB, alpha: .straight))))
        return light
    }
}
