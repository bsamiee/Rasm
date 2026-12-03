import AppKit
import CAutomation
import CasePathsCore
import Concurrency
package import CoreGraphics
import CoreImage.CIFilterBuiltins
import Encoding
package import Foundation
import ImageIO
import Privacy
import Processes
import SPI
@unsafe @preconcurrency import ScreenCaptureKit
import UniformTypeIdentifiers

// --- [CONSTANTS] -----------------------------------------------------------------------

let rendering = CIContext(options: [.workingColorSpace: NSNull()])

// --- [MODELS] --------------------------------------------------------------------------

package enum CaptureSource: TaggedDecoding, Hashable, Sendable {
    case windows(numbers: [CGWindowID])
    case element(ref: Int)
    case region(frame: CGRect)

    package enum Tag: String {
        case windows, element, region
    }

    private enum Field: CodingKey {
        case numbers, ref, frame
    }

    var ref: Int? { if case .element(let ref) = self { ref } else { nil } }

    package init(tag: Tag, from decoder: any Decoder) throws {
        let fields = try decoder.container(keyedBy: Field.self)
        self =
            switch tag {
                case .windows: .windows(numbers: try fields.decode([CGWindowID].self, forKey: .numbers))
                case .element: .element(ref: try fields.decode(Int.self, forKey: .ref))
                case .region: .region(frame: try fields.decode(CGRect.self, forKey: .frame))
            }
    }
}

package struct LongestSide: RawRepresentable, Decodable, Sendable {
    package let rawValue: Int

    package init?(rawValue: Int) {
        guard rawValue > 0 else { return nil }
        self.rawValue = rawValue
    }
}

package struct Annotation: Decodable, Sendable {
    let frame: CGRect
    let label: String
}

package struct Screenshot: Encodable, Sendable {
    // --- [ENCODING]

    private enum CodingKeys: CodingKey {
        case png, width, height, frame, windows, backingStore, document, activation
    }

    let image: CGImage
    let frame: CGRect
    let windows: [CGWindowID]
    let backingStore: Bool
    let document: URL?
    var activation: ApplicationSession.ActivationState?

    package func encode(to encoder: any Encoder) throws {
        var fields = encoder.container(keyedBy: CodingKeys.self)
        try fields.encode(image.png(), forKey: .png)
        try fields.encode(image.width, forKey: .width)
        try fields.encode(image.height, forKey: .height)
        try fields.encode(frame, forKey: .frame)
        try fields.encode(windows, forKey: .windows)
        try fields.encode(backingStore, forKey: .backingStore)
        try fields.encodeIfPresent(document, forKey: .document)
        try fields.encodeIfPresent(activation, forKey: .activation)
    }
}

struct CapturePlan {
    // --- [CONTENT]

    enum Content {
        case composite(SCContentFilter, windows: [SCWindow], displays: [SCDisplay])
        case displays([(filter: SCContentFilter, frame: CGRect)], windows: [SCWindow])
        case region(scale: Float)
        case backingStore(InstanceState.Window)
    }

    let content: Content
    let frame: CGRect
    let subject: String

    var windows: [CGWindowID] {
        switch content {
            case .composite(_, let windows, _), .displays(_, let windows): windows.map(\.windowID)
            case .region: []
            case .backingStore(let row): [row.number]
        }
    }

    var backingStore: Bool { if case .backingStore = content { true } else { false } }

    func fit(at scale: CGFloat, longestSide: LongestSide?) -> (width: Int, height: Int) {
        let factor: CGFloat = scale * min(1, longestSide.map { limit in CGFloat(limit.rawValue) / (max(frame.width, frame.height) * scale) } ?? 1)
        return (Int((frame.width * factor).rounded()), Int((frame.height * factor).rounded()))
    }

    // --- [CAPTURE]

    func capture(longestSide: LongestSide?) async throws(ApplicationFailure) -> CGImage {
        let subject = "capture of \(self.subject)"
        let parts: [(filter: SCContentFilter, frame: CGRect)]
        switch content {
            case .region(let density):
                let size: (width: Int, height: Int) = fit(at: CGFloat(density), longestSide: longestSide)
                let configuration = SCScreenshotConfiguration()
                configuration.showsCursor = false
                configuration.width = size.width
                configuration.height = size.height
                return try await Task.withTimeout(messagingTimeout * 2, expired: ApplicationFailure(subject: subject, reason: .unanswered)) { () async throws(ApplicationFailure) -> CGImage in
                    let output: SCScreenshotOutput
                    do { output = try await SCScreenshotManager.captureScreenshot(rect: frame, configuration: configuration) } catch is CancellationError {
                        throw ApplicationFailure(subject: subject, reason: .cancelled)
                    } catch {
                        throw ApplicationFailure(subject: subject, reason: .foundation(error as NSError))
                    }
                    guard let image = output.sdrImage else { throw ApplicationFailure(subject: "image of \(subject)", reason: .absent) }
                    return image
                }
            case .composite(let filter, let windows, let displays) where filter.style == .window && !displays.isEmpty:
                let shown: [SCDisplay] = displays.filter { display in display.frame.intersects(frame) }
                let regions: [(filter: SCContentFilter, frame: CGRect)] = shown.map { display in
                    (SCContentFilter(display: display, including: windows), frame.intersection(display.frame))
                }
                do throws(ApplicationFailure) {
                    return try await Self(content: .composite(filter, windows: windows, displays: []), frame: frame, subject: self.subject).capture(longestSide: longestSide)
                } catch let refusal where refusal.reason.is(\.foundation) && !regions.isEmpty {
                    do throws(ApplicationFailure) {
                        return try await Self(content: .displays(regions, windows: windows), frame: frame, subject: self.subject).capture(longestSide: longestSide)
                    } catch let second where second.reason.is(\.foundation) {
                        throw ApplicationFailure(subject: subject, reason: .attempts([refusal, second]))
                    }
                }
            case .composite(let filter, _, _): parts = [(filter, frame)]
            case .displays(let held, _): parts = held
            case .backingStore(let row):
                let stored: CGImage? = (captureWindowList(mainConnection(), [row.number].span, [.ignoreGlobalClipShape, .bestResolution]) as? [CGImage])?.first
                let source: CIImage = stored.map(CIImage.init(cgImage:)) ?? CIImage.empty()
                let peak = CIFilter.areaMaximumAlpha()
                peak.inputImage = source
                peak.extent = source.extent
                var pixel: [UInt8] = [0, 0, 0, 0]
                if let output = peak.outputImage {
                    unsafe rendering.render(output, toBitmap: &pixel, rowBytes: pixel.count, bounds: CGRect(x: 0, y: 0, width: 1, height: 1), format: .RGBA8, colorSpace: nil)
                }
                guard pixel[3] > 0 else { throw ApplicationFailure(subject: "\(row)", reason: .noBackingStore) }
                let scale: (x: CGFloat, y: CGFloat) = (source.extent.width / row.frame.width, source.extent.height / row.frame.height)
                let size: (width: Int, height: Int) = fit(at: scale.x, longestSide: longestSide)
                let area = CGRect(x: (frame.minX - row.frame.minX) * scale.x, y: (row.frame.maxY - frame.maxY) * scale.y, width: frame.width * scale.x, height: frame.height * scale.y)
                let placed: CIImage = source.transformed(
                    by: CGAffineTransform(scaleX: CGFloat(size.width) / area.width, y: CGFloat(size.height) / area.height).translatedBy(x: -area.minX, y: -area.minY),
                    highQualityDownsample: true,
                )
                guard let scaled = rendering.createCGImage(placed, from: CGRect(x: 0, y: 0, width: size.width, height: size.height), format: .RGBA8, colorSpace: stored?.colorSpace) else {
                    throw ApplicationFailure(subject: "image of \(subject)", reason: .absent)
                }
                return scaled
        }
        let density: Float = parts.map(\.filter.pointPixelScale).max() ?? 1
        let size: (width: Int, height: Int) = fit(at: CGFloat(density), longestSide: longestSide)
        let across: CGFloat = CGFloat(size.width) / frame.width
        let down: CGFloat = CGFloat(size.height) / frame.height
        var shots: [(image: CGImage, frame: CGRect)] = []
        for (filter, part) in parts {
            let configuration = SCScreenshotConfiguration()
            configuration.showsCursor = false
            configuration.width = Int((part.width * across).rounded())
            configuration.height = Int((part.height * down).rounded())
            configuration.sourceRect = part.offsetBy(dx: -filter.contentRect.minX, dy: -filter.contentRect.minY)
            let image: CGImage = try await Task.withTimeout(messagingTimeout * 2, expired: ApplicationFailure(subject: subject, reason: .unanswered)) {
                () async throws(ApplicationFailure) -> CGImage in
                let output: SCScreenshotOutput
                do { output = try await SCScreenshotManager.captureScreenshot(contentFilter: filter, configuration: configuration) } catch is CancellationError {
                    throw ApplicationFailure(subject: subject, reason: .cancelled)
                } catch {
                    throw ApplicationFailure(subject: subject, reason: .foundation(error as NSError))
                }
                guard let image = output.sdrImage else { throw ApplicationFailure(subject: "image of \(subject)", reason: .absent) }
                return image
            }
            shots.append((image, part))
        }
        if let only = shots.first, shots.count == 1, only.frame == frame { return only.image }
        let placed: CIImage = shots.reduce(CIImage.empty()) { joint, shot in
            let offset = CGAffineTransform(translationX: (shot.frame.minX - frame.minX) * across, y: (frame.maxY - shot.frame.maxY) * down)
            return CIImage(cgImage: shot.image).transformed(by: offset).composited(over: joint)
        }
        guard let joined = rendering.createCGImage(placed, from: CGRect(x: 0, y: 0, width: size.width, height: size.height), format: .RGBA8, colorSpace: shots.first?.image.colorSpace) else {
            throw ApplicationFailure(subject: "image of \(subject)", reason: .absent)
        }
        return joined
    }
}

extension InstanceState.Window: CustomStringConvertible {
    var description: String { title.map { title in "window \(AttributeValue.Scalar.text(title))" } ?? "untitled window at \(SIMD2(frame.minX, frame.minY).coordinates)" }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension CGImage {
    package func png() throws(ApplicationFailure) -> Data {
        let encoded = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(encoded, UTType.png.identifier as CFString, 1, nil) else {
            throw ApplicationFailure(subject: UTType.png.identifier, reason: .noEncoder(extensions: []))
        }
        CGImageDestinationAddImage(destination, self, [kCGImageDestinationOptimizeColorForSharing: true] as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { throw ApplicationFailure(subject: "PNG image of \(width)×\(height)", reason: .absent) }
        return encoded as Data
    }

    func draw(_ annotations: [Annotation], in area: CGRect) throws(ApplicationFailure) -> CGImage {
        let meeting: [Annotation] = annotations.filter { annotation in annotation.frame.intersects(area) }
        guard !meeting.isEmpty else { return self }
        let subject = "\(meeting.count) annotations on \(width)×\(height) image"
        guard let space = colorSpace,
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
            throw ApplicationFailure(subject: subject, reason: .absent)
        }
        let scale: (x: CGFloat, y: CGFloat) = (CGFloat(width) / area.width, CGFloat(height) / area.height)
        let pixel: CGFloat = min(scale.x, scale.y)
        let font = NSFont.monospacedDigitSystemFont(ofSize: NSFont.smallSystemFontSize * max(1, pixel) / pixel, weight: .semibold)
        let frames: [CGRect] = meeting.map(\.frame)
        context.draw(self, in: CGRect(x: 0, y: 0, width: width, height: height))
        context.translateBy(x: 0, y: CGFloat(height))
        context.scaleBy(x: scale.x, y: -scale.y)
        context.translateBy(x: -area.minX, y: -area.minY)
        context.textMatrix = CGAffineTransform(scaleX: 1, y: -1)
        context.setLineWidth(max(1, pixel) / pixel)
        context.setStrokeColor(NSColor.systemRed.cgColor)
        context.addRects(frames)
        context.strokePath()
        var placed: [CGRect] = []
        for annotation in meeting {
            let line = CTLineCreateWithAttributedString(
                NSAttributedString(string: annotation.label, attributes: [.font: font, NSAttributedString.Key(kCTForegroundColorFromContextAttributeName as String): true])
            )
            let metrics = typographicBounds(of: line)
            let size = CGSize(width: CGFloat(metrics.advance) + metrics.ascent / 2, height: metrics.ascent + metrics.descent)
            let beside: [CGRect] = [
                CGRect(origin: CGPoint(x: annotation.frame.minX, y: annotation.frame.minY - size.height), size: size),
                CGRect(origin: CGPoint(x: annotation.frame.minX, y: annotation.frame.maxY), size: size),
                CGRect(origin: CGPoint(x: annotation.frame.maxX, y: annotation.frame.minY), size: size),
                CGRect(origin: CGPoint(x: annotation.frame.minX - size.width, y: annotation.frame.minY), size: size),
            ]
            let corner = CGPoint(x: min(max(annotation.frame.minX, area.minX), area.maxX - size.width), y: min(max(annotation.frame.minY, area.minY), area.maxY - size.height))
            let label: CGRect =
                beside.first { spot in
                    area.contains(spot) && placed.allSatisfy { held in !spot.intersects(held) }
                        && frames.allSatisfy { other in other.contains(annotation.frame) || !spot.intersects(other) }
                } ?? CGRect(origin: corner, size: size)
            placed.append(label)
            context.setFillColor(NSColor.systemRed.cgColor)
            context.fill(label)
            context.setFillColor(NSColor.white.cgColor)
            context.textPosition = CGPoint(x: label.minX + metrics.ascent / 4, y: label.minY + metrics.ascent)
            CTLineDraw(line, context)
        }
        guard let marked = context.makeImage() else { throw ApplicationFailure(subject: subject, reason: .absent) }
        return marked
    }

    func drew(after first: CGImage, _ second: CGImage) -> Bool {
        guard first.width == width, first.height == height, second.width == width, second.height == height else { return true }
        if first.bytesPerRow == bytesPerRow, second.bytesPerRow == bytesPerRow,
            first.bitsPerPixel == bitsPerPixel, second.bitsPerPixel == bitsPerPixel,
            first.bitmapInfo == bitmapInfo, second.bitmapInfo == bitmapInfo,
            let d0 = first.dataProvider?.data as Data?, let d1 = second.dataProvider?.data as Data?, let d2 = dataProvider?.data as Data?,
            d0.count == d2.count, d1.count == d2.count
        {
            let (s0, s1, s2) = (d0.bytes, d1.bytes, d2.bytes)
            let rowLength = width * (bitsPerPixel / 8)
            for row in 0..<height {
                let offset = row * bytesPerRow
                for column in 0..<rowLength {
                    let index = offset + column
                    let b1 = s1.load(fromByteOffset: index, as: UInt8.self)
                    if s0.load(fromByteOffset: index, as: UInt8.self) == b1, b1 != s2.load(fromByteOffset: index, as: UInt8.self) {
                        return true
                    }
                }
            }
            return false
        }
        let bitmaps: [[UInt8]] = [first, second, self].map { image -> [UInt8] in
            var bytes: [UInt8] = Array(repeating: 0, count: image.width * image.height * 4)
            unsafe rendering.render(
                CIImage(cgImage: image),
                toBitmap: &bytes,
                rowBytes: image.width * 4,
                bounds: CGRect(x: 0, y: 0, width: image.width, height: image.height),
                format: .RGBA8,
                colorSpace: nil,
            )
            return bytes
        }
        let (earlier, later, after) = (bitmaps[0], bitmaps[1], bitmaps[2])
        guard earlier.count == after.count, later.count == after.count else { return true }
        return after.indices.contains { index in earlier[index] == later[index] && later[index] != after[index] }
    }
}

extension Data {
    package func scale(longestSide: LongestSide) throws(ApplicationFailure) -> CGImage {
        let options = [kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceCreateThumbnailWithTransform: true, kCGImageSourceThumbnailMaxPixelSize: longestSide.rawValue] as CFDictionary
        guard let image = CGImageSourceCreateWithData(self as CFData, nil).flatMap({ source in CGImageSourceCreateThumbnailAtIndex(source, 0, options) }) else {
            throw ApplicationFailure(subject: "image from \(count) bytes", reason: .absent)
        }
        return image
    }
}

extension ApplicationSession {
    nonisolated func shareable() async throws(ApplicationFailure) -> SCShareableContent {
        let subject = "ScreenCaptureKit window list"
        await NSApplication.loadApplication()
        return try await Task.withTimeout(messagingTimeout * 2, expired: ApplicationFailure(subject: subject, reason: .unanswered)) { () async throws(ApplicationFailure) -> SCShareableContent in
            do { return try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true) } catch is CancellationError {
                throw ApplicationFailure(subject: subject, reason: .cancelled)
            } catch {
                throw ApplicationFailure(subject: subject, reason: .foundation(error as NSError))
            }
        }
    }

    nonisolated func still(_ ref: Int) async throws(ApplicationFailure) -> CGImage {
        do throws(PrivacyFailure) { try Grant.screenCapture.check() } catch { throw ApplicationFailure(subject: "Screenshot", reason: .privacy(error)) }
        guard let plan = try await capturePlan(.element(ref: ref), showing: []).first else { throw ApplicationFailure(subject: "window for ref \(ref)", reason: .absent) }
        return try await plan.get().capture(longestSide: nil)
    }

    nonisolated func capturePlan(_ source: CaptureSource, showing menus: [Container]) async throws(ApplicationFailure) -> [Result<CapturePlan, ApplicationFailure>] {
        let process: pid_t = instance.process.pid
        let rows: [CGWindowID: InstanceState.Window] = Dictionary(InstanceState.Window.all(.optionAll, of: process, options: [.spaces]).map { row in (row.number, row) }) { first, _ in first }
        let closed = ApplicationFailure(subject: "window", reason: .absent)
        let targets: [Result<(row: InstanceState.Window?, crop: CGRect?, subject: String), ApplicationFailure>] =
            switch (source, menus.isEmpty) {
                case (.windows(let numbers), _): numbers.map { number in rows[number].map { row in .success((row: row, crop: nil, subject: "\(row)")) } ?? .failure(closed) }
                case (.element(let ref), true):
                    [try await frame(of: ref)].map { element in
                        let row: InstanceState.Window? = element.window.flatMap { number in rows[number] }
                        return switch (element.window, row) {
                            case (_, .some(let row)): .success((row: row, crop: element.frame, subject: "element of \(row)"))
                            case (.none, _): .success((row: nil, crop: element.frame, subject: "element at \(SIMD2(element.frame.minX, element.frame.minY).coordinates)"))
                            case (.some, .none): .failure(closed)
                        }
                    }
                case (.element, false):
                    menus.map { menu in
                        let named: String = menu.title.map { title in "menu \(AttributeValue.Scalar.text(title))" } ?? "open menu"
                        return menu.window.flatMap { window in rows[window] }.map { row in .success((row: row, crop: menu.frame, subject: named)) }
                            ?? .failure(ApplicationFailure(subject: "window of \(named)", reason: .absent))
                    }
                case (.region(let frame), _): [.success((row: nil, crop: frame, subject: "region at \(SIMD2(frame.minX, frame.minY).coordinates)"))]
            }
        let parents: [CGWindowID: CGWindowID] = rows.compactMapValues(\.parent)
        let listed: Result<(windows: [SCWindow], displays: [SCDisplay]), ApplicationFailure> = await Result { () async throws(ApplicationFailure) in
            guard targets.contains(where: { target in target.map { held in held.row?.onScreen ?? true } == .success(true) }) else { return ([], []) }
            let content: SCShareableContent = try await shareable()
            return (content.windows.filter { window in window.owningApplication?.processID == process }, content.displays)
        }
        return targets.map { target in
            Result { () throws(ApplicationFailure) -> CapturePlan in
                let (row, crop, subject) = try target.get()
                let bounds: CGRect = [row?.frame, crop].compactMap(\.self).reduce(CGRect.infinite) { area, bound in area.intersection(bound) }
                guard !bounds.isEmpty else { throw ApplicationFailure(subject: "capture of \(subject)", reason: .outsideWindow) }
                let shown: (windows: [SCWindow], displays: [SCDisplay]) = try row?.onScreen == false ? ([], []) : listed.get()
                let named: SCWindow? = row.flatMap { row in shown.windows.first { window in window.windowID == row.number } }
                let floor: Int = named?.windowLayer ?? .min
                let joined: [SCWindow] = shown.windows.filter { window in
                    let descends: Bool = sequence(first: window.windowID) { number in parents[number] }.dropFirst().prefix(parents.count).contains { number in number == row?.number }
                    return descends || (window.windowLayer > floor && crop?.intersects(window.frame) == true)
                }
                let windows: [SCWindow] = row == nil ? joined : named.map { named in [named] + joined } ?? []
                let area: CGRect = crop == nil ? joined.map(\.frame).reduce(bounds) { area, next in area.union(next) } : bounds
                let displays: [SCDisplay] = shown.displays.filter { display in display.frame.intersects(area) }
                if windows.isEmpty, row == nil {
                    let visible: CGRect = displays.map { display in area.intersection(display.frame) }.filter { rect in !rect.isEmpty }.reduce(CGRect.null) { acc, next in acc.union(next) }
                    guard !visible.isEmpty else { throw ApplicationFailure(subject: "display for \(subject)", reason: .absent) }
                    let density: Float = displays.map { display in SCContentFilter(display: display, excludingWindows: []).pointPixelScale }.max() ?? 1
                    return CapturePlan(content: .region(scale: density), frame: visible, subject: subject)
                }
                let filters: [SCContentFilter] =
                    switch (windows.first, row) {
                        case (.some(let only), _) where windows.count == 1: [SCContentFilter(desktopIndependentWindow: only)]
                        case (.some, _): displays.map { display in SCContentFilter(display: display, including: windows) }
                        case (.none, _): []
                    }
                let parts: [(filter: SCContentFilter, frame: CGRect)] = filters.map { filter in (filter, area.intersection(filter.contentRect)) }.filter { part in !part.frame.isEmpty }
                return switch (parts.first, row) {
                    case (.some(let part), _) where parts.count == 1:
                        CapturePlan(content: .composite(part.filter, windows: windows, displays: displays), frame: part.frame, subject: subject)
                    case (.some, _):
                        CapturePlan(content: .displays(parts, windows: windows), frame: parts.reduce(CGRect.null) { joint, part in joint.union(part.frame) }, subject: subject)
                    case (.none, .some(let row)) where row.shared: CapturePlan(content: .backingStore(row), frame: bounds, subject: subject)
                    case (.none, .some(let row)): throw ApplicationFailure(subject: "\(row)", reason: .closedToCapture)
                    case (.none, .none): throw ApplicationFailure(subject: "display for \(subject)", reason: .absent)
                }
            }
        }
    }

    package nonisolated func capture(
        _ source: CaptureSource,
        longestSide: LongestSide? = nil,
        annotations: [Annotation] = [],
    ) async throws(ApplicationFailure) -> [Result<Screenshot, ApplicationFailure>] {
        do throws(PrivacyFailure) { try Grant.screenCapture.check() } catch { throw ApplicationFailure(subject: "Screenshot", reason: .privacy(error)) }
        async let documents: [CGWindowID: URL] = self.documents()
        let (taken, activation, restored) = try await presenting(source.ref) {
            (menus: [Container]) async throws(ApplicationFailure) -> [Result<(image: CGImage, plan: CapturePlan), ApplicationFailure>] in
            var captured: [Result<(image: CGImage, plan: CapturePlan), ApplicationFailure>] = []
            for plan in try await capturePlan(source, showing: menus) {
                captured.append(
                    await Result { () async throws(ApplicationFailure) -> (image: CGImage, plan: CapturePlan) in
                        let planned: CapturePlan = try plan.get()
                        return (try await planned.capture(longestSide: longestSide).draw(annotations, in: planned.frame), planned)
                    }
                )
            }
            return captured
        }
        let shown: [CGWindowID: URL] = await documents
        let shots: [Result<Screenshot, ApplicationFailure>] = taken.map { result in
            result.map { shot in
                Screenshot(
                    image: shot.image,
                    frame: shot.plan.frame,
                    windows: shot.plan.windows,
                    backingStore: shot.plan.backingStore,
                    document: shot.plan.windows.lazy.compactMap { number in shown[number] }.first,
                    activation: activation,
                )
            }
        }
        return shots + [restored].compactMap { failure in failure.map(Result.failure) }
    }
}
