internal import Errors
internal import AppKit
@unsafe @preconcurrency internal import ApplicationServices.HIServices
internal import CoreGraphics
internal import Encoding
internal import Files
internal import Foundation
internal import Logging
internal import OrderedCollections
internal import Processes
internal import System
internal import Tagged
internal import WindowServer

// --- [SERVICES] ------------------------------------------------------------------------

extension ApplicationSession {
    struct HandleStore {
        var table: [AXUIElement: AccessibilityElement.ID] = [:]
        var handles: [AccessibilityElement.ID: AXUIElement] = [:]
        private var nextHandle = 0
        var locators: OrderedSet<Locator>
        let tableFile: (url: URL, handle: Result<TableDescriptor, DomainError<AutomationReason>>)
        var located: [Int: AccessibilityElement.ID] = [:]
        var drawn: [Int: (window: CGWindowID, frame: CGRect)] = [:]
        var owners: [AccessibilityElement.ID: Int] = [:]
        var controls: [Int: (control: Control, container: Int)] = [:]
        var lists: [Int: Int] = [:]

        // --- [INITIALIZATION]

        init(_ process: ProcessInstance, tables: URL) {
            let file: URL = tables.appending(component: process.rawValue)
            let loaded = Result { () throws -> (OrderedSet<Locator>, TableDescriptor) in
                let decoder = JSONDecoder()
                let lines: [Data] = try file.ifPresent { () throws -> Data in try Data(contentsOf: file) }?.split(separator: UInt8(ascii: "\n")) ?? []
                let seed = OrderedSet(try lines.map { line throws -> Locator in Locator(steps: try JSONLines.decode([Locator.Step].self, from: line, using: decoder)) })
                try FileManager.default.createDirectory(at: tables, withIntermediateDirectories: true)
                let descriptor = try FileDescriptor.open(FilePath(file.path(percentEncoded: false)), .writeOnly, options: [.append, .create, .closeOnExec], permissions: .ownerReadWrite)
                return (seed, TableDescriptor(descriptor))
            }
            switch loaded {
            case .success(let pair):
                locators = pair.0
                tableFile = (file, .success(pair.1))
            case .failure(let error):
                locators = []
                tableFile = (file, .failure(DomainError<AutomationReason>(subject: file.path(percentEncoded: false), error)))
            }
        }

        // --- [IDENTITY]

        mutating func intern(_ element: AXUIElement) -> AccessibilityElement.ID {
            if let known = table[element] { return known }
            let id = AccessibilityElement.ID(rawValue: nextHandle)
            nextHandle += 1
            table[element] = id
            handles[id] = element
            return id
        }

        mutating func forget(_ element: AXUIElement) {
            guard let id = table.removeValue(forKey: element) else { return }
            handles[id] = nil
            owners[id] = nil
        }
    }

    final class TableDescriptor {
        let raw: FileDescriptor

        init(_ descriptor: FileDescriptor) { raw = descriptor }

        deinit { do throws(Errno) { try raw.closeTyped() } catch { Logger(label: String(reflecting: ApplicationSession.self)).error("Failed to close locator table descriptor", error: error) } }
    }
}
