internal import Errors
internal import Applications
internal import CasePathsCore
internal import CoreGraphics
internal import Foundation
internal import Imaging
@unsafe @preconcurrency internal import Metal
internal import Privacy
internal import Processes
@unsafe @preconcurrency internal import ScreenCaptureKit
internal import WindowServer

// --- [MODELS] --------------------------------------------------------------------------

struct CapturePlan: Sendable {
    // --- [TYPES]

    enum Content: Sendable {
        case backingStore(row: InstanceState.Window)
        case filter(SCContentFilter, windows: [CGWindowID], displays: [SCDisplay], density: Float)
        case regions([(filter: SCContentFilter, frame: CGRect)], windows: [CGWindowID])
    }

    // --- [PROPERTIES]

    static let imagingQueue: ImagingQueue? = MTLCreateSystemDefaultDevice().flatMap { device in
        Result { () throws(DomainError<ImagingReason>) in try ImagingQueue(device: device, pressurePolicy: .automatic) }[case: \.success]
    }

    let content: Content
    let frame: CGRect
    let subject: String
    let connection: ServerConnection

    var windows: [CGWindowID] {
        switch content {
            case .backingStore(let row): [row.number]
            case .filter(_, let windows, _, _), .regions(_, let windows): windows
        }
    }

    var backingStore: Bool {
        if case .backingStore = content { true } else { false }
    }

    // --- [OPERATIONS]

    static func fit(frame: CGRect, at scale: CGFloat, longestSide: Capture.LongestSide?) -> (width: Int, height: Int) {
        let longest: CGFloat = max(frame.width, frame.height) * scale
        let factor: CGFloat = scale * min(1, longestSide.flatMap { limit in longest > 0 ? CGFloat(limit.rawValue) / longest : nil } ?? 1)
        return (width: max(1, Int((frame.width * factor).rounded())), height: max(1, Int((frame.height * factor).rounded())))
    }

    static func shareable() async throws(DomainError<AutomationReason>) -> SCShareableContent {
        let subject = "ScreenCaptureKit"
        do {
            return try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true)
        } catch is CancellationError {
            throw DomainError<AutomationReason>(subject: subject, reason: .cancelled)
        } catch {
            if let missing = Permission.screenCapture.missing {
                throw DomainError<AutomationReason>(subject: subject, reason: .privacy(missing))
            }
            throw DomainError<AutomationReason>(subject: subject, reason: .foundation(error as NSError))
        }
    }

    static func displays(connection: ServerConnection) async throws(DomainError<AutomationReason>) -> [Self] {
        let content: SCShareableContent = try await shareable()
        return content.displays.map { display in
            let shown: [SCWindow] = content.windows.filter { window in window.frame.intersects(display.frame) }
            let filter = SCContentFilter(display: display, excludingWindows: [])
            return Self(
                content: .filter(filter, windows: shown.map(\.windowID), displays: [display], density: filter.pointPixelScale),
                frame: display.frame,
                subject: "display \(display.displayID)",
                connection: connection,
            )
        }
    }

    func capture(longestSide: Capture.LongestSide?) async throws(DomainError<AutomationReason>) -> CGImage {
        let subject = "capture \(self.subject)"
        let catalog = WindowCatalog(connection: connection)
        let policy =
            backingStore
            ? CapturePolicy(source: .backingStore, includeChildSheets: false)
            : .default
        let service = CaptureService(connection: connection, catalog: catalog, imagingQueue: Self.imagingQueue, policy: policy)
        do throws(DomainError<WindowServerReason>) {
            switch content {
                case .backingStore(let row):
                    let options = CaptureRequestOptions(sourceRect: frame, longestSide: longestSide?.rawValue)
                    return try await service.captureWindow(row.number, options: options).image
                case .filter(let filter, _, let displays, let density):
                    let options = CaptureRequestOptions(
                        sourceRect: frame,
                        longestSide: longestSide?.rawValue,
                        fallbackDisplays: displays,
                    )
                    return try await service.captureFilter(filter, frame: frame, scale: Double(density), options: options, subject: subject)
                case .regions(let parts, _):
                    let options = CaptureRequestOptions(longestSide: longestSide?.rawValue)
                    return try await service.captureRegions(parts, in: frame, options: options, subject: subject)
            }
        } catch {
            throw DomainError<AutomationReason>(error)
        }
    }

    static func build(
        from target: (row: InstanceState.Window?, crop: CGRect?, subject: String),
        content fetchedContent: SCShareableContent?,
        parents: [CGWindowID: CGWindowID],
        pid: pid_t,
        menus: Bool,
        connection: ServerConnection,
    ) throws(DomainError<AutomationReason>) -> Self {
        let (row, crop, subject) = target
        let closed = DomainError<AutomationReason>(subject: subject, reason: .absent)
        let bounds: CGRect = [row?.frame, crop].compactMap(\.self).reduce(CGRect.infinite) { area, bound in area.intersection(bound) }
        guard !bounds.isNull, !bounds.isEmpty, !bounds.isInfinite else { throw closed }
        if let row, !row.onScreen {
            return Self(content: .backingStore(row: row), frame: bounds, subject: subject, connection: connection)
        }
        guard let shown = fetchedContent else { throw closed }
        let named: SCWindow? = row.flatMap { row in shown.windows.first { window in window.windowID == row.number } }
        if let row, named == nil {
            return Self(content: .backingStore(row: row), frame: bounds, subject: subject, connection: connection)
        }
        let floor: Int = named?.windowLayer ?? .min
        let joined: [SCWindow] = shown.windows.filter { window in
            guard window.windowID != row?.number else { return false }
            let descends: Bool = Swift.sequence(first: window.windowID) { number in parents[number] }.dropFirst().prefix(parents.count).contains { number in number == row?.number }
            return descends
                || (menus && window.owningApplication?.processID == pid && window.windowLayer >= floor && window.windowLayer >= Int(CGWindowLevelForKey(.popUpMenuWindow)))
        }
        let area: CGRect = crop == nil ? joined.map(\.frame).reduce(bounds) { area, next in area.union(next) } : bounds
        let windows: [SCWindow] =
            named.map { [$0] + joined }
            ?? shown.windows.filter { window in window.owningApplication?.processID == pid && window.frame.intersects(area) }
        let displays: [SCDisplay] = shown.displays.filter { display in display.frame.intersects(area) }
        let built: Content? =
            switch (windows.first, windows.dropFirst().isEmpty, displays.isEmpty) {
                case (.some(let only), true, false) where row != nil:
                    Self.singleWindowContent(only, area: area, displays: displays)
                case (_, _, false):
                    Self.regionContent(area: area, displays: displays, windows: windows)
                case (_, _, true):
                    nil
            }
        guard let built else {
            guard let row else { throw closed }
            return Self(content: .backingStore(row: row), frame: bounds, subject: subject, connection: connection)
        }
        return Self(content: built, frame: area, subject: subject, connection: connection)
    }

    private static func singleWindowContent(_ only: SCWindow, area: CGRect, displays: [SCDisplay]) -> Content? {
        let overlaps = displays.lazy.map { display in area.intersection(display.frame) }
        guard overlaps.contains(where: { overlap in !overlap.isEmpty }) else { return nil }
        let density: Float = displays.map { display in SCContentFilter(display: display, excludingWindows: []).pointPixelScale }.max() ?? 1
        return .filter(SCContentFilter(desktopIndependentWindow: only), windows: [only.windowID], displays: displays, density: density)
    }

    private static func regionContent(area: CGRect, displays: [SCDisplay], windows: [SCWindow]) -> Content? {
        let parts =
            displays
            .map { display in
                let filter = SCContentFilter(display: display, including: windows)
                return (filter: filter, frame: area.intersection(filter.contentRect))
            }
            .filter { part in !part.frame.isEmpty }
        return parts.isEmpty ? nil : .regions(parts, windows: windows.map(\.windowID))
    }
    fileprivate static func buildPlans(
        targets: [Result<(row: InstanceState.Window?, crop: CGRect?, subject: String), DomainError<AutomationReason>>],
        fetchedContent: Result<SCShareableContent?, DomainError<AutomationReason>>,
        parents: [CGWindowID: CGWindowID],
        pid: pid_t,
        menus: Bool,
        connection: ServerConnection,
    ) -> [Result<Self, DomainError<AutomationReason>>] {
        targets.map { target in
            target.flatMap { value in
                let resolvedContent: Result<SCShareableContent?, DomainError<AutomationReason>> =
                    value.row?.onScreen == false ? .success(nil) : fetchedContent
                return resolvedContent.flatMap { content in
                    do throws(DomainError<AutomationReason>) {
                        return .success(
                            try build(
                                from: value,
                                content: content,
                                parents: parents,
                                pid: pid,
                                menus: menus,
                                connection: connection,
                            )
                        )
                    } catch {
                        return .failure(error)
                    }
                }
            }
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension ApplicationSession {
    func capturePlan(
        _ source: Capture.Source,
        showing menus: Bool,
        reusing cachedContent: SCShareableContent? = nil,
    ) async throws(DomainError<AutomationReason>) -> (plans: [Result<CapturePlan, DomainError<AutomationReason>>], content: SCShareableContent?) {
        let catalog = WindowCatalog(connection: connection)
        let rows: [CGWindowID: InstanceState.Window] = try Dictionary(
            InstanceState.Window.all(.optionAll, catalog: catalog, of: instance.process.pid).map { row in (row.number, row) }
        ) { first, _ in first }
        let closed = DomainError<AutomationReason>(subject: "window", reason: .absent)
        let targets: [Result<(row: InstanceState.Window?, crop: CGRect?, subject: String), DomainError<AutomationReason>>] =
            switch source {
                case .windows(let numbers):
                    numbers.map { number in
                        rows[number].map { row in .success((row: row, crop: nil, subject: "window \(row)")) }
                            ?? .failure(DomainError<AutomationReason>(subject: "window \(number)", reason: .absent))
                    }
                case .element(let ref):
                    [
                        await Result { () async throws(DomainError<AutomationReason>) -> (row: InstanceState.Window?, crop: CGRect?, subject: String) in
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
        let fetchedContent: Result<SCShareableContent?, DomainError<AutomationReason>> =
            switch (needsShareable, cachedContent) {
                case (false, _): .success(nil)
                case (true, let cached?): .success(cached)
                case (true, nil): await Result { () async throws(DomainError<AutomationReason>) in try await CapturePlan.shareable() }
            }
        let plans = CapturePlan.buildPlans(
            targets: targets,
            fetchedContent: fetchedContent,
            parents: parents,
            pid: instance.process.pid,
            menus: menus,
            connection: connection,
        )
        return switch fetchedContent {
            case .success(let content): (plans, content)
            case .failure: (plans, nil)
        }
    }
}
