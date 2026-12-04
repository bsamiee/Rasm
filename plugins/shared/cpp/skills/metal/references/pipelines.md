# [PIPELINES]

## [01]-[FUNCTION_CONSTANTS]

Function constants select a pipeline state's code at creation, and each mistake answers differently:

| [INDEX] | [MISTAKE]                                           | [ANSWER]                                       |
| :-----: | :-------------------------------------------------- | :--------------------------------------------- |
|  [01]   | Function with constants used without specialization | Process abort, no `NSError`                    |
|  [02]   | Required constant unset                             | Pipeline state reading 0, nil error            |
|  [03]   | Constant set with another `MTLDataType`             | Nil function and an `NSError`                  |
|  [04]   | Array length taken from a constant                  | Compile error                                  |
|  [05]   | Function of a namespace looked up by its short name | Nil function, as its name is `<scope>::<name>` |

- `functionConstantsDictionary` of an unspecialized `MTLFunction` lists each `index`, `type`, and `required`, which a host compares with what it sets
- API Validation refuses an unset required constant, so a test run under `MTL_DEBUG_LAYER=1` covers row 02

## [02]-[COMPILATION]

`MTL4Compiler` builds pipeline states from descriptors, archive first:

```objc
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

- Labels stay out of an archive's key, and specialized constants are part of it
- `MTL4Archive` answers a miss with nil and an `NSError` naming the function, and `MTL4CompilerTaskOptions.lookupArchives` compiles on a miss with a nil error

## [03]-[ARCHIVES]

Archives come from a recording run, then from a build step that needs no GPU:
1. Create an `MTL4PipelineDataSetSerializer` with configuration `CaptureBinaries` alone and set it on `MTL4CompilerDescriptor`
2. Create every pipeline state through that compiler
3. Write `serializeAsArchiveAndFlushToURL:error:` for this GPU, or `serializeAsPipelinesScriptWithError:` for a build
4. Set each `libraries[].path`, an absolute path of the recording machine, to its file name: `jq '.libraries[].path |= (split("/") | last)' <name>.mtl4-json`
5. Compile: `xcrun metal-tt -gpu-family metal4 -macos-version-min 27.0 -L <dir> <name>.mtl4-json -o <archive>.metallib`
6. Load with `newArchiveWithURL:error:` from an absolute file URL

- `CaptureDescriptors` joined to `CaptureBinaries` makes step 3 return NO with a nil error, so its Bool is checked
- `metal-tt` resolves a relative library path from its working directory or a `-L` folder, and ignores a library on its command line

## [04]-[REFLECTION]

Reflection proves a host's structure layout where no C header reaches it (C#, generated bindings):
- `reflection` is nil on a Metal 4 pipeline state unless `shaderReflection` asks for it, and `MTL4ShaderReflectionBindingInfo` alone fills buffer types
- `MTLBufferBinding.bufferDataSize` is a structure's `sizeof`, and `bufferStructType.members` hold each `name`, `offset`, and `dataType`
- `packed_float3` members report `MTLDataTypeFloat3`, as `float3` does, so offsets alone tell them apart
