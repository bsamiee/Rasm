internal import Foundation
internal import Rendering
internal import Synchronization

// --- [TYPES] ---------------------------------------------------------------------------

final class SurfaceAttempt: Sendable {
    let generation: UInt64
    let revision: UInt64
    let content: UInt64
    let begun: TimeInterval
    private let spent = Mutex<Duration?>(nil)

    init(generation: UInt64, revision: UInt64, content: UInt64, begun: TimeInterval) { (self.generation, self.revision, self.content, self.begun) = (generation, revision, content, begun) }

    var gpuDuration: Duration? { spent.withLock(\.self) }

    func spend(_ duration: Duration) { spent.withLock { held in held = duration } }
}

struct FrameFaults: Sendable {
    let refusedContents: Int
    let recoveries: Int
    private(set) var refusal: RenderingError?
    private(set) var content: UInt64 = 0
    private var refused: (count: Int, latest: UInt64)?
    private var recovered = 0

    init(refusedContents: Int = 2, recoveries: Int = 3) { (self.refusedContents, self.recoveries) = (refusedContents, recoveries) }

    mutating func fail(_ error: RenderingError, of content: UInt64) {
        let counts = error.refusesResubmission && refused?.latest != content
        refused = counts ? ((refused?.count ?? 0) + 1, content) : refused
        refusal = counts && (content == self.content || (refused?.count ?? 0) >= refusedContents) ? error : refusal
    }

    mutating func recover(from error: RenderingError) {
        recovered += 1
        refusal = refusal ?? (recovered > recoveries ? error : nil)
    }

    mutating func refuse(_ error: RenderingError) { refusal = refusal ?? error }

    mutating func complete() { recovered = 0 }

    fileprivate mutating func changeValue() {
        content += 1
        refusal = (refused?.count ?? 0) < refusedContents ? nil : refusal
    }

    fileprivate mutating func replaceProgram() {
        let next = content + 1
        self = Self(refusedContents: refusedContents, recoveries: recoveries)
        content = next
    }
}

struct SurfaceDemand: Sendable {
    enum Change: Sendable {
        case unchanged
        case look
        case value
        case target
        case size
        case program
    }

    var faults = FrameFaults()
    var isRecovering = false
    private(set) var cadence: EffectPass.Cadence
    private(set) var generation: UInt64 = 0
    private(set) var encoding: SurfaceAttempt?
    private var revision: UInt64 = 0
    private var answered: (attempt: SurfaceAttempt, isShown: Bool)?
    private var lastShown: UInt64?
    private(set) var previewOverrun: Double = 1
    private var drops = 0
    private var isFull = false

    init(_ cadence: EffectPass.Cadence) { self.cadence = cadence }

    // --- [ANSWERS]

    private var needsPicture: Bool {
        switch cadence {
        case .display: true
        case .request(nil): false
        case .demand, .request: answered == nil
        }
    }

    var awaitsFrame: Bool { !isRecovering && faults.refusal == nil && (encoding != nil || needsPicture) }

    var wantsFrame: Bool { awaitsFrame && encoding == nil }

    var wakesOnCompletion: Bool { isFull || cadence != .display && needsPicture }

    func isCurrent(_ attempt: SurfaceAttempt) -> Bool { attempt.generation == generation }

    func isLatest(_ attempt: SurfaceAttempt) -> Bool { isCurrent(attempt) && attempt.revision == revision }

    func allows(_ attempt: SurfaceAttempt) -> Bool { encoding === attempt && faults.refusal == nil }

    // --- [CHANGES]

    mutating func follow(_ cadence: EffectPass.Cadence, isShown: Bool = true) {
        let isKept = self.cadence == cadence && (isShown || drops < 2)
        (self.cadence, answered, drops) = (cadence, isKept ? answered : nil, isKept && isShown ? drops : 0)
    }

    mutating func take(_ change: Change) {
        switch change {
        case .unchanged: ()
        case .look: invalidate()
        case .value:
            faults.changeValue()
            invalidate()
        case .target: replaceTarget()
        case .size:
            faults.changeValue()
            replaceTarget()
        case .program:
            faults.replaceProgram()
            replaceTarget()
        }
    }

    private mutating func invalidate() {
        revision &+= 1
        switch (cadence, answered?.isShown) {
        case (.request, true?): ()
        case (.display, _), (.demand, _), (.request, _): (answered, drops) = (nil, 0)
        }
    }

    private mutating func replaceTarget() {
        generation &+= 1
        (encoding, isFull, lastShown, previewOverrun) = (nil, false, nil, 1)
        invalidate()
    }

    mutating func reset() {
        (answered, drops, isRecovering) = (nil, 0, false)
        replaceTarget()
    }

    // --- [ATTEMPTS]

    mutating func hasRoom(inFlight: Int, of capacity: Int) -> Bool {
        isFull = wantsFrame ? inFlight >= capacity : isFull
        return wantsFrame && !isFull
    }

    mutating func begin(at time: TimeInterval) -> SurfaceAttempt {
        let attempt = SurfaceAttempt(generation: generation, revision: revision, content: faults.content, begun: time)
        encoding = attempt
        return attempt
    }

    mutating func answer(_ attempt: SurfaceAttempt, isShown: Bool, isFinished: Bool = true) -> Bool {
        let isAnswer = encoding === attempt && (faults.refusal == nil || !isShown)
        let settles = isAnswer && attempt.revision == revision && (isFinished || cadence != .demand)
        answered = settles ? (attempt, isShown) : answered
        (lastShown, previewOverrun) = isAnswer && isShown ? (attempt.content, 1) : (lastShown, previewOverrun)
        return isAnswer
    }

    mutating func complete(_ attempt: SurfaceAttempt, overrun: Double) {
        faults.complete()
        previewOverrun = isCurrent(attempt) && cadence == .demand && lastShown != faults.content && attempt.content != faults.content ? overrun : 1
    }

    mutating func end(_ attempt: SurfaceAttempt) -> Bool {
        let ends = encoding === attempt
        encoding = ends ? nil : encoding
        return ends
    }

    mutating func retry(_ attempt: SurfaceAttempt) -> Bool {
        let isHeld = answered?.attempt === attempt
        drops += isHeld ? 1 : 0
        let retries = isHeld && drops == 1
        answered = retries ? nil : answered
        return retries
    }
}
