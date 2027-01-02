public import Foundation
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

public struct Draft<Model: Equatable> {
    private var edit: (source: Model, model: Model)?

    public init() {}

    public subscript(of source: Model) -> Model {
        get { edit.flatMap { edit in edit.source == source ? edit.model : nil } ?? source }
        set { edit = (source, newValue) }
    }
}

extension Draft: Sendable where Model: Sendable {}

public struct DraftEditor<Model: Equatable, Editor: View>: View {
    private let source: Model
    private let title: LocalizedStringResource
    private let canCommit: (Model) -> Bool
    private let onFinish: (Model?) -> Void
    private let editor: (Binding<Model>) -> Editor

    @State private var draft = Draft<Model>()

    public init(
        _ title: LocalizedStringResource, editing source: Model, canCommit: @escaping (Model) -> Bool = { _ in true }, onFinish: @escaping (Model?) -> Void,
        @ContentBuilder editor: @escaping (Binding<Model>) -> Editor
    ) { (self.title, self.source, self.canCommit, self.onFinish, self.editor) = (title, source, canCommit, onFinish, editor) }

    public var body: some View {
        let edited = draft[of: source]
        VStack {
            editor(Binding(get: { draft[of: source] }, set: { model in draft[of: source] = model }))
            HStack {
                Button(LocalizedStringResource("Cancel", bundle: .module), role: .cancel) { onFinish(nil) }
                Button(title) { onFinish(edited) }.disabled(!canCommit(edited)).keyboardShortcut(.defaultAction)
            }
        }
    }
}
