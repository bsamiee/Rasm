public import Foundation
public import Testing

// --- [TYPES] ---------------------------------------------------------------------------

public struct RecordedFile: Sendable, CustomTestStringConvertible {
    public let name: String
    public let contents: Data

    private init(_ file: URL) throws { (name, contents) = (file.lastPathComponent, try Data(contentsOf: file)) }

    public init(_ name: String, in folder: String, of bundle: Bundle) throws { try self.init(Self.folder(folder, of: bundle).appending(component: name)) }

    public var testDescription: String { name }

    public static func all(in folder: String, of bundle: Bundle) throws -> [Self] {
        let files = try FileManager.default.contentsOfDirectory(at: Self.folder(folder, of: bundle), includingPropertiesForKeys: nil)
        try #require(!files.isEmpty, "\(folder) holds no recording")
        return try files.sorted { first, second in first.lastPathComponent < second.lastPathComponent }.map { file in try Self(file) }
    }

    private static func folder(_ name: String, of bundle: Bundle) throws -> URL { try #require(bundle.resourceURL).appending(path: name, directoryHint: .isDirectory) }
}
