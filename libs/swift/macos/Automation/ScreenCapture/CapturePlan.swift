internal import Algorithms
internal import Applications
internal import CoreGraphics
@unsafe @preconcurrency internal import CoreImage
internal import Encoding
internal import Foundation
internal import Rendering
@unsafe @preconcurrency internal import Metal
internal import WindowServer
internal import Processes
@unsafe @preconcurrency internal import ScreenCaptureKit
internal import Desktop

// --- [MODELS] --------------------------------------------------------------------------

struct CapturePlan: Sendable {
    // --- [TYPES]

    enum Content: Sendable {
        case backingStore(CGWindowID)
        case regions([(filter: SCContentFilter, frame: CGRect)], fallbackDisplays: [SCDisplay] = [])
    }

    // --- [PROPERTIES]

    static let imagingQueue: ImagingQueue? = MTLCreateSystemDefaultDevice().flatMap { device in try? ImagingQueue(device: device, pressurePolicy: .automatic) }
    static let imageContext = imagingQueue?.ciContext ?? CIContext(options: [.cacheIntermediates: false])

    let content: Content
    let frame: CGRect
    let windows: [CGWindowID]
    let subject: String
    let connection: ServerConnection
    let ownerPID: pid_t
    let backingStoreWindow: CGWindowID?

    // --- [OPERATIONS]

    static func shareable(onScreenWindowsOnly: Bool = true) async throws(AutomationError) -> SCShareableContent {
        let subject = String(describing: SCShareableContent.self)
        return try await AutomationError.catching(
            subject: subject,
            as: { (error: any Error) in
                switch error {
                case is CancellationError: .cancelled
                default: Permission.screenCapture.missing.map(AutomationError.Reason.privacy) ?? AutomationError(subject: subject, error).reason
                }
            }
        ) {
            try Task.checkCancellation()
            let content = await Result { try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: onScreenWindowsOnly) }
            try Task.checkCancellation()
            return try content.get()
        }
    }

    func capture(longestSide: Capture.LongestSide?) async throws(AutomationError) -> (image: CGImage, frame: CGRect, backingStore: Bool) {
        let side = longestSide?.rawValue
        let backingStore = CaptureService(connection: connection, imagingQueue: Self.imagingQueue, method: .backingStore, includeChildSheets: false)
        let native = CaptureService(connection: connection, imagingQueue: Self.imagingQueue, method: .screenCaptureKit, includeChildSheets: false)
        let subject = "capture \(subject)"
        return try await AutomationError.catching {
            switch content {
            case .backingStore(let number):
                do throws(WindowServerError) {
                    let captured = try await backingStore.captureWindow(number, region: frame, longestSide: side, ownerPID: ownerPID)
                    return (captured.image, captured.bounds, true)
                } catch  where error.reason == .noBackingStore && !Task.isCancelled {
                    let captured = try await WindowServerError.catching(subject: subject, as: { fallback in .attempts([error, fallback]) }) { () async throws(WindowServerError) in
                        try await native.captureWindow(number, region: frame, longestSide: side, ownerPID: ownerPID)
                    }
                    return (captured.image, captured.bounds, false)
                }
            case .regions(let parts, let displays):
                do throws(WindowServerError) { return (try await native.capture(parts, in: frame, longestSide: side, fallbackDisplays: displays, subject: subject), frame, false) } catch
                    where error.reason.canRetryBackingStore && backingStoreWindow != nil && !Task.isCancelled
                {
                    let captured = try await WindowServerError.catching(subject: subject, as: { fallback in .attempts([error, fallback]) }) { () async throws(WindowServerError) in
                        switch backingStoreWindow {
                        case let number?: try await backingStore.captureWindow(number, region: frame, longestSide: side, ownerPID: ownerPID)
                        case nil: throw error
                        }
                    }
                    return (captured.image, captured.bounds, true)
                }
            }
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension ApplicationSession {
    func capturePlan(_ source: Capture.Source, showing menus: Bool, content cached: SCShareableContent? = nil) async -> [Result<CapturePlan, AutomationError>] {
        let pid = instance.process.pid
        let rows = InstanceState.Window.listed(in: connection, of: pid).keyed(by: \.number)
        let parents = rows.compactMapValues(\.parent)
        let menuLevel = Int(CGWindowLevelForKey(.popUpMenuWindow))
        let targets: [Result<(row: InstanceState.Window?, crop: CGRect?, subject: String), AutomationError>] =
            switch source {
            case .windows(let numbers):
                numbers.map { number in rows[number].map { row in .success((row: row, crop: nil, subject: "\(row)")) } ?? .failure(AutomationError(subject: "window \(number)", reason: .absent)) }
            case .element(let ref) where ref < 0: [.failure(stale(ref))]
            case .element(let ref):
                [
                    await Result { () async throws(AutomationError) in
                        let placed = try await frame(of: ref)
                        let subject = "element ref \(ref)"
                        let row = placed.window.flatMap { number in rows[number] }
                        return switch (placed.window, row) {
                        case (.some, nil): throw .init(subject: subject, reason: .absent)
                        default: (row: row, crop: placed.frame, subject: subject)
                        }
                    }
                ]
            case .region(let frame): [.success((row: nil, crop: frame, subject: "\(AttributeValue.Scalar.rect(frame))"))]
            }
        let content: Result<SCShareableContent?, AutomationError> =
            switch (targets.first(where: { target in target.map { resolved in resolved.row?.onScreen != false } == .success(true) }), cached) {
            case (nil, _): .success(nil)
            case (.some, let cached?): .success(cached)
            case (.some, nil): await Result { () async throws(AutomationError) in try await CapturePlan.shareable() }
            }
        return targets.map { entry in
            entry.flatMap { target in
                Result { () throws(AutomationError) -> CapturePlan in
                    let shareable: SCShareableContent? = try (target.row?.onScreen == false ? .success(nil) : content).get()
                    let listed: [SCWindow] = shareable?.windows ?? []
                    let named: SCWindow? = target.row.flatMap { row in listed.first { window in window.windowID == row.number && window.owningApplication?.processID == pid } }
                    let bounds = (named?.frame ?? target.row?.frame ?? .infinite).intersection(target.crop ?? .infinite)
                    let joined: [SCWindow] =
                        named.map { window in
                            listed.filter { other in
                                other.windowID != window.windowID && other.owningApplication?.processID == pid
                                    && (Swift.sequence(first: other.windowID) { number in parents[number] }.dropFirst().prefix(parents.count).contains(window.windowID)
                                        || menus && other.windowLayer >= max(window.windowLayer, menuLevel))
                            }
                        } ?? []
                    let area = target.crop == nil ? joined.map(\.frame).reduce(bounds) { joint, next in joint.union(next) } : bounds
                    let windows: [SCWindow] =
                        named.map { window in [window] + joined } ?? (target.row == nil ? listed.filter { window in window.owningApplication?.processID == pid && window.frame.intersects(area) } : [])
                    let displays: [SCDisplay] = (shareable?.displays ?? []).filter { display in display.frame.intersects(area) }
                    let (chosen, frame, shown, retry): (CapturePlan.Content, CGRect, [CGWindowID], CGWindowID?) =
                        switch (bounds.isFiniteNonEmpty ? bounds : nil, target.row, named, joined.first, displays.first) {
                        case (nil, _, _, _, _), (.some, nil, _, _, nil): throw .init(subject: target.subject, reason: .absent)
                        case (.some, .some, let window?, nil, .some):
                            (.regions([(SCContentFilter(desktopIndependentWindow: window), area)], fallbackDisplays: displays), area, [window.windowID], window.windowID)
                        case (.some, nil, _, _, .some) where windows.isEmpty: throw .init(subject: target.subject, reason: .absent)
                        case (.some, nil, _, _, .some), (.some, .some, .some, .some, .some):
                            (
                                .regions(displays.map { display in (filter: SCContentFilter(display: display, including: windows), frame: area.intersection(display.frame)) }), area,
                                windows.map(\.windowID), nil
                            )
                        case (let bounds?, let row?, nil, _, _), (let bounds?, let row?, .some, _, nil): (.backingStore(row.number), bounds, [row.number], row.number)
                        }
                    return CapturePlan(content: chosen, frame: frame, windows: shown, subject: target.subject, connection: connection, ownerPID: pid, backingStoreWindow: retry)
                }
            }
        }
    }
}
