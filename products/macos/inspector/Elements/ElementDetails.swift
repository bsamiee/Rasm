internal import AccessibilityControl
internal import AppKit
internal import ApplicationServices.HIServices
internal import Encoding
internal import Foundation
internal import Interface
internal import Processes
internal import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

struct ElementDetails: View {
    let inspection: Inspection

    var body: some View {
        ScrollView { DetailContent(inspection: inspection).id(inspection.selection) }.accessibilityLabel("Element details")
    }
}

private struct DetailContent: View {
    let inspection: Inspection
    @State private var parameter: NSAccessibility.ParameterizedAttribute?
    @State private var first = "0"
    @State private var second = "0"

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
            snapshot?.heading.map { Text($0).font(.title2.weight(.semibold)).textSelection(.enabled).accessibilityAddTraits(.isHeader) }
            let receiver = row.element.process
            let scope =
                switch (inspection.host, receiver) {
                case (let host?, let process?) where host != process: "Host \(host.pid) · Receiver \(process.pid)"
                case (_, let process?): "Receiver \(process.pid)"
                default: "System scope"
                }
            Text("\(scope) · \(row.location)").font(.caption.monospacedDigit()).foregroundStyle(.secondary).textSelection(.enabled)
            HStack {
                Button("Parent", systemImage: "arrow.up", action: inspection.parent).disabled(inspection.removed && row.id == inspection.root?.id).help("Select the parent element")
                Button("Refresh Detail", systemImage: "arrow.clockwise", action: { inspection.read(.refresh) }).disabled(inspection.removed).help(
                    "Read the current element without replacing the captured sample")
                CopyButton(Text("Copy Metadata XML"), copy: { inspection.copyXML(.metadata) }).disabled(inspection.sample == nil).help("Copy the captured sample with local content redacted")
                CopyButton(Text("Copy Sample XML"), copy: { inspection.copyXML(.unprotected) }).disabled(!inspection.canRead).help("Copy the captured sample with its labels and values to this Mac’s clipboard")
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
                    switch field.observation {
                    case .value(.list(let items)) where items.isEmpty && (field.count ?? 0) > 0: Text("No items captured").foregroundStyle(.secondary)
                    case .value(let value):
                        AttributeView(value: value, inspection: inspection, offset: field.offset)
                        switch (attribute, value) {
                        case (let name?, .list(let values)):
                            field.nextOffset(after: values.count, requesting: HierarchyCapture.pageSize).map { offset in
                                Button("Next Page") { inspection.read(.attribute(name, offset: offset)) }.disabled(inspection.busy || !inspection.canRead)
                            }
                        default: EmptyView()
                        }
                    case .null: Text("Null")
                    case .missing: warning("Missing reply")
                    case .refused(let reason): warning("Refused · \(AccessibilityStatus(reason).name) (\(reason.rawValue))")
                    case .unanswered: warning("Unanswered")
                    case .malformed: warning("Malformed reply")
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
        Button(action, systemImage: "list.bullet", action: { inspection.read(.capabilities) }).controlSize(.small).disabled(inspection.busy || !inspection.canRead)
        switch (inspection.canRead, inspection.details.capabilities) {
        case (true, let report?):
            result("Attributes", report.names.attributeNames) { advertised in
                let names = Set(advertised).sorted { left, right in left.rawValue < right.rawValue }
                Menu("Read Attribute (\(names.count))", systemImage: "text.magnifyingglass") { ForEach(names, id: \.self) { name in Button(name.rawValue) { inspection.read(.attribute(name)) } } }
                    .disabled(names.isEmpty || inspection.busy)
            }
            result("Actions", report.details.actions) { advertised in
                let names = Set(advertised).sorted { left, right in left.rawValue < right.rawValue }
                DisclosureGroup("Advertised Actions (\(names.count))") {
                    ForEach(names, id: \.self) { name in
                        LabeledContent(name.rawValue) {
                            switch report.details.descriptions?[name] {
                            case .success(let description)?: Text(description ?? "No description returned").textSelection(.enabled)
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
                    ForEach(names.sorted { left, right in left.rawValue < right.rawValue }, id: \.self) { name in Text(name.rawValue).textSelection(.enabled) }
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
            let request = chosen.request(first, second)
            Picker("Read", selection: Binding(get: { chosen.id }, set: { parameter = $0 })) { ForEach(available) { Text($0.id.rawValue).tag($0.id) } }
            VStack(alignment: .leading) {
                LabeledContent(chosen.labels.0) { TextField(chosen.labels.0, text: $first).labelsHidden().frame(minWidth: 66) }
                chosen.labels.1.map { label in LabeledContent(label) { TextField(label, text: $second).labelsHidden().frame(minWidth: 66) } }
                Button("Read") {
                    switch request {
                    case let read?: inspection.read(read)
                    case nil: return
                    }
                }.disabled(inspection.busy || request == nil)
            }.controlSize(.small)
            inspection.details.response.map { response in
                let arguments = response.arguments.joined(separator: ", ")
                return LabeledContent("\(response.name.rawValue)(\(arguments))") { AttributeView(value: response.value, inspection: inspection) }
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

    private func warning(_ message: String) -> some View { Label(message, systemImage: "exclamationmark.circle").font(.caption).foregroundStyle(.orange).textSelection(.enabled) }
}

private struct AttributeView: View {
    let value: AttributeValue<Element>
    let inspection: Inspection
    var offset = 0

    var body: some View {
        switch value {
        case .element(let element):
            Button(element.process.map { "Reveal Element · PID \($0.pid)" } ?? "Reveal System Element", systemImage: "arrow.turn.up.right") { inspection.reveal(element) }.buttonStyle(.link).disabled(
                inspection.busy || !inspection.canRead || inspection.destroyed.contains(element))
        case .list(let items) where !items.isEmpty:
            DisclosureGroup("\(items.count) items") {
                ForEach(items.enumerated(), id: \.offset) { index, item in LabeledContent(String(offset + index)) { AttributeView(value: item, inspection: inspection) } }
            }
        case .record(let entries) where !entries.isEmpty: DisclosureGroup("\(entries.count) fields") { record(entries) }
        case .attributedText(let text):
            Text(text.text.debugDescription).textSelection(.enabled)
            DisclosureGroup("\(text.runs.count) attribute runs") {
                ForEach(text.runs.enumerated(), id: \.offset) { _, run in DisclosureGroup("\(run.range.lowerBound)..<\(run.range.upperBound)") { record(run.attributes) } }
            }
        default:
            let label =
                switch value {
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
            Text(label).textSelection(.enabled)
        }
    }

    private func record(_ fields: [String: AttributeValue<Element>]) -> some View {
        ForEach(fields.keys.sorted(), id: \.self) { name in fields[name].map { value in LabeledContent(name) { AttributeView(value: value, inspection: inspection) } } }
    }
}
