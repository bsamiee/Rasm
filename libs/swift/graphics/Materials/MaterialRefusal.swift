internal import Foundation
internal import MaterialsLayout
internal import OrderedCollections
public import Rendering

// --- [ERRORS] --------------------------------------------------------------------------

extension RenderingError {
    @unsafe init(_ status: material_status, _ error: material_error?) {
        let message = unsafe error.map { held in unsafe String(cString: held.message) } ?? ""
        let place = unsafe error.map { held in unsafe String(cString: held.place) } ?? ""
        let refusal: material_refusal = unsafe error?.refusal ?? .none
        let reason: Refusal.Reason? =
            switch (refusal, status) {
            case (.malformed, _): .malformed
            case (.absent, _): .absent
            case (.unknown, _): .unknown
            case (.unfit, _): .unfit
            case (.outside, _): unsafe error.map { held in unsafe Refusal.Reason.outside(held.least...max(held.least, held.most)) }
            case (.repeated, _): .repeated
            case (.circular, _): .circular
            case (.approved, _): .approved
            case (.none, .invalid): .invalid
            case (.none, .unsupported): .unsupported
            case (.none, .missing): .missing
            case (.none, _): nil
            }
        let failure = NSError(domain: "Materials", code: Int(status.rawValue), userInfo: message.isEmpty ? [:] : [NSLocalizedDescriptionKey: message])
        self =
            switch (status, reason) {
            case (.cancelled, _): .cancelled
            case (.stalled, _): .renderStalled(failure)
            case (_, let reason?): .refused(Refusal(reason, at: place.isEmpty ? nil : place, stating: message))
            case (_, nil): .renderFailed(failure)
            }
    }

    func named(_ title: String) -> Self {
        switch self {
        case .refused(let refusal) where !refusal.description.contains(title): .refused(Refusal(refusal.reason, at: refusal.place, stating: "\(title): \(refusal.description)"))
        case .unmet(let requirement): .refused(Refusal(.unfit, stating: "\(title): \(requirement)"))
        default: self
        }
    }

    func shown(at place: String?) -> Self {
        switch (self, place) {
        case (.refused(let refusal), let place?) where refusal.place == nil: .refused(Refusal(refusal.reason, at: place, stating: "\(place): \(refusal.description)"))
        default: self
        }
    }
}

// --- [PLACES] --------------------------------------------------------------------------

extension MaterialDesign {
    public func titles(at place: String) -> [String] {
        (steps + fields).first { step in place == step.place || place.hasPrefix("\(step.place).") }.map { step in
            place.dropFirst(step.place.count).split(separator: ".").reduce((stage: Optional(step.stage), titles: [step.stage.title])) { held, name in
                let parameter = held.stage?.parameters[String(name.prefix { character in character != "[" })]
                let row = Int(name.drop { character in character != "[" }.dropFirst().dropLast())
                let title = parameter.map { parameter in row.map { index in "\(parameter.title) \(index + 1)" } ?? parameter.title }
                return (parameter?.part.flatMap { part in library.stages[part] }, held.titles + [title].compactMap(\.self))
            }.titles
        } ?? []
    }
}
