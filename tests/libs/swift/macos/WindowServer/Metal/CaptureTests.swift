internal import Concurrency
internal import CoreGraphics
internal import CoreImage
internal import CoreMedia
internal import CoreVideo
internal import CustomDump
internal import Encoding
internal import Fixtures
internal import Foundation
internal import IOSurface
internal import Imaging
@unsafe @preconcurrency internal import Metal
internal import Processes
internal import Rendering
@unsafe @preconcurrency internal import ScreenCaptureKit
internal import TestSupport
internal import Testing

@testable internal import WindowServer

// --- [FIXTURES] ------------------------------------------------------------------------

private let root = CGRect(x: 100, y: 100, width: 600, height: 400)
private let red = CGColor(srgbRed: 1, green: 0, blue: 0, alpha: 1)
private let area = CGRect(x: 10, y: 20, width: 8, height: 4)

private func capture(
    _ windows: [WindowRecord], later: [WindowRecord]? = nil, backingStore: [CGWindowID: [CGImage]], method: CaptureMethod = .backingStore, screen: (image: CGImage, bounds: CGRect)? = nil,
    options: CaptureOptions = .init(), rejectsTransparentBackingStore: Bool = true, asked: Recorded<[CGWindowID]> = .init()
) async throws(WindowServerError) -> CapturedWindowFrame {
    let connection = try ServerConnection(
        transport: ServerTransport(processInstance: { pid in ProcessInstance(pid: pid, started: 7) }, windows: { _, selection, _, _ in selection == .all ? windows : later ?? windows }))
    defer { await connection.finish() }
    var service = CaptureService(connection: connection, method: method, rejectsTransparentBackingStore: rejectsTransparentBackingStore, scheduler: CaptureScheduler(clock: HeldClock.stopped) {})
    service.source = WindowCaptureSource(
        backingStore: { id, _, _ in
            asked.append([id])
            let images = backingStore[id]
            return images?.count == 1 ? images?.first : nil
        },
        screenCaptureKit: { _, area, _ throws(WindowServerError) in
            let shown = try WindowServerError.require(screen, or: .noBackingStore)
            return (Screenshot(image: shown.image, hdrImage: nil), area ?? shown.bounds)
        }, markTransient: { _ in })
    return try await service.captureWindow(10, options: options)
}

private func sample(_ status: SCFrameStatus, dirty: [CGRect] = [], content: CGRect? = nil, scale: Double? = nil, fill: CIColor = .red) throws -> CMSampleBuffer {
    var buffer: CVPixelBuffer?
    let options = [kCVPixelBufferIOSurfacePropertiesKey: [String: Any](), kCVPixelBufferMetalCompatibilityKey: true] as [CFString: Any]
    try #require(unsafe CVPixelBufferCreate(nil, 8, 4, kCVPixelFormatType_32BGRA, options as CFDictionary, &buffer) == kCVReturnSuccess)
    let source = try #require(buffer)
    CIContext(options: [.useSoftwareRenderer: true]).render(CIImage(color: fill).cropped(to: CGRect(x: 0, y: 0, width: 8, height: 4)), to: source)
    let format = try CMVideoFormatDescription(imageBuffer: source)
    let sample = try CMSampleBuffer(imageBuffer: source, formatDescription: format, sampleTiming: CMSampleTimingInfo(duration: .invalid, presentationTimeStamp: .zero, decodeTimeStamp: .invalid))
    let fields: [SCStreamFrameInfo: Any?] = [
        .status: status.rawValue, .dirtyRects: dirty.map { NSValue(rect: $0) }, .contentRect: content.map { NSValue(rect: $0) }, .scaleFactor: scale, .boundingRect: NSValue(rect: area),
        .presenterOverlayContentRect: NSValue(rect: area)
    ]
    fields.compactMapValues(\.self).forEach { key, value in sample.sampleAttachments[0][.init(rawValue: key.rawValue as CFString)] = value }
    return sample
}

private func frame(_ sample: CMSampleBuffer, copier: StreamedWindowFrame.Copier = .init()) throws -> StreamedWindowFrame {
    try StreamedWindowFrame(sample, info: #require(ScreenFrameInfo(sample)), scope: .region(area), copier: copier)
}

private func color(of frame: StreamedWindowFrame) throws -> SIMD4<UInt8> {
    try Raster(#require(CIContext(options: [.useSoftwareRenderer: true]).createCGImage(frame.image(), from: frame.image().extent)))[3, 2]
}

// --- [TESTS] ---------------------------------------------------------------------------

struct CaptureTests {
    private static let pair = [WindowRecord(id: 10, ownerPID: 50, bounds: root), WindowRecord(id: 11, ownerPID: 50, bounds: CGRect(x: 150, y: 80, width: 400, height: 500), parentID: 10)]

    private func palette() async throws -> ImagePalette? {
        try await ImagePalette.extract(from: CIImage(cgImage: CGImage.drawn(width: 32, height: 32, fill: CGColor(srgbRed: 0.1, green: 0.4, blue: 0.9, alpha: 1))), count: 4)
    }

    // --- [WINDOW_IMAGES]

    @Test(.gpu) func aWindowIsPicturedByTheFirstSourceThatHasAllOfIt() async throws {
        let (whole, cut, clear) = try (CGImage.drawn(width: 60, height: 40, fill: red), CGImage.drawn(width: 60, height: 5, fill: red), CGImage.drawn(width: 60, height: 40))
        let bounds = CGRect(x: 100, y: 80, width: 600, height: 500)
        func captured(_ kit: CGImage?, _ store: CGImage) async throws(WindowServerError) -> CapturedWindowFrame {
            try await capture(Self.pair, backingStore: [10: [store], 11: [clear]], method: .automatic, screen: kit.map { image in (image, bounds) })
        }
        let answers = try await [captured(whole, clear), captured(nil, whole)]
        expectNoDifference(answers.map { answer in CGSize(width: answer.image.width, height: answer.image.height) }, [CGSize(width: 60, height: 40), CGSize(width: 60, height: 50)])
        expectNoDifference(answers.map(\.bounds), [bounds, bounds])
        expectNoDifference(answers.map(\.children), [[11], [11]])
        let unavailable = WindowServerError.aggregate([.noBackingStore, .noBackingStore])
        await #expect(throws: unavailable) { try await captured(nil, clear) }
        await #expect(throws: unavailable) { try await captured(nil, cut) }
    }

    @Test(arguments: [
        WindowRecord(id: 10, ownerPID: 50, bounds: root, parentID: 9), WindowRecord(id: 10, ownerPID: 50, bounds: root.offsetBy(dx: 1, dy: 0)), WindowRecord(id: 10, ownerPID: 51, bounds: root)
    ]) func aWindowThatChangedSinceItWasFoundIsNotPictured(changed: WindowRecord) async throws {
        let (image, asked) = (try CGImage.drawn(width: 60, height: 40, fill: red), Recorded<[CGWindowID]>())
        await #expect(throws: WindowServerError.absent) { try await capture([Self.pair[0]], later: [changed], backingStore: [10: [image]], rejectsTransparentBackingStore: false, asked: asked) }
        expectNoDifference(asked.elements, [])
    }

    @Test(arguments: [0, 2]) func aStoreThatAnswersWithoutExactlyOnePictureHasNone(count: Int) async throws {
        let image = try CGImage.drawn(width: 60, height: 40, fill: red)
        await #expect(throws: WindowServerError.noBackingStore) {
            try await capture(Self.pair, backingStore: [10: [image], 11: Array(repeating: image, count: count)], rejectsTransparentBackingStore: false)
        }
    }

    @Test(arguments: [(CaptureMethod.automatic, WindowServerError.noBackingStore), (.backingStore, .refused)]) func aStoreIsNotAskedForWhatItCannotDraw(
        method: CaptureMethod, refusal: WindowServerError
    ) async {
        let asked = Recorded<[CGWindowID]>()
        await #expect(throws: refusal) { try await capture(Self.pair, backingStore: [:], method: method, options: .init(showsCursor: true), asked: asked) }
        expectNoDifference(asked.elements, [])
    }

    @Test(arguments: [root, root.offsetBy(dx: 1, dy: 0)]) func aPartThatShowsNothingOrLeavesItsPictureTakesNoTurn(part: CGRect) async throws {
        let checks = Recorded<Void>()
        let connection = try ServerConnection(transport: ServerTransport(windows: { _, _, _, _ in [] }))
        defer { await connection.finish() }
        let service = CaptureService(connection: connection, scheduler: CaptureScheduler(clock: HeldClock.stopped) { checks.append(()) })
        await #expect(throws: WindowServerError(CGError.illegalArgument)) { try await service.capture([(filter: SCContentFilter(), frame: part)], in: root) }
        expectNoDifference(checks.elements.count, 0)
    }

    @Test(.gpu) func everyPointOfACaptureShowsTheFrontWindowThatStandsThere() async throws {
        let windows: [(id: CGWindowID, bounds: CGRect, color: SIMD4<UInt8>)] = [
            (11, CGRect(x: 190, y: 90, width: 100, height: 80), SIMD4(0, 0, 255, 255)), (12, CGRect(x: 165, y: 80, width: 80, height: 80), SIMD4(0, 255, 0, 255)),
            (10, CGRect(x: 40, y: 30, width: 200, height: 100), SIMD4(255, 0, 0, 255))
        ]
        let records = windows.map { window in WindowRecord(id: window.id, ownerPID: 50, bounds: window.bounds, parentID: window.id == 10 ? nil : 10) }
        let images: [CGWindowID: [CGImage]] = try Dictionary(
            uniqueKeysWithValues: windows.map { window in
                let color = SIMD4<Double>(window.color) / 255
                let fill = CGColor(srgbRed: color.x, green: color.y, blue: color.z, alpha: color.w)
                return (window.id, [try CGImage.drawn(width: Int(window.bounds.width), height: Int(window.bounds.height), fill: fill)])
            })
        let asked = Recorded<[CGWindowID]>()
        let captured = try await capture(records, backingStore: images, asked: asked)
        expectNoDifference(asked.elements, [[10], [11], [12]])
        let expected = Raster<SIMD4<UInt8>>(width: 250, height: 140) { x, y in windows.first { window in window.bounds.contains(CGPoint(x: x + 40, y: y + 30)) }?.color ?? .zero }
        try Raster(captured.image).expect(matches: expected)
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
        let joined = try await capture(windows, backingStore: [10: [window], 11: [child]], rejectsTransparentBackingStore: false).image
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

    // --- [STREAMS]

    @Test func aDetachedFrameKeepsItsPictureAndOnlyItsOwnAttachments() throws {
        let copier = StreamedWindowFrame.Copier()
        let key = "Fixture.local" as CFString
        func copy(_ fill: CIColor, attachments: [CFString: String] = [:]) throws -> StreamedWindowFrame {
            let drawn = try sample(.complete, fill: fill)
            let buffer = try #require(drawn.imageBuffer)
            CVBufferSetAttachments(buffer, attachments as CFDictionary, .shouldNotPropagate)
            let source = try frame(drawn, copier: copier)
            let detached = try source.detached()
            #expect(source.surface.map(IOSurfaceGetID) != detached.surface.map(IOSurfaceGetID))
            return detached
        }
        func mode(of frame: StreamedWindowFrame) throws -> CVAttachmentMode? {
            var mode = CVAttachmentMode.shouldPropagate
            return unsafe try CVBufferCopyAttachment(#require(frame.image().pixelBuffer), key, &mode).map { _ in mode }
        }
        let kept = try copy(.red)
        let released = try {
            let tagged = try copy(.green, attachments: [key: "tagged"])
            expectNoDifference(try mode(of: tagged), .shouldNotPropagate)
            return tagged.surface.map(IOSurfaceGetID)
        }()
        let next = try copy(.blue)
        expectNoDifference(next.surface.map(IOSurfaceGetID), released)
        expectNoDifference(try mode(of: next), nil)
        expectNoDifference(try [kept, next].map(color(of:)), [SIMD4(255, 0, 0, 255), SIMD4(0, 0, 255, 255)])
    }

    @Test(.gpu) func aTextureOverAFrameSharesItsMemory() async throws {
        let connection = try ServerConnection(transport: ServerTransport())
        defer { await connection.finish() }
        let service = CaptureService(connection: connection, imagingQueue: try ImagingQueue(device: GPU.current.device))
        let captured = try frame(sample(.complete))
        let surface = try #require(captured.surface)
        let texture = try service.imaging.makeTexture(from: surface)
        expectNoDifference(try service.imaging.makeTextures(from: captured.pixels).map(\.index), [0])
        #expect(texture.iosurface === surface)
    }

    @Test func damageIsMeasuredInTheContentOfItsFrame() throws {
        let drawn = try frame(sample(.complete, dirty: [CGRect(x: 2, y: 0, width: 2, height: 1)], content: CGRect(x: 1, y: 0, width: 2, height: 2), scale: 2))
        expectNoDifference(drawn.info.boundingRect, area)
        expectNoDifference(drawn.info.presenterOverlayContentRect, area)
        expectNoDifference(drawn.contentPixels, CGRect(x: 2, y: 0, width: 4, height: 4))
        expectNoDifference(drawn.dirtyBounds, CGRect(x: 10, y: 20, width: 4, height: 1))
    }

    @Test(arguments: [(nil, true), (.blank, false)] as [(SCFrameStatus?, Bool)]) func aReaderThatSkipsFramesHearsOfAllThatChangedAndOfOneRest(between: SCFrameStatus?, isSettled: Bool) async throws {
        let output = CaptureStreamOutput(scope: .region(area))
        let first = try [sample(.complete, dirty: [CGRect(x: 0, y: 0, width: 2, height: 1)]), sample(.complete, dirty: [CGRect(x: 4, y: 2, width: 2, height: 1)])]
        let rest = try [between].compactMap(\.self).map { status in try sample(status) } + [sample(.idle)]
        (first + rest).forEach { sample in output.receive(sample, of: .screen) }
        var changes = output.changes.makeAsyncIterator()
        let read = try await changes.requireNext()
        output.receive(try sample(.idle), of: .screen)
        output.finish()
        let after = try await changes.next()
        #expect(read.frame != nil)
        expectNoDifference(read.changed, CGRect(x: 10, y: 20, width: 6, height: 3))
        expectNoDifference(read.isSettled, isSettled)
        #expect(after == nil)
    }

    @Test func aFinishedStreamStillHandsOverItsLastFrame() async throws {
        let output = CaptureStreamOutput(scope: .region(area))
        output.receive(try sample(.complete), of: .screen)
        output.finish(.unanswered)
        output.receive(try sample(.complete), of: .screen)
        var changes = output.changes.makeAsyncIterator()
        let last = try await changes.next()
        #expect(last?.frame != nil)
        await #expect(throws: WindowServerError.unanswered) { try await changes.next() }
    }

    // --- [WALLPAPER_PALETTE]

    @Test(.gpu) func aPaletteIsReadAgainOnceItReachesItsAge() async throws {
        let (clock, reads, extracted) = try await (HeldClock(), Recorded<Void>(), palette())
        let service = WallpaperPaletteService(clock: clock) { _ in
            reads.append(())
            return (700, extracted)
        }
        func count(after rest: Duration) async throws -> Int {
            clock.advance(by: rest)
            let shown = try await service.palette(maximumAge: .seconds(2))
            expectNoDifference(shown, extracted)
            return reads.elements.count
        }
        let counts = try await [count(after: .zero), count(after: .milliseconds(1999)), count(after: .milliseconds(1))]
        expectNoDifference(counts, [1, 1, 2])
    }

    @Test(.gpu, .timeLimit(.minutes(1))) func aWallpaperThatChangesWhileItIsReadIsReadAgain() async throws {
        let extracted = try await palette()
        let connection = try ServerConnection(transport: ServerTransport(windows: { _, _, _, _ in [WindowRecord(id: 700, ownerPID: 50, bounds: root)] }))
        defer { await connection.finish() }
        let (reads, read) = Call<Int, ImagePalette?>.held()
        let service = WallpaperPaletteService(clock: HeldClock()) { _ throws(WindowServerError) in (700, try await WindowServerError.catching { try await read(700) }) }
        async let shown = service.palette()
        let first = try await reads.requireFirst()
        service.invalidate(for: .window(700, .destroyed), on: connection)
        first.answer(nil)
        let second = try await reads.requireFirst()
        second.answer(extracted)
        let palette = try await shown
        expectNoDifference(palette, extracted)
    }
}
