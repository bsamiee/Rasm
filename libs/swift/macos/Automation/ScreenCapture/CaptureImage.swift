@unsafe @preconcurrency import CoreGraphics
import CoreText
import Foundation
import ImageIO
import Imaging
import UniformTypeIdentifiers

// --- [CONSTANTS] -----------------------------------------------------------------------

private let annotationFill = CGColor(srgbRed: 1, green: 0.231, blue: 0.188, alpha: 1)
private let annotationText = CGColor(gray: 1, alpha: 1)

// --- [OPERATIONS] ----------------------------------------------------------------------

extension CGImage {
    func png() throws(AutomationError) -> Data {
        do throws(ImagingError) {
            return try encodedData(as: .png)
        } catch {
            throw AutomationError(error)
        }
    }

    func scaled(longestSide: Capture.LongestSide) throws(AutomationError) -> CGImage {
        do throws(ImagingError) {
            return try scaled(longestSide: longestSide.rawValue)
        } catch {
            throw AutomationError(error)
        }
    }

    func didDraw(after first: CGImage, _ second: CGImage) throws(AutomationError) -> Bool {
        do throws(ImagingError) {
            return try drew(after: first, second)
        } catch {
            throw AutomationError(error)
        }
    }

    func regionContrasts(in regions: [CGRect]) throws(AutomationError) -> [Float] {
        do throws(ImagingError) {
            return try contrasts(in: regions)
        } catch {
            throw AutomationError(error)
        }
    }

    func draw(_ annotations: [Capture.Annotation], in area: CGRect) throws(AutomationError) -> CGImage {
        guard width > 0, height > 0, area.width > 0, area.height > 0 else { return self }
        let meeting: [Capture.Annotation] = annotations.filter { annotation in annotation.frame.intersects(area) }
        guard !meeting.isEmpty else { return self }
        let subject = "annotations \(width)x\(height)"
        let rgbSpace: CGColorSpace? = (colorSpace?.model == .rgb ? colorSpace : nil) ?? CGColorSpace(name: CGColorSpace.sRGB)
        guard let space = rgbSpace,
            let context = unsafe CGContext(
                data: nil,
                width: width,
                height: height,
                bitsPerComponent: 8,
                bytesPerRow: 0,
                space: space,
                bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
            )
        else {
            throw AutomationError(subject: subject, reason: .absent)
        }
        let scale: (x: CGFloat, y: CGFloat) = (CGFloat(width) / area.width, CGFloat(height) / area.height)
        let pixel: CGFloat = min(scale.x, scale.y)
        let font =
            CTFontCreateUIFontForLanguage(.smallSystem, 11 * max(1, pixel) / pixel, nil)
            ?? CTFontCreateWithName("SFMono-Semibold" as CFString, 11 * max(1, pixel) / pixel, nil)
        let frames: [CGRect] = meeting.map(\.frame)
        let fontAttributeKey = NSAttributedString.Key(kCTFontAttributeName as String)
        let textAttributeKey = NSAttributedString.Key(kCTForegroundColorFromContextAttributeName as String)
        let labels = Array(
            sequence(state: (index: meeting.startIndex, placed: [CGRect]())) { state -> (label: CGRect, line: CTLine, baselineOffset: CGFloat)? in
                guard state.index < meeting.endIndex else { return nil }
                let annotation = meeting[state.index]
                state.index += 1
                let attributed = NSAttributedString(string: annotation.label, attributes: [fontAttributeKey: font, textAttributeKey: true])
                let line = CTLineCreateWithAttributedString(attributed)
                let bounds: CGRect = CTLineGetBoundsWithOptions(line, .excludeTypographicLeading)
                let size = CGSize(width: bounds.width + bounds.maxY / 2, height: bounds.height)
                let beside: [CGRect] = [
                    CGRect(origin: CGPoint(x: annotation.frame.minX, y: annotation.frame.minY - size.height), size: size),
                    CGRect(origin: CGPoint(x: annotation.frame.minX, y: annotation.frame.maxY), size: size),
                    CGRect(origin: CGPoint(x: annotation.frame.maxX, y: annotation.frame.minY), size: size),
                    CGRect(origin: CGPoint(x: annotation.frame.minX - size.width, y: annotation.frame.minY), size: size),
                ]
                let corner = CGPoint(
                    x: min(max(annotation.frame.minX, area.minX), area.maxX - size.width),
                    y: min(max(annotation.frame.minY, area.minY), area.maxY - size.height),
                )
                let label: CGRect =
                    beside.first { spot in
                        area.contains(spot)
                            && state.placed.allSatisfy { held in !spot.intersects(held) }
                            && frames.allSatisfy { other in other.contains(annotation.frame) || !spot.intersects(other) }
                    } ?? CGRect(origin: corner, size: size)
                state.placed.append(label)
                return (label: label, line: line, baselineOffset: bounds.maxY)
            }
        )
        context.draw(self, in: CGRect(x: 0, y: 0, width: width, height: height))
        context.translateBy(x: 0, y: CGFloat(height))
        context.scaleBy(x: scale.x, y: -scale.y)
        context.translateBy(x: -area.minX, y: -area.minY)
        context.textMatrix = CGAffineTransform(scaleX: 1, y: -1)
        context.setLineWidth(max(1, pixel) / pixel)
        context.setStrokeColor(annotationFill)
        context.addRects(frames)
        context.strokePath()
        for entry in labels {
            context.setFillColor(annotationFill)
            context.fill(entry.label)
            context.setFillColor(annotationText)
            context.textPosition = CGPoint(x: entry.label.minX + entry.baselineOffset / 4, y: entry.label.minY + entry.baselineOffset)
            CTLineDraw(entry.line, context)
        }
        guard let marked = context.makeImage() else { throw AutomationError(subject: subject, reason: .absent) }
        return marked
    }

    func croppedAndScaled(
        to targetFrame: CGRect,
        within sourceFrame: CGRect,
        longestSide: Capture.LongestSide?,
        subject: String,
    ) throws(AutomationError) -> CGImage {
        guard width > 0, height > 0, sourceFrame.width > 0, sourceFrame.height > 0 else {
            throw AutomationError(subject: subject, reason: .noBackingStore)
        }
        let scaleX = CGFloat(width) / sourceFrame.width
        let scaleY = CGFloat(height) / sourceFrame.height
        let pixelCrop = CGRect(
            x: (targetFrame.minX - sourceFrame.minX) * scaleX,
            y: (targetFrame.minY - sourceFrame.minY) * scaleY,
            width: targetFrame.width * scaleX,
            height: targetFrame.height * scaleY,
        ).integral
        guard !pixelCrop.isEmpty else {
            throw AutomationError(subject: subject, reason: .absent)
        }
        let clipped: CGImage =
            if targetFrame == sourceFrame {
                self
            } else if let cropped = cropping(to: pixelCrop) {
                cropped
            } else {
                throw AutomationError(subject: subject, reason: .absent)
            }
        guard let longestSide else { return clipped }
        return try clipped.scaled(longestSide: longestSide)
    }

    static func composite(
        _ parts: [(image: CGImage, frame: CGRect)],
        in totalFrame: CGRect,
        size: (width: Int, height: Int),
        subject: String,
    ) throws(AutomationError) -> CGImage {
        guard size.width > 0, size.height > 0, totalFrame.width > 0, totalFrame.height > 0 else {
            throw AutomationError(subject: subject, reason: .absent)
        }
        let rawSpace = parts.first?.image.colorSpace
        let space = (rawSpace?.model == .rgb ? rawSpace : nil) ?? CGColorSpace(name: CGColorSpace.sRGB)
        guard let space,
            let context = unsafe CGContext(
                data: nil,
                width: size.width,
                height: size.height,
                bitsPerComponent: 8,
                bytesPerRow: 0,
                space: space,
                bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
            )
        else {
            throw AutomationError(subject: subject, reason: .absent)
        }
        context.interpolationQuality = .high
        let scaleX = CGFloat(size.width) / totalFrame.width
        let scaleY = CGFloat(size.height) / totalFrame.height
        for part in parts {
            let destination = CGRect(
                x: (part.frame.minX - totalFrame.minX) * scaleX,
                y: (totalFrame.maxY - part.frame.maxY) * scaleY,
                width: part.frame.width * scaleX,
                height: part.frame.height * scaleY,
            )
            context.draw(part.image, in: destination)
        }
        guard let image = context.makeImage() else {
            throw AutomationError(subject: subject, reason: .absent)
        }
        return image
    }
}

extension Data {
    func scale(longestSide: Capture.LongestSide) throws(AutomationError) -> CGImage {
        let subject = "image data (\(count) bytes)"
        guard let source = CGImageSourceCreateWithData(self as CFData, nil),
            let image = CGImageSourceCreateImageAtIndex(source, 0, nil)
        else {
            throw AutomationError(subject: subject, reason: .absent)
        }
        return try image.scaled(longestSide: longestSide)
    }
}
