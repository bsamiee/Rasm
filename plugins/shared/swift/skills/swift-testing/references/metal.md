# [METAL]

Run kernels and render passes on a device and compare their output with a Swift reference over the same input. In these examples `shaders(on:)` loads the product’s library. Use `cpp:metal` for shader code and encoding.

## [01]-[DEVICES]

Share the device and queue within the process. The `.metal4` trait binds them to each case and fails on a host missing the required family.

```swift
struct GPU: Sendable {
    let library: any MTLLibrary, queue: any MTL4CommandQueue
    var device: any MTLDevice { library.device }

    @TaskLocal static var current: GPU?
    static let shared = Result {
        let device = try #require(MTLCreateSystemDefaultDevice())
        try #require(device.supportsFamily(.metal4))
        return try GPU(library: shaders(on: device), queue: #require(device.makeMTL4CommandQueue()))
    }
}

extension Trait where Self == TaskLocalTrait<GPU?> {
    static var metal4: Self { .taskLocal(GPU.$current, withValue: try GPU.shared.get()) }
}
```

- Require additional features in the cases that use them, such as `supportsMetal4FX(_:)` on a MetalFX scaler descriptor
- `.serialized` orders this suite’s cases. Lock the shared device across suites and processes from acquisition through completion

## [02]-[DISPATCH]

Keep resources alive and resident through commit feedback. Forward the native error with its domain, code and underlying error. The buffers here occupy consecutive slots starting at zero. Textures use their declared slots.

```swift
extension GPU {
    func buffer<Value: BitwiseCopyable>(_ values: [Value]) throws -> any MTLBuffer {
        try #require(values.withUnsafeBytes { bytes in
            unsafe bytes.baseAddress.flatMap { unsafe device.makeBuffer(bytes: $0, length: bytes.count, options: .storageModeShared) }
        })
    }

    func submit(
        _ buffers: [any MTLBuffer], textures: [Int: any MTLTexture] = [:], attachments: [any MTLTexture] = [],
        encode: (any MTL4CommandBuffer, any MTL4ArgumentTable) throws -> Void
    ) async throws {
        let allocator = try #require(device.makeCommandAllocator()), commands = try #require(device.makeCommandBuffer())
        let layout = MTL4ArgumentTableDescriptor(), residency = try device.makeResidencySet(descriptor: MTLResidencySetDescriptor())
        layout.maxBufferBindCount = buffers.count
        layout.maxTextureBindCount = textures.keys.max().map { $0 + 1 } ?? 0
        layout.initializeBindings = textures.count < layout.maxTextureBindCount
        let table = try device.makeArgumentTable(descriptor: layout)
        buffers.enumerated().forEach { slot, buffer in table.setAddress(buffer.gpuAddress, index: slot) }
        textures.forEach { slot, texture in table.setTexture(texture.gpuResourceID, index: slot) }
        residency.addAllocations(buffers)
        residency.addAllocations(Array(textures.values) + attachments)
        residency.commit()
        defer { withExtendedLifetime((allocator, commands, table, residency, buffers, textures, attachments)) {} }
        commands.beginCommandBuffer(allocator: allocator)
        commands.useResidencySet(residency)
        do {
            defer { commands.endCommandBuffer() }
            try encode(commands, table)
        }
        let options = MTL4CommitOptions()
        try await withCheckedThrowingContinuation { (completed: CheckedContinuation<Void, any Error>) in
            options.addFeedbackHandler { feedback in completed.resume(with: feedback.error.map(Result.failure) ?? .success(())) }
            queue.commit([commands], options: options)
        }
    }

    func compute(_ kernel: String, options: MTLPipelineOption = []) async throws -> (any MTLComputePipelineState, MTLComputePipelineReflection?) {
        let function = try #require(library.makeFunction(name: kernel)), descriptor = MTLComputePipelineDescriptor()
        descriptor.computeFunction = function
        descriptor.shaderValidation = .enabled
        return try await device.makeComputePipelineState(descriptor: descriptor, options: options)
    }

    func dispatch(_ pipeline: any MTLComputePipelineState, over count: Int, _ buffers: [any MTLBuffer], textures: [Int: any MTLTexture] = [:]) async throws {
        defer { withExtendedLifetime(pipeline) {} }
        try await submit(buffers, textures: textures) { commands, table in
            let encoder = try #require(commands.makeComputeCommandEncoder())
            encoder.setComputePipelineState(pipeline)
            encoder.setArgumentTable(table)
            let grid = MTLSize(width: count, height: 1, depth: 1)
            let group = MTLSize(width: pipeline.threadExecutionWidth, height: 1, depth: 1)
            encoder.dispatchThreads(threadsPerGrid: grid, threadsPerThreadgroup: group)
            encoder.endEncoding()
        }
    }
}

extension MTLBuffer {
    @unsafe func values<Value: ConvertibleFromBytes>(_: Value.Type, count: Int) -> [Value] {
        withExtendedLifetime(self) {
            let raw = unsafe UnsafeRawBufferPointer(start: contents(), count: length)
            let values = unsafe Span<Value>(viewing: raw.bytes.extracting(0..<(count * MemoryLayout<Value>.stride)))
            return values.indices.map { values[$0] }
        }
    }
}
```

- Set table capacity to the highest slot plus one. Use `layout.initializeBindings = true` when unbound slots must read as nil
- Keep render attachments resident even when they have no binding slot
- Establish shader loop bounds on the CPU. A submitted command can outlive its process
- Run risky work in a separate process with an independent deadline covering encoding through feedback. `_exit` bypasses stalled cleanup
- Copy private output to shared storage before readback. Wait for successful completion before touching the bytes
- Read only the initialized range with the shader’s alignment, stride and representation
- `ConvertibleFromBytes` accepts every bit pattern. `BitwiseCopyable` allows copying an already valid value
- Feedback can report a timeout, memory fault or revoked access. Invalid loads and stores can also escape detection

## [03]-[REFERENCE]

The `shade` kernel applies `scale` and `bias`, then adds the first component of a `float3` tint. Exercise both sides of the pipeline’s execution width. Fill the output with NaN to expose unwritten elements.

```swift
@Suite(.serialized, .metal4) struct ShadeTests {
    let gpu: GPU

    init() throws { gpu = try #require(GPU.current) }

    @Test(arguments: [(0, 1), (1, -1), (1, 0), (1, 1), (128, 1)])
    func matchesTheReference(groups: Int, extra: Int) async throws {
        let (pipeline, _) = try await gpu.compute("shade")
        let count = groups * pipeline.threadExecutionWidth + extra
        let input = (0..<count).map { Float($0) * 0.25 - 7 }, output = try gpu.buffer([Float](repeating: .nan, count: count))
        let uniforms = Uniforms(scale: 1.5, bias: 2, tint: [0.5, 0, 0])
        try await gpu.dispatch(pipeline, over: count, [gpu.buffer(input), output, gpu.buffer([uniforms])])
        let actual = unsafe output.values(Float.self, count: count)
        #expect(actual == input.map { $0 * uniforms.scale + uniforms.bias + uniforms.tint.x })
    }
}
```

- Use `==` when the inputs and all intermediate results are exact in binary
- For a fused `a * b + c`, use `c.addingProduct(a, b)` in the reference. Contraction can occur even in `.safe` mode
- `#pragma METAL fp contract(off)` above a kernel keeps its multiply and add apart, and its reference writes `a * b + c`
- Set tolerances from the function’s accuracy over the input range. Include an absolute bound near zero
- For reductions, include a partial final threadgroup
- On a grid that terminates unaided, compare a limit that cuts the loop short with one that permits the full result
- Code answering a GPU fault takes an `NSError` chain built by hand (`IOGPUCommandQueueErrorDomain` under `MTL4CommandQueueErrorDomain`)

## [04]-[IMAGES]

The `fullscreen` vertex function draws one triangle over the target. The `disc` fragment function fills a circle in orange with a one-pixel edge. Compare pixel centers against the same geometry.

```swift
extension GPU {
    func draw(_ fragment: String, size: SIMD2<Int>, _ buffers: [any MTLBuffer], textures: [Int: any MTLTexture] = [:]) async throws -> [SIMD4<Float>] {
        let corners = try #require(library.makeFunction(name: "fullscreen")), color = try #require(library.makeFunction(name: fragment))
        let image = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba32Float, width: size.x, height: size.y, mipmapped: false)
        image.storageMode = .shared
        image.usage = .renderTarget
        let target = try #require(device.makeTexture(descriptor: image)), state = MTLRenderPipelineDescriptor()
        state.vertexFunction = corners
        state.fragmentFunction = color
        state.colorAttachments[0].pixelFormat = image.pixelFormat
        state.shaderValidation = .enabled
        let pipeline = try await device.makeRenderPipelineState(descriptor: state)
        defer { withExtendedLifetime(pipeline) {} }
        try await submit(buffers, textures: textures, attachments: [target]) { commands, table in
            let pass = MTL4RenderPassDescriptor()
            pass.colorAttachments[0].texture = target
            pass.colorAttachments[0].loadAction = .clear
            pass.colorAttachments[0].clearColor = MTLClearColorMake(0, 0, 0, 0)
            pass.colorAttachments[0].storeAction = .store
            let encoder = try #require(commands.makeRenderCommandEncoder(descriptor: pass))
            encoder.setRenderPipelineState(pipeline)
            encoder.setArgumentTable(table, stages: [.vertex, .fragment])
            encoder.drawPrimitives(primitiveType: .triangle, vertexStart: 0, vertexCount: 3)
            encoder.endEncoding()
        }
        let region = MTLRegionMake2D(0, 0, target.width, target.height)
        return unsafe Array(unsafeUninitializedCapacity: target.width * target.height) { pixels, count in
            unsafe target.getBytes(pixels.baseAddress!, bytesPerRow: target.width * MemoryLayout<SIMD4<Float>>.stride, from: region, mipmapLevel: 0)
            count = target.width * target.height
        }
    }
}

extension ShadeTests {
    @Test func discCoversItsRadiusAlone() async throws {
        let size = SIMD2(64, 48), disc = Disc(center: [20, 30], radius: 12)
        let pixels = try await gpu.draw("disc", size: size, [gpu.buffer([disc])])
        let wrong = pixels.indices.map { SIMD2($0 % size.x, $0 / size.x) }.filter { point in
            let edge = distance(SIMD2<Float>(point) + 0.5, disc.center) - disc.radius
            let color = pixels[point.y * size.x + point.x]
            return edge < -1 && color != [1, 0.5, 0, 1] || edge > 1 && color != .zero
        }
        #expect(wrong == [])
    }
}
```

- Use unequal dimensions and an off-center shape to reveal a flipped or transposed image
- Compare every pixel outside the antialiased edge. A float target preserves differences an 8-bit format rounds away
- Require the fragment function by name. A pipeline with no fragment function can still build
- Test blending against a nonzero background so source-over and additive blending produce distinct colors
- SwiftUI `[[stitchable]]` functions draw through `ImageRenderer`, and `Shader.compile(as:)` before it throws for a name that otherwise draws nothing

## [05]-[LAYOUT]

Compare the Swift layout with the reflected binding at the slot the encoder uses.

```swift
extension ShadeTests {
    @Test func uniformsMatchTheKernel() async throws {
        let (_, reflection) = try await gpu.compute("shade", options: [.bindingInfo, .bufferTypeInfo])
        let binding = try #require(reflection?.bindings.first { $0.type == .buffer && $0.index == 2 } as? any MTLBufferBinding)
        #expect(binding.name == "uniforms")
        #expect(binding.isUsed)
        let offsets = try #require(binding.bufferStructType).members.map(\.offset)
        let fields: [PartialKeyPath<Uniforms>] = [\.scale, \.bias, \.tint]
        let hostOffsets = try fields.map { try #require(MemoryLayout<Uniforms>.offset(of: $0)) }
        #expect(binding.bufferDataSize == MemoryLayout<Uniforms>.stride)
        #expect(binding.bufferAlignment == MemoryLayout<Uniforms>.alignment)
        #expect(offsets == hostOffsets)
    }
}
```

- Render pipelines take the same option and list `vertexBindings` and `fragmentBindings`
- For an array behind a pointer, read `bufferPointerType` for element size, alignment and `elementStructType()`
- `SIMD3<Float>` takes 16 bytes as `float3` does, and `packed_float3` takes 12 as a tuple of `Float` does
- A shared C declaration still leaves the binding slot, active fields and compiler layout to compare

## [06]-[VALIDATION]

Set these variables in the test plan’s `defaultOptions.environmentVariableEntries` or the shell launching `swift test`, before the process creates its first device.

- Enable the API layer with `MTL_DEBUG_LAYER=1` and shader instrumentation with `MTL_SHADER_VALIDATION=1`
- Use `MTL_SHADER_VALIDATION_DEFAULT_STATE=none` to select pipelines individually
- For `MTLDevice` pipelines, set `descriptor.shaderValidation = .enabled` before creation
- For `MTL4Compiler`, set `shaderValidation` on the `MTL4PipelineOptions` assigned to `descriptor.options`
- Read `pipeline.shaderValidation` for the effective state
- `MTL_SHADER_VALIDATION_REPORT_TO_STDERR=1` prints the kernel, source line, buffer, offset and dispatch
- `MTL_SHADER_VALIDATION_ABORT_ON_FAULT=1` ends the test process on a fault that logging alone could leave green
- Validation tracks allocations. Place known bytes after each output in a shared buffer to detect writes beyond its slice
