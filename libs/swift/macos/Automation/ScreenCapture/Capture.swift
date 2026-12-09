import AppKit
import CasePathsCore
import Concurrency
package import CoreGraphics
import CoreImage.CIFilterBuiltins
import Encoding
package import Foundation
import Privacy
import Processes
import SPI.SkyLight
@unsafe @preconcurrency import ScreenCaptureKit

// --- [MODELS] --------------------------------------------------------------------------

package struct Capture: Encodable, Sendable {
    // --- [TYPES]

    package enum Source: TaggedDecoding, Hashable, Sendable {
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

    package enum Mode: TaggedDecoding, Sendable {
        package enum Tag: String, Decodable, Sendable {
            case still, recording
        }

        private enum CodingKeys: CodingKey {
            case annotations, text, keyFrameLimit, duration, movie
        }

        case still(annotations: [Annotation], text: Bool)
        case recording(keyFrameLimit: Recording.KeyFrameLimit, duration: Duration, movie: URL?)

        package init(tag: Tag, from decoder: any Decoder) throws {
            let fields = try decoder.container(keyedBy: CodingKeys.self)
            self =
                switch tag {
                    case .still:
                        try .still(
                            annotations: fields.decode([Annotation].self, forKey: .annotations),
                            text: fields.decodeIfPresent(Bool.self, forKey: .text) ?? false,
                        )
                    case .recording:
                        try .recording(
                            keyFrameLimit: fields.decode(Recording.KeyFrameLimit.self, forKey: .keyFrameLimit),
                            duration: .milliseconds(fields.decode(Double.self, forKey: .duration)),
                            movie: fields.decodeIfPresent(URL.self, forKey: .movie),
                        )
                }
        }
    }

    private enum CodingKeys: CodingKey {
        case png, width, height, frame, windows, backingStore, document, activation, text, barcodes, tables
    }

    // --- [STATE]

    let image: CGImage
    let frame: CGRect
    let windows: [CGWindowID]
    let backingStore: Bool
    let document: URL?
    var activation: ApplicationSession.ActivationState?
    let recognized: Recognition?

    // --- [CODING]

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
        if let lines = recognized?.text, !lines.isEmpty { try fields.encode(lines, forKey: .text) }
        if let codes = recognized?.barcodes, !codes.isEmpty { try fields.encode(codes, forKey: .barcodes) }
        if let tables = recognized?.tables, !tables.isEmpty { try fields.encode(tables, forKey: .tables) }
    }

    // --- [UTILITIES]

    package static func scale(_ data: Data, longestSide: LongestSide) throws(ApplicationFailure) -> CGImage {
        try data.scale(longestSide: longestSide)
    }

    package static func png(of image: CGImage) throws(ApplicationFailure) -> Data {
        try image.png()
    }

    // --- [SCREEN]

    package static func screen(longestSide: LongestSide?) async throws(ApplicationFailure) -> [Result<Self, ApplicationFailure>] {
        if let missing = Permission.screenCapture.missing { throw ApplicationFailure(subject: "screenshot", reason: .privacy(missing)) }
        let plans: [CapturePlan] = try await CapturePlan.displays()
        let taken: [Int: Result<Self, ApplicationFailure>] = await withTaskGroup(of: (Int, Result<Self, ApplicationFailure>).self) { group in
            for (index, plan) in plans.enumerated() {
                group.addTask {
                    let shot = await Result { () async throws(ApplicationFailure) -> Self in
                        Self(image: try await plan.capture(longestSide: longestSide), frame: plan.frame, windows: plan.windows, backingStore: false, document: nil, recognized: nil)
                    }
                    return (index, shot)
                }
            }
            return await group.reduce(into: [:]) { held, entry in held[entry.0] = entry.1 }
        }
        return plans.indices.compactMap { index in taken[index] }
    }
}

struct CapturePlan: Sendable {
    // --- [CONTENT]

    enum Content: Sendable {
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

    func fit(at scale: CGFloat, longestSide: Capture.LongestSide?) -> (width: Int, height: Int) {
        let longest: CGFloat = max(frame.width, frame.height) * scale
        let factor: CGFloat = scale * min(1, longestSide.flatMap { limit in longest > 0 ? CGFloat(limit.rawValue) / longest : nil } ?? 1)
        return (max(1, Int((frame.width * factor).rounded())), max(1, Int((frame.height * factor).rounded())))
    }

    // --- [CAPTURE]

    static func shareable() async throws(ApplicationFailure) -> SCShareableContent {
        let subject = "ScreenCaptureKit"
        await NSApplication.loadApplication()
        return try await Task.withTimeout(messagingTimeout * 2, expired: ApplicationFailure(subject: subject, reason: .unanswered)) { () async throws(ApplicationFailure) -> SCShareableContent in
            do { return try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true) } catch is CancellationError {
                throw ApplicationFailure(subject: subject, reason: .cancelled)
            } catch {
                throw ApplicationFailure(subject: subject, reason: .foundation(error as NSError))
            }
        }
    }

    static func displays() async throws(ApplicationFailure) -> [Self] {
        let content: SCShareableContent = try await shareable()
        return content.displays.map { display in
            let shown: [SCWindow] = content.windows.filter { window in window.frame.intersects(display.frame) }
            return Self(
                content: .composite(SCContentFilter(display: display, excludingWindows: []), windows: shown, displays: [display]),
                frame: display.frame,
                subject: "display \(display.displayID)",
            )
        }
    }

    private static func take(subject: String, _ work: @escaping @Sendable () async throws -> SCScreenshotOutput) async throws(ApplicationFailure) -> CGImage {
        try await Task.withTimeout(messagingTimeout * 2, expired: ApplicationFailure(subject: subject, reason: .unanswered)) { () async throws(ApplicationFailure) -> CGImage in
            let output: SCScreenshotOutput
            do { output = try await work() } catch is CancellationError {
                throw ApplicationFailure(subject: subject, reason: .cancelled)
            } catch {
                throw ApplicationFailure(subject: subject, reason: .foundation(error as NSError))
            }
            guard let image = output.sdrImage else { throw ApplicationFailure(subject: subject, reason: .absent) }
            return image
        }
    }

    func capture(longestSide: Capture.LongestSide?) async throws(ApplicationFailure) -> CGImage {
        let subject = "capture \(self.subject)"
        switch content {
            case .region(let density):
                let size: (width: Int, height: Int) = fit(at: CGFloat(density), longestSide: longestSide)
                let configuration = SCScreenshotConfiguration()
                configuration.showsCursor = false
                configuration.width = size.width
                configuration.height = size.height
                return try await Self.take(subject: subject) { try await SCScreenshotManager.captureScreenshot(rect: frame, configuration: configuration) }
            case .composite(let filter, let windows, let displays) where filter.style == .window && !displays.isEmpty:
                let shown: [SCDisplay] = displays.filter { display in display.frame.intersects(frame) }
                let regions: [(filter: SCContentFilter, frame: CGRect)] = shown.map { display in
                    (SCContentFilter(display: display, including: windows), frame.intersection(display.frame))
                }
                do throws(ApplicationFailure) {
                    return try await captureParts([(filter, frame)], longestSide: longestSide, subject: subject)
                } catch let refusal where refusal.reason.is(\.foundation) && !regions.isEmpty {
                    do throws(ApplicationFailure) {
                        return try await captureParts(regions, longestSide: longestSide, subject: subject)
                    } catch let second where second.reason.is(\.foundation) {
                        throw ApplicationFailure(subject: subject, reason: .attempts([refusal, second]))
                    }
                }
            case .composite(let filter, _, _):
                return try await captureParts([(filter, frame)], longestSide: longestSide, subject: subject)
            case .displays(let held, _):
                return try await captureParts(held, longestSide: longestSide, subject: subject)
            case .backingStore(let row):
                return try captureBackingStore(row: row, longestSide: longestSide, subject: subject)
        }
    }

    private func captureBackingStore(row: InstanceState.Window, longestSide: Capture.LongestSide?, subject: String) throws(ApplicationFailure) -> CGImage {
        let captured: AnyObject? = (unsafe SLSHWCaptureWindowList(SLSMainConnectionID(), [row.number], 1, [.ignoreGlobalClipShape, .bestResolution]) as? [AnyObject])?.first
        guard let stored = captured.flatMap({ image in unsafe CFGetTypeID(image) == CGImage.typeID ? unsafeDowncast(image, to: CGImage.self) : nil }) else {
            throw ApplicationFailure(subject: "\(row)", reason: .noBackingStore)
        }
        let isOpaque: Bool =
            switch stored.alphaInfo {
                case .none, .noneSkipFirst, .noneSkipLast: true
                default: false
            }
        if !isOpaque {
            let source = CIImage(cgImage: stored)
            let peak = CIFilter.areaMaximumAlpha()
            peak.inputImage = source
            peak.extent = source.extent
            guard let output = peak.outputImage else { throw ApplicationFailure(subject: "\(row)", reason: .refused) }
            var alpha: UInt8 = 0
            unsafe rendering.render(output, toBitmap: &alpha, rowBytes: MemoryLayout<UInt8>.size, bounds: output.extent, format: .A8, colorSpace: nil)
            guard alpha > 0 else { throw ApplicationFailure(subject: "\(row)", reason: .noBackingStore) }
        }
        guard stored.width > 0, stored.height > 0, row.frame.width > 0, row.frame.height > 0 else {
            throw ApplicationFailure(subject: "\(row)", reason: .noBackingStore)
        }
        let scale: (x: CGFloat, y: CGFloat) = (CGFloat(stored.width) / row.frame.width, CGFloat(stored.height) / row.frame.height)
        let size: (width: Int, height: Int) = fit(at: scale.x, longestSide: longestSide)
        if frame == row.frame, size.width == stored.width, size.height == stored.height { return stored }
        let source = CIImage(cgImage: stored)
        let area = CGRect(x: (frame.minX - row.frame.minX) * scale.x, y: (row.frame.maxY - frame.maxY) * scale.y, width: frame.width * scale.x, height: frame.height * scale.y)
        guard area.width > 0, area.height > 0 else { throw ApplicationFailure(subject: subject, reason: .absent) }
        let placed: CIImage = source.transformed(
            by: CGAffineTransform(scaleX: CGFloat(size.width) / area.width, y: CGFloat(size.height) / area.height).translatedBy(x: -area.minX, y: -area.minY),
            highQualityDownsample: true,
        )
        guard let scaled = rendering.createCGImage(placed, from: CGRect(x: 0, y: 0, width: size.width, height: size.height), format: .RGBA8, colorSpace: stored.colorSpace) else {
            throw ApplicationFailure(subject: subject, reason: .absent)
        }
        return scaled
    }

    private func captureParts(_ parts: [(filter: SCContentFilter, frame: CGRect)], longestSide: Capture.LongestSide?, subject: String) async throws(ApplicationFailure) -> CGImage {
        guard !parts.isEmpty, frame.width > 0, frame.height > 0 else { throw ApplicationFailure(subject: subject, reason: .absent) }
        let density: Float = parts.map(\.filter.pointPixelScale).max() ?? 1
        let size: (width: Int, height: Int) = fit(at: CGFloat(density), longestSide: longestSide)
        let across: CGFloat = CGFloat(size.width) / frame.width
        let down: CGFloat = CGFloat(size.height) / frame.height
        let shots: [(image: CGImage, frame: CGRect)]
        if parts.count == 1, let only = parts.first {
            let configuration = Self.makeConfiguration(part: only.frame, filter: only.filter, across: across, down: down)
            let image: CGImage = try await Self.take(subject: subject) { try await SCScreenshotManager.captureScreenshot(contentFilter: only.filter, configuration: configuration) }
            if only.frame == frame { return image }
            shots = [(image, only.frame)]
        } else {
            shots = try await withTaskGroup(of: (Int, Result<(image: CGImage, frame: CGRect), ApplicationFailure>).self) { group -> Result<[(image: CGImage, frame: CGRect)], ApplicationFailure> in
                for (index, part) in parts.enumerated() {
                    let configuration = Self.makeConfiguration(part: part.frame, filter: part.filter, across: across, down: down)
                    group.addTask {
                        let taken = await Result { () async throws(ApplicationFailure) -> (image: CGImage, frame: CGRect) in
                            let image = try await Self.take(subject: subject) { try await SCScreenshotManager.captureScreenshot(contentFilter: part.filter, configuration: configuration) }
                            return (image, part.frame)
                        }
                        return (index, taken)
                    }
                }
                var ordered: [(image: CGImage, frame: CGRect)?] = Array(repeating: nil, count: parts.count)
                for await (index, result) in group {
                    switch result {
                        case .success(let shot): ordered[index] = shot
                        case .failure(let failure):
                            group.cancelAll()
                            return .failure(failure)
                    }
                }
                return .success(ordered.compactMap(\.self))
            }.get()
        }
        let placed: CIImage = shots.reduce(CIImage.empty()) { joint, shot in
            let offset = CGAffineTransform(translationX: (shot.frame.minX - frame.minX) * across, y: (frame.maxY - shot.frame.maxY) * down)
            return CIImage(cgImage: shot.image).transformed(by: offset).composited(over: joint)
        }
        guard let joined = rendering.createCGImage(placed, from: CGRect(x: 0, y: 0, width: size.width, height: size.height), format: .RGBA8, colorSpace: shots.first?.image.colorSpace) else {
            throw ApplicationFailure(subject: subject, reason: .absent)
        }
        return joined
    }

    private static func makeConfiguration(part: CGRect, filter: SCContentFilter, across: CGFloat, down: CGFloat) -> SCScreenshotConfiguration {
        let configuration = SCScreenshotConfiguration()
        configuration.showsCursor = false
        configuration.ignoreShadows = true
        configuration.width = max(1, Int((part.width * across).rounded()))
        configuration.height = max(1, Int((part.height * down).rounded()))
        configuration.sourceRect = part.offsetBy(dx: -filter.contentRect.minX, dy: -filter.contentRect.minY)
        return configuration
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension ApplicationSession {
    nonisolated func still(_ ref: Int) async throws(ApplicationFailure) -> CGImage {
        if let missing = Permission.screenCapture.missing { throw ApplicationFailure(subject: "screenshot", reason: .privacy(missing)) }
        guard let plan = try await capturePlan(.element(ref: ref), showing: []).plans.first else { throw ApplicationFailure(subject: "window ref \(ref)", reason: .absent) }
        return try await plan.get().capture(longestSide: nil)
    }

    nonisolated func capturePlan(
        _ source: Capture.Source,
        showing menus: [Container],
        reusing cachedContent: SCShareableContent? = nil,
    ) async throws(ApplicationFailure) -> (plans: [Result<CapturePlan, ApplicationFailure>], content: SCShareableContent?) {
        let process: pid_t = instance.process.pid
        let rows: [CGWindowID: InstanceState.Window] = try Dictionary(InstanceState.Window.querySpaces(of: InstanceState.Window.all(.optionAll, of: process)).map { row in (row.number, row) }) {
            first,
            _ in first
        }
        let closed = ApplicationFailure(subject: "window", reason: .absent)
        let targets: [Result<(row: InstanceState.Window?, crop: CGRect?, subject: String), ApplicationFailure>] =
            switch (source, menus.isEmpty) {
                case (.windows(let numbers), _): numbers.map { number in rows[number].map { row in .success((row: row, crop: nil, subject: "\(row)")) } ?? .failure(closed) }
                case (.element(let ref), true):
                    [try await frame(of: ref)].map { element in
                        let row: InstanceState.Window? = element.window.flatMap { number in rows[number] }
                        return switch (element.window, row) {
                            case (_, .some(let row)): .success((row: row, crop: element.frame, subject: "element \(row)"))
                            case (.none, _): .success((row: nil, crop: element.frame, subject: "element \(SIMD2(element.frame.minX, element.frame.minY).coordinates)"))
                            case (.some, .none): .failure(closed)
                        }
                    }
                case (.element, false):
                    menus.map { menu in
                        let named: String = menu.title.map { title in "menu \(AttributeValue.Scalar.text(title))" } ?? "menu"
                        return menu.window.flatMap { window in rows[window] }.map { row in .success((row: row, crop: menu.frame, subject: named)) }
                            ?? .failure(ApplicationFailure(subject: named, reason: .absent))
                    }
                case (.region(let frame), _): [.success((row: nil, crop: frame, subject: "region \(SIMD2(frame.minX, frame.minY).coordinates)"))]
            }
        let parents: [CGWindowID: CGWindowID] = rows.compactMapValues(\.parent)
        var fetchedContent: SCShareableContent? = cachedContent
        let listed: Result<(windows: [SCWindow], displays: [SCDisplay]), ApplicationFailure> = await Result { () async throws(ApplicationFailure) in
            guard targets.contains(where: { target in target.map { held in held.row?.onScreen ?? true } == .success(true) }) else { return ([], []) }
            let content: SCShareableContent
            if let existing = cachedContent {
                content = existing
            } else {
                content = try await CapturePlan.shareable()
                fetchedContent = content
            }
            return (content.windows.filter { window in window.owningApplication?.processID == process }, content.displays)
        }
        let plans: [Result<CapturePlan, ApplicationFailure>] = targets.map { target in
            Result { () throws(ApplicationFailure) -> CapturePlan in
                let (row, crop, subject) = try target.get()
                let bounds: CGRect = [row?.frame, crop].compactMap(\.self).reduce(CGRect.infinite) { area, bound in area.intersection(bound) }
                guard !bounds.isEmpty else { throw ApplicationFailure(subject: subject, reason: .outsideWindow) }
                let shown: (windows: [SCWindow], displays: [SCDisplay]) = try row?.onScreen == false ? ([], []) : listed.get()
                let named: SCWindow? = row.flatMap { row in shown.windows.first { window in window.windowID == row.number } }
                let floor: Int = named?.windowLayer ?? .min
                let joined: [SCWindow] = shown.windows.filter { window in
                    let descends: Bool = Swift.sequence(first: window.windowID) { number in parents[number] }.dropFirst().prefix(parents.count).contains { number in number == row?.number }
                    return descends || (window.windowLayer > floor && crop?.intersects(window.frame) == true)
                }
                let windows: [SCWindow] = row == nil ? joined : named.map { named in [named] + joined } ?? []
                let area: CGRect = crop == nil ? joined.map(\.frame).reduce(bounds) { area, next in area.union(next) } : bounds
                let displays: [SCDisplay] = shown.displays.filter { display in display.frame.intersects(area) }
                if windows.isEmpty, row == nil {
                    let visible: CGRect = displays.map { display in area.intersection(display.frame) }.filter { rect in !rect.isEmpty }.reduce(CGRect.null) { acc, next in acc.union(next) }
                    guard !visible.isEmpty else { throw ApplicationFailure(subject: subject, reason: .absent) }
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
                    case (.none, .none): throw ApplicationFailure(subject: subject, reason: .absent)
                }
            }
        }
        return (plans, fetchedContent)
    }

    package nonisolated func capture(
        _ source: Capture.Source,
        longestSide: Capture.LongestSide? = nil,
        annotations: [Capture.Annotation] = [],
        recognizeText: Bool = false,
    ) async throws(ApplicationFailure) -> (frames: [Result<Capture, ApplicationFailure>], restored: ApplicationFailure?) {
        if let missing = Permission.screenCapture.missing { throw ApplicationFailure(subject: "screenshot", reason: .privacy(missing)) }
        async let documents: [CGWindowID: URL] = self.documents()
        let targetLanguage: Locale.Language? = recognizeText ? await language : nil
        let captureSide: Capture.LongestSide? = recognizeText ? nil : longestSide
        let (rawCaptures, activation, restored) = try await presenting(source.ref) {
            (menus: [Container]) async throws(ApplicationFailure) -> [Result<(image: CGImage, plan: CapturePlan), ApplicationFailure>] in
            let plans = try await capturePlan(source, showing: menus).plans
            return await withTaskGroup(of: (Int, Result<(image: CGImage, plan: CapturePlan), ApplicationFailure>).self) { group in
                for (index, plan) in plans.enumerated() {
                    group.addTask {
                        let result = await Result { () async throws(ApplicationFailure) -> (image: CGImage, plan: CapturePlan) in
                            let planned = try plan.get()
                            let raw = try await planned.capture(longestSide: captureSide)
                            return (raw, planned)
                        }
                        return (index, result)
                    }
                }
                var ordered: [Result<(image: CGImage, plan: CapturePlan), ApplicationFailure>?] = Array(repeating: nil, count: plans.count)
                for await (index, result) in group { ordered[index] = result }
                return ordered.compactMap(\.self)
            }
        }
        let shown: [CGWindowID: URL] = await documents
        let frames: [Result<Capture, ApplicationFailure>] = await withTaskGroup(of: (Int, Result<Capture, ApplicationFailure>).self) { group in
            for (index, entry) in rawCaptures.enumerated() {
                group.addTask {
                    let built = await Result { () async throws(ApplicationFailure) -> Capture in
                        let (raw, planned) = try entry.get()
                        let sized: CGImage = if recognizeText, let longestSide { try raw.scaled(longestSide: longestSide) } else { raw }
                        let recognized: Recognition? =
                            if let targetLanguage {
                                try await Recognition.recognize(
                                    in: raw,
                                    frame: planned.frame,
                                    language: targetLanguage,
                                    purpose: .capture(delivered: CGSize(width: sized.width, height: sized.height)),
                                )
                            } else {
                                nil
                            }
                        let marked: CGImage = try sized.draw(annotations, in: planned.frame)
                        return Capture(
                            image: marked,
                            frame: planned.frame,
                            windows: planned.windows,
                            backingStore: planned.backingStore,
                            document: planned.windows.lazy.compactMap { number in shown[number] }.first,
                            activation: activation,
                            recognized: recognized,
                        )
                    }
                    return (index, built)
                }
            }
            var ordered: [Result<Capture, ApplicationFailure>?] = Array(repeating: nil, count: rawCaptures.count)
            for await (index, result) in group { ordered[index] = result }
            return ordered.compactMap(\.self)
        }
        return (frames, restored)
    }

    nonisolated func recognizeText(
        in windows: [CGWindowID],
        labels: Set<String>,
    ) async throws(ApplicationFailure) -> [CGWindowID: [RecognizedText]] {
        guard !windows.isEmpty else { return [:] }
        if let missing = Permission.screenCapture.missing { throw ApplicationFailure(subject: "screenshot", reason: .privacy(missing)) }
        let plans = try await capturePlan(.windows(numbers: windows), showing: []).plans
        let targetLanguage = await language
        return try await withTaskGroup(of: (CGWindowID, Result<[RecognizedText]?, ApplicationFailure>).self) { group -> Result<[CGWindowID: [RecognizedText]], ApplicationFailure> in
            for (window, plan) in zip(windows, plans) {
                group.addTask {
                    let recognized = await Result { () async throws(ApplicationFailure) -> [RecognizedText]? in
                        do throws(ApplicationFailure) {
                            let planned = try plan.get()
                            let image = try await planned.capture(longestSide: nil)
                            return try await Recognition.recognize(in: image, frame: planned.frame, language: targetLanguage, purpose: .labels(labels)).text
                        } catch  where error.reason.is(\.absent) || error.reason.is(\.noBackingStore) {
                            return nil
                        }
                    }
                    return (window, recognized)
                }
            }
            var found: [CGWindowID: [RecognizedText]] = [:]
            for await (window, result) in group {
                switch result {
                    case .success(let lines?): found[window] = lines
                    case .success(nil): continue
                    case .failure(let failure):
                        group.cancelAll()
                        return .failure(failure)
                }
            }
            return .success(found)
        }
        .get()
    }
}
