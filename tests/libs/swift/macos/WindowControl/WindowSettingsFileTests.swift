internal import CustomDump
internal import Desktop
internal import Encoding
internal import Foundation
internal import Keyboard
internal import System
internal import TestSupport
internal import Testing

@testable internal import WindowControl

// --- [TESTS] ---------------------------------------------------------------------------

@Suite(.temporaryFolder) struct WindowSettingsFileTests {
    private func file(defaults: WindowSettings = WindowSettings()) throws -> WindowSettingsFile {
        try WindowSettingsFile(path: FilePath(TemporaryFolder.current.url.appending(component: "window-settings.json").path(percentEncoded: false)), defaults: defaults)
    }

    private func stored(in file: WindowSettingsFile) throws -> JSONValue { try JSONDecoder().decode(JSONValue.self, from: Data(contentsOf: URL(filePath: file.path.string))) }

    @Test func savingSettingsNobodyChangedStoresNothing() throws {
        let file = try file()
        try file.save(WindowSettings())
        try (1...5).forEach { _ in
            let loaded = try #require(try file.load())
            try file.save(loaded)
            expectNoDifference(try stored(in: file), .object([:]))
        }
    }

    @Test func aStoredSettingLeavesTheOthersToLaterDefaults() throws {
        let file = try file()
        var changed = WindowSettings()
        changed.input.eventTap.drag?.moveModifiers = [.control, .command]
        try file.save(changed)
        var later = WindowSettings()
        later.input.eventTap.drag?.titlebarHeight = 80
        later.policy.undoDepth = 7
        let loaded = try #require(try WindowSettingsFile(path: file.path, defaults: later).load())
        later.input.eventTap.drag?.moveModifiers = [.control, .command]
        expectNoDifference(loaded, later)
    }

    @Test func aFileThatNamesOneFieldOfAPolicyLoads() throws {
        let file = try file()
        try Data(#"{policy: {stripDynamics: {response: 0.5}}, /* wider */ }"#.utf8).write(to: URL(filePath: file.path.string))
        expectNoDifference(try file.load()?.policy.stripDynamics.response, 0.5)
    }

    @Test func turningAnOptionalSettingOffIsKept() throws {
        let file = try file()
        var changed = WindowSettings()
        changed.input.eventTap.drag = nil
        try file.save(changed)
        let loaded = try #require(try file.load())
        #expect(loaded.input.eventTap.drag == nil)
    }
}
