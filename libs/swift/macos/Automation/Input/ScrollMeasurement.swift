private import AppKit
private import AsyncAlgorithms
private import Concurrency
public import CoreGraphics
private import Desktop
private import Encoding
private import Foundation
public import Pointer

// --- [TYPES] ---------------------------------------------------------------------------

public struct ScrollMeasurement: Codable, Sendable {
    public struct Travel: Codable, Sendable {
        public let mirrored: [WheelEvent.Axis]
        public let events: Int
        public let changes: Int
        public let negative: SIMD2<Double>
        public let positive: SIMD2<Double>
        public let net: SIMD2<Double>
        public let reachedEdge: Bool
        public let isClipped: Bool

        func observing(_ bounds: CGRect, from start: CGRect, in document: CGRect, constrained: Bool = false) -> Self {
            let offset = SIMD2<Double>(bounds.minX - start.minX, start.maxY - bounds.maxY)
            let delta = offset - net
            let horizontal = delta.x != 0 && (bounds.minX <= document.minX || bounds.maxX >= document.maxX)
            let vertical = delta.y != 0 && (bounds.minY <= document.minY || bounds.maxY >= document.maxY)
            return Self(
                mirrored: mirrored, events: events, changes: changes + (delta == .zero ? 0 : 1), negative: negative + pointwiseMax(-delta, .zero), positive: positive + pointwiseMax(delta, .zero),
                net: offset, reachedEdge: reachedEdge || horizontal || vertical || constrained, isClipped: isClipped || constrained)
        }
    }

    private final class ClipView: NSClipView {
        var isClipped = false

        override func constrainBoundsRect(_ proposedBounds: CGRect) -> CGRect {
            let constrained = super.constrainBoundsRect(proposedBounds)
            isClipped = isClipped || (constrained.origin != proposedBounds.origin && !documentRect.contains(proposedBounds))
            return constrained
        }
    }

    @MainActor private final class Receiver {
        let window: NSWindow
        private let view: NSScrollView
        private let clip: ClipView
        private let source: CGEventSource

        init(viewport: CGSize?, documentSize: CGSize?, extent: SIMD2<Double>, tag: Int64, pointsPerLine: Double) throws(any Error) {
            _ = NSApplication.shared
            let size = try InputCapture.Failure.require(viewport ?? NSScreen.main?.visibleFrame.size, or: .unavailable)
            let frame = CGRect(origin: .zero, size: size)
            let document = documentSize ?? frame.insetBy(dx: -max(CGFloat(extent.x), size.width), dy: -max(CGFloat(extent.y), size.height)).size
            try InputCapture.Failure.require(size.isPositiveFinite && document.isPositiveFinite, .invalidStream)
            source = try CGEventSource.synthetic(taggedWith: tag, pointsPerLine: pointsPerLine)
            window = NSWindow(contentRect: frame, styleMask: .borderless, backing: .buffered, defer: true)
            view = NSScrollView(frame: frame)
            clip = ClipView(frame: frame)
            window.isReleasedWhenClosed = false
            window.isExcludedFromWindowsMenu = true
            view.contentView = clip
            view.scrollerStyle = .overlay
            view.hasHorizontalScroller = true
            view.hasVerticalScroller = true
            view.usesPredominantAxisScrolling = false
            view.horizontalScrollElasticity = .none
            view.verticalScrollElasticity = .none
            view.lineScroll = pointsPerLine
            view.documentView = NSView(frame: CGRect(origin: .zero, size: document))
            window.contentView = view
            view.layoutSubtreeIfNeeded()
            clip.scroll(to: CGPoint(x: clip.documentRect.midX - clip.bounds.width / 2, y: clip.documentRect.midY - clip.bounds.height / 2))
            view.reflectScrolledClipView(clip)
            clip.postsBoundsChangedNotifications = true
        }

        func play(_ recording: InputRecording<WheelEvent.Quartz>, mirroring axes: WheelEvent.Axes, settling: Duration, clock: some Clock<Duration>) async throws(any Error) -> Travel {
            clip.isClipped = false
            let start = clip.bounds
            var travel = Travel(mirroring: axes, events: recording.samples.count)
            let (changes, signal) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
            let token = NotificationCenter.default.addObserver(of: clip, for: NSView.BoundsDidChangeMessage.self) { [clip] message in
                travel = travel.observing(message.view.bounds, from: start, in: clip.documentRect)
                signal.yield()
            }
            defer {
                NotificationCenter.default.removeObserver(token)
                signal.finish()
            }
            _ = try await recording.play(clock: clock) { sample, _ in
                let event = try sample.makeEvent(source: source, at: sample.location, mirroring: axes)
                view.scrollWheel(with: try PointerError.require(NSEvent(cgEvent: event), or: .eventCreation))
            }
            signal.yield()
            _ = await changes.debounce(for: settling, clock: clock).first { @Sendable _ in true }
            try Task.checkCancellation()
            return travel.observing(clip.bounds, from: start, in: clip.documentRect, constrained: clip.isClipped)
        }
    }

    public let sent: Int
    public let travel: [Travel]
    public let returnError: SIMD2<Double>
    public var isComplete: Bool { !travel.isEmpty && travel.allSatisfy { $0.changes > 0 && !$0.isClipped } }

    init(travel: [Travel]) {
        self.travel = travel
        sent = travel.reduce(0) { $0 + $1.events }
        returnError = travel.reduce(.zero) { $0 + $1.net }
    }

    public static func measure(
        _ recording: InputRecording<WheelEvent.Quartz>, mirroring passes: [WheelEvent.Axes], tag: Int64, pointsPerLine: Double, viewport: CGSize? = nil, documentSize: CGSize? = nil,
        settling: Duration = ActionPolicy.InputTiming.standard.settle, within budget: Duration, clock: some Clock<Duration>
    ) async throws(MeasurementError) -> Self {
        try await Task.withDeadline(in: budget, clock: clock, or: MeasurementError.input(.timeLimit)) { () async throws(MeasurementError) in
            try await MeasurementError.catching {
                try InputCapture.Failure.require(!passes.isEmpty && pointsPerLine.isFinite && pointsPerLine > 0 && settling >= .zero, .invalidStream)
                try InputCapture.Failure.require(recording.duration < budget / passes.count - settling, .timeLimit)
                let extent = recording.samples.reduce(SIMD2<Double>.zero) { distance, sample in
                    let delta = sample.event.displacement(pointsPerLine: pointsPerLine)
                    return distance + SIMD2(abs(delta.x), abs(delta.y))
                }
                try InputCapture.Failure.require(extent.x.isFinite && extent.y.isFinite && extent != .zero, .invalidStream)
                let receiver = try await Receiver(viewport: viewport, documentSize: documentSize, extent: extent * Double(passes.count), tag: tag, pointsPerLine: pointsPerLine)
                defer { await receiver.window.close() }
                let travel = try await Array(passes.async.map { axes in try await receiver.play(recording, mirroring: axes, settling: settling, clock: clock) })
                try Task.checkCancellation()
                return Self(travel: travel)
            }
        }
    }
}

extension ScrollMeasurement.Travel {
    init(mirroring axes: WheelEvent.Axes, events: Int) {
        self.init(mirrored: WheelEvent.Axis.allCases.filter { axes.contains($0) }, events: events, changes: 0, negative: .zero, positive: .zero, net: .zero, reachedEdge: false, isClipped: false)
    }
}
