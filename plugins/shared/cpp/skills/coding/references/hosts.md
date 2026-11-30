# [HOSTS]

Covers the toolchain behind each build family, Objective-C++ owners under ARC, and the Rhino SDK and Unreal Engine dialects, each fact read from the toolchain file or host source stating it.

## [01]-[BUILD_FAMILIES]

Families are CMake presets over `.config/cmake/toolchains/<family>.cmake`, and the packages a member requires select its default family:

| [INDEX] | [FAMILY] | [PRESETS]                                            | [DEFAULT_FOR]                          |
| :-----: | :------- | :--------------------------------------------------- | :------------------------------------- |
|  [01]   | `llvm`   | `default`, `release`, `asan`, `tsan`, `fuzz`, `lint` | Members requiring no host SDK          |
|  [02]   | `xcode`  | `xcode`, `xcode-lint`                                | Members requiring a Rhino or macOS SDK |
|  [03]   | `unreal` | `unreal`                                             | Packages a `.uplugin` names            |

- Default workflows are the first whose `CMAKE_DISABLE_FIND_PACKAGE_<P>` disables no package a member names in `find_package(<P> REQUIRED)`, `rhino_sdk_cpp` and `macos_sdk` enabled in `xcode` alone
- `llvm` links `libc++.a` behind `-Wl,-load_hidden,` with `-lc++abi` on macOS, so each binary holds a private standard library no other binary shares
- `xcode` compiles with `/usr/bin/clang++` against `/usr/lib/libc++.1.dylib`, the copy Rhino and Apple frameworks load, for each architecture the `target_info` of the SDK's `OpenNURBS.tbd` lists (arm64) at the `MACOSX_DEPLOYMENT_TARGET` of `.config/xcode.xcconfig`
- `rhino_sdk_cpp::RhCore` carries the SDK's defines, `-fobjc-arc`, `-fno-operator-names`, and its force-included headers to Objective-C++ units alone, so every Rhino unit is a `.mm` file
- `unreal` compiles `-fno-rtti` with `-fvisibility-ms-compat` and `-fvisibility-inlines-hidden`
- `unreal` builds universal `arm64;x86_64` at the deployment target of the engine's `Mac_SDK.json` on macOS, and with the engine's clang and libc++ on Linux
- Toolchain files set the standard library, hardening, and sanitizers through `*_FLAGS_INIT`, reaching every unit and `try_compile`, so a member's CMake names no `-stdlib`, `_LIBCPP_*`, or `-fsanitize` flag
- `xcode` and `unreal` configure `BUILD_TESTING` off, so `ctest` suites build in `llvm` alone

## [02]-[OBJECTIVE_CPP]

Framework calls sit in `.mm` units of `xcode` packages, and an owner of framework objects is a C++ class whose Objective-C members ARC retains on copy and releases on destruction:

```objective-c++
#import <Metal/Metal.h>
#import <MetalPerformanceShaders/MetalPerformanceShaders.h>
#import <MetalPerformanceShadersGraph/MetalPerformanceShadersGraph.h>

#include <cstdint>

namespace rasm::tensors {

namespace {

[[nodiscard]] auto compile_scan(id<MTLDevice> device, MPSShape* shape) -> MPSGraphExecutable* {
    MPSGraph* const graph = [MPSGraph new];
    MPSGraphTensor* const input = [graph placeholderWithShape:shape dataType:MPSDataTypeFloat32 name:nil];
    return [graph compileWithDevice:[MPSGraphDevice deviceWithMTLDevice:device]
                              feeds:@{input : [[MPSGraphShapedType alloc] initWithShape:shape dataType:MPSDataTypeFloat32]}
                      targetTensors:@[ [graph cumulativeSumWithTensor:input axis:0 name:nil] ]
                   targetOperations:nil
              compilationDescriptor:nil];
}

}

class Scan {
public:
    Scan(id<MTLDevice> device, std::uint32_t count)
        : shape_{@[ @(count) ]}, executable_{compile_scan(device, shape_)} {}

    [[nodiscard]] auto encode(id<MTLCommandBuffer> commands, id<MTLBuffer> input, id<MTLBuffer> output) const -> id<MTLCommandBuffer> {
        @autoreleasepool {
            MPSCommandBuffer* const encoding = [MPSCommandBuffer commandBufferWithCommandBuffer:commands];
            [executable_ encodeToCommandBuffer:encoding
                                   inputsArray:@[ [[MPSGraphTensorData alloc] initWithMTLBuffer:input shape:shape_ dataType:MPSDataTypeFloat32] ]
                                  resultsArray:@[ [[MPSGraphTensorData alloc] initWithMTLBuffer:output shape:shape_ dataType:MPSDataTypeFloat32] ]
                           executionDescriptor:nil];
            return encoding.rootCommandBuffer;
        }
    }

private:
    MPSShape* shape_;
    MPSGraphExecutable* executable_;
};

}
```

`Scan` compiles one `MPSGraph` cumulative sum per element count and encodes it on each command buffer its caller passes, and the graph and its placeholder end with `compile_scan`, as the executable runs without them. `MPSCommandBuffer.h` states that an encode through an `MPSCommandBuffer` can call `commitAndContinue`, which commits the caller's `MTLCommandBuffer` and continues on a new one, and Microsoft.macOS 26.0 binds `MPSCommandBuffer` with neither its initializer from a command buffer nor `rootCommandBuffer`, so `encode` wraps the caller's buffer and returns the live root buffer the caller encodes on and commits. Array literals and the result array `encodeToCommandBuffer:` returns are autoreleased, and the pool releases them as `encode` returns, ARC retaining the returned buffer first.
- Framework headers enter through `#import <Framework/Framework.h>`, and the unit links the matching `macos_sdk::<Framework>` imported target
- Face parameters holding framework objects are `void*`, and `__bridge` casts them to and from `id<Protocol>` with no retain count change
- Strong locals and members assigned from a `__bridge` cast retain, so an object a call borrows stays alive while a local or member holds it
- Objects leaving through `(__bridge void*)` keep their +0 count, and their C# reader wraps them unowned (`Runtime.GetINativeObject<T>(handle, owns: false)`)

## [03]-[RHINO_BUILD]

Rhino units compile with the settings McNeel's `XCConfig` files give plug-ins, read from the SDK at the tag `RhinoVersion` pins:
- `Base.xcconfig` sets `GCC_INPUT_FILETYPE = sourcecode.cpp.objcpp` and `CLANG_ENABLE_OBJC_ARC = YES`, and `RhinoSdkDisplayPipeline.h` declares `GetMetalDevice()` returning `id<MTLDevice>` under `__OBJC__` and `void*` elsewhere, so a `.cpp` unit reads another declaration than a `.mm` unit
- `rhinoSdkStdafxPreamble.h` enters first and stops the build with `#error` when MFC headers precede it, then `rhinoSdk.h`, `RhRdkHeaders.h`, and `rhinoSdkChecks.h` follow, the order the SDK `README.md` force-includes
- Defines `ON_COMPILER_CLANG`, `ON_RUNTIME_APPLE`, `RHINO_APPLE=1`, `_GNU_SOURCE`, `MY_ZCALLOC`, `Z_PREFIX`, `_UNICODE`, `RHINO_V6_READY`, and `RHINO_THIRD_PARTY_OSX_PLUGIN_COMPILE` come from `Debug.xcconfig` and `Release.xcconfig` through the imported target, and code tests none of them
- `lib/` holds `.tbd` stubs of `RhCore`, `OpenNURBS`, and `RhMaterialEditor` listing exports and install names, and Rhino loads the frameworks at run time, so a member no stub exports fails the link
- `RHINO_SDK_CLASS` and `RHINO_SDK_FUNCTION` expand to `visibility("default")` on macOS and mark what the stubs export, and a class the headers only forward-declare (`CRhUserInterfaceObjectPrivate`) stays out of reach

## [04]-[RHINO_TYPES]

openNURBS `ON_` types hold geometry and values, `CRhino` classes hold the running application, and each SDK container enters standard ranges at its call:

```cpp rhino
#include <algorithm>
#include <optional>
#include <span>

namespace rasm::rhino {

#pragma clang unsafe_buffer_usage begin
template <typename Element>
[[nodiscard]] auto elements_of(const ON_SimpleArray<Element>& array [[clang::lifetimebound]]) noexcept -> std::span<const Element> {
    return {array.Array(), array.UnsignedCount()};
}
#pragma clang unsafe_buffer_usage end

[[nodiscard]] inline auto highest_of(const ON_Polyline& polyline) -> std::optional<ON_3dPoint> {
    const auto points = elements_of(polyline);
    return points.empty() ? std::nullopt : std::optional{std::ranges::max(points, {}, &ON_3dPoint::z)};
}

}
```

`ON_Polyline` derives from `ON_3dPointArray`, an `ON_SimpleArray<ON_3dPoint>`, so `elements_of` deduces its element type through the base. `ON_SimpleArray` and `ON_ClassArray` expose `Array()` and `UnsignedCount()` and no iterator, and one region per array template spans a pointer and count that come from one container, where a C face's pair comes from its caller.
- `ON_3dPoint`, `ON_Xform`, and `ON_UUID` copy through defaulted members, so they pass by value or `const&` and convert to face aggregates through `std::bit_cast`
- `ON_SimpleArray` moves elements with `onrealloc` and holds trivially copyable elements alone, and `ON_ClassArray` constructs, copies, and destroys its elements
- `ON_Object` descendants are polymorphic, and `Duplicate()` returns a heap deep copy the caller owns
- `ON_wString` holds `wchar_t` text, UTF-32 on macOS and UTF-16 on Windows, and some macOS SDK functions return UTF-16 in 4-byte units
- UTF-8 enters an `ON_wString` through its `const char*` constructor and leaves through `ON_String(const ON_wString&)`, and SDK calls take `L"..."` literals

## [05]-[RHINO_OWNERSHIP]

SDK signatures state each transfer, and Rasm code moves ownership only where a declaration's remark states it:

```cpp rhino
#include <stddef.h>
#include <stdint.h>

extern "C" {

typedef enum RasmRhinoStatus {
    RasmRhinoStatusDone,
    RasmRhinoStatusDeclined,
    RasmRhinoStatusMissing,
    RasmRhinoStatusInvalid,
    RasmRhinoStatusOutside,
    RasmRhinoStatusMismatched,
    RasmRhinoStatusUnsupported,
} RasmRhinoStatus;

typedef struct RasmRhinoMetal {
    void* _Nonnull device;
    void* _Nonnull queue;
    void* _Nonnull encoder;
} RasmRhinoMetal;

__attribute__((nothrow)) RasmRhinoStatus rasm_rhino_display_metal(void* _Nonnull pipeline, RasmRhinoMetal* _Nonnull metal);

}

RasmRhinoStatus rasm_rhino_display_metal(void* _Nonnull pipeline, RasmRhinoMetal* _Nonnull metal) noexcept {
    CRhinoDisplayPipeline& display = *static_cast<CRhinoDisplayPipeline*>(pipeline);
    id<MTLDevice> const device = display.GetMetalDevice();
    id<MTLRenderCommandEncoder> const encoder = display.GetMetalRenderCommandEncoder();
    if (device == nil) {
        return RasmRhinoStatusUnsupported;
    }
    if (encoder == nil) {
        return RasmRhinoStatusDeclined;
    }
    *metal = {.device = (__bridge void*)device, .queue = (__bridge void*)display.GetMetalCommandQueue(), .encoder = (__bridge void*)encoder};
    return RasmRhinoStatusDone;
}
```

`pipeline` is the `CRhinoDisplayPipeline*` that RhinoCommon's `Interop.NativeNonConstPointer(DisplayPipeline)` returns. `RhinoSdkDisplayPipeline.h` returns device, queue, and encoder at +0, the encoder valid inside a conduit callback alone and ended by Rhino, so the entry refuses `Unsupported` off Metal and `Declined` outside a frame, and its caller draws within the callback it called from, never calling `endEncoding`.
- Pointer overloads adopt and reference overloads copy: `~CRhinoCurveObject()` deletes the curve `SetCurve(ON_Curve*)` takes, and `SetCurve(const ON_Curve&)` copies its argument
- `CRhinoDoc::AddObject` takes an object created by `new`, and `AddCurveObject` and its siblings create one from a copy of the geometry they take by reference
- Heap geometry leaving for C# is adopted by `Interop.CreateFromNativePointer`, which RhinoCommon documents as taking control of its lifetime
- Lookups lend: `CRhinoObject::FromRuntimeSerialNumber` and `FromId` return `const CRhinoObject*` the document owns, held for the call that looked it up
- `FromRuntimeSerialNumber` finds deleted objects and `FromId` does not, so a lookup by serial tests `IsDeleted()`
- Shared SDK state arrives as `std::shared_ptr` (`CRhinoObject::GetMeshes` returns `std::vector<std::shared_ptr<const ON_Mesh>>`), copied where kept and read by `const&` elsewhere

## [06]-[RHINO_THREADS]

Rhino calls plug-in code on its main thread, and a document changes only where the SDK states the change is safe:
- Event watcher overrides record what happened and change no document, as `rhinoSdkEventWatcher.h` names `CRhinoIsIdle::Notify` the one safe place for the change
- User interface object handlers change a document through `RunCommand`, which runs `OnRunCommand` inside a command
- Worker threads read values copied out of SDK objects (`ON_3dPoint` arrays, serial numbers), never a `CRhino` pointer

## [07]-[UNREAL]

Headers a plug-in module includes compile under Unreal Build Tool's settings, and `cpp:unreal` holds every route into a running engine:
- `CppStandardVersion.Default` is `Cpp20`, and `CppCompileEnvironment` defaults `bUseRTTI`, `bEnableExceptions`, and `bEnableObjCAutomaticReferenceCounting` to `false`
- Headers a module includes declare no `dynamic_cast`, `typeid`, `throw`, `import`, or member past C++20
- Objective-C++ inside a module runs manual reference counting unless its `ModuleRules` set `bEnableObjCAutomaticReferenceCounting`, which bars shared precompiled headers for it
- Packages a plug-in builds compile in `unreal` against the engine's standard library, so a type crossing between package and module has one layout
