public import CoreGraphics
internal import Encoding
internal import Imaging
@unsafe @preconcurrency internal import Metal
public import Rendering
internal import ShadingLayout
internal import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

public indirect enum RegionPicture: Sendable {
    case picture(FieldPicture)
    case sheet([RegionGroup])
    case change(any PairedTransition, from: Self, to: Self? = nil, progress: Double, within: CGRect? = nil)
}

// --- [DOCUMENTS] -----------------------------------------------------------------------

extension RegionPicture: Codable {
    private enum CodingKeys: CodingKey { case picture, sheet }

    public init(from decoder: any Decoder) throws(any Error) {
        let stated = try decoder.container(keyedBy: CodingKeys.self)
        self = try stated.decodeIfPresent(FieldPicture.self, forKey: .picture).map(Self.picture) ?? .sheet(stated.decode([RegionGroup].self, forKey: .sheet))
    }

    public func encode(to encoder: any Encoder) throws(any Error) {
        var stated = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .picture(let picture): try stated.encode(picture, forKey: .picture)
        case .sheet(let groups): try stated.encode(groups, forKey: .sheet)
        case .change: throw RenderingError.refused(.init(.unfit, at: "picture", stating: "A picture caught between two others is made in code alone"))
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension RegionPicture: Equatable {
    public static func == (left: Self, right: Self) -> Bool {
        switch (left, right) {
        case (.picture(let held), .picture(let other)): held == other
        case (.sheet(let held), .sheet(let other)): held == other
        case (.change(let held, let leaving, let arriving, let progress, let place), .change(let other, let first, let second, let share, let frame)):
            held.matches(other) && leaving == first && arriving == second && progress == share && place == frame
        case (.picture, _), (.sheet, _), (.change, _): false
        }
    }
}

extension PairedTransition { fileprivate func matches(_ other: any PairedTransition) -> Bool { self == other as? Self } }

extension RegionPicture {
    internal var held: (any MTLTexture)? {
        switch self {
        case .picture(let picture): picture.held
        case .sheet, .change: nil
        }
    }

    internal var drivers: EffectDriver {
        switch self {
        case .picture: []
        case .sheet(let groups): RegionSheet(groups: groups).drivers
        case .change(let transition, let leaving, let arriving, _, _): transition.drivers.union(leaving.drivers).union(arriving?.drivers ?? [])
        }
    }

    internal var authoredColors: [EffectColor] {
        switch self {
        case .picture: []
        case .sheet(let groups): RegionSheet(groups: groups).authoredColors
        case .change(let transition, let leaving, let arriving, _, _): transition.authoredColors + leaving.authoredColors + (arriving?.authoredColors ?? [])
        }
    }

    internal var withoutTransparency: Self {
        switch self {
        case .picture: self
        case .sheet(let groups): .sheet(RegionSheet(groups: groups).withoutTransparency.groups)
        case .change(let transition, let leaving, let arriving, let progress, let place):
            .change(transition, from: leaving.withoutTransparency, to: arriving?.withoutTransparency, progress: progress, within: place)
        }
    }

    internal func drawn(over size: CGSize, in frame: EffectFrame, by textures: EffectTextures, into graph: inout PassGraph) throws(RenderingError) -> any MTLTexture {
        let (context, budget) = (frame.context, frame.budget)
        let form = metal_pixel_encoding(space: context.destination)
        let pixels = SIMD2(Int((size.width / context.pixelLength).rounded(.up)), Int((size.height / context.pixelLength).rounded(.up)))
        switch self {
        case .picture(let picture):
            switch try graph.texture(of: picture, as: form, over: textures, in: frame) {
            case let texture?: return texture
            case nil: throw .unmet(.requiredInput)
            }
        case .sheet(let groups):
            let page = try graph.page(pixels, like: textures.destination)
            try RegionSheet(groups: groups).encode(
                EffectTextures(destination: page, session: textures.session), in: EffectFrame(covering: page, showing: size, context: context, budget: budget), into: &graph)
            return page
        case .change(let transition, let leaving, let arriving, let progress, let place):
            let first = try leaving.drawn(over: place?.size ?? size, in: frame, by: textures, into: &graph)
            let second = try arriving.map { picture throws(RenderingError) in try picture.drawn(over: place?.size ?? size, in: frame, by: textures, into: &graph) }
            let most = [second].compactMap(\.self).reduce(SIMD2(first.width, first.height)) { most, picture in pointwiseMax(most, SIMD2(picture.width, picture.height)) }
            let page = try graph.page(place == nil ? most : pixels, like: textures.destination)
            try transition.encode(
                from: first, progress: progress, into: page, graph: &graph, to: second, pixels: (form, form, form),
                in: EffectFrame(covering: page, showing: size, layer: place, context: context, budget: budget))
            return page
        }
    }
}

extension PassGraph {
    fileprivate mutating func page(_ extent: SIMD2<Int>, like target: any MTLTexture) throws(RenderingError) -> any MTLTexture {
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: target.pixelFormat, width: max(extent.x, 1), height: max(extent.y, 1), mipmapped: false)
        (descriptor.usage, descriptor.storageMode) = ([.shaderRead, .shaderWrite, .renderTarget], .private)
        return try texture(descriptor, label: "Effects.RegionPicture")
    }
}
