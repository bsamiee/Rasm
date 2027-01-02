internal import CustomDump
internal import SwiftUI
internal import Tagged
internal import Testing

@testable internal import Interface

// --- [TESTS] ---------------------------------------------------------------------------

@MainActor struct WorkbenchPaneTests {
    private enum SaveError: Error { case full }

    private func closing(_ panel: WorkbenchPaneDescriptor, answer: WorkbenchPaneDescriptor.CloseAnswer? = nil) async -> (closes: Bool, offered: [WorkbenchPaneDescriptor.CloseAnswer]?, reports: Int) {
        var offered: [WorkbenchPaneDescriptor.CloseAnswer]?
        var reports = 0
        let closes = await WorkbenchPaneDescriptor.permitsClose(
            { panel },
            ask: { question in
                offered = question.answers.map(\.value)
                return answer
            },
            report: { error in
                #expect(error as? SaveError == .full)
                reports += 1
            })
        return (closes, offered, reports)
    }

    @Test(arguments: [(.save, true, 1), (.discard, true, 0), (.cancel, false, 0), (nil, false, 0)] as [(WorkbenchPaneDescriptor.CloseAnswer?, Bool, Int)])
    func aPanelWithUnsavedChangesStaysUntilAPersonLetsItGo(answer: WorkbenchPaneDescriptor.CloseAnswer?, closes: Bool, saves: Int) async {
        var saved = 0
        let closing = await closing(WorkbenchPaneDescriptor(title: "Draft", isDirty: true, save: { saved += 1 }), answer: answer)
        #expect(closing.closes == closes)
        #expect(saved == saves)
        #expect(closing.reports == 0)
        expectNoDifference(closing.offered, [.save, .discard, .cancel])
    }

    @Test(arguments: [(false, 1), (true, 0)]) func aFailedSaveKeepsThePanelAndSaysWhy(cancelled: Bool, reports: Int) async {
        let failure: any Error = cancelled ? CancellationError() : SaveError.full
        let closing = await closing(WorkbenchPaneDescriptor(title: "Draft", isDirty: true, save: { throw failure }), answer: .save)
        #expect(!closing.closes)
        #expect(closing.reports == reports)
    }

    @Test func aPanelAsksOnlyWhatItCanDo() async {
        #expect(await closing(WorkbenchPaneDescriptor(title: "Draft", isDirty: true)).offered == [.discard, .cancel])
        #expect(await closing(WorkbenchPaneDescriptor(title: "Log", closePrompt: "Stop the run?")).offered == [.discard, .cancel])
        #expect(await closing(WorkbenchPaneDescriptor(title: "Log")) == (true, nil, 0))
        #expect(await closing(WorkbenchPaneDescriptor(title: "Log", isDirty: true, isPinned: true)) == (false, nil, 0))
    }

    @Test(arguments: [true, false], [true, false]) func itsOwnerHasTheLastWord(allows: Bool, dirty: Bool) async {
        let result = await closing(WorkbenchPaneDescriptor(title: "Draft", isDirty: dirty, shouldClose: { allows }), answer: .discard)
        #expect(result.closes == allows)
        #expect(result.offered == (dirty ? [.discard, .cancel] : nil))
    }

    @Test func changesMadeWhileItsOwnerDecidesAreAskedAbout() async {
        var (isDirty, asked) = (false, 0)
        let edit = { @MainActor in
            isDirty = true
            return true
        }
        let closes = await WorkbenchPaneDescriptor.permitsClose(
            { WorkbenchPaneDescriptor(title: "Draft", isDirty: isDirty, shouldClose: edit) },
            ask: { _ in
                asked += 1
                return .cancel
            }, report: { _ in })
        #expect((closes, asked) == (false, 1))
    }

    @Test func aProductNamesTheCommandsOfItsWorkbenchAndTheirShortcuts() {
        let configuration = WorkbenchConfiguration(commandNamespace: "editor", shortcuts: [.newTab: [.key("n")]])
        let newTab = configuration.command(.newTab, in: ControlSymbols(), action: nil)
        #expect(newTab.id == "editor.newTab")
        #expect(newTab.shortcuts == [.key("n")])
        #expect(configuration.command(.closeTab, in: ControlSymbols(), action: nil).shortcuts.isEmpty)
    }
}
