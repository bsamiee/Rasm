import Carbon.HIToolbox
import CoreGraphics
import Foundation
import XCTest

@testable import Automation

// --- [CONSTANTS] -----------------------------------------------------------------------

private let scalars: [ClosedRange<UInt32>] = [0x20...0x7E, 0xC0...0xFF]
private let characters: [Character] = scalars.joined().compactMap { (value: UInt32) -> Unicode.Scalar? in Unicode.Scalar(value) }.map { (scalar: Unicode.Scalar) -> Character in Character(scalar) }

// --- [OPERATIONS] ----------------------------------------------------------------------

final class KeyboardLayoutPerformanceTests: XCTestCase {
    private static func current() throws -> (data: Data, keyboardType: CGEventSourceKeyboardType) {
        let source: TISInputSource = try XCTUnwrap(unsafe TISCopyCurrentKeyboardLayoutInputSource()?.takeRetainedValue())
        let data: Data = try XCTUnwrap(
            unsafe TISGetInputSourceProperty(source, kTISPropertyUnicodeKeyLayoutData).map { (property: UnsafeMutableRawPointer) -> Data in
                unsafe Unmanaged<CFData>.fromOpaque(property).takeUnretainedValue() as Data
            }
        )
        let events: CGEventSource = try XCTUnwrap(CGEventSource(stateID: .privateState))
        return (data, events.keyboardType)
    }

    func testStrokesTypeLatinTextFromTheCurrentLayoutData() throws {
        let current = try Self.current()
        benchmark([]) {
            let layout = KeyboardLayout(data: current.data, keyboardType: current.keyboardType)
            let typed: Int = characters.count { (character: Character) -> Bool in layout?.strokes(typing: character, holding: []) != nil }
            XCTAssertGreaterThan(typed, 0)
        }
    }

    func testStrokesTypeLatinTextFromAParsedLayout() throws {
        let current = try Self.current()
        let layout: KeyboardLayout = try XCTUnwrap(KeyboardLayout(data: current.data, keyboardType: current.keyboardType))
        benchmark([]) {
            let typed: Int = characters.count { (character: Character) -> Bool in layout.strokes(typing: character, holding: []) != nil }
            XCTAssertGreaterThan(typed, 0)
        }
    }
}
