internal import AppKit
internal import Combine
internal import Desktop
internal import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

@MainActor final class StatusItemLabelRenderer<Content: View> {
    private struct Configuration: Equatable {
        let isTemplate: Bool
        let scales: [CGFloat]
        let contrast: ColorSchemeContrast
        let locale: Locale
        let direction: LayoutDirection
    }

    private let content: @MainActor () -> Content
    private let scope: @MainActor () -> WindowScope?
    private var configuration: Configuration?
    private var variants: [(appearance: NSAppearance.Name, renderers: [ImageRenderer<StatusItemLabel<Content>>])] = []
    private var changed: AsyncStream<Void>.Continuation?
    private var observation: AnyCancellable?

    init(scope: @escaping @MainActor () -> WindowScope? = { nil }, _ content: @escaping @MainActor () -> Content) { (self.scope, self.content) = (scope, content) }

    isolated deinit { stop() }

    func stop() {
        changed.take()?.finish()
        (observation, configuration, variants) = (nil, nil, [])
    }

    func changes() -> AsyncStream<Void> {
        let (stream, continuation) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        exchange(&changed, with: continuation)?.finish()
        observe()
        return stream
    }

    private func observe() { observation = changed.map { continuation in Publishers.MergeMany(variants.flatMap(\.renderers).map(\.objectWillChange)).sink { @Sendable in continuation.yield() } } }

    func image(height: CGFloat?, renderingMode: SwiftUI.Image.TemplateRenderingMode, scale: CGFloat? = nil) -> NSImage? {
        let isTemplate = renderingMode == .template
        let scales: [CGFloat] =
            switch scale?.positiveFinite {
            case let scale? where scale != 1 && scale != 2: [1, 2, scale].sorted()
            case .some, nil: [1, 2]
            }
        let next = Configuration(
            isTemplate: isTemplate, scales: scales, contrast: NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast ? .increased : .standard, locale: .current,
            direction: NSApplication.shared.userInterfaceLayoutDirection == .rightToLeft ? .rightToLeft : .leftToRight)
        switch configuration {
        case next?: ()
        default:
            configuration = next
            let appearances: [(NSAppearance.Name, ColorScheme)] = isTemplate ? [(.aqua, .light)] : [(.aqua, .light), (.darkAqua, .dark)]
            variants = appearances.map { appearance, scheme in
                let renderers = scales.map { scale in
                    let label = StatusItemLabel(content: content, scope: scope, colorScheme: scheme, scale: scale, contrast: next.contrast, locale: next.locale, direction: next.direction)
                    let renderer = ImageRenderer(content: label)
                    renderer.scale = scale
                    renderer.isObservationEnabled = true
                    return renderer
                }
                return (appearance, renderers)
            }
            observe()
        }
        let images = variants.compactMap { variant -> StatusItemArtwork.Variant? in
            let rasters = variant.renderers.compactMap { renderer in Self.raster(of: renderer, height: height) }
            return rasters.isEmpty ? nil : StatusItemArtwork.Variant(appearance: variant.appearance, rasters: rasters)
        }
        return StatusItemArtwork(images).map { artwork in isTemplate ? artwork.template() : artwork.following() }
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
        let drawing: @Sendable (NSRect) -> Bool = { frame in draw(in: frame) }
        let image = NSImage(size: size, flipped: false, drawingHandler: drawing)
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
    let content: @MainActor () -> Content
    let scope: @MainActor () -> WindowScope?
    let colorScheme: ColorScheme
    let scale: CGFloat

    let contrast: ColorSchemeContrast
    let locale: Locale
    let direction: LayoutDirection

    var body: some View {
        content().font(Font(NSFont.menuBarFont(ofSize: 0))).environment(\.colorScheme, colorScheme).environment(\.displayScale, scale).inheritedWindowScope(scope()).environment(
            \._colorSchemeContrast, contrast
        ).environment(\.locale, locale).environment(\.layoutDirection, direction)
    }
}
