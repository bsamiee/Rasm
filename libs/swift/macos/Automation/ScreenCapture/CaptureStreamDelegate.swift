internal import Errors
internal import CoreGraphics
internal import CoreMedia
internal import CoreVideo
internal import Foundation
@unsafe @preconcurrency internal import ScreenCaptureKit
internal import Synchronization
@unsafe @preconcurrency internal import VideoToolbox

// --- [SERVICES] ------------------------------------------------------------------------

final class CaptureStreamDelegate: NSObject, SCStreamDelegate, SCStreamOutput, SCRecordingOutputDelegate, Sendable {
    // --- [TYPES]

    struct Frame: Sendable {
        let status: SCFrameStatus
        let at: Date
        let dirty: [CGRect]
        let image: CGImage?
    }

    // --- [STATE]

    let first = AsyncStream<Frame>.makeStream(bufferingPolicy: .bufferingOldest(1))
    let recordingDone = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingOldest(1))
    let subject: String
    private let area: CGRect
    private let delivered = AsyncStream<Frame>.makeStream()
    private let failures = Mutex<[DomainError<AutomationReason>]>([])
    private let recording = Mutex(false)

    var recordingStarted: Bool { recording.withLock { $0 } }
    var hasFailures: Bool { failures.withLock { held in !held.isEmpty } }

    // --- [INITIALIZATION]

    init(showing area: CGRect, subject: String) {
        self.area = area
        self.subject = subject
    }

    // --- [STREAMS]

    func frames() -> AsyncStream<Frame> {
        delivered.stream
    }

    func finish() {
        delivered.continuation.finish()
    }

    func close() -> [DomainError<AutomationReason>] {
        first.continuation.finish()
        recordingDone.continuation.finish()
        delivered.continuation.finish()
        return failures.withLock { $0 }
    }

    // --- [DELEGATE]

    private static func rect(_ value: Any?) -> CGRect? {
        switch value {
            case let rect as CGRect: rect
            case let wrapped as NSValue: wrapped.rectValue
            case let fields as [String: Any]: CGRect(dictionaryRepresentation: fields as CFDictionary)
            default: nil
        }
    }

    func stream(_: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of _: SCStreamOutputType) {
        let info: [SCStreamFrameInfo: Any]? = (CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]])?.first
        let status: SCFrameStatus = (info?[.status] as? Int).flatMap(SCFrameStatus.init(rawValue:)) ?? .complete
        let content = Self.rect(info?[.contentRect])
        let scale: CGFloat? = info?[.scaleFactor] as? CGFloat
        let shrink: CGFloat? = info?[.contentScale] as? CGFloat
        let placing: CGAffineTransform? =
            switch (content, scale, shrink) {
                case (.some(let content), .some(let scale), .some(let shrink)) where scale > 0 && shrink > 0:
                    CGAffineTransform(translationX: area.minX, y: area.minY)
                        .scaledBy(x: 1 / (scale * shrink), y: 1 / (scale * shrink))
                        .translatedBy(x: -content.minX * scale, y: -content.minY * scale)
                default:
                    nil
            }
        let listed: [Any] = info?[.dirtyRects] as? [Any] ?? []
        let rects = listed.compactMap { Self.rect($0) }
        let dirty: [CGRect] =
            placing.map { transform in
                rects.map { rect in rect.applying(transform).intersection(area) }.filter { rect in !rect.isEmpty }
            } ?? []
        let pixels: CVPixelBuffer? = status == .complete || status == .started ? sampleBuffer.imageBuffer : nil
        let image: CGImage? = pixels.flatMap { buffer in
            var converted: CGImage?
            return unsafe VTCreateCGImageFromCVPixelBuffer(buffer, options: nil, imageOut: &converted) == noErr ? converted : nil
        }
        guard pixels == nil || image != nil else {
            fail(.absent)
            return
        }
        let displayed = info?[.displayTime] as? UInt64
        let elapsed: TimeInterval =
            displayed
            .map { displayed in (CMClock.hostTimeClock.time - CMClock.convertSystemUnitsToHostTime(displayed)).seconds }
            .flatMap { seconds in seconds.isFinite ? seconds : nil } ?? 0
        let timestamp = Date(timeIntervalSinceNow: -elapsed)
        let frame = Frame(status: status, at: timestamp, dirty: dirty, image: image)
        if image != nil, case .enqueued = first.continuation.yield(frame) {
            first.continuation.finish()
        } else {
            delivered.continuation.yield(frame)
        }
    }

    func stream(_: SCStream, didStopWithError error: any Error) {
        fail(.foundation(error as NSError))
    }

    func recordingOutputDidStartRecording(_: SCRecordingOutput) {
        recording.withLock { $0 = true }
    }

    func recordingOutputDidFinishRecording(_: SCRecordingOutput) {
        recordingDone.continuation.yield(())
        recordingDone.continuation.finish()
    }

    func recordingOutput(_: SCRecordingOutput, didFailWithError error: any Error) {
        fail(.foundation(error as NSError))
        recordingDone.continuation.yield(())
        recordingDone.continuation.finish()
    }

    private func fail(_ reason: AutomationReason) {
        let failure = DomainError<AutomationReason>(subject: subject, reason: reason)
        failures.withLock { held in held.append(failure) }
        first.continuation.finish()
        delivered.continuation.finish()
    }
}
