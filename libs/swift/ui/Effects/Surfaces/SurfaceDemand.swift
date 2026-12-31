internal import Foundation
internal import Rendering
internal import Synchronization

// --- [TYPES] ---------------------------------------------------------------------------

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

    var awaitsFrame: Bool { !isRecovering && faults.refusal == nil && (encoding != nil || needsPicture) }
    var wantsFrame: Bool { awaitsFrame && encoding == nil }
    var wakesOnCompletion: Bool { isFull || cadence != .display && needsPicture }

    private var needsPicture: Bool {
        switch cadence {
        case .display: true
        case .request(nil): false
        case .demand, .request: answered == nil
        }
    }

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
        case .unchanged: break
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

    mutating func reset() {
        isRecovering = false
        replaceTarget()
    }

    private mutating func invalidate() {
        revision &+= 1
        switch (cadence, answered?.isShown) {
        case (.request, true?) where drops == 0: break
        case (.display, _), (.demand, _), (.request, _): (answered, drops) = (nil, 0)
        }
    }

    private mutating func replaceTarget() {
        generation &+= 1
        (encoding, isFull, lastShown, previewOverrun) = (nil, false, nil, 1)
        (answered, drops) = (nil, 0)
        revision &+= 1
    }

    // --- [ATTEMPTS]

    mutating func hasRoom(inFlight: Int, of capacity: Int) -> Bool {
        isFull = wantsFrame ? inFlight >= capacity : isFull
        return wantsFrame && !isFull
    }

    mutating func begin(at time: TimeInterval, onStatusChange: (@MainActor @Sendable (MetalSurfaceStatus) -> Void)? = nil) -> SurfaceAttempt {
        let attempt = SurfaceAttempt(generation: generation, revision: revision, content: faults.content, begun: time, onStatusChange: onStatusChange)
        encoding = attempt
        return attempt
    }

    @discardableResult mutating func answer(_ attempt: SurfaceAttempt, isShown: Bool, isFinished: Bool = true) -> Bool {
        let isAnswer = encoding === attempt && (faults.refusal == nil || !isShown)
        let settles = isAnswer && attempt.revision == revision && (isFinished || cadence != .demand)
        answered = settles ? (attempt, isShown) : answered
        (lastShown, previewOverrun) = isAnswer && isShown ? (attempt.revision, 1) : (lastShown, previewOverrun)
        return isAnswer
    }

    mutating func complete(_ attempt: SurfaceAttempt, overrun: Double) {
        let active = isCurrent(attempt)
        faults.complete(isCurrent: active)
        let needsPreview = cadence == .demand && lastShown != revision && attempt.revision != revision
        previewOverrun = active ? needsPreview ? overrun : 1 : previewOverrun
    }

    mutating func end(_ attempt: SurfaceAttempt) -> Bool {
        let ends = encoding === attempt
        encoding = ends ? nil : encoding
        return ends
    }

    @discardableResult mutating func retry(_ attempt: SurfaceAttempt) -> Bool {
        let dropped = cadence != .display && answered?.attempt === attempt && drops < 2
        let retries = dropped && drops == 0
        drops += dropped ? 1 : 0
        answered = retries ? nil : answered
        return retries
    }
}

struct FrameFaults: Sendable {
    let refusedContents: Int
    let recoveries: Int
    private(set) var refusal: RenderingError?
    private(set) var content: UInt64 = 0
    private var refused: Set<UInt64> = []
    private var firstContent: UInt64 = 0
    private var recovered = 0

    init(refusedContents: Int = 2, recoveries: Int = 3) { (self.refusedContents, self.recoveries) = (refusedContents, recoveries) }

    mutating func fail(_ error: RenderingError, of content: UInt64) {
        let accepts = error.refusesResubmission && content >= firstContent && content <= self.content && refused.count < refusedContents
        let new = accepts && refused.insert(content).inserted
        refusal = new && (content == self.content || refused.count == refusedContents) ? error : refusal
    }

    mutating func recover(from error: RenderingError) {
        recovered += 1
        refusal = refusal ?? (recovered > recoveries ? error : nil)
    }

    mutating func refuse(_ error: RenderingError) { refusal = refusal ?? error }

    mutating func complete(isCurrent: Bool = true) { recovered = isCurrent ? 0 : recovered }

    fileprivate mutating func changeValue() {
        content &+= 1
        refusal = refused.count < refusedContents && recovered <= recoveries ? nil : refusal
    }

    fileprivate mutating func replaceProgram() {
        let next = content &+ 1
        self = Self(refusedContents: refusedContents, recoveries: recoveries)
        (content, firstContent) = (next, next)
    }
}

final class SurfaceAttempt: Sendable {
    let generation: UInt64
    let revision: UInt64
    let content: UInt64
    let begun: TimeInterval
    let onStatusChange: (@MainActor @Sendable (MetalSurfaceStatus) -> Void)?
    private let spent = Mutex<Duration?>(nil)

    init(generation: UInt64, revision: UInt64, content: UInt64, begun: TimeInterval, onStatusChange: (@MainActor @Sendable (MetalSurfaceStatus) -> Void)? = nil) {
        (self.generation, self.revision, self.content, self.begun, self.onStatusChange) = (generation, revision, content, begun, onStatusChange)
    }

    var gpuDuration: Duration? { spent.withLock(\.self) }

    func spend(_ duration: Duration) { spent.withLock { held in held = duration } }
}
