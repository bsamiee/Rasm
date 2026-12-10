# [PIPELINES]

Covers pipeline states from function constants to archives.

## [01]-[FUNCTION_CONSTANTS]

Kernels declare `constant <type> <name> [[function_constant(<index>)]]` at program scope, and specialization errors appear at pipeline build time:

| [INDEX] | [MISTAKE]                                           | [ANSWER]                                       |
| :-----: | :-------------------------------------------------- | :--------------------------------------------- |
|  [01]   | Required function constant left unset               | Function specialization fails                  |
|  [02]   | Constant set with another `MTLDataType`             | Nil function and an `NSError`                  |
|  [03]   | Array length taken from a constant                  | Compile error                                  |
|  [04]   | Function of a namespace looked up by its short name | Nil function, as its name is `<scope>::<name>` |

- `functionConstantsDictionary` on an unspecialized `MTLFunction` lists each `index`, `type`, and `required` flag for validation before specialization
- Specialization enables dead-code elimination. Use `?:` when an unselected expression reads an absent resource or has a side effect
- `is_function_constant_defined(<name>)` tests optional constants inside functions, avoiding `-Wglobal-constructors` warnings at program scope

## [02]-[COMPILATION_AND_SPECIALIZATION]

`MTL4Compiler` builds pipeline states from descriptors, reading `lookupArchives` first and compiling what they lack:

```objcpp
auto build_compute_async(id<MTL4Compiler> compiler,
                         NSArray<id<MTL4Archive>>* archives,
                         id<MTLLibrary> library,
                         NSString* name,
                         MTLFunctionConstantValues* constants,
                         MTLNewComputePipelineStateCompletionHandler on_complete) -> id<MTL4CompilerTask> {
    MTL4LibraryFunctionDescriptor* const function = [MTL4LibraryFunctionDescriptor new];
    function.library = library;
    function.name = name;
    MTL4SpecializedFunctionDescriptor* const specialized = [MTL4SpecializedFunctionDescriptor new];
    specialized.functionDescriptor = function;
    specialized.constantValues = constants;
    MTL4ComputePipelineDescriptor* const descriptor = [MTL4ComputePipelineDescriptor new];
    descriptor.label = name;
    descriptor.computeFunctionDescriptor = specialized;
    descriptor.options = [MTL4PipelineOptions new];
    descriptor.options.shaderReflection = MTL4ShaderReflectionBindingInfo | MTL4ShaderReflectionBufferTypeInfo;
    MTL4CompilerTaskOptions* const task_options = [MTL4CompilerTaskOptions new];
    task_options.lookupArchives = archives;
    return [compiler newComputePipelineStateWithDescriptor:descriptor compilerTaskOptions:task_options completionHandler:on_complete];
}
```

```objcpp
auto specialize_blend_state(id<MTL4Compiler> compiler,
                            id<MTLRenderPipelineState> unspecialized_pso,
                            MTLPixelFormat target_format,
                            MTL4BlendState blend_state,
                            NSError** error) -> id<MTLRenderPipelineState> {
    auto* const render = static_cast<MTL4RenderPipelineDescriptor*>([unspecialized_pso newRenderPipelineDescriptorForSpecialization]);
    render.colorAttachments[0].pixelFormat = target_format;
    render.colorAttachments[0].blendingState = blend_state;
    return [compiler newRenderPipelineStateBySpecializationWithDescriptor:render pipeline:unspecialized_pso error:error];
}
```

- Base render pipelines compile once with `MTL4BlendStateUnspecialized` and formats left unspecialized, and variants specialize on demand
- Specialization changes properties the base pipeline left unspecialized alone
- `MTL4PipelineStageDynamicLinkingDescriptor` and `MTL4RenderPipelineDynamicLinkingDescriptor` link `[[visible]]` functions
- Functions without constants pass `MTL4LibraryFunctionDescriptor` as `computeFunctionDescriptor`
- Match archive lookups to the same function and pipeline descriptors, including specialized constant values

## [03]-[ARCHIVES]

Archives come from a recording run and rebuild offline in CI without a GPU:
1. Attach an `MTL4PipelineDataSetSerializer` to `MTL4CompilerDescriptor` using `CaptureDescriptors` for scripts or `CaptureBinaries` for GPU binaries
2. Build each pipeline state through that compiler
3. Call `serializeAsArchiveAndFlushToURL:error:` for the active GPU or `serializeAsPipelinesScriptWithError:` for build scripts
4. Relocate libraries rooted at `$old_root`: `jq --arg root "$old_root/" '.libraries[].path |= ltrimstr($root)' input.mtl4-json > moved.mtl4-json`
5. Compile: `xcrun metal-tt -gpu-family metal4 -macos-version-min=27.0 -L <dir> moved.mtl4-json -o <archive>.metallib`
6. Load via `newArchiveWithURL:error:` using an absolute file URL

- Capture flags can be combined; check the serialization result and its error for either output
- `metal-tt` resolves relative library paths from its working directory or `-L` directories and ignores libraries passed as positional arguments

## [04]-[REFLECTION]

Shader reflection verifies host struct layouts across Swift, C#, and `metal-cpp` binaries:
- Request `MTL4ShaderReflectionBindingInfo` and `MTL4ShaderReflectionBufferTypeInfo` for binding and layout information
- Compare a bound struct's size and alignment with `bufferDataSize` and `bufferAlignment`, and offsets with `bufferStructType.members`
- `packed_float3` and `float3` both reflect as `MTLDataTypeFloat3`; compare layout offsets and alignment, not the reflected element type alone

## [05]-[FORWARD_PROGRESS]

macOS 27 adds attributes and pipeline properties for spinning or persistent kernels:
- `[[persistent]]` marks long-lived kernels, and `[[forward_progress_usage(<mode>)]]` selects `automatic`, `weak`, or `simdgroup_parallel`
- `#pragma METAL contention_relief` accepts `default`, `automatic`, or `none` without parentheses, matching descriptor `contentionRelief`
- `forwardProgressUsage` reports the descriptor's mode when non-`Automatic`, falling back to the kernel attribute

Observed on an Apple9 GPU (M4 Max), not guaranteed by the API:
- `critical_section` pipelines fail with `SIMDGroupParallelForwardProgress feature is used in an unsupported shader stage and/or device`
- `recommendedPersistentThreadgroupsPerGridForThreadsPerThreadgroup:` returns `0` on unsupported devices; launch persistent grids only when nonzero
- Pipeline states default to Weak forward progress unless an attribute or descriptor specifies SIMD-group parallel
- `contentionRelief` `none` and `automatic` execute contended atomics and spin locks in identical wall time
