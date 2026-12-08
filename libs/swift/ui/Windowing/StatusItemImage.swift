public import AppKit
import CoreGraphics
import os

// --- [OPERATIONS] ----------------------------------------------------------------------

@MainActor
public func statusItemImage(_ icon: NSImage, badgedWith mark: NSImage, spacing: CGFloat = 2) -> NSImage? {
    let iconSize = icon.size
    let markSize = mark.size
    let size = CGSize(width: iconSize.width + spacing + markSize.width, height: max(iconSize.height, markSize.height))
    guard
        spacing.isFinite, spacing >= 0, size.width.isFinite, size.height.isFinite,
        iconSize.width > 0, iconSize.height > 0, markSize.width > 0, markSize.height > 0,
        let iconCopy = icon.copy() as? NSImage, let markCopy = mark.copy() as? NSImage
    else { return nil }

    let iconRect = CGRect(origin: CGPoint(x: 0, y: (size.height - iconSize.height) / 2), size: iconSize)
    let markRect = CGRect(origin: CGPoint(x: iconSize.width + spacing, y: size.height - markSize.height), size: markSize)
    let images = OSAllocatedUnfairLock(uncheckedState: (icon: iconCopy, mark: markCopy))
    let image = NSImage(size: size, flipped: false) { @Sendable destination in
        guard !destination.isEmpty else { return false }
        let transform = CGAffineTransform(
            a: destination.width / size.width,
            b: 0,
            c: 0,
            d: destination.height / size.height,
            tx: destination.minX,
            ty: destination.minY,
        )
        images.withLock { sources in
            sources.icon.draw(in: iconRect.applying(transform))
            sources.mark.draw(in: markRect.applying(transform))
        }
        return true
    }
    image.isTemplate = true
    let descriptions = [icon.accessibilityDescription, mark.accessibilityDescription].compactMap(\.self).filter { description in !description.isEmpty }
    image.accessibilityDescription = descriptions.isEmpty ? nil : descriptions.formatted(.list(type: .and))
    return image
}
