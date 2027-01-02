internal import AppKit
internal import Concurrency
internal import Encoding
internal import Files
internal import Foundation
internal import Interface
public import Materials
internal import MemberwiseInit
internal import Observation
internal import OrderedCollections
internal import Rendering
public import SwiftUI
internal import UniformTypeIdentifiers

// --- [TYPES] ---------------------------------------------------------------------------

extension MaterialEditor {
    @MemberwiseInit(.public) public struct Export: Equatable, Sendable {
        public var format: MaterialFormat = .gltf
        public var minimum: Int = 1024
        public var preferred: Int = 2048
        public var estimate: Int = 256
        public var maximum: Int = .max
        public var profile: TextureProfile? = nil
    }
}

extension EnvironmentValues { @Entry public var materialExportOptions = MaterialEditor.Export() }

struct MaterialExporter: View {
    enum Output: Hashable, Sendable {
        case document(MaterialFormat)
        case textures(TextureProfile)

        func require(_ url: URL, at destination: Destination?) throws(RenderingError) {
            switch self {
            case .document(let format):
                let chosen = MaterialFormat.Container(url)
                try RenderingError.require(
                    chosen?.format == format && (destination == nil || chosen == destination?.container), .unsupported, at: url.path(percentEncoded: false),
                    stating: String(localized: "\(url.lastPathComponent) must end in \(destination?.container?.rawValue ?? format.extensions.formatted(.list(type: .or)))", bundle: .module))
            case .textures(let profile):
                let target = destination ?? Destination(stem: profile.name, container: nil)
                try RenderingError.require(target.container == nil && target.acceptsName, .parameters)
            }
        }

        func hash(into hasher: inout Hasher) {
            switch self {
            case .document(let format): hasher.combine(format)
            case .textures(let profile): hasher.combine(profile.name)
            }
        }
    }

    struct Findings: Sendable {
        let delivery: Delivery
        let outcomes: [MaterialDelivery.Outcome]?
        let embedded: [MaterialDelivery.Outcome]?
    }

    struct Delivery: Equatable, Sendable {
        static let minimumTileSide = 10

        let subject: MaterialSubject
        let meters: Float?
        let output: Output
        let side: Int

        @concurrent func bake() async throws(RenderingError) -> MaterialBake {
            let program = try await subject.program
            try RenderingError.checkCancellation()
            return try MaterialBake(program, over: program.domain(spanning: meters ?? 0, texels: SIMD2(repeating: side)))
        }

        @concurrent func findings(on prepare: @Sendable @autoclosure () async throws(RenderingError) -> MaterialBake) async throws(RenderingError) -> Findings {
            let deliveries = subject.library.deliveries
            switch output {
            case .textures(let profile):
                let outcomes = deliveries["textures"] == nil ? nil : try await prepare().outcomes(in: profile)
                return Findings(delivery: self, outcomes: outcomes, embedded: nil)
            case .document(let format):
                let primary = deliveries[format.rawValue]
                let embedded = format == .usd ? deliveries[MaterialFormat.materialX.rawValue] : nil
                let bake = primary == nil && embedded == nil ? nil : try await prepare()
                func outcomes(_ rule: MaterialDelivery?) async throws(RenderingError) -> [MaterialDelivery.Outcome]? {
                    switch rule {
                    case let rule?: try await bake?.outcomes(in: rule)
                    case nil: nil
                    }
                }
                return try await Findings(delivery: self, outcomes: outcomes(primary), embedded: outcomes(embedded))
            }
        }

        @concurrent func measured() async throws(RenderingError) -> (MaterialBake, Findings) {
            let bake = try await bake()
            let findings = try await findings(on: bake)
            try RenderingError.require(!Task.isCancelled && subject.isCurrent, .cancelled)
            return (bake, findings)
        }
    }

    struct Destination: Equatable, Sendable {
        let stem: String
        let container: MaterialFormat.Container?

        var usesFolder: Bool {
            switch container {
            case .glb, .usdz, .exr: false
            case .gltf, .usda, .usdc, .mtlx, nil: true
            }
        }

        var acceptsName: Bool { !usesFolder || !stem.isEmpty && !stem.contains("/") && !stem.utf8.contains(0) }
        var name: String { container.map { type in "\(stem).\(type.rawValue)" } ?? stem }

        func url(in selected: URL) -> URL { usesFolder && container != nil ? selected.appending(component: name, directoryHint: .notDirectory) : selected }
    }

    @MainActor @Observable final class Operation {
        struct Receipt {
            let variant: String?
            let destination: URL?
            let outcome: Result<[URL], RenderingError>
        }

        @MainActor @Observable final class Measurement {
            let delivery: Delivery
            var share: Double?
            var outcome: Result<Findings, RenderingError>?

            init(_ delivery: Delivery) { self.delivery = delivery }

            func write(to url: URL, at destination: Destination? = nil) async throws(RenderingError) -> [URL] {
                try delivery.output.require(url, at: destination)
                let (bake, findings) = try await delivery.measured()
                outcome = .success(findings)
                let progress: @Sendable (Double) async -> Void = { @MainActor [weak self] share in self?.share = share }
                return switch delivery.output {
                case .document: try await bake.write(to: url, progress: progress)
                case .textures(let profile): try await bake.write(profile, to: url, named: destination?.stem ?? profile.name, progress: progress)
                }
            }
        }

        private(set) var receipt: Receipt?
        var measured: Findings? { measurement?.outcome?.success }
        var progress: Measurement? { job == nil ? nil : measurement }
        var isActive: Bool { choosing != nil || job != nil }

        var preferredOutput: Output?
        var preferredContainer: MaterialFormat.Container?
        var preferredSide: Int?
        var estimated: Measurement?

        private var measurement: Measurement?
        fileprivate var choosing: (panel: NSSavePanel, close: NotificationCenter.ObservationToken, present: @MainActor () async -> Void)?
        private(set) var job: Task<Void, Never>?

        isolated deinit { dismissPanel() }

        func estimate(_ sample: Delivery, for design: MaterialDesign, in session: MaterialEditing.Session) async {
            let request = Measurement(sample)
            estimated = request
            let result = await Result { () async throws(RenderingError) in try await sample.findings(on: try await sample.bake()) }
            let current = !Task.isCancelled && estimated === request
            let source = current ? await session.observe(design) : nil
            request.outcome = source == sample.subject ? result : nil
        }

        func detach() {
            estimated = nil
            detachMeasurement()
        }

        func detachMeasurement() {
            measurement = nil
            dismissPanel()
        }

        private func dismissPanel() { choosing.take()?.panel.cancel(nil) }

        func cancel() {
            dismissPanel()
            job?.cancel()
        }

        private func sheet(for destination: Destination, in window: NSWindow) -> (NSSavePanel, NotificationCenter.ObservationToken) {
            let panel: NSSavePanel
            switch destination.container {
            case let container? where !destination.usesFolder:
                panel = NSSavePanel()
                let type = UTType(filenameExtension: container.rawValue)
                panel.allowedContentTypes = type.flatMap { type in type.preferredFilenameExtension == container.rawValue ? [type] : nil } ?? []
                (panel.nameFieldStringValue, panel.isExtensionHidden, panel.showsTagField) = (destination.name, false, false)
            default:
                panel = NSOpenPanel()
                panel.allowedContentTypes = [.folder]
                panel.prompt = String(localized: "Export material", bundle: .module)
                panel.message = String(localized: "Choose a folder for \(destination.name). Files with matching names will be replaced.", bundle: .module)
            }
            let close = NotificationCenter.default.addObserver(of: window, for: NSWindow.WillCloseMessage.self) { [weak self] _ in self?.dismissPanel() }
            return (panel, close)
        }

        func start(_ delivery: Delivery, of variant: String?, at destination: Destination, in window: NSWindow, reporting report: @escaping @MainActor (Result<[URL], RenderingError>) -> Void) {
            let choice = isActive ? nil : sheet(for: destination, in: window)
            choosing =
                choice.map { panel, close in
                    (
                        panel, close,
                        { @MainActor [weak self] in
                            let answer = self?.choosing?.panel === panel ? await panel.beginSheetModal(for: window) : .cancel
                            let selected = answer == .OK ? panel.url : nil
                            switch self {
                            case let owner? where owner.choosing?.panel === panel:
                                owner.choosing = nil
                                let request = Measurement(delivery)
                                owner.measurement = selected == nil ? owner.measurement : request
                                owner.answer(
                                    answer, selected: selected, at: destination, of: variant, writing: { url async throws(RenderingError) in try await request.write(to: url, at: destination) },
                                    reporting: report)
                                await owner.job?.value
                            default: selected?.stopAccessingSecurityScopedResource()
                            }
                        }
                    )
                } ?? choosing
        }

        func answer(
            _ answer: NSApplication.ModalResponse, selected: URL?, at destination: Destination, of variant: String?, writing write: @escaping @MainActor (URL) async throws(RenderingError) -> [URL],
            reporting report: @escaping @MainActor (Result<[URL], RenderingError>) -> Void
        ) {
            let url = selected.map(destination.url)
            @MainActor func finish(_ outcome: Result<[URL], RenderingError>) {
                (job, receipt) = (nil, Receipt(variant: variant, destination: url, outcome: outcome))
                report(outcome)
            }
            switch (answer, url) {
            case (.cancel, _): break
            case (.OK, let target?):
                job = Task { @MainActor in
                    let outcome = await Result { () async throws(RenderingError) in try await write(target) }
                    selected?.stopAccessingSecurityScopedResource()
                    finish(outcome)
                }
            case (.OK, nil): finish(.failure(.refused(.init(.absent, stating: String(localized: "No destination was selected", bundle: .module)))))
            default: report(.failure(.refused(.init(.unfit, stating: String(localized: "The save panel closed unexpectedly", bundle: .module)))))
            }
        }

        func write(_ delivery: Delivery, to url: URL) async throws(RenderingError) -> [URL] {
            let request = Measurement(delivery)
            measurement = isActive ? measurement : request
            return try await [url].withSecurityScope { () async throws(RenderingError) in try await request.write(to: url) }
        }
    }

    @Environment(\.theme) private var theme
    @Environment(\.materialExportOptions) private var options
    @Environment(\.windowObserver) private var host

    @State private var anchor: WindowObserver?
    @State private var stem: String?

    let design: MaterialDesign
    let meters: Float?
    let session: MaterialEditing.Session
    @Bindable var operation: Operation
    let report: @MainActor (Result<[URL], RenderingError>) -> Void

    var body: some View {
        let minimum = max(Delivery.minimumTileSide, options.minimum)
        switch design.library.device?.maximumTexture2DExtent {
        case nil: MaterialFailure(error: RenderingError.unavailable(.commandQueue))
        case let limit? where limit < minimum: Text("The device supports up to \(limit) texels", bundle: .module)
        case .some where options.maximum < minimum: Text("No resolution fits the export limits", bundle: .module)
        case let limit?: controls(within: minimum...min(limit, options.maximum))
        }
    }

    private func controls(within limits: ClosedRange<Int>) -> some View {
        let profiles = design.library.profiles
        let standard = options.profile.map(Output.textures) ?? .document(options.format)
        let documents = MaterialFormat.allCases.map(Output.document)
        let choices = OrderedSet(documents + profiles.values.map(Output.textures) + [standard])
        let output: Output =
            switch operation.preferredOutput {
            case .document(let format)?: .document(format)
            case .textures(let profile)? where profile != options.profile: profiles[profile.name].map(Output.textures) ?? standard
            default: standard
            }
        let containers: [MaterialFormat.Container] =
            switch output {
            case .document(let format): format.containers
            case .textures: []
            }
        let preferred = operation.preferredContainer
        let container = containers.first { $0 == preferred } ?? containers.first
        let side = $operation.preferredSide[dynamicMember: \.[default: options.preferred][within: limits]]
        let name = $stem[dynamicMember: \.[default: session.document.variant ?? String(localized: "Material", bundle: .module)]]
        let destination = Destination(stem: name.wrappedValue, container: container)
        let fileName = destination.usesFolder ? name : nil
        let subject = session.subject(design)
        func delivery(_ side: Int) -> Delivery { Delivery(subject: subject, meters: meters, output: output, side: side) }
        let whole = delivery(side.wrappedValue)
        let sample = delivery(options.estimate[within: Delivery.minimumTileSide...whole.side])
        let selection = Binding(get: { output }, set: { next in operation.preferredOutput = next })
        return VStack(alignment: .leading, spacing: theme.spacing.sm) {
            Picker(LocalizedStringResource("Format", bundle: .module), selection: selection) {
                ForEach(choices, id: \.self) { choice in
                    switch choice {
                    case .document(let format): Text(verbatim: design.library.deliveries[format.rawValue]?.title ?? format.containers.first?.rawValue ?? format.rawValue)
                    case .textures(let profile):
                        HStack {
                            Text("Textures · \(profile.name)", bundle: .module)
                            profiles[profile.name] == profile ? nil : Text("Custom", bundle: .module)
                        }
                    }
                }
            }
            switch output {
            case .document:
                Picker(LocalizedStringResource("File type", bundle: .module), selection: Binding(get: { container }, set: { next in operation.preferredContainer = next })) {
                    ForEach(containers, id: \.self) { type in Text(verbatim: type.rawValue) }
                }.disabled(containers.count == 1)
            case .textures(let profile): ScrollView(.horizontal) { Text(verbatim: profile.files.map(\.suffix).formatted()).font(theme.typography.caption2).textSelection(.enabled) }
            }
            fileName.map { name in
                TextField(text: name) { Text("File name", bundle: .module) }.textFieldStyle(.framed).fieldValidation(
                    destination.acceptsName ? .valid : .invalid(Text("Enter a file name without a slash", bundle: .module)))
            }
            resolution(side, within: limits)
            findings(for: whole, estimating: sample)
            actions(for: whole, at: destination)
        }.padding(theme.spacing.md).frame(idealWidth: theme.panels.popoverIdealWidth).observeWindow(onChange: { window in
            anchor = window.map { window in WindowObserver.observing(window.parent ?? window) }
        }).task(id: ObjectIdentifier(design)) { await session.observe(design) }.onChange(of: whole) { operation.detachMeasurement() }.onChange(of: destination) { operation.detachMeasurement() }
            .onChange(of: session.document.identity) { stem = nil }
    }

    private func resolution(_ side: Binding<Int>, within limits: ClosedRange<Int>) -> some View {
        let title = LocalizedStringResource("Resolution", bundle: .module)
        let sizes = sequence(first: limits.lowerBound) { side in side <= limits.upperBound / 2 ? side * 2 : nil }
        let presets = Set(sizes).union([limits.upperBound, options.preferred[within: limits]]).sorted()
        let range = Double(limits.lowerBound)...Double(limits.upperBound)
        return HStack {
            Menu(title) {
                ForEach(presets, id: \.self) { size in
                    Button {
                        side.wrappedValue = size
                    } label: {
                        Text(size, format: .number.grouping(.never))
                    }
                }
            }
            switch NumericScale(in: range, position: .linear, stops: .grid(1)) {
            case let scale?: NumberField(title, value: side.real, scale: scale, format: FloatingPointFormatStyle<Double>.number.grouping(.never)).undoable(nil)
            case nil: Text(side.wrappedValue, format: .number.grouping(.never))
            }
        }.disabled(limits.lowerBound == limits.upperBound)
    }

    @ContentBuilder private func findings(for whole: Delivery, estimating sample: Delivery) -> some View {
        let measured = operation.measured.flatMap { found in found.delivery == whole ? found : nil }
        let estimate = operation.estimated.flatMap { found in found.delivery == sample ? found.outcome : nil }
        switch (sample.subject, measured, estimate) {
        case (.design(_, nil), _, _): ProgressView { Text("Preparing material", bundle: .module) }.controlSize(.small)
        case (_, let found?, _), (_, nil, .success(let found)?): MaterialFindings(findings: found, isEstimate: measured == nil)
        case (_, nil, _) where operation.progress?.delivery == whole: EmptyView()
        case (_, nil, .failure(let error)?):
            MaterialFailure(error: error, isBrief: true)
            Button(LocalizedStringResource("Retry", bundle: .module)) { operation.estimated = nil }
        case (_, nil, nil): ProgressView { Text("Estimating fidelity", bundle: .module) }.controlSize(.small).task(id: sample) { await operation.estimate(sample, for: design, in: session) }
        }
    }

    private func actions(for whole: Delivery, at destination: Destination) -> some View {
        let owner = host?.window == nil ? anchor : host
        let active = operation.isActive
        let progress = operation.progress.flatMap { $0.delivery == whole ? $0 : nil }
        let ready =
            switch whole.subject {
            case .design(_, nil): false
            default: destination.acceptsName
            }
        return HStack {
            progress.map { ProgressView(value: $0.share).accessibilityLabel(Text("Export material", bundle: .module)) }
            active ? Button(LocalizedStringResource("Cancel", bundle: .module), role: .cancel, action: operation.cancel) : nil
            Button(LocalizedStringResource("Export…", bundle: .module)) {
                switch owner?.window {
                case let window? where ready && session.subject(design) == whole.subject: operation.start(whole, of: session.document.variant, at: destination, in: window, reporting: report)
                default: ()
                }
            }.disabled(active || !ready || owner?.window == nil).task(id: operation.choosing?.panel) { [choice = operation.choosing] in await choice?.present() }
        }
    }
}

extension MaterialExporter.Delivery {
    init(subject: MaterialSubject, meters: Float?, format: MaterialFormat, side: Int) { self.init(subject: subject, meters: meters, output: .document(format), side: side) }
}

private struct MaterialFindings: View {
    @Environment(\.theme) private var theme

    let findings: MaterialExporter.Findings
    let isEstimate: Bool

    var body: some View {
        let side = findings.delivery.side
        let library = findings.delivery.subject.library
        switch (findings.outcomes, findings.embedded) {
        case (nil, nil): Text("Nothing states what this format keeps", bundle: .module)
        default:
            Text(isEstimate ? LocalizedStringResource("Estimated at \(side) texels", bundle: .module) : LocalizedStringResource("Measured at \(side) texels", bundle: .module)).font(
                theme.typography.callout)
            ScrollView {
                VStack(alignment: .leading, spacing: theme.spacing.xs) {
                    switch findings.delivery.output {
                    case .document(.usd):
                        Text(verbatim: library.deliveries[MaterialFormat.usd.rawValue]?.title ?? MaterialFormat.usd.rawValue).font(theme.typography.callout)
                        rows(findings.outcomes, in: library)
                        Text(verbatim: library.deliveries[MaterialFormat.materialX.rawValue]?.title ?? MaterialFormat.materialX.rawValue).font(theme.typography.callout)
                        rows(findings.embedded, in: library)
                    default: rows(findings.outcomes, in: library)
                    }
                }.frame(maxWidth: .infinity, alignment: .leading).textSelection(.enabled)
            }.frame(maxHeight: theme.panels.choiceMaxHeight)
        }
    }

    @ContentBuilder private func rows(_ outcomes: [MaterialDelivery.Outcome]?, in library: MaterialLibrary) -> some View {
        let groups: [(title: LocalizedStringResource, fidelity: MaterialDelivery.Fidelity)] = [
            (LocalizedStringResource("Dropped", bundle: .module), .dropped), (LocalizedStringResource("Approximated", bundle: .module), .approximated),
            (LocalizedStringResource("Kept", bundle: .module), .kept)
        ]
        switch outcomes {
        case nil: Text("Nothing states what this format keeps", bundle: .module)
        case let outcomes? where outcomes.isEmpty: Text("No applicable properties", bundle: .module)
        case let outcomes?:
            let grouped = Dictionary(grouping: outcomes, by: \.rule.fidelity)
            !isEstimate && grouped.count == 1 && grouped[.kept] != nil ? Text("All applicable properties were kept", bundle: .module) : nil
            ForEach(groups, id: \.fidelity) { group in
                let reasons = OrderedDictionary(grouping: grouped[group.fidelity] ?? [], by: \.rule.reason)
                reasons.isEmpty ? nil : Text(group.title).font(theme.typography.caption2)
                ForEach(reasons.elements, id: \.key) { reason, rows in
                    VStack(alignment: .leading) {
                        ForEach(rows) { outcome in
                            let rule = outcome.rule
                            let details = [rule.as, rule.unit, rule.extension, rule.when?.rawValue, rule.conversion].compactMap(\.self)
                            Text(verbatim: library.properties[outcome.property]?.name ?? "\(outcome.id)")
                            details.isEmpty ? nil : Text(verbatim: details.formatted()).font(theme.typography.caption2)
                        }
                        reason.map { reason in Text(verbatim: reason).font(theme.typography.caption2) }
                    }
                }
            }
        }
    }
}
