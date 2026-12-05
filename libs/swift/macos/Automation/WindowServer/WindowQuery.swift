import CoreGraphics
import Foundation
import SPI.SkyLight
import System

// --- [MODELS] --------------------------------------------------------------------------

struct Space: Encodable, Equatable, Sendable {
    let id: UInt64
    let type: UInt32
    let shown: Bool
    let display: UUID?

    fileprivate static func read(_ iterator: SLSSpaceIterator, on displays: [UInt64: UUID] = [:]) -> [Self] {
        var result: [Self] = []
        while SLSSpaceIteratorAdvance(iterator) {
            let id: UInt64 = SLSSpaceIteratorGetSpaceID(iterator)
            result.append(Self(id: id, type: SLSSpaceIteratorGetType(iterator), shown: SLSSpaceIteratorGetAttributes(iterator).contains(.orderedIn), display: displays[id]))
        }
        return result
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension InstanceState.Window: CustomStringConvertible {
    var description: String { title.map { title in "window \(AttributeValue.Scalar.text(title))" } ?? "window \(SIMD2(frame.minX, frame.minY).coordinates)" }
}

extension InstanceState.Window {
    static func querySpaces(of rows: [Self]) throws(ApplicationFailure) -> [Self] {
        guard !rows.isEmpty else { return rows }
        let subject: String = "Spaces of \(rows.count) windows"
        let connection: SLSConnectionID = SLSMainConnectionID()
        guard connection != 0 else { throw ApplicationFailure(subject: subject, reason: .windowServer(.invalidConnection)) }
        guard let result = SLSWindowQueryWindows(connection, rows.map(\.number) as CFArray, [.spaces, .managedDisplays]) else { throw ApplicationFailure(subject: subject, reason: .refused) }
        guard let windows = SLSWindowQueryResultCopyWindows(result), let displays = SLSWindowQueryResultCopyManagedDisplays(result) else {
            throw ApplicationFailure(subject: subject, reason: .system(.noMemory))
        }
        var screens: [UInt64: UUID] = [:]
        while SLSManagedDisplayIteratorAdvance(displays) {
            let bytes: CFUUIDBytes = SLSManagedDisplayIteratorGetUUIDBytes(displays)
            let display = UUID(
                uuid: (
                    bytes.byte0, bytes.byte1, bytes.byte2, bytes.byte3, bytes.byte4, bytes.byte5, bytes.byte6, bytes.byte7, bytes.byte8, bytes.byte9, bytes.byte10, bytes.byte11,
                    bytes.byte12, bytes.byte13, bytes.byte14, bytes.byte15,
                )
            )
            guard let spaces = SLSManagedDisplayIteratorCopyManagedSpaces(displays) else {
                throw ApplicationFailure(subject: "Spaces of display \(display)", reason: .system(.noMemory))
            }
            while SLSSpaceIteratorAdvance(spaces) {
                let spaceID: UInt64 = SLSSpaceIteratorGetSpaceID(spaces)
                if screens[spaceID] == nil { screens[spaceID] = display }
            }
        }
        var placed: [CGWindowID: (parent: CGWindowID?, minimized: Bool, spaces: [Space])] = [:]
        placed.reserveCapacity(rows.count)
        while SLSWindowIteratorAdvance(windows) {
            let number: CGWindowID = SLSWindowIteratorGetWindowID(windows)
            let parent: CGWindowID = SLSWindowIteratorGetParentID(windows)
            let tags: SLSWindowTags = SLSWindowIteratorGetTags(windows)
            guard let spaces = SLSWindowIteratorCopySpaces(windows) else {
                throw ApplicationFailure(subject: "Spaces of window \(number)", reason: .system(.noMemory))
            }
            if placed[number] == nil {
                placed[number] = (parent == kCGNullWindowID ? nil : parent, tags.contains(.minimized), Space.read(spaces, on: screens))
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
