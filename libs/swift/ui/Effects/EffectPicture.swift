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

    static func sheet(of pictures: [Self], in cells: [CGRect]) -> Image {
        let whole = cells.reduce(CGRect.zero) { whole, cell in whole.union(cell) }
        return Image(size: whole.size, colorMode: .extendedLinear) { context in zip(pictures, cells).forEach { picture, cell in picture.draw(in: context, cell) } }
    }

    fileprivate func image(in size: CGSize) -> Image {
        switch self {
        case .image(let image): image
        case .drawing(_, let content): Image(size: size, colorMode: .extendedLinear) { context in content(&context, size) }
        }
    }

    fileprivate func draw(in context: GraphicsContext, _ rect: CGRect) {
        var cell = context
        cell.clip(to: Path(rect))
        switch self {
        case .image(let image): cell.draw(image, in: rect)
        case .drawing(_, let content):
            cell.drawLayer { layer in
                layer.translateBy(x: rect.minX, y: rect.minY)
                content(&layer, rect.size)
            }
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
    var texels = Data()
    var width = 0
    var height = 0
}

struct PackedPictures: Sendable {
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
            case (.image, .color), (.file, .color): return try picture.opened().map { image in .image(Image(decorative: image, scale: 1)) }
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
            default: DrawnPicture.sheet(of: shown, in: cells)
            }
        var places = cells.map { cell in SIMD4(Float(cell.minX / across), 0, Float(cell.width / across), 1) }[...]
        parts = try zip(pictures, drawn).map { picture, drawn throws(RenderingError) in
            switch (drawn, try drawn == nil ? picture.numbers(in: frame) : nil) {
            case (.some, _): return places.popFirst().map { cell in PicturePart(area: cell) } ?? PicturePart()
            case (nil, let (texels, width, height)?) where width > 0 && height > 0 && width <= Self.mostTexels / height:
                return try PicturePart(area: PicturePart.area(of: picture.part, in: SIMD2(width, height)), texels: texels, width: width, height: height)
            case (nil, _): throw .textureInputs
            }
        }
    }
}

extension PicturePart {
    static func area(of region: CGRect?, in size: SIMD2<Int>) throws(RenderingError) -> SIMD4<Float> {
        try region.map { rect throws(RenderingError) in
            let crop = try rect.region(in: size)
            let extent = SIMD2<Float>(size)
            return SIMD4(lowHalf: SIMD2(Float(crop.origin.x), Float(crop.origin.y)) / extent, highHalf: SIMD2(Float(crop.size.width), Float(crop.size.height)) / extent)
        } ?? Self().area
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [PICTURES]

extension effect_placement {
    func laid(_ parts: [PicturePart], chain: Data, limit: Int = Int(Int32.max)) throws(RenderingError) -> Data {
        let count = try RenderingError.require(UInt32(exactly: parts.count), or: .unmet(.parameters))
        let start = Self.chainOffset(pictures: count)
        let capacity = min(limit, Int(UInt32.max))
        try RenderingError.require(start != 0, .parameters)
        func end(after offset: Int, adding length: Int) throws(RenderingError) -> Int {
            let (total, overflow) = offset.addingReportingOverflow(length)
            try RenderingError.require(!overflow, .parameters)
            try RenderingError.require(total <= capacity, .capacity(total, limit: capacity))
            return total
        }
        var next = try end(after: Int(start), adding: chain.count)
        let rows = try parts.map { part throws(RenderingError) in
            let width = try RenderingError.require(UInt32(exactly: part.width), or: .unmet(.parameters))
            let height = try RenderingError.require(UInt32(exactly: part.height), or: .unmet(.parameters))
            let first = part.texels.isEmpty ? 0 : UInt32(next)
            next = try end(after: next, adding: part.texels.count)
            return effect_picture_part(area: part.area, texels: first, width: width, height: height, lanes: UInt32(SIMD4<Float>.scalarCount))
        }
        var placement = self
        placement.chain = chain.isEmpty ? 0 : start
        var bytes = Data(capacity: next)
        bytes.append(RecordRows([placement]).bytes)
        bytes.append(RecordRows(rows).bytes)
        bytes.append(Data(count: Int(start) - bytes.count))
        bytes.append(chain)
        parts.forEach { part in bytes.append(part.texels) }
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

    func rows(in frame: EffectFrame) throws(RenderingError) -> (texels: [SIMD4<Float>], columns: Int)? {
        let most = 1 << 14
        switch (source, frame.grids) {
        case (.made(let reading as FieldReading), let grids?):
            let grid = try grids.grid(of: reading, in: frame, within: most)
            return (grid.texels, grid.width)
        case (_, .some):
            return try numbers(within: most).map { held in
                let stride = MemoryLayout<SIMD4<Float>>.stride
                let samples = held.texels.withUnsafeBytes { bytes in (0..<(bytes.count / stride)).map { index in unsafe bytes.loadUnaligned(fromByteOffset: index * stride, as: SIMD4<Float>.self) } }
                return (samples, held.width)
            }
        case (_, nil): return nil
        }
    }

    fileprivate func numbers(in frame: EffectFrame, within most: Int = PackedPictures.mostTexels) throws(RenderingError) -> (texels: Data, width: Int, height: Int)? {
        switch (source, frame.grids) {
        case (.made(let reading as FieldReading), let grids?):
            let grid = try grids.grid(of: reading, in: frame, within: most)
            return (Data(grid.texels.span.bytes), grid.width, grid.height)
        case (.made, _), (.content, _), (.texture, _), (.file, _), (.image, _): return try numbers(within: most)
        }
    }
}

extension Sequence where Element: EffectInput {
    var authoredColors: [EffectColor] { flatMap(\.authoredColors) }
    var drivers: EffectDriver { EffectDriver(map(\.drivers)) }
}

extension Sequence<FieldPicture> {
    var readsContent: Bool { contains { picture in picture.source == .content } }
}

extension [FieldPicture?] {
    var shared: (picture: FieldPicture?, refusal: RenderingError?) {
        let shown = compactMap(\.self)
        return (shown.first, shown.allSatisfy { picture in picture == shown.first } ? nil : .distinctImages)
    }
}

extension Field { func image(in frame: EffectFrame) throws(RenderingError) -> Image { try FieldPreview(Following(self)).draw(in: frame).image(in: frame) } }

// --- [TEXTURES]

extension MTLTexture {
    func planes() throws(RenderingError) -> any MTLTexture {
        let planes: (any MTLTexture)? = textureType == .type2DArray ? self : makeTextureView(pixelFormat: pixelFormat, textureType: .type2DArray, levels: 0..<mipmapLevelCount, slices: 0..<1)
        switch planes {
        case let planes?: return planes
        case nil: throw .unmet(.textureType(.type2DArray))
        }
    }
}

extension MTLPixelFormat {
    fileprivate var laid: Self? {
        get throws(RenderingError) {
            switch layout.sampled {
            case .uint: nil
            case .float: self == .r32Float || self == .depth32Float ? .r32Float : working
            default: throw .unmet(.pixelFormat(.r32Float))
            }
        }
    }
}

extension Following {
    fileprivate func stored(like texture: any MTLTexture, in frame: EffectFrame) -> (any MTLTexture)? {
        switch field.record.pictures.first?.source {
        case .texture(let held)?
        where self == .picture(.texture(held), lane: .x) && (held.width, held.height) == (texture.width, texture.height) && frame.margin == .zero && !StorageIdentity.overlaps(held, texture): held
        case .content, .texture, .file, .image, .made, nil: nil
        }
    }
}

extension PassGraph {
    mutating func picture(of mask: Following, over textures: EffectTextures, in frame: EffectFrame) throws(RenderingError) -> any MTLTexture {
        switch mask.stored(like: textures.destination, in: frame) {
        case let held?:
            try RenderingError.requireMatchingExtent([held], textures.destination)
            try RenderingError.require(held.allows(.shaderRead), .textureUsage(.shaderRead))
            return held
        case nil: return try picture(of: mask.answered, over: textures, format: .r16Float, in: frame)
        }
    }

    mutating func opened(_ picture: FieldPicture, as encoding: shading_color_pixel? = nil, over textures: EffectTextures, in frame: EffectFrame) throws(RenderingError) -> any MTLTexture {
        let whole =
            try picture.source == .content ? textures.content() : picture.texture(on: textures.destination.device) { made throws(RenderingError) in try standing(for: made, in: textures, of: frame) }
        try RenderingError.require(whole.device === commandQueue.device && whole.device === textures.destination.device, .sameDevice)
        let held = try picture.part.map { part throws(RenderingError) in try cut(whole, to: part.region(in: SIMD2(whole.width, whole.height))) } ?? whole
        try RenderingError.require(held.allows(.shaderRead), .textureUsage(.shaderRead))
        let given = shading_color_pixel(space: picture.source == .content ? frame.context.destination : .extendedLinearSRGB)
        let stored = given.stored(in: held.pixelFormat)
        switch encoding {
        case let wanted? where picture.holds == .color && (stored.encoding != wanted.encoding || stored.alpha != wanted.alpha):
            try RenderingError.require(held.textureType == .type2D, .textureType(.type2D))
            let colored = try effectTexture(like: held, format: held.pixelFormat.working, label: "Effects.Picture")
            try transferEffect(held, into: colored, from: given, to: wanted)
            return colored
        case _ where StorageIdentity.overlaps(held, textures.destination):
            try RenderingError.require(held.textureType == .type2D, .disjointStorage)
            return try cut(held, to: MTLRegionMake2D(0, 0, held.width, held.height))
        case .some, nil: return held
        }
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
            let isWhole = picture?.source == .content && picture?.part == nil
            let isAligned = frame.margin == .zero && (isFree || (held.width, held.height) == (textures.destination.width, textures.destination.height))
            switch try held.pixelFormat.laid {
            case _ where isWhole || isAligned: return held
            case let format?:
                let place = field_placement(basis: .site, origin: .init(), turn: .init())
                return try self.picture(of: .picture(.texture(held), at: place, extent: SIMD3(frame.bounds.size.extent, 0), sampling: sampling), over: textures, format: format, in: frame)
            case nil: return try labels(held, over: textures.destination, in: frame)
            }
        }
    }

    private mutating func labels(_ source: any MTLTexture, over target: any MTLTexture, in frame: EffectFrame) throws(RenderingError) -> any MTLTexture {
        try RenderingError.require(frame.isMeasured, .parameters)
        let scene: SIMD4<Float>
        switch frame.part {
        case let part? where Int(part.whole.x) == source.width && Int(part.whole.y) == source.height:
            return try cut(source, to: MTLRegionMake2D(Int(part.origin.x), Int(part.origin.y), target.width, target.height))
        case let part?: scene = SIMD4(Float(part.origin.x), Float(part.origin.y), Float(part.whole.x), Float(part.whole.y))
        case nil where frame.margin == .zero: scene = SIMD4(0, 0, Float(target.width), Float(target.height))
        case nil:
            let pitch = frame.pixelSize.extent
            scene = SIMD4(lowHalf: -frame.margin.lowHalf / pitch, highHalf: frame.bounds.size.extent / pitch)
        }
        try RenderingError.require(scene.x.isFinite && scene.y.isFinite && scene.z.isFinite && scene.w.isFinite && scene.highHalf.min() > 0, .parameters)
        let placed = try effectTexture(like: target, format: source.pixelFormat, label: "Effects.Labels")
        try encode(EffectLibrary.pass("effect_labels_placed", textures: [placed, source], buffers: [.value(scene)]))
        return placed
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
            return (try self.picture(of: content, over: textures, format: held.pixelFormat.working, in: frame), placed)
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
            case .integers: try integers(of: picture, over: textures, in: frame)
            case .table: try texture(of: picture?.holding(.data), over: textures, in: frame)
            }
        }
    }

    private mutating func integers(of picture: FieldPicture?, over textures: EffectTextures, in frame: EffectFrame) throws(RenderingError) -> (any MTLTexture)? {
        try texture(of: picture?.holding(.data), over: textures, in: frame).map { held throws(RenderingError) in
            try RenderingError.requireCompatible([held], textures.destination)
            try RenderingError.require(held.pixelFormat.layout.sampled == .uint, .pixelFormat(.r32Uint))
            return held
        }
    }

    mutating func cut(_ picture: any MTLTexture, to region: MTLRegion) throws(RenderingError) -> any MTLTexture {
        let first = SIMD2<Int>(region.origin.x, region.origin.y)
        let size = SIMD2<Int>(region.size.width, region.size.height)
        let room = picture.extent &- first
        let isPlane: Bool = picture.textureType == .type2D && region.origin.z == 0 && region.size.depth == 1
        let isInside: Bool = first.min() >= 0 && size.min() > 0 && all(size .<= room)
        try RenderingError.require(isPlane && isInside, .region)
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
        let light = try effectTexture(like: source, format: .rgba16Float, label: "Effects.Field.Content")
        try transferEffect(source, into: light, from: shading_color_pixel(space: context.destination), to: shading_color_pixel(space: .extendedLinearSRGB, alpha: .straight))
        return light
    }
}
