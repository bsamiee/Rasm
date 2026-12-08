import Foundation
import Interface
import Testing

// --- [OPERATIONS] ----------------------------------------------------------------------

@Test
func importingTheSameThemeTwicePreservesBothCopies() async throws {
    let manager = FileManager.default
    let folder = manager.temporaryDirectory.appending(component: UUID().uuidString)
    try manager.createDirectory(at: folder, withIntermediateDirectories: true)
    defer {
        do { try manager.removeItem(at: folder) } catch { Issue.record(error) }
    }
    let source = folder.appending(component: "Calm.json")
    let theme = InterfaceThemeDocument(name: "Calm")
    try theme.encoded().write(to: source)
    let library = InterfaceThemeLibrary(directory: folder.appending(component: "Library"))
    let first = try await library.importDocument(from: source)
    let original = try Data(contentsOf: first)
    let second = try await library.importDocument(from: source)
    let catalog = try await library.read()

    #expect(first != second)
    #expect(try Data(contentsOf: first) == original)
    let originalIsInstalled = catalog.entries[theme.id]?.document == theme
    let bothAreInstalled = catalog.entries.count == 2
    #expect(originalIsInstalled)
    #expect(bothAreInstalled)
}
