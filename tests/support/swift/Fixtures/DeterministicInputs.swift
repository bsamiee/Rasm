public import Foundation

// --- [VALUES] --------------------------------------------------------------------------

extension Date { public static let testEpoch = Date(timeIntervalSince1970: 1_735_689_600) }

extension Locale { public static let testPOSIX = Locale(identifier: "en_US_POSIX") }

// --- [TYPES] ---------------------------------------------------------------------------

public struct SeededGenerator: RandomNumberGenerator, Sendable {
    private var state: UInt64

    public init(seed: UInt64) { state = seed }

    public mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        let mixed = (state ^ (state >> 30)) &* 0xBF58_476D_1CE4_E5B9
        let spread = (mixed ^ (mixed >> 27)) &* 0x94D0_49BB_1331_11EB
        return spread ^ (spread >> 31)
    }
}
