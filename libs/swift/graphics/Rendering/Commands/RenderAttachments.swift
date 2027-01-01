@unsafe @preconcurrency public import Metal
internal import SchedulingLayout
internal import ShadingLayout

// --- [TYPES] ---------------------------------------------------------------------------

struct RenderAttachments: Sendable {
    struct Store: Sendable {
        let memoryless: Bool
        let canResolve: Bool
        var action: MTLStoreAction = .unknown

        func require(_ action: MTLStoreAction, for attachment: RenderPassScope.Attachment) throws(RenderingError) {
            try RenderingError.require(action != .unknown && (action != .customSampleDepthStore || attachment == .depth), .parameters)
            try RenderingError.require(!action.resolves || canResolve, .requiredInput)
            try RenderingError.require(!memoryless || action == .dontCare || action == .multisampleResolve, .storageMode(.private))
        }
    }

    let colorFormats: [MTLPixelFormat]
    let sampleCount: Int
    let extent: SIMD2<Int>
    let layers: Int
    let depthFormat: MTLPixelFormat
    let mapsAttachments: Bool
    let visibilityLength: Int
    let usages: [PassResourceUsage]
    let deferredStores: [RenderPassScope.Attachment: Store]

    init(_ descriptor: MTL4RenderPassDescriptor, device: any MTLDevice, stages: MTLStages = .fragment, allowsDeferredStores: Bool = false) throws(RenderingError) {
        let attachmentStages: MTLStages = [.fragment, .tile]
        try RenderingError.require(!stages.isEmpty && attachmentStages.isSuperset(of: stages), .encoderStages(attachmentStages))
        let places = descriptor.attachments
        depthFormat = descriptor.depthAttachment?.texture?.pixelFormat ?? .invalid
        mapsAttachments = descriptor.supportColorAttachmentMapping
        let formats = places.prefix(Int(scheduling_color_limit)).map { $0.1?.texture?.pixelFormat ?? .invalid }
        colorFormats = formats.lastIndex { $0 != .invalid }.map { Array(formats[...$0]) } ?? []
        let attachments = places.compactMap { location, attachment in attachment.map { (location, $0) } }
        let targets = attachments.compactMap(\.1.texture)
        let samples = targets.first?.sampleCount ?? descriptor.defaultRasterSampleCount
        try RenderingError.require(targets.allSatisfy { $0.device === device } && (descriptor.rasterizationRateMap.map { $0.device === device } ?? true), .sameDevice)
        try RenderingError.require(samples > 0 && device.supportsTextureSampleCount(samples) && targets.allSatisfy { $0.sampleCount == samples }, .sampleCount(samples))
        sampleCount = samples
        let stated = SIMD2(descriptor.renderTargetWidth, descriptor.renderTargetHeight)
        let sizes = attachments.compactMap(\.1.size)
        let smallest = sizes.dropFirst().reduce(sizes.first ?? SIMD2(repeating: device.maximumTexture2DExtent)) { least, size in pointwiseMin(least, size) }
        try RenderingError.require(all(stated .>= .zero) && all(stated .<= smallest) && (!sizes.isEmpty || all(stated .> .zero)) && descriptor.renderTargetArrayLength >= 0, .region)
        extent = smallest.replacing(with: stated, where: stated .> .zero)
        let layers = max(1, descriptor.renderTargetArrayLength)
        self.layers = layers
        let outputs = try attachments.map { location, attachment throws(RenderingError) in try attachment.usages(at: location, stages: stages, layers: layers) }
        let deferred = attachments.compactMap { location, attachment -> (RenderPassScope.Attachment, Store)? in
            attachment.storeAction == .unknown && attachment.texture != nil ? (location, attachment.store) : nil
        }
        try RenderingError.require(allowsDeferredStores || deferred.isEmpty, .parameters)
        deferredStores = Dictionary(uniqueKeysWithValues: deferred)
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

    fileprivate var attachments: [(RenderPassScope.Attachment, MTLRenderPassAttachmentDescriptor?)] {
        let colors: [(RenderPassScope.Attachment, MTLRenderPassAttachmentDescriptor?)] = (0..<Int(scheduling_color_limit)).map { index in (.color(index), colorAttachments[index]) }
        return colors + [(.depth, depthAttachment), (.stencil, stencilAttachment)]
    }

    func continueDrawing(isFirst: Bool, isLast: Bool) throws(RenderingError) {
        let held = isFirst && isLast ? [] : attachments.compactMap(\.1).filter { attachment in attachment.texture != nil }
        try RenderingError.require(held.allSatisfy { attachment in attachment.texture?.storageMode != .memoryless }, .encoderStages(RenderPassScope.awaitableStages))
        held.forEach { attachment in
            attachment.loadAction = isFirst ? attachment.loadAction : .load
            attachment.resolveTexture = isLast ? attachment.resolveTexture : nil
            attachment.storeAction = isLast ? attachment.storeAction : .store
        }
        visibilityResultType = isFirst || visibilityResultBuffer == nil ? visibilityResultType : .accumulate
    }
}

extension MTLStoreAction { fileprivate var resolves: Bool { self == .multisampleResolve || self == .storeAndMultisampleResolve } }

extension MTLRenderPassAttachmentDescriptor {
    fileprivate var size: SIMD2<Int>? { texture.map { SIMD2(max(1, $0.width >> level), max(1, $0.height >> level)) } }
    fileprivate var store: RenderAttachments.Store { RenderAttachments.Store(memoryless: texture?.storageMode == .memoryless, canResolve: resolveTexture != nil) }

    fileprivate func usages(at location: RenderPassScope.Attachment, stages: MTLStages, layers: Int) throws(RenderingError) -> [PassResourceUsage] {
        try RenderingError.require(!storeAction.resolves || texture != nil, .requiredInput)
        switch (texture, storeAction.resolves || storeAction == .unknown ? resolveTexture : nil) {
        case (nil, _): return []
        case (let source?, let target):
            switch storeAction {
            case .unknown: ()
            default: try store.require(storeAction, for: location)
            }
            let layout = source.pixelFormat.layout
            let accepts =
                switch location {
                case .depth: layout.has_depth
                case .stencil: layout.has_stencil
                case .color: !layout.has_depth && !layout.has_stencil
                }
            try RenderingError.require(accepts, .pixelFormat(source.pixelFormat))
            try RenderingError.require([source, target].compactMap(\.self).allSatisfy { target in target.allows(.renderTarget) }, .textureUsage(.renderTarget))
            try RenderingError.require(source.storageMode != .memoryless || loadAction != .load, .storageMode(.private))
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
