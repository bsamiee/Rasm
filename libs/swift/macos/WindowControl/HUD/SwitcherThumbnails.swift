internal import CasePaths
internal import Concurrency
internal import Containers
internal import CoreGraphics
internal import Desktop
internal import Encoding
internal import Foundation
internal import Observation
internal import Privacy
internal import Processes
internal import Tagged
internal import WindowServer

// --- [TYPES] ---------------------------------------------------------------------------

struct SwitcherThumbnail: Hashable, Sendable {
    enum Quality: CaseIterable, Sendable {
        case preview
        case tile

        func largestPixelDimension(in configuration: SwitcherConfiguration) -> CGFloat {
            switch self {
            case .preview: configuration.previewMaxPixelDimension
            case .tile: configuration.tileMaxPixelDimension
            }
        }
    }

    struct Source: Hashable, Sendable {
        let target: SwitcherCandidate.Target
        let window: WindowSnapshot
        let display: Display?
        let scale: CGFloat

        init(_ window: WindowSnapshot, on display: Display?, scale: CGFloat) {
            target = SwitcherCandidate.window(window).target
            self.window = window.with { window in (window.mruRank, window.stackingOrder, window.opacity) = (0, 0, 1) }
            (self.display, self.scale) = (display, scale)
        }

        var bounds: CGRect { window.frame }

        var isCurrent: Bool { display?.isRetired != true }
    }

    struct Slot: Hashable, Sendable {
        let target: SwitcherCandidate.Target
        let quality: Quality
    }

    let source: Source
    let longestSide: Int
    let quality: Quality

    var slot: Slot { Slot(target: source.target, quality: quality) }

    init?(source: Source, box: CGSize, at displayScale: CGFloat, quality: Quality, configuration: SwitcherConfiguration) {
        let fit = min(box.width / source.bounds.width, box.height / source.bounds.height)
        let dimension = max(source.bounds.width, source.bounds.height) * fit * displayScale
        let limit = min(quality.largestPixelDimension(in: configuration), dimension.rounded(.up)).rounded(.down)
        switch Int(exactly: limit) {
        case let side? where dimension.isFinite && side > 0 && !source.bounds.isEmpty:
            longestSide = side
            (self.source, self.quality) = (source, quality)
        default: return nil
        }
    }

    fileprivate func accepts(_ image: CGImage, bounds: CGRect, children: [CGWindowID]) -> Bool {
        let tolerance = 1 / max(1, source.scale)
        let containsWindow = bounds.insetBy(dx: -tolerance, dy: -tolerance).contains(source.bounds)
        let expectedBounds = !children.isEmpty || source.bounds.insetBy(dx: -tolerance, dy: -tolerance).contains(bounds)
        return containsWindow && expectedBounds
            && fittedPixelSize(for: bounds, at: source.scale, longestSide: longestSide).map { expected in abs(image.width - expected.width) <= 1 && abs(image.height - expected.height) <= 1 } == true
    }
}

struct SwitcherThumbnailDemand: Equatable {
    struct Limits: Equatable {
        let tiles: Int
        let bytes: Int
        let previewDelay: Duration
    }

    let session: UInt64
    let sources: Set<SwitcherThumbnail.Source>
    let requests: [SwitcherThumbnail]
    let limits: Limits
}

@MainActor @Observable final class SwitcherThumbnails {
    @CasePathable @dynamicMemberLookup enum Outcome: Sendable {
        case captured(CGImage)
        case noFrame
        case noPermission
    }

    @MainActor @Observable final class Picture { fileprivate(set) var outcome: Outcome? }

    private(set) var missing: PrivacyError?

    var isDenied: Bool { missing?.isRefusal == true }

    @ObservationIgnored private let clock: any Clock<Duration>
    @ObservationIgnored private var pictures: [SwitcherThumbnail.Slot: Picture] = [:]
    @ObservationIgnored private var held = BoundedCache<SwitcherThumbnail.Slot, (request: SwitcherThumbnail, bytes: Int)>()
    @ObservationIgnored private var failed: Set<SwitcherThumbnail> = []
    @ObservationIgnored private var demand: (value: SwitcherThumbnailDemand, list: @Sendable () async -> @Sendable (SwitcherThumbnail) async throws(PrivacyError) -> Outcome)?
    @ObservationIgnored private var running: [SwitcherThumbnail.Quality: (id: UUID, request: SwitcherThumbnail, task: Task<Void, any Error>)] = [:]
    @ObservationIgnored private var listing: (sources: Set<SwitcherThumbnail.Source>, capture: Task<@Sendable (SwitcherThumbnail) async throws(PrivacyError) -> Outcome, Never>)?
    @ObservationIgnored private var asked: UInt64?

    init(clock: any Clock<Duration> = ContinuousClock()) { self.clock = clock }

    func picture(of target: SwitcherCandidate.Target, _ quality: SwitcherThumbnail.Quality) -> Picture {
        let slot = SwitcherThumbnail.Slot(target: target, quality: quality)
        let picture = pictures[slot] ?? Picture()
        pictures[slot] = picture
        return picture
    }

    // --- [DEMAND]

    func access(for next: SwitcherThumbnailDemand, requesting isRequesting: Bool) async -> PrivacyError? {
        let missing = next.requests.isEmpty ? nil : await Permission.screenCapture.reading()
        let isUndecided = missing?.is(\.notDetermined) == true
        let asks = isUndecided && isRequesting && asked != next.session
        asked = asks ? next.session : isUndecided ? asked : nil
        return asks ? await Permission.request([.screenCapture]).first : missing
    }

    func update(_ next: SwitcherThumbnailDemand, missing: PrivacyError?, listing list: @escaping @Sendable () async -> @Sendable (SwitcherThumbnail) async throws(PrivacyError) -> Outcome) {
        switch demand?.value {
        case let current? where current.session == next.session && current.limits == next.limits: ()
        case .some, nil:
            forget()
            held = BoundedCache(capacity: min(next.limits.tiles, Int.max - 1) + 1, costLimit: next.limits.bytes) { slot, picture in (picture.bytes, slot.quality == .preview) }
        }
        let wanted = (requests: Set(next.requests), slots: Set(next.requests.lazy.map(\.slot)))
        let obsolete = Set(demand?.value.sources.subtracting(next.sources).map(\.target) ?? [])
        demand = (next, list)
        self.missing = missing
        running.filter { _, job in !wanted.requests.contains(job.request) }.keys.forEach(cancel)
        let isObsolete = listing.map { current in running.isEmpty && (!failed.isEmpty || next.requests.isEmpty || !current.sources.isSuperset(of: next.sources)) } == true
        (isObsolete ? listing.take() : nil)?.capture.cancel()
        failed.formIntersection(wanted.requests)
        let removed = obsolete.subtracting(next.sources.map(\.target))
        pictures.keys.filter { slot in obsolete.contains(slot.target) || (slot.quality == .preview && !wanted.slots.contains(slot)) }.forEach { slot in
            held.removeValue(forKey: slot)
            pictures[slot]?.outcome = nil
            pictures[slot] = removed.contains(slot.target) ? nil : pictures[slot]
        }
        next.requests.forEach { request in _ = held[request.slot] }
        switch missing {
        case .some:
            forget()
            next.requests.forEach { request in picture(of: request.source.target, request.quality).outcome = isDenied ? .noPermission : .noFrame }
        case nil: ()
        }
        SwitcherThumbnail.Quality.allCases.forEach(advance)
    }

    func reset(session: UInt64) {
        switch demand?.value.session {
        case session:
            forget()
            (demand, missing, pictures) = (nil, nil, [:])
        default: ()
        }
    }

    private func cancel(_ quality: SwitcherThumbnail.Quality) { running.removeValue(forKey: quality)?.task.cancel() }

    private func forget() {
        SwitcherThumbnail.Quality.allCases.forEach(cancel)
        listing.take()?.capture.cancel()
        clear(pictures.keys)
        held.removeAll()
        failed = []
    }

    private func clear(_ slots: some Sequence<SwitcherThumbnail.Slot>) { slots.forEach { slot in pictures[slot]?.outcome = nil } }

    // --- [CAPTURE]

    private func advance(_ quality: SwitcherThumbnail.Quality) {
        let isIdle = running[quality] == nil && missing == nil
        let next = isIdle ? demand?.value.requests.first { request in request.quality == quality && held.peek(request.slot)?.request != request && !failed.contains(request) } : nil
        running[quality] =
            next.map { request in
                let id = UUID()
                return (
                    id, request,
                    Task(priority: quality == .preview ? .userInitiated : .utility) { [weak self] in
                        let outcome = await self?.outcome(of: request)
                        try Task.checkCancellation()
                        self?.finish(id, request, with: outcome)
                    }
                )
            } ?? running[quality]
    }

    private func outcome(of request: SwitcherThumbnail) async -> Result<Outcome, PrivacyError>? {
        do {
            switch (request.quality, demand?.value.limits.previewDelay) {
            case (.preview, let delay?): try await clock.sleep(for: delay)
            case (_, _): ()
            }
            let capture = await capture(covering: request.source)
            try Task.checkCancellation()
            switch capture {
            case let capture?: return await Result { () async throws(PrivacyError) in try await capture(request) }
            case nil: return nil
            }
        } catch { return nil }
    }

    private func capture(covering source: SwitcherThumbnail.Source) async -> (@Sendable (SwitcherThumbnail) async throws(PrivacyError) -> Outcome)? {
        _ = await listing?.capture.value
        switch (listing, demand) {
        case _ where Task.isCancelled: return nil
        case (let known?, _) where known.sources.contains(source): return await known.capture.value
        case (_, let demand?):
            let list = demand.list
            let capture = Task { await list() }
            listing = (demand.value.sources.union([source]), capture)
            return await capture.value
        case (_, nil): return nil
        }
    }

    private func finish(_ id: UUID, _ request: SwitcherThumbnail, with result: Result<Outcome, PrivacyError>?) {
        let isCurrent = running[request.quality]?.id == id
        running[request.quality] = isCurrent ? nil : running[request.quality]
        let image = result?.success?.captured
        let bytes = image.flatMap { image in Int(exactly: Int128(image.bytesPerRow) * Int128(image.height)) }.flatMap { bytes in bytes <= demand?.value.limits.bytes ?? 0 ? bytes : nil }
        switch (isCurrent && request.source.isCurrent ? result : nil, bytes) {
        case (.failure(let refusal)?, _):
            switch demand {
            case let demand?: update(demand.value, missing: refusal, listing: demand.list)
            case nil: ()
            }
        case (.success(let outcome)?, let bytes?):
            let absent = held.insert((request, bytes), forKey: request.slot).absent
            picture(of: request.source.target, request.quality).outcome = outcome
            failed.formUnion(absent.lazy.map(\.value.request))
            clear(Set(absent.map(\.key)))
        case (.success?, nil):
            let picture = picture(of: request.source.target, request.quality)
            failed.insert(request)
            picture.outcome = picture.outcome ?? .noFrame
        case (nil, _): return
        }
        advance(request.quality)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension PrivacyError {
    fileprivate var isRefusal: Bool {
        switch self {
        case .denied, .restricted: true
        default: false
        }
    }
}

extension Permission { @concurrent fileprivate func reading() async -> PrivacyError? { missing } }

extension CaptureService {
    func thumbnails() async -> @Sendable (SwitcherThumbnail) async throws(PrivacyError) -> SwitcherThumbnails.Outcome {
        let catalog = await Result { () async throws(WindowServerError) in try await catalog() }
        return { request throws(PrivacyError) in
            let source = request.source
            let confirm = { () throws(WindowServerError) in
                let live = try WindowServerSession.confirm(source.window, in: connection.window(id: source.window.id.rawValue, reading: []))
                try WindowServerError.require(live.bounds == source.bounds && source.isCurrent, .absent)
            }
            let captured = await Result { () async throws(WindowServerError) in
                try confirm()
                let frame = try await captureWindow(
                    source.window.id.rawValue, options: CaptureOptions(scale: source.scale, longestSide: request.longestSide), catalog: catalog.get(), ownerPID: source.window.pid)
                try confirm()
                return frame
            }
            return switch captured {
            case .success(let frame) where request.accepts(frame.image, bounds: frame.bounds, children: frame.children): .captured(frame.image)
            case .failure(.privacy(let missing)): throw missing
            case .success, .failure: .noFrame
            }
        }
    }
}
