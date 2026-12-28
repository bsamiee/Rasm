@unsafe @preconcurrency internal import Metal
internal import SchedulingLayout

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
        let colors: [MTLRenderPassAttachmentDescriptor?] = (0..<Int(scheduling_color_limit)).map { descriptor.colorAttachments[$0] }
        let formats = colors.map { $0?.texture?.pixelFormat ?? .invalid }
        colorFormats = formats.lastIndex { $0 != .invalid }.map { Array(formats[...$0]) } ?? []
        let attachments = (colors + [descriptor.depthAttachment, descriptor.stencilAttachment]).compactMap(\.self)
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
        let visibility = descriptor.visibilityResultBuffer.map { buffer in
            PassResourceUsage(resource: buffer, access: descriptor.visibilityResultType == .accumulate ? .readWrite(stages: .fragment) : .write(stages: .fragment))
        }
        visibilityLength = descriptor.visibilityResultBuffer?.length ?? 0
        usages = outputs.flatMap(\.self) + [visibility].compactMap(\.self)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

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
            try RenderingError.require(source.storageMode != .memoryless || !keeps, .storageMode(.private))
            let drawn = try PassResourceUsage(
                attachment: source, access: loadAction == .load ? .readWrite(stages: stages) : .write(stages: stages), level: level, slice: slice, depthPlane: depthPlane, layers: layers)
            let resolved = try target.map { target throws(RenderingError) in
                try RenderingError.require(target.device === source.device, .sameDevice)
                try RenderingError.require(source.sampleCount > 1 && target.sampleCount == 1, .sampleCount(1))
                try RenderingError.require(target.pixelFormat == source.pixelFormat, .pixelFormat(source.pixelFormat))
                try RenderingError.require(target.storageMode != .memoryless, .storageMode(.private))
                try RenderingError.require(SIMD2(max(1, target.width >> resolveLevel), max(1, target.height >> resolveLevel)) == size, .matchingExtent)
                let usage = try PassResourceUsage(attachment: target, access: .write(stages: stages), level: resolveLevel, slice: resolveSlice, depthPlane: resolveDepthPlane, layers: layers)
                try RenderingError.require(!StorageIdentity.overlaps(drawn.storageRegions, usage.storageRegions), .disjointStorage)
                return usage
            }
            return [drawn] + [resolved].compactMap(\.self)
        }
    }
}
