private import Algorithms
internal import AppKit
internal import Applications
internal import AsyncAlgorithms
internal import Concurrency
internal import CoreGraphics
internal import Encoding
internal import Foundation
internal import HamvarMeasurements
internal import IdentifiedCollections
internal import Pointer
internal import Processes
internal import WindowServer

// --- [TYPES] ---------------------------------------------------------------------------

struct Replay {
    let events: [(time: Duration, scroll: WheelEvent.Quartz)]
    let target: String
    let id: UUID

    private enum ReplayError: LocalizedError {
        case noBrowser(String)
        case lostWindow(String)
        case noInput(String)
        case boundary(String)
        case invalidStream

        var errorDescription: String? {
            switch self {
            case .noBrowser(let name): "Open a browser registered for web links and specify its name or bundle identifier. No running browser matched \(name)."
            case .lostWindow(let name): "The measurement page must remain visible in one \(name) window."
            case .noInput(let name): "\(name) did not deliver a vertical scroll to the measurement page."
            case .boundary(let name): "The replay reached the edge of the \(name) page. Use a shorter stream."
            case .invalidStream: "Replay needs chronological wheel events with vertical travel."
            }
        }
    }

    func measure(stream: String) async throws(any Error) -> Experiment.Report {
        let first = try ReplayError.require(events.first?.time, or: .invalidStream)
        let last = try ReplayError.require(events.last?.time, or: .invalidStream)
        let extent = events.reduce(0.0) { distance, event in distance + abs(event.scroll.displacement(pointsPerLine: Motion.pointsPerLine).y) }
        try ReplayError.require(extent.isFinite && extent > 0 && events.lazy.map(\.time).adjacentPairs().allSatisfy(<=), .invalidStream)
        try Archive.MeasurementError.require(last - first < Experiment.budget / 2, .limit)
        let browsers = try await RunningApplication.all { $0.bundleIdentifier == target || $0.localizedName?.localizedCaseInsensitiveCompare(target) == .orderedSame }
        let browser = try ReplayError.require(browsers.first, or: .noBrowser(target))
        try Archive.MeasurementError.require(browsers.count == 1, .unmatched(target))
        let installation = try browser.installation
        let connection = try ServerConnection()
        defer { await connection.finish() }
        let page = ScrollPage(id: id, extent: extent)
        return try await page.serve { url in
            let source = try Archive.MeasurementError.require(CGEventSource(stateID: .privateState), or: .unavailable)
            source.userData = Motion.tag
            source.pixelsPerLine = Motion.pointsPerLine
            try await ReplayError.require(installation.canAccept(url), .noBrowser(target))
            let receiver = try await installation.open(documents: [url], within: Experiment.budget) { $0.activates = false }
            try Archive.MeasurementError.require(browser == receiver, .unmatched(target))
            let baseline = try await page.measure(.center)
            let windows = try connection.windows(.onscreen, reading: [.title, .metadata]).filter { $0.ownerPID == receiver.process.pid && $0.title?.contains(id.uuidString) == true }
            let window = try ReplayError.require(windows.count == 1 ? windows.first : nil, or: .lostWindow(target))
            func currentWindow() throws(any Error) -> WindowRecord {
                try ReplayError.require(page.active && receiver.isAlive, .lostWindow(target))
                let current = try connection.windows(.ids([window.id]), reading: [.title, .metadata]).first { candidate in
                    candidate.ownerPID == window.ownerPID && candidate.ownerConnection == window.ownerConnection && candidate.metadata?.isOnscreen == true
                        && candidate.title?.contains(id.uuidString) == true
                }
                return try ReplayError.require(current, or: .lostWindow(target))
            }
            func travel(from baseline: ScrollPage.Reading, mirrored: Bool) async throws(any Error) -> String {
                let start = SuspendingClock.now
                try await events.async.forEach { event async throws(any Error) in
                    try await Task.sleep(until: start.advanced(by: event.time - first), tolerance: .zero, clock: .suspending)
                    let current = try currentWindow()
                    let location = CGPoint(x: current.bounds.midX, y: current.bounds.midY)
                    let scroll = try event.scroll.makeEvent(source: source, at: location, mirroringVertical: mirrored)
                    try Task.checkCancellation()
                    try connection.post(scroll, to: current)
                }
                let reading = try await page.measure(.read)
                _ = try currentWindow()
                try ReplayError.require(!reading.clipped, .boundary(target))
                let distance = reading.position - baseline.position
                try ReplayError.require(reading.events > baseline.events && reading.frames > baseline.frames && reading.up + reading.down > 0, .noInput(target))
                return
                    "mirrored: \(mirrored)\tevents: \(reading.events - baseline.events)\tframes: \(reading.frames - baseline.frames)\tup: \(reading.up)\tdown: \(reading.down)\tnet: \(distance)\tunit: CSS px"
            }
            let original = try await travel(from: baseline, mirrored: false)
            let mirror = try await travel(from: page.measure(.center), mirrored: true)
            return ["browser: \(installation.identifier)\tpid: \(window.ownerPID)\twindow: \(window.id)", "stream: \(stream)\tsent per direction: \(events.count)", original, mirror]
        }
    }
}
