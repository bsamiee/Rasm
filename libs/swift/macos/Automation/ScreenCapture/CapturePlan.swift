internal import Algorithms
internal import Applications
internal import CasePaths
internal import CoreGraphics
internal import Errors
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

    @CasePathable enum Content: Sendable {
        case backingStore(CGWindowID)
        case filter(SCContentFilter, displays: [SCDisplay], density: Float)
        case regions([(filter: SCContentFilter, frame: CGRect)])
    }

    // --- [PROPERTIES]

    static let imagingQueue: ImagingQueue? = MTLCreateSystemDefaultDevice().flatMap { device in try? ImagingQueue(device: device, pressurePolicy: .automatic) }

    let content: Content
    let frame: CGRect
    let windows: [CGWindowID]
    let subject: String
    let connection: ServerConnection

    // --- [OPERATIONS]

    static func shareable() async throws(DomainError<AutomationReason>) -> SCShareableContent {
        try await DomainError<AutomationReason>.catching(
            subject: "ScreenCaptureKit",
            as: { (error: any Error) in (error is CancellationError ? nil : Permission.screenCapture.missing.map(AutomationReason.privacy)) ?? AutomationReason(classifying: error) }
        ) { try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true) }
    }

    func capture(longestSide: Capture.LongestSide?) async throws(DomainError<AutomationReason>) -> CGImage {
        let service = CaptureService(connection: connection, imagingQueue: Self.imagingQueue, method: .backingStore, includeChildSheets: false)
        let side = longestSide?.rawValue
        return try await DomainError<AutomationReason>.catching {
            switch content {
            case .backingStore(let number): try await service.captureWindow(number, region: frame, longestSide: side).image
            case .filter(let filter, let displays, let density):
                try await service.capture([(filter, frame)], in: frame, scale: CGFloat(density), longestSide: side, fallbackDisplays: displays, subject: "capture \(subject)")
            case .regions(let parts): try await service.capture(parts, in: frame, longestSide: side, subject: "capture \(subject)")
            }
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension ApplicationSession {
    func capturePlan(_ source: Capture.Source, showing menus: Bool, content cached: SCShareableContent? = nil) async -> [Result<CapturePlan, DomainError<AutomationReason>>] {
        let pid = instance.process.pid
        let rows = InstanceState.Window.listed(in: connection, of: pid).keyed(by: \.number)
        let parents = rows.compactMapValues(\.parent)
        let menuLevel = Int(CGWindowLevelForKey(.popUpMenuWindow))
        let targets: [Result<(row: InstanceState.Window?, crop: CGRect?, subject: String), DomainError<AutomationReason>>] =
            switch source {
            case .windows(let numbers):
                numbers.map { number in
                    rows[number].map { row in .success((row: row, crop: nil, subject: "\(row)")) } ?? .failure(DomainError<AutomationReason>(subject: "window \(number)", reason: .absent))
                }
            case .element(let ref):
                [
                    await Result { () async throws(DomainError<AutomationReason>) in try await frame(of: ref) }.map { placed in
                        (row: placed.window.flatMap { number in rows[number] }, crop: placed.frame, subject: "element ref \(ref)")
                    }
                ]
            case .region(let frame): [.success((row: nil, crop: frame, subject: "\(AttributeValue.Scalar.rect(frame))"))]
            }
        let content: Result<SCShareableContent?, DomainError<AutomationReason>> =
            switch (targets.first(where: { target in target.map { resolved in resolved.row?.onScreen != false } == .success(true) }), cached) {
            case (nil, _): .success(nil)
            case (.some, let cached?): .success(cached)
            case (.some, nil): await Result { () async throws(DomainError<AutomationReason>) in try await CapturePlan.shareable() }
            }
        return targets.map { entry in
            entry.flatMap { target in
                Result { () throws(DomainError<AutomationReason>) -> CapturePlan in
                    let bounds = (target.row?.frame ?? .infinite).intersection(target.crop ?? .infinite)
                    let shareable: SCShareableContent? = try (target.row?.onScreen == false ? .success(nil) : content).get()
                    let listed: [SCWindow] = shareable?.windows ?? []
                    let named: SCWindow? = target.row.flatMap { row in listed.first { window in window.windowID == row.number } }
                    let joined: [SCWindow] =
                        named.map { window in
                            listed.filter { other in
                                other.windowID != window.windowID
                                    && (Swift.sequence(first: other.windowID) { number in parents[number] }.dropFirst().prefix(parents.count).contains(window.windowID)
                                        || menus && other.owningApplication?.processID == pid && other.windowLayer >= max(window.windowLayer, menuLevel))
                            }
                        } ?? []
                    let area = target.crop == nil ? joined.map(\.frame).reduce(bounds) { joint, next in joint.union(next) } : bounds
                    let windows: [SCWindow] = named.map { window in [window] + joined } ?? listed.filter { window in window.owningApplication?.processID == pid && window.frame.intersects(area) }
                    let displays: [SCDisplay] = (shareable?.displays ?? []).filter { display in display.frame.intersects(area) }
                    let (chosen, frame, shown): (CapturePlan.Content, CGRect, [CGWindowID]) =
                        switch (bounds.isFiniteNonEmpty ? bounds : nil, target.row, named, joined.first, displays.first) {
                        case (nil, _, _, _, _), (.some, nil, _, _, nil): throw .init(subject: target.subject, reason: .absent)
                        case (.some, .some, let window?, nil, .some):
                            (
                                .filter(
                                    SCContentFilter(desktopIndependentWindow: window), displays: displays,
                                    density: displays.map { display in SCContentFilter(display: display, excludingWindows: []).pointPixelScale }.max() ?? 1), area, [window.windowID]
                            )
                        case (.some, nil, _, _, .some), (.some, .some, .some, .some, .some):
                            (
                                .regions(displays.map { display in (filter: SCContentFilter(display: display, including: windows), frame: area.intersection(display.frame)) }), area,
                                windows.map(\.windowID)
                            )
                        case (let bounds?, let row?, nil, _, _), (let bounds?, let row?, .some, _, nil): (.backingStore(row.number), bounds, [row.number])
                        }
                    return CapturePlan(content: chosen, frame: frame, windows: shown, subject: target.subject, connection: connection)
                }
            }
        }
    }
}
