import Testing

@testable import Applications

// --- [TESTS] ---------------------------------------------------------------------------

struct InstallationLaunchTests {
    @Test func countsAnApplicationThatIsStillStartingAsRunning() throws {
        let running = try Installation.applications(listed: ["Other"], starting: { ["Other", "Starting"] }, matching: { name in name == "Starting" })
        #expect(running == ["Starting"])
    }
}
