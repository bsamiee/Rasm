internal import AccessibilityControl
internal import AppKit
internal import ApplicationServices.HIServices
internal import Foundation
internal import Processes
internal import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

struct ElementDetails: View {
    let inspection: Inspection

    var body: some View {
        ScrollView { DetailContent(selection: inspection.selection).id(inspection.selection) }.environment(inspection).accessibilityLabel("Element details")
    }
}

private struct DetailContent: View {
    let selection: UUID
    @Environment(Inspection.self) private var inspection
    @State private var parameter: NSAccessibility.ParameterizedAttribute?

    var body: some View {
        switch inspection.row {
        case let row?:
            LazyVStack(alignment: .leading, spacing: 14) {
                header(row)
                Text("Captured Sample").font(.headline).accessibilityAddTraits(.isHeader)
                switch inspection.sample {
                case let graph?: sample(graph)
                case nil:
                    switch (inspection.busy, row.preview) {
                    case (true, _): ProgressView().controlSize(.small)
                    case (_, .failure(let failure)): warning(String(describing: failure.cause))
                    case (_, .success(let snapshot)) where !snapshot.canDisclose: fields(snapshot)
                    case _ where inspection.removed: Text("No sample was captured.").foregroundStyle(.secondary)
                    default: Text("Reload the branch to capture this element.").foregroundStyle(.secondary)
                    }
                }
                inspection.observation.map { Text($0).font(.caption).foregroundStyle(.secondary) }
                children(row)
                inspection.details.refreshed.map { snapshot in
                    Group {
                        Text("Refreshed Detail").font(.headline).accessibilityAddTraits(.isHeader)
                        fields(snapshot)
                    }
                }
                capabilities
                inspection.details.attribute.map { read in
                    Group {
                        Text(read.name.rawValue).font(.headline).accessibilityAddTraits(.isHeader)
                        read.writability.map { writable in
                            result("Writability", writable) { value in LabeledContent("Writable", value: String(value)) }
                        }
                        sample(read.graph, attribute: read.name)
                    }
                }
            }.padding(16).frame(maxWidth: .infinity, alignment: .leading)
        case nil: ContentUnavailableView("Select an Element", systemImage: "list.bullet.rectangle")
        }
    }

    private func header(_ row: Inspection.Row) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            let snapshot = inspection.details.refreshed ?? row.snapshot
            snapshot?.heading.map { Text($0).font(.title2.weight(.semibold)).lineLimit(3).accessibilityAddTraits(.isHeader) }
            let receiver = row.element.process
            let scope =
                switch (inspection.host, receiver) {
                case (let host?, let process?) where host != process: "Host \(host.pid) · Receiver \(process.pid)"
                case (_, let process?): "Receiver \(process.pid)"
                default: "System scope"
                }
            CapturedText(text: "\(scope) · \(row.location)").font(.caption.monospacedDigit()).foregroundStyle(.secondary)
            HStack {
                Button("Parent", systemImage: "arrow.up") { inspection.parent(for: selection) }.disabled(inspection.removed && row.id == inspection.root?.id).help("Select the parent element")
                Button("Open Branch as Root", systemImage: "rectangle.stack") { inspection.openBranch(for: selection) }.disabled(!inspection.canReload)
                    .help("Start a new hierarchy at this element")
                Button("Refresh Detail", systemImage: "arrow.clockwise", action: { inspection.read(.refresh, for: selection) }).disabled(inspection.removed).help(
                    "Read the current element without replacing the captured sample")
                Button("Copy Metadata XML", systemImage: "doc.badge.ellipsis") { inspection.copy(.metadata, for: selection) }.disabled(inspection.sample == nil)
                    .help("Copy captured metadata without labels or values to this Mac")
                Button("Copy Sample XML", systemImage: "doc.on.clipboard") { inspection.copy(.sample, for: selection) }.disabled(!inspection.canRead)
                    .help("Copy the captured sample with its labels and values to this Mac")
            }.controlSize(.small).labelStyle(.iconOnly).disabled(inspection.busy)
        }
    }

    // --- [ATTRIBUTES]

    @ViewBuilder private func sample(_ graph: Hierarchy<Element>, attribute: NSAccessibility.Attribute? = nil) -> some View {
        switch graph.rootNode {
        case let node?:
            Text("Source · \(node.source.rawValue)").font(.caption).foregroundStyle(.secondary)
            node.error.map { warning(String(describing: $0.cause)) }
            fields(node.snapshot, attribute: attribute)
        case nil: warning("No node was returned.")
        }
        switch graph.limits {
        case []: EmptyView()
        default: Text("Limits · " + graph.limits.map(\.rawValue).joined(separator: ", ")).font(.caption).foregroundStyle(.secondary)
        }
    }

    @ViewBuilder private func fields(_ snapshot: ElementSnapshot<Element>, attribute: NSAccessibility.Attribute? = nil) -> some View {
        switch (snapshot.canDisclose, snapshot.subrole, snapshot.values[.containsProtectedContent]) {
        case (true, _, _):
            let selected = snapshot.observations.indices.filter { attribute == nil || snapshot.observations[$0].name == attribute }
            switch (selected.isEmpty, attribute) {
            case (true, let name?): warning("\(name.rawValue) was not returned.")
            default: EmptyView()
            }
            ForEach(selected, id: \.self) { index in
                let field = snapshot.observations[index]
                VStack(alignment: .leading, spacing: 4) {
                    Text(field.name.rawValue).font(.caption.monospaced()).foregroundStyle(.secondary)
                    field.count.map { Text("\($0) reported").font(.caption).foregroundStyle(.secondary) }
                    field.countError.map { warning("Count unavailable · \($0.cause)") }
                    field.error.map { warning("Read failed · \($0.cause)") }
                    switch field.observation {
                    case .value(.list(let items)) where items.isEmpty && (field.count ?? 0) > 0: Text("No items captured").foregroundStyle(.secondary)
                    case .value(let value):
                        AttributeView(value: value, offset: field.offset)
                    case .null: Text("Null")
                    case .missing: warning("Missing reply")
                    case .refused(let reason): warning("Refused · \(AccessibilityStatus(reason).name) (\(reason.rawValue))")
                    case .unanswered: warning("Unanswered")
                    case .malformed: warning("Malformed reply")
                    }
                    switch attribute {
                    case let name?:
                        HStack {
                            switch field.offset {
                            case 1...: Button("First Page") { inspection.read(.attribute(name), for: selection) }
                            default: EmptyView()
                            }
                            field.nextOffset(requesting: HierarchyCapture.pageSize).map { offset in
                                Button("Next Page") { inspection.read(.attribute(name, offset: offset), for: selection) }
                            }
                        }.disabled(inspection.busy || !inspection.canRead)
                    case nil: EmptyView()
                    }
                    ForEach(snapshot.referenceFailures[index, default: []].enumerated(), id: \.offset) { _, failure in warning(String(describing: failure.cause)) }
                }
            }
        case (_, .secureTextField, _), (_, _, .bool(true)?): warning("Protected content")
        default: warning("Content withheld. Protection could not be determined for this sample.")
        }
    }

    @ViewBuilder private func children(_ row: Inspection.Row) -> some View {
        switch row.capture?.page {
        case let page?:
            VStack(alignment: .leading, spacing: 7) {
                Text("Children").font(.headline).accessibilityAddTraits(.isHeader)
                let total = page.reported.map { "\($0) reported" } ?? page.lastReported.map { "Total unavailable · \($0) previously reported" } ?? "Total unknown"
                Text("\(page.rows.count) loaded · \(page.next) slots received · \(total)").font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                page.error.map { warning("Child page · \($0.cause)") }
                page.countError.map { warning("Child count · \($0.cause)") }
                switch page.reported {
                case let count? where count < page.next: warning("The reported total is smaller than the number of slots received.")
                default: EmptyView()
                }
                switch page.unresolved {
                case let gaps where gaps > 0: warning("\(gaps) slots did not resolve to elements.")
                default: EmptyView()
                }
            }
        default: EmptyView()
        }
    }

    // --- [CAPABILITIES]

    @ViewBuilder private var capabilities: some View {
        let action = inspection.details.capabilities.map { _ in "Refresh Capabilities" } ?? "Read Capabilities"
        Button(action, systemImage: "list.bullet", action: { inspection.read(.capabilities, for: selection) }).controlSize(.small).disabled(inspection.busy || !inspection.canRead)
        switch (inspection.canRead, inspection.details.capabilities) {
        case (true, let report?):
            result("Attributes", report.names.attributeNames) { advertised in
                let names = Set(advertised).sorted { left, right in left.rawValue < right.rawValue }
                Menu("Read Attribute (\(names.count))", systemImage: "text.magnifyingglass") {
                    ForEach(names, id: \.self) { name in Button(name.rawValue) { inspection.read(.attribute(name), for: selection) } }
                }.disabled(names.isEmpty || inspection.busy)
            }
            result("Actions", report.details.actions) { advertised in
                let names = Set(advertised).sorted { left, right in left.rawValue < right.rawValue }
                DisclosureGroup("Advertised Actions (\(names.count))") {
                    ForEach(names, id: \.self) { name in
                        LabeledContent(name.rawValue) {
                            switch report.details.descriptions?[name] {
                            case .success(let description?)?: CapturedText(text: description)
                            case .success(nil)?: Text("No description returned")
                            case .failure(let failure)?: warning(String(describing: failure.cause))
                            case nil: Text("Description unavailable").foregroundStyle(.secondary)
                            }
                        }
                    }
                }
            }
            let writable = "\(NSAccessibility.Attribute.value.rawValue) writable"
            result(writable, report.details.settable) { value in LabeledContent(writable, value: String(value)) }
            result("Parameterized attributes", report.names.parameterizedAttributeNames) { names in
                DisclosureGroup("Parameterized Attributes (\(names.count))") {
                    ForEach(names.sorted { left, right in left.rawValue < right.rawValue }, id: \.self) { name in CapturedText(text: name.rawValue) }
                    parameterControls(names)
                }
            }
        default: EmptyView()
        }
    }

    @ViewBuilder private func parameterControls(_ names: Set<NSAccessibility.ParameterizedAttribute>) -> some View {
        let available = ElementInspection.Parameter.choices.filter { names.contains($0.id) }
        switch available.first {
        case let fallback?:
            let chosen = available.first { $0.id == parameter } ?? fallback
            Picker("Attribute", selection: Binding(get: { chosen.id }, set: { parameter = $0 })) { ForEach(available) { Text($0.id.rawValue).tag($0.id) } }
            ParameterEditor(parameter: chosen, selection: selection).id(chosen.id)
            inspection.details.response.map { response in
                let arguments = response.arguments.joined(separator: ", ")
                return LabeledContent("\(response.name.rawValue)(\(arguments))") { AttributeView(value: response.value) }
            }
        case nil: EmptyView()
        }
    }

    @ViewBuilder private func result<Value, Content: View>(_ name: String, _ outcome: Result<Value, AccessibilityError>?, @ViewBuilder content: (Value) -> Content) -> some View {
        switch outcome {
        case .success(let value)?: content(value)
        case .failure(let failure)?: warning("\(name) · \(failure.cause)")
        case nil: warning("\(name) · No result returned")
        }
    }

    private func warning(_ message: String) -> some View { Label(message, systemImage: "exclamationmark.circle").font(.caption).foregroundStyle(.orange) }
}

private struct ParameterEditor: View {
    let parameter: ElementInspection.Parameter
    let selection: UUID
    @Environment(Inspection.self) private var inspection
    @State private var first = "0"
    @State private var second = "0"

    var body: some View {
        VStack(alignment: .leading) {
            input(parameter.labels.0, text: $first)
            parameter.labels.1.map { input($0, text: $second) }
            let request = parameter.request(first, second)
            switch request {
            case nil: Label(parameter.guidance, systemImage: "exclamationmark.circle").font(.caption).foregroundStyle(.orange)
            case .some: EmptyView()
            }
            Button("Read", action: submit).disabled(inspection.busy || request == nil).accessibilityLabel("Read \(parameter.id.rawValue)")
        }.onSubmit(submit).controlSize(.small)
    }

    private func input(_ name: String, text: Binding<String>) -> some View {
        LabeledContent(name) { TextField(name, text: text).labelsHidden().accessibilityLabel(Text(name)).frame(minWidth: 66) }
    }

    private func submit() {
        switch parameter.request(first, second) {
        case let request?: inspection.read(request, for: selection)
        case nil: break
        }
    }
}

private struct AttributeView: View {
    let value: AttributeValue<Element>
    @Environment(Inspection.self) private var inspection
    var offset = 0

    var body: some View {
        switch value {
        case .element(let element):
            Button(element.process.map { "Reveal Element · PID \($0.pid)" } ?? "Reveal System Element", systemImage: "arrow.turn.up.right") { [token = inspection.selection] in
                inspection.reveal(element, for: token)
            }.buttonStyle(.link).disabled(
                inspection.busy || !inspection.canRead || inspection.destroyed.contains(element))
        case .list(let items) where !items.isEmpty:
            DisclosureGroup("\(items.count) items") {
                ForEach(items.enumerated(), id: \.offset) { index, item in LabeledContent(String(offset + index)) { AttributeView(value: item) } }
            }
        case .record(let entries) where !entries.isEmpty: DisclosureGroup("\(entries.count) fields") { record(entries) }
        case .attributedText(let text):
            CapturedText(text: text.text)
            DisclosureGroup("\(text.runs.count) attribute runs") {
                ForEach(text.runs.enumerated(), id: \.offset) { _, run in DisclosureGroup("\(run.range.lowerBound)..<\(run.range.upperBound)") { record(run.attributes) } }
            }
        default:
            let label =
                switch value {
                case .text(let text): text
                case .integer(let number): String(number.value)
                case .unsigned(let number): String(number.value)
                case .list: "[]"
                case .record: "{}"
                case .data(let bytes): "\(bytes.count) bytes"
                case .point(let point): "(\(point.x), \(point.y))"
                case .size(let size): "\(size.width) × \(size.height)"
                case .range(let location, let length): "Location \(location) · Length \(length)"
                case .color(let red, let green, let blue, let alpha): "RGBA (\(red), \(green), \(blue), \(alpha))"
                case .null: "Null"
                case .malformed: "Malformed value"
                case .unresolved: "Unresolved reference"
                case .truncated: "Value omitted at the capture limit"
                case .refused(let status): "Refused · \(status.rawValue)"
                default: value.scalar?.description ?? String(describing: value)
                }
            CapturedText(text: label)
        }
    }

    private func record(_ fields: [String: AttributeValue<Element>]) -> some View {
        ForEach(fields.keys.sorted(), id: \.self) { name in fields[name].map { value in LabeledContent(name) { AttributeView(value: value) } } }
    }
}

private struct CapturedText: View {
    let text: String
    @Environment(Inspection.self) private var inspection

    var body: some View {
        HStack(alignment: .firstTextBaseline) {
            let excerpt = text.prefix(256)
            switch excerpt.endIndex {
            case text.startIndex: Text("\"\"").accessibilityLabel("Empty string")
            case text.endIndex: Text(verbatim: text)
            default: DisclosureGroup(String(excerpt) + "…") { Text(verbatim: text) }
            }
            Button("Copy to This Mac", systemImage: "doc.on.doc") { [token = inspection.selection] in inspection.copy(.value(text), for: token) }
                .buttonStyle(.borderless).labelStyle(.iconOnly).help("Copy this value to this Mac").disabled(inspection.busy || !inspection.canRead)
        }
    }
}
