# [PIPELINES]

Covers function constants, `.unspecialized` specialization, asynchronous `MTL4Compiler` compilation, dynamic linking, binary archives, shader reflection, and forward progress.

## [01]-[FUNCTION_CONSTANTS]

Kernels declare `constant <type> <name> [[function_constant(<index>)]]` at program scope, and specialization errors appear at pipeline build time:

| [INDEX] | [MISTAKE]                                           | [ANSWER]                                       |
| :-----: | :-------------------------------------------------- | :--------------------------------------------- |
|  [01]   | Function with constants used without specialization | Process abort, no `NSError`                    |
|  [02]   | Constant set with another `MTLDataType`             | Nil function and an `NSError`                  |
|  [03]   | Array length taken from a constant                  | Compile error                                  |
|  [04]   | Function of a namespace looked up by its short name | Nil function, as its name is `<scope>::<name>` |

- `functionConstantsDictionary` on an unspecialized `MTLFunction` lists each `index`, `type`, and `required` flag for validation before specialization
- `is_function_constant_defined(<name>)` tests optional constants inside functions, avoiding `-Wglobal-constructors` warnings at program scope

## [02]-[COMPILATION_AND_SPECIALIZATION]

`MTL4Compiler` builds pipeline states synchronously or asynchronously (`MTL4CompilerTask`) from descriptors, checking an `MTL4Archive` first and supporting late `.unspecialized` render state specialization:

```objcpp
auto build_compute_async(id<MTL4Compiler> compiler, id<MTL4Archive> archive, id<MTLLibrary> library, NSString* name,
                         MTLFunctionConstantValues* constants, MTLNewComputePipelineStateCompletionHandler on_complete) -> id<MTL4CompilerTask> {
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
    task_options.lookupArchives = archive != nil ? @[archive] : @[];
    return [compiler newComputePipelineStateWithDescriptor:descriptor compilerTaskOptions:task_options completionHandler:on_complete];
}
```

```objcpp
auto specialize_blend_state(id<MTL4Compiler> compiler, id<MTLRenderPipelineState> unspecialized_pso,
                            MTLPixelFormat target_format, MTL4BlendState blend_state, NSError** error) -> id<MTLRenderPipelineState> {
    auto* const render = static_cast<MTL4RenderPipelineDescriptor*>([unspecialized_pso newRenderPipelineDescriptorForSpecialization]);
    render.colorAttachments[0].pixelFormat = target_format;
    render.colorAttachments[0].blendingState = blend_state;
    return [compiler newRenderPipelineStateBySpecializationWithDescriptor:render pipeline:unspecialized_pso error:error];
}
```

- Build flexible base render pipelines once with `MTL4BlendStateUnspecialized` (`MTL4BlendState.unspecialized`) and specialize variants lazily
- Only properties left unspecialized in the base PSO update during specialization; already-specialized properties stay fixed
- Pass `MTL4CompilerTaskOptions.lookupArchives` on async `MTL4Compiler` calls so archive misses fall back to compilation cleanly
- Attach `MTL4PipelineStageDynamicLinkingDescriptor` or `MTL4RenderPipelineDynamicLinkingDescriptor` for dynamic visible-function linking
- Functions without function constants skip `MTL4SpecializedFunctionDescriptor` and pass `MTL4LibraryFunctionDescriptor` directly
- Archive lookup keys ignore `label` and hash function names plus specialized constant values

## [03]-[ARCHIVES]

Archives come from a recording run and rebuild offline in CI without a GPU:
1. Create an `MTL4PipelineDataSetSerializer` with configuration `CaptureBinaries` alone and set it on `MTL4CompilerDescriptor`
2. Build each pipeline state through that compiler
3. Call `serializeAsArchiveAndFlushToURL:error:` for the active GPU or `serializeAsPipelinesScriptWithError:` for build scripts
4. Rewrite absolute `libraries[].path` entries to filenames: `jq '.libraries[].path |= (split("/") | last)' <name>.mtl4-json`
5. Compile: `xcrun metal-tt -gpu-family metal4 -macos-version-min=27.0 -L <dir> <name>.mtl4-json -o <archive>.metallib`
6. Load via `newArchiveWithURL:error:` using an absolute file URL

- Joining `CaptureDescriptors` with `CaptureBinaries` causes step 3 to return `NO` with a nil error; always inspect the returned `BOOL`
- `metal-tt` resolves relative library paths from its working directory or `-L` directories and ignores libraries passed as positional arguments

## [04]-[REFLECTION]

Shader reflection verifies host struct layouts across Swift, C#, and `metal-cpp` binaries:
- `reflection` remains nil unless `shaderReflection` requests `MTL4ShaderReflectionBindingInfo` and `MTL4ShaderReflectionBufferTypeInfo`
- `MTLBufferBinding.bufferDataSize` gives the exact `sizeof`, while `bufferStructType.members` reports each `name`, `offset`, and `dataType`
- `packed_float3` reports `MTLDataTypeFloat3` identically to `float3`; member `offset` values distinguish packed from aligned vectors

## [05]-[FORWARD_PROGRESS]

macOS 27 adds attributes and pipeline properties for spinning or persistent kernels:
- `[[persistent]]` marks long-lived kernels, and `[[forward_progress_usage(<mode>)]]` selects `automatic`, `weak`, or `simdgroup_parallel`
- `#pragma METAL contention_relief` accepts `default`, `automatic`, or `none` without parentheses, matching descriptor `contentionRelief`
- `forwardProgressUsage` reports the descriptor's mode when non-`Automatic`, falling back to the kernel attribute

Apple9 GPUs (M4 Max) exhibit these runtime behaviors:
- `critical_section` pipelines fail with `SIMDGroupParallelForwardProgress feature is used in an unsupported shader stage and/or device`
- `recommendedPersistentThreadgroupsPerGridForThreadsPerThreadgroup:` returns `0` on unsupported devices; launch persistent grids only when nonzero
- Pipeline states default to Weak forward progress unless an attribute or descriptor specifies SIMD-group parallel
- `contentionRelief` `none` and `automatic` execute contended atomics and spin locks in identical wall time
