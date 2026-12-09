import AppKit
@unsafe @preconcurrency import ApplicationServices
import CasePaths
import Diagnostics
import Encoding
import Foundation
import OrderedCollections
import Processes

// --- [MODELS] --------------------------------------------------------------------------

package struct InstanceEvent: Encodable, Sendable {
    struct Answer: Encodable, Sendable {
        let ref: Int
        let label: String?
    }

    @CasePathable
    enum Change: Encodable, Sendable {
        enum Priority: String, Encodable, Sendable {
            case low
            case medium
            case high

            init?(_ priority: AXPriority) {
                switch priority {
                    case .low: self = .low
                    case .medium: self = .medium
                    case .high: self = .high
                    @unknown default: return nil
                }
            }
        }

        private enum CodingKeys: CodingKey {
            case identifier, name, url, container, kind, title, text, buttons, front, answers, `default`, cancel, close, secure, activation, granted, control, value, evidence, frame,
                change, window, active, hidden, status, priority, report, termination
        }

        case started(identifier: String?, name: String?, url: URL?)
        case opened(container: Int, kind: Container.Kind, title: String?, text: [String], buttons: [Answer])
        case closed(container: Int, kind: Container.Kind, title: String?, front: String?)
        case prompting(
            container: Int,
            kind: Container.Kind,
            title: String?,
            text: [String],
            answers: [Answer],
            default: Int?,
            cancel: Int?,
            close: Int?,
            secure: Answer?,
            activation: ApplicationSession.ActivationState?,
        )
        case consenting(granted: Bool?)
        case focused(control: Int, kind: Control.Kind)
        case value(control: Int, kind: Control.Kind, value: AttributeValue)
        case selection(control: Int, kind: Control.Kind, evidence: Control.Evidence)
        case title(control: Int)
        case expanded(control: Int)
        case moved(container: Int, kind: Container.Kind, frame: CGRect)
        case window(change: WindowNotification, window: InstanceState.Window)
        case frontmost(active: Bool)
        case hidden(hidden: Bool)
        case status(status: InstanceState.Activity.Status)
        case announced(text: String, priority: Priority?)
        case reported(report: DiagnosticReport)
        case sampled(report: URL)
        case exited(termination: InstanceState.Termination)

        func encode(to encoder: any Encoder) throws {
            switch self {
                case .started(let identifier, let name, let url):
                    var fields = try encoder.encodeTag("started", keyedBy: CodingKeys.self)
                    try fields.encodeIfPresent(identifier, forKey: .identifier)
                    try fields.encodeIfPresent(name, forKey: .name)
                    try fields.encodeIfPresent(url, forKey: .url)
                case .opened(let container, let kind, let title, let text, let buttons):
                    var fields = try encoder.encodeTag("opened", keyedBy: CodingKeys.self)
                    try fields.encode(container, forKey: .container)
                    try fields.encode(kind, forKey: .kind)
                    try fields.encodeIfPresent(title, forKey: .title)
                    try fields.encode(text, forKey: .text)
                    try fields.encode(buttons, forKey: .buttons)
                case .closed(let container, let kind, let title, let front):
                    var fields = try encoder.encodeTag("closed", keyedBy: CodingKeys.self)
                    try fields.encode(container, forKey: .container)
                    try fields.encode(kind, forKey: .kind)
                    try fields.encodeIfPresent(title, forKey: .title)
                    try fields.encodeIfPresent(front, forKey: .front)
                case .prompting(let container, let kind, let title, let text, let answers, let defaultRef, let cancel, let close, let secure, let activation):
                    var fields = try encoder.encodeTag("prompting", keyedBy: CodingKeys.self)
                    try fields.encode(container, forKey: .container)
                    try fields.encode(kind, forKey: .kind)
                    try fields.encodeIfPresent(title, forKey: .title)
                    try fields.encode(text, forKey: .text)
                    try fields.encode(answers, forKey: .answers)
                    try fields.encodeIfPresent(defaultRef, forKey: .default)
                    try fields.encodeIfPresent(cancel, forKey: .cancel)
                    try fields.encodeIfPresent(close, forKey: .close)
                    try fields.encodeIfPresent(secure, forKey: .secure)
                    try fields.encodeIfPresent(activation, forKey: .activation)
                case .consenting(let granted):
                    var fields = try encoder.encodeTag("consenting", keyedBy: CodingKeys.self)
                    try fields.encodeIfPresent(granted, forKey: .granted)
                case .focused(let control, let kind):
                    var fields = try encoder.encodeTag("focused", keyedBy: CodingKeys.self)
                    try fields.encode(control, forKey: .control)
                    try fields.encode(kind, forKey: .kind)
                case .value(let control, let kind, let value):
                    var fields = try encoder.encodeTag("value", keyedBy: CodingKeys.self)
                    try fields.encode(control, forKey: .control)
                    try fields.encode(kind, forKey: .kind)
                    try fields.encode(value, forKey: .value)
                case .selection(let control, let kind, let evidence):
                    var fields = try encoder.encodeTag("selection", keyedBy: CodingKeys.self)
                    try fields.encode(control, forKey: .control)
                    try fields.encode(kind, forKey: .kind)
                    try fields.encode(evidence, forKey: .evidence)
                case .title(let control):
                    var fields = try encoder.encodeTag("title", keyedBy: CodingKeys.self)
                    try fields.encode(control, forKey: .control)
                case .expanded(let control):
                    var fields = try encoder.encodeTag("expanded", keyedBy: CodingKeys.self)
                    try fields.encode(control, forKey: .control)
                case .moved(let container, let kind, let frame):
                    var fields = try encoder.encodeTag("moved", keyedBy: CodingKeys.self)
                    try fields.encode(container, forKey: .container)
                    try fields.encode(kind, forKey: .kind)
                    try fields.encode(frame, forKey: .frame)
                case .window(let change, let window):
                    var fields = try encoder.encodeTag("window", keyedBy: CodingKeys.self)
                    try fields.encode(change, forKey: .change)
                    try fields.encode(window, forKey: .window)
                case .frontmost(let active):
                    var fields = try encoder.encodeTag("frontmost", keyedBy: CodingKeys.self)
                    try fields.encode(active, forKey: .active)
                case .hidden(let hidden):
                    var fields = try encoder.encodeTag("hidden", keyedBy: CodingKeys.self)
                    try fields.encode(hidden, forKey: .hidden)
                case .status(let status):
                    var fields = try encoder.encodeTag("status", keyedBy: CodingKeys.self)
                    try fields.encode(status, forKey: .status)
                case .announced(let text, let priority):
                    var fields = try encoder.encodeTag("announced", keyedBy: CodingKeys.self)
                    try fields.encode(text, forKey: .text)
                    try fields.encodeIfPresent(priority, forKey: .priority)
                case .reported(let report):
                    var fields = try encoder.encodeTag("reported", keyedBy: CodingKeys.self)
                    try fields.encode(report, forKey: .report)
                case .sampled(let report):
                    var fields = try encoder.encodeTag("sampled", keyedBy: CodingKeys.self)
                    try fields.encode(report, forKey: .report)
                case .exited(let termination):
                    var fields = try encoder.encodeTag("exited", keyedBy: CodingKeys.self)
                    try fields.encode(termination, forKey: .termination)
            }
        }
    }

    let instance: ProcessInstance
    let sequence: Int
    let at: Date
    let change: Change

    package var isPushed: Bool {
        switch change {
            case .title, .expanded, .moved, .window, .frontmost: false
            case .started, .opened, .closed, .prompting, .consenting, .focused, .value, .selection, .hidden, .status, .announced, .reported, .sampled, .exited: true
        }
    }
}

extension InstanceEvent.Change {
    init(opened container: Container, secure: InstanceEvent.Answer?, activation: ApplicationSession.ActivationState?) {
        let labels: [Int: String] = Dictionary(container.controls.compactMap { control in control.label.map { label in (control.ref, label.text) } }) { first, _ in first }
        let chrome: Set<Int> = Set(container.windowButtons ?? [])
        let pressed: [Int] = container.controls.filter { control in control.role == .button && !chrome.contains(control.ref) }.map(\.ref)
        let buttons: [InstanceEvent.Answer] = OrderedSet([container.default, container.cancel].compactMap(\.self) + pressed).map { ref in InstanceEvent.Answer(ref: ref, label: labels[ref]) }
        let text: [String] = container.text + container.controls.filter { control in control.kind == .label }.compactMap { control in control.label?.text ?? control.value?.text }
        self =
            container.prompting
            ? .prompting(
                container: container.ref,
                kind: container.kind,
                title: container.title,
                text: text,
                answers: buttons,
                default: container.default,
                cancel: container.cancel,
                close: container.close,
                secure: secure,
                activation: activation,
            ) : .opened(container: container.ref, kind: container.kind, title: container.title, text: text, buttons: buttons)
    }
}
