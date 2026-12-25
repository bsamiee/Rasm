internal import CoreGraphics
internal import CoreImage
internal import CoreMedia
internal import CoreVideo
internal import CustomDump
internal import Foundation
internal import IOSurface
internal import Rendering
@preconcurrency internal import ScreenCaptureKit
internal import Synchronization
internal import TestSupport
internal import Testing

@testable internal import WindowServer

// --- [FIXTURES] ------------------------------------------------------------------------

private final class TestCaptureState: Sendable {
    struct State: Sendable {
        var backingStoreImages: [CGImage] = []
        var scImage: CGImage?
        var markedTransientCount = 0
        var backingStoreCalls = 0
        var backingStoreRequests: [[CGWindowID]] = []
        var scCalls = 0
    }

    let state = Mutex(State())

    func makeSource() -> WindowCaptureSource {
        WindowCaptureSource(
            backingStore: { [self] ids, _, _ in
                state.withLock { current in
                    current.backingStoreCalls += 1
                    current.backingStoreRequests.append(ids)
                    return current.backingStoreImages
                }
            },
            screenCaptureKit: { [self] _, area, shot async throws(WindowServerError) -> (image: CGImage, bounds: CGRect) in
                let image = state.withLock { current -> CGImage? in
                    current.scCalls += 1
                    return current.scImage
                }
                return switch image {
                case let image?: (image, area ?? shot.family.map(\.bounds).reduce(CGRect.null) { joint, bounds in joint.union(bounds) })
                case nil: throw WindowServerError(.noBackingStore)
                }
            }, markTransient: { [self] _ in state.withLock { current in current.markedTransientCount += 1 } })
    }
}

// --- [TESTS] ---------------------------------------------------------------------------

struct CaptureTests {
    @Test func captureServicePrefersScreenCaptureKitFallsBackToBackingStoreAndUnionsChildSheets() async throws {
        let transparent = try CGImage.bitmap(width: 16, height: 16)
        let visible = try CGImage.bitmap(width: 16, height: 16, fill: CGColor(srgbRed: 0.2, green: 0.6, blue: 0.9, alpha: 1))

        let windows = [
            WindowRecord(id: 10, ownerPID: 50, bounds: CGRect(x: 100, y: 100, width: 600, height: 400)),
            WindowRecord(id: 11, ownerPID: 50, bounds: CGRect(x: 150, y: 80, width: 400, height: 500), parentID: 10)
        ]
        let connection = try ServerConnection(transport: ServerTransport(openConnection: { 10 }, windows: { _, _, _ in windows }))
        let captureDouble = TestCaptureState()
        captureDouble.state.withLock { current in
            current.backingStoreImages = [transparent]
            current.scImage = visible
        }

        var service = CaptureService(connection: connection)
        service.source = captureDouble.makeSource()
        let captured = try await service.captureWindow(10)

        expectNoDifference(captureDouble.state.withLock(\.scCalls), 1)
        expectNoDifference(captureDouble.state.withLock(\.backingStoreCalls), 0)
        expectNoDifference(captureDouble.state.withLock(\.markedTransientCount), 1)
        expectNoDifference(captured.children, [11])
        expectNoDifference(captured.bounds, CGRect(x: 100, y: 80, width: 600, height: 500))

        captureDouble.state.withLock { current in
            current.scImage = nil
            current.backingStoreImages = [visible]
        }
        let fallbackCaptured = try await service.captureWindow(10)
        expectNoDifference(captureDouble.state.withLock(\.scCalls), 2)
        expectNoDifference(captureDouble.state.withLock(\.backingStoreCalls), 3)
        expectNoDifference(captureDouble.state.withLock(\.backingStoreRequests), [[10, 11], [10], [11]])
        expectNoDifference(fallbackCaptured.children, [11])

        captureDouble.state.withLock { current in current.backingStoreImages = [transparent] }
        let failure = await #expect(throws: WindowServerError.self) { _ = try await service.captureWindow(10) }
        let attemptCount: Int? =
            switch failure?.reason {
            case .attempts(let attempts): attempts.count
            default: nil
            }
        expectNoDifference(attemptCount, 2)
    }

    @Test func capturePreservesChildStackingAndQuartzCoordinates() async throws {
        let rootImage = try CGImage.bitmap(width: 200, height: 100, fill: CGColor(srgbRed: 1, green: 0, blue: 0, alpha: 1))
        let childImage = try CGImage.bitmap(width: 50, height: 40, fill: CGColor(srgbRed: 0, green: 0, blue: 1, alpha: 1))
        let behind = try CGImage.bitmap(width: 40, height: 40, fill: CGColor(srgbRed: 0, green: 1, blue: 0, alpha: 1))

        let windows = [
            WindowRecord(id: 11, ownerPID: 50, bounds: CGRect(x: 150, y: 60, width: 100, height: 80), parentID: 10),
            WindowRecord(id: 12, ownerPID: 50, bounds: CGRect(x: 125, y: 50, width: 80, height: 80), parentID: 10),
            WindowRecord(id: 10, ownerPID: 50, bounds: CGRect(x: 0, y: 0, width: 200, height: 100))
        ]
        let connection = try ServerConnection(transport: ServerTransport(openConnection: { 10 }, windows: { _, _, _ in windows }))
        let captureDouble = TestCaptureState()
        captureDouble.state.withLock { current in current.backingStoreImages = [rootImage, childImage, behind] }

        var service = CaptureService(connection: connection, method: .backingStore)
        service.source = captureDouble.makeSource()
        let captured = try await service.captureWindow(10)
        expectNoDifference(captured.bounds, CGRect(x: 0, y: 0, width: 250, height: 140))
        try #require(captured.image.width == 250 && captured.image.height == 140)
        let pixels = try captured.image.premultipliedRGBA8(in: CGColorSpace.sRGB)
        expectNoDifference(pixels[175, 80], SIMD4(0, 0, 255, 255))
        expectNoDifference(pixels[135, 80], SIMD4(0, 255, 0, 255))
        expectNoDifference(pixels[175, 20], SIMD4(255, 0, 0, 255))
        expectNoDifference(pixels[235, 20], .zero)
    }

    @Test func streamedFramesHoldTheStreamsOwnBufferUntilDetached() throws {
        var buffer: CVPixelBuffer?
        let options = [kCVPixelBufferIOSurfacePropertiesKey: [String: Any](), kCVPixelBufferMetalCompatibilityKey: true] as [CFString: Any]
        #expect(unsafe CVPixelBufferCreate(nil, 8, 4, kCVPixelFormatType_32BGRA, options as CFDictionary, &buffer) == kCVReturnSuccess)
        let source = try #require(buffer)
        let color = CIColor(red: 1, green: 0, blue: 0)
        CIContext().render(CIImage(color: color).cropped(to: CGRect(x: 0, y: 0, width: 8, height: 4)), to: source)
        let format = try CMVideoFormatDescription(imageBuffer: source)
        let sample = try CMSampleBuffer(imageBuffer: source, formatDescription: format, sampleTiming: CMSampleTimingInfo(duration: .invalid, presentationTimeStamp: .zero, decodeTimeStamp: .invalid))
        let attachments = try #require(CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: true) as? [NSMutableDictionary])
        attachments.first?[SCStreamFrameInfo.status.rawValue] = SCFrameStatus.complete.rawValue

        let info = try #require(ScreenFrameInfo(sample))
        let frame = try StreamedWindowFrame(sample, info: info, scope: .region(CGRect(x: 10, y: 20, width: 8, height: 4)))
        let own = try #require(unsafe CVPixelBufferGetIOSurface(source)?.takeUnretainedValue())
        #expect(frame.surface === own)
        let detached = try frame.detached()
        let copied = try #require(detached.surface)
        #expect(copied !== own)
        expectNoDifference(detached.bounds, frame.bounds)
        let (before, after) = (try #require(CIContext().createCGImage(frame.image, from: frame.image.extent)), try #require(CIContext().createCGImage(detached.image, from: detached.image.extent)))
        expectNoDifference(try after.premultipliedRGBA8(in: CGColorSpace.sRGB)[3, 2], try before.premultipliedRGBA8(in: CGColorSpace.sRGB)[3, 2])
    }

    @Test func wallpaperPaletteExpiresAtItsMaximumAge() async throws {
        let wallpaper = try CGImage.bitmap(width: 32, height: 32, fill: CGColor(srgbRed: 0.1, green: 0.4, blue: 0.9, alpha: 1))
        let captureCount = Mutex(0)
        let clock = ScheduledClock()
        let maximumAge = Duration.seconds(2)
        let service = WallpaperPaletteService(
            currentInstant: { clock.now },
            read: { _ throws(WindowServerError) in
                captureCount.withLock { count in count += 1 }
                return (
                    700, try WindowServerError.catching(as: WindowServerError.Reason.rendering) { () throws(RenderingError) in try ImagePalette.extract(from: CIImage(cgImage: wallpaper), count: 4) }
                )
            })

        let first = try await service.palette(maximumAge: maximumAge)
        let second = try await service.palette(maximumAge: maximumAge)
        expectNoDifference(captureCount.withLock { $0 }, 1)
        expectNoDifference(first, second)

        clock.advance(by: maximumAge)
        _ = try await service.palette(maximumAge: maximumAge)
        expectNoDifference(captureCount.withLock { $0 }, 2)
    }
}
