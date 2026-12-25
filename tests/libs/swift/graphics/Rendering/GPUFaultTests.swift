internal import Foundation
internal import Testing

@testable internal import Rendering

// --- [FIXTURES] ------------------------------------------------------------------------

private indirect enum Reported {
    case driver(Int)
    case metal(Int, [Self] = [])

    var error: NSError {
        switch self {
        case .driver(let code): NSError(domain: "IOGPUCommandQueueErrorDomain", code: code)
        case .metal(let code, let causes) where causes.count == 1: NSError(domain: "MTL4CommandQueueErrorDomain", code: code, userInfo: [NSUnderlyingErrorKey: causes[0].error])
        case .metal(let code, let causes): NSError(domain: "MTL4CommandQueueErrorDomain", code: code, userInfo: [NSMultipleUnderlyingErrorsKey: causes.map(\.error)])
        }
    }
}

private final class EndlessFailure: CustomNSError, Sendable {
    static let errorDomain = "MTL4CommandQueueErrorDomain"

    var errorCode: Int { 1 }
    var errorUserInfo: [String: Any] { [NSUnderlyingErrorKey: self] }
}

// --- [TESTS] ---------------------------------------------------------------------------

struct GPUFaultTests {
    @Test(
        arguments: [
            (.metal(1, [.metal(1, [.driver(2)])]), .timedOut), (.metal(1, [.metal(1, [.driver(3)])]), .timedOut), (.metal(1, [.metal(1, [.driver(14)])]), .timedOut),
            (.metal(1, [.metal(1, [.driver(5)])]), .displaced), (.metal(1, [.metal(3, [.driver(8)])]), .outOfMemory), (.metal(1, [.metal(2, [.driver(11)])]), .invalidAccess),
            (.metal(1, [.metal(2, [.driver(17)])]), .invalidAccess), (.metal(1, [.metal(5, [.driver(4)])]), .refused), (.metal(1, [.metal(5)]), .refused), (.metal(1), .timedOut)
        ] as [(Reported, GPUFault)]) private func readsTheReasonBehindAnOuterTimeout(_ reported: Reported, _ fault: GPUFault)
    { #expect(GPUFault(reported.error) == fault) }

    @Test func blamesTheWorkThatHungAheadOfTheWorkItDisplaced() {
        let hung = Reported.metal(1, [.metal(1, [.driver(5)]), .metal(1, [.driver(3)]), .metal(1, [.driver(5)])])
        let displaced = Reported.metal(1, [.metal(1, [.driver(5)]), .metal(1, [.driver(5)])])
        #expect(GPUFault(hung.error) == .timedOut)
        #expect(GPUFault(displaced.error) == .displaced)
    }

    @Test func endsOnAnErrorThatNamesItselfAsItsCause() { #expect(GPUFault(EndlessFailure()) == .timedOut) }
}
