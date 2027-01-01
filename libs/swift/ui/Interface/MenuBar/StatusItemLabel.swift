internal import AppKit
internal import Combine
internal import Desktop
internal import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

@MainActor protocol StatusItemRendering {
    func changes() -> AsyncStream<Void>
    func image(height: CGFloat?, renderingMode: SwiftUI.Image.TemplateRenderingMode, scales: [CGFloat]) -> NSImage?
    func suspend()
    func stop()
}

@MainActor final class StatusItemLabelRenderer<Content: View>: StatusItemRendering {
    private struct Configuration: Equatable {
        let isTemplate: Bool
        let scales: [CGFloat]
        let height: CGFloat?
        let contrast: ColorSchemeContrast
        let locale: Locale
        let direction: LayoutDirection
    }

    private let content: @MainActor () -> Content
    private let scope: @MainActor () -> WindowScope?
    private var configuration: Configuration?
    private var variants: [(appearance: NSAppearance.Name, renderer: ImageRenderer<StatusItemLabel<Content>>)] = []
    private var changed: AsyncStream<Void>.Continuation?
    private var observation: AnyCancellable?

    init(scope: @escaping @MainActor () -> WindowScope? = { nil }, _ content: @escaping @MainActor () -> Content) { (self.scope, self.content) = (scope, content) }

    isolated deinit { stop() }

    func suspend() { observation = nil }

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

    private func observe() { observation = changed.map { continuation in Publishers.MergeMany(variants.map(\.renderer.objectWillChange)).sink { @Sendable in continuation.yield() } } }

    func image(height: CGFloat?, renderingMode: SwiftUI.Image.TemplateRenderingMode, scales: [CGFloat] = [1]) -> NSImage? {
        let isTemplate = renderingMode == .template
        let next = Configuration(
            isTemplate: isTemplate, scales: scales, height: height, contrast: NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast ? .increased : .standard, locale: .current,
            direction: NSApplication.shared.userInterfaceLayoutDirection == .rightToLeft ? .rightToLeft : .leftToRight)
        switch configuration {
        case next? where observation != nil: ()
        case next?: observe()
        default:
            observation = nil
            let appearances: [(NSAppearance.Name, ColorScheme)] = isTemplate ? [(.aqua, .light)] : [(.aqua, .light), (.darkAqua, .dark)]
            variants = appearances.flatMap { appearance, scheme in
                scales.map { scale in
                    let label = StatusItemLabel(content: content, scope: scope, colorScheme: scheme, scale: scale, contrast: next.contrast, locale: next.locale, direction: next.direction)
                    let renderer: ImageRenderer<StatusItemLabel<Content>>
                    switch variants.first(where: { $0.appearance == appearance && $0.renderer.scale == scale }) {
                    case let existing?:
                        renderer = existing.renderer
                        renderer.content = label
                    case nil:
                        renderer = ImageRenderer(content: label)
                        renderer.scale = scale
                        renderer.isObservationEnabled = true
                    }
                    renderer.proposedSize = ProposedViewSize(width: nil, height: height)
                    return (appearance, renderer)
                }
            }
            configuration = next
            observe()
        }
        let images = variants.compactMap { appearance, renderer -> StatusItemRaster? in renderer.cgImage.map { StatusItemRaster(image: $0, scale: renderer.scale, appearance: appearance) } }
        let size = images.lazy.map(\.size).reduce(CGSize.zero) { current, next in CGSize(width: max(current.width, next.width), height: max(current.height, next.height)) }
        let artwork = StatusItemArtwork(rasters: images, size: size)
        return size.isPositiveFinite ? (isTemplate ? artwork.template() : artwork.following()) : nil
    }
}

private struct StatusItemArtwork: Sendable {
    let rasters: [StatusItemRaster]
    let size: CGSize

    nonisolated func template() -> NSImage {
        let image = NSImage(size: size)
        image.addRepresentations(rasters.compactMap(representation))
        image.isTemplate = true
        return image
    }

    nonisolated func following() -> NSImage {
        let appearances = rasters.map(\.appearance)
        let drawing: @Sendable (NSRect) -> Bool = { frame in draw(in: frame, appearances: appearances) }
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

    private nonisolated func draw(in frame: CGRect, appearances: [NSAppearance.Name]) -> Bool {
        let context = NSGraphicsContext.current?.cgContext
        let name = NSAppearance.currentDrawing().bestMatch(from: appearances) ?? appearances.first
        let matching = rasters.lazy.filter { $0.appearance == name }
        let deviceScale = context.map { abs($0.convertToDeviceSpace(CGSize(width: 1, height: 1)).width) } ?? 1
        switch (context, matching.first { $0.scale >= deviceScale } ?? matching.last) {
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
    let appearance: NSAppearance.Name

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
