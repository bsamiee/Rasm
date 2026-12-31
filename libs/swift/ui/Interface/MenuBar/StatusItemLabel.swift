internal import AppKit
internal import Combine
internal import Desktop
internal import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

@MainActor final class StatusItemLabelRenderer<Content: View> {
    private let renderers: [(appearance: NSAppearance.Name, scales: [ImageRenderer<StatusItemLabel<Content>>])]

    init(_ content: @escaping () -> Content) {
        renderers = [(NSAppearance.Name.aqua, ColorScheme.light), (.darkAqua, .dark)].map { appearance, scheme in
            let scales = [CGFloat(1), 2].map { scale in
                let renderer = ImageRenderer(content: StatusItemLabel(content: content, colorScheme: scheme, scale: scale))
                renderer.scale = scale
                renderer.isObservationEnabled = true
                return renderer
            }
            return (appearance, scales)
        }
    }

    func changes() -> AsyncStream<Void> {
        let (stream, changed) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let updates = Publishers.MergeMany(renderers.flatMap(\.scales).map(\.objectWillChange))
        let observation = LabelObservation(updates.sink { @Sendable in changed.yield() })
        changed.onTermination = { _ in extendLifetime(observation) }
        return stream
    }

    func image(height: CGFloat?, renderingMode: SwiftUI.Image.TemplateRenderingMode) -> NSImage? {
        let isTemplate = renderingMode == .template
        let variants = renderers.prefix(isTemplate ? 1 : renderers.count).compactMap { appearance, scales -> StatusItemArtwork.Variant? in
            let rasters = scales.compactMap { renderer in Self.raster(of: renderer, height: height) }
            return rasters.isEmpty ? nil : StatusItemArtwork.Variant(appearance: appearance, rasters: rasters)
        }
        return StatusItemArtwork(variants).map { artwork in isTemplate ? artwork.template() : artwork.following() }
    }

    private static func raster(of renderer: ImageRenderer<StatusItemLabel<Content>>, height: CGFloat?) -> StatusItemRaster? {
        switch renderer.proposedSize.height {
        case height: ()
        default: renderer.proposedSize = ProposedViewSize(width: nil, height: height)
        }
        return renderer.cgImage.map { picture in StatusItemRaster(image: picture, scale: renderer.scale) }
    }
}

private struct StatusItemArtwork: Sendable {
    struct Variant: Sendable {
        let appearance: NSAppearance.Name
        let rasters: [StatusItemRaster]
    }

    let variants: [Variant]
    let size: CGSize

    init?(_ variants: [Variant]) {
        let sizes = variants.flatMap(\.rasters).map(\.size)
        self.variants = variants
        size = CGSize(width: sizes.map(\.width).max() ?? 0, height: sizes.map(\.height).max() ?? 0)
        switch size {
        case let size where size.isPositiveFinite: ()
        default: return nil
        }
    }

    nonisolated func template() -> NSImage {
        let image = NSImage(size: size)
        image.addRepresentations(variants.prefix(1).flatMap(\.rasters).compactMap(representation))
        image.isTemplate = true
        return image
    }

    nonisolated func following() -> NSImage {
        let draw: @Sendable (NSRect) -> Bool = { frame in draw(in: frame) }
        let image = NSImage(size: size, flipped: false, drawingHandler: draw)
        image.cacheMode = .never
        return image
    }

    private nonisolated func representation(of raster: StatusItemRaster) -> NSBitmapImageRep? {
        let (width, height) = (Int((size.width * raster.scale).rounded(.up)), Int((size.height * raster.scale).rounded(.up)))
        let context =
            raster.size == size
            ? nil
            : unsafe CGContext(
                data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        context?.scaleBy(x: raster.scale, y: raster.scale)
        context?.draw(raster.image, in: raster.place(in: CGRect(origin: .zero, size: size), of: size))
        return (raster.size == size ? raster.image : context?.makeImage()).map { picture in
            let representation = NSBitmapImageRep(cgImage: picture)
            representation.size = size
            return representation
        }
    }

    private nonisolated func draw(in frame: CGRect) -> Bool {
        let context = NSGraphicsContext.current?.cgContext
        let name = NSAppearance.currentDrawing().bestMatch(from: variants.map(\.appearance))
        let rasters = (variants.first { $0.appearance == name } ?? variants.first)?.rasters ?? []
        let deviceScale = context.map { abs($0.convertToDeviceSpace(CGSize(width: 1, height: 1)).width) } ?? 1
        switch (context, rasters.first { $0.scale >= deviceScale } ?? rasters.last) {
        case (let context?, let raster?):
            context.draw(raster.image, in: raster.place(in: frame, of: size))
            return true
        case (_, _): return false
        }
    }
}

private struct StatusItemRaster: Sendable {
    let image: CGImage
    let scale: CGFloat

    var size: CGSize { CGSize(width: CGFloat(image.width) / scale, height: CGFloat(image.height) / scale) }

    func place(in frame: CGRect, of canvas: CGSize) -> CGRect {
        let (across, down) = (frame.width / canvas.width, frame.height / canvas.height)
        let origin = CGPoint(x: (canvas.width - size.width) / 2, y: (canvas.height - size.height) / 2).pixelAligned(scale: scale)
        return CGRect(x: frame.minX + origin.x * across, y: frame.minY + origin.y * down, width: size.width * across, height: size.height * down)
    }
}

private struct StatusItemLabel<Content: View>: View {
    let content: () -> Content
    let colorScheme: ColorScheme
    let scale: CGFloat

    var body: some View { content().font(Font(NSFont.menuBarFont(ofSize: 0))).environment(\.colorScheme, colorScheme).environment(\.displayScale, scale) }
}

@MainActor private final class LabelObservation {
    let subscription: AnyCancellable

    init(_ subscription: AnyCancellable) { self.subscription = subscription }

    isolated deinit { subscription.cancel() }
}
