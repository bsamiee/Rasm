internal import Foundation
internal import MaterialsLayout
internal import OrderedCollections
internal import Rendering
internal import SchedulingLayout

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [ERRORS]

extension RenderingError {
    @unsafe init(_ status: scheduling_status, _ error: material_diagnostic) {
        let (message, place) = unsafe (String(cString: error.message), String(cString: error.place))
        let reason: Refusal.Reason? =
            switch unsafe error.refusal {
            case .malformed: .malformed
            case .absent: .absent
            case .unknown: .unknown
            case .unfit: .unfit
            case .outside: unsafe .outside(error.least...max(error.least, error.most))
            case .repeated: .repeated
            case .circular: .circular
            case .approved: .approved
            case .none: Refusal.Reason(status)
            }
        let index = unsafe Int(error.row)
        let value: Double? =
            switch reason {
            case .outside, .approved: unsafe error.value
            default: nil
            }
        let failure = NSError(domain: "Materials", code: Int(status.rawValue), userInfo: message.isEmpty ? [:] : [NSLocalizedDescriptionKey: message])
        self =
            reason.map { reason in .refused(Refusal(reason, at: place.isEmpty ? nil : place, row: index == 0 ? nil : index - 1, value: value, stating: message)) } ?? .operationFailed(status, failure)
    }

    func shown(at place: String?) -> Self {
        switch (self, place) {
        case (.refused(let refusal), let place?) where refusal.place == nil:
            .refused(Refusal(refusal.reason, at: place, row: refusal.row, value: refusal.value, stating: "\(place): \(refusal.description)"))
        default: self
        }
    }
}

// --- [PLACES]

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
