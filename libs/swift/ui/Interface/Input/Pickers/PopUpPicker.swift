public import Foundation
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

public struct PopUpPicker<ID: Hashable, Options: View, Face: View>: View {
    private let title: LocalizedStringResource

    @Binding private var selection: ID

    private let options: Options
    private let label: Face

    @FocusState private var isFocused: Bool

    public init(_ title: LocalizedStringResource, selection: Binding<ID>, @ContentBuilder options: () -> Options, @ContentBuilder label: () -> Face) {
        (self.title, _selection, self.options, self.label) = (title, selection, options(), label())
    }

    public var body: some View {
        let picker = Picker(title, selection: $selection) { options }
        Menu {
            picker.pickerStyle(.inline).labelsHidden()
        } label: {
            label.contentShape(.rect)
        }.menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).menuOrder(.fixed).focused($isFocused).focusVisibleRing(isFocused: isFocused).accessibilityRepresentation {
            picker.pickerStyle(.menu)
        }
    }
}
