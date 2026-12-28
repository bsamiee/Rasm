internal import Algorithms
public import ImagingLayout
@unsafe @preconcurrency public import Metal
public import Rendering

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Video_path {
    public static let generationLimit = Int(video_copy_limit)

    public func advanced(by time: Double) -> Self {
        let frames = time / (Double(standard.raster.line) * Double(standard.raster.lines))
        var path = self
        path.frame &+= UInt32(truncatingIfNeeded: Int64(exactly: frames.rounded(.down)) ?? 0)
        return path
    }

    // --- [PASSES]

    public func passes(
        from picture: any MTLTexture, secondField: (any MTLTexture)? = nil, into target: any MTLTexture, generations: Int = 1, dropoutCoverage: (texture: any MTLTexture, least: Float)? = nil
    ) throws(RenderingError) -> [Pass] {
        try ImageGPU.requireCompatible([picture], target)
        let shown = try received(picture, secondField: secondField, generations: generations, dropoutCoverage: dropoutCoverage)
        return shown.passes + [ImageGPU.kernel("cubic_upsample", into: target, reading: [shown.picture])]
    }

    public func received(
        _ picture: any MTLTexture, secondField: (any MTLTexture)? = nil, generations: Int = 1, samplesPerCycle: Double = 4, dropoutCoverage: (texture: any MTLTexture, least: Float)? = nil
    ) throws(RenderingError) -> (picture: any MTLTexture, passes: [Pass]) {
        let raster = standard.raster
        let cycles = Double(standard.carrier.cycles) / Double(standard.carrier.run) * Double(raster.picture) / Double(raster.line)
        let width = Int(exactly: (samplesPerCycle * cycles).rounded(.up)) ?? 0
        let height = Int(raster.active)
        try RenderingError.require(1...Int(video_sample_limit) ~= width && 1...picture.device.maximumTexture2DExtent ~= height && raster.active <= raster.lines && standard.gamma > 0, .parameters)
        try RenderingError.require(0...Self.generationLimit ~= generations, .capacity(generations, limit: Self.generationLimit))
        let line = MTLSize(width: Int(video_phase_lanes), height: 1, depth: 1)
        let rows = Pass.Grid.threads(MTLSize(width: width, height: height, depth: 1), threadsPerThreadgroup: line)
        func stage(_ kernel: String, along path: Self, grid: Pass.Grid? = nil) -> (any MTLTexture, any MTLTexture) -> Pass {
            { input, output in ImageGPU.kernel(kernel, into: output, reading: [input], buffers: [.value(path)], grid: grid) }
        }
        let copies = (0..<(tape.deviation > 0 ? generations : 0)).flatMap { copy in
            var path = self
            path.generation &+= UInt32(copy)
            let record: (any MTLTexture, any MTLTexture) -> Pass =
                dropoutCoverage.map { coverage in
                    { [path] input, output in ImageGPU.kernel("tape_record_covered", into: output, reading: [input, coverage.texture], buffers: [.value(path), .value(coverage.least)], grid: rows) }
                } ?? stage("tape_record", along: path, grid: rows)
            return [record, stage("tape_play", along: path, grid: rows)]
        }
        let phase = stage("video_phase", along: self, grid: .threadgroups(MTLSize(width: 1, height: height, depth: 1), threadsPerThreadgroup: line))
        let modulation = standard.carrier.system == .video_color_system_secam && wiring != .video_wiring_component ? [phase] : []
        let reception = ["video_encode", "video_transmit", "video_demodulate", "video_decode", "video_synchronize"].map { kernel in stage(kernel, along: self, grid: rows) }
        let scan: (any MTLTexture, any MTLTexture) -> Pass =
            secondField.map { later in { input, output in ImageGPU.kernel("video_scan_fields", into: output, reading: [input, later], buffers: [.value(self)]) } } ?? stage("video_scan", along: self)
        let stages = [[scan], copies, modulation, reception].flatMap(\.self)
        let signals = try (0..<2).map { _ throws(RenderingError) in try ImageGPU.surface(picture, width: width, height: height) }
        let shown = try ImageGPU.surface(picture, width: width, height: height, format: .rgba16Float)
        try ImageGPU.requireCompatible([picture, secondField, dropoutCoverage?.texture].compactMap { $0 }, shown)
        try ImageGPU.requireWork(stages.count * Int(video_tap_limit), into: shown)
        let planes = [picture] + (1..<stages.count).map { index in signals[index % 2] } + [shown]
        return (shown, zip(stages, planes.adjacentPairs()).map { stage, planes in stage(planes.0, planes.1) })
    }
}
