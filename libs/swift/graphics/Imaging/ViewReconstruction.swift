@unsafe @preconcurrency public import Metal
public import ReconstructionLayout
public import Rendering
internal import ShadingLayout
public import simd

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [MOTION]

extension Object_motion {
    public init(_ numbers: Range<UInt32>, previousFromCurrent transform: simd_float4x4, reactivity: Float = 0) {
        let columns = transform.columns
        self.init(previous_from_current: metal_packed_float4x4(rows: (columns.0, columns.1, columns.2, columns.3)), first: numbers.lowerBound, count: UInt32(numbers.count), reactivity: reactivity)
    }
}

extension Frame_motion {
    public init(_ camera: Camera, after previous: Camera? = nil, covering target: any MTLTexture, jitter: SIMD2<Float> = .zero) throws(RenderingError) {
        let (width, height) = (target.width, target.height)
        let earlier = previous.map { held -> Camera in
            let isShared = held.origin == camera.origin
            return isShared ? held : held.measured(from: camera.origin)
        } ?? camera
        self.init(current: try camera.view(width: width, height: height, jitter: jitter), previous: try earlier.view(width: width, height: height).camera, objects: 0)
    }
}

// --- [UPSCALING]

extension TemporalUpscaler {
    public func passes(_ frame: Frame, from camera: Camera, after previous: Camera? = nil, identifiers: (any MTLTexture)? = nil, moved objects: [Object_motion] = []) throws(RenderingError) -> [Pass] {
        let (isReversed, isWhole) = (camera.order == .reversed, frame.motionScale == .one)
        try RenderingError.require(!frame.motionIncludesJitter && isWhole && frame.depthReversed == isReversed, .parameters)
        let view = try Frame_motion(camera, after: previous, covering: frame.motion, jitter: frame.jitter)
        let results: [history_role: (any MTLTexture)?] = [.motion: frame.motion, .reactive: frame.reactiveMask]
        let moved = Frame_history.live.plan(seeing: view, reading: [.depth: frame.depth, .identifiers: identifiers], moved: objects, writing: results.compactMapValues(\.self))
        return [.plan(moved), .upscale(frame, using: self)]
    }
}

// --- [GATHERING]

extension Frame_history {
    public func plan(
        seeing view: Frame_motion, reading pictures: [history_role: (any MTLTexture)?], moved objects: [Object_motion] = [], writing results: [history_role: any MTLTexture] = [:],
        making made: Set<history_role> = [], seconds: Float? = nil, following stream: Pass.Plan.Stream? = nil
    ) -> Pass.Plan {
        let rows = objects.sorted { first, second in first.first < second.first }
        let moved: [history_role: Pass.Plan.Resource?] = rows.isEmpty ? [:] : [.objects: .array(rows)]
        let reading = pictures.mapValues { picture in picture.map { texture in Pass.Plan.Resource.texture(texture) } }.merging(moved) { _, rows in rows }
        var frame = self
        frame.accumulation.interval = seconds ?? accumulation.interval
        frame.view = Frame_motion(current: view.current, previous: view.previous, objects: UInt32(clamping: rows.count))
        return Pass.Plan(unsafe reconstruction_history_plan, frame, reading: reading, writing: results.mapValues { texture in .texture(texture) }, making: made, stream: stream, library: .imaging)
    }
}
