import CoreGraphics
import Foundation
import OrderedCollections
import SPI.SkyLight
import System

// --- [MODELS] --------------------------------------------------------------------------

struct Space: Encodable, Hashable, Sendable {
    let id: UInt64
    let type: UInt32
    let shown: Bool
    let display: UUID?

    fileprivate static func read(_ iterator: SLSSpaceIterator, on displays: [UInt64: Set<UUID>]) throws(ApplicationFailure) -> [Self] {
        var result: OrderedDictionary<UInt64, Self> = [:]
        while SLSSpaceIteratorAdvance(iterator) {
            let id: UInt64 = SLSSpaceIteratorGetSpaceID(iterator)
            let assigned: Set<UUID> = displays[id, default: []]
            let space = Self(id: id, type: SLSSpaceIteratorGetType(iterator), shown: SLSSpaceIteratorGetAttributes(iterator).contains(.orderedIn), display: assigned.count == 1 ? assigned.first : nil)
            if let previous = result.updateValue(space, forKey: id), previous != space {
                throw ApplicationFailure(subject: "Space \(id)", reason: .system(.badMessage))
            }
        }
        return result.values.elements
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension InstanceState.Window: CustomStringConvertible {
    var description: String { title.map { title in "window \(AttributeValue.Scalar.text(title))" } ?? "window \(SIMD2(frame.minX, frame.minY).coordinates)" }
}

extension InstanceState.Window {
    static func querySpaces(of rows: [Self]) throws(ApplicationFailure) -> [Self] {
        guard !rows.isEmpty else { return rows }
        let numbers = OrderedSet(rows.map(\.number))
        let subject: String = "Spaces of \(numbers.count) windows"
        let connection: SLSConnectionID = SLSMainConnectionID()
        guard connection != 0 else { throw ApplicationFailure(.invalidConnection, subject: subject) }
        guard let result = SLSWindowQueryWindows(connection, numbers.elements as CFArray, [.spaces, .managedDisplays]) else { throw ApplicationFailure(subject: subject, reason: .refused) }
        guard let windows = SLSWindowQueryResultCopyWindows(result) else { throw ApplicationFailure(subject: subject, reason: .refused) }
        guard let displays = SLSWindowQueryResultCopyManagedDisplays(result) else { throw ApplicationFailure(subject: "managed displays", reason: .refused) }
        var screens: [UInt64: Set<UUID>] = [:]
        while SLSManagedDisplayIteratorAdvance(displays) {
            let bytes: CFUUIDBytes = SLSManagedDisplayIteratorGetUUIDBytes(displays)
            let display = UUID(
                uuid: (
                    bytes.byte0, bytes.byte1, bytes.byte2, bytes.byte3, bytes.byte4, bytes.byte5, bytes.byte6, bytes.byte7, bytes.byte8, bytes.byte9, bytes.byte10, bytes.byte11,
                    bytes.byte12, bytes.byte13, bytes.byte14, bytes.byte15,
                )
            )
            guard let spaces = SLSManagedDisplayIteratorCopyManagedSpaces(displays) else {
                throw ApplicationFailure(subject: "Spaces of display \(display)", reason: .refused)
            }
            while SLSSpaceIteratorAdvance(spaces) {
                let spaceID: UInt64 = SLSSpaceIteratorGetSpaceID(spaces)
                screens[spaceID, default: []].insert(display)
            }
        }
        var placed: [CGWindowID: (parent: CGWindowID?, minimized: Bool, spaces: [Space])] = [:]
        placed.reserveCapacity(numbers.count)
        while SLSWindowIteratorAdvance(windows) {
            let number: CGWindowID = SLSWindowIteratorGetWindowID(windows)
            guard numbers.contains(number) else { continue }
            guard let spaces = SLSWindowIteratorCopySpaces(windows) else {
                throw ApplicationFailure(subject: "Spaces of window \(number)", reason: .refused)
            }
            let parent: CGWindowID = SLSWindowIteratorGetParentID(windows)
            let placement: (parent: CGWindowID?, minimized: Bool, spaces: [Space]) = (
                parent == kCGNullWindowID ? nil : parent, SLSWindowIteratorGetTags(windows).contains(.minimized), try Space.read(spaces, on: screens),
            )
            if let previous = placed[number] {
                guard previous.parent == placement.parent, previous.minimized == placement.minimized, Set(previous.spaces) == Set(placement.spaces) else {
                    throw ApplicationFailure(subject: "placement of window \(number)", reason: .system(.badMessage))
                }
            } else {
                placed[number] = placement
            }
        }
        return rows.map { row in
            guard let placement = placed[row.number] else { return row }
            var queried: Self = row
            (queried.parent, queried.minimized, queried.spaces) = placement
            return queried
        }
    }
}
