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
            let loaded = try #require(try file.load()).settings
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
        let loaded = try #require(try WindowSettingsFile(path: file.path, defaults: later).load()).settings
        later.input.eventTap.drag?.moveModifiers = [.control, .command]
        expectNoDifference(loaded, later)
    }

    @Test func aFileThatNamesOneFieldOfAPolicyLoads() throws {
        let file = try file()
        try Data(#"{policy: {stripDynamics: {response: 0.5}}, /* wider */ }"#.utf8).write(to: URL(filePath: file.path.string))
        expectNoDifference(try file.load()?.settings.policy.stripDynamics.response, 0.5)
    }

    @Test func turningAnOptionalSettingOffIsKept() throws {
        let file = try file()
        var changed = WindowSettings()
        changed.input.eventTap.drag = nil
        try file.save(changed)
        let loaded = try #require(try file.load()).settings
        #expect(loaded.input.eventTap.drag == nil)
    }

    @Test func aPersonWritesDurationsAsSecondsAndValuesWithinTheirLimits() throws {
        let file = try file()
        try Data(#"{policy: {flashDuration: 2.5, undoDepth: 3}, motion: {frame: {timing: {duration: 0.2, interval: 0.01}}}, input: {eventTap: {holdLimit: -4}}}"#.utf8).write(
            to: URL(filePath: file.path.string))
        let loaded = try #require(try file.load())
        expectNoDifference(loaded.refused, nil)
        expectNoDifference(loaded.settings.policy.flashDuration, .milliseconds(2_500))
        expectNoDifference(loaded.settings.motion, .frame(timing: .init(duration: .milliseconds(200), interval: .milliseconds(10))))
        expectNoDifference(loaded.settings.input.eventTap.holdLimit, .milliseconds(10))
    }

    @Test func aSettingIsWithinItsLimitsOnceItIsSet() {
        var settings = WindowSettings()
        settings.policy.switcherColumns = 0
        settings.input.eventTap.holdLimit = .zero
        settings.overlays.proxy.pixelBlockSize = .nan
        expectNoDifference(settings.policy.switcherColumns, 1)
        expectNoDifference(settings.input.eventTap.holdLimit, .milliseconds(10))
        expectNoDifference(settings.overlays.proxy.pixelBlockSize, 1)
    }

    private static let partlyRead = Data(#"{"policy": {"undoDepth": 7}, "motion": {"warp": {"speed": 1}}, "overlays": {"accent": 3, "notchToasts": true}}"#.utf8)

    @Test func aSettingThisVersionCannotReadIsReportedAndLeavesTheOthersInForce() throws {
        let file = try file()
        try Self.partlyRead.write(to: URL(filePath: file.path.string))
        var expected = WindowSettings()
        (expected.policy.undoDepth, expected.overlays.notchToasts) = (7, true)
        let loaded = try #require(try file.load())
        expectNoDifference(loaded.settings, expected)
        expectNoDifference(loaded.refused, try JSONDecoder().decode(JSONValue.self, from: Data(#"{"motion": {"warp": {"speed": 1}}, "overlays": {"accent": 3}}"#.utf8)))
    }

    @Test func savingKeepsTheTextOfASettingThisVersionCannotRead() throws {
        let file = try file()
        try Self.partlyRead.write(to: URL(filePath: file.path.string))
        var settings = try #require(try file.load()).settings
        settings.policy.undoDepth = 9
        try file.save(settings)
        let kept = Data(#"{"policy": {"undoDepth": 9}, "motion": {"warp": {"speed": 1}}, "overlays": {"accent": 3, "notchToasts": true}}"#.utf8)
        expectNoDifference(try stored(in: file), try JSONDecoder().decode(JSONValue.self, from: kept))
    }
}
