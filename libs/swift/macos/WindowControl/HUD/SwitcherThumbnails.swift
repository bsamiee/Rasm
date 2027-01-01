internal import CasePaths
internal import Concurrency
internal import Containers
internal import CoreGraphics
internal import Desktop
internal import Encoding
internal import Foundation
internal import Observation
internal import Privacy
internal import Tagged
internal import WindowServer

// --- [TYPES] ---------------------------------------------------------------------------

struct SwitcherThumbnail: Hashable, Sendable {
    enum Quality: CaseIterable, Sendable {
        case preview
        case tile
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

    init?(source: Source, box: CGSize, at displayScale: CGFloat, quality: Quality, configuration: SwitcherConfiguration) {
        let size = source.bounds.size
        let fits = box.isPositiveFinite && size.isPositiveFinite && displayScale.isFinite && displayScale > 0 && source.isCurrent
        let fit = fits ? min(box.width / size.width, box.height / size.height) : 0
        let dimension = max(source.bounds.width, source.bounds.height) * fit * displayScale
        let maximum = quality == .preview ? configuration.previewMaxPixelDimension : configuration.tileMaxPixelDimension
        let limit = min(maximum, dimension.rounded(.up)).rounded(.down)
        switch Int(exactly: limit) {
        case let side? where dimension.isFinite && side > 0:
            longestSide = side
            (self.source, self.quality) = (source, quality)
        default: return nil
        }
    }

    var slot: Slot { Slot(target: source.target, quality: quality) }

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
    var requests: [SwitcherThumbnail]
    let limits: Limits
    var destination: Display?
    var isActive = false
}

@MainActor @Observable final class SwitcherThumbnails {
    @CasePathable @dynamicMemberLookup enum Outcome: Sendable {
        case captured(CGImage)
        case noFrame
        case noPermission
        case stale
    }

    @MainActor @Observable final class Picture { fileprivate(set) var outcome: Outcome? }

    private(set) var missing: PrivacyError?

    @ObservationIgnored private let clock: any Clock<Duration>
    @ObservationIgnored private var pictures: [SwitcherThumbnail.Slot: Picture] = [:]
    @ObservationIgnored private var held = BoundedCache<SwitcherThumbnail.Slot, (request: SwitcherThumbnail, bytes: Int)>()
    @ObservationIgnored private var failed: Set<SwitcherThumbnail> = []
    @ObservationIgnored private var demand: (value: SwitcherThumbnailDemand, list: @Sendable () async -> @Sendable (SwitcherThumbnail) async throws(PrivacyError) -> Outcome)?
    @ObservationIgnored private var running: [SwitcherThumbnail.Quality: (request: SwitcherThumbnail, task: Task<Void, any Error>)] = [:]
    @ObservationIgnored private var listing: (sources: Set<SwitcherThumbnail.Source>, capture: Task<@Sendable (SwitcherThumbnail) async throws(PrivacyError) -> Outcome, Never>)?
    @ObservationIgnored private var asked: UInt64?
    @ObservationIgnored private var reading: (id: UUID, pending: Bool)?

    init(clock: any Clock<Duration> = ContinuousClock()) { self.clock = clock }

    var isDenied: Bool { missing?.isRefusal == true }

    func picture(of target: SwitcherCandidate.Target, _ quality: SwitcherThumbnail.Quality) -> Picture {
        let slot = SwitcherThumbnail.Slot(target: target, quality: quality)
        switch pictures[slot] {
        case let known?: return known
        case nil:
            let picture = Picture()
            pictures[slot] = picture
            return picture
        }
    }

    // --- [DEMAND]

    func follow(
        _ next: SwitcherThumbnailDemand, requesting isRequesting: Bool, observe: @Sendable (@MainActor @Sendable (PrivacyError?) async -> Void) async -> Void = SwitcherThumbnails.observeAccess,
        request: @escaping @Sendable () async -> PrivacyError? = { await Permission.request([.screenCapture]).first },
        listing list: @escaping @Sendable () async -> @Sendable (SwitcherThumbnail) async throws(PrivacyError) -> Outcome
    ) async {
        switch next.requests.first {
        case _ where Task.isCancelled: ()
        case nil: update(next, missing: nil, listing: list)
        case .some:
            let revision = UUID()
            reading = (revision, true)
            prepare(next, listing: list)
            await observe { missing in
                let current = { @MainActor in !Task.isCancelled && next.destination?.isRetired != true ? self.reading?.id : nil }
                let asks = isRequesting && missing?.is(\.notDetermined) == true && asked != next.session && current() == revision
                asked = asks ? next.session : asked
                let decision = asks ? await request() : missing
                switch current() {
                case revision?: receive(decision)
                default: ()
                }
            }
        }
    }

    @concurrent private nonisolated static func observeAccess(_ receive: @MainActor @Sendable (PrivacyError?) async -> Void) async {
        let permission = Permission.screenCapture
        do throws(PrivacyError) {
            let source = try Permission.observe([permission])
            await source.changes.prefix { _ in !Task.isCancelled }.forEach { readings in
                let missing = permission.missing(when: readings[permission] ?? .unavailable)
                await receive(missing)
            }
        } catch { await receive(permission.missing) }
    }

    func update(_ next: SwitcherThumbnailDemand, missing: PrivacyError?, listing list: @escaping @Sendable () async -> @Sendable (SwitcherThumbnail) async throws(PrivacyError) -> Outcome) {
        reading = nil
        prepare(next, listing: list)
        receive(missing)
    }

    private func prepare(_ next: SwitcherThumbnailDemand, listing list: @escaping @Sendable () async -> @Sendable (SwitcherThumbnail) async throws(PrivacyError) -> Outcome) {
        switch demand?.value {
        case let current? where current.session == next.session && current.limits == next.limits && current.destination == next.destination: ()
        case .some, nil:
            forget()
            held = BoundedCache(capacity: min(next.limits.tiles, Int.max - 1) + 1, costLimit: next.limits.bytes) { slot, picture in (picture.bytes, slot.quality == .preview) }
        }
        let wanted = (requests: Set(next.requests), slots: Set(next.requests.lazy.map(\.slot)))
        let obsolete = Set(demand?.value.sources.subtracting(next.sources).map(\.target) ?? [])
        demand = (next, list)
        running.filter { _, job in !wanted.requests.contains(job.request) }.keys.forEach(cancel)
        switch listing {
        case let current? where running.isEmpty && (!failed.isEmpty || next.requests.isEmpty || !current.sources.isSuperset(of: next.sources)): listing.take()?.capture.cancel()
        case .some, nil: ()
        }
        failed.formIntersection(wanted.requests)
        let removed = obsolete.subtracting(next.sources.map(\.target))
        pictures.keys.filter { slot in obsolete.contains(slot.target) || (slot.quality == .preview && !wanted.slots.contains(slot)) }.forEach { slot in
            held.removeValue(forKey: slot)
            pictures[slot]?.outcome = nil
            pictures[slot] = removed.contains(slot.target) ? nil : pictures[slot]
        }
        next.requests.forEach { request in _ = held[request.slot] }
    }

    private func receive(_ missing: PrivacyError?) {
        reading?.pending = false
        let requests = demand?.value.requests ?? []
        let previous = exchange(&self.missing, with: missing)
        let decided = missing == nil || missing?.isRefusal == true
        asked = !requests.isEmpty && decided ? nil : asked
        switch missing {
        case .some:
            forget()
            requests.forEach { request in picture(of: request.source.target, request.quality).outcome = isDenied ? .noPermission : .noFrame }
        case nil:
            switch previous {
            case .some: clear(pictures.keys)
            case nil: ()
            }
            SwitcherThumbnail.Quality.allCases.forEach(advance)
        }
    }

    func reset(session: UInt64) {
        switch demand?.value.session {
        case session:
            forget()
            (demand, missing, pictures, reading, asked) = (nil, nil, [:], nil, nil)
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
        switch demand?.value.requests {
        case let requests? where running[quality] == nil && missing == nil && reading?.pending != true:
            let next = requests.first { request in request.quality == quality && held.peek(request.slot)?.request != request && !failed.contains(request) }
            running[quality] = next.map { request in
                let task = Task(priority: quality == .preview ? .userInitiated : .utility) { [weak self] in
                    let outcome = await self?.outcome(of: request)
                    try Task.checkCancellation()
                    self?.finish(request, with: outcome)
                }
                return (request, task)
            }
        case .some, nil: ()
        }
    }

    private func outcome(of request: SwitcherThumbnail) async -> Result<Outcome, PrivacyError>? {
        do {
            switch (request.quality, demand?.value.limits.previewDelay) {
            case (.preview, let delay?): try await clock.sleep(for: delay)
            case (_, _): ()
            }
            try Task.checkCancellation()
        } catch { return nil }
        switch demand {
        case let demand?:
            let list = demand.list
            let known = listing.flatMap { $0.sources.contains(request.source) ? $0 : nil }
            let catalog = known ?? (sources: demand.value.sources, capture: Task { await list() })
            listing = catalog
            let capture = await catalog.capture.value
            return Task.isCancelled ? nil : await Result { () async throws(PrivacyError) in try await capture(request) }
        case nil: return nil
        }
    }

    private func finish(_ request: SwitcherThumbnail, with result: Result<Outcome, PrivacyError>?) {
        running[request.quality] = nil
        let image = result?.success?.captured
        let bytes = image.flatMap { image in Int(exactly: Int128(image.bytesPerRow) * Int128(image.height)) }.flatMap { bytes in bytes <= demand?.value.limits.bytes ?? 0 ? bytes : nil }
        switch (result, bytes) {
        case _ where demand?.value.destination?.isRetired == true:
            forget()
            demand?.value.requests = []
        case _ where !request.source.isCurrent || result?.success?.is(\.stale) == true:
            failed.formUnion(demand?.value.requests.filter { $0.source == request.source } ?? [])
            let interrupted = running.filter { $0.value.request.source == request.source }.keys
            interrupted.forEach(cancel)
            SwitcherThumbnail.Quality.allCases.forEach { quality in
                let slot = SwitcherThumbnail.Slot(target: request.source.target, quality: quality)
                held.removeValue(forKey: slot)
                pictures[slot]?.outcome = nil
            }
            interrupted.forEach(advance)
        case (.failure(let refusal)?, _): receive(refusal)
        case (.success(let outcome)?, let bytes?):
            let absent = held.insert((request, bytes), forKey: request.slot).absent
            let removed = Set(absent.lazy.map(\.key))
            clear(removed)
            failed.formUnion(absent.lazy.map(\.value.request).filter { lost in self.demand?.value.requests.contains(lost) == true })
            let kept = removed.contains(request.slot) ? nil : picture(of: request.source.target, request.quality)
            kept?.outcome = outcome
        case (.success?, nil):
            let picture = picture(of: request.source.target, request.quality)
            failed.insert(request)
            picture.outcome = picture.outcome ?? .noFrame
        case (nil, _): failed.insert(request)
        }
        advance(request.quality)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension CaptureService {
    func thumbnails() async -> @Sendable (SwitcherThumbnail) async throws(PrivacyError) -> SwitcherThumbnails.Outcome {
        let catalog = await Result { () async throws(WindowServerError) in try await catalog() }
        return { request throws(PrivacyError) in
            let source = request.source
            func current() throws(PrivacyError) -> Bool {
                do throws(WindowServerError) {
                    let record = try WindowServerSession.confirm(source.window, in: connection.window(id: source.window.id.rawValue, reading: []))
                    return record.bounds == source.bounds && source.isCurrent
                } catch {
                    return switch error {
                    case .privacy(let missing): throw missing
                    default: false
                    }
                }
            }
            let captured =
                try current()
                ? await Result { () async throws(WindowServerError) in
                    try await captureWindow(
                        source.window.id.rawValue, options: CaptureOptions(scale: source.scale, longestSide: request.longestSide), catalog: catalog.get(), ownerPID: source.window.pid)
                } : nil
            return switch captured {
            case .failure(.privacy(let missing)): throw missing
            case nil: .stale
            case _ where try !current(): .stale
            case .success(let frame) where request.accepts(frame.image, bounds: frame.bounds, children: frame.children): .captured(frame.image)
            case .success, .failure: .noFrame
            }
        }
    }
}

extension PrivacyError {
    fileprivate var isRefusal: Bool {
        switch self {
        case .denied, .restricted: true
        default: false
        }
    }
}
