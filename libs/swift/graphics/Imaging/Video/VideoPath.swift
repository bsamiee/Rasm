internal import Algorithms
public import ImagingLayout
internal import MemberwiseInit
@unsafe @preconcurrency public import Metal
public import Rendering

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct VideoPictures: Sendable {
    public var laterField: (any MTLTexture)? = nil
    public var drives: [any MTLTexture] = []
    public var shown: (any MTLTexture)? = nil
}

private struct VideoStage {
    var kernel: String
    var wiring: Video_wiring
    var drive: Video_drive = .video_drive_none
    var records: [Pass.Argument] = []
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Video_path {
    public var sampleCount: Int {
        let carrier = standard.carrier
        return Int(exactly: ((samples > 0 ? Double(samples) : 4) * Double(carrier.cycles) / Double(max(carrier.run, 1))).rounded(.up)) ?? 0
    }

    private var frame: UInt32 {
        let frames = (seconds / (Double(standard.raster.line) * Double(standard.raster.lines))).rounded(.down)
        return UInt32(truncatingIfNeeded: Int64(exactly: max(frames, 0)) ?? 0)
    }

    private var linkRows: [Video_link] { withUnsafeBytes(of: links) { rows in unsafe Array(rows.bindMemory(to: Video_link.self)) } }

    // --- [PASSES]

    public func passes(from picture: any MTLTexture, into target: any MTLTexture, beside pictures: VideoPictures = .init()) throws(RenderingError) -> [Pass] {
        try ImageGPU.requireCompatible([picture], target)
        let shown = try received(picture, beside: pictures)
        return shown.passes + [ImageGPU.kernel("imaging_cubic_upsample", into: target, reading: [shown.picture])]
    }

    public func received(_ picture: any MTLTexture, beside pictures: VideoPictures = .init()) throws(RenderingError) -> (picture: any MTLTexture, passes: [Pass]) {
        let raster = standard.raster
        let (width, lines) = (sampleCount, Int(raster.lines))
        try RenderingError.require(Int(video_lanes)...Int(video_sample_limit) ~= width && 1...Int(video_line_limit) ~= lines && 1..<raster.lines ~= raster.active && standard.gamma > 0, .parameters)
        try RenderingError.require(linkRows.allSatisfy { link in link.copies <= UInt32(video_copy_limit) }, .capacity(Int(linkRows.map(\.copies).max() ?? 0), limit: Int(video_copy_limit)))
        let route = self.route
        let signals = try (0..<2).map { _ throws(RenderingError) in try ImageGPU.surface(picture, width: width, height: lines) }
        let source = try ImageGPU.surface(picture, width: width, height: lines)
        let filmed = ImageGPU.kernel("imaging_video_scan", into: source, reading: [picture, pictures.laterField, nil], buffers: [signal(.video_wiring_component, at: 0), .value(camera)])
        let drives = try driving(route.stages, by: pictures, like: picture)
        let decoder = rewired(receiver.decoder, from: route.wiring, to: .video_wiring_component)
        let planes = [source] + (0..<(route.stages.count + decoder.count)).map { index in signals[index % 2] }
        let stages = zip((route.stages + decoder).indexed(), planes.adjacentPairs()).map { stage, planes in lined(stage.element, at: stage.index + 1, from: planes.0, driving: drives, into: planes.1) }
        let decoded = planes[planes.count - 1]
        let pulses = try ImageGPU.surface(picture, width: 2, height: lines)
        let timing = try ImageGPU.surface(picture, width: 3, height: lines)
        let shown = try ImageGPU.surface(picture, width: Int((Double(width) * Double(raster.picture / raster.line)).rounded(.up)), height: Int(raster.active), format: .rgba16Float)
        let (sent, one) = (signal(route.wiring, at: 0), MTLSize(width: 1, height: 1, depth: 1))
        let line = MTLSize(width: Int(video_lanes), height: 1, depth: 1)
        let set = [
            ImageGPU.kernel(
                "imaging_video_measure", into: pulses, reading: [decoded], buffers: [sent], grid: .threadgroups(MTLSize(width: 1, height: lines, depth: 1), threadsPerThreadgroup: line)),
            ImageGPU.kernel("imaging_video_lock", into: timing, reading: [pulses, nil], buffers: [sent, .value(receiver)], grid: .threadgroups(one, threadsPerThreadgroup: one)),
            ImageGPU.kernel("imaging_video_sweep", into: shown, reading: [decoded, timing], buffers: [sent, .value(receiver)])
        ]
        return (shown, [filmed] + drives.values.map(\.pass) + stages + set)
    }

    // --- [STAGES]

    private var route: (stages: [VideoStage], wiring: Video_wiring) {
        let crossings = linkRows.flatMap { link in Array(repeating: link, count: Int(link.copies)) }
        let sent = crossings.reduce(into: (stages: [VideoStage](), wiring: Video_wiring.video_wiring_component)) { held, link in
            let taped = link.tape.deviation > 0
            held.stages += rewired(receiver.decoder, from: held.wiring, to: link.channel.wiring) + crossing(link) + (taped ? copying(link) : [])
            held.wiring = taped ? .video_wiring_component : link.channel.wiring
        }
        let last = crossings.last?.channel.wiring ?? .video_wiring_component
        return (sent.stages + rewired(receiver.decoder, from: sent.wiring, to: last), last)
    }

    private func rewired(_ decoder: Video_decoder, from before: Video_wiring, to after: Video_wiring) -> [VideoStage] {
        let decoding = ["imaging_video_demodulate", "imaging_video_decode"].map { kernel in VideoStage(kernel: kernel, wiring: before, records: [.value(decoder)]) }
        let phase = standard.carrier.system == .video_color_system_secam ? [VideoStage(kernel: "imaging_video_phase", wiring: after)] : []
        return before == after
            ? [] : (before == .video_wiring_component ? [] : decoding) + (after == .video_wiring_component ? [] : phase + [VideoStage(kernel: "imaging_video_encode", wiring: after)])
    }

    private func crossing(_ link: Video_link) -> [VideoStage] {
        let (patch, channel) = (link.patch, link.channel)
        let bends = [patch.gain, patch.bias, patch.fold, patch.smear, patch.oscillator, patch.mix, patch.product, patch.key_width, patch.pull].contains { $0 != 0 }
        let disturbs = [channel.loss, channel.carrier_noise, channel.noise, channel.bandwidth, channel.echo, channel.beat, channel.hum].contains { $0 != 0 }
        return (bends ? [VideoStage(kernel: "imaging_video_patch", wiring: channel.wiring, drive: link.drive, records: [.value(patch)])] : [])
            + (disturbs ? [VideoStage(kernel: "imaging_video_transmit", wiring: channel.wiring, records: [.value(channel)])] : [])
    }

    private func copying(_ link: Video_link) -> [VideoStage] {
        rewired(link.tape.input, from: link.channel.wiring, to: .video_wiring_component)
            + ["imaging_tape_record", "imaging_tape_play"].map { kernel in VideoStage(kernel: kernel, wiring: .video_wiring_component, drive: link.drive, records: [.value(link.tape)]) }
    }

    private func driving(_ stages: [VideoStage], by pictures: VideoPictures, like reference: any MTLTexture) throws(RenderingError) -> [Video_drive: (signal: any MTLTexture, pass: Pass)] {
        let numbered: [Video_drive] = [.video_drive_first, .video_drive_second, .video_drive_third, .video_drive_fourth]
        let supplied = zip(numbered, pictures.drives).map { drive, picture in (drive, picture) } + (pictures.shown.map { [(Video_drive.video_drive_shown, $0)] } ?? [])
        let used = supplied.filter { drive, _ in stages.contains { $0.drive == drive } }
        let scanned = try used.map { drive, picture throws(RenderingError) -> (Video_drive, (signal: any MTLTexture, pass: Pass)) in
            let signal = try ImageGPU.surface(reference, width: sampleCount, height: Int(standard.raster.lines))
            let records = [self.signal(.video_wiring_component, at: 0), .value(Video_camera())]
            return (drive, (signal: signal, pass: ImageGPU.kernel("imaging_video_scan", into: signal, reading: [picture, nil, nil], buffers: records)))
        }
        return Dictionary(uniqueKeysWithValues: scanned)
    }

    private func signal(_ wiring: Video_wiring, at place: Int) -> Pass.Argument {
        .value(Video_signal(standard: standard, wiring: wiring, frame: frame, place: UInt32(place), seed: seed))
    }

    private func lined(_ stage: VideoStage, at place: Int, from input: any MTLTexture, driving drives: [Video_drive: (signal: any MTLTexture, pass: Pass)], into output: any MTLTexture) -> Pass {
        let phased = stage.kernel == "imaging_video_phase"
        let lanes = phased ? Int(video_phase_lanes) : Int(video_lanes)
        let groups = MTLSize(width: phased ? 1 : (output.width + lanes - 1) / lanes, height: output.height, depth: 1)
        return ImageGPU.kernel(
            stage.kernel, into: output, reading: stage.drive == .video_drive_none ? [input] : [input, drives[stage.drive]?.signal], buffers: [signal(stage.wiring, at: place)] + stage.records,
            grid: .threadgroups(groups, threadsPerThreadgroup: MTLSize(width: lanes, height: 1, depth: 1)))
    }
}
