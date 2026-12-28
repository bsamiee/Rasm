public import CoreGraphics
internal import Imaging
@unsafe @preconcurrency public import Metal
internal import Rendering
internal import ShadingLayout
internal import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

public indirect enum RegionPicture: Sendable {
    case texture(any MTLTexture)
    case sheet([RegionGroup])
    case change(any PairedTransition, from: Self, to: Self? = nil, progress: Double, within: CGRect? = nil)
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension RegionPicture: Equatable {
    public static func == (left: Self, right: Self) -> Bool {
        switch (left, right) {
        case (.texture(let held), .texture(let other)): held === other
        case (.sheet(let held), .sheet(let other)): held == other
        case (.change(let held, let leaving, let arriving, let progress, let place), .change(let other, let first, let second, let share, let frame)):
            held.matches(other) && leaving == first && arriving == second && progress == share && place == frame
        case (.texture, _), (.sheet, _), (.change, _): false
        }
    }
}

extension PairedTransition { fileprivate func matches(_ other: any PairedTransition) -> Bool { self == other as? Self } }

extension RegionPicture {
    internal var texture: (any MTLTexture)? {
        switch self {
        case .texture(let texture): texture
        case .sheet, .change: nil
        }
    }

    internal var drivers: EffectDriver {
        switch self {
        case .texture: []
        case .sheet(let groups): RegionSheet(groups: groups).drivers
        case .change(let transition, let leaving, let arriving, _, _): transition.drivers.union(leaving.drivers).union(arriving?.drivers ?? [])
        }
    }

    internal var authoredColors: Set<Color> {
        switch self {
        case .texture: []
        case .sheet(let groups): RegionSheet(groups: groups).authoredColors
        case .change(let transition, let leaving, let arriving, _, _): transition.authoredColors.union(leaving.authoredColors).union(arriving?.authoredColors ?? [])
        }
    }

    internal var withoutTransparency: Self {
        switch self {
        case .texture: self
        case .sheet(let groups): .sheet(RegionSheet(groups: groups).withoutTransparency.groups)
        case .change(let transition, let leaving, let arriving, let progress, let place):
            .change(transition, from: leaving.withoutTransparency, to: arriving?.withoutTransparency, progress: progress, within: place)
        }
    }

    private func pixels(over size: CGSize, in context: EffectContext) -> SIMD2<Int> {
        switch self {
        case .texture(let texture): SIMD2(texture.width, texture.height)
        case .change(_, let leaving, let arriving, _, nil):
            [arriving].compactMap(\.self).reduce(leaving.pixels(over: size, in: context)) { most, picture in pointwiseMax(most, picture.pixels(over: size, in: context)) }
        case .sheet, .change: SIMD2(Int((size.width / context.pixelLength).rounded(.up)), Int((size.height / context.pixelLength).rounded(.up)))
        }
    }

    internal func drawn(
        over size: CGSize, in frame: EffectFrame, like target: any MTLTexture, session: ComputeEffectSession, into graph: inout PassGraph
    ) throws(RenderingError) -> any MTLTexture {
        let (context, budget) = (frame.context, frame.budget)
        switch self {
        case .texture(let texture): return texture
        case .sheet(let groups):
            let page = try graph.page(pixels(over: size, in: context), like: target)
            try RegionSheet(groups: groups).encode(
                EffectTextures(destination: page, session: session), in: EffectFrame(covering: page, showing: size, context: context, budget: budget), into: &graph)
            return page
        case .change(let transition, let leaving, let arriving, let progress, let place):
            let (held, form) = (place?.size ?? size, metal_pixel_encoding(space: context.destination))
            let first = try leaving.drawn(over: held, in: frame, like: target, session: session, into: &graph)
            let second = try arriving.map { picture throws(RenderingError) in try picture.drawn(over: held, in: frame, like: target, session: session, into: &graph) }
            let page = try graph.page(pixels(over: size, in: context), like: target)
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
