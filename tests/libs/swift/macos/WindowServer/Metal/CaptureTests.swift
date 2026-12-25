internal import CoreGraphics
internal import CoreImage
internal import CoreMedia
internal import CoreVideo
internal import CustomDump
internal import Encoding
internal import Fixtures
internal import Foundation
internal import IOSurface
internal import Rendering
@unsafe @preconcurrency internal import ScreenCaptureKit
internal import Synchronization
internal import TestSupport
internal import Testing

@testable internal import WindowServer

// --- [FIXTURES] ------------------------------------------------------------------------

private final class TestCaptureState: Sendable {
    struct State: Sendable {
        var backingStoreImages: [CGImage] = []
        var scImage: CGImage?
    }

    let state = Mutex(State())

    func makeSource() -> WindowCaptureSource {
        WindowCaptureSource(
            backingStore: { [self] _, _, _ in state.withLock(\.backingStoreImages) },
            screenCaptureKit: { [self] _, area, shot async throws(WindowServerError) -> (image: CGImage, bounds: CGRect) in
                switch state.withLock(\.scImage) {
                case let image?: (image, area ?? shot.family.map(\.bounds).reduce(CGRect.null) { joint, bounds in joint.union(bounds) })
                case nil: throw WindowServerError.noBackingStore
                }
            }, markTransient: { _ in })
    }
}

private func sample(_ status: SCFrameStatus, dirty: [CGRect] = [], fill: CIColor = .red) throws -> CMSampleBuffer {
    var buffer: CVPixelBuffer?
    let options = [kCVPixelBufferIOSurfacePropertiesKey: [String: Any](), kCVPixelBufferMetalCompatibilityKey: true] as [CFString: Any]
    #expect(unsafe CVPixelBufferCreate(nil, 8, 4, kCVPixelFormatType_32BGRA, options as CFDictionary, &buffer) == kCVReturnSuccess)
    let source = try #require(buffer)
    CIContext().render(CIImage(color: fill).cropped(to: CGRect(x: 0, y: 0, width: 8, height: 4)), to: source)
    let format = try CMVideoFormatDescription(imageBuffer: source)
    let sample = try CMSampleBuffer(imageBuffer: source, formatDescription: format, sampleTiming: CMSampleTimingInfo(duration: .invalid, presentationTimeStamp: .zero, decodeTimeStamp: .invalid))
    let attachments = try #require(CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: true) as? [NSMutableDictionary])
    attachments.first?[SCStreamFrameInfo.status.rawValue] = status.rawValue
    attachments.first?[SCStreamFrameInfo.dirtyRects.rawValue] = dirty.map { rect in NSValue(rect: rect) }
    return sample
}

// --- [TESTS] ---------------------------------------------------------------------------

struct CaptureTests {
    @Test func aWindowIsPicturedByTheFirstSourceThatHasAllOfIt() async throws {
        let red = CGColor(srgbRed: 1, green: 0, blue: 0, alpha: 1)
        let (whole, cut, clear) = try (CGImage.drawn(width: 60, height: 40, fill: red), CGImage.drawn(width: 60, height: 5, fill: red), CGImage.drawn(width: 60, height: 40))
        let windows = [
            WindowRecord(id: 10, ownerPID: 50, bounds: CGRect(x: 100, y: 100, width: 600, height: 400)),
            WindowRecord(id: 11, ownerPID: 50, bounds: CGRect(x: 150, y: 80, width: 400, height: 500), parentID: 10)
        ]
        let connection = try ServerConnection(transport: ServerTransport(openConnection: { 10 }, windows: { _, _, _ in windows }))
        let captured = { (kit: CGImage?, store: CGImage) async throws(WindowServerError) -> CapturedWindowFrame in
            let double = TestCaptureState()
            double.state.withLock { current in (current.scImage, current.backingStoreImages) = (kit, [store]) }
            var service = CaptureService(connection: connection)
            service.source = double.makeSource()
            return try await service.captureWindow(10)
        }
        let answers = try await [captured(whole, clear), captured(nil, whole)]
        expectNoDifference(answers.map { answer in CGSize(width: answer.image.width, height: answer.image.height) }, [CGSize(width: 60, height: 40), CGSize(width: 60, height: 50)])
        expectNoDifference(answers.map(\.bounds), Array(repeating: CGRect(x: 100, y: 80, width: 600, height: 500), count: 2))
        expectNoDifference(answers.map(\.children), [[11], [11]])
        await #expect(throws: WindowServerError.self) { try await captured(nil, clear) }
        await #expect(throws: WindowServerError.self) { try await captured(nil, cut) }
    }

    @Test func capturePreservesChildStackingAndQuartzCoordinates() async throws {
        let rootImage = try CGImage.drawn(width: 200, height: 100, fill: CGColor(srgbRed: 1, green: 0, blue: 0, alpha: 1))
        let childImage = try CGImage.drawn(width: 50, height: 40, fill: CGColor(srgbRed: 0, green: 0, blue: 1, alpha: 1))
        let behind = try CGImage.drawn(width: 40, height: 40, fill: CGColor(srgbRed: 0, green: 1, blue: 0, alpha: 1))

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
        let pixels = try Raster(captured.image)
        expectNoDifference(pixels[175, 80], SIMD4(0, 0, 255, 255))
        expectNoDifference(pixels[135, 80], SIMD4(0, 255, 0, 255))
        expectNoDifference(pixels[175, 20], SIMD4(255, 0, 0, 255))
        expectNoDifference(pixels[235, 20], .zero)
    }

    @Test func streamedFramesHoldTheStreamsOwnBufferUntilDetached() throws {
        let sample = try sample(.complete)
        let source = try #require(sample.imageBuffer)
        let info = try #require(ScreenFrameInfo(sample))
        let frame = try StreamedWindowFrame(sample, info: info, scope: .region(CGRect(x: 10, y: 20, width: 8, height: 4)))
        let own = try #require(unsafe CVPixelBufferGetIOSurface(source)?.takeUnretainedValue())
        #expect(frame.surface === own)
        let detached = try frame.detached()
        let copied = try #require(detached.surface)
        #expect(copied !== own)
        expectNoDifference(detached.bounds, frame.bounds)
        let (before, after) = (try #require(CIContext().createCGImage(frame.image, from: frame.image.extent)), try #require(CIContext().createCGImage(detached.image, from: detached.image.extent)))
        expectNoDifference(try Raster(after)[3, 2], try Raster(before)[3, 2])
    }

    @Test func aReaderThatSkipsFramesHearsOfAllThatChangedAndOfOneRest() async throws {
        let output = CaptureStreamOutput(scope: .region(CGRect(x: 10, y: 20, width: 8, height: 4)))
        output.receive(try sample(.complete, dirty: [CGRect(x: 0, y: 0, width: 2, height: 1)]), of: .screen)
        output.receive(try sample(.complete, dirty: [CGRect(x: 4, y: 2, width: 2, height: 1)]), of: .screen)
        output.receive(try sample(.idle), of: .screen)
        var changes = output.changes.makeAsyncIterator()
        let read = try #require(try await changes.next())
        output.receive(try sample(.idle), of: .screen)
        output.finish()
        let after = try await changes.next()

        #expect(read.frame != nil)
        #expect(read.changed == CGRect(x: 10, y: 20, width: 6, height: 3))
        #expect(read.isSettled)
        #expect(after?.isSettled == nil)
    }

    @Test func aFinishedStreamStillHandsOverItsLastFrame() async throws {
        let output = CaptureStreamOutput(scope: .region(CGRect(x: 0, y: 0, width: 8, height: 4)))
        output.receive(try sample(.complete), of: .screen)
        output.finish(.unanswered)
        output.receive(try sample(.complete), of: .screen)
        var changes = output.changes.makeAsyncIterator()
        let last = try await changes.next()
        #expect(last?.frame != nil)
        await #expect(throws: WindowServerError.unanswered) { try await changes.next() }
    }

    @Test func wallpaperPaletteExpiresAtItsMaximumAge() async throws {
        let wallpaper = try CGImage.drawn(width: 32, height: 32, fill: CGColor(srgbRed: 0.1, green: 0.4, blue: 0.9, alpha: 1))
        let captureCount = Mutex(0)
        let clock = HeldClock()
        let maximumAge = Duration.seconds(2)
        let service = WallpaperPaletteService(
            currentInstant: { clock.now },
            read: { _ throws(WindowServerError) in
                captureCount.withLock { count in count += 1 }
                return (700, try await WindowServerError.catching { try await ImagePalette.extract(from: CIImage(cgImage: wallpaper), count: 4) })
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
