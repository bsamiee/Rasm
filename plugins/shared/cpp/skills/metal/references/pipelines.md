# [PIPELINES]

## [01]-[FUNCTION_CONSTANTS]

Kernels declare `constant <type> <name> [[function_constant(<index>)]]` at program scope, and specialization errors appear at pipeline build time:

| [INDEX] | [MISTAKE]                                           | [ANSWER]                                       |
| :-----: | :-------------------------------------------------- | :--------------------------------------------- |
|  [01]   | Required function constant left unset               | Function specialization fails                  |
|  [02]   | Constant set with another `MTLDataType`             | Nil function and an `NSError`                  |
|  [03]   | Array length taken from a constant                  | Compile error                                  |
|  [04]   | Function of a namespace looked up by its short name | Nil function, as its name is `<scope>::<name>` |

- `functionConstantsDictionary` on an unspecialized `MTLFunction` lists each `index`, `type`, and `required` flag for validation before specialization
- Use function constants for finite algorithm variants and ordinary arguments for frequently changing values
- For optional resources, condition the binding with `[[function_constant(flag)]]` and the access with scalar `?:`
- `is_function_constant_defined(<name>)` tests optional constants inside functions, avoiding `-Wglobal-constructors` warnings at program scope

## [02]-[COMPILATION_AND_SPECIALIZATION]

`MTL4Compiler` can accelerate pipeline builds using compatible archives in `lookupArchives`. Coalesce pending builds off the frame path. Key variants by device, library identity, specialized constants and the fields that change the compiled pipeline.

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
    MTL4CompilerTaskOptions* const task_options = [MTL4CompilerTaskOptions new];
    task_options.lookupArchives = archives;
    return [compiler newComputePipelineStateWithDescriptor:descriptor compilerTaskOptions:task_options completionHandler:on_complete];
}
```

Build the base from an `MTL4RenderPipelineDescriptor` with `MTLPixelFormatUnspecialized` and `MTL4BlendStateUnspecialized` on the attachment. Specialize variants from that base.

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

- Specialization updates only fields the base left unspecialized. Any such fields omitted from the specialization take their defaults
- Use `MTL4PipelineStageDynamicLinkingDescriptor` for compute and `MTL4RenderPipelineDynamicLinkingDescriptor` for render to link callable functions
- Functions without constants pass `MTL4LibraryFunctionDescriptor` as `computeFunctionDescriptor`
- Include resolved attachment formats, sample count, resource binding options and indirect support where they change the variant
- Invalidate an archive when the shader library or specialization contract changes. Fall through to compilation on an archive miss

## [03]-[ARCHIVES]

Configure `MTL4PipelineDataSetSerializer` with `MTL4PipelineDataSetSerializerConfigurationCaptureDescriptors` for scripts or `MTL4PipelineDataSetSerializerConfigurationCaptureBinaries` for GPU binaries. Combine both flags for both outputs.

1. Attach the serializer to the `MTL4CompilerDescriptor`
2. Build each pipeline state through that compiler
3. Call `serializeAsArchiveAndFlushToURL:error:` for the active GPU or write `serializeAsPipelinesScriptWithError:` output to a `.mtl4-json` file
4. Rewrite recorded library paths for the build machine and compile the script
5. Load the archive with `newArchiveWithURL:error:`. For direct lookup through `MTL4Archive`, handle a miss by compiling the descriptor

```bash
xcrun metal-tt -gpu-family metal4 "-macos-version-min=$deployment_target" -L "$library_dir" "$pipeline_script" -o "$archive"
```

`metal-tt` resolves relative library paths against its working directory and directories supplied with `-L`.

## [04]-[REFLECTION]

Shader reflection reports the bindings and ABI of the specialized pipeline:
- `MTL4PipelineOptions.shaderReflection` set to `MTL4ShaderReflectionBindingInfo | MTL4ShaderReflectionBufferTypeInfo` reports layout
- `bufferDataSize`, `bufferAlignment`, and `bufferStructType.members` report a bound struct's size, alignment, and offsets
- `packed_float3` and `float3` both reflect as `MTLDataTypeFloat3`, and only layout offsets and alignment tell them apart

## [05]-[FORWARD_PROGRESS]

For blocking kernels, `[[forward_progress_usage(<mode>)]]` accepts `automatic`, `weak`, or `simdgroup_parallel`. An explicit descriptor mode takes precedence over an explicit kernel mode. Read the resolved pipeline state's `forwardProgressUsage` and handle creation failure for unsupported device and stage combinations.

Mark long-lived kernels with `[[persistent]]` or request `optimizeForPersistentKernel` on the descriptor. Avoid the `Weak` mode for persistent scheduling. Query `recommendedPersistentThreadgroupsPerGridForThreadsPerThreadgroup:` for the chosen group size and dispatch only with a nonzero recommendation.

`#pragma METAL contention_relief` accepts `default`, `automatic`, or `none`. The descriptor's `contentionRelief` applies to functions using `default`. Separately compiled functions retain their configuration.
