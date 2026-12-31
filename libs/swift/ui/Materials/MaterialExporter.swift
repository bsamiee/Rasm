internal import AppKit
internal import Encoding
internal import Foundation
internal import Interface
internal import Materials
internal import Observation
internal import OrderedCollections
internal import Rendering
internal import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

struct MaterialExporter: View {
    struct Delivery: Equatable, Sendable {
        let subject: MaterialSubject
        let meters: Float?
        let format: MaterialFormat
        var side: Int

        @concurrent func bake() async throws(RenderingError) -> MaterialBake {
            let program = try await subject.program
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
            let destination: URL
            let outcome: Result<[URL], RenderingError>
        }

        private(set) var progress: Double?
        private(set) var receipt: Receipt?
        private(set) var measured: (delivery: Delivery, outcomes: [MaterialDelivery.Outcome]?)?

        private var job: Task<Void, Never>?

        var isActive: Bool { job != nil }

        func start(_ delivery: Delivery, of variant: String?, as ending: String, reporting report: @escaping @MainActor (Result<[URL], RenderingError>) -> Void) {
            job =
                job
                ?? Task {
                    let panel = NSSavePanel()
                    (panel.nameFieldStringValue, panel.isExtensionHidden) = ("\(variant ?? String(localized: "Material", bundle: .module)).\(ending)", false)
                    switch (await panel.begin(), panel.url) {
                    case (.OK, let url?):
                        let outcome = await Result { () async throws(RenderingError) in try await write(delivery, to: url) }
                        (job, progress, receipt) = (nil, nil, Receipt(variant: variant, destination: url, outcome: outcome))
                        report(outcome)
                    default: job = nil
                    }
                }
        }

        func cancel() { job?.cancel() }

        func write(_ delivery: Delivery, to url: URL) async throws(RenderingError) -> [URL] {
            let (endings, name) = (delivery.format.extensions, url.lastPathComponent)
            try RenderingError.require(
                endings.contains(url.pathExtension.lowercased()), .unsupported, at: name, stating: String(localized: "\(name) must end on \(endings.formatted(.list(type: .or)))", bundle: .module))
            let bake = try await delivery.bake()
            try RenderingError.require(delivery.subject.isCurrent, .cancelled)
            measured = (delivery, try await delivery.outcomes(of: bake))
            return try await bake.write(to: url) { @MainActor share in self.progress = self.isActive ? share : nil }
        }
    }

    private struct Attempt: Equatable {
        let delivery: Delivery
        let number: Int
    }

    @Environment(\.theme) private var theme

    @State private var format = MaterialFormat.gltf
    @State private var preferredEnding = MaterialFormat.gltf.extensions[0]
    @State private var preferredSide = 2048
    @State private var estimated: (delivery: Delivery, outcome: Result<[MaterialDelivery.Outcome]?, RenderingError>)?
    @State private var attempt = 0

    let design: MaterialDesign
    let meters: Float?
    let session: MaterialEditing.Session
    let operation: Operation
    let report: @MainActor (Result<[URL], RenderingError>) -> Void

    var body: some View {
        switch design.library.device?.maximumTexture2DExtent {
        case nil: MaterialFailure(error: RenderingError.unavailable(.commandQueue))
        case let limit?: controls(for: Array(sequence(first: 1024) { side in side * 2 }.prefix { side in side <= limit }))
        }
    }

    private func controls(for resolutions: [Int]) -> some View {
        let side = resolutions.last { resolution in resolution <= preferredSide } ?? 0
        let ending = format.extensions.contains(preferredEnding) ? preferredEnding : format.extensions[0]
        let subject = MaterialSubject.design(design, session.revision)
        let (whole, sample) = (delivery(of: subject, side: side), delivery(of: subject))
        let measured = operation.measured.flatMap { found in found.delivery == whole ? found : nil }
        let estimate = estimated.flatMap { found in found.delivery == sample ? found.outcome : nil }
        let shown: Result<[MaterialDelivery.Outcome]?, RenderingError>? = measured.map { found in .success(found.outcomes) } ?? estimate
        return VStack(alignment: .leading, spacing: theme.spacing.sm) {
            Picker(LocalizedStringResource("Format", bundle: .module), selection: $format) {
                ForEach(MaterialFormat.allCases, id: \.self) { format in Text(verbatim: design.library.deliveries[format.delivery]?.title ?? format.extensions[0]).tag(format) }
            }
            Picker(LocalizedStringResource("File type", bundle: .module), selection: Binding(get: { ending }, set: { next in preferredEnding = next })) {
                ForEach(format.extensions, id: \.self) { ending in Text(verbatim: ending).tag(ending) }
            }.disabled(format.extensions.count == 1)
            Picker(LocalizedStringResource("Resolution", bundle: .module), selection: Binding(get: { side }, set: { next in preferredSide = next })) {
                ForEach(resolutions, id: \.self) { side in Text(side, format: .number.grouping(.never)).tag(side) }
            }
            switch shown {
            case .success(let outcomes?)?: MaterialFindings(outcomes: outcomes, side: measured == nil ? sample.side : side, isEstimate: measured == nil, library: design.library)
            case .success(nil)?: Text("Nothing states what this format keeps", bundle: .module)
            case .failure(let error)?:
                MaterialFailure(error: error, isBrief: true)
                Button(LocalizedStringResource("Retry", bundle: .module)) { (estimated, attempt) = (nil, attempt + 1) }
            case nil: ProgressView().controlSize(.small)
            }
            HStack {
                operation.progress.map { progress in ProgressView(value: progress) }
                operation.isActive ? Button(LocalizedStringResource("Cancel", bundle: .module), role: .cancel, action: operation.cancel) : nil
                Button(LocalizedStringResource("Export…", bundle: .module)) {
                    operation.start(delivery(of: session.observe(design), side: side), of: session.document.variant, as: ending, reporting: report)
                }.disabled(operation.isActive || side == 0)
            }
        }.padding(theme.spacing.md).frame(width: 360).task(id: Attempt(delivery: sample, number: attempt)) {
            let found = await Result { () async throws(RenderingError) in try await sample.outcomes(of: sample.bake()) }
            estimated = Task.isCancelled ? estimated : (sample, found)
        }
    }

    private func delivery(of subject: MaterialSubject, side: Int = 256) -> Delivery { Delivery(subject: subject, meters: meters, format: format, side: side) }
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
        VStack(alignment: .leading, spacing: theme.spacing.xs) {
            Text(isEstimate ? LocalizedStringResource("Estimated at \(side) texels", bundle: .module) : LocalizedStringResource("Measured at \(side) texels", bundle: .module)).font(
                theme.typography.callout)
            ScrollView {
                VStack(alignment: .leading, spacing: theme.spacing.xs) {
                    ForEach(groups, id: \.fidelity) { group in
                        let reasons = OrderedDictionary(grouping: outcomes.filter { outcome in outcome.rule.fidelity == group.fidelity }, by: \.rule.reason)
                        reasons.isEmpty ? nil : Text(group.title).font(theme.typography.caption2)
                        ForEach(reasons.elements, id: \.key) { reason, outcomes in
                            VStack(alignment: .leading) {
                                Text(verbatim: outcomes.map { outcome in library.properties[outcome.property]?.name ?? "\(outcome.id)" }.formatted())
                                reason.map { reason in Text(verbatim: reason).font(theme.typography.caption2) }
                            }.frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }
                }
            }.frame(maxHeight: 240)
        }
    }
}
