internal import Foundation
internal import Rendering
internal import Synchronization

// --- [TYPES] ---------------------------------------------------------------------------

struct FrameFaults: Sendable {
    let refusedContents: Int
    let recoveries: Int
    private(set) var refusal: RenderingError?
    private(set) var content: UInt64 = 0
    private var refused: (count: Int, latest: UInt64)?
    private var recovered = 0

    init(refusedContents: Int = 2, recoveries: Int = 3) { (self.refusedContents, self.recoveries) = (refusedContents, recoveries) }

    mutating func fail(_ error: RenderingError, of content: UInt64) {
        switch error.refusesResubmission && refused?.latest != content {
        case true:
            let count = (refused?.count ?? 0) + 1
            refused = (count, content)
            refusal = content == self.content || count >= refusedContents ? error : refusal
        case false: ()
        }
    }

    mutating func recover(from error: RenderingError) {
        recovered += 1
        refusal = refusal ?? (recovered > recoveries ? error : nil)
    }

    mutating func refuse(_ error: RenderingError) { refusal = refusal ?? error }

    mutating func complete() { recovered = 0 }

    mutating func changeValue() {
        content += 1
        refusal = (refused?.count ?? 0) < refusedContents ? nil : refusal
    }

    mutating func replaceProgram() {
        let next = content + 1
        self = Self(refusedContents: refusedContents, recoveries: recoveries)
        content = next
    }
}

final class SurfaceAttempt: Sendable {
    let generation: UInt64
    let revision: UInt64
    let content: UInt64
    let begun: TimeInterval
    private let invalidated = Atomic(false)
    private let spent = Mutex<Duration?>(nil)

    init(generation: UInt64, revision: UInt64, content: UInt64, begun: TimeInterval) { (self.generation, self.revision, self.content, self.begun) = (generation, revision, content, begun) }

    var isValid: Bool { !invalidated.load(ordering: .acquiring) }

    func invalidate() { invalidated.store(true, ordering: .releasing) }

    var gpuDuration: Duration? { spent.withLock(\.self) }

    func spend(_ duration: Duration) { spent.withLock { held in held = duration } }

    func validate(for cadence: EffectPass.Cadence, requests: SurfacePresentationRequests) throws(RenderingError) {
        switch isValid && !Task.isCancelled && requests.needsFrame(for: cadence) {
        case true: ()
        case false: throw .cancelled
        }
    }
}

struct SurfaceDemand: Sendable {
    private(set) var revision: UInt64 = 0
    private var accepted: SurfaceAttempt?
    private var retried: UInt64?

    var needsFrame: Bool { accepted == nil }

    mutating func invalidate() {
        revision &+= 1
        accepted = nil
    }

    mutating func accept(_ attempt: SurfaceAttempt) { accepted = attempt.revision == revision ? attempt : accepted }

    @discardableResult mutating func retry(_ attempt: SurfaceAttempt) -> Bool {
        switch accepted === attempt && retried != revision {
        case true:
            (accepted, retried) = (nil, revision)
            return true
        case false: return false
        }
    }
}

struct SurfaceSchedule: Sendable {
    private(set) var generation: UInt64 = 0
    private(set) var encoding: SurfaceAttempt?
    private(set) var isStopped = false
    var isRecovering = false
    private var demand = SurfaceDemand()
    private var isFull = false

    func wantsFrame(isContinuous: Bool) -> Bool { !isStopped && !isRecovering && encoding == nil && (isContinuous || demand.needsFrame) }

    func isCurrent(_ attempt: SurfaceAttempt) -> Bool { !isStopped && attempt.generation == generation }

    func isLatest(_ attempt: SurfaceAttempt) -> Bool { isCurrent(attempt) && attempt.revision == demand.revision }

    func awaitsFrame(isContinuous: Bool) -> Bool { !isStopped && !isRecovering && (encoding != nil || isContinuous || demand.needsFrame) }

    func wakesOnCompletion(isContinuous: Bool) -> Bool { isFull || !isContinuous && demand.needsFrame }

    mutating func hasRoom(for isWanted: Bool, inFlight: Int, of capacity: Int) -> Bool {
        isFull = isWanted ? inFlight >= capacity : isFull
        return isWanted && !isFull
    }

    mutating func begin(content: UInt64, at time: TimeInterval) -> SurfaceAttempt {
        let attempt = SurfaceAttempt(generation: generation, revision: demand.revision, content: content, begun: time)
        encoding = attempt
        return attempt
    }

    mutating func accept(_ attempt: SurfaceAttempt) { (encoding === attempt ? attempt : nil).map { drawn in demand.accept(drawn) } }

    mutating func end(_ attempt: SurfaceAttempt) -> Bool {
        let ends = encoding === attempt
        encoding = ends ? nil : encoding
        return ends
    }

    @discardableResult mutating func retry(_ attempt: SurfaceAttempt) -> Bool { demand.retry(attempt) }

    mutating func invalidate() { demand.invalidate() }

    mutating func replaceTarget() {
        generation &+= 1
        encoding.take()?.invalidate()
        isFull = false
        demand.invalidate()
    }

    mutating func stop() {
        isStopped = true
        replaceTarget()
    }
}

final class SurfacePresentationRequests: Sendable {
    private let state: Mutex<(cadence: EffectPass.Cadence, attempt: SurfaceAttempt?, drops: Int, faults: FrameFaults)>

    init(_ cadence: EffectPass.Cadence, faults: FrameFaults = FrameFaults()) { state = Mutex((cadence, nil, 0, faults)) }

    var content: UInt64 { state.withLock { current in current.faults.content } }

    var refusal: RenderingError? { state.withLock { current in current.faults.refusal } }

    func recordFaults(_ change: (inout FrameFaults) -> Void) { state.withLock { current in change(&current.faults) } }

    func update(_ cadence: EffectPass.Cadence) { state.withLock { current in current = current.cadence == cadence ? current : (cadence, nil, 0, current.faults) } }

    func needsFrame(for cadence: EffectPass.Cadence, claiming attempt: SurfaceAttempt? = nil) -> Bool {
        state.withLock { current in
            switch (current.faults.refusal, current.cadence == cadence, cadence, current.attempt) {
            case (nil, true, .display, _), (nil, true, .demand, _): return true
            case (nil, true, .request(.some), nil):
                current.attempt = attempt
                return true
            default: return false
            }
        }
    }

    func claim(_ attempt: SurfaceAttempt, during encoding: SurfaceAttempt?, for cadence: EffectPass.Cadence) -> SurfaceAttempt? {
        encoding === attempt && !Task.isCancelled && needsFrame(for: cadence, claiming: attempt) ? attempt : nil
    }

    @discardableResult func retry(_ attempt: SurfaceAttempt) -> Bool {
        state.withLock { current in
            let isHeld = current.attempt === attempt
            current.drops += isHeld ? 1 : 0
            let retries = isHeld && current.drops == 1
            current.attempt = retries ? nil : current.attempt
            return retries
        }
    }

    func hide() { state.withLock { current in (current.attempt, current.drops) = (current.drops > 1 ? nil : current.attempt, 0) } }

    func reset() { state.withLock { current in (current.attempt, current.drops) = (nil, 0) } }
}
