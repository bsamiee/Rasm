@unsafe @preconcurrency internal import Metal

// --- [TYPES] ---------------------------------------------------------------------------

struct RenderAttachments: Sendable {
    let colorFormats: [MTLPixelFormat]
    let sampleCount: Int
    let usages: [PassResourceUsage]

    init(_ descriptor: MTL4RenderPassDescriptor, device: any MTLDevice, stages: MTLStages = .fragment, rasterization: Pass.Rasterization = .init()) throws(RenderingError) {
        let attachmentStages: MTLStages = [.fragment, .tile]
        try RenderingError.require(!stages.isEmpty && attachmentStages.isSuperset(of: stages), .encoderStages(attachmentStages))
        let colors: [MTLRenderPassAttachmentDescriptor?] = (0..<maximumColorAttachmentCount).map { descriptor.colorAttachments[$0] }
        let formats = colors.map { $0?.texture?.pixelFormat ?? .invalid }
        colorFormats = formats.lastIndex { $0 != .invalid }.map { Array(formats[...$0]) } ?? []
        let attachments = (colors + [descriptor.depthAttachment, descriptor.stencilAttachment]).compactMap(\.self)
        let targets = attachments.compactMap(\.texture)
        let samples = targets.first?.sampleCount ?? descriptor.defaultRasterSampleCount
        try RenderingError.require(targets.allSatisfy { $0.device === device }, .sameDevice)
        try RenderingError.require(samples > 0 && device.supportsTextureSampleCount(samples) && targets.allSatisfy { $0.sampleCount == samples }, .sampleCount(samples))
        sampleCount = samples
        let layers = max(1, descriptor.renderTargetArrayLength)
        let outputs = try attachments.map { attachment throws(RenderingError) -> [PassResourceUsage] in
            switch attachment.texture {
            case nil:
                switch attachment.storeAction {
                case .multisampleResolve, .storeAndMultisampleResolve: throw .init(.unmet(.requiredInput))
                default: return []
                }
            case let source?:
                let access: ResourceAccess = attachment.loadAction == .load ? .readWrite(stages: stages) : .write(stages: stages)
                let sourceUse = try PassResourceUsage(attachment: source, access: access, level: attachment.level, slice: attachment.slice, depthPlane: attachment.depthPlane, layers: layers)
                let width = max(1, source.width >> attachment.level)
                let height = max(1, source.height >> attachment.level)
                try RenderingError.require((0...width).contains(descriptor.renderTargetWidth) && (0...height).contains(descriptor.renderTargetHeight), .region)
                let preservesAttachment = attachment.loadAction == .load || (attachment.storeAction != .dontCare && attachment.storeAction != .multisampleResolve)
                try RenderingError.require(source.storageMode != .memoryless || !preservesAttachment, .storageMode(.private))
                switch (attachment.storeAction, attachment.resolveTexture) {
                case (.multisampleResolve, let target?), (.storeAndMultisampleResolve, let target?):
                    let targetUse = try PassResourceUsage(
                        attachment: target, access: .write(stages: stages), level: attachment.resolveLevel, slice: attachment.resolveSlice, depthPlane: attachment.resolveDepthPlane, layers: layers)
                    try RenderingError.require(target.device === device, .sameDevice)
                    try RenderingError.require(samples > 1 && target.sampleCount == 1, .sampleCount(1))
                    try RenderingError.require(target.pixelFormat == source.pixelFormat, .pixelFormat(source.pixelFormat))
                    try RenderingError.require(target.storageMode != .memoryless, .storageMode(.private))
                    try RenderingError.require(max(1, target.width >> attachment.resolveLevel) == width && max(1, target.height >> attachment.resolveLevel) == height, .matchingExtent)
                    try RenderingError.require(!StorageIdentity.overlaps(sourceUse.storageRegions, targetUse.storageRegions), .disjointStorage)
                    return [sourceUse, targetUse]
                case (.multisampleResolve, nil), (.storeAndMultisampleResolve, nil): throw .init(.unmet(.requiredInput))
                case (.unknown, _): throw .init(.unmet(.parameters))
                default: return [sourceUse]
                }
            }
        }
        try Self.validate(rasterization, descriptor: descriptor, attachments: attachments)
        let visibility = descriptor.visibilityResultBuffer.map { buffer in
            let access: ResourceAccess = descriptor.visibilityResultType == .accumulate ? .readWrite(stages: .fragment) : .write(stages: .fragment)
            return PassResourceUsage(resource: buffer, access: access)
        }
        usages = outputs.flatMap(\.self) + (visibility.map { [$0] } ?? [])
    }

    private static func validate(_ state: Pass.Rasterization, descriptor: MTL4RenderPassDescriptor, attachments: [MTLRenderPassAttachmentDescriptor]) throws(RenderingError) {
        _ = try state.viewport.map { viewport throws(RenderingError) in
            try RenderingError.require(
                [viewport.originX, viewport.originY, viewport.width, viewport.height].allSatisfy(\.isFinite) && viewport.width > 0 && viewport.height > 0 && (0...1).contains(viewport.znear)
                    && (0...1).contains(viewport.zfar), .region)
        }
        _ = try state.scissor.map { clip throws(RenderingError) in
            let limits = attachments.compactMap { plane in plane.texture.map { SIMD2(max(1, $0.width >> plane.level), max(1, $0.height >> plane.level)) } }
            let width = descriptor.renderTargetWidth > 0 ? descriptor.renderTargetWidth : limits.lazy.map(\.x).min() ?? 0
            let height = descriptor.renderTargetHeight > 0 ? descriptor.renderTargetHeight : limits.lazy.map(\.y).min() ?? 0
            try RenderingError.require(
                (0..<width).contains(clip.x) && (0..<height).contains(clip.y) && (1...(width - clip.x)).contains(clip.width) && (1...(height - clip.y)).contains(clip.height), .region)
        }
    }
}
