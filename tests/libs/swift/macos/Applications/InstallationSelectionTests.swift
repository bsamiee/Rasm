internal import CustomDump
internal import Encoding
internal import Files
internal import Foundation
internal import LightweightCodeRequirements
internal import Processes
internal import System
internal import TestSupport
internal import Testing

@testable internal import Applications

// --- [TESTS] ---------------------------------------------------------------------------

@Suite(.temporaryFolder) struct InstallationSelectionTests {
    private let root: URL
    private let publisher: ProcessCodeRequirement

    init() throws {
        root = try TemporaryFolder.current.url.resolvingSymlinksInPath()
        publisher = try .allOf { SigningIdentifier(UUID().uuidString) }
    }

    private func copy(_ name: String, build: String = "1", at location: Installation.Location) throws -> InstallationSelection.Copy {
        let bundle = try application("Editor", ["CFBundleVersion": build], in: root.appending(component: name, directoryHint: .isDirectory))
        return try .init(installation: Installation(at: bundle), location: location, teamIdentifier: nil)
    }

    // --- [SELECTION]

    @Test(arguments: [.folder, .removableVolume, .translocated(from: .temporaryDirectory), .trash, .userApplications] as [Installation.Location]) func theCopyEveryUserOpensRunsInPlaceOfAnyOther(
        location: Installation.Location
    ) throws {
        let (current, installed) = try (copy("Downloads", build: "9", at: location), copy("Applications", at: .applications))
        let selection = InstallationSelection(publisher: publisher, current: current, others: [installed])
        expectNoDifference(selection.outcome, .duplicate(of: installed))
        expectNoDifference(InstallationSelection(publisher: publisher, current: installed, others: [current]).outcome, .selected)
    }

    @Test func aCopyInOneFolderNeverGivesWayToACopyInAnother() throws {
        let (current, other) = try (copy("Debug", at: .folder), copy("Archive", build: "2", at: .folder))
        expectNoDifference(InstallationSelection(publisher: publisher, current: current, others: [other]).outcome, .selected)
    }

    @Test(arguments: [.removableVolume, .readOnlyVolume, .networkVolume, .temporaryDirectory, .downloads, .translocated(from: .temporaryDirectory), .trash, .missing] as [Installation.Location])
    func aCopyMacOSCanTakeAwayStaysTemporaryUntilOneIsInstalled(location: Installation.Location) throws {
        let (current, other) = try (copy("Image", at: location), copy("Debug", at: .folder))
        expectNoDifference(InstallationSelection(publisher: publisher, current: current, others: [other]).outcome, .temporary(location))
        #expect(!location.isPermanent)
    }

    @Test func theNewestOfTwoInstalledCopiesRunsWhicheverStartsFirst() throws {
        let (older, newer) = try (copy("First", build: "9", at: .applications), copy("Second", build: "10", at: .applications))
        let selected = [InstallationSelection(publisher: publisher, current: older, others: [newer]), InstallationSelection(publisher: publisher, current: newer, others: [older])].map(\.selected)
        expectNoDifference(selected, [newer, newer])
        let twin = try copy("Alternate", build: "10", at: .applications)
        expectNoDifference([(newer, twin), (twin, newer)].map { current, other in InstallationSelection(publisher: publisher, current: current, others: [other]).selected }, [twin, twin])
    }

    @Test func aReleaseSupersedesItsPrereleaseRegardlessOfLaunchOrder() throws {
        let candidate = try copy("Candidate", build: "2.5.3b5", at: .applications)
        let release = try copy("Release", build: "2.5.3", at: .applications)
        let chosen = [(candidate, release), (release, candidate)].map { current, other in InstallationSelection(publisher: publisher, current: current, others: [other]).selected }
        expectNoDifference(chosen, [release, release])
    }

    @Test func theCallerMayChooseTheUserInstallationOverAnEarlierSystemBuild() throws {
        let current = try copy("System", build: "17", at: .systemApplications)
        let other = try copy("User", build: "20", at: .userApplications)
        let choice = InstallationSelection(
            publisher: publisher, current: current, others: [other],
            preferring: .ordered { first, second in first.installation.build?.compare(second.installation.build ?? "", options: .numeric) == .orderedDescending })
        expectNoDifference(choice.outcome, .duplicate(of: other))
        expectNoDifference(InstallationSelection(publisher: publisher, current: current, others: [other]).selected, current)
    }

    @Test func aCopyThatPrefersItselfRunsBesideAnInstalledOne() throws {
        let (current, installed) = try (copy("Debug", at: .folder), copy("Applications", at: .applications))
        let selection = InstallationSelection(publisher: publisher, current: current, others: [installed], preferring: .current)
        expectNoDifference(selection.selected, current)
        expectNoDifference(selection.outcome, .selected)
    }

    @Test func aCopyMovedSinceItStartedNamesTheFolderItLeft() throws {
        let current = try copy("Applications", at: .applications)
        let origin = root.appending(component: "Editor.app", directoryHint: .isDirectory)
        expectNoDifference(InstallationSelection(publisher: publisher, movedFrom: origin, current: current, others: []).outcome, .moved(from: origin))
    }

    @Test func onlyTheFirstInstanceInTheSelectedCopyOwnsStartup() {
        let earlier = ProcessInstance(pid: 27, started: 11)
        let later = ProcessInstance(pid: 19, started: 12)
        let simultaneous = ProcessInstance(pid: 31, started: 11)
        expectNoDifference(InstallationSelection.owner(among: [later, earlier, simultaneous]), earlier)
        expectNoDifference(InstallationSelection.owner(among: [simultaneous, earlier, later]), earlier)
    }

    // --- [LOCATION]

    @Test func translocationKeepsTheOriginalBeforeClassifyingTheMount() {
        let bundle = root.appending(component: "Editor.app", directoryHint: .isDirectory)
        let original = root.appending(components: "Downloads", "Editor.app", directoryHint: .isDirectory)
        let location = Installation.Location(of: bundle, original: original, local: true, readOnly: true, removable: true) { _, _ in
            Issue.record("A translocated app has already been identified")
            return false
        }
        expectNoDifference(location, .translocated(from: original))
    }

    @Test(arguments: [(true, true, true, Installation.Location.readOnlyVolume), (true, false, true, .removableVolume), (false, false, false, .networkVolume)])
    func aMountedCopyCannotOwnPersistentServices(local: Bool, readOnly: Bool, removable: Bool, expected: Installation.Location) {
        let location = Installation.Location(of: root, original: root, local: local, readOnly: readOnly, removable: removable) { directory, mask in
            directory == .applicationDirectory && mask == .localDomainMask
        }
        expectNoDifference(location, expected)
        #expect(!location.isPermanent)
    }

    @Test(arguments: [(FileManager.SearchPathDirectory.trashDirectory, Installation.Location.trash), (.downloadsDirectory, .downloads)]) func aDiscardedOrDownloadedCopyNeedsInstallation(
        directory: FileManager.SearchPathDirectory, expected: Installation.Location
    ) {
        let location = Installation.Location(of: root, original: root, local: true, readOnly: false, removable: false) { candidate, _ in candidate == directory }
        expectNoDifference(location, expected)
        #expect(!location.isPermanent)
    }

    @Test(arguments: [
        (FileManager.SearchPathDomainMask.systemDomainMask, Installation.Location.systemApplications), (.localDomainMask, .applications), (.userDomainMask, .userApplications),
        (.networkDomainMask, .networkApplications)
    ]) func theInstallationRetainsItsDomain(domain: FileManager.SearchPathDomainMask, expected: Installation.Location) {
        let location = Installation.Location(of: root, original: nil, local: domain != .networkDomainMask, readOnly: domain == .systemDomainMask, removable: false) { directory, mask in
            directory == .applicationDirectory && domain == mask
        }
        expectNoDifference(location, expected)
    }

    @Test func aBundleThatLeftItsFolderIsMissing() throws {
        let bundle = try application("Editor", in: root)
        expectNoDifference(try Installation.location(of: bundle), .temporaryDirectory)
        try FileManager.default.removeItem(at: bundle)
        expectNoDifference(try Installation.location(of: bundle), .missing)
    }

    @Test(arguments: [false, true]) func installationKeepsTheSourceQuarantineWhenCreatingOrReplacing(replacing: Bool) async throws {
        let source = try application("Editor", ["CFBundleVersion": "2"], in: root)
        let folder = root.appending(component: "Applications", directoryHint: .isDirectory)
        let existing = try replacing ? Installation(at: application("Editor", ["CFBundleVersion": "1"], in: folder)) : nil
        let quarantine = Data("0081;00000001;Fixture;".utf8)
        let owner = try OwnedFileDescriptor(FileDescriptor.open(source.localPath, .readOnly))
        try owner.descriptor.setExtendedAttribute(Quarantine.extendedAttributeName, to: quarantine)
        let installed = try await Installation.copy(from: source, into: folder, replacing: existing) { staged throws(ApplicationError) in expectNoDifference(try Installation(at: staged).build, "2") }
        let copy = try OwnedFileDescriptor(FileDescriptor.open(installed.url.localPath, .readOnly))
        expectNoDifference(try copy.descriptor.extendedAttribute(Quarantine.extendedAttributeName), quarantine)
        expectNoDifference(installed.build, "2")
    }

    @Test func installingWithoutReplacementPreservesAnUnselectedDestination() async throws {
        let source = try application("Editor", ["CFBundleVersion": "2"], in: root)
        let folder = root.appending(component: "Applications", directoryHint: .isDirectory)
        let other = try application("Editor", ["CFBundleVersion": "1"], in: folder)
        await #expect(throws: ApplicationError.system(.fileExists)) { try await Installation.copy(from: source, into: folder, replacing: nil) { _ in } }
        expectNoDifference(try Installation(at: other).build, "1")
    }

    @Test func aRefusedStagedCopyLeavesThePreviousInstallationInPlace() async throws {
        let source = try application("Editor", ["CFBundleVersion": "2"], in: root)
        let folder = root.appending(component: "Applications", directoryHint: .isDirectory)
        let existing = try Installation(at: application("Editor", ["CFBundleVersion": "1"], in: folder))
        await #expect(throws: ApplicationError.refused) { try await Installation.copy(from: source, into: folder, replacing: existing) { _ throws(ApplicationError) in throw .refused } }
        expectNoDifference(try Installation(at: existing.url).build, "1")
    }

    @Test func aHelperBelongsToTheOutermostAppThatHoldsIt() throws {
        let outer = try application("Editor", in: root)
        let inner = try application("Service", in: outer.appending(path: "Contents/Helpers", directoryHint: .isDirectory))
        let program = inner.appending(path: "Contents/MacOS/Service")
        try write(Data(), to: program)
        expectNoDifference(try Installation.containing(program)?.url, outer.resolvingSymlinksInPath())
        let tool = root.appending(component: "tool")
        try write(Data(), to: tool)
        expectNoDifference(try Installation.containing(tool)?.url, nil)
    }
}
