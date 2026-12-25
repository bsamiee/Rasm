internal import CasePathsCore
internal import CustomDump
internal import Foundation
internal import Testing

@testable internal import Hosting

// --- [TESTS] ---------------------------------------------------------------------------

struct LaunchdServiceTests {
    @Test func refusesALoginItemThatIsGoneAtTheNextLogin() {
        let bundle = URL(filePath: "/private/var/folders/x/AppTranslocation/4F1C/d/Editor.app", directoryHint: .isDirectory)
        let error = #expect(throws: HostingError.self) { try LaunchdService.requirePermanentPlace(of: bundle) }
        expectNoDifference(error?[case: \.temporaryPlace], bundle)
    }

    @Test func acceptsALoginItemOfAFolderThatIsWritten() { #expect(throws: Never.self) { try LaunchdService.requirePermanentPlace(of: .temporaryDirectory) } }
}
