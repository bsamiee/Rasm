import AppKit
import Applications
import CasePathsCore
package import CoreGraphics
import Encoding
package import Foundation
import Privacy
import Processes
@unsafe @preconcurrency import ScreenCaptureKit
import WindowServer

// --- [MODELS] --------------------------------------------------------------------------

package struct Capture: Encodable, Sendable {
    // --- [TYPES]

    @TaggedDecodable
    package enum Source: Hashable, Sendable {
        case windows(numbers: [CGWindowID])
        case element(ref: Int)
        case region(frame: CGRect)

        var ref: Int? {
            if case .element(let ref) = self { ref } else { nil }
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

    package enum Mode: Decodable, Sendable {
        @TaggedDecodable
        fileprivate enum Decoded {
            case still(annotations: [Capture.Annotation], text: Bool?)
            case recording(keyFrameLimit: Recording.KeyFrameLimit, duration: Double, movie: URL?)
        }

        case still(annotations: [Annotation], text: Bool)
        case recording(keyFrameLimit: Recording.KeyFrameLimit, duration: Duration, movie: URL?)

        package init(from decoder: any Decoder) throws {
            self =
                switch try Decoded(from: decoder) {
                    case .still(let annotations, let text):
                        .still(annotations: annotations, text: text ?? false)
                    case .recording(let keyFrameLimit, let duration, let movie):
                        .recording(keyFrameLimit: keyFrameLimit, duration: .milliseconds(duration), movie: movie)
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

    consuming func with(_ edit: (inout Self) -> Void) -> Self {
        edit(&self)
        return self
    }

    package static func scale(_ data: Data, longestSide: LongestSide) throws(AutomationError) -> CGImage {
        try data.scale(longestSide: longestSide)
    }

    package static func png(of image: CGImage) throws(AutomationError) -> Data {
        try image.png()
    }

    // --- [SCREEN]

    package static func screen(longestSide: LongestSide?) async throws(AutomationError) -> [Result<Self, AutomationError>] {
        if let missing = Permission.screenCapture.missing {
            throw AutomationError(subject: "screenshot", reason: .privacy(missing))
        }
        let plans: [CapturePlan] = try await CapturePlan.displays()
        return await concurrentMap(plans) { plan in
            await Result { () async throws(AutomationError) -> Self in
                Self(
                    image: try await plan.capture(longestSide: longestSide),
                    frame: plan.frame,
                    windows: plan.windows,
                    backingStore: false,
                    document: nil,
                    recognized: nil,
                )
            }
        }
    }
}

struct CapturePlan: Sendable {
    // --- [TYPES]

    enum Content: Sendable {
        case backingStore(row: InstanceState.Window, connection: ServerConnection)
        case filter(SCContentFilter, windows: [CGWindowID], displays: [SCDisplay], density: Float)
        case regions([(filter: SCContentFilter, frame: CGRect)], windows: [CGWindowID])
    }

    // --- [PROPERTIES]

    let content: Content
    let frame: CGRect
    let subject: String

    var windows: [CGWindowID] {
        switch content {
            case .backingStore(let row, _): [row.number]
            case .filter(_, let windows, _, _), .regions(_, let windows): windows
        }
    }

    var backingStore: Bool {
        if case .backingStore = content { true } else { false }
    }

    // --- [OPERATIONS]

    func fit(at scale: CGFloat, longestSide: Capture.LongestSide?) -> (width: Int, height: Int) {
        let longest: CGFloat = max(frame.width, frame.height) * scale
        let factor: CGFloat = scale * min(1, longestSide.flatMap { limit in longest > 0 ? CGFloat(limit.rawValue) / longest : nil } ?? 1)
        return (width: max(1, Int((frame.width * factor).rounded())), height: max(1, Int((frame.height * factor).rounded())))
    }

    static func shareable() async throws(AutomationError) -> SCShareableContent {
        let subject = "ScreenCaptureKit"
        do {
            return try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true)
        } catch is CancellationError {
            throw AutomationError(subject: subject, reason: .cancelled)
        } catch {
            if let missing = Permission.screenCapture.missing {
                throw AutomationError(subject: subject, reason: .privacy(missing))
            }
            throw AutomationError(subject: subject, reason: .foundation(error as NSError))
        }
    }

    static func displays() async throws(AutomationError) -> [Self] {
        let content: SCShareableContent = try await shareable()
        return content.displays.map { display in
            let shown: [SCWindow] = content.windows.filter { window in window.frame.intersects(display.frame) }
            let filter = SCContentFilter(display: display, excludingWindows: [])
            return Self(
                content: .filter(filter, windows: shown.map(\.windowID), displays: [display], density: filter.pointPixelScale),
                frame: display.frame,
                subject: "display \(display.displayID)",
            )
        }
    }

    private static func take(subject: String, _ work: () async throws -> SCScreenshotOutput) async throws(AutomationError) -> CGImage {
        let output: SCScreenshotOutput =
            switch await Result(catching: work) {
                case .success(let output): output
                case .failure(let error) where error is CancellationError: throw AutomationError(subject: subject, reason: .cancelled)
                case .failure(let error): throw AutomationError(subject: subject, reason: .foundation(error as NSError))
            }
        guard let image = output.sdrImage ?? output.hdrImage else { throw AutomationError(subject: subject, reason: .absent) }
        return image
    }

    func capture(longestSide: Capture.LongestSide?) async throws(AutomationError) -> CGImage {
        let subject = "capture \(self.subject)"
        switch content {
            case .backingStore(let row, let connection):
                return try await captureBackingStore(row: row, connection: connection, longestSide: longestSide, subject: subject)
            case .filter(let filter, _, let displays, let density):
                let size: (width: Int, height: Int) = fit(at: CGFloat(density), longestSide: longestSide)
                let configuration = SCScreenshotConfiguration()
                configuration.showsCursor = false
                configuration.ignoreShadows = true
                configuration.width = size.width
                configuration.height = size.height
                configuration.sourceRect = frame.offsetBy(dx: -filter.contentRect.minX, dy: -filter.contentRect.minY)
                do throws(AutomationError) {
                    return try await Self.take(subject: subject) {
                        try await SCScreenshotManager.captureScreenshot(contentFilter: filter, configuration: configuration)
                    }
                } catch let refusal where refusal.reason.is(\.foundation) && !displays.isEmpty {
                    let overlapping = displays.filter { display in display.frame.intersects(frame) }
                    let regions: [(filter: SCContentFilter, frame: CGRect)] = overlapping.compactMap { display in
                        let intersected = frame.intersection(display.frame)
                        return intersected.isEmpty ? nil : (SCContentFilter(display: display, excludingWindows: []), intersected)
                    }
                    guard !regions.isEmpty else { throw refusal }
                    do throws(AutomationError) {
                        return try await captureParts(regions, longestSide: longestSide, subject: subject)
                    } catch let second where second.reason.is(\.foundation) {
                        throw AutomationError(subject: subject, reason: .attempts([refusal, second]))
                    }
                }
            case .regions(let parts, _):
                return try await captureParts(parts, longestSide: longestSide, subject: subject)
        }
    }

    private func captureBackingStore(
        row: InstanceState.Window,
        connection: ServerConnection,
        longestSide: Capture.LongestSide?,
        subject: String,
    ) async throws(AutomationError) -> CGImage {
        let service = CaptureService(
            connection: connection,
            catalog: WindowCatalog(connection: connection),
            policy: CapturePolicy(
                source: .backingStore,
                includeChildSheets: false,
                markTransientCache: true,
                rejectZeroAlphaBackingStore: true,
            ),
        )
        let captured: CapturedWindowFrame =
            switch await Result(catching: { () async throws(WindowServerError) in try await service.captureWindow(row.number) }) {
                case .success(let frame): frame
                case .failure(let error): throw AutomationError(error)
            }
        return try captured.image.croppedAndScaled(
            to: frame,
            within: row.frame,
            longestSide: longestSide,
            subject: subject,
        )
    }

    private func captureParts(_ parts: [(filter: SCContentFilter, frame: CGRect)], longestSide: Capture.LongestSide?, subject: String) async throws(AutomationError) -> CGImage {
        guard !parts.isEmpty, frame.width > 0, frame.height > 0 else { throw AutomationError(subject: subject, reason: .absent) }
        let density: Float = parts.map(\.filter.pointPixelScale).max() ?? 1
        let size: (width: Int, height: Int) = fit(at: CGFloat(density), longestSide: longestSide)
        let across: CGFloat = CGFloat(size.width) / frame.width
        let down: CGFloat = CGFloat(size.height) / frame.height
        let shots: [(image: CGImage, frame: CGRect)] = try await concurrentMap(parts) { part async throws(AutomationError) -> (image: CGImage, frame: CGRect) in
            let configuration = Self.makeConfiguration(part: part.frame, filter: part.filter, across: across, down: down)
            let image = try await Self.take(subject: subject) {
                try await SCScreenshotManager.captureScreenshot(contentFilter: part.filter, configuration: configuration)
            }
            return (image, part.frame)
        }
        if shots.count == 1, let only = shots.first, only.frame == frame { return only.image }
        return try CGImage.composite(shots, in: frame, size: size, subject: subject)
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

    static func build(
        from targets: [Result<(row: InstanceState.Window?, crop: CGRect?, subject: String), AutomationError>],
        content fetchedContent: SCShareableContent?,
        parents: [CGWindowID: CGWindowID],
        pid: pid_t,
        menus: Bool,
        connection: ServerConnection,
        closed: AutomationError,
    ) throws(AutomationError) -> [Self] {
        try targets.map { target throws(AutomationError) -> Self in
            try buildOne(
                from: target,
                content: fetchedContent,
                parents: parents,
                pid: pid,
                menus: menus,
                connection: connection,
                closed: closed,
            )
        }
    }

    private static func buildOne(
        from target: Result<(row: InstanceState.Window?, crop: CGRect?, subject: String), AutomationError>,
        content fetchedContent: SCShareableContent?,
        parents: [CGWindowID: CGWindowID],
        pid: pid_t,
        menus: Bool,
        connection: ServerConnection,
        closed: AutomationError,
    ) throws(AutomationError) -> Self {
        let (row, crop, subject) = try target.get()
        let bounds: CGRect = [row?.frame, crop].compactMap(\.self).reduce(CGRect.infinite) { area, bound in area.intersection(bound) }
        guard !bounds.isNull, !bounds.isEmpty else { throw closed }
        if row?.onScreen == false {
            guard let row else { throw closed }
            return Self(content: .backingStore(row: row, connection: connection), frame: bounds, subject: subject)
        }
        guard let shown = fetchedContent else { throw closed }
        let named: SCWindow? = row.flatMap { row in shown.windows.first { window in window.windowID == row.number } }
        let floor: Int = named?.windowLayer ?? .min
        let joined: [SCWindow] = shown.windows.filter { window in
            let descends: Bool = Swift.sequence(first: window.windowID) { number in parents[number] }.dropFirst().prefix(parents.count).contains { number in number == row?.number }
            return descends
                || (menus && window.owningApplication?.processID == pid && window.windowLayer >= floor && window.windowLayer >= Int(CGWindowLevelForKey(.popUpMenuWindow)))
        }
        let windows: [SCWindow] = row == nil ? joined : named.map { named in [named] + joined } ?? []
        let area: CGRect = crop == nil ? joined.map(\.frame).reduce(bounds) { area, next in area.union(next) } : bounds
        let displays: [SCDisplay] = shown.displays.filter { display in display.frame.intersects(area) }
        let built: Content? =
            switch (windows.first, windows.dropFirst().isEmpty, displays.isEmpty) {
                case (.some(let only), true, false) where !area.isEmpty:
                    Self.singleWindowContent(only, area: area, displays: displays)
                case (_, _, false):
                    Self.regionContent(shown: shown, area: area, displays: displays, pid: pid, windows: windows)
                case (_, _, true):
                    nil
            }
        guard let built else {
            guard let row else { throw closed }
            return Self(content: .backingStore(row: row, connection: connection), frame: bounds, subject: subject)
        }
        return Self(content: built, frame: area, subject: subject)
    }

    private static func singleWindowContent(_ only: SCWindow, area: CGRect, displays: [SCDisplay]) -> Content? {
        let visible: CGRect = displays.map { display in area.intersection(display.frame) }.filter { rect in !rect.isEmpty }.reduce(CGRect.null) { acc, next in
            acc.union(next)
        }
        guard !visible.isEmpty else { return nil }
        let density: Float = displays.map { display in SCContentFilter(display: display, excludingWindows: []).pointPixelScale }.max() ?? 1
        return .filter(SCContentFilter(desktopIndependentWindow: only), windows: [only.windowID], displays: displays, density: density)
    }

    private static func regionContent(shown: SCShareableContent, area: CGRect, displays: [SCDisplay], pid: pid_t, windows: [SCWindow]) -> Content? {
        let other = shown.windows.filter { window in window.owningApplication?.processID != pid }
        let parts =
            displays
            .map { display in
                let filter = SCContentFilter(display: display, excludingWindows: other)
                return (filter: filter, frame: area.intersection(filter.contentRect))
            }
            .filter { part in !part.frame.isEmpty }
        return parts.isEmpty ? nil : .regions(parts, windows: windows.map(\.windowID))
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension ApplicationSession {
    func capturePlan(
        _ source: Capture.Source,
        showing menus: Bool,
        reusing cachedContent: SCShareableContent? = nil,
    ) async throws(AutomationError) -> (plans: [CapturePlan], content: SCShareableContent?) {
        let catalog = WindowCatalog(connection: connection)
        let rows: [CGWindowID: InstanceState.Window] = try Dictionary(
            InstanceState.Window.all(.optionAll, of: instance.process.pid, catalog: catalog).map { row in (row.number, row) }
        ) { first, _ in first }
        let closed = AutomationError(subject: "window", reason: .absent)
        let targets: [Result<(row: InstanceState.Window?, crop: CGRect?, subject: String), AutomationError>] =
            switch source {
                case .windows(let numbers):
                    numbers.map { number in
                        rows[number].map { row in .success((row: row, crop: nil, subject: "window \(row)")) }
                            ?? .failure(AutomationError(subject: "window \(number)", reason: .absent))
                    }
                case .element(let ref):
                    [
                        await Result { () async throws(AutomationError) -> (row: InstanceState.Window?, crop: CGRect?, subject: String) in
                            let element = try await resolve(ref)
                            let row: InstanceState.Window? = element.drawingWindow(using: catalog.allWindows(options: [.spaces])).flatMap { number in rows[number] }
                            let crop: CGRect? = try await frame(of: ref).frame
                            guard row != nil || crop != nil else { throw closed }
                            return (row: row, crop: crop, subject: "\(element)")
                        }
                    ]
                case .region(let frame):
                    [.success((row: nil, crop: frame, subject: "\(AttributeValue.Scalar.rect(frame))"))]
            }
        let parents: [CGWindowID: CGWindowID] = rows.compactMapValues(\.parent)
        let needsShareable: Bool = targets.contains { target in
            if case .success(let resolved) = target { resolved.row?.onScreen != false } else { false }
        }
        let fetchedContent: SCShareableContent? =
            switch (needsShareable, cachedContent) {
                case (false, _): nil
                case (true, let cached?): cached
                case (true, nil): try await CapturePlan.shareable()
            }
        let pid = instance.process.pid
        let plans: [CapturePlan] = try CapturePlan.build(
            from: targets,
            content: fetchedContent,
            parents: parents,
            pid: pid,
            menus: menus,
            connection: connection,
            closed: closed,
        )
        return (plans, fetchedContent)
    }

    func still(_ ref: Int) async throws(AutomationError) -> CGImage {
        let plans = try await capturePlan(.element(ref: ref), showing: hasOpenMenus()).plans
        guard let plan = plans.first else {
            throw AutomationError(subject: "element ref \(ref)", reason: .absent)
        }
        return try await plan.capture(longestSide: nil)
    }

    package func capture(
        _ source: Capture.Source,
        longestSide: Capture.LongestSide? = nil,
        annotations: [Capture.Annotation] = [],
        recognizeText: Bool = false,
    ) async throws(AutomationError) -> (frames: [Result<Capture, AutomationError>], activation: ApplicationSession.ActivationState?, restored: AutomationError?) {
        if let missing = Permission.screenCapture.missing {
            throw AutomationError(subject: "capture of \(instance.displayName)", reason: .privacy(missing))
        }
        let menus: Bool = hasOpenMenus()
        let targetLanguage: Locale.Language? = recognizeText ? language : nil
        let captureSide: Capture.LongestSide? = recognizeText ? nil : longestSide
        let (rawCaptures, activation, restored) = try await presenting(source.ref) { () async throws(AutomationError) -> [Result<(image: CGImage, plan: CapturePlan), AutomationError>] in
            let plans = try await capturePlan(source, showing: menus).plans
            return await concurrentMap(plans) { plan in
                await Result { () async throws(AutomationError) -> (image: CGImage, plan: CapturePlan) in
                    (try await plan.capture(longestSide: captureSide), plan)
                }
            }
        }
        let shown: [CGWindowID: URL] = documents()
        let frames: [Result<Capture, AutomationError>] = await concurrentMap(rawCaptures) { entry in
            await Result { () async throws(AutomationError) -> Capture in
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
                let document: URL? = planned.windows.lazy.compactMap { number in shown[number] }.first
                return Capture(
                    image: marked,
                    frame: planned.frame,
                    windows: planned.windows,
                    backingStore: planned.backingStore,
                    document: document,
                    recognized: recognized,
                )
            }
        }
        return (frames, activation, restored)
    }

    func recognizeText(in windows: [CGWindowID], labels: [String]) async throws(AutomationError) -> [CGWindowID: [RecognizedText]] {
        guard !windows.isEmpty else { return [:] }
        if let missing = Permission.screenCapture.missing {
            throw AutomationError(subject: "recognize text in \(instance.displayName)", reason: .privacy(missing))
        }
        let plans = try await capturePlan(.windows(numbers: windows), showing: false).plans
        let targetLanguage = language
        let recognized: [(CGWindowID, [RecognizedText]?)] = try await concurrentMap(Array(zip(windows, plans))) { window, plan async throws(AutomationError) in
            do throws(AutomationError) {
                let image = try await plan.capture(longestSide: nil)
                let lines = try await Recognition.recognize(
                    in: image,
                    frame: plan.frame,
                    language: targetLanguage,
                    purpose: .labels(Set(labels)),
                ).text
                return (window, lines)
            } catch  where error.reason.is(\.absent) || error.reason.is(\.noBackingStore) {
                return (window, nil)
            }
        }
        return Dictionary(
            uniqueKeysWithValues: recognized.compactMap { window, lines in
                lines.map { text in (window, text) }
            }
        )
    }
}

private func concurrentMap<Input: Sendable, Output: Sendable, Failure: Error>(
    _ items: [Input],
    transform: @escaping @Sendable (Input) async throws(Failure) -> Output,
) async throws(Failure) -> [Output] {
    guard !items.isEmpty else { return [] }
    if items.count == 1, let only = items.first {
        return [try await transform(only)]
    }
    return try await withTaskGroup(of: (Int, Result<Output, Failure>).self) { group -> Result<[Output], Failure> in
        for (index, item) in items.enumerated() {
            group.addTask {
                (index, await Result { () async throws(Failure) in try await transform(item) })
            }
        }
        var ordered = [Output?](repeating: nil, count: items.count)
        for await (index, outcome) in group {
            switch outcome {
                case .success(let output):
                    ordered[index] = output
                case .failure(let error):
                    group.cancelAll()
                    return .failure(error)
            }
        }
        return .success(ordered.compactMap(\.self))
    }.get()
}
