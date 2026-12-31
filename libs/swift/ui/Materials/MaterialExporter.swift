internal import AppKit
internal import Encoding
internal import Files
internal import Foundation
internal import Interface
internal import Materials
internal import Observation
internal import OrderedCollections
internal import Rendering
public import SwiftUI
internal import UniformTypeIdentifiers

// --- [TYPES] ---------------------------------------------------------------------------

extension EnvironmentValues { @Entry public var materialExportResolution: (minimum: Int, preferred: Int, estimate: Int) = (1024, 2048, 256) }

struct MaterialExporter: View {
    struct Delivery: Equatable, Sendable {
        let subject: MaterialSubject
        let meters: Float?
        let format: MaterialFormat
        let side: Int

        @MainActor func panel(for variant: String?, as ending: String) -> NSSavePanel {
            let panel = NSSavePanel()
            let types = format.extensions.compactMap { suffix in UTType(filenameExtension: suffix).flatMap { type in type.isDeclared && type.preferredFilenameExtension == suffix ? type : nil } }
            let distinct = Set(types.map(\.identifier)).count == format.extensions.count
            (panel.allowedContentTypes, panel.showsContentTypes, panel.isExtensionHidden) = (distinct ? types : [], distinct, false)
            panel.currentContentType = panel.allowedContentTypes.first { type in type.preferredFilenameExtension == ending }
            panel.nameFieldStringValue = "\(variant ?? String(localized: "Material", bundle: .module)).\(ending)"
            return panel
        }

        @concurrent func bake() async throws(RenderingError) -> MaterialBake {
            let program = try await subject.program
            try RenderingError.require(!Task.isCancelled && subject.isCurrent, .cancelled)
            return try MaterialBake(program, over: program.domain(spanning: meters ?? 0, texels: SIMD2(repeating: side)))
        }

        func outcomes(of bake: MaterialBake) async throws(RenderingError) -> [MaterialDelivery.Outcome]? {
            switch subject.library.deliveries[format.delivery] {
            case let delivery?: try await bake.outcomes(in: delivery)
            case nil: nil
            }
        }
    }

    @MainActor @Observable final class Operation {
        struct Receipt {
            let variant: String?
            let destination: URL?
            let outcome: Result<[URL], RenderingError>
        }

        private(set) var progress: Double?
        private(set) var receipt: Receipt?
        private(set) var measured: (delivery: Delivery, outcomes: [MaterialDelivery.Outcome]?)?

        var format = MaterialFormat.gltf { didSet { (oldValue != format ? detach : nil)?() } }
        var preferredEnding: String?
        var preferredSide: Int? { didSet { (oldValue != preferredSide ? detach : nil)?() } }
        var estimated: (delivery: Delivery, outcome: Result<[MaterialDelivery.Outcome]?, RenderingError>)?

        private var job: Task<Void, Never>?
        private var panel: NSSavePanel?
        private var presentation = UUID()

        var isActive: Bool { job != nil }

        func detach() { (presentation, progress, measured) = (UUID(), nil, nil) }

        func start(_ delivery: Delivery, of variant: String?, as ending: String, reporting report: @escaping @MainActor (Result<[URL], RenderingError>) -> Void) {
            switch job {
            case .some: ()
            case nil:
                presentation = UUID()
                let captured = Delivery(subject: delivery.subject.observed, meters: delivery.meters, format: delivery.format, side: delivery.side)
                job = Task { @MainActor [presentation] in
                    let panel = captured.panel(for: variant, as: ending)
                    self.panel = panel
                    let answer = Task.isCancelled ? NSApplication.ModalResponse.cancel : await panel.begin()
                    self.panel = nil
                    switch answer {
                    case .cancel: job = nil
                    case .OK:
                        let destination = panel.url
                        let outcome = await Result { () async throws(RenderingError) in
                            let url = try RenderingError.require(destination, or: .refused(.init(.absent, stating: String(localized: "No destination was selected", bundle: .module))))
                            return try await write(captured, to: url, for: presentation)
                        }
                        (job, progress, receipt) = (nil, nil, Receipt(variant: variant, destination: destination, outcome: outcome))
                        report(outcome)
                    default:
                        let error = RenderingError.refused(.init(.unfit, stating: String(localized: "The save panel closed unexpectedly", bundle: .module)))
                        (job, receipt) = (nil, Receipt(variant: variant, destination: nil, outcome: .failure(error)))
                    }
                }
            }
        }

        func cancel() {
            job?.cancel()
            panel?.cancel(nil)
        }

        func write(_ delivery: Delivery, to url: URL, for session: UUID? = nil) async throws(RenderingError) -> [URL] {
            let (endings, name) = (delivery.format.extensions, url.lastPathComponent)
            try RenderingError.require(
                endings.contains(url.pathExtension.lowercased()), .unsupported, at: url.path(percentEncoded: false),
                stating: String(localized: "\(name) must end on \(endings.formatted(.list(type: .or)))", bundle: .module))
            let bake = try await delivery.bake()
            let outcomes = try await delivery.outcomes(of: bake)
            try RenderingError.require(!Task.isCancelled && delivery.subject.isCurrent, .cancelled)
            measured = session == nil || session == presentation ? (delivery, outcomes) : measured
            return try await [url].withSecurityScope { () async throws(RenderingError) in
                try await bake.write(to: url) { @MainActor share in self.progress = self.isActive && session == self.presentation ? share : self.progress }
            }
        }
    }

    @Environment(\.theme) private var theme

    @Environment(\.materialExportResolution) private var resolution

    let design: MaterialDesign
    let meters: Float?
    let session: MaterialEditing.Session
    @Bindable var operation: Operation
    let report: @MainActor (Result<[URL], RenderingError>) -> Void

    var body: some View {
        let minimum = max(1, resolution.minimum)
        switch design.library.device?.maximumTexture2DExtent {
        case nil: MaterialFailure(error: RenderingError.unavailable(.commandQueue))
        case let limit? where limit < minimum: Text("The device supports up to \(limit) texels", bundle: .module)
        case let limit?:
            let sizes = sequence(first: minimum) { side in side <= limit / 2 ? side * 2 : nil }
            controls(for: Array(sizes), within: limit)
        }
    }

    private func controls(for resolutions: [Int], within limit: Int) -> some View {
        let preferred = max(1, operation.preferredSide ?? resolution.preferred)
        let side = resolutions.min { one, other in abs(one - preferred) < abs(other - preferred) } ?? limit
        let format = operation.format
        let ending = operation.preferredEnding.flatMap { ending in format.extensions.contains(ending) ? ending : nil } ?? format.extensions[0]
        let subject = session.subject(design)
        let (whole, sample) = (delivery(of: subject, side: side), delivery(of: subject, side: max(1, min(resolution.estimate, limit))))
        let measured = operation.measured.flatMap { found in found.delivery == whole ? found : nil }
        let estimate = operation.estimated.flatMap { found in found.delivery == sample ? found.outcome : nil }
        let shown: Result<[MaterialDelivery.Outcome]?, RenderingError>? = measured.map { found in .success(found.outcomes) } ?? estimate
        return VStack(alignment: .leading, spacing: theme.spacing.sm) {
            Picker(LocalizedStringResource("Format", bundle: .module), selection: $operation.format) {
                ForEach(MaterialFormat.allCases, id: \.self) { format in Text(verbatim: design.library.deliveries[format.delivery]?.title ?? format.extensions[0]).tag(format) }
            }
            Picker(LocalizedStringResource("File type", bundle: .module), selection: Binding(get: { ending }, set: { next in operation.preferredEnding = next })) {
                ForEach(format.extensions, id: \.self) { ending in Text(verbatim: ending).tag(ending) }
            }.disabled(format.extensions.count == 1)
            Picker(LocalizedStringResource("Resolution", bundle: .module), selection: Binding(get: { side }, set: { next in operation.preferredSide = next })) {
                ForEach(resolutions, id: \.self) { side in Text(side, format: .number.grouping(.never)).tag(side) }
            }
            switch shown {
            case .success(let outcomes?)?: MaterialFindings(outcomes: outcomes, side: measured == nil ? sample.side : side, isEstimate: measured == nil, library: design.library)
            case .success(nil)?: Text("Nothing states what this format keeps", bundle: .module)
            case .failure(let error)?:
                MaterialFailure(error: error, isBrief: true)
                Button(LocalizedStringResource("Retry", bundle: .module)) { operation.estimated = nil }
            case nil:
                ProgressView().controlSize(.small).task(id: sample) {
                    let found: Result<[MaterialDelivery.Outcome]?, RenderingError> =
                        switch design.library.deliveries[sample.format.delivery] {
                        case nil: .success(nil)
                        case .some: await Result { () async throws(RenderingError) in try await sample.outcomes(of: sample.bake()) }
                        }
                    operation.estimated = !Task.isCancelled && session.observe(design) == sample.subject ? (sample, found) : operation.estimated
                }
            }
            HStack {
                operation.progress.map { progress in ProgressView(value: progress) }
                operation.isActive ? Button(LocalizedStringResource("Cancel", bundle: .module), role: .cancel, action: operation.cancel) : nil
                Button(LocalizedStringResource("Export…", bundle: .module)) { operation.start(whole, of: session.document.variant, as: ending, reporting: report) }.disabled(operation.isActive)
            }
        }.padding(theme.spacing.md).frame(idealWidth: theme.panels.popoverIdealWidth)
    }

    private func delivery(of subject: MaterialSubject, side: Int) -> Delivery { Delivery(subject: subject, meters: meters, format: operation.format, side: side) }
}

private struct MaterialFindings: View {
    @Environment(\.theme) private var theme

    let outcomes: [MaterialDelivery.Outcome]
    let side: Int
    let isEstimate: Bool
    let library: MaterialLibrary

    var body: some View {
        let groups: [(title: LocalizedStringResource, fidelity: MaterialDelivery.Fidelity)] = [
            (LocalizedStringResource("Dropped", bundle: .module), .dropped), (LocalizedStringResource("Approximated", bundle: .module), .approximated),
            (LocalizedStringResource("Kept", bundle: .module), .kept)
        ]
        let findings = Dictionary(grouping: outcomes, by: \.rule.fidelity)
        VStack(alignment: .leading, spacing: theme.spacing.xs) {
            Text(isEstimate ? LocalizedStringResource("Estimated at \(side) texels", bundle: .module) : LocalizedStringResource("Measured at \(side) texels", bundle: .module)).font(
                theme.typography.callout)
            !isEstimate && outcomes.allSatisfy { outcome in outcome.rule.fidelity == .kept } ? Text("All applicable properties were kept", bundle: .module) : nil
            ScrollView {
                VStack(alignment: .leading, spacing: theme.spacing.xs) {
                    ForEach(groups, id: \.fidelity) { group in
                        let reasons = OrderedDictionary(grouping: findings[group.fidelity] ?? [], by: \.rule.reason)
                        reasons.isEmpty ? nil : Text(group.title).font(theme.typography.caption2)
                        ForEach(reasons.elements, id: \.key) { reason, outcomes in
                            VStack(alignment: .leading) {
                                ForEach(outcomes) { outcome in
                                    let rule = outcome.rule
                                    let details = [rule.as, rule.unit, rule.extension, rule.when?.rawValue, rule.conversion].compactMap(\.self)
                                    Text(verbatim: library.properties[outcome.property]?.name ?? "\(outcome.id)")
                                    details.isEmpty ? nil : Text(verbatim: details.formatted()).font(theme.typography.caption2).textSelection(.enabled)
                                }
                                reason.map { reason in Text(verbatim: reason).font(theme.typography.caption2) }
                            }.frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }
                }
            }.frame(maxHeight: theme.panels.choiceMaxHeight)
        }
    }
}
