internal import CoreGraphics
internal import CustomDump
internal import Foundation
internal import Synchronization
internal import TestSupport
internal import Testing
internal import UniformTypeIdentifiers
@testable internal import Windowing

// --- [OPERATIONS] ----------------------------------------------------------------------

@Suite("Windowing Symbols")
struct SymbolsTests {
    @Test("FileIconCache resolves UTType hierarchy deterministically, caches directories, and evicts LRU entries")
    func fileIconCacheHierarchyAndLRU() async throws {
        let resolvedTypes = Mutex<[UTType]>([])
        let cache = FileIconCache(capacity: 2) { request in
            switch request {
                case .contentType(let type, _), .file(_, let type, _):
                    resolvedTypes.withLock { list in list.append(type) }
                    return .drawing(SymbolDrawing(bounds: CGRect(x: 0, y: 0, width: Double(type.identifier.count), height: 10), layers: []))
            }
        }

        let codeDrawing = SymbolDrawing(bounds: CGRect(x: 0, y: 0, width: 16, height: 16), layers: [])
        let dataDrawing = SymbolDrawing(bounds: CGRect(x: 0, y: 0, width: 8, height: 8), layers: [])
        let rules = FileIconRules(types: [.data: .drawing(dataDrawing), .sourceCode: .drawing(codeDrawing)])
        expectNoDifference(rules.icon(for: .swiftSource), .drawing(codeDrawing))

        _ = await cache.icon(for: .json)
        _ = await cache.icon(for: .png)
        let countAfterTwo = await cache.count
        expectNoDifference(countAfterTwo, 2)
        expectNoDifference(resolvedTypes.withLock { list in list }, [.json, .png])

        _ = await cache.icon(for: .json)
        expectNoDifference(resolvedTypes.withLock { list in list }, [.json, .png])

        _ = await cache.icon(for: .pdf)
        let countAfterEvict = await cache.count
        expectNoDifference(countAfterEvict, 2)
        let pngEvicted = await cache.cachedIcon(for: .png) == nil
        let jsonRetained = await cache.cachedIcon(for: .json) != nil
        let pdfRetained = await cache.cachedIcon(for: .pdf) != nil
        #expect(pngEvicted)
        #expect(jsonRetained)
        #expect(pdfRetained)
        expectNoDifference(resolvedTypes.withLock { list in list }, [.json, .png, .pdf])

        try await withTemporaryDirectory { directory in
            let firstJSON = directory.appending(path: "first.json")
            let secondJSON = directory.appending(path: "second.json")
            let folderURL = directory.appending(path: "folder", directoryHint: .isDirectory)
            try Data("{}".utf8).write(to: firstJSON)
            try Data("{}".utf8).write(to: secondJSON)
            try FileManager.default.createDirectory(at: folderURL, withIntermediateDirectories: true)
            _ = await cache.icon(for: firstJSON)
            _ = await cache.icon(for: secondJSON)
            expectNoDifference(resolvedTypes.withLock { list in list }, [.json, .png, .pdf])
            _ = await cache.icon(for: folderURL)
            _ = await cache.icon(for: folderURL)
            expectNoDifference(resolvedTypes.withLock { list in list }, [.json, .png, .pdf, .folder])
        }
    }
}
