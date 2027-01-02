internal import Containers
internal import CustomDump
internal import Foundation
internal import Testing

// --- [FIXTURES] ------------------------------------------------------------------------

private struct Profile: SettingsProfile {
    struct Settings: Codable, Equatable, Sendable { var speed: Int? }
    static var initialSettings: Settings { Settings() }
    let id: UUID
    var name: String
    var settings = Settings()

    init(name: String) { (id, self.name) = (UUID(), name) }
}

// --- [TESTS] ---------------------------------------------------------------------------

struct ScopedSettingsTests {
    @Test func peersInheritTheMostRecentAssignmentAndEachFieldHasItsOwnSource() throws {
        var profiles = ScopedSettings<Profile, Int, String>()
        let work = profiles.create("Work")
        let home = profiles.create("Home")
        profiles.assign(work, to: 1)
        profiles.assign(home, to: 2)
        profiles.assign(work, to: 1)
        profiles.register([1, 2, 3])
        expectNoDifference(profiles.profile(for: 3), work)
        profiles.set(4, for: \.speed, in: .shared)
        profiles.set(5, for: \.speed, in: .profile(work))
        profiles.set(6, for: \.speed, in: .application("drawing"))
        expectNoDifference(profiles.resolve(\.speed, for: 3, application: "drawing")?.value, 6)
        profiles.remove(application: "drawing")
        expectNoDifference(profiles.resolve(\.speed, for: 3, application: "drawing")?.value, 5)
        let saved = try JSONEncoder().encode(profiles)
        var loaded = try JSONDecoder().decode(ScopedSettings<Profile, Int, String>.self, from: saved)
        loaded.remove(work)
        expectNoDifference(loaded.resolve(\.speed, for: 3)?.value, 4)
        loaded.set(nil, for: \.speed, in: .shared)
        expectNoDifference(loaded.resolve(\.speed, for: 3, observed: .init(speed: 2))?.value, 2)
    }

    @Test func replacingADeviceMovesItsAssignmentOnlyWhereTheReplacementHasNone() {
        var profiles = ScopedSettings<Profile, Int, String>()
        let work = profiles.create("Work")
        let home = profiles.create("Home")
        profiles.assign(work, to: 1)
        profiles.replace(1, with: 2)
        expectNoDifference(profiles.profile(for: 1), nil)
        expectNoDifference(profiles.profile(for: 2), work)
        profiles.assign(home, to: 3)
        profiles.replace(3, with: 2)
        expectNoDifference(profiles.profile(for: 2), work)
    }
}
