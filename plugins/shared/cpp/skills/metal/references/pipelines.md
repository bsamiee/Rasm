# [PIPELINES]

## [01]-[FUNCTION_CONSTANTS]

Declare a function constant at program scope with `[[function_constant(index)]]` when specialization removes work or bindings.

- Read `functionConstantsDictionary` on an unspecialized function for each index, type, and required flag
- Set required values in `MTLFunctionConstantValues` using each declared `MTLDataType`. Missing or mistyped values fail specialization
- Use `MTL4SpecializedFunctionDescriptor` for functions declaring constants and `MTL4LibraryFunctionDescriptor` for functions without them
- Condition optional bindings with `[[function_constant(flag)]]` and their reads with scalar `?:`
- Call `is_function_constant_defined` inside functions
- Name a constant of any scalar type in `function_constant(...)`, where a nonzero value keeps the binding
- Use template arguments for array extents. Function constants become available at pipeline creation
- Resolve entry points through `MTLLibrary.functionNames`, including namespace qualifiers or the explicit `[[host_name]]`

## [02]-[COMPILATION_AND_SPECIALIZATION]

Prepare pipeline states before rendering. Share one pending compilation and its completed result per device and immutable pipeline description.

- Derive cache keys and native descriptors from the same values, including library identity, stage functions, constants, linking, and output state
- Include reflection, indirect command support, and scheduling settings when they change the compiled pipeline
- Use async compiler methods in Swift and completion methods returning `MTL4CompilerTask` in Objective-C
- Hand prepared states to synchronous encoders. A cold synchronous build must leave any existing async compilation entry intact

Build an unspecialized render pipeline when formats or blend states vary within a shared pipeline. Mark the varying fields with `MTLPixelFormatUnspecialized` or `MTL4BlendStateUnspecialized`. Derive each descriptor from the original base.

```objcpp
auto specialize_attachment(id<MTL4Compiler> compiler,
                           id<MTLRenderPipelineState> base,
                           NSUInteger attachment,
                           MTLPixelFormat format,
                           MTL4BlendState blend,
                           NSError** error) -> id<MTLRenderPipelineState> {
    auto* const descriptor = static_cast<MTL4RenderPipelineDescriptor*>([base newRenderPipelineDescriptorForSpecialization]);
    descriptor.colorAttachments[attachment].pixelFormat = format;
    descriptor.colorAttachments[attachment].blendingState = blend;
    return [compiler newRenderPipelineStateBySpecializationWithDescriptor:descriptor pipeline:base error:error];
}
```

- Derive a variant key from its base and specialized fields, retaining the base while its identity is in use
- Specialization changes only unspecialized fields. Omitted fields default and a specialized result cannot be specialized again

## [03]-[LINKING]

Match the linkage to when the caller chooses a function and how compiled code is reused.

| [INDEX] | [WORK]                        | [DESCRIPTOR]                                |
| :-----: | :---------------------------- | :------------------------------------------ |
|  [01]   | Fixed function graph          | `MTL4StitchedFunctionDescriptor`            |
|  [02]   | Functions linked as Metal IR  | `MTL4StaticLinkingDescriptor`               |
|  [03]   | Binary functions or libraries | `MTL4PipelineStageDynamicLinkingDescriptor` |

- Key a stitched graph by ordered calls and connections. Nodes can share a function declaration
- Place internal call targets in `privateFunctionDescriptors` when the pipeline exports no handles for them
- Compile reusable visible or intersection functions with `MTL4BinaryFunctionDescriptor` and pass them as `binaryLinkedFunctions`
- Enable binary linking and attach render linkage to each consuming stage via `MTL4RenderPipelineDynamicLinkingDescriptor`
- Query `supportsFunctionPointers` or `supportsFunctionPointersFromRender` before exporting indirect call targets
- Get each function handle and visible or intersection table from the pipeline that uses it
- Set `maxCallStackDepth` from the indirect call graph and use function groups to bound candidates at each call site
- Share large utility functions in a dynamic library when the device supports it. Link consumers by the library's install name

## [04]-[ARCHIVES]

Harvest the descriptors used to make real pipelines. A serializer receives data from the compiler that owns it.

1. Set `captureDescriptors` for pipeline scripts, `captureBinaries` for active GPU binaries, and both when both artifacts have a consumer
2. Attach `MTL4PipelineDataSetSerializer` to the compiler descriptor before compiling the pipeline variants
3. Write `serializeAsPipelinesScript` to a `.mtl4-json` file for offline translation, or call `serializeAsArchiveAndFlush` for a device-built archive
4. Compile the script for the target GPU family and deployment, resolving its library entries to the same shader builds

```bash
xcrun metal-tt -gpu-family "$gpu_family" -L "$library_dir" "$pipeline_script" -o "$archive"
```

- Resolve relative script library paths from the working directory or `-L` search directories
- Load archives through the pipeline device and order compatible `MTL4Archive` values by priority in `MTL4CompilerTaskOptions.lookupArchives`
- For direct archive lookup, compile the same descriptor on a miss. Keep library changes and specialization changes in artifact identity
- Treat an archive that fails to load as a miss, since a system update can invalidate its binaries
- Write each run's archive to a file of its own, as a serializer holds its own compiler's pipelines and a file written over loses the rest

## [05]-[REFLECTION]

Read library reflection for discovery. Shape encoding from the specialized pipeline's active bindings.

- Use `MTLLibrary.reflectionForFunctionWithName:` to discover parameters, bindings, and `[[user_annotation]]` without compiling a pipeline
- Request `.bindingInfo` on the specialized pipeline and read `MTLBinding.isUsed`, kind, access, and index when laying out bindings
- Request `.bufferTypeInfo` for layout and read `bufferDataSize`, `bufferAlignment`, member offsets, and array strides
- Derive layout from those sizes and offsets because both `packed_float3` and `float3` reflect as `MTLDataTypeFloat3`
- Keep an unavailable reflection result distinct from a reflected function with zero bindings

## [06]-[FORWARD_PROGRESS]

Separate finite producers and consumers into dispatches when completion needs other threadgroups to run. A release-acquire pair orders memory after publication.

- Set `[[forward_progress_usage(automatic|weak|simdgroup_parallel)]]` or the descriptor's `forwardProgressUsage` for a blocking kernel
- Explicit descriptor modes override explicit kernel modes. Plan scheduling from the resolved mode on the compiled pipeline
- Use `[[persistent]]` or `optimizeForPersistentKernel` with a nonweak progress mode for long-lived kernels
- Use a nonzero `recommendedPersistentThreadgroupsPerGridForThreadsPerThreadgroup:` result with the same group size used to obtain it
- Set `#pragma METAL contention_relief` to `automatic` or `none` at file scope before a function that overrides the descriptor
- Functions in `default` take the descriptor's `contentionRelief`. Separately compiled functions keep their compiled setting
