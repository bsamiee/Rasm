internal import AppKit
internal import Combine
internal import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

private struct StatusItemLabel<Content: View>: View {
    let content: () -> Content
    let colorScheme: ColorScheme

    var body: some View { content().font(Font(NSFont.menuBarFont(ofSize: 0))).environment(\.colorScheme, colorScheme) }
}

@MainActor private final class LabelObservation {
    let subscription: AnyCancellable

    init(_ subscription: AnyCancellable) { self.subscription = subscription }

    isolated deinit { subscription.cancel() }
}

@MainActor final class StatusItemLabelRenderer<Content: View> {
    private let renderers: [(appearance: NSAppearance.Name, scales: [ImageRenderer<StatusItemLabel<Content>>])]

    init(_ content: @escaping () -> Content) {
        renderers = [(NSAppearance.Name.aqua, ColorScheme.light), (.darkAqua, .dark)].map { appearance, scheme in
            let scales = [CGFloat(1), 2].map { scale in
                let renderer = ImageRenderer(content: StatusItemLabel(content: content, colorScheme: scheme))
                renderer.scale = scale
                return renderer
            }
            scales[0].isObservationEnabled = true
            return (appearance, scales)
        }
    }

    func changes() -> AsyncStream<Void> {
        let (stream, changed) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let updates = Publishers.MergeMany(renderers.map { $0.scales[0].objectWillChange })
        let observation = LabelObservation(updates.sink { @Sendable in changed.yield() })
        changed.onTermination = { _ in extendLifetime(observation) }
        return stream
    }

    func image(height: CGFloat?, renderingMode: SwiftUI.Image.TemplateRenderingMode) -> NSImage? {
        let isTemplate = renderingMode == .template
        let images = renderers.prefix(isTemplate ? 1 : renderers.count).compactMap { appearance, scales -> (NSAppearance.Name, NSImage)? in
            let representations = scales.compactMap { Self.representation(of: $0, height: height) }
            return representations.last.map { finest in
                let image = NSImage(size: finest.size)
                image.addRepresentations(representations)
                image.isTemplate = isTemplate
                return (appearance, image)
            }
        }
        return images.first.map { _, first in isTemplate ? first : Self.following(Dictionary(uniqueKeysWithValues: images), size: first.size) }
    }

    private static func representation(of renderer: ImageRenderer<StatusItemLabel<Content>>, height: CGFloat?) -> NSBitmapImageRep? {
        switch renderer.proposedSize.height {
        case height: break
        default: renderer.proposedSize = ProposedViewSize(width: nil, height: height)
        }
        return renderer.cgImage.map { picture in
            let representation = NSBitmapImageRep(cgImage: picture)
            representation.size = CGSize(width: CGFloat(picture.width) / renderer.scale, height: CGFloat(picture.height) / renderer.scale)
            return representation
        }
    }

    private static func following(_ images: [NSAppearance.Name: NSImage], size: CGSize) -> NSImage {
        let image = NSImage(size: size, flipped: false) { rect in
            images[NSAppearance.currentDrawing().bestMatch(from: [.aqua, .darkAqua]) ?? .aqua]?.draw(in: rect)
            return true
        }
        image.cacheMode = .never
        return image
    }
}
