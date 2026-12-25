public import CasePathsCore
public import Foundation
internal import Logging
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

private final class LastValue<Member>: Hashable {
    let value: Member

    init(_ value: Member) { self.value = value }

    static func == (lhs: LastValue, rhs: LastValue) -> Bool { lhs === rhs }

    func hash(into hasher: inout Hasher) { hasher.combine(ObjectIdentifier(self)) }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Binding where Value: Equatable { @MainActor func commit(_ value: Value) { (value != wrappedValue ? self : nil)?.wrappedValue = value } }

extension Binding where Value == Data? {
    public func decoded<Model: Codable & Sendable>(or standard: Model) -> Binding<Model> {
        let logger = Logger(label: "Interface.Binding")
        return Binding<Model>(
            get: {
                switch wrappedValue.map({ data in Result { try JSONDecoder().decode(Model.self, from: data) } }) {
                case .success(let model)?: return model
                case .failure(let error)?:
                    logger.debug("Ignored stored data that does not decode", metadata: ["type": "\(Model.self)", "error": "\(error)"])
                    return standard
                case nil: return standard
                }
            },
            set: { model in
                switch Result(catching: { try JSONEncoder().encode(model) }) {
                case .success(let data): wrappedValue = data
                case .failure(let error): logger.warning("Failed to store a value", metadata: ["type": "\(Model.self)", "error": "\(error)"])
                }
            })
    }
}

extension Binding {
    public subscript<Member>(case path: CaseKeyPath<Value, Member>) -> Binding<Member>? where Value: CasePathable {
        wrappedValue[case: path].map { last in self[dynamicMember: \.[case: path, last: LastValue(last)]] }
    }

    public subscript<Enum: CasePathable, Member>(case path: CaseKeyPath<Enum, Member>) -> Binding<Member?> where Value == Enum? { self[dynamicMember: \.[payload: path]] }

    public subscript<Enum: CasePathable>(case path: CaseKeyPath<Enum, Void>) -> Binding<Bool> where Value == Enum? { self[dynamicMember: \.[holds: path]] }
}

extension Optional where Wrapped: Hashable {
    public subscript(default fallback: Wrapped) -> Wrapped {
        get { self ?? fallback }
        set { self = newValue }
    }

    public subscript(omitting empty: Wrapped) -> Wrapped {
        get { self ?? empty }
        set { self = newValue == empty ? nil : newValue }
    }

    public subscript(equals member: Wrapped) -> Bool {
        get { self == member }
        set { self = newValue ? member : self == member ? nil : self }
    }
}

extension Set {
    public subscript(contains member: Element) -> Bool {
        get { contains(member) }
        set { formSymmetricDifference(contains(member) == newValue ? [] : [member]) }
    }
}

extension ClosedRange {
    public var start: Bound {
        get { lowerBound }
        set { self = newValue...Swift.max(newValue, upperBound) }
    }

    public var end: Bound {
        get { upperBound }
        set { self = Swift.min(newValue, lowerBound)...newValue }
    }
}

extension Comparable where Self: Hashable {
    public subscript(within limits: ClosedRange<Self>) -> Self {
        get { min(max(self, limits.lowerBound), limits.upperBound) }
        set { self = min(max(newValue, limits.lowerBound), limits.upperBound) }
    }
}

extension CasePathable {
    fileprivate subscript<Member>(case path: CaseKeyPath<Self, Member>, last last: LastValue<Member>) -> Member {
        get { self[case: path] ?? last.value }
        set { self = self[case: path] == nil ? self : path(newValue) }
    }
}

extension Optional where Wrapped: CasePathable {
    fileprivate subscript<Member>(payload path: CaseKeyPath<Wrapped, Member>) -> Member? {
        get { self?[case: path] }
        set { self = self?[case: path] == nil ? self : newValue.map { path($0) } }
    }

    fileprivate subscript(holds path: CaseKeyPath<Wrapped, Void>) -> Bool {
        get { self?[case: path] != nil }
        set { self = newValue || self?[case: path] == nil ? self : nil }
    }
}
