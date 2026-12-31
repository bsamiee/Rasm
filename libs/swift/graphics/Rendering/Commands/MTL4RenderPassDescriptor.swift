@unsafe @preconcurrency public import Metal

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
}
