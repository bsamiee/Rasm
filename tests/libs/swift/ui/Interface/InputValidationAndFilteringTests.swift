internal import AppKit
internal import Clocks
internal import CustomDump
internal import Foundation
internal import Interaction
internal import Interface
internal import SnapshotTestSupport
internal import SnapshotTesting
internal import SwiftUI
internal import TestSupport
internal import Testing

// --- [MODELS] --------------------------------------------------------------------------

private enum FormField: Hashable, Sendable {
    case name
    case age
}

private enum RecordField: String, Codable, Hashable, Sendable {
    case title
    case score
    case created
    case status
    case tags
    case archived
}

private struct SampleRecord: Sendable {
    let title: String
    let score: Double
    let created: Date
    let status: String
    let tags: Set<String>
    let archived: Bool
}

// --- [OPERATIONS] ----------------------------------------------------------------------

@Suite
struct InputValidationAndFilteringTests {
    @Test
    func fieldValidationMergingAndRuleCombinatorsFollowPrecedence() {
        let warn = FieldValidation.warning(Text(verbatim: "Weak"))
        let fail = FieldValidation.invalid(Text(verbatim: "Required"))

        expectNoDifference(FieldValidation.valid.merging(with: .valid), .valid)
        expectNoDifference(FieldValidation.valid.merging(with: warn), warn)
        expectNoDifference(warn.merging(with: fail), fail)
        expectNoDifference(fail.merging(with: warn), fail)
        #expect(fail.isInvalid)
        #expect(warn.isWarning)

        let combined = FieldRule<String>.nonEmpty() && FieldRule<String>.length(in: 3...8)
        let either = FieldRule<String>.length(in: 2...2) || FieldRule<String>.length(in: 5...6)
        let pulled = FieldRule<Int>.range(18...99).pullback(\String.count)

        #expect(combined.evaluate("   ").isInvalid)
        #expect(combined.evaluate("ab").isInvalid)
        expectNoDifference(combined.evaluate("hello"), .valid)
        expectNoDifference(either.evaluate("ok"), .valid)
        #expect(!either.evaluate("three").isInvalid)
        #expect(either.evaluate("four").isInvalid)
        #expect(pulled.evaluate("short").isInvalid)
        expectNoDifference(pulled.evaluate(String(repeating: "a", count: 20)), .valid)
    }

    @MainActor
    @Test
    func formControllerTracksTriggersDirtyTouchSubmitAndEditableFieldCommits() async {
        @MainActor
        final class Draft {
            var name = ""
            var age = 12
        }

        let draft = Draft()
        let controller = FormController<FormField>(trigger: .onBlur)
        controller.register(.name) { FieldRule<String>.nonEmpty().evaluate(draft.name) }
        controller.register(.age) { FieldRule<Int>.range(18...120).evaluate(draft.age) }

        #expect(!controller.isValid)
        #expect(!controller.canSubmit)
        expectNoDifference(controller.firstInvalidField, .name)
        expectNoDifference(controller.invalidFields, [.name, .age])
        expectNoDifference(controller.visibleValidation(for: .name), .valid)

        controller.touch(.name)
        #expect(controller.visibleValidation(for: .name).isInvalid)

        var submitCalls = 0
        let rejectedSubmit = await controller.submit {
            submitCalls += 1
        }
        #expect(!rejectedSubmit)
        expectNoDifference(submitCalls, 0)
        #expect(controller.hasSubmitted)
        #expect(controller.visibleValidation(for: .age).isInvalid)

        let editable = controller.editableField(
            id: .age,
            read: { _ in draft.age },
            rule: FieldRule<Int>.range(18...120),
            commit: { _, _, proposed, _ in
                draft.age = proposed
                return proposed
            },
        )
        draft.age = 20
        _ = controller.validate(.age)
        let rejectedCommit = editable.commit(10, replacing: 20)
        expectNoDifference(rejectedCommit, 20)
        expectNoDifference(draft.age, 20)
        #expect(controller.isDirty)
        #expect(controller.state(for: .age).validation.isInvalid)

        draft.name = "Ada"
        _ = editable.commit(34, replacing: 20)
        expectNoDifference(draft.age, 34)
        #expect(controller.validateAll())

        let acceptedSubmit = await controller.submit {
            submitCalls += 1
            controller.reset()
            #expect(controller.isSubmitting)
            let overlappingSubmit = await controller.submit {
                submitCalls += 1
            }
            #expect(!overlappingSubmit)
        }
        #expect(acceptedSubmit)
        expectNoDifference(submitCalls, 1)

        controller.reset()
        #expect(!controller.hasSubmitted)
        #expect(!controller.isDirty)
    }

    @Test
    func oneTimeCodeFormatNormalizesFiltersAndTruncates() {
        let digits = OneTimeCodeFormat()
        expectNoDifference(digits.normalized("12-34 5678"), "123456")
        expectNoDifference(digits.normalized("abc42xyz"), "42")

        let hexFormat = OneTimeCodeFormat(length: 4, allowed: CharacterSet(charactersIn: "0123456789ABCDEF"))
        expectNoDifference(hexFormat.normalized("A1-F9-CC"), "A1F9")
        expectNoDifference(OneTimeCodeFormat(length: 0).length, 1)
    }

    @MainActor
    @Test
    func secretClipboardWritesConcealedTypesAndExpiresWithTestClock() async {
        let pasteboard = NSPasteboard.withUniqueName()
        let clock = makeTestClock()
        let clipboard = SecretClipboard(clock: clock, pasteboard: pasteboard)
        let clipboardType = type(of: clipboard)

        let count = clipboard.copy("top-secret-token", ttl: .seconds(5))
        let storedTypes = pasteboard.types ?? []
        expectNoDifference(pasteboard.changeCount, count)
        expectNoDifference(pasteboard.string(forType: .string), "top-secret-token")
        #expect(storedTypes.contains(clipboardType.concealedType))
        #expect(storedTypes.contains(clipboardType.transientType))

        await clock.advance(by: .seconds(5))
        expectNoDifference(pasteboard.string(forType: .string), nil)

        _ = clipboard.copy("second-secret", ttl: .seconds(10))
        pasteboard.clearContents()
        pasteboard.setString("user-replacement", forType: .string)
        await clock.advance(by: .seconds(10))
        expectNoDifference(pasteboard.string(forType: .string), "user-replacement")
    }

    @MainActor
    @Test
    func filterQueryEvaluatesAllOperatorsConjunctionsCodableAndRendersFilterBar() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .testGMT
        calendar.locale = .testPOSIX
        let epoch = Date.testEpoch
        let nextDay = try #require(calendar.date(byAdding: .day, value: 1, to: epoch))
        let twoDaysLater = try #require(calendar.date(byAdding: .day, value: 2, to: epoch))

        let records = [
            SampleRecord(title: "Café Launch", score: 85, created: epoch, status: "open", tags: ["swift", "ui"], archived: false),
            SampleRecord(title: "Legacy Audit", score: 40, created: twoDaysLater, status: "closed", tags: ["docs"], archived: true),
        ]

        func readField(_ record: SampleRecord, _ field: RecordField) -> FilterValue? {
            switch field {
                case .title: .text(record.title)
                case .score: .number(record.score)
                case .created: .date(record.created)
                case .status: .choice(record.status)
                case .tags: .choices(record.tags)
                case .archived: .flag(record.archived)
            }
        }

        let query = FilterQuery<RecordField>(
            searchText: "cafe",
            conjunction: .all,
            criteria: [
                FilterCriterion(fieldID: .title, condition: .text(.startsWith, "CAFE")),
                FilterCriterion(fieldID: .score, condition: .numberRange(50...100)),
                FilterCriterion(fieldID: .created, condition: .dateRange(epoch...nextDay)),
                FilterCriterion(fieldID: .status, condition: .choice(.isAnyOf, ["open", "pending"])),
                FilterCriterion(fieldID: .tags, condition: .choice(.isNoneOf, ["deprecated"])),
                FilterCriterion(fieldID: .archived, condition: .flag(false)),
                FilterCriterion(fieldID: .score, condition: .number(.lessThan, 1), isEnabled: false),
            ],
        )

        let matched = records.filter { record in
            FilterEvaluator.matches(
                record,
                query: query,
                valueForField: readField,
                searchableText: \.title,
                calendar: calendar,
                locale: .testPOSIX,
            )
        }
        expectNoDifference(matched.count, 1)
        expectNoDifference(matched.first?.title, "Café Launch")

        var anyQuery = FilterQuery<RecordField>(
            conjunction: .any,
            criteria: [
                FilterCriterion(fieldID: .archived, condition: .flag(true)),
                FilterCriterion(fieldID: .score, condition: .number(.greaterThan, 80)),
            ],
        )
        let anyCount = records.count { record in
            FilterEvaluator.matches(record, query: anyQuery, valueForField: readField, calendar: calendar, locale: .testPOSIX)
        }
        expectNoDifference(anyCount, 2)

        let disabledOnly = FilterQuery<RecordField>(
            criteria: [FilterCriterion(fieldID: .archived, condition: .flag(true), isEnabled: false)]
        )
        #expect(!disabledOnly.isEmpty)
        #expect(disabledOnly.activeCriteria.isEmpty)
        let fuzzy = FilterQuery<RecordField>(searchText: "cflnch")
        let firstFuzzyMatch = FilterEvaluator.matches(records[0], query: fuzzy, valueForField: readField, searchableText: \.title, locale: .testPOSIX)
        let secondFuzzyMatch = FilterEvaluator.matches(records[1], query: fuzzy, valueForField: readField, searchableText: \.title, locale: .testPOSIX)
        #expect(firstFuzzyMatch)
        #expect(!secondFuzzyMatch)

        let encoded = try JSONEncoder().encode(query)
        let decoded = try JSONDecoder().decode(FilterQuery<RecordField>.self, from: encoded)
        expectNoDifference(decoded, query)

        let mismatched = FilterEvaluator.matches(.flag(true), condition: .number(.equal, 1), calendar: calendar, locale: .testPOSIX)
        #expect(!mismatched)

        let descriptors = [
            FilterFieldDescriptor<RecordField>(id: .title, title: "Title", kind: .text, systemImage: "textformat"),
            FilterFieldDescriptor<RecordField>(id: .archived, title: "Archived", kind: .flag, systemImage: "archivebox"),
        ]
        let binding = Binding(get: { anyQuery }, set: { updated in anyQuery = updated })
        let barView = FilterBar(query: binding, fields: descriptors)
        let rendered = ViewSnapshotEnvironment.deterministic.renderImage(of: barView, layout: .fixed(width: 480, height: 84))
        expectNoDifference(rendered.size, CGSize(width: 480, height: 84))
    }

    @Test
    func shortcutDisplayFormatterFormatsSwiftUIAndModifierFlags() {
        let shortcut = KeyboardShortcut("k", modifiers: [.command, .shift])
        let flags: NSEvent.ModifierFlags = [.control, .option, .command]
        let modifiers: EventModifiers = [.control, .option, .command]
        expectNoDifference(ShortcutDisplayFormatter.format(shortcut), "⇧⌘K")
        expectNoDifference(ShortcutDisplayFormatter.modifierPrefix(for: flags), "⌃⌥⌘")
        expectNoDifference(ShortcutDisplayFormatter.modifierPrefix(for: modifiers), "⌃⌥⌘")
    }
}
