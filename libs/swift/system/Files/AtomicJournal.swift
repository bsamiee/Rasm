package import Errors
package import Foundation
package import System

// --- [SERVICES] ------------------------------------------------------------------------

package struct AtomicJournal<Entry: Codable & Sendable>: Sendable {
    // --- [TYPES]

    package enum DateCoding: Equatable, Sendable {
        case iso8601
        case deferredToDate

        fileprivate var decoding: JSONDecoder.DateDecodingStrategy {
            switch self {
                case .iso8601: .iso8601
                case .deferredToDate: .deferredToDate
            }
        }

        fileprivate var encoding: JSONEncoder.DateEncodingStrategy {
            switch self {
                case .iso8601: .iso8601
                case .deferredToDate: .deferredToDate
            }
        }
    }

    // --- [STATE]

    package let path: FilePath
    package let permissions: FilePermissions
    package let dateCoding: DateCoding

    package var url: URL { path.url }

    package init(path: FilePath, permissions: FilePermissions = .ownerReadWrite, dateCoding: DateCoding = .iso8601) {
        self.path = path
        self.permissions = permissions
        self.dateCoding = dateCoding
    }

    package init(url: URL, permissions: FilePermissions = .ownerReadWrite, dateCoding: DateCoding = .iso8601) {
        self.init(path: url.filePath, permissions: permissions, dateCoding: dateCoding)
    }

    // --- [OPERATIONS]

    package func load() throws(DomainError<FileReason>) -> [Entry] {
        let target = url
        guard let data = try DomainError<FileReason>.ifPresent(target, { try Data(contentsOf: target) }) else { return [] }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = dateCoding.decoding
        do {
            return try decoder.decode([Entry].self, from: data)
        } catch {
            throw DomainError<FileReason>(file: target, error)
        }
    }

    package func save(_ entries: [Entry]) throws(DomainError<FileReason>) {
        let target = url
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        encoder.dateEncodingStrategy = dateCoding.encoding
        do {
            try target.writeAtomically(try encoder.encode(entries), permissions: permissions)
        } catch {
            throw DomainError<FileReason>(file: target, error)
        }
    }

    package func remove() throws(DomainError<FileReason>) {
        let target = url
        _ = try DomainError<FileReason>.ifPresent(target) {
            try FileManager.default.removeItem(at: target)
        }
    }
}
