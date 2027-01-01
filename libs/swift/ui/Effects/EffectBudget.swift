internal import Algorithms
internal import Containers
internal import EffectsLayout
public import Foundation
public import Interface
internal import MemberwiseInit
internal import Rendering
public import SwiftUI
internal import Synchronization

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct EffectFrameDemand: Hashable, Sendable {
    public var renderActivity: RenderActivity = .active
    public var isVisible: Bool = true
    public var windowVisibility: WindowVisibility? = nil
    public var scenePhase: ScenePhase = .active
    public var preferredFrameRate: Int? = nil
    public var motionPolicy: Motion.Policy = .system
    public var load: PowerMonitor.Load = .nominal
    public var capabilities: SurfaceCapabilities? = nil
    public var requiresInteractiveMetal: Bool = false

    public var isEffectivelyVisible: Bool { isVisible && (windowVisibility?.isEffectivelyVisible ?? true) }
}

public struct EffectBudget: Hashable, Sendable {
    public final class Caches: Hashable, Sendable {
        public static let shared = Caches()

        let windows: Mutex<BoundedCache<Warp.Lens.Fit, (center: SIMD2<Float>, scale: SIMD2<Float>)>>
        let patterns: Mutex<BoundedCache<Ornament.Pattern, Data>>
        let sheets: Mutex<BoundedCache<GlyphMosaic.Sheet, GlyphMosaic.Sheet.Drawn>>

        public init(lensFits: Int = 64, ornamentPatterns: Int = 64, ornamentBytes: Int = 16 << 20, glyphSheets: Int = 16, glyphBytes: Int = 128 << 20) {
            windows = Mutex(BoundedCache(capacity: lensFits))
            patterns = Mutex(BoundedCache(capacity: ornamentPatterns, costLimit: ornamentBytes) { _, rows in (rows.count, false) })
            sheets = Mutex(BoundedCache(capacity: glyphSheets, costLimit: glyphBytes) { _, drawn in (drawn.image.byteCount + drawn.reading.bytes.count, false) })
        }

        public static func == (lhs: Caches, rhs: Caches) -> Bool { lhs === rhs }
        public func hash(into hasher: inout Hasher) { hasher.combine(ObjectIdentifier(self)) }
    }

    @MemberwiseInit(.public) public struct Configuration: Hashable, Sendable {
        public static let standard = Self()

        public var full: EffectBudget = .full
        public var balanced: EffectBudget = .balanced
        public var paused: EffectBudget = .paused
        public var reduced: EffectBudget = .reduced
        public var still: EffectBudget = .still
        public var minimal: EffectBudget = .minimal
        public var occludedActivity: RenderActivity = .paused
        public var backgroundSceneActivity: RenderActivity = .paused
        public var inactiveSceneActivity: RenderActivity = .active
        public var preferredMaximumFrameRate: Int? = nil
        public var respectsRendererCapabilities: Bool = true

        fileprivate func limited(_ budget: EffectBudget, to activity: RenderActivity, by policy: Motion.Policy) -> EffectBudget {
            var limited = budget
            limited.activity = policy.permitsMotion ? budget.activity.merged(with: activity) : .paused
            limited.prefersTransitionCrossfade = budget.prefersTransitionCrossfade || !policy.permitsMotion
            limited.transitionDuration =
                switch policy {
                case .system: budget.transitionDuration
                case .reduced: min(budget.transitionDuration, reduced.transitionDuration)
                case .disabled: 0
                }
            return limited
        }
    }

    public static let readsPerPixel = Int(effect_placement.parameter(\.reads)?.usual.lowerBound ?? 1)...Int(effect_most_reads)

    public static let full = Self()
    public static let export = Self(readsPerFrame: .max)
    public static let balanced = Self(activity: .throttled(hz: 60), readsPerFrame: full.readsPerFrame / 2, sampleScale: 0.75, transitionDuration: 0.22)
    public static let paused = Self(activity: .paused, sampleScale: balanced.sampleScale, transitionDuration: Motion().reducedDuration)
    public static let reduced = Self(activity: .paused, readsPerFrame: 20_000_000, sampleScale: 0.5, transitionDuration: Motion().reducedDuration, prefersTransitionCrossfade: true)
    public static let still = Self(activity: .paused, sampleScale: paused.sampleScale, transitionDuration: 0, prefersTransitionCrossfade: true)
    public static let minimal = Self(activity: .paused, permitsShaders: false, readsPerFrame: 0, sampleScale: 0, transitionDuration: 0)

    public private(set) var activity: RenderActivity
    public let permitsShaders: Bool
    public let readsPerFrame: Int
    public let readsPerPixel: ClosedRange<Int>
    public let silhouetteSamples: Int
    public let pictureTexels: Int
    public let warpTexels: Int
    public let gridRetention: Int
    public let liveEvents: Int
    public let sampleScale: Double
    public private(set) var transitionDuration: TimeInterval
    public private(set) var prefersTransitionCrossfade: Bool
    public var caches: Caches

    public init(
        activity: RenderActivity = .active, permitsShaders: Bool = true, readsPerFrame: Int = 62_000_000, readsPerPixel: ClosedRange<Int> = EffectBudget.readsPerPixel, silhouetteSamples: Int = 4_096,
        pictureTexels: Int = 1 << 18, warpTexels: Int = 1 << 14, gridRetention: Int = 8, sampleScale: Double = 1, transitionDuration: TimeInterval = 0.28, prefersTransitionCrossfade: Bool = false,
        caches: Caches = .shared, liveEvents: Int = 64
    ) {
        self.activity = activity
        self.permitsShaders = permitsShaders
        self.readsPerFrame = max(0, readsPerFrame)
        self.readsPerPixel = readsPerPixel.clamped(to: 1...Int(effect_most_reads))
        self.silhouetteSamples = max(1, silhouetteSamples)
        let texels = 1...(Int(Int32.max) / MemoryLayout<SIMD4<Float>>.stride)
        self.pictureTexels = pictureTexels[within: texels]
        self.warpTexels = warpTexels[within: texels]
        self.gridRetention = max(2, gridRetention)
        self.liveEvents = max(0, liveEvents)
        self.sampleScale = sampleScale.isFinite ? sampleScale[within: 0...1] : 0
        self.transitionDuration = transitionDuration.isFinite ? max(0, transitionDuration) : 0
        self.prefersTransitionCrossfade = !permitsShaders || prefersTransitionCrossfade
        self.caches = caches
    }

    public var isPaused: Bool { activity.isPaused }

    public consuming func with(activity: RenderActivity) -> Self {
        self.activity = activity
        return self
    }

    public static func resolve(activity: RenderActivity = .active, motionPolicy: Motion.Policy = .system, load: PowerMonitor.Load = .nominal, configuration: Configuration = .standard) -> Self {
        let base =
            switch (motionPolicy, load, activity) {
            case (_, .critical, _): configuration.minimal
            case (.disabled, _, _): configuration.still
            case (.reduced, _, _), (_, .hot, _): configuration.reduced
            case (_, _, .paused): configuration.paused
            case (_, .saving, _), (_, _, .throttled): configuration.balanced
            case (.system, .nominal, .active): configuration.full
            }
        return configuration.limited(base, to: activity, by: motionPolicy)
    }

    public static func resolve(demand: EffectFrameDemand, configuration: Configuration = .standard) -> Self {
        let visibilityActivity: RenderActivity =
            switch (demand.isEffectivelyVisible, demand.scenePhase) {
            case (false, _): configuration.occludedActivity
            case (true, .background): configuration.backgroundSceneActivity
            case (true, .inactive): configuration.inactiveSceneActivity
            case (true, .active): .active
            @unknown default: .active
            }
        let metalUnavailable = configuration.respectsRendererCapabilities && demand.requiresInteractiveMetal && demand.capabilities?.supportsMetal4 == false
        let effectiveActivity = demand.renderActivity.merged(with: visibilityActivity)
        let resolved =
            metalUnavailable
            ? configuration.limited(configuration.minimal, to: effectiveActivity, by: demand.motionPolicy)
            : resolve(activity: effectiveActivity, motionPolicy: demand.motionPolicy, load: demand.load, configuration: configuration)
        let displayHz = configuration.respectsRendererCapabilities ? demand.capabilities?.maximumFramesPerSecond : nil
        let ceilingHz = [demand.preferredFrameRate, configuration.preferredMaximumFrameRate, displayHz].lazy.compacted().filter { $0 > 0 }.min()
        return ceilingHz.map { resolved.with(activity: resolved.activity.merged(with: .throttled(hz: $0))) } ?? resolved
    }
}

struct EffectPolicy: DynamicProperty {
    private var renderLoad = RenderLoad()
    @Environment(\.motionPolicy) var motion
    @Environment(\.effectBudgets) private var budgets
    @Environment(\.windowObserver) private var windowObserver
    @Environment(\.scenePhase) var scenePhase
    @Environment(\.appearsActive) private var appearsActive
    @Environment(\.allowedDynamicRange) private var dynamicRange
    @Environment(\.effectTime) var heldTime

    @MainActor var isWindowVisible: Bool { windowVisibility?.isEffectivelyVisible ?? true }
    @MainActor var headroom: Float { dynamicRange == .standard ? 1 : Float(windowObserver?.screenHeadroom ?? 1) }
    @MainActor var budget: EffectBudget { resolved().budget }

    @MainActor private var windowVisibility: WindowVisibility? { windowObserver?.visibility }

    @MainActor func resolved(isVisible: Bool = true) -> (activity: RenderActivity, budget: EffectBudget) {
        let (activity, resolve) = resolution(isVisible: isVisible)
        return (activity, resolve(nil))
    }

    @MainActor func resolution(isVisible: Bool) -> (activity: RenderActivity, budget: (SurfaceCapabilities?) -> EffectBudget) {
        let (load, effectiveActivity) = renderLoad.resolved
        let phase = scenePhase == .active && !appearsActive ? ScenePhase.inactive : scenePhase
        return (
            effectiveActivity,
            { [budgets, heldTime, motion, windowVisibility] display in
                let demand = EffectFrameDemand(
                    renderActivity: effectiveActivity, isVisible: isVisible, windowVisibility: windowVisibility, scenePhase: phase, motionPolicy: motion, load: load, capabilities: display,
                    requiresInteractiveMetal: display != nil)
                let resolved = EffectBudget.resolve(demand: demand, configuration: budgets)
                return heldTime == nil ? resolved : resolved.with(activity: .paused)
            }
        )
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension EnvironmentValues {
    @Entry public var effectBudgets: EffectBudget.Configuration = .standard
    @Entry public var effectTime: Double?
    @Entry public var showsSurfaces = true
}
