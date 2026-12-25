internal import CoreGraphics
internal import CoreImage
internal import CoreMedia
internal import CoreVideo
internal import CustomDump
internal import Encoding
internal import Fixtures
internal import Foundation
internal import IOSurface
@unsafe @preconcurrency internal import Metal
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
            screenCaptureKit: { [self] _, area, shot async throws(WindowServerError) -> (screenshot: Screenshot, bounds: CGRect) in
                switch state.withLock(\.scImage) {
                case let image?: (Screenshot(image: image, hdrImage: nil), area ?? shot.family.map(\.bounds).reduce(CGRect.null) { joint, bounds in joint.union(bounds) })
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
    CIContext(options: [.useSoftwareRenderer: true]).render(CIImage(color: fill).cropped(to: CGRect(x: 0, y: 0, width: 8, height: 4)), to: source)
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

    @Test func everyPointOfACaptureShowsTheFrontWindowThatStandsThere() async throws {
        let windows: [(id: CGWindowID, bounds: CGRect, color: SIMD4<UInt8>)] = [
            (11, CGRect(x: 190, y: 90, width: 100, height: 80), SIMD4(0, 0, 255, 255)), (12, CGRect(x: 165, y: 80, width: 80, height: 80), SIMD4(0, 255, 0, 255)),
            (10, CGRect(x: 40, y: 30, width: 200, height: 100), SIMD4(255, 0, 0, 255))
        ]
        let records = windows.map { window in WindowRecord(id: window.id, ownerPID: 50, bounds: window.bounds, parentID: window.id == 10 ? nil : 10) }
        let images: [CGWindowID: CGImage] = try Dictionary(
            uniqueKeysWithValues: windows.map { window in
                let color = SIMD4<Double>(window.color) / 255
                let fill = CGColor(srgbRed: color.x, green: color.y, blue: color.z, alpha: color.w)
                return (window.id, try CGImage.drawn(width: Int(window.bounds.width), height: Int(window.bounds.height), fill: fill))
            })
        let connection = try ServerConnection(transport: ServerTransport(openConnection: { 10 }, windows: { _, _, _ in records }))
        var service = CaptureService(connection: connection, method: .backingStore)
        service.source = WindowCaptureSource(
            backingStore: { ids, _, _ in ids.compactMap { id in images[id] } }, screenCaptureKit: { _, _, _ throws(WindowServerError) in throw .noBackingStore }, markTransient: { _ in })
        let captured = try await service.captureWindow(10)
        let expected = Raster<SIMD4<UInt8>>(width: 250, height: 140) { x, y in windows.first { window in window.bounds.contains(CGPoint(x: x + 40, y: y + 30)) }?.color ?? .zero }
        try Raster(captured.image).expect(matches: expected)
    }

    @Test func aDetachedFrameKeepsItsPictureOnceTheStreamDrawsTheNextOne() throws {
        let drawn = try sample(.complete, fill: .red)
        let (buffer, area) = (try #require(drawn.imageBuffer), CGRect(x: 0, y: 0, width: 8, height: 4))
        let context = CIContext(options: [.useSoftwareRenderer: true])
        let read = { (frame: StreamedWindowFrame) in try Raster(#require(context.createCGImage(frame.image, from: frame.image.extent)))[3, 2] }
        let lent = try StreamedWindowFrame(drawn, info: #require(ScreenFrameInfo(drawn)), scope: .region(area))
        let (detached, first) = (try lent.detached(), try read(lent))
        context.render(CIImage(color: .blue).cropped(to: area), to: buffer)
        expectNoDifference(try read(detached), first)
        #expect(try read(lent) != first)
    }

    @Test func aStreamCopiesIntoABufferNobodyHoldsAnyMore() throws {
        let copier = StreamedWindowFrame.Copier()
        let area = CGRect(x: 0, y: 0, width: 8, height: 4)
        let copy = { (fill: CIColor) in
            let drawn = try sample(.complete, fill: fill)
            return try StreamedWindowFrame(drawn, info: #require(ScreenFrameInfo(drawn)), scope: .region(area), copier: copier).detached()
        }
        let identity = { (frame: StreamedWindowFrame) -> IOSurfaceID? in frame.surface.map { surface in IOSurfaceGetID(surface) } }
        let kept = try copy(.red)
        let released = try identity(copy(.green))
        let next = try copy(.blue)
        let context = CIContext(options: [.useSoftwareRenderer: true])
        let picture = try Raster(#require(context.createCGImage(kept.image, from: area)))[3, 2]

        #expect(released != nil)
        #expect(identity(next) == released)
        #expect(identity(kept) != released)
        #expect(picture == SIMD4(255, 0, 0, 255))
    }

    @Test(.gpu) func aTextureOverAFrameSharesItsMemory() throws {
        let drawn = try sample(.complete)
        let frame = try StreamedWindowFrame(drawn, info: #require(ScreenFrameInfo(drawn)), scope: .region(CGRect(x: 0, y: 0, width: 8, height: 4)))
        let connection = try ServerConnection(transport: ServerTransport(openConnection: { 10 }))
        let service = CaptureService(connection: connection, imagingQueue: try ImagingQueue(device: GPU.current.device))
        let held = try service.makeTexture(over: frame)
        let surface = try #require(held.frame.surface)
        #expect(held.texture.iosurface === surface)
    }

    @Test func aPictureJoinedFromPartsKeepsWhatIsBrighterThanWhite() async throws {
        let space = CGColorSpace.extendedLinearSRGB
        let layout = CGBitmapInfo(alpha: .premultipliedLast, component: .float, byteOrder: .order16Little)
        let color = CGColorSpace(name: space).flatMap { space in unsafe CGColor(colorSpace: space, components: [2, 2, 2, 1]) }
        let bright = try #require(color)
        let window = try CGImage.drawn(width: 40, height: 40, space: space, layout: layout, bitsPerComponent: 16, fill: bright)
        let child = try CGImage.drawn(width: 40, height: 40, fill: CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 1))
        let windows = [
            WindowRecord(id: 10, ownerPID: 50, bounds: CGRect(x: 0, y: 0, width: 40, height: 40)), WindowRecord(id: 11, ownerPID: 50, bounds: CGRect(x: 60, y: 0, width: 40, height: 40), parentID: 10)
        ]
        let double = TestCaptureState()
        double.state.withLock { current in current.backingStoreImages = [window, child] }
        let connection = try ServerConnection(transport: ServerTransport(openConnection: { 10 }, windows: { _, _, _ in windows }))
        var service = CaptureService(connection: connection, method: .backingStore, rejectsTransparentBackingStore: false)
        service.source = double.makeSource()
        let joined = try await service.captureWindow(10).image

        let floats = CGBitmapInfo(alpha: .premultipliedLast, component: .float, byteOrder: .order32Little)
        let shown = try CGImage.drawn(width: joined.width, height: joined.height, space: space, layout: floats, bitsPerComponent: 32) { context in
            context.contentToneMappingInfo = .none
            context.draw(joined, in: CGRect(x: 0, y: 0, width: joined.width, height: joined.height))
        }
        let bytes = try #require(shown.dataProvider?.data as Data?)
        let row = 20 * shown.bytesPerRow
        let red = { (x: Int) -> Float in
            let offset: Int = row + x * MemoryLayout<SIMD4<Float>>.stride
            return unsafe bytes.withUnsafeBytes { pixels in unsafe pixels.loadUnaligned(fromByteOffset: offset, as: Float.self) }
        }
        let (inWindow, between, inChild) = (red(20), red(50), red(80))
        #expect(inWindow > 1.5)
        #expect(between == 0)
        #expect(abs(inChild - 1) < 0.05)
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
