internal import CasePathsCore
internal import CustomDump
internal import Desktop
internal import Encoding
internal import Files
internal import Foundation
internal import Interface
internal import Keyboard
internal import System
internal import TestSupport
internal import Testing

@testable internal import WindowControl

// --- [TESTS] ---------------------------------------------------------------------------

@Suite(.temporaryFolder) struct WindowSettingsFileTests {
    private static let partlyRead = Data(#"{"policy": {"undoDepth": 7}, "motion": {"warp": {"speed": 1}}, "overlays": {"accent": 3, "showsNoticesInNotch": true}}"#.utf8)

    private func file() throws -> WindowSettingsFile { try WindowSettingsFile(path: TemporaryFolder.current.path.appending("window-settings.json"), defaults: WindowSettings()) }

    private func stored(in file: WindowSettingsFile) throws -> JSONValue { try JSONDecoder().decode(JSONValue.self, from: Data(contentsOf: file.path.url)) }

    @Test func settingsNobodyChangedWriteNothing() throws {
        let file = try file()
        try file.save(WindowSettings(), over: WindowSettings())
        #expect(try file.load() == nil)
    }

    @Test func aSettingBackAtItsDefaultLeavesTheFile() throws {
        let file = try file()
        var changed = WindowSettings()
        changed.policy.undoDepth = 9
        try file.save(changed, over: WindowSettings())
        expectNoDifference(try stored(in: file), .object(["policy": .object(["undoDepth": .integer(9)])]))
        try file.save(WindowSettings(), over: changed)
        expectNoDifference(try stored(in: file), .object([:]))
    }

    @Test func aStoredSettingLeavesTheOthersToLaterDefaults() throws {
        let file = try file()
        var changed = WindowSettings()
        changed.input.eventTap.drag?.spanModifiers = [.control, .command]
        try file.save(changed, over: WindowSettings())
        var later = WindowSettings()
        later.input.eventTap.drag?.titlebarHeight = 80
        later.policy.undoDepth = 7
        let loaded = try #require(try WindowSettingsFile(path: file.path, defaults: later).load()).settings
        later.input.eventTap.drag?.spanModifiers = [.control, .command]
        expectNoDifference(loaded, later)
    }

    @Test func aFileThatNamesOneFieldOfAPolicyLoads() throws {
        let file = try file()
        try Data(#"{policy: {stripDynamics: {response: 0.5}}, /* wider */ }"#.utf8).write(to: file.path.url)
        expectNoDifference(try file.load()?.settings.policy.stripDynamics.response, 0.5)
    }

    @Test func turningAnOptionalSettingOffIsKept() throws {
        let file = try file()
        var changed = WindowSettings()
        changed.input.eventTap.drag = nil
        try file.save(changed, over: WindowSettings())
        let loaded = try #require(try file.load()).settings
        #expect(loaded.input.eventTap.drag == nil)
    }

    @Test func aPersonWritesDurationsAsSecondsAndValuesWithinTheirLimits() throws {
        let file = try file()
        try Data(#"{policy: {noticeDuration: 2.5, undoDepth: 3}, motion: {frame: {timing: {duration: 0.2, interval: 0.01}}}, input: {eventTap: {holdLimit: -4}}}"#.utf8).write(to: file.path.url)
        let loaded = try #require(try file.load())
        expectNoDifference(loaded.refused, nil)
        expectNoDifference(loaded.settings.policy.noticeDuration, .milliseconds(2_500))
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
        expectNoDifference(settings.overlays.proxy.pixelBlockSize, WindowProxyStyle.standard.pixelBlockSize)
        settings.overlays.proxy.pixelBlockSize = 0
        expectNoDifference(settings.overlays.proxy.pixelBlockSize, 1)
    }

    @Test func aSettingThisVersionCannotReadIsReportedAndLeavesTheOthersInForce() throws {
        let file = try file()
        try Self.partlyRead.write(to: file.path.url)
        var expected = WindowSettings()
        (expected.policy.undoDepth, expected.overlays.showsNoticesInNotch) = (7, true)
        let loaded = try #require(try file.load())
        expectNoDifference(loaded.settings, expected)
        expectNoDifference(loaded.refused, try JSONDecoder().decode(JSONValue.self, from: Data(#"{"motion": {"warp": {"speed": 1}}, "overlays": {"accent": 3}}"#.utf8)))
    }

    @Test func savingKeepsTheTextOfASettingThisVersionCannotRead() throws {
        let file = try file()
        try Self.partlyRead.write(to: file.path.url)
        let loaded = try #require(try file.load()).settings
        var settings = loaded
        settings.policy.undoDepth = 9
        try file.save(settings, over: loaded)
        let kept = Data(#"{"policy": {"undoDepth": 9}, "motion": {"warp": {"speed": 1}}, "overlays": {"accent": 3, "showsNoticesInNotch": true}}"#.utf8)
        expectNoDifference(try stored(in: file), try JSONDecoder().decode(JSONValue.self, from: kept))
    }

    @Test func aFileThatIsNotJSONIsNamedAndLeftAsItIs() throws {
        let file = try file()
        try Data("{".utf8).write(to: file.path.url)
        var changed = WindowSettings()
        changed.policy.undoDepth = 9
        let failures = [#expect(throws: WindowControlError.self) { try file.load() }, Result { () throws(WindowControlError) in try file.save(changed, over: WindowSettings()) }.failure]
        expectNoDifference(failures.map { failure in failure?[case: \.statePersistenceFailed]?.path }, [file.path, file.path])
        expectNoDifference(try String(contentsOf: file.path.url, encoding: .utf8), "{")
    }

    @Test func aFileThatHoldsNullReadsAsTheDefaultsAndKeepsItsText() throws {
        let file = try file()
        try Data("null".utf8).write(to: file.path.url)
        let loaded = try #require(try file.load())
        expectNoDifference(loaded.settings, WindowSettings())
        expectNoDifference(loaded.refused, .null)
        var changed = loaded.settings
        changed.policy.undoDepth = 9
        #expect(Result { () throws(WindowControlError) in try file.save(changed, over: loaded.settings) }.failure != nil)
        expectNoDifference(try stored(in: file), .null)
    }

    @Test func aSaveTakenBackLeavesTheFileAsItWas() throws {
        let file = try file()
        try Self.partlyRead.write(to: file.path.url)
        let before = try stored(in: file)
        let loaded = try #require(try file.load()).settings
        var requested = loaded
        requested.policy.undoDepth = 9
        try file.save(requested, over: loaded)
        try file.save(loaded, over: requested)
        expectNoDifference(try stored(in: file), before)
    }

    @Test func aSaveTakenBackKeepsWhatAnotherProgramWroteSince() throws {
        let file = try file()
        try Data(#"{"policy": {"undoDepth": 7}}"#.utf8).write(to: file.path.url)
        let loaded = try #require(try file.load()).settings
        var requested = loaded
        requested.policy.undoDepth = 9
        try file.save(requested, over: loaded)
        var other = requested
        other.overlays.showsNoticesInNotch = true
        try file.save(other, over: requested)
        try file.save(loaded, over: requested)
        expectNoDifference(try stored(in: file), .object(["policy": .object(["undoDepth": .integer(7)]), "overlays": .object(["showsNoticesInNotch": .bool(true)])]))
    }
}
