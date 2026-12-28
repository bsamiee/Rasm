internal import CasePaths
internal import Containers
internal import CoreGraphics
internal import Desktop
internal import Observation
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
        let id: WindowSnapshot.ID
        let ownerPID: pid_t
        let ownerConnection: Int32?
        let process: ProcessInstance?
        let displayID: Display.ID
        let space: UInt64
        let isVisible: Bool
        let bounds: CGRect
        let scale: CGFloat
        let title: String
        let tabGroup: String?

        init(_ window: WindowSnapshot, scale: CGFloat) {
            (target, id, ownerPID, displayID, space) = (SwitcherCandidate.window(window).target, window.id, window.pid, window.displayID, window.spaceID.rawValue)
            (ownerConnection, process) = (window.ownerConnection, window.process)
            isVisible = window.isVisible
            (bounds, self.scale, title, tabGroup) = (window.frame, scale, window.title, window.tabGroupID)
        }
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

    private(set) var isDenied = false

    @ObservationIgnored private let clock: any Clock<Duration>
    @ObservationIgnored private var pictures: [SwitcherThumbnail.Slot: Picture] = [:]
    @ObservationIgnored private var held = BoundedCache<SwitcherThumbnail.Slot, (request: SwitcherThumbnail, bytes: Int)>()
    @ObservationIgnored private var failed: Set<SwitcherThumbnail> = []
    @ObservationIgnored private var demand: (value: SwitcherThumbnailDemand, list: @Sendable () async -> @Sendable (SwitcherThumbnail) async -> Outcome)?
    @ObservationIgnored private var running: [SwitcherThumbnail.Quality: (request: SwitcherThumbnail, task: Task<Void, any Error>)] = [:]
    @ObservationIgnored private var listing: (sources: Set<SwitcherThumbnail.Source>, capture: Task<@Sendable (SwitcherThumbnail) async -> Outcome, Never>)?

    init(clock: any Clock<Duration> = ContinuousClock()) { self.clock = clock }

    func picture(of target: SwitcherCandidate.Target, _ quality: SwitcherThumbnail.Quality) -> Picture {
        let slot = SwitcherThumbnail.Slot(target: target, quality: quality)
        let picture = pictures[slot] ?? Picture()
        pictures[slot] = picture
        return picture
    }

    // --- [DEMAND]

    func update(_ next: SwitcherThumbnailDemand, isAllowed: Bool, listing list: @escaping @Sendable () async -> @Sendable (SwitcherThumbnail) async -> Outcome) {
        switch demand {
        case let current? where current.value.session == next.session && current.value.limits == next.limits: ()
        case .some, nil:
            forget()
            held = BoundedCache(capacity: min(next.limits.tiles, Int.max - 1) + 1, costLimit: next.limits.bytes) { slot, picture in (picture.bytes, slot.quality == .preview) }
        }
        let wanted = (requests: Set(next.requests), slots: Set(next.requests.lazy.map(\.slot)))
        let obsolete = Set(demand?.value.sources.subtracting(next.sources).map(\.target) ?? [])
        demand = (next, list)
        isDenied = !isAllowed && !next.requests.isEmpty
        switch isDenied {
        case true: forget()
        case false: ()
        }
        running.filter { !wanted.requests.contains($0.value.request) }.keys.forEach(cancel)
        switch listing {
        case let current? where running.isEmpty && (!failed.isEmpty || next.requests.isEmpty || !current.sources.isSuperset(of: next.sources)): listing.take()?.capture.cancel()
        default: ()
        }
        failed.formIntersection(wanted.requests)
        let removed = obsolete.subtracting(next.sources.map(\.target))
        pictures.keys.filter { slot in obsolete.contains(slot.target) || (slot.quality == .preview && !wanted.slots.contains(slot)) }.forEach { slot in
            held.removeValue(forKey: slot)
            pictures[slot]?.outcome = nil
            switch slot.target {
            case let target where removed.contains(target): pictures[slot] = nil
            default: ()
            }
        }
        next.requests.forEach { request in _ = held[request.slot] }
        SwitcherThumbnail.Quality.allCases.forEach(advance)
    }

    func reset(session: UInt64) {
        switch demand?.value.session {
        case session:
            forget()
            (demand, listing, isDenied, pictures) = (nil, nil, false, [:])
        case .some, nil: ()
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
        let isIdle = running[quality] == nil && !isDenied
        let next = isIdle ? demand?.value.requests.first { request in request.quality == quality && held.peek(request.slot)?.request != request && !failed.contains(request) } : nil
        switch next {
        case let request?:
            let task = Task(priority: quality == .preview ? .userInitiated : .utility) { [weak self] in
                let outcome = await self?.outcome(of: request)
                try Task.checkCancellation()
                self?.finish(request, with: outcome)
            }
            running[quality] = (request, task)
        case nil: ()
        }
    }

    private func outcome(of request: SwitcherThumbnail) async -> Outcome? {
        do {
            switch (request.quality, demand) {
            case (.preview, let demand?): try await clock.sleep(for: demand.value.limits.previewDelay)
            case (.preview, nil), (.tile, _): ()
            }
            try Task.checkCancellation()
            let capture = await capture(covering: request.source)
            try Task.checkCancellation()
            return await capture?(request)
        } catch { return nil }
    }

    private func capture(covering source: SwitcherThumbnail.Source) async -> (@Sendable (SwitcherThumbnail) async -> Outcome)? {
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

    private func finish(_ request: SwitcherThumbnail, with outcome: Outcome?) {
        running[request.quality] = nil
        defer { advance(request.quality) }
        switch outcome {
        case .noPermission:
            isDenied = true
            forget()
        case .captured(let image) where image.bytesPerRow * image.height <= demand?.value.limits.bytes ?? 0:
            let gone = held.insert((request, image.bytesPerRow * image.height), forKey: request.slot).filter { left in held.peek(left.key) == nil }
            picture(of: request.source.target, request.quality).outcome = outcome
            failed.formUnion(gone.lazy.map(\.value.request))
            clear(gone.lazy.map(\.key))
        case .captured, .noFrame:
            let picture = picture(of: request.source.target, request.quality)
            failed.insert(request)
            picture.outcome = picture.outcome ?? .noFrame
        case nil: ()
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension CaptureService {
    func thumbnails() async -> @Sendable (SwitcherThumbnail) async -> SwitcherThumbnails.Outcome {
        let catalog = try? await catalog()
        return { request in
            let source = request.source
            let captured = await Result { () async throws(WindowServerError) in
                let frame = try await captureWindow(source.id.rawValue, options: CaptureOptions(scale: source.scale, longestSide: request.longestSide), catalog: catalog, ownerPID: source.ownerPID)
                return switch try connection.window(id: source.id.rawValue, reading: []) {
                case let live? where live.ownerPID == source.ownerPID && source.process?.hasExited != true && (source.ownerConnection == nil || live.ownerConnection == source.ownerConnection): frame
                default: throw WindowServerError.noSuchProcess
                }
            }
            return switch captured {
            case .success(let frame) where request.accepts(frame.image, bounds: frame.bounds, children: frame.children): .captured(frame.image)
            case .failure(.privacy): .noPermission
            case .failure(let error) where error.isCircuitOpen: .noFrame
            case .failure where !CGPreflightScreenCaptureAccess(): .noPermission
            case .success, .failure: .noFrame
            }
        }
    }
}
