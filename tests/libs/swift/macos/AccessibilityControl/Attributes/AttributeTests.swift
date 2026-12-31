internal import AppKit
@unsafe @preconcurrency internal import ApplicationServices.HIServices
@unsafe @preconcurrency internal import CoreFoundation
internal import CoreGraphics
internal import CustomDump
internal import Foundation
internal import Processes
internal import TestSupport
internal import Testing

@testable internal import AccessibilityControl

// --- [TESTS] ---------------------------------------------------------------------------

struct AttributeTests {
    @Test func nativeValuesPreserveNumericKindsAndRejectNonfiniteComponents() throws {
        let numbers = [NSNumber(value: false), NSNumber(value: 0), NSNumber(value: 0.5), NSNumber(value: Int.max), NSNumber(value: UInt.max)]
        expectNoDifference(numbers.map(AttributeValue.decode), [.bool(value: false), .integer(value: 0), .real(value: 0.5), .integer(value: Int.max), .unsigned(value: .init(UInt.max))])
        let invalid: [CFTypeRef] = [
            Double.nan as NSNumber, Float.infinity as NSNumber, try #require(AXValue.encode(CGPoint(x: CGFloat.infinity, y: 4))), try #require(AXValue.encode(CGSize(width: 10, height: CGFloat.nan))),
            try #require(AXValue.encode(CGRect.null))
        ]
        expectNoDifference(invalid.map(AttributeValue.observe), Array(repeating: .malformed, count: invalid.count))
        let zero = try #require(AXValue.encode(CGRect.zero))
        expectNoDifference(AttributeValue.decode(zero), .rect(value: .zero))
    }

    @Test(arguments: [(kCFNotFound, 0), (NSNotFound, 0), (0, -1), (NSNotFound - 1, 1), (Int.max - 1, 2)]) func anInvalidRangeCannotSilentlyShortenACollectionParameter(
        location: Int, length: Int
    ) async throws {
        let client = AccessibilityClient(clock: HeldClock.stopped, calls: .synthetic())
        defer { await client.finish() }
        let boxed = try #require(AXValue.encode(CFRange(location: location, length: length)))
        expectNoDifference(AttributeValue.observe(boxed), .malformed)
        let parameter = AttributeValue<AXElementHandle>.list(values: [.range(location: 0, length: 0), .range(location: location, length: length)])
        #expect(parameter.accessibility == nil)
        #expect(throws: AccessibilityError.malformed) { try Element.Names().selectedTextRanges.value(parameter, in: client) }
    }

    @Test func aBatchKeepsTheOutcomeOfEverySlot() throws {
        let names: [NSAccessibility.Attribute] = [.title, .value, .subrole, .role, .title, .size, .position]
        let refusal = try #require(AXValue.encode(AXError.attributeUnsupported))
        let malformed = try #require(AXValue.encode(CGPoint(x: CGFloat.nan, y: 0)))
        let size = CGSize(width: 640, height: 480)
        let boxed = try #require(AXValue.encode(size))
        let entries: [AnyObject] = ["First" as NSString, kCFNull, refusal, malformed, "Second" as NSString, boxed]
        let raw = entries as CFArray
        let reply = try AXUIElement.Attributes(answer: .success, names: names, entries: raw.objects).answered()
        expectNoDifference(reply.fields.map(\.name), names)
        expectNoDifference(
            reply.fields.map(\.observation), [.value(.text(value: "First")), .null, .refused(.attributeUnsupported), .malformed, .value(.text(value: "Second")), .value(.size(value: size)), .missing])
        expectNoDifference(try reply.value(.title), .text(value: "First"))
        #expect(throws: AccessibilityError.missing) { try reply.value(.position) }
        #expect(reply.values.frame == nil)
        let surplus = AXUIElement.Attributes(answer: .success, names: [.title, .value], entries: raw.objects)
        expectNoDifference(surplus.fields.map(\.observation), [.malformed, .malformed])
        #expect(throws: AccessibilityError.malformed) { try surplus.answered() }
        let empty = AXUIElement.Attributes(answer: .success, names: [.title], entries: ([] as CFArray).objects)
        expectNoDifference(try empty.answered().fields.map(\.observation), [.missing])
        #expect(throws: AccessibilityError.missing) { try AXUIElement.Attributes(answer: .success, names: [.title], entries: nil).answered() }
    }

    @Test func aReferenceThatCannotBeBoundIsNamedByItsPlace() {
        let fields: [String: AttributeValue<Int>] = ["a": .integer(value: 1), "b": .bool(value: true), "c": .text(value: "Draft"), "d": .element(id: 7), "e": .element(id: 8)]
        let bound = AttributeObservation<Int>.value(.record(fields: fields)).binding { reference -> Result<String, AccessibilityError>? in reference == 7 ? .failure(.notOpen) : .success("bound") }
        expectNoDifference(bound.observation, .value(.record(fields: ["a": .integer(value: 1), "b": .bool(value: true), "c": .text(value: "Draft"), "d": .unresolved, "e": .element(id: "bound")])))
        expectNoDifference(bound.failures, [3: .notOpen])
    }

    @Test func aTypedSelectionKeepsInsertionPointsAndRejectsOtherBoxedTypes() async throws {
        let client = AccessibilityClient(clock: HeldClock.stopped, calls: .synthetic())
        defer { await client.finish() }
        let selected = Element.Names().selectedTextRanges
        let caret = try #require(AXValue.encode(CFRange(location: 4, length: 0)))
        let span = try #require(AXValue.encode(CFRange(location: 8, length: 3)))
        let size = try #require(AXValue.encode(CGSize(width: 4, height: 0)))
        let valid = try #require(AttributeValue.decode([caret, span] as CFArray))
        let mixed = try #require(AttributeValue.decode([caret, size, span] as CFArray))
        expectNoDifference(try selected.value(valid, in: client), [4..<4, 8..<11])
        #expect(throws: AccessibilityError.malformed) { try selected.value(mixed, in: client) }
    }

    @Test(
        arguments: [
            (.value(.text(value: NSAccessibility.Subrole.secureTextField.rawValue)), .missing, .success(true)),
            (.value(.text(value: NSAccessibility.Subrole.searchField.rawValue)), .value(.bool(value: true)), .success(true)), (.refused(.noValue), .value(.bool(value: true)), .success(true)),
            (.refused(.noValue), .value(.bool(value: false)), .success(false)), (.refused(.noValue), .refused(.attributeUnsupported), .success(false)),
            (.refused(.noValue), .value(.text(value: "false")), .failure(.malformed)), (.refused(.noValue), .missing, .failure(.missing)), (.refused(.noValue), .unanswered, .failure(.unanswered)),
            (.refused(.noValue), .null, .failure(.null)), (.unanswered, .missing, .failure(.unanswered)), (.null, .missing, .failure(.null)),
            (.refused(.invalidUIElement), .missing, .failure(.notOpen))
        ] as [(AttributeObservation<AXElementHandle>, AttributeObservation<AXElementHandle>, Result<Bool, AccessibilityError>)]) func fieldProtectionRequiresAUsableAnswer(
            subrole: AttributeObservation<AXElementHandle>, flag: AttributeObservation<AXElementHandle>, expected: Result<Bool, AccessibilityError>
        )
    {
        let read = AXUIElement.Attributes(answer: .success, fields: [.init(name: .subrole, observation: subrole), .init(name: .containsProtectedContent, observation: flag)])
        expectNoDifference(Result(catching: read.isProtected), expected)
    }

    @Test func aNotificationBindsItsSenderTargetAndNestedReferencesToOneClient() async throws {
        let process = ProcessInstance(pid: 501, started: 100)
        let client = AccessibilityClient(clock: HeldClock.stopped, calls: .synthetic(process))
        defer { await client.finish() }
        let application = try client.application(process)
        let target = client.systemWide
        let field = NSAccessibility.NotificationUserInfoKey.remoteApplicationElements
        let receipt = NSAccessibility.NotificationUserInfoKey.eventSourceUserData
        let number = (1 << (Double.significandBitCount + 1)) + 1
        let members: [Any] = [application.rawValue, ["SectionObject": target.rawValue]]
        let info: [String: Any] = [field.rawValue: members, receipt.rawValue: number]
        let raw = ElementNotification<AXElementHandle>(
            application.rawValue, name: NSAccessibility.Notification.eventProcessed.rawValue as CFString, info: info as CFDictionary, target: target.rawValue)
        let event = try raw.delivered(to: target)
        expectNoDifference(try event.element, application)
        expectNoDifference(event.target, target)
        expectNoDifference(event.fields[receipt], .integer(value: number))
        expectNoDifference(event.elements(field), [application, target])
        let value = try #require(event.fields[field])
        expectNoDifference(value.elements, [application])
        let handles = [application: 11]
        expectNoDifference(value.compactMap { handles[$0] }, .list(values: [.element(id: 11), .record(fields: ["SectionObject": .malformed])]))
    }

    @Test(
        arguments: [
            ("Name:Mark as Read\nTarget:0x600\nSelector:(null)", "Mark as Read"), ("Name:\nTarget:0x600\nSelector:open:", ""), (NSAccessibility.Action.press.rawValue, nil), ("Name:Mark as Read", nil),
            ("Name:Two\nLines\nTarget:0x600\nSelector:open:", nil)
        ] as [(String, String?)]) func aCustomActionIsNamedByItsOwnText(text: String, expected: String?)
    { expectNoDifference(NSAccessibility.Action(rawValue: text).customName, expected) }
}
