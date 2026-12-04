# [PIPELINES]

## [01]-[FUNCTION_CONSTANTS]

Kernels declare `constant <type> <name> [[function_constant(<index>)]]` at program scope, and each mistake answers at pipeline creation:

| [INDEX] | [MISTAKE]                                           | [ANSWER]                                       |
| :-----: | :-------------------------------------------------- | :--------------------------------------------- |
|  [01]   | Function with constants used without specialization | Process abort, no `NSError`                    |
|  [02]   | Constant set with another `MTLDataType`             | Nil function and an `NSError`                  |
|  [03]   | Array length taken from a constant                  | Compile error                                  |
|  [04]   | Function of a namespace looked up by its short name | Nil function, as its name is `<scope>::<name>` |

- `functionConstantsDictionary` of an unspecialized `MTLFunction` lists each `index`, `type`, and `required`, which a host compares with what it sets
- `is_function_constant_defined(<name>)` tests an optional constant inside a function, as `-Wglobal-constructors` reports it at program scope

## [02]-[COMPILATION]

`MTL4Compiler` builds pipeline states from descriptors, archive first:

```objcpp
#import <Metal/Metal.h>

inline id<MTLComputePipelineState> pipeline(
    id<MTL4Compiler> compiler,
    id<MTL4Archive> archive,
    id<MTLLibrary> library,
    NSString* name,
    MTLFunctionConstantValues* constants,
    NSError** error
)
{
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
    descriptor.options.shaderReflection = MTL4ShaderReflectionBindingInfo;
    if (id<MTLComputePipelineState> const archived = [archive newComputePipelineStateWithDescriptor:descriptor error:nil]) {
        return archived;
    }
    return [compiler newComputePipelineStateWithDescriptor:descriptor compilerTaskOptions:nil error:error];
}
```

- Functions with no constants skip `MTL4SpecializedFunctionDescriptor`, and a nil `archive` compiles each time
- Labels stay out of an archive's key, and specialized constants are part of it
- `MTL4Archive` answers a miss with nil and an `NSError`, and `MTL4CompilerTaskOptions.lookupArchives` compiles on a miss with a nil error

## [03]-[ARCHIVES]

Archives come from a recording run, then from a build step that needs no GPU:
1. Create an `MTL4PipelineDataSetSerializer` with configuration `CaptureBinaries` alone and set it on `MTL4CompilerDescriptor`
2. Create every pipeline state through that compiler
3. Write `serializeAsArchiveAndFlushToURL:error:` for this GPU, or `serializeAsPipelinesScriptWithError:` for a build
4. Set each `libraries[].path`, absolute on the recording machine, to its file name: `jq '.libraries[].path |= (split("/") | last)' <name>.mtl4-json`
5. Compile: `xcrun metal-tt -gpu-family metal4 -macos-version-min 27.0 -L <dir> <name>.mtl4-json -o <archive>.metallib`
6. Load with `newArchiveWithURL:error:` from an absolute file URL

- `CaptureDescriptors` joined to `CaptureBinaries` makes step 3 return NO with a nil error, and a host checks that Bool
- `metal-tt` resolves a relative library path from its working directory or a `-L` folder, and ignores a library on its command line

## [04]-[REFLECTION]

Reflection proves a host's structure layout where no C header reaches it (C#, generated bindings):
- `reflection` is nil unless `shaderReflection` asks for it, and `MTL4ShaderReflectionBindingInfo` alone fills buffer types
- `MTLBufferBinding.bufferDataSize` is a structure's `sizeof`, and `bufferStructType.members` hold each `name`, `offset`, and `dataType`
- `packed_float3` members report `MTLDataTypeFloat3`, as `float3` does, and offsets alone tell them apart

## [05]-[FORWARD_PROGRESS]

macOS 27 adds kernel forms and pipeline descriptor properties for kernels that spin or stay resident:
- `[[persistent]]` applies to kernels alone, and `[[forward_progress_usage(<mode>)]]` takes `automatic`, `weak`, or `simdgroup_parallel`
- `#pragma METAL contention_relief` takes `default`, `automatic`, or `none` with no parentheses, and descriptors set `contentionRelief`
- `forwardProgressUsage` of a pipeline state reports the descriptor's mode where it is not `Automatic`, else the kernel attribute's

Apple9 GPUs (M4 Max) answer each:
- `critical_section` pipelines fail with `SIMDGroupParallelForwardProgress feature is used in an unsupported shader stage and/or device`
- `recommendedPersistentThreadgroupsPerGridForThreadsPerThreadgroup:` answers 0 for every pipeline, so persistent grids take a nonzero answer alone
- Pipeline states report Weak forward progress unless an attribute or descriptor names SIMD-group parallel
- `contentionRelief` none and automatic run contended atomics and spin locks in the same time
