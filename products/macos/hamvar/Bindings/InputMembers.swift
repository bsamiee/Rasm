internal import Foundation
internal import IdentifiedCollections
internal import Interface
internal import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

struct InputMembers<Value: Hashable & Sendable, Content: View, Actions: View>: View {
    @Binding var values: [Value]
    var collapse: ((Value) -> Void)?
    @ContentBuilder let content: (Binding<Value>) -> Content
    @ContentBuilder let actions: (Binding<Value>) -> Actions

    @State private var members: IdentifiedArrayOf<Identified<UUID, Value>> = []
    @Environment(\.theme.spacing) private var spacing

    var body: some View {
        VStack(alignment: .leading, spacing: spacing.item) {
            ForEach(members) { member in
                let binding = Binding(get: { members[id: member.id]?.value ?? member.value }, set: { value in edit { $0[id: member.id]?.value = value } })
                HStack(alignment: .firstTextBaseline, spacing: spacing.sm) {
                    content(binding)
                    Menu("Edit or arrange", systemImage: "ellipsis.circle") {
                        actions(binding)
                        ReorderButtons(member.id)
                        Button("Remove", systemImage: "minus.circle", role: .destructive) { edit { $0[id: member.id] = nil } }.disabled(collapse != nil && members.count < 2)
                    }.labelStyle(.iconOnly).menuIndicator(.hidden)
                }.reorderItem(member.id)
            }.reorderable()
        }.reorders(members) { ids, destination in edit { items in items = items.moving(ids, to: destination) ?? items } }.onChange(of: values, initial: true) { _, latest in
            members = latest.elementsEqual(members.lazy.map(\.value)) ? members : reconciled(latest)
        }
    }

    private func edit(_ change: (inout IdentifiedArrayOf<Identified<UUID, Value>>) -> Void) {
        var updated = members
        change(&updated)
        switch (collapse, updated.first) {
        case _ where !values.elementsEqual(members.lazy.map(\.value)) || updated == members: break
        case (let collapse?, let single?) where updated.count == 1 && members.count > 1: collapse(single.value)
        default:
            members = updated
            values = updated.map(\.value)
        }
    }

    private func reconciled(_ latest: [Value]) -> IdentifiedArrayOf<Identified<UUID, Value>> {
        var previous = Dictionary(grouping: members.reversed(), by: \.value)
        return IdentifiedArray(uniqueElements: latest.map { previous[$0]?.popLast() ?? Identified($0, id: UUID()) })
    }
}
