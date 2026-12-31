internal import AVFoundation
internal import CoreMedia
internal import CustomDump
internal import Fixtures
internal import Foundation
internal import Rendering
internal import TestSupport
internal import Testing

@testable internal import Imaging

// --- [FIXTURES] ------------------------------------------------------------------------

private let rate = 48_000.0

private func recorded(_ channels: [[Float]], in folder: URL) throws -> URL {
    let url = folder.appending(component: "impulses.wav")
    let format = try #require(AVAudioFormat(standardFormatWithSampleRate: rate, channels: AVAudioChannelCount(channels.count)))
    let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(channels[0].count)))
    buffer.frameLength = buffer.frameCapacity
    try channels.enumerated().forEach { index, samples in
        switch unsafe buffer.mutableChannelData(index) {
        case .float(var channel): channel.updateAll(copying: samples.span)
        default: throw RenderingError.unmet(.requiredInput)
        }
    }
    try AVAudioFile(forWriting: url, settings: format.settings).write(from: buffer)
    return url
}

@MainActor private func heard(_ item: AVPlayerItem) async throws -> [SIMD2<Float>] {
    let settings: [String: Any] = [
        AVFormatIDKey: kAudioFormatLinearPCM, AVLinearPCMBitDepthKey: 32, AVLinearPCMIsFloatKey: true, AVLinearPCMIsBigEndianKey: false, AVLinearPCMIsNonInterleaved: false, AVSampleRateKey: rate,
        AVNumberOfChannelsKey: 2
    ]
    let output = AVAssetReaderAudioMixOutput(audioTracks: try await item.asset.loadTracks(withMediaType: .audio), audioSettings: settings)
    output.audioMix = item.audioMix
    let samples = try output.samples(of: item.asset)
    defer { extendLifetime(item) }
    let blocks = AsyncThrowingStream(unfolding: { try await samples.next() })
    return try await blocks.reduce(into: [SIMD2<Float>]()) { @Sendable heard, block in
        let bytes = try block.withUnsafeSampleBuffer { buffer in try #require(buffer.dataBuffer).dataBytes() }
        heard += unsafe bytes.withUnsafeBytes { bytes in
            stride(from: 0, to: bytes.count, by: MemoryLayout<SIMD2<Float>>.stride).map { place in unsafe bytes.loadUnaligned(fromByteOffset: place, as: SIMD2<Float>.self) }
        }
    }
}

// --- [TESTS] ---------------------------------------------------------------------------

@MainActor @Suite(.temporaryFolder) struct ClipSoundTests {
    @Test func aSoundPlayedBackwardKeepsItsFramesInOrderAndItsChannelsApartAcrossTheBlocksItIsTurnedIn() async throws {
        let (count, block) = (72_000, 65_536)
        let edge = count - block
        let channels = [edge - 1, edge].map { place in (0..<count).map { frame in frame == place ? Float(1) : 0 } }
        let sound = ClipSound(try recorded(channels, in: TemporaryFolder.current.url), start: .seconds(1.5), speed: -1, keepsPitch: false)
        let made = try await [sound].playerItem(over: .still(lasting: .seconds(1.5)))
        let frames = try await heard(#require(made))
        #expect(frames.count == count)
        let loud = frames.enumerated().filter { _, frame in frame.max() > 0.5 }
        expectNoDifference(loud.map(\.offset), [block - 1, block])
        expectNoDifference(loud.map { _, frame in frame.snapped(to: frame.x > frame.y ? SIMD2(1, 0) : SIMD2(0, 1), within: 1e-4) }, [SIMD2(0, 1), SIMD2(1, 0)])
    }

    @Test(arguments: [("speed", ClipSpeed(.nan), 1, nil), ("volume", 1, -1, nil), ("volume", 1, .infinity, nil), ("loop", 1, 1, .zero)] as [(String, ClipSpeed, Float, Duration?)])
    func aSoundNobodyCouldPlayIsRefusedBeforeItsFileIsRead(place: String, speed: ClipSpeed, volume: Float, loop: Duration?) async throws {
        let absent = try TemporaryFolder.current.url.appending(component: "absent.wav")
        let refused = await #expect(throws: RenderingError.self) { try await [ClipSound(absent, speed: speed, volume: volume, loop: loop)].playerItem(over: .still()) }
        #expect(refused?.refusal?.place == place)
        #expect(refused?.refusal?.reason == .invalid)
    }

    @Test func aSilentSoundNeedsNoFileAndLeavesNothingToPlay() async throws {
        let absent = try TemporaryFolder.current.url.appending(component: "absent.wav")
        let item = try await [ClipSound(absent, volume: 0)].playerItem(over: .still())
        #expect(item == nil)
    }
}
