public import CasePaths
public import CoreVideo
public import Encoding
public import Foundation
internal import ImageIO
public import Metal
public import Tagged

// --- [TYPES] ---------------------------------------------------------------------------

public enum AuxiliaryImageKind: Hashable, Sendable {
    case depth
    case disparity
    case portraitEffectsMatte
    case semanticSegmentationSkinMatte
    case semanticSegmentationHairMatte
    case semanticSegmentationTeethMatte
    case semanticSegmentationGlassesMatte
    case semanticSegmentationSkyMatte
    case hdrGainMap
    case isoGainMap
    case custom(String)

    public init(_ identifier: CFString) {
        self =
            switch identifier {
            case kCGImageAuxiliaryDataTypeDepth: .depth
            case kCGImageAuxiliaryDataTypeDisparity: .disparity
            case kCGImageAuxiliaryDataTypePortraitEffectsMatte: .portraitEffectsMatte
            case kCGImageAuxiliaryDataTypeSemanticSegmentationSkinMatte: .semanticSegmentationSkinMatte
            case kCGImageAuxiliaryDataTypeSemanticSegmentationHairMatte: .semanticSegmentationHairMatte
            case kCGImageAuxiliaryDataTypeSemanticSegmentationTeethMatte: .semanticSegmentationTeethMatte
            case kCGImageAuxiliaryDataTypeSemanticSegmentationGlassesMatte: .semanticSegmentationGlassesMatte
            case kCGImageAuxiliaryDataTypeSemanticSegmentationSkyMatte: .semanticSegmentationSkyMatte
            case kCGImageAuxiliaryDataTypeHDRGainMap: .hdrGainMap
            case kCGImageAuxiliaryDataTypeISOGainMap: .isoGainMap
            default: .custom(identifier as String)
            }
    }
}

// --- [ERRORS] --------------------------------------------------------------------------

@ErrorStorage public struct RenderingError: DomainError, Equatable {
    @CasePathable @ErrorReason public enum Reason: Equatable {
        case metal4Unsupported
        case unavailable(Resource)
        case creationFailed(Resource, NSError)
        case libraryNotFound(URL, NSError)
        case functionNotFound([String])
        case pipelineCompilationFailed(String, NSError)
        case archiveSerializationFailed(URL, NSError)
        case submissionFailed(GPUCommitMetrics.ID, NSError)
        case dependencyTimedOut(UInt64)
        case ringFaulted(GPUCommitMetrics.ID)
        case unmet(Requirement)
        case captureUnsupported(MTLCaptureDestination)
        case captureFailed(NSError)
        case colorSpaceUnavailable(PixelColorSpace)
        case unreadableImage(URL?)
        case renderFailed(NSError?)
        case exportFailed(NSError?)
        case auxiliaryDataRejected(AuxiliaryImageKind)
        case denoisingFailed(DenoiseFailure, NSError?)
        case cancelled
    }

    @ErrorReason public enum DenoiseFailure: Equatable {
        case invalidRequest
        case unsupportedHardware
        case outOfMemory
        case executionFailed
    }

    @ErrorReason public enum Resource: Equatable {
        case device
        case commandQueue
        case commandAllocator(Int)
        case commandBuffer(Int)
        case sharedEvent
        case fence
        case renderEncoder
        case computeEncoder
        case machineLearningEncoder
        case argumentTable
        case residencySet
        case counterHeap
        case compiler
        case pipelineArchive
        case pipelineSerializer
        case accelerationStructure
        case depthStencilState
        case spatialScaler
        case temporalScaler
        case denoiser
        case heap(bytes: Int)
        case buffer(bytes: Int)
        case texture(width: Int, height: Int)
        case textureCache(CVReturn)
        case bitmapContext(width: Int, height: Int)
    }

    @ErrorReason public enum Requirement: Equatable {
        case sameDevice
        case sameRing
        case sameQueue
        case exclusiveFrame
        case requiredInput
        case matchingExtent
        case region
        case disjointStorage
        case textureType(MTLTextureType)
        case pixelFormat(MTLPixelFormat)
        case textureUsage(MTLTextureUsage)
        case storageMode(MTLStorageMode)
        case sampleCount(Int)
        case capacity(Int, limit: Int)
        case encoderStages(MTLStages)
        case binding(name: String, index: Int)
        case argument(Pass.Binding)
        case argumentNames([String])
        case functionConstant(Int)
        case preparedPipeline(String)
        case bindingReflection
        case rayTracing
        case deviceFamily(MTLGPUFamily)
        case framebufferAccess
        case metalFX
        case effectCase
        case gainRange
        case headroom(ClosedRange<Float>)
        case parameters
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension RenderingError {
    package static func bridging<Value: ~Copyable, Failure: Error>(as reason: (NSError) -> Reason, _ body: () throws(Failure) -> Value) throws(Self) -> Value {
        do { return try body() } catch { throw error as? Self ?? Self(reason(error as NSError)) }
    }

    package static func bridging<Value: ~Copyable, Failure: Error>(as reason: (NSError) -> Reason, _ body: () async throws(Failure) -> Value) async throws(Self) -> Value {
        do { return try await body() } catch { throw error as? Self ?? Self(reason(error as NSError)) }
    }

    package static func checkCancellation() throws(Self) { do { try Task.checkCancellation() } catch { throw Self(.cancelled) } }

    package static func require(_ valid: Bool, _ requirement: @autoclosure () -> Requirement) throws(Self) {
        switch valid {
        case true: ()
        case false: throw Self(.unmet(requirement()))
        }
    }
}
