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

    private enum Answer: Equatable, Sendable {
        case skipped
        case submitted(ObjectIdentifier)
        case presented
    }

    var faults = FrameFaults()
    var isRecovering = false
    private(set) var cadence: EffectPass.Cadence
    private(set) var generation: UInt64 = 0
    private(set) var encoding: SurfaceAttempt?
    private var revision: UInt64 = 0
    private var answered: Answer?
    private var lastShown: UInt64?
    private(set) var previewOverrun: Double = 1
    private var drops = 0
    private var isFull = false

    init(_ cadence: EffectPass.Cadence) { self.cadence = cadence }

    // --- [ANSWERS]

    var awaitsFrame: Bool { !isRecovering && faults.refusal == nil && (encoding != nil || needsPicture) }
    var wantsFrame: Bool { awaitsFrame && encoding == nil }
    var awaitsPresentation: Bool {
        switch answered {
        case .submitted?: true
        default: false
        }
    }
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
    func allows(_ attempt: SurfaceAttempt) -> Bool { encoding === attempt && !isRecovering && faults.refusal == nil }

    // --- [CHANGES]

    mutating func follow(_ cadence: EffectPass.Cadence, isShown: Bool = true) {
        switch exchange(&self.cadence, with: cadence) {
        case cadence where !isShown:
            answered = drops > faults.limits.presentationRetries ? nil : answered
            drops = 0
        case cadence: break
        default: replaceTarget()
        }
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
        switch cadence {
        case .request where awaitsPresentation || answered == .presented: break
        case .request where encoding != nil: replaceTarget()
        case .display, .demand, .request:
            revision &+= 1
            (answered, drops) = (nil, 0)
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
        let isAnswer = allows(attempt) || !isShown && encoding === attempt
        let settles = isAnswer && attempt.revision == revision && (isFinished || cadence != .demand)
        answered = settles && cadence != .display ? isShown ? .submitted(ObjectIdentifier(attempt)) : .skipped : answered
        (lastShown, previewOverrun) = isAnswer && isShown ? (attempt.revision, 1) : (lastShown, previewOverrun)
        return isAnswer
    }

    mutating func complete(_ attempt: SurfaceAttempt, overrun: Double) {
        let active = isCurrent(attempt)
        faults.complete(isCurrent: active)
        let needsPreview = cadence == .demand && lastShown != revision && attempt.revision != revision
        previewOverrun = active ? needsPreview ? overrun : 1 : previewOverrun
    }

    @discardableResult mutating func end(_ attempt: SurfaceAttempt) -> Bool {
        let ends = encoding === attempt
        encoding = ends ? nil : encoding
        return ends
    }

    mutating func present(_ attempt: SurfaceAttempt) -> Bool {
        let accepted = allows(attempt)
        answered = !accepted && answered == .submitted(ObjectIdentifier(attempt)) ? nil : answered
        return accepted
    }

    mutating func reject(_ attempt: SurfaceAttempt, error: RenderingError) {
        answered = answered == .submitted(ObjectIdentifier(attempt)) ? nil : answered
        faults.fail(error, of: attempt.content)
        end(attempt)
    }

    @discardableResult mutating func retry(_ attempt: SurfaceAttempt, presentedAt time: TimeInterval? = nil) -> Bool {
        switch answered {
        case .submitted(let id)? where id == ObjectIdentifier(attempt):
            let retry = time == nil && drops < faults.limits.presentationRetries
            drops += time == nil ? 1 : 0
            answered = retry ? nil : time == nil ? .skipped : .presented
            return retry
        default: return false
        }
    }
}

struct FrameFaults: Sendable {
    var limits = FramePacing.Limits()
    private(set) var refusal: RenderingError?
    private(set) var content: UInt64 = 0
    private var refused: Set<UInt64> = []
    private var firstContent: UInt64 = 0
    private var recovered = 0

    mutating func fail(_ error: RenderingError, of content: UInt64) {
        let accepts = error.refusesResubmission && content >= firstContent && content <= self.content && refused.count < limits.refusedContents
        let new = accepts && refused.insert(content).inserted
        refusal = new && (content == self.content || refused.count == limits.refusedContents) ? error : refusal
    }

    mutating func recover(from error: RenderingError) {
        recovered += 1
        refusal = refusal ?? (recovered > limits.recoveries ? error : nil)
    }

    mutating func refuse(_ error: RenderingError) { refusal = refusal ?? error }

    mutating func complete(isCurrent: Bool = true) { recovered = isCurrent ? 0 : recovered }

    fileprivate mutating func changeValue() {
        content &+= 1
        refusal = refused.count < limits.refusedContents && recovered <= limits.recoveries ? nil : refusal
    }

    fileprivate mutating func replaceProgram() {
        let next = content &+ 1
        self = Self(limits: limits, content: next, firstContent: next)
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
