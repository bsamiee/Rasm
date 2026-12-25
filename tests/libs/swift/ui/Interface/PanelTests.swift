internal import CustomDump
internal import SwiftUI
internal import Testing

@testable internal import Interface

// --- [TESTS] ---------------------------------------------------------------------------

struct PanelTests {
    private enum SaveError: Error { case full }

    @MainActor private func closing(_ panel: PanelDescriptor, answer: PanelDescriptor.CloseAnswer? = nil) async -> (closes: Bool, offered: [PanelDescriptor.CloseAnswer]?, reports: Int) {
        var offered: [PanelDescriptor.CloseAnswer]?
        var reports = 0
        let closes = await panel.permitsClose { question in
            offered = question.answers.map(\.value)
            return answer
        } report: { _ in
            reports += 1
        }
        return (closes, offered, reports)
    }

    @MainActor @Test(arguments: [(.save, true, 1), (.discard, true, 0), (.cancel, false, 0), (nil, false, 0)] as [(PanelDescriptor.CloseAnswer?, Bool, Int)])
    func aPanelWithUnsavedChangesStaysUntilAPersonLetsItGo(answer: PanelDescriptor.CloseAnswer?, closes: Bool, saves: Int) async {
        var saved = 0
        let closing = await closing(PanelDescriptor(title: "Draft", isDirty: true, save: { saved += 1 }), answer: answer)
        #expect(closing.closes == closes)
        #expect(saved == saves)
        expectNoDifference(closing.offered, [.save, .discard, .cancel])
    }

    @MainActor @Test(arguments: [(SaveError.full, 1), (CancellationError(), 0)] as [(any Error, Int)]) func aFailedSaveKeepsThePanelAndSaysWhy(failure: any Error, reports: Int) async {
        let closing = await closing(PanelDescriptor(title: "Draft", isDirty: true, save: { throw failure }), answer: .save)
        #expect(!closing.closes)
        #expect(closing.reports == reports)
    }

    @MainActor @Test func aPanelAsksOnlyWhatItCanDo() async {
        #expect(await closing(PanelDescriptor(title: "Draft", isDirty: true)).offered == [.discard, .cancel])
        #expect(await closing(PanelDescriptor(title: "Log", closePrompt: "Stop the run?")).offered == [.discard, .cancel])
        #expect(await closing(PanelDescriptor(title: "Log")) == (true, nil, 0))
        #expect(await closing(PanelDescriptor(title: "Log", isDirty: true, isPinned: true)) == (false, nil, 0))
    }

    @MainActor @Test(arguments: [true, false]) func itsOwnerHasTheLastWord(allows: Bool) async {
        #expect(await closing(PanelDescriptor(title: "Draft", isDirty: true, shouldClose: { allows }), answer: .discard).closes == allows)
        #expect(await closing(PanelDescriptor(title: "Draft", shouldClose: { allows })).closes == allows)
    }
}
