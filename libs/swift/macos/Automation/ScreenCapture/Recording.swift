internal import CasePathsCore
package import Errors
package import Foundation
internal import Synchronization

// --- [MODELS] --------------------------------------------------------------------------

package enum Recording {
    package struct Options: Decodable, Sendable {
        let source: Capture.Source
        let longestSide: Capture.LongestSide?
        let keyFrameLimit: KeyFrameLimit
    }

    package struct KeyFrameLimit: RawRepresentable, Decodable, Sendable {
        package let rawValue: Int

        package init?(rawValue: Int) {
            guard rawValue >= 1 else { return nil }
            self.rawValue = rawValue
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension ApplicationSession {
    package func record<Value: Sendable>(
        _ source: Capture.Source,
        keyFrames limit: Recording.KeyFrameLimit,
        longestSide: Capture.LongestSide? = nil,
        movie: URL? = nil,
        runBodyOnStreamFailure: Bool = false,
        run: @escaping @Sendable (@escaping @Sendable (Int) -> Void) async throws(DomainError<AutomationReason>) -> Value,
    ) async -> (value: Result<Value, DomainError<AutomationReason>>, frames: Result<[Recording.KeyFrame], DomainError<AutomationReason>>, restored: DomainError<AutomationReason>?) {
        let body = Mutex<Result<Value, DomainError<AutomationReason>>?>(nil)
        let documents = self.documents()
        let recorded = await Result { () async throws(DomainError<AutomationReason>) in
            try await stream(source, longestSide: longestSide, movie: movie) { plan, area, first, output in
                let document = plan.windows.lazy.compactMap { documents[$0] }.first
                let screenshot = Capture(image: first.image, frame: area, windows: plan.windows, backingStore: false, document: document, activation: nil, recognized: nil)
                let start = Recording.KeyFrame(at: first.at, changed: nil, screenshot: screenshot)
                let (markers, continuation) = AsyncStream<Recording.KeyFrame.Marker>.makeStream()
                let events = await self.messages(replaying: false).compactMap { $0[case: \.event] }
                let forwarding = Task {
                    for await event in events where event.isPushed && !event.change.is(\.started) {
                        continuation.yield(.event(event))
                    }
                }
                async let selecting = Recording.KeyFrame.select(from: start, frames: output.frames(), markers: markers, limit: limit)
                let outcome = await Result { () async throws(DomainError<AutomationReason>) -> Value in
                    try await run { continuation.yield(.step(index: $0, at: Date())) }
                }
                body.withLock { $0 = outcome }
                forwarding.cancel()
                await forwarding.value
                continuation.finish()
                output.finish()
                return await selecting
            }
        }
        let (frames, restored): (Result<[Recording.KeyFrame], DomainError<AutomationReason>>, DomainError<AutomationReason>?) =
            switch recorded {
                case .success(let recording):
                    (
                        recording.value.map { frames in
                            guard !frames.isEmpty else { return frames }
                            var activated = frames
                            activated[0].screenshot.activation = recording.activation
                            return activated
                        }, recording.restored,
                    )
                case .failure(let error): (.failure(error), nil)
            }
        let attempted: Result<Value, DomainError<AutomationReason>>? =
            switch body.withLock({ $0 }) {
                case .some(let outcome):
                    outcome
                case nil where runBodyOnStreamFailure:
                    await Result { () async throws(DomainError<AutomationReason>) -> Value in
                        try await run { _ in }
                    }
                case nil: nil
            }
        let value: Result<Value, DomainError<AutomationReason>> =
            switch (attempted, frames) {
                case (.some(.failure(let bodyFailure)), .failure(let streamFailure)):
                    .failure(DomainError<AutomationReason>(subject: "recording", reason: .attempts([bodyFailure, streamFailure])))
                case (.some(let outcome), _): outcome
                case (nil, .failure(let failure)): .failure(failure)
                case (nil, .success): .failure(DomainError<AutomationReason>(subject: "recording", reason: .absent))
            }
        return (value: value, frames: frames, restored: restored)
    }
}
