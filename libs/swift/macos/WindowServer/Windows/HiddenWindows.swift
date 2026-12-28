internal import AccessibilityControl
internal import Algorithms
internal import Containers
internal import CoreGraphics

// --- [TYPES] ---------------------------------------------------------------------------

struct HiddenWindows: Sendable {
    enum Answer: Equatable, Sendable {
        case window(CGWindowID, AXElementHandle? = nil)
        case part
        case nothing
        case silence
    }

    enum Lookup: Equatable, Sendable {
        case known(UInt64)
        case unknown(from: UInt64)
        case resting
    }

    struct Walk {
        let first: UInt64
        let found: [CGWindowID: UInt64]
        let next: UInt64
        let scanned: UInt64
        let match: Result<AXElementHandle?, AccessibilityError>
    }

    private var numbers: BoundedCache<CGWindowID, UInt64>
    private var missed: BoundedCache<CGWindowID, (retry: ContinuousClock.Instant?, next: UInt64)>
    private(set) var firstUncached: UInt64 = 0

    init(capacity: Int) { (numbers, missed) = (BoundedCache(capacity: capacity), BoundedCache(capacity: capacity)) }

    mutating func lookup(_ id: CGWindowID, at now: ContinuousClock.Instant) -> Lookup {
        switch (numbers[id], missed[id]) {
        case (let number?, _): .known(number)
        case (nil, let miss?) where miss.retry.map({ now < $0 }) == true: .resting
        case (nil, let miss?): .unknown(from: miss.next)
        case (nil, nil): .unknown(from: firstUncached)
        }
    }

    mutating func record(_ walked: Walk, for id: CGWindowID, retryingAt retry: ContinuousClock.Instant) {
        switch walked.first {
        case ...firstUncached: firstUncached = max(firstUncached, walked.next)
        default: ()
        }
        walked.found.sorted { left, right in left.value < right.value }.forEach { window, number in
            missed[window] = nil
            numbers.insert(number, forKey: window).filter { numbers.peek($0.key) == nil }.forEach { eviction in
                firstUncached = min(firstUncached, eviction.value)
                missed[eviction.key] = (nil, eviction.value)
            }
        }
        switch (walked.found[id], walked.match) {
        case (.some, _): ()
        case (nil, .failure): missed[id] = (nil, walked.scanned)
        case (nil, .success) where walked.next == walked.first: missed[id] = (retry, walked.scanned)
        case (nil, .success): missed[id] = (retry, walked.next)
        }
    }

    mutating func forget(_ id: CGWindowID) {
        firstUncached = min(firstUncached, numbers.removeValue(forKey: id) ?? firstUncached)
        missed[id] = nil
    }

    static func walk(for id: CGWindowID, from first: UInt64, limit: Int, asking ask: (UInt64, _ found: [CGWindowID: UInt64]) throws(AccessibilityError) -> Answer) -> Walk {
        var found: [CGWindowID: UInt64] = [:]
        var (next, scanned) = (first, first)
        let numbers = sequence(first: first) { UInt64(exactly: UInt128($0) + 1) }.prefix(max(0, limit))
        let match: Result<AXElementHandle?, AccessibilityError>? = numbers.firstNonNil { number in
            let answer = Result { () throws(AccessibilityError) in
                let answer = try ask(number, found)
                scanned = UInt64(clamping: UInt128(number) + 1)
                return answer
            }
            switch answer {
            case .success(.window(let window, let element)):
                (found[window], next) = (number, scanned)
                return switch window {
                case id: .success(element)
                default: nil
                }
            case .success(.part):
                next = scanned
                return nil
            case .success(.nothing): return nil
            case .success(.silence):
                scanned = number
                return .failure(.unanswered)
            case .failure(let error): return .failure(error)
            }
        }
        return Walk(first: first, found: found, next: next, scanned: scanned, match: match ?? .success(nil))
    }
}
