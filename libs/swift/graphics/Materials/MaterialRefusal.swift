internal import Foundation
internal import MaterialsLayout
internal import OrderedCollections
internal import Rendering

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

    func shown(at place: String?) -> Self {
        switch (self, place) {
        case (.refused(let refusal), let place?) where refusal.place == nil: .refused(Refusal(refusal.reason, at: place, stating: "\(place): \(refusal.description)"))
        default: self
        }
    }
}

// --- [PLACES] --------------------------------------------------------------------------

extension MaterialLibrary {
    func parameters(along path: some StringProtocol, of stage: String) -> [(parameter: Parameter, row: Int?)] {
        path.split(separator: ".").reduce((stage: stages[stage], found: [(parameter: Parameter, row: Int?)]())) { held, name in
            let parameter = held.stage?.parameters[String(name.prefix { letter in letter != "[" })]
            let row = Int(name.drop { letter in letter != "[" }.dropFirst().dropLast())
            let known: [(parameter: Parameter, row: Int?)] = parameter.map { parameter in [(parameter: parameter, row: row)] } ?? []
            return (parameter?.part.flatMap { part in stages[part] }, held.found + known)
        }.found
    }
}

extension MaterialDesign {
    public func titles(at place: String) -> [String] {
        (steps + fields).first { step in place == step.place || place.hasPrefix("\(step.place).") }.map { step in
            let along = library.parameters(along: place.dropFirst(step.place.count), of: step.stage.name)
            let titles: [String] = along.map { parameter, row in row.map { row in "\(parameter.title) \(row + 1)" } ?? parameter.title }
            return [step.stage.title] + titles
        } ?? []
    }
}
