internal import MemberwiseInit
@unsafe @preconcurrency public import Metal

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct RenderState: Sendable {
    public var viewports: [MTLViewport] = []
    public var scissors: [MTLScissorRect] = []
    public var cullMode: MTLCullMode = .none
    public var frontFacing: MTLWinding = .clockwise
    public var triangleFill: MTLTriangleFillMode = .fill
    public var depthStencil: (any MTLDepthStencilState)? = nil
    public var stencilReference: (front: UInt32, back: UInt32) = (0, 0)
    public var depthBias: (constant: Float, slopeScale: Float, clamp: Float) = (0, 0, 0)
    public var depthClip: MTLDepthClipMode = .clip
    public var blendColor: SIMD4<Float> = .zero
    public var visibility: (mode: MTLVisibilityResultMode, offset: Int) = (.disabled, 0)
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension RenderPassScope {
    mutating func configure(_ state: RenderState, extent: SIMD2<Int>) {
        let whole = MTLViewport(originX: 0, originY: 0, width: Double(extent.x), height: Double(extent.y), znear: 0, zfar: 1)
        encoder.setViewports(state.viewports.isEmpty ? [whole] : state.viewports)
        encoder.setScissorRects(state.scissors.isEmpty ? [MTLScissorRect(x: 0, y: 0, width: extent.x, height: extent.y)] : state.scissors)
        encoder.setCullMode(state.cullMode)
        encoder.setFrontFacing(state.frontFacing)
        encoder.setTriangleFillMode(state.triangleFill)
        setDepthStencilState(state.depthStencil)
        encoder.setStencilReferenceValue(front: state.stencilReference.front, back: state.stencilReference.back)
        encoder.setDepthBias(state.depthBias.constant, slopeScale: state.depthBias.slopeScale, clamp: state.depthBias.clamp)
        encoder.setDepthClipMode(state.depthClip)
        encoder.setBlendColor(red: state.blendColor.x, green: state.blendColor.y, blue: state.blendColor.z, alpha: state.blendColor.w)
        encoder.setVisibilityResultMode(state.visibility.mode, offset: state.visibility.offset)
    }
}

extension RenderAttachments {
    func validate(_ state: RenderState) throws(RenderingError) {
        let isPlaced = state.viewports.allSatisfy { viewport in
            [viewport.originX, viewport.originY, viewport.width, viewport.height].allSatisfy(\.isFinite) && viewport.width > 0 && viewport.height > 0 && (0...1).contains(viewport.znear)
                && (0...1).contains(viewport.zfar)
        }
        let isClipped = state.scissors.allSatisfy { clip in
            (0..<extent.x).contains(clip.x) && (0..<extent.y).contains(clip.y) && clip.width > 0 && clip.height > 0 && clip.width <= extent.x - clip.x && clip.height <= extent.y - clip.y
        }
        try RenderingError.require(isPlaced && isClipped, .region)
        let stride = MemoryLayout<UInt64>.stride
        let isCounted = state.visibility.offset >= 0 && state.visibility.offset.isMultiple(of: stride) && state.visibility.offset <= visibilityLength - stride
        try RenderingError.require(state.visibility.mode == .disabled || isCounted, .region)
    }
}
