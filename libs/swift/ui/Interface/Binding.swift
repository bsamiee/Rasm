public import Foundation
internal import Logging
public import SwiftUI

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
