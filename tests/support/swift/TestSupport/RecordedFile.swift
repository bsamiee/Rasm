public import Foundation
public import Testing

// --- [TYPES] ---------------------------------------------------------------------------

public struct RecordedFile: Sendable, CustomTestStringConvertible {
    public let name: String
    public let contents: Data

    public init(_ name: String, in folder: String, of bundle: Bundle) throws {
        let file = try #require(bundle.url(forResource: name, withExtension: nil, subdirectory: folder), "\(folder) holds no \(name)")
        (self.name, contents) = (name, try Data(contentsOf: file))
    }

    public var testDescription: String { name }

    public static func all(in folder: String, of bundle: Bundle) throws -> [Self] {
        let files = bundle.urls(forResourcesWithExtension: nil, subdirectory: folder) ?? []
        try #require(!files.isEmpty, "\(folder) holds no recording")
        return try files.map(\.lastPathComponent).sorted().map { name in try Self(name, in: folder, of: bundle) }
    }
}
