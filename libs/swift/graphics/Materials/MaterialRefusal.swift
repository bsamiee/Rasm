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
}

// --- [PLACES] --------------------------------------------------------------------------

extension MaterialDesign {
    public func titles(at place: String) -> [String] {
        (steps + fields).first { step in place == step.place || place.hasPrefix("\(step.place).") }.map { step in
            [step.stage.title] + library.titles(along: place.dropFirst(step.place.count + 1), in: step.stage)
        } ?? []
    }
}

extension MaterialLibrary {
    fileprivate func titles(along path: Substring, in stage: Stage) -> [String] {
        let named = stage.parameters.values.filter { parameter in path.hasPrefix(parameter.name) && [nil, ".", "["].contains(path.dropFirst(parameter.name.count).first) }
        return named.max { one, other in one.name.count < other.name.count }.map { parameter in
            let rest = path.dropFirst(parameter.name.count)
            let row = Int(rest.prefix { character in character != "." }.dropFirst().dropLast())
            let inner = rest.drop { character in character != "." }.dropFirst()
            return [row.map { index in "\(parameter.title) \(index + 1)" } ?? parameter.title] + (parameter.part.flatMap { name in stages[name] }.map { part in titles(along: inner, in: part) } ?? [])
        } ?? []
    }
}
