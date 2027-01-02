internal import Algorithms
public import CasePathsCore
public import Foundation
internal import Logging
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

final class Reference<Value>: Hashable {
    let value: Value

    init(_ value: Value) { self.value = value }

    static func == (lhs: Reference, rhs: Reference) -> Bool { lhs === rhs }
    func hash(into hasher: inout Hasher) { hasher.combine(ObjectIdentifier(self)) }
}

extension Reference: Sendable where Value: Sendable {}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Binding {
    public subscript<Wrapped: Hashable>(omitting empty: Wrapped) -> Binding<Wrapped> where Value == Wrapped? { self[dynamicMember: \.[omitting: empty]] }

    public subscript<Member>(case paths: KeyPath<Value.AllCasePaths, AnyCasePath<Value, Member>>...) -> Binding<Member>? where Value: CasePathable {
        let value = wrappedValue
        return paths.firstNonNil { path in value[dynamicMember: path].map { last in self[dynamicMember: \.[case: path, last: Reference(last)]] } }
    }

    public subscript<Enum: CasePathable, Member>(case path: KeyPath<Enum.AllCasePaths, AnyCasePath<Enum, Member>>) -> Binding<Member?> where Value == Enum? { self[dynamicMember: \.[payload: path]] }
    public subscript<Enum: CasePathable>(case path: KeyPath<Enum.AllCasePaths, AnyCasePath<Enum, Void>>) -> Binding<Bool> where Value == Enum? { self[dynamicMember: \.[holds: path]] }
}

extension Optional where Wrapped: RawRepresentable {
    public var rawValue: Wrapped.RawValue? {
        get { self?.rawValue }
        set { self = newValue.flatMap(Wrapped.init(rawValue:)) }
    }
}

extension CasePathable {
    subscript<Member>(case path: KeyPath<Self.AllCasePaths, AnyCasePath<Self, Member>>, last last: Reference<Member>) -> Member {
        get { self[dynamicMember: path] ?? last.value }
        set {
            let projection: CaseKeyPath<Self, Member> = \.[dynamicMember: path]
            self[case: projection] = newValue
        }
    }
}

extension Optional where Wrapped: CasePathable {
    fileprivate subscript<Member>(payload path: KeyPath<Wrapped.AllCasePaths, AnyCasePath<Wrapped, Member>>) -> Member? {
        get { self?[dynamicMember: path] }
        set { self = self[payload: path] == nil ? self : newValue.map { Wrapped.allCasePaths[keyPath: path].embed($0) } }
    }

    fileprivate subscript(holds path: KeyPath<Wrapped.AllCasePaths, AnyCasePath<Wrapped, Void>>) -> Bool {
        get { self[payload: path] != nil }
        set { self = !newValue && self[holds: path] ? nil : self }
    }
}

extension Binding {
    public func element(id: Value.Element.ID) -> Binding<Value.Element>? where Value: MutableCollection, Value.Element: Identifiable {
        wrappedValue.first { $0.id == id }.map { last in self[dynamicMember: \.[element: Reference(last)]] }
    }

    public func element<Element: Identifiable>(id: Element.ID, children path: WritableKeyPath<Element, [Element]?>) -> Binding<Element>? where Value == [Element], Element.ID: Sendable {
        let outline = Outline(wrappedValue) { $0[keyPath: path] }
        return outline.isComplete ? outline[id].map { row in self[dynamicMember: \.[element: Reference(row.item), in: path]] } : nil
    }
}

extension MutableCollection where Element: Identifiable {
    fileprivate subscript(element last: Reference<Element>) -> Element {
        get { first { $0.id == last.value.id } ?? last.value }
        set {
            let matches = indices.drop { self[$0].id != last.value.id }
            matches.prefix(1).filter { self[$0].id == newValue.id }.forEach { self[$0] = newValue }
        }
    }
}

extension Array where Element: Identifiable, Element.ID: Sendable {
    fileprivate subscript(element last: Reference<Element>, in path: WritableKeyPath<Element, Self?>) -> Element {
        get { Outline(self) { $0[keyPath: path] }[last.value.id]?.item ?? last.value }
        set {
            let outline = Outline(self) { $0[keyPath: path] }
            self = outline.isComplete && newValue.id == last.value.id && outline[newValue.id] != nil ? replacing(newValue.id, with: [newValue], children: path) : self
        }
    }
}

extension Binding {
    public func isPresent<Wrapped>(or initial: Wrapped) -> Binding<Bool> where Value == Wrapped? { self[dynamicMember: \.[present: Reference(initial)]] }

    public func units(of unit: Duration) -> Binding<Double> where Value == Duration { self[dynamicMember: \.[units: unit]] }
}

extension Optional {
    fileprivate subscript(present initial: Reference<Wrapped>) -> Bool {
        get { self != nil }
        set { self = newValue ? self ?? initial.value : nil }
    }
}

extension Duration {
    public subscript(units unit: Duration) -> Double {
        get { unit > .zero ? self / unit : 0 }
        set {
            let count = Int128(exactly: (Double(unit.attoseconds) * newValue).rounded())
            self = unit > .zero ? count.map { Duration(attoseconds: $0) } ?? self : self
        }
    }
}

extension BinaryFloatingPoint {
    public var real: Double {
        get { Double(self) }
        set {
            let number = Self(newValue)
            self = number.isFinite ? number : self
        }
    }
}

extension FixedWidthInteger {
    public var real: Double {
        get { Double(self) }
        set {
            let rounded = newValue.rounded()
            self = Self(exactly: rounded) ?? (rounded.isNaN ? self : rounded < 0 ? .min : .max)
        }
    }
}

extension Binding where Value == Data? {
    public func decoded<Model: Codable & Sendable>(or standard: Model, decoder: JSONDecoder = .init(), encoder: JSONEncoder = .init()) -> Binding<Model> {
        let logger = Logger(label: String(reflecting: Binding<Model>.self))
        return Binding<Model>(
            get: {
                switch wrappedValue.map({ data in Result { try decoder.decode(Model.self, from: data) } }) {
                case .success(let model)?: return model
                case .failure(let error)?:
                    logger.debug("Ignored stored data that does not decode", metadata: ["type": "\(Model.self)", "error": "\(error)"])
                    return standard
                case nil: return standard
                }
            },
            set: { model, transaction in
                switch Result(catching: { try encoder.encode(model) }) {
                case .success(let data): self.transaction(transaction).wrappedValue = data
                case .failure(let error): logger.warning("Failed to store a value", metadata: ["type": "\(Model.self)", "error": "\(error)"])
                }
            })
    }
}

extension NSObjectProtocol {
    @MainActor @discardableResult package func assign<Value: Equatable>(_ value: Value?, to field: ReferenceWritableKeyPath<Self, Value>) -> Value? {
        switch value {
        case let value? where self[keyPath: field] != value: return exchange(&self[keyPath: field], with: value)
        case .some, nil: return nil
        }
    }
}

extension Binding where Value: Equatable { @MainActor @discardableResult package func commit(_ value: Value) -> Value? { wrappedValue == value ? nil : exchange(&wrappedValue, with: value) } }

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

extension SetAlgebra where Element: Hashable {
    public subscript(contains member: Element) -> Bool {
        get { contains(member) }
        set {
            let singleton = Self(CollectionOfOne(member))
            self = newValue ? union(singleton) : subtracting(singleton)
        }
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
