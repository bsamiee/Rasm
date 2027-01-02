private import CasePathsCore
private import Foundation
internal import InputMapping
private import Interface
internal import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

struct VariableValueEditor: View {
    @Binding var value: VariableValue

    var body: some View {
        HStack {
            Menu(value.kind.title) { ForEach(VariableValue.Kind.allCases, id: \.self) { kind in Button(kind.title) { value = kind.defaultValue }.disabled(kind == value.kind) } }.fixedSize()
                .accessibilityLabel("Value type")
            $value[case: \.integer].map { TextField("Value", value: $0, format: .number.grouping(.never)).monospacedDigit() }
            $value[case: \.boolean].map { Toggle("True", isOn: $0) }
            $value[case: \.string].map { TextField("Value", text: $0) }
        }
    }
}

struct RuleExpressionEditor: View {
    @Binding var expression: RuleExpression
    @Environment(Session.self) private var session

    var body: some View {
        EditableCell(Text("Expression"), value: Binding(get: { expression.source }, set: { source in do { expression = try RuleExpression(source) } catch { session.report(error) } }))
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension VariableValue.Kind {
    fileprivate var title: LocalizedStringResource {
        switch self {
        case .integer: "Integer"
        case .boolean: "Boolean"
        case .string: "Text"
        }
    }
}
