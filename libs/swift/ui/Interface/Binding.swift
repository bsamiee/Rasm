public import CasePathsCore
public import Foundation
internal import Logging
public import SwiftUI

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Binding {
    public subscript<Member>(case path: CaseKeyPath<Value, Member>) -> Binding<Member>? where Value: CasePathable {
        wrappedValue[case: path].map { last in self[dynamicMember: \.[case: path, last: Reference(last)]] }
    }

    public subscript<Enum: CasePathable, Member>(case path: CaseKeyPath<Enum, Member>) -> Binding<Member?> where Value == Enum? { self[dynamicMember: \.[payload: path]] }
    public subscript<Enum: CasePathable>(case path: CaseKeyPath<Enum, Void>) -> Binding<Bool> where Value == Enum? { self[dynamicMember: \.[holds: path]] }
}

extension CasePathable {
    fileprivate subscript<Member>(case path: CaseKeyPath<Self, Member>, last last: Reference<Member>) -> Member {
        get { self[case: path] ?? last.value }
        set { self[case: path] = newValue }
    }
}

extension Optional where Wrapped: CasePathable {
    fileprivate subscript<Member>(payload path: CaseKeyPath<Wrapped, Member>) -> Member? {
        get { self?[case: path] }
        set { self = self?.is(path) == true ? newValue.map { path($0) } : self }
    }

    fileprivate subscript(holds path: CaseKeyPath<Wrapped, Void>) -> Bool {
        get { self?.is(path) == true }
        set { self = !newValue && self[holds: path] ? nil : self }
    }
}

extension Binding where Value: FixedWidthInteger { public var real: Binding<Double> { self[dynamicMember: \.real] } }

extension Binding where Value: BinaryFloatingPoint { public var real: Binding<Double> { self[dynamicMember: \.real] } }

extension BinaryFloatingPoint {
    fileprivate var real: Double {
        get { Double(self) }
        set {
            let number = Self(newValue)
            self = number.isFinite ? number : self
        }
    }
}

extension FixedWidthInteger {
    fileprivate var real: Double {
        get { Double(self) }
        set {
            let rounded = newValue.rounded()
            self = Self(exactly: rounded) ?? (rounded.isNaN ? self : rounded < 0 ? .min : .max)
        }
    }
}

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
            set: { model, transaction in
                switch Result(catching: { try JSONEncoder().encode(model) }) {
                case .success(let data): self.transaction(transaction).wrappedValue = data
                case .failure(let error): logger.warning("Failed to store a value", metadata: ["type": "\(Model.self)", "error": "\(error)"])
                }
            })
    }
}

extension NSObjectProtocol {
    @MainActor package func assign<Value: Equatable>(_ value: Value?, to field: ReferenceWritableKeyPath<Self, Value>) {
        switch value {
        case let value? where self[keyPath: field] != value: self[keyPath: field] = value
        case .some, nil: ()
        }
    }
}

extension Binding where Value: Equatable {
    @MainActor package func commit(_ value: Value) {
        switch value {
        case wrappedValue: ()
        default: wrappedValue = value
        }
    }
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
