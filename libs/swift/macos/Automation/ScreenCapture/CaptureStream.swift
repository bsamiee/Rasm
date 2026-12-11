internal import Errors
internal import AVFoundation
internal import Applications
internal import Concurrency
internal import CoreGraphics
internal import Foundation
internal import Privacy
internal import Processes
@unsafe @preconcurrency internal import ScreenCaptureKit
internal import UniformTypeIdentifiers

// --- [SERVICES] ------------------------------------------------------------------------

private struct CaptureStream {
    // --- [STATE]

    let area: CGRect
    let stream: SCStream
    let output: CaptureStreamDelegate
    let recorder: SCRecordingOutput?
    let subject: String

    // --- [INITIALIZATION]

    init(_ plan: CapturePlan, content: SCShareableContent, pid: pid_t, longestSide: Capture.LongestSide?, movie: URL?) throws(DomainError<AutomationReason>) {
        let subject = "\(SCStream.self) of \(plan.subject)"
        let displays = content.displays.filter { display in
            let portion = display.frame.intersection(plan.frame)
            return portion.width > 0 && portion.height > 0
        }
        let display: SCDisplay =
            switch displays.count {
                case 0: throw DomainError<AutomationReason>(subject: subject, reason: .outsideDisplays)
                case 1: displays[0]
                default: throw DomainError<AutomationReason>(subject: subject, reason: .spansDisplays)
            }
        let applications = content.applications.filter { application in application.processID == pid }
        guard !applications.isEmpty else { throw DomainError<AutomationReason>(subject: subject, reason: .absent) }
        let filter = SCContentFilter(display: display, including: applications, exceptingWindows: [])
        let shown = plan.frame.intersection(display.frame)
        let size = CapturePlan.fit(frame: shown, at: CGFloat(filter.pointPixelScale), longestSide: longestSide)
        let configuration = SCStreamConfiguration()
        configuration.width = size.width
        configuration.height = size.height
        configuration.sourceRect = shown.offsetBy(dx: -display.frame.minX, dy: -display.frame.minY)
        configuration.showsCursor = false
        configuration.ignoreShadowsSingleWindow = true
        let output = CaptureStreamDelegate(showing: shown, subject: subject)
        let recorder: SCRecordingOutput? = try movie.map { url throws(DomainError<AutomationReason>) in
            let file = SCRecordingOutputConfiguration()
            let type = UTType(filenameExtension: url.pathExtension).map { type in AVFileType(type.identifier) }
            guard let type, file.availableOutputFileTypes.contains(type) else {
                let extensions = file.availableOutputFileTypes.compactMap { type in UTType(type.rawValue)?.preferredFilenameExtension }
                throw DomainError<AutomationReason>(subject: url.path(percentEncoded: false), reason: .noEncoder(extensions: extensions))
            }
            file.outputURL = url
            file.outputFileType = type
            return SCRecordingOutput(configuration: file, delegate: output)
        }
        self.area = shown
        self.stream = SCStream(filter: filter, configuration: configuration, delegate: output)
        self.output = output
        self.recorder = recorder
        self.subject = subject
    }

    // --- [LIFECYCLE]

    func run<Value: Sendable>(
        bound: Duration,
        _ body: @Sendable ((image: CGImage, at: Date), CaptureStreamDelegate) async throws(DomainError<AutomationReason>) -> Value,
    ) async throws(DomainError<AutomationReason>) -> Value {
        let stream = self.stream
        let output = self.output
        let subject = self.subject
        let activity = ProcessInfo.processInfo.beginActivity(options: [.idleDisplaySleepDisabled, .userInitiated], reason: subject)
        defer { ProcessInfo.processInfo.endActivity(activity) }
        let expired = DomainError<AutomationReason>(subject: subject, reason: .unanswered)
        let cancelled = DomainError<AutomationReason>(subject: subject, reason: .cancelled)
        let attached = Result(catching: { try stream.addStreamOutput(output, type: .screen, sampleHandlerQueue: nil) })
        let recording = attached.flatMap { _ in
            Result(catching: { if let recorder { try stream.addRecordingOutput(recorder) } })
        }
        let started = await Result(catching: {
            try recording.get()
            try await stream.startCapture()
        })
        let didStart =
            switch started {
                case .success: true
                case .failure: false
            }
        let ran = await Result { () async throws(DomainError<AutomationReason>) -> Value? in
            do {
                try started.get()
            } catch {
                throw error is CancellationError ? cancelled : DomainError<AutomationReason>(subject: subject, cause: error)
            }
            let start = try await Task.withTimeout(bound, expired: expired) { () async throws(DomainError<AutomationReason>) -> CaptureStreamDelegate.Frame? in
                await output.first.stream.first { _ in true }
            }
            guard let start else {
                guard output.hasFailures else { throw cancelled }
                return nil
            }
            guard let image = start.image else { throw DomainError<AutomationReason>(subject: subject, reason: .absent) }
            return .some(try await body((image, start.at), output))
        }
        let teardown: [DomainError<AutomationReason>] = await withTaskCancellationShield {
            output.finish()
            let stopping = await Result { () async throws(DomainError<AutomationReason>) in
                guard stream.isCapturing else { return }
                try await Task.withTimeout(bound, expired: expired, cancelled: cancelled) { (completion: @escaping @Sendable (Result<Void, DomainError<AutomationReason>>) -> Void) in
                    stream.stopCapture { error in
                        completion(error.map { .failure(DomainError<AutomationReason>(subject: subject, cause: $0)) } ?? .success(()))
                    }
                }
            }
            let recordDetach = Result { () throws(DomainError<AutomationReason>) in
                guard let recorder, case .success = recording else { return }
                do { try stream.removeRecordingOutput(recorder) } catch { throw DomainError<AutomationReason>(subject: subject, cause: error) }
            }
            let ended = await Result { () async throws(DomainError<AutomationReason>) in
                guard recorder != nil, case .success = recording, didStart || output.recordingStarted else { return }
                try await Task.withTimeout(bound, expired: expired) { () async throws(DomainError<AutomationReason>) in
                    guard await output.recordingDone.stream.contains(where: { _ in true }) else { throw cancelled }
                }
            }
            let streamDetach = Result { () throws(DomainError<AutomationReason>) in
                guard case .success = attached else { return }
                do { try stream.removeStreamOutput(output, type: .screen) } catch { throw DomainError<AutomationReason>(subject: subject, cause: error) }
            }
            let failures: [DomainError<AutomationReason>] = [stopping, recordDetach, ended, streamDetach].compactMap { outcome in
                switch outcome {
                    case .success: nil
                    case .failure(let failure): failure
                }
            }
            return failures + output.close()
        }
        let bodyFailures: [DomainError<AutomationReason>] =
            switch ran {
                case .success: []
                case .failure(let error): [error]
            }
        let failures = bodyFailures + teardown
        switch failures.count {
            case 0:
                guard let value = try ran.get() else { throw cancelled }
                return value
            case 1: throw failures[0]
            default: throw DomainError<AutomationReason>(subject: subject, reason: .attempts(failures))
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension ApplicationSession {
    func stream<Value: Sendable>(
        _ source: Capture.Source,
        longestSide: Capture.LongestSide?,
        movie: URL?,
        run: @escaping @Sendable (CapturePlan, CGRect, (image: CGImage, at: Date), CaptureStreamDelegate) async throws(DomainError<AutomationReason>) -> Value,
    ) async throws(DomainError<AutomationReason>) -> (value: Result<Value, DomainError<AutomationReason>>, activation: ApplicationSession.ActivationState?, restored: DomainError<AutomationReason>?) {
        if let missing = Permission.screenCapture.missing {
            throw DomainError<AutomationReason>(subject: "record of \(instance.displayName)", reason: .privacy(missing))
        }
        return try await presenting(source.ref) { () async throws(DomainError<AutomationReason>) -> Result<Value, DomainError<AutomationReason>> in
            await Result { () async throws(DomainError<AutomationReason>) in
                let initial = try await capturePlan(source, showing: true)
                let plans = try initial.plans.map { entry throws(DomainError<AutomationReason>) in try entry.get() }
                let area = plans.map(\.frame).reduce(CGRect.null) { joint, frame in joint.union(frame) }
                guard !area.isNull, !area.isEmpty else { throw DomainError<AutomationReason>(subject: "window", reason: .absent) }
                let resolved =
                    if initial.plans.count == 1 { initial } else { try await capturePlan(.region(frame: area), showing: false, reusing: initial.content) }
                guard let entry = resolved.plans.first else { throw DomainError<AutomationReason>(subject: "window", reason: .absent) }
                let plan = try entry.get()
                let content =
                    switch resolved.content {
                        case let cached?: cached
                        case nil: try await CapturePlan.shareable()
                    }
                let recording = try CaptureStream(plan, content: content, pid: instance.process.pid, longestSide: longestSide, movie: movie)
                let shown = recording.area
                return try await recording.run(bound: policy.messagingTimeout * 2) { first, output async throws(DomainError<AutomationReason>) in
                    try await run(plan, shown, first, output)
                }
            }
        }
    }
}
