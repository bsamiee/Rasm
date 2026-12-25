# [METAL]

Kernels and render passes are tested by running them on a device and comparing their output with a plain Swift function over the same input. Use `cpp:metal` for shader code and encoding. Snippets run example functions of one library, which `shaders(on:)` loads as its product does: kernel `shade` writes `input * scale + bias + tint.x` from a `Uniforms` of `scale`, `bias`, and a `float3` `tint`, vertex function `fullscreen` covers the target with one triangle, and fragment function `disc` fills a circle of `center` and `radius` in `(1, 0.5, 0, 1)` with an edge one pixel wide.

## [01]-[DEVICES]

One scoping trait takes the default device, holds it to every requirement of the suite and its test, and binds it for each case:

```swift
final class MetalDevice: TestTrait, SuiteTrait, TestScoping {
    @TaskLocal private static var scoped: (any MTLDevice)?
    static var current: any MTLDevice { get throws { try #require(scoped) } }

    let need: Comment, supports: @Sendable (any MTLDevice) -> Bool
    var isRecursive: Bool { true }

    init(_ need: Comment, supports: @escaping @Sendable (any MTLDevice) -> Bool) { (self.need, self.supports) = (need, supports) }

    func scopeProvider(for test: Test, testCase: Test.Case?) -> MetalDevice? {
        testCase != nil && test.traits.lazy.compactMap { $0 as? MetalDevice }.first === self ? self : nil
    }

    func provideScope(for test: Test, testCase: Test.Case?, performing body: @concurrent @Sendable () async throws -> Void) async throws {
        let device = try #require(MTLCreateSystemDefaultDevice(), sourceLocation: test.sourceLocation)
        let unmet = test.traits.compactMap { $0 as? MetalDevice }.filter { !$0.supports(device) }.map(\.need)
        try #require(unmet == [], "\(device.name) lacks a requirement", sourceLocation: test.sourceLocation)
        try await Self.$scoped.withValue(device) { try await body() }
    }
}

extension Trait where Self == MetalDevice {
    static var metal4: Self { .metal("Metal 4 family") { $0.supportsFamily(.metal4) } }

    static func metal(_ need: Comment, supports: @escaping @Sendable (any MTLDevice) -> Bool) -> Self { Self(need, supports: supports) }
}
```

- `test.traits` lists inherited suite traits before the test's own, so the first one provides the scope and checks them all
- Errors thrown before `body` runs fail the case, so a host missing a requirement never passes by skipping
- Requirements ask `supportsFamily(_:)` or the query of their feature (`supportsMetal4FX(_:)` of a MetalFX scaler descriptor)
- Arguments and CPU references take no device, as `current` holds one inside a running case alone
- Cases own their writable resources, and await completion before reading or releasing them

## [02]-[DISPATCH]

One helper owns upload, residency, completion, and readback, so every kernel and pass takes one line per test, and a timer ends the run once a command passes its limit:

```swift
struct GPU {
    let library: any MTLLibrary, queue: any MTL4CommandQueue
    var device: any MTLDevice { library.device }

    init(_ library: any MTLLibrary) throws {
        self.library = library
        queue = try #require(library.device.makeMTL4CommandQueue())
    }

    func buffer<Value: BitwiseCopyable>(_ values: [Value]) throws -> any MTLBuffer {
        try #require(values.withUnsafeBytes { bytes in unsafe bytes.baseAddress.flatMap { unsafe device.makeBuffer(bytes: $0, length: bytes.count) } })
    }

    func submit(
        _ buffers: [any MTLBuffer], resident textures: [any MTLTexture] = [], within limit: DispatchTimeInterval = .seconds(3),
        encode: (any MTL4CommandBuffer, any MTL4ArgumentTable) throws -> Void
    ) async throws {
        let allocator = try #require(device.makeCommandAllocator()), commands = try #require(device.makeCommandBuffer())
        let layout = MTL4ArgumentTableDescriptor(), residency = try device.makeResidencySet(descriptor: MTLResidencySetDescriptor())
        layout.maxBufferBindCount = buffers.count
        let table = try device.makeArgumentTable(descriptor: layout)
        buffers.enumerated().forEach { table.setAddress($1.gpuAddress, index: $0) }
        residency.addAllocations(buffers)
        residency.addAllocations(textures)
        residency.commit()
        defer { withExtendedLifetime((allocator, commands, table, residency, buffers, textures)) {} }
        commands.beginCommandBuffer(allocator: allocator)
        commands.useResidencySet(residency)
        do {
            defer { commands.endCommandBuffer() }
            try encode(commands, table)
        }
        let options = MTL4CommitOptions()
        let overdue = DispatchWorkItem {
            _ = try? FileDescriptor.standardError.writeAll("GPU command passed its limit\n".utf8)
            _exit(EXIT_FAILURE)
        }
        defer { overdue.cancel() }
        DispatchQueue.global(qos: .userInteractive).asyncAfter(deadline: .now() + limit, execute: overdue)
        let failure = await withCheckedContinuation { finished in
            options.addFeedbackHandler { finished.resume(returning: $0.error.map(String.init(describing:))) }
            queue.commit([commands], options: options)
        }
        try #require(failure == nil)
    }

    func dispatch(_ kernel: String, over count: Int, _ buffers: [any MTLBuffer]) async throws {
        let pipeline = try await device.makeComputePipelineState(function: #require(library.makeFunction(name: kernel)))
        defer { withExtendedLifetime(pipeline) {} }
        try await submit(buffers) { commands, table in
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
    func values<Value: BitwiseCopyable>(_: Value.Type) -> [Value] {
        let bytes = unsafe UnsafeRawBufferPointer(start: contents(), count: length)
        return unsafe Array(bytes.bindMemory(to: Value.self))
    }
}
```

- Commands that never end keep the whole desktop from drawing, and `.timeLimit` cancels a task and no command, so a dispatch timer ends the run
- `_exit` runs no destructor and writes no crash report, each of which can wait on the command that hangs
- Killed runs can leave their command on the GPU until a restart, so loop limits are proven on a CPU build before a case submits their shader
- Buffers read before commit feedback arrives hold contents from before the dispatch or partial results
- Feedback errors report a timeout, memory, or revoked access, while loads from a bad address return zero and stores vanish with no error
- Buffers missing from the residency set can still read correctly, so shader validation alone finds them
- `makeDefaultLibrary(bundle: .module)` loads the library a package target built, with the flags its product runs
- Cases open their own queue and library on the scoped device and run one at a time, as a long command spends the time limit of every other

## [03]-[REFERENCE]

Cases stand at each side of the thread execution width, and an output filled with NaN shows each element no thread wrote:

```swift
@Suite(.metal4) struct ShadeTests {
    let gpu: GPU

    init() throws { gpu = try GPU(shaders(on: MetalDevice.current)) }

    @Test(arguments: [1, 31, 32, 33, 4_097]) func matchesTheReference(count: Int) async throws {
        let input = (0..<count).map { Float($0) * 0.25 - 7 }, output = try gpu.buffer([Float](repeating: .nan, count: count))
        try await gpu.dispatch("shade", over: count, [gpu.buffer(input), output, gpu.buffer([Uniforms(scale: 1.5, bias: 2, tint: [0.5, 0, 0])])])
        #expect(output.values(Float.self) == input.map { $0 * 1.5 + 2.5 })
    }
}
```

- Inputs exact in binary (multiples of 0.25) compare by `==`, which catches a wrong index or a swapped operand that a tolerance hides
- Compilers fuse `a * b + c` in every math mode, `.safe` included, so a reference over inexact values calls `c.addingProduct(a, b)`
- `#pragma METAL fp contract(off)` above a kernel keeps its multiply and add apart, and its reference writes `a * b + c`
- `sin` and its family differ from the C library in the last bits, so their tolerance is a multiple of `reference.ulp`
- Threadgroup kernels take counts below, at, and above one group, and a reduction takes one whose last group is partial
- Each limit on a loop takes equal output at the limit and at ten times it, and other output at 1, over a grid that finishes with no limit at all
- Code answering a GPU fault takes an `NSError` chain built by hand (`IOGPUCommandQueueErrorDomain` under `MTL4CommandQueueErrorDomain`)

## [04]-[IMAGES]

Render passes draw into a float texture, and a reference decides each pixel from its center, so a flipped axis, a shifted origin, or a wrong corner fails:

```swift
extension GPU {
    func draw(_ fragment: String, size: SIMD2<Int>, _ buffers: [any MTLBuffer]) async throws -> [SIMD4<Float>] {
        let corners = try #require(library.makeFunction(name: "fullscreen")), color = try #require(library.makeFunction(name: fragment))
        let image = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba32Float, width: size.x, height: size.y, mipmapped: false)
        image.storageMode = .shared
        image.usage = .renderTarget
        let target = try #require(device.makeTexture(descriptor: image)), state = MTLRenderPipelineDescriptor()
        state.vertexFunction = corners
        state.fragmentFunction = color
        state.colorAttachments[0].pixelFormat = image.pixelFormat
        let pipeline = try await device.makeRenderPipelineState(descriptor: state)
        defer { withExtendedLifetime(pipeline) {} }
        try await submit(buffers, resident: [target]) { commands, table in
            let pass = MTL4RenderPassDescriptor()
            pass.colorAttachments[0].texture = target
            pass.colorAttachments[0].loadAction = .clear
            pass.colorAttachments[0].storeAction = .store
            let encoder = try #require(commands.makeRenderCommandEncoder(descriptor: pass))
            encoder.setRenderPipelineState(pipeline)
            encoder.setArgumentTable(table, stages: [.vertex, .fragment])
            encoder.drawPrimitives(primitiveType: .triangle, vertexStart: 0, vertexCount: 3)
            encoder.endEncoding()
        }
        return withUnsafeTemporaryAllocation(of: SIMD4<Float>.self, capacity: size.x * size.y) { pixels in
            unsafe target.getBytes(pixels.baseAddress!, bytesPerRow: size.x * MemoryLayout<SIMD4<Float>>.stride, from: MTLRegionMake2D(0, 0, size.x, size.y), mipmapLevel: 0)
            return unsafe Array(pixels)
        }
    }
}

extension ShadeTests {
    @Test func discCoversItsRadiusAlone() async throws {
        let size = SIMD2(64, 48), center = SIMD2<Float>(20, 30)
        let pixels = try await gpu.draw("disc", size: size, [gpu.buffer([Disc(center: center, radius: 12)])])
        let wrong = pixels.indices.map { SIMD2($0 % size.x, $0 / size.x) }.filter { point in
            let reach = distance(SIMD2<Float>(point) + 0.5, center), color = pixels[point.y * size.x + point.x]
            return reach < 11 && color != [1, 0.5, 0, 1] || reach > 13 && color != .zero
        }
        #expect(wrong == [])
    }
}
```

- Single pixels above zero pass for nearly every wrong shader, as do images compared as empty or not
- Centers and sizes differ by axis (`64` by `48`, `20` and `30`), as a centered square looks the same flipped or transposed
- Pixels within one of an edge are left out, as their coverage is a choice of antialiasing, and the rest compare by `==`
- Float targets keep a difference 8 bits round away, so product code takes its pixel format as a parameter and a test passes `.rgba32Float`
- Pipelines without a fragment function build and draw nothing, so `#require` names a misspelled one
- Tests of blending clear to a color above zero, as source-over and additive blending over zero equal no blending
- Source textures enter through `setTexture(_:index:)` under `maxTextureBindCount` and join the residency set
- SwiftUI `[[stitchable]]` functions draw through `ImageRenderer`, and `Shader.compile(as:)` before it throws for a name that otherwise draws nothing

## [05]-[LAYOUT]

Structures a shader and Swift both declare are compared through pipeline reflection, as a literal size proves neither side:

```swift
extension ShadeTests {
    @Test func uniformsMatchTheKernel() async throws {
        let function = try #require(gpu.library.makeFunction(name: "shade"))
        let (_, reflection) = try await gpu.device.makeComputePipelineState(function: function, options: [.bindingInfo, .bufferTypeInfo])
        let binding = try #require(reflection?.bindings.first { $0.name == "uniforms" } as? any MTLBufferBinding)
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
- Renamed arguments fail by name, and one the kernel never reads is still listed, with `isUsed` `false`
- `SIMD3<Float>` takes 16 bytes as `float3` does, and `packed_float3` takes 12 as a tuple of `Float` does
- Structures from one C header imported by both sides need no test of layout

## [06]-[VALIDATION]

Out-of-bounds stores leave commit feedback clean and every test green, so a test plan's `defaultOptions.environmentVariableEntries` set `MTL_DEBUG_LAYER`, `MTL_SHADER_VALIDATION`, `MTL_SHADER_VALIDATION_REPORT_TO_STDERR`, and `MTL_SHADER_VALIDATION_ABORT_ON_FAULT` to `1`, and every run of the plan carries them. `swift test` takes the same four from its shell.

- `MTL_SHADER_VALIDATION=1` alone writes its finding to the unified log, and the test still passes
- Validation knows allocations and no slices of them, so known bytes after each output in a shared buffer show a write past its end
- `REPORT_TO_STDERR` prints the kernel, source line, buffer, offset, and dispatch, and `ABORT_ON_FAULT` ends the test process
- Variables are read before the first device is created, so a test cannot set them
