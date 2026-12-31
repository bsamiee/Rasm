internal import AccessibilityControl
internal import CustomDump
internal import Processes
internal import Testing

@testable internal import Automation

// --- [TESTS] ---------------------------------------------------------------------------

struct ActionConfirmationTests {
    @Test(arguments: [true, false]) func aFieldChangedOnlyWhereBothReadingsStateItDifferently(ignoringSelection: Bool) async {
        await AccessibilityClient.withClient { client in
            func reading(of field: Int32 = .max, value: AttributeScalar? = nil, characters: Int = 4, selection: Range<Int> = 0..<0) -> ActionStep.Delivery<ContinuousClock>.TextState {
                let element = Element(element: ProcessRequests(pid: field).application, client: client, process: ProcessInstance(pid: 42, started: 100))
                return .init(element: element, value: value, characters: characters, selection: selection)
            }
            let before = reading()
            let after = [reading(characters: 5), reading(selection: 1..<1), reading(value: .text("Save")), reading(of: .max - 1, characters: 5)]
            expectNoDifference(after.map { $0.change(from: before, ignoringSelection: ignoringSelection) }, [.value, ignoringSelection ? nil : .selection, nil, nil])
            let replaced = reading(value: .text("Save"), selection: 1..<1)
            expectNoDifference(replaced.change(from: reading(value: .text("Open")), ignoringSelection: ignoringSelection), .value)
        }
    }
}
