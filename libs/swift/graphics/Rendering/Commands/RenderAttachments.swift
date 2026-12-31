@unsafe @preconcurrency public import Metal
internal import SchedulingLayout
internal import ShadingLayout

// --- [TYPES] ---------------------------------------------------------------------------

struct RenderAttachments: Sendable {
    let colorFormats: [MTLPixelFormat]
    let sampleCount: Int
    let extent: SIMD2<Int>
    let visibilityLength: Int
    let usages: [PassResourceUsage]

    init(_ descriptor: MTL4RenderPassDescriptor, device: any MTLDevice, stages: MTLStages = .fragment) throws(RenderingError) {
        let attachmentStages: MTLStages = [.fragment, .tile]
        try RenderingError.require(!stages.isEmpty && attachmentStages.isSuperset(of: stages), .encoderStages(attachmentStages))
        let colors = descriptor.colors
        let formats = colors.map { $0?.texture?.pixelFormat ?? .invalid }
        colorFormats = formats.lastIndex { $0 != .invalid }.map { Array(formats[...$0]) } ?? []
        let attachments = colors.compactMap(\.self) + descriptor.aspects
        let targets = attachments.compactMap(\.texture)
        let samples = targets.first?.sampleCount ?? descriptor.defaultRasterSampleCount
        try RenderingError.require(targets.allSatisfy { $0.device === device }, .sameDevice)
        try RenderingError.require(samples > 0 && device.supportsTextureSampleCount(samples) && targets.allSatisfy { $0.sampleCount == samples }, .sampleCount(samples))
        sampleCount = samples
        let stated = SIMD2(descriptor.renderTargetWidth, descriptor.renderTargetHeight)
        let sizes = attachments.compactMap(\.size)
        try RenderingError.require(all(stated .>= .zero) && sizes.allSatisfy { size in all(stated .<= size) }, .region)
        let smallest = sizes.dropFirst().reduce(sizes.first ?? .zero) { least, size in pointwiseMin(least, size) }
        extent = smallest.replacing(with: stated, where: stated .> .zero)
        let layers = max(1, descriptor.renderTargetArrayLength)
        let outputs = try attachments.map { attachment throws(RenderingError) in try attachment.usages(stages: stages, layers: layers) }
        let visibility = try descriptor.visibilityResultBuffer.map { buffer throws(RenderingError) in
            try RenderingError.require(buffer.device === device, .sameDevice)
            return PassResourceUsage(resource: buffer, access: descriptor.visibilityResultType == .accumulate ? .readWrite(stages: .fragment) : .write(stages: .fragment))
        }
        visibilityLength = descriptor.visibilityResultBuffer?.length ?? 0
        usages = outputs.flatMap(\.self) + [visibility].compactMap(\.self)
        let conflicts = usages.indices.contains { index in
            usages[..<index].contains { earlier in
                let later = usages[index]
                let sharedAspects =
                    earlier.storageRegions == later.storageRegions && (earlier.resource as? any MTLTexture)?.pixelFormat.layout.has_depth == true
                    && (later.resource as? any MTLTexture)?.pixelFormat.layout.has_stencil == true
                return !sharedAspects && StorageIdentity.overlaps(earlier.storageRegions, later.storageRegions)
            }
        }
        try RenderingError.require(!conflicts, .disjointStorage)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension MTL4RenderPassDescriptor {
    public static func color(
        _ target: any MTLTexture, load: MTLLoadAction, clear: MTLClearColor = MTLClearColorMake(0, 0, 0, 0), resolvingTo resolve: (any MTLTexture)? = nil
    ) -> sending MTL4RenderPassDescriptor {
        let descriptor = MTL4RenderPassDescriptor()
        descriptor.colorAttachments[0]?.texture = target
        descriptor.colorAttachments[0]?.resolveTexture = resolve
        descriptor.colorAttachments[0]?.loadAction = load
        descriptor.colorAttachments[0]?.storeAction = resolve == nil ? .store : .multisampleResolve
        descriptor.colorAttachments[0]?.clearColor = clear
        return descriptor
    }

    fileprivate var colors: [MTLRenderPassAttachmentDescriptor?] { (0..<Int(scheduling_color_limit)).map { index in colorAttachments[index] } }
    fileprivate var aspects: [MTLRenderPassAttachmentDescriptor] { [depthAttachment, stencilAttachment].compactMap(\.self) }

    func continueDrawing(isFirst: Bool, isLast: Bool) throws(RenderingError) {
        let held = isFirst && isLast ? [] : (colors.compactMap(\.self) + aspects).filter { attachment in attachment.texture != nil }
        try RenderingError.require(held.allSatisfy { attachment in attachment.texture?.storageMode != .memoryless }, .encoderStages(RenderPassScope.awaitableStages))
        held.forEach { attachment in
            attachment.loadAction = isFirst ? attachment.loadAction : .load
            attachment.resolveTexture = isLast ? attachment.resolveTexture : nil
            attachment.storeAction = isLast ? attachment.storeAction : .store
        }
        visibilityResultType = isFirst || visibilityResultBuffer == nil ? visibilityResultType : .accumulate
    }
}

extension MTLRenderPassAttachmentDescriptor {
    fileprivate var size: SIMD2<Int>? { texture.map { SIMD2(max(1, $0.width >> level), max(1, $0.height >> level)) } }

    fileprivate func usages(stages: MTLStages, layers: Int) throws(RenderingError) -> [PassResourceUsage] {
        let resolves = storeAction == .multisampleResolve || storeAction == .storeAndMultisampleResolve
        try RenderingError.require(!resolves || (texture != nil && resolveTexture != nil), .requiredInput)
        switch (texture, resolves ? resolveTexture : nil) {
        case (nil, _): return []
        case (let source?, let target):
            let keeps = loadAction == .load || (storeAction != .dontCare && storeAction != .multisampleResolve)
            try RenderingError.require(storeAction != .unknown, .parameters)
            let layout = source.pixelFormat.layout
            let accepts =
                switch self {
                case is MTLRenderPassDepthAttachmentDescriptor: layout.has_depth
                case is MTLRenderPassStencilAttachmentDescriptor: layout.has_stencil
                default: !layout.has_depth && !layout.has_stencil
                }
            try RenderingError.require(accepts, .pixelFormat(source.pixelFormat))
            try RenderingError.require([source, target].compactMap(\.self).allSatisfy { target in target.allows(.renderTarget) }, .textureUsage(.renderTarget))
            try RenderingError.require(source.storageMode != .memoryless || !keeps, .storageMode(.private))
            let drawn = try PassResourceUsage(
                subresource: source, access: loadAction == .load ? .readWrite(stages: stages) : .write(stages: stages), level: level, slice: slice, depthPlane: depthPlane, layers: layers)
            let resolved = try target.map { target throws(RenderingError) in
                try RenderingError.require(target.device === source.device, .sameDevice)
                try RenderingError.require(source.sampleCount > 1 && target.sampleCount == 1, .sampleCount(1))
                try RenderingError.require(target.pixelFormat == source.pixelFormat, .pixelFormat(source.pixelFormat))
                try RenderingError.require(target.storageMode != .memoryless, .storageMode(.private))
                try RenderingError.require(SIMD2(max(1, target.width >> resolveLevel), max(1, target.height >> resolveLevel)) == size, .matchingExtent)
                let usage = try PassResourceUsage(subresource: target, access: .write(stages: stages), level: resolveLevel, slice: resolveSlice, depthPlane: resolveDepthPlane, layers: layers)
                try RenderingError.require(!StorageIdentity.overlaps(drawn.storageRegions, usage.storageRegions), .disjointStorage)
                return usage
            }
            return [drawn] + [resolved].compactMap(\.self)
        }
    }
}
