internal import AccessibilityControl
internal import CustomDump
internal import Processes
internal import Testing

@testable internal import Automation

// --- [TESTS] ---------------------------------------------------------------------------

struct ActionConfirmationTests {
    private let client = AccessibilityClient()

    private func reading(of field: Int32 = 1, value: AttributeScalar? = nil, characters: Int, selection: Range<Int> = 0..<0) -> ActionStep.Delivery<ContinuousClock>.TextState {
        let element = Element(element: ProcessRequests(pid: field).application, client: client, process: ProcessInstance(pid: 42, started: 100), owner: nil)
        return .init(element: element, value: value, characters: characters, selection: selection)
    }

    @Test func aFieldChangedOnlyWhereBothReadingsStateItDifferently() {
        let before = reading(characters: 4)
        let after = [reading(characters: 5), reading(characters: 4, selection: 1..<1), reading(value: .text("ab"), characters: 4), reading(of: 2, characters: 5)]
        expectNoDifference(after.map { state in state.change(from: before, ignoringSelection: false) }, [.value, .selection, nil, nil])
        expectNoDifference(after.map { state in state.change(from: before, ignoringSelection: true) }, [.value, nil, nil, nil])
    }
}
