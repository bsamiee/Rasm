public import AppKit
public import CoreGraphics
public import Foundation
public import Interface
@unsafe @preconcurrency public import Metal
@unsafe @preconcurrency public import QuartzCore
public import Rendering

// --- [TYPES] ---------------------------------------------------------------------------

public enum SurfaceDynamicRange: CaseIterable, Equatable, Hashable, Sendable {
    case automatic
    case standard
    case constrainedHigh
    case high

    public var layerDynamicRange: CALayer.DynamicRange {
        switch self {
        case .automatic: .automatic
        case .standard: .standard
        case .constrainedHigh: .constrainedHigh
        case .high: .high
        }
    }
}

public enum SurfaceFallback: Equatable, Hashable, Sendable {
    case metal4Unavailable
    case standardDynamicRange
    case reducedPrecisionIntermediate
    case perSubmissionResidency
    case clampedFrameRate(maximumHz: Int)
}

public enum MetalSurfaceStatus: Equatable, Sendable {
    case idle
    case preparing
    case active(SurfaceCapabilities)
    case paused
    case faulted(RenderingError)
    case unavailable(RenderingError)
}

// --- [MODELS] --------------------------------------------------------------------------

public struct SurfaceDisplayMetrics: Equatable, Hashable, Sendable {
    public let maximumFramesPerSecond: Int
    public let minimumRefreshInterval: TimeInterval
    public let maximumRefreshInterval: TimeInterval
    public let updateGranularity: TimeInterval
    public let currentEDRHeadroom: Float
    public let potentialEDRHeadroom: Float
    public let referenceEDRHeadroom: Float
    public let backingScaleFactor: CGFloat

    public static let standard = Self(
        maximumFramesPerSecond: 60, minimumRefreshInterval: 1.0 / 60.0, maximumRefreshInterval: 1.0 / 60.0, updateGranularity: 1.0 / 60.0, currentEDRHeadroom: 1.0, potentialEDRHeadroom: 1.0,
        referenceEDRHeadroom: 0, backingScaleFactor: 1.0)

    public init(
        maximumFramesPerSecond: Int, minimumRefreshInterval: TimeInterval, maximumRefreshInterval: TimeInterval, updateGranularity: TimeInterval, currentEDRHeadroom: Float,
        potentialEDRHeadroom: Float, referenceEDRHeadroom: Float, backingScaleFactor: CGFloat
    ) {
        let hz = max(1, maximumFramesPerSecond)
        let fallbackInterval = 1.0 / Double(hz)
        let minInterval = minimumRefreshInterval.isFinite && minimumRefreshInterval > 0 ? minimumRefreshInterval : fallbackInterval
        let maxInterval = maximumRefreshInterval.isFinite && maximumRefreshInterval >= minInterval ? maximumRefreshInterval : minInterval
        self.maximumFramesPerSecond = hz
        self.minimumRefreshInterval = minInterval
        self.maximumRefreshInterval = maxInterval
        self.updateGranularity = updateGranularity.isFinite && updateGranularity >= 0 ? updateGranularity : 0
        self.currentEDRHeadroom = currentEDRHeadroom.isFinite ? max(1.0, currentEDRHeadroom) : 1.0
        self.potentialEDRHeadroom = potentialEDRHeadroom.isFinite ? max(1.0, potentialEDRHeadroom) : 1.0
        self.referenceEDRHeadroom = referenceEDRHeadroom.isFinite && referenceEDRHeadroom >= 0 ? referenceEDRHeadroom : 0
        self.backingScaleFactor = backingScaleFactor.isFinite && backingScaleFactor > 0 ? backingScaleFactor : 1.0
    }

    @MainActor public init(screen: NSScreen) {
        self.init(
            maximumFramesPerSecond: screen.maximumFramesPerSecond, minimumRefreshInterval: screen.minimumRefreshInterval, maximumRefreshInterval: screen.maximumRefreshInterval,
            updateGranularity: screen.displayUpdateGranularity, currentEDRHeadroom: Float(screen.maximumExtendedDynamicRangeColorComponentValue),
            potentialEDRHeadroom: Float(screen.maximumPotentialExtendedDynamicRangeColorComponentValue), referenceEDRHeadroom: Float(screen.maximumReferenceExtendedDynamicRangeColorComponentValue),
            backingScaleFactor: screen.backingScaleFactor)
    }

    public var supportsExtendedDynamicRange: Bool { potentialEDRHeadroom > 1.0 }

    public var supportsVariableRefreshRate: Bool { maximumRefreshInterval > minimumRefreshInterval || updateGranularity == 0 }
}

public struct SurfaceCapabilities: Equatable, Hashable, Sendable {
    public let supportsMetal4: Bool
    public let supportsResidencySets: Bool
    public let supports32BitFloatFiltering: Bool
    public let supportsRaytracing: Bool
    public let hasUnifiedMemory: Bool
    public let recommendedMaxWorkingSetSize: UInt64
    public let maximumConcurrentCompilationTaskCount: Int
    public let maxThreadsPerThreadgroup: SIMD3<Int>
    public let display: SurfaceDisplayMetrics

    public init(
        supportsMetal4: Bool, supportsResidencySets: Bool, supports32BitFloatFiltering: Bool, supportsRaytracing: Bool, hasUnifiedMemory: Bool, recommendedMaxWorkingSetSize: UInt64,
        maximumConcurrentCompilationTaskCount: Int, maxThreadsPerThreadgroup: SIMD3<Int>, display: SurfaceDisplayMetrics = .standard
    ) {
        self.supportsMetal4 = supportsMetal4
        self.supportsResidencySets = supportsResidencySets
        self.supports32BitFloatFiltering = supports32BitFloatFiltering
        self.supportsRaytracing = supportsRaytracing
        self.hasUnifiedMemory = hasUnifiedMemory
        self.recommendedMaxWorkingSetSize = recommendedMaxWorkingSetSize
        self.maximumConcurrentCompilationTaskCount = max(1, maximumConcurrentCompilationTaskCount)
        self.maxThreadsPerThreadgroup = SIMD3(max(1, maxThreadsPerThreadgroup.x), max(1, maxThreadsPerThreadgroup.y), max(1, maxThreadsPerThreadgroup.z))
        self.display = display
    }

    public init(device: any MTLDevice, display: SurfaceDisplayMetrics = .standard) {
        let threads = device.maxThreadsPerThreadgroup
        let metal4 = device.supportsFamily(.metal4)
        self.init(
            supportsMetal4: metal4, supportsResidencySets: metal4 || device.supportsFamily(.apple6) || device.supportsFamily(.metal3), supports32BitFloatFiltering: device.supports32BitFloatFiltering,
            supportsRaytracing: device.supportsRaytracing, hasUnifiedMemory: device.hasUnifiedMemory, recommendedMaxWorkingSetSize: device.recommendedMaxWorkingSetSize,
            maximumConcurrentCompilationTaskCount: device.maximumConcurrentCompilationTaskCount, maxThreadsPerThreadgroup: SIMD3(threads.width, threads.height, threads.depth), display: display)
    }

    @MainActor public init(device: any MTLDevice, screen: NSScreen?) { self.init(device: device, display: screen.map(SurfaceDisplayMetrics.init(screen:)) ?? .standard) }

    public var supportsInteractiveMetalSurface: Bool { supportsMetal4 }

    // --- [RESOLUTION]

    public func resolvedPixels(for requested: PixelContract) -> PixelContract {
        let format: MTLPixelFormat = requested.drawablePixelFormat == .rgba32Float && !supports32BitFloatFiltering ? .rgba16Float : requested.drawablePixelFormat
        let range: DynamicRangeMode =
            switch (requested.dynamicRange, display.supportsExtendedDynamicRange) {
            case (.edr(let headroom), true): .edr(headroom: min(max(1.0, headroom), display.potentialEDRHeadroom))
            case (.edr, false), (.sdr, _): .sdr
            }
        return PixelContract(drawablePixelFormat: format, colorSpace: requested.drawableColorSpace, dynamicRange: range)
    }

    public func preferredDynamicRange(for requested: PixelContract, preference: SurfaceDynamicRange?, budget: EffectBudget, isFocused: Bool = true) -> SurfaceDynamicRange {
        switch (requested.dynamicRange.isExtended && display.supportsExtendedDynamicRange && budget.permitsShaders, preference) {
        case (false, _): .standard
        case (true, let explicit?): explicit
        case (true, nil): budget.sampleScale < 1.0 || !isFocused ? .constrainedHigh : .high
        }
    }

    public func resolvedHeadroom(for requested: PixelContract, dynamicRange: SurfaceDynamicRange) -> CGFloat {
        switch dynamicRange {
        case .standard: 1.0
        case .automatic, .constrainedHigh, .high:
            CGFloat(display.supportsExtendedDynamicRange ? min(requested.dynamicRange.effectiveHeadroom, display.potentialEDRHeadroom) : 1.0)
        }
    }

    public func resolvedFrameRateRange(for configuration: MetalSurfaceConfiguration, renderActivity: RenderActivity, budget: EffectBudget) -> CAFrameRateRange {
        let configured = configuration.resolvedFrameRateRange(renderActivity: renderActivity, budget: budget)
        let screenCap = Float(display.maximumFramesPerSecond)
        let cap = configured.maximum > 0 ? min(configured.maximum, screenCap) : screenCap
        let minimum = min(configured.minimum, cap)
        let preferred = configured.preferred.map { min(max($0, minimum), cap) } ?? cap
        return CAFrameRateRange(minimum: minimum, maximum: cap, preferred: preferred)
    }

    public func resolvedFrameLatency(for configuration: MetalSurfaceConfiguration, cadence: EffectPass.Cadence) -> Float {
        let depth = Float(configuration.ringDepth.rawValue)
        let defaultLatency: Float =
            switch (cadence, configuration.presentsWithTransaction) {
            case (.demand, _), (_, true): 1
            case (.display, false): depth
            }
        let requested = configuration.preferredFrameLatency.flatMap { value in value.isFinite && value > 0 ? value : nil } ?? defaultLatency
        return min(max(1, requested), depth)
    }

    public func fallbacks(for configuration: MetalSurfaceConfiguration) -> [SurfaceFallback] {
        let requested = configuration.frameRateRange
        let screenHz = display.maximumFramesPerSecond
        return [
            supportsMetal4 ? nil : SurfaceFallback.metal4Unavailable,
            configuration.pixels.dynamicRange.isExtended && !display.supportsExtendedDynamicRange ? .standardDynamicRange : nil,
            configuration.pixels.drawablePixelFormat == .rgba32Float && !supports32BitFloatFiltering ? .reducedPrecisionIntermediate : nil,
            supportsResidencySets ? nil : .perSubmissionResidency,
            requested.maximum > Float(screenHz) ? .clampedFrameRate(maximumHz: screenHz) : nil
        ].compactMap(\.self)
    }
}
