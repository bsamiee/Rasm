internal import AccessibilityControl
internal import AppKit
internal import ApplicationServices.HIServices
internal import Encoding
internal import Foundation
internal import Processes
internal import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

struct ElementDetails: View {
    let inspection: Inspection

    var body: some View { ScrollView { DetailContent(selection: inspection.selection) }.id(inspection.selection).environment(inspection).accessibilityLabel("Element details") }
}

private struct DetailContent: View {
    let selection: UUID
    @Environment(Inspection.self) private var inspection
    @State private var parameter: NSAccessibility.ParameterizedAttribute?

    var body: some View {
        switch inspection.row {
        case let row?:
            VStack(alignment: .leading, spacing: 12) {
                header(row)
                switch inspection.sample?.rootNode {
                case let node?:
                    let snapshot = inspection.details.refreshed ?? node.snapshot
                    capabilities(snapshot.metadata)
                    inspection.details.attribute.map { read in
                        GroupBox {
                            fields(read.graph, attribute: read.name)
                            switch read.graph.rootNode?.metadata.writability[read.name] {
                            case .failure(let failure)? where failure.cause == read.graph.rootNode?.error?.cause: EmptyView()
                            case let writable?: result("Writability", writable) { value in LabeledContent("Writable", value: String(value)) }
                            case nil: EmptyView()
                            }
                        }
                    }
                    Divider()
                    switch inspection.details.refreshed {
                    case .some:
                        Text("Refreshed Values").font(.headline).accessibilityAddTraits(.isHeader)
                        observations(snapshot)
                        DisclosureGroup("Original Sample") { inspection.sample.map { fields($0) } }
                    case nil: inspection.sample.map { fields($0) }
                    }
                    children(row)
                case nil:
                    switch (inspection.busy, row.preview) {
                    case (true, _): ProgressView().controlSize(.small)
                    case (_, .failure(let failure)): warning(String(describing: failure.cause))
                    case (_, .success(let snapshot)) where !snapshot.canDisclose: withheld(snapshot)
                    case _ where inspection.removed: Text("No sample was captured.").foregroundStyle(.secondary)
                    default: Text("Reload the branch to capture this element.").foregroundStyle(.secondary)
                    }
                }
                inspection.observation.map { Text($0).font(.caption).foregroundStyle(.secondary) }
            }.padding(16).frame(maxWidth: .infinity, alignment: .leading)
        case nil: ContentUnavailableView("Select an Element", systemImage: "list.bullet.rectangle")
        }
    }

    private func header(_ row: Inspection.Row) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            let snapshot = inspection.details.refreshed ?? row.snapshot
            snapshot?.heading.map { Text($0).font(.title2.weight(.semibold)).lineLimit(3).accessibilityAddTraits(.isHeader) }
            let scope =
                switch (inspection.host, row.element.process) {
                case (let host?, let process?) where host != process: "Host \(host.pid) · Receiver \(process.pid)"
                case (_, let process?): "PID \(process.pid)"
                default: "System scope"
                }
            Text([snapshot?.role?.rawValue, scope, row.location].compactMap(\.self).joined(separator: " · ")).font(.caption.monospacedDigit()).foregroundStyle(.secondary).textSelection(.enabled)
            switch inspection.change {
            case let change? where !inspection.removed: Label("Element changed. Refresh for current values.", systemImage: "clock.arrow.circlepath").font(.caption).help(change.name.rawValue)
            default: EmptyView()
            }
            HStack {
                Button("Parent", systemImage: "arrow.up") { inspection.parent(for: selection) }.disabled(inspection.removed && row.id == inspection.root?.id).help("Select the parent element")
                Button("Refresh", systemImage: "arrow.clockwise") { inspection.read(.refresh, for: selection) }.disabled(inspection.removed).help("Read all capabilities and update the values")
                Menu("Copy", systemImage: "doc.on.doc") {
                    Button("Copy Metadata XML") { inspection.copy(.metadata, for: selection) }.disabled(inspection.sample == nil)
                    Button("Copy Sample XML") { inspection.copy(.sample, for: selection) }.disabled(!inspection.canRead)
                    Button("Copy Branch Metadata XML") { inspection.copy(.branch, for: selection) }.disabled(!inspection.canRead)
                }.fixedSize()
                Button("Open Branch as Root", systemImage: "rectangle.stack") { inspection.openBranch(for: selection) }.labelStyle(.iconOnly).disabled(!inspection.canReload).help(
                    "Start a hierarchy at this element")
            }.controlSize(.small).disabled(inspection.busy)
        }
    }

    // --- [ATTRIBUTES]

    @ViewBuilder private func fields(_ graph: Hierarchy<Element>, attribute: NSAccessibility.Attribute? = nil) -> some View {
        switch graph.rootNode {
        case let node?: observations(node.snapshot, attribute: attribute, graph: graph)
        case nil: warning("No node was returned.")
        }
    }

    @ViewBuilder private func observations(_ snapshot: ElementSnapshot<Element>, attribute: NSAccessibility.Attribute? = nil, graph: Hierarchy<Element>? = nil) -> some View {
        switch snapshot.canDisclose {
        case false: withheld(snapshot)
        case true:
            let selected = snapshot.observations.enumerated().filter { attribute == nil || $0.element.name == attribute }
            switch attribute {
            case let name? where selected.isEmpty: warning("\(name.rawValue) was not returned.")
            case nil:
                let failed = selected.filter(\.element.failed)
                let absent = selected.filter { !$0.element.hasValue && !$0.element.failed }
                DisclosureGroup("Diagnostics · \(failed.count) failed · \(absent.count) unavailable") {
                    VStack(alignment: .leading, spacing: 8) {
                        ForEach(failed, id: \.element.name) { index, entry in field(entry, explicit: false, failures: snapshot.referenceFailures[index] ?? []) }
                        switch graph?.rootNode?.error?.cause {
                        case .accessibility(let status)? where failed.contains(where: { $0.element.observation == .refused(status.code) }): EmptyView()
                        case let cause?: warning(String(describing: cause))
                        case nil: EmptyView()
                        }
                        graph?.rootNode.map { Text("Source · \($0.source.rawValue)").foregroundStyle(.secondary) }
                        switch graph?.limits {
                        case let limits? where !limits.isEmpty: Text("Limits · " + limits.map(\.rawValue).joined(separator: ", "))
                        default: EmptyView()
                        }
                        switch absent.isEmpty {
                        case false:
                            DisclosureGroup("Unavailable attributes (\(absent.count))") {
                                ForEach(absent, id: \.element.name) { index, entry in field(entry, explicit: false, failures: snapshot.referenceFailures[index] ?? []) }
                            }
                        case true: EmptyView()
                        }
                    }.font(.caption).frame(maxWidth: .infinity, alignment: .leading)
                }.font(.callout)
            default: EmptyView()
            }
            ForEach(selected.filter { $0.element.hasValue || attribute != nil }, id: \.element.name) { index, entry in
                field(entry, explicit: attribute != nil, failures: snapshot.referenceFailures[index] ?? [])
            }
        }
    }

    @ViewBuilder private func field(_ field: ElementSnapshot<Element>.Field, explicit: Bool, failures: [AccessibilityError]) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(field.name.rawValue).font(.caption.monospaced()).foregroundStyle(.secondary).textSelection(.enabled)
                field.count.map { Text("\($0) reported").font(.caption).foregroundStyle(.secondary) }
                switch field.failed && !explicit {
                case true:
                    Button("Retry") { inspection.read(.attribute(field.name), for: selection) }.controlSize(.mini).disabled(inspection.busy || !inspection.canRead).accessibilityLabel(
                        "Retry \(field.name.rawValue)")
                default: EmptyView()
                }
            }
            field.countError.map { warning("Count unavailable · \($0.cause)") }
            field.error.map { warning("Read failed · \($0.cause)") }
            switch field.observation {
            case .value(.list(let items)) where items.isEmpty && (field.count ?? 0) > 0: Text("No items captured").foregroundStyle(.secondary)
            case .value(let value): AttributeView(value: value, offset: field.offset)
            case .null: Text("Null")
            case .missing: warning("Missing reply")
            case .refused(let reason):
                let status = AccessibilityStatus(reason)
                let message = "\(status.name) (\(reason.rawValue))"
                switch reason {
                case .attributeUnsupported, .noValue: Text(message).foregroundStyle(.secondary)
                case .failure where explicit:
                    warning(message)
                    Text("The app did not return this attribute on its own. Other captured values remain available.").font(.caption)
                default:
                    warning(message)
                    status.recoverySuggestion.map { Text($0).font(.caption) }
                }
            case .unanswered: warning("Unanswered")
            case .malformed: warning("Malformed reply")
            }
            switch explicit {
            case true:
                HStack {
                    switch field.offset {
                    case 1...: Button("First Page") { inspection.read(.attribute(field.name), for: selection) }
                    default: EmptyView()
                    }
                    field.nextOffset(requesting: HierarchyCapture.pageSize).map { offset in Button("Next Page") { inspection.read(.attribute(field.name, offset: offset), for: selection) } }
                }.disabled(inspection.busy || !inspection.canRead)
            case false: EmptyView()
            }
            ForEach(failures.enumerated(), id: \.offset) { _, error in warning(String(describing: error.cause)) }
        }
    }

    @ViewBuilder private func withheld(_ snapshot: ElementSnapshot<Element>) -> some View {
        switch (snapshot.subrole, snapshot.values[.containsProtectedContent]) {
        case (.secureTextField, _), (_, .bool(true)?): warning("Protected content")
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

    @ViewBuilder private func capabilities(_ report: ElementMetadata) -> some View {
        switch inspection.canRead {
        case true:
            result("Attributes", report.attributeNames) { names in
                Menu("Read Attribute (\(names.count))", systemImage: "text.magnifyingglass") {
                    ForEach(names, id: \.self) { name in Button(name.rawValue) { inspection.read(.attribute(name), for: selection) } }
                }.disabled(names.isEmpty || inspection.busy)
            }
            switch (inspection.details.refreshed, inspection.sample?.limits.contains(.array)) {
            case (nil, true?): Button("Load All Capabilities") { inspection.read(.refresh, for: selection) }.disabled(inspection.busy)
            default: EmptyView()
            }
            result("Actions", report.actions) { advertised in
                DisclosureGroup("Actions (\(advertised.count))") {
                    ForEach(advertised, id: \.self) { name in
                        LabeledContent(name.rawValue) {
                            switch report.descriptions?[name] {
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
            switch report.settable {
            case .failure(let error)? where error.isAbsent: EmptyView()
            default: result(writable, report.settable) { value in LabeledContent(writable, value: String(value)).font(.caption) }
            }
            result("Parameterized attributes", report.parameterizedAttributeNames) { names in
                DisclosureGroup("Parameterized Attributes (\(names.count))") {
                    parameterControls(names)
                    ForEach(names, id: \.self) { name in CapturedText(text: name.rawValue) }
                }
            }
        default: EmptyView()
        }
    }

    @ViewBuilder private func parameterControls(_ names: [NSAccessibility.ParameterizedAttribute]) -> some View {
        let available = ElementInspection.Parameter.choices.filter { names.contains($0.id) }
        switch available.first {
        case let fallback?:
            let chosen = available.first { $0.id == parameter } ?? fallback
            Picker("Attribute", selection: Binding(get: { chosen.id }, set: { parameter = $0 })) { ForEach(available) { Text($0.id.rawValue).tag($0.id) } }
            ParameterEditor(parameter: chosen, selection: selection).id(chosen.id)
            inspection.details.response.flatMap { response in
                switch response.name {
                case chosen.id: response
                default: nil
                }
            }.map { response in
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

    private func input(_ name: String, text: Binding<String>) -> some View { LabeledContent(name) { TextField(name, text: text).labelsHidden().accessibilityLabel(Text(name)).frame(minWidth: 66) } }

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
            }.buttonStyle(.link).disabled(inspection.busy || !inspection.canRead || inspection.destroyed.contains(element))
        case .list(let items) where !items.isEmpty:
            DisclosureGroup("\(items.count) items") { ForEach(items.enumerated(), id: \.offset) { index, item in LabeledContent(String(offset + index)) { AttributeView(value: item) } } }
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
            case text.endIndex: Text(verbatim: text).textSelection(.enabled)
            default: DisclosureGroup(String(excerpt) + "…") { Text(verbatim: text).textSelection(.enabled) }
            }
            Button("Copy to This Mac", systemImage: "doc.on.doc") { [token = inspection.selection] in inspection.copy(.value(text), for: token) }.buttonStyle(.borderless).labelStyle(.iconOnly).help(
                "Copy this value to this Mac"
            ).disabled(inspection.busy || !inspection.canRead)
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension ElementSnapshot.Field {
    fileprivate var failed: Bool {
        switch observation {
        case .value(.malformed): true
        case .null, .refused(.attributeUnsupported), .refused(.noValue), .value: false
        default: true
        }
    }

    fileprivate var hasValue: Bool {
        switch observation {
        case .value(.malformed): false
        case .value: true
        default: false
        }
    }
}
