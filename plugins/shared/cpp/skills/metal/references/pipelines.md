# [PIPELINES]

## [01]-[FUNCTION_CONSTANTS]

Function constants select a pipeline state's code at creation, and each mistake below answers differently:

| [INDEX] | [MISTAKE]                                           | [ANSWER]                                       |
| :-----: | :-------------------------------------------------- | :--------------------------------------------- |
|  [01]   | Function with constants used without specialization | Process abort, no `NSError`                    |
|  [02]   | Required constant unset                             | Pipeline state reading 0, nil error            |
|  [03]   | Constant set with another `MTLDataType`             | Nil function and an `NSError`                  |
|  [04]   | Array length taken from a constant                  | Compile error                                  |
|  [05]   | Function of a namespace looked up by its short name | Nil function, as its name is `<scope>::<name>` |

- `functionConstantsDictionary` of an unspecialized `MTLFunction` lists each `index` and `required`, which a host compares with what it sets
- API Validation refuses an unset required constant, so a test run under `MTL_DEBUG_LAYER=1` covers it

## [02]-[COMPILATION]

`MTL4Compiler` builds pipeline states from descriptors, archive first:

```objc
id<MTLComputePipelineState> pipeline(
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
    descriptor.options.shaderReflection = MTL4ShaderReflectionBindingInfo | MTL4ShaderReflectionBufferTypeInfo;
    if (id<MTLComputePipelineState> const archived = [archive newComputePipelineStateWithDescriptor:descriptor error:nil]) {
        return archived;
    }
    return [compiler newComputePipelineStateWithDescriptor:descriptor compilerTaskOptions:nil error:error];
}
```

- Nil `constants` build a function without function constants, and a nil `archive` compiles
- `reflection` is nil on a Metal 4 pipeline state unless `shaderReflection` asks for it
- Labels stay out of an archive's key, and specialized constants are part of it
- Each route answers a miss its own way:

| [INDEX] | [ROUTE]                                                      | [MISS]               |
| :-----: | :----------------------------------------------------------- | :------------------- |
|  [01]   | `MTL4Archive` `newComputePipelineStateWithDescriptor:error:` | Nil and an `NSError` |
|  [02]   | `MTL4CompilerTaskOptions.lookupArchives`                     | Compiles, nil error  |
|  [03]   | `MTLComputePipelineDescriptor.binaryArchives`                | Compiles, nil error  |
|  [04]   | Row 03 with `MTLPipelineOptionFailOnBinaryArchiveMiss`       | Nil and an `NSError` |

## [03]-[ARCHIVES]

Archives come from a recording run, then from a build step that needs no GPU:
1. Create an `MTL4PipelineDataSetSerializer` with configuration `CaptureBinaries` alone and set it on `MTL4CompilerDescriptor`
2. Create every pipeline state through that compiler
3. Write `serializeAsArchiveAndFlushToURL:error:` for this GPU, or `serializeAsPipelinesScriptWithError:` for a build
4. Compile a script: `xcrun metal-tt -gpu-family metal4 -macosx-version-min 27.0 <name>.mtl4-json <name>.metallib -o <archive>.metallib`
5. Load with `newArchiveWithURL:error:` from an absolute file URL

- `CaptureDescriptors` joined to `CaptureBinaries` makes step 3 return NO with a nil error, so its Bool is checked
- Scripts hold an absolute library path, which a build rewrites for its own tree

## [04]-[REFLECTION]

Reflection proves a host's structure layout where no C header reaches it (C#, generated bindings):
- `MTLBufferBinding.bufferDataSize` is a structure's `sizeof`, and `bufferStructType.members` hold each `name`, `offset`, and nested `structType`
- `MTLPipelineOptionBindingInfo` on a Metal 3 pipeline state already fills both

## [05]-[LINKED_FUNCTIONS]

Function tables take handles of functions listed in `linkedFunctions` of their pipeline state:
- `functionHandleWithFunction:` answers nil for an unlisted function, and a nil handle stores an entry no layer reports on a call
- Hosts therefore check each handle before `setFunction:atIndex:`
