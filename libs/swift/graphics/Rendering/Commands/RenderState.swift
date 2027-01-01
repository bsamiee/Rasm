internal import MemberwiseInit
@unsafe @preconcurrency public import Metal

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct RenderState: Sendable {
    public var viewports: [MTLViewport] = []
    public var scissors: [MTLScissorRect] = []
    public var vertexAmplification: [MTLVertexAmplificationViewMapping] = []
    public var colorAttachmentMap: [Int] = []
    public var cullMode: MTLCullMode = .none
    public var frontFacing: MTLWinding = .clockwise
    public var triangleFill: MTLTriangleFillMode = .fill
    public var depthStencil: (any MTLDepthStencilState)? = nil
    public var stencilReference: (front: UInt32, back: UInt32) = (0, 0)
    public var depthBias: (constant: Float, slopeScale: Float, clamp: Float) = (0, 0, 0)
    public var depthClip: MTLDepthClipMode = .clip
    public var depthBounds: ClosedRange<Float> = 0...1
    public var blendColor: SIMD4<Float> = .zero
    public var visibility: (mode: MTLVisibilityResultMode, offset: Int) = (.disabled, 0)
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension RenderPassScope {
    mutating func configure(_ state: RenderState, outputs: RenderAttachments) {
        let extent = outputs.extent
        let whole = MTLViewport(originX: 0, originY: 0, width: Double(extent.x), height: Double(extent.y), znear: 0, zfar: 1)
        let clip = MTLScissorRect(x: 0, y: 0, width: extent.x, height: extent.y)
        let count = max(1, state.viewports.count, state.scissors.count)
        switch count {
        case 1:
            encoder.setViewport(state.viewports.first ?? whole)
            encoder.setScissorRect(state.scissors.first ?? clip)
        default:
            encoder.setViewports(state.viewports.isEmpty ? Array(repeating: whole, count: count) : state.viewports)
            encoder.setScissorRects(state.scissors.isEmpty ? Array(repeating: clip, count: count) : state.scissors)
        }
        switch state.vertexAmplification.first {
        case nil: encoder.setVertexAmplificationCount(1)
        case .some: encoder.setVertexAmplificationCount(state.vertexAmplification)
        }
        switch (outputs.mapsAttachments, state.colorAttachmentMap.isEmpty) {
        case (true, false):
            let mapping = MTLLogicalToPhysicalColorAttachmentMap()
            state.colorAttachmentMap.enumerated().forEach { logical, physical in mapping[logical] = physical }
            encoder.setColorAttachmentMap(mapping)
        case (true, true): encoder.setColorAttachmentMap(nil)
        case (false, _): ()
        }
        encoder.setCullMode(state.cullMode)
        encoder.setFrontFacing(state.frontFacing)
        encoder.setTriangleFillMode(state.triangleFill)
        setDepthStencilState(state.depthStencil)
        encoder.setStencilReferenceValue(front: state.stencilReference.front, back: state.stencilReference.back)
        encoder.setDepthBias(state.depthBias.constant, slopeScale: state.depthBias.slopeScale, clamp: state.depthBias.clamp)
        encoder.setDepthClipMode(state.depthClip)
        switch outputs.depthFormat {
        case .invalid: ()
        case _ where encoder.commandBuffer?.device.supportsFamily(.apple10) == true: encoder.setDepthTestBounds(state.depthBounds)
        default: ()
        }
        encoder.setBlendColor(red: state.blendColor.x, green: state.blendColor.y, blue: state.blendColor.z, alpha: state.blendColor.w)
        encoder.setVisibilityResultMode(state.visibility.mode, offset: state.visibility.mode == .disabled ? 0 : state.visibility.offset)
    }
}

extension RenderAttachments {
    func validate(_ state: RenderState, on device: any MTLDevice) throws(RenderingError) {
        let isPlaced = state.viewports.allSatisfy { viewport in
            [viewport.originX, viewport.originY, viewport.width, viewport.height].allSatisfy(\.isFinite) && viewport.width > 0 && viewport.height > 0 && (0...1).contains(viewport.znear)
                && (0...1).contains(viewport.zfar)
        }
        let isClipped = state.scissors.allSatisfy { clip in
            (0..<extent.x).contains(clip.x) && (0..<extent.y).contains(clip.y) && clip.width > 0 && clip.height > 0 && clip.width <= extent.x - clip.x && clip.height <= extent.y - clip.y
        }
        let views = max(1, state.viewports.count, state.scissors.count)
        let matches = (state.viewports.isEmpty || state.viewports.count == views) && (state.scissors.isEmpty || state.scissors.count == views)
        try RenderingError.require(matches && views <= 16 && isPlaced && isClipped, .region)
        let amplified = state.vertexAmplification
        try RenderingError.require(amplified.isEmpty || device.supportsVertexAmplificationCount(amplified.count), .parameters)
        try RenderingError.require(amplified.allSatisfy { mapping in mapping.viewportArrayIndexOffset < views && mapping.renderTargetArrayIndexOffset < layers }, .region)
        let physical = state.colorAttachmentMap
        try RenderingError.require(physical.allSatisfy(colorFormats.indices.contains) && Set(physical).count == physical.count, .region)
        let bounds = state.depthBounds
        try RenderingError.require(bounds.lowerBound >= 0 && bounds.upperBound <= 1 && (bounds == 0...1 || depthFormat != .invalid), .region)
        try RenderingError.require(bounds == 0...1 || device.supportsFamily(.apple10), .deviceFamily(.apple10))
        let stride = MemoryLayout<UInt64>.stride
        let isCounted = state.visibility.offset >= 0 && state.visibility.offset.isMultiple(of: stride) && state.visibility.offset <= visibilityLength - stride
        try RenderingError.require(state.visibility.mode == .disabled || isCounted, .region)
    }
}
