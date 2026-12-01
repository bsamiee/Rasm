# [HOSTS]

Covers each build family's toolchain, Objective-C++ under ARC, and Rhino SDK and Unreal Engine dialects, each fact read from the CMake file, SDK header, or engine source stating it.

## [01]-[BUILD_FAMILIES]

Families are configure presets of `CMakePresets.json` whose vcpkg triplet `.config/cmake/triplets/<family>.cmake` chainloads `.config/cmake/toolchains/<family>.cmake`, and each preset fixes one configuration:

| [INDEX] | [PRESET]     | [FAMILY] | [CONFIGURATION]  | [ADDS]                                        |
| :-----: | :----------- | :------- | :--------------- | :-------------------------------------------- |
|  [01]   | `default`    | `llvm`   | `Debug`          | `ctest` suites                                |
|  [02]   | `release`    | `llvm`   | `Release`        | Suites, `bench` benchmarks, `TXZ` package     |
|  [03]   | `asan`       | `llvm`   | `RelWithDebInfo` | Sanitizers `address;undefined`                |
|  [04]   | `tsan`       | `llvm`   | `RelWithDebInfo` | Sanitizer `thread`                            |
|  [05]   | `fuzz`       | `llvm`   | `RelWithDebInfo` | Sanitizers `fuzzer-no-link;address;undefined` |
|  [06]   | `lint`       | `llvm`   | `Debug`          | `clang-tidy` launchers, header-set checks     |
|  [07]   | `unreal`     | `unreal` | `Release`        | C++20, a build folder per engine root         |
|  [08]   | `xcode`      | `xcode`  | `RelWithDebInfo` | Package `rhino_sdk_cpp`                       |
|  [09]   | `xcode-lint` | `xcode`  | `Debug`          | `rhino_sdk_cpp`, launchers, header-set checks |

- Workflow presets serve a member when they disable no package a `REQUIRED` call of it or a member it links names (`@rasm/nx-cmake`)
- Members default to the first serving preset whose binary dir the workspace holds, and their cached Nx targets take those alone
- Members return before `project()` under `if(CMAKE_DISABLE_FIND_PACKAGE_<P> OR ...)` over each package their calls and linked members require, as configure refuses either
- Members leave `CMAKE_FIND_REQUIRED` unset, and find a package one platform needs through a call without `REQUIRED` read through `<P>_FOUND`, as the plugin reads `REQUIRED` per call
- Suites return before `project()` when the member they link is no target, as the root adds them after every member
- Suites call `find_package(Catch2 REQUIRED)` behind that guard, so a preset disabling `Catch2` serves no suite
- Root adds each outermost manifest alone, as the plugin folds a `project()` under a member's folder into that member
- `tree` sets `CMAKE_DISABLE_FIND_PACKAGE_rhino_sdk_cpp` and `xcode` clears it, so a member requiring the Rhino SDK builds in `xcode` alone under tag `os:darwin`, and a portable member builds in every family, `default` first
- `xcode` and `unreal` set `CMAKE_DISABLE_FIND_PACKAGE_Catch2`, so the root enables no testing there and `ctest` suites build in `llvm` alone
- `tree` sets `CMAKE_CXX_SCAN_FOR_MODULES` off for every family, so named modules build in a target turning `CXX_SCAN_FOR_MODULES` on, in code `llvm` alone builds
- `tidy` sets `CMAKE_VERIFY_INTERFACE_HEADER_SETS` and `CMAKE_VERIFY_PRIVATE_HEADER_SETS`, and `package.cmake` adds `<target>_verify_header_sets` to `all`, so `lint` and `xcode-lint` compile each header of a member's file sets alone
- `package.cmake` makes each member source depend on the clang-tidy program and `--config-file` its launcher names, so a config or tool change lints every unit again
- Members take `.config/cmake/package.cmake`'s warning set as target options, raised to errors by root `CMAKE_COMPILE_WARNING_AS_ERROR`, so a member's CMake names no warning flag
- `package.cmake` links each shared member with `-exported_symbol,_rasm_*` on Darwin and a version script exporting `rasm_*` on Linux, so its binary exports the C face alone

### [01.1]-[TOOLCHAINS]

Toolchain files set standard library, hardening, and sanitizer flags through `CMAKE_<LANG>_*_INIT` variables, which reach every unit, every `try_compile`, and each vcpkg port a family's triplet builds static and release with that toolchain:
- `llvm` runs the first `clang++` on `PATH`, mise's LLVM row, with `-nostdlib++`
- `llvm` links `libc++.a` through `-Wl,-load_hidden,` beside `-lc++abi` on macOS, so each binary holds a private standard library
- `llvm` links `libc++.a` and `libc++abi.a` through LLD, compiler-rt, and libunwind on Linux, building position-independent code and exporting neither archive's symbols
- Each toolchain includes `.config/cmake/toolchain.cmake`, which takes `/usr/bin/clang++` and `.config/xcode.xcconfig`'s `MACOSX_DEPLOYMENT_TARGET` on macOS where its family names neither, gives Objective-C++ the C++ flags, and includes `hardening.cmake`
- `xcode` runs `/usr/bin/clang++` against `/usr/lib/libc++.1.dylib`, the copy Rhino and Apple frameworks load, for the host architecture, as macOS 27 runs on arm64 alone
- `unreal` runs `/usr/bin/clang++` and system libc++ on macOS, universal `arm64;x86_64` at the engine's `Mac_SDK.json` `DeploymentTarget`
- On Linux, `unreal` runs clang and libc++ of the engine SDK `Linux_SDK.json` names, under `-nostdinc++`
- `unreal` compiles `-fno-rtti`, `-fvisibility-ms-compat`, and `-fvisibility-inlines-hidden`, as Unreal Build Tool compiles modules
- `.config/cmake/hardening.cmake` holds every hardening and sanitizer flag of C and C++ units in every family
- `-mbranch-protection` stays out, as x86-64 targets refuse it and arm64 processes on macOS run its PAC and BTI instructions as no-ops
- Extensive libc++ hardening keeps bounds, input-range, and null checks and drops internal and semantic-requirement checks (`__assert`)
- `_FORTIFY_SOURCE=3` joins Linux builds outside `Debug` alone, routing glibc calls through `__*_chk`, as macOS SDK headers fortify C units alone
- Members name no `-stdlib`, `_LIBCPP_*`, or `-fsanitize` flag, as a flag one target adds misses `try_compile` and the ports it links

## [02]-[OBJECTIVE_CPP]

Rhino units are Objective-C++ under ARC, and SDK headers declare framework types for them under `__OBJC__`, which a face entry bridges to `void*`:

```cpp rhino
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
} RasmRhinoMetal;

__attribute__((nothrow)) RasmRhinoStatus rasm_rhino_display_metal(void* _Nonnull pipeline, RasmRhinoMetal* _Nonnull metal);
}

RasmRhinoStatus rasm_rhino_display_metal(void* _Nonnull pipeline, RasmRhinoMetal* _Nonnull metal) noexcept {
    CRhinoDisplayPipeline& display = *static_cast<CRhinoDisplayPipeline*>(pipeline);
    const id<MTLDevice> device = display.GetMetalDevice();
    const id<MTLCommandQueue> queue = display.GetMetalCommandQueue();
    if (device == nil || queue == nil) {
        return RasmRhinoStatusUnsupported;
    }
    *metal = {.device = (__bridge void*)device, .queue = (__bridge void*)queue};
    return RasmRhinoStatusDone;
}
```

`RhinoSdkDisplayPipeline.h` forward-declares the Metal protocols and declares `GetMetalDevice()` and `GetMetalCommandQueue()` returning `id<MTLDevice>` and `id<MTLCommandQueue>` under `__OBJC__` and `void*` elsewhere, so a `.cpp` unit sees `void*` where a `.mm` unit sees the protocol type. Both return +0 objects Rhino keeps, nil where its pipeline draws on another technology, and `(__bridge void*)` passes each on with no retain, so C# wraps each unowned (`Runtime.GetINativeObject<T>(handle, owns: false)`) for one call.
- `__bridge` casts transfer no ownership, and a strong local or member assigned from one retains its object while it holds it
- `__bridge_retained` (`CFBridgingRetain`) hands its reader a +1 to balance and `__bridge_transfer` (`CFBridgingRelease`) hands ARC a +1 it releases
- ARC gives a C++ class holding a `__strong` member non-trivial copy, move, and destruction
- Such a class is no `std::bit_cast` source, `ON_SimpleArray` element, or face aggregate
- ARC retains a returned value as its `return` evaluates, before leaving each scope, so a function returns from inside `@autoreleasepool` with its result alive
- Framework headers the SDK leaves out enter through `#import <Framework/Framework.h>`, and a member calling a framework class or function links it through `$<LINK_LIBRARY:FRAMEWORK,<Framework>>`
- Protocol types bind no framework symbol, so `rasm-rhino` links no Apple framework and `-fobjc-link-runtime` of `rhino_sdk_cpp::RhCore` supplies the Objective-C runtime
- `IRhRdkRenderWindow.h` imports `<Metal/Metal.h>` into every Rhino unit through `RhRdkHeaders.h`
- `.config/cmake/package.cmake` gives each Objective-C++ member unit `-fobjc-arc` with its ARC and selector warnings

## [03]-[RHINO_BUILD]

Rhino units compile with settings McNeel's `XCConfig` files give plug-ins, which `.config/cmake/Findrhino_sdk_cpp.cmake` reads from `$RHINO_SDK_CPP_ROOT`, where mise installs the newest `rhino_sdk_cpp` tag:
- RhinoCommon keeps its NuGet `RhinoVersion` apart from that tag, so a native feature requires the tag's Rhino release
- `Base.xcconfig` compiles every source as Objective-C++ (`GCC_INPUT_FILETYPE = sourcecode.cpp.objcpp`) under ARC, and `rhino_sdk_cpp::RhCore` gives `OBJCXX` units alone `-fobjc-arc`, `-fno-operator-names`, and its SDK headers, so every Rhino unit is a `.mm` file
- `-fno-operator-names` keeps `or` from being a reserved word, as `Base.xcconfig` states, so `and`, `or`, and `not` are identifiers in Rhino units and code spells `&&`, `||`, and `!`
- `rhino_sdk_cpp::RhCore` precompiles `rhinoSdkStdafxPreamble.h`, `rhinoSdk.h`, `RhRdkHeaders.h`, and `rhinoSdkChecks.h` in `README.md`'s order
- `rhinoSdkStdafxPreamble.h` stops a build with `#error` where an MFC header precedes it
- Targets turning `DISABLE_PRECOMPILE_HEADERS` on take the four headers as `-include` options, CMake's header set verification targets included
- Preset `tidy` sets `CMAKE_DISABLE_PRECOMPILE_HEADERS`, as LLVM's `clang-tidy` refuses a precompiled header Apple clang writes
- McNeel's `README.md` sample force-includes the four headers, as `target_precompile_headers` conflicts with its `-x objective-c++` under the Xcode generator
- Defines come from the `GCC_PREPROCESSOR_DEFINITIONS` row of `Debug.xcconfig` under `Debug` and of `Release.xcconfig` elsewhere, read at configure time, `Debug` adding `_DEBUG=1` and `ON__DEBUG` and `Release` adding `NDEBUG=1`, and code tests none of them
- `RHINO_SDK_VERSION` and `RHINO_SDK_SERVICE_RELEASE` exist after `#define RHINO__SDK__VERSION__DEFINITION__`, `#include "rhinoSdkVersion.h"`, and `#undef RHINO__SDK__VERSION__DEFINITION__`, the form `rhinoSdkPlugInDeclare.h` writes, as `rhinoSdkVersion.h` stops with `#error` otherwise
- Running values of both come from `RhinoSdkVersion()` and `RhinoSdkServiceRelease()` of `rhinoSdkUtilities.h`
- `lib/` holds `.tbd` stubs of `RhCore`, `OpenNURBS`, and `RhMaterialEditor` stating `arm64-macos`, exports, and `@rpath` install names
- Rhino loads the frameworks at run time, so a member no stub exports fails the link
- `RHINO_SDK_CLASS`, `RHINO_SDK_DATA`, and `RHINO_SDK_FUNCTION` expand to `visibility("default")` on macOS, and a class the headers only forward-declare (`CRhUserInterfaceObjectPrivate`) stays out of reach
- Exports a stub lists and no header declares (`RhUseDimensionLayer`, `ToMetalFloatFormat`) stay out, as no declaration states their contract
- Dimension layers come from the declared `CRhinoDocProperties::UseDimensionLayer` and `DimensionLayerId`

## [04]-[RHINO_TYPES]

openNURBS `ON_` types hold geometry and values, `CRhino` classes hold the running application, and openNURBS arrays are contiguous ranges standard code reads in place:

```cpp rhino
#include <algorithm>
#include <optional>
#include <span>

namespace rasm::rhino {

inline auto highest_of(std::span<const ON_3dPoint> points) -> std::optional<ON_3dPoint> { return points.empty() ? std::nullopt : std::optional{std::ranges::max(points, {}, &ON_3dPoint::z)}; }

inline auto rise_of(const ON_Polyline& profile, const ON_Plane& plane) -> std::optional<double> {
    return highest_of(profile).transform([&plane](const ON_3dPoint& apex) { return plane.DistanceTo(apex); });
}

}
```

`opennurbs_array.h` declares `begin` and `end` returning element pointers on `ON_SimpleArray` and `ON_ClassArray`, so each is a contiguous sized range: `ON_Polyline`, an `ON_3dPointArray` over `ON_SimpleArray<ON_3dPoint>`, converts to `std::span<const ON_3dPoint>` at the call, and algorithms and views take SDK arrays with no pointer and count or `unsafe_buffer_usage` region. `ON_Plane::DistanceTo` is signed along the plane's z axis, so `rise_of` reads an arch profile's rise above its span plane.
- `ON_SimpleArray` relocates elements through `onrealloc`, copies them through `memcpy`, and zeroes each `AppendNew` element, so it holds trivially copyable elements alone
- `ON_ClassArray` constructs, assigns, and destroys its elements yet relocates them as bytes through `onrealloc`
- Elements pointing into themselves sit in an `ON_ObjectArray`, which calls `MemoryRelocate` on each `ON_Object` after a move
- `ON_wString` holds `wchar_t` text in `ON_WCHAR_T_ENCODING`, UTF-32 on macOS, and `opennurbs_string.h` states some macOS SDK functions return UTF-16 in 4-byte units
- UTF-8 enters an `ON_wString` through its `const char*` constructor and leaves through `ON_String(const ON_wString&)`, and SDK calls take `L"..."` literals

## [05]-[RHINO_OWNERSHIP]

SDK signatures and remarks state each transfer, and Rasm code moves ownership where a declaration's remark states it:

```cpp rhino
#include <array>
#include <cstdint>
#include <expected>
#include <mdspan>
#include <utility>

namespace rasm::rhino {

enum class Refusal : std::uint8_t {
    Declined,
    Outside,
};

using Texels = std::mdspan<const std::array<std::uint16_t, 4>, std::dims<2>>;

inline auto composite(const CRhinoDisplayPipeline& pipeline, CRhinoCacheHandle& cache, Texels texels) -> std::expected<void, Refusal> {
    if (!std::in_range<int>(texels.extent(0)) || !std::in_range<int>(texels.extent(1))) {
        return std::unexpected{Refusal::Outside};
    }
    const auto width = static_cast<int>(texels.extent(1));
    const auto height = static_cast<int>(texels.extent(0));
    auto* const engine = pipeline.Engine();
    return engine != nullptr && engine->DrawBitmap(texels.data_handle(), width, height, CRhinoDisplayEngine::PixelFormat::RGBA16F, 0, 0, width, height, 0, false, &cache)
               ? std::expected<void, Refusal>{}
               : std::unexpected{Refusal::Declined};
}

}
```

`composite` draws a frame-sized pass C# rendered on Rhino's Metal device into a shared-storage buffer, its rows top first and its texels half-float RGBA, tightly packed as `layout_right` and a row stride of 0 state. `Engine()` is a `const` member returning its pipeline's engine, null until one exists, so `composite` reads its pipeline through `const&`, and `DrawBitmap` takes `pixels` as an `[in]` parameter and keeps each uploaded bitmap in `cache` between calls (`RhinoSdkDisplayEngine.h`), so a caller keeps one `CRhinoCacheHandle` per drawn image across frames. `CRhinoCacheHandle` holds `std::shared_ptr` members and defaults its copy, so a copied handle shares its cache.
- Pointer overloads adopt and reference overloads copy: `~CRhinoCurveObject()` deletes the curve `SetCurve(ON_Curve*)` takes, and `SetCurve(const ON_Curve&)` copies its argument
- `CRhinoDoc::AddObject` takes an object created by `new`, and `AddCurveObject` and its siblings add a copy of geometry their caller keeps and deletes
- `Duplicate()` of an `ON_Object` descendant returns a heap deep copy its caller owns
- Lookups lend: `CRhinoObject::FromRuntimeSerialNumber` and `FromId` return a `const CRhinoObject*` its document owns, held for the call that looked it up
- Documents and objects kept past a call are runtime serials, as `rhinoSdkDoc.h` states documents can be deleted unexpectedly
- `FromRuntimeSerialNumber` finds deleted objects and `FromId` misses them, so a lookup by serial tests `IsDeleted()`
- Shared SDK state arrives as `std::shared_ptr` (`GetMeshes` returns `std::vector<std::shared_ptr<const ON_Mesh>>`), copied where kept and read by `const&` elsewhere
- Display attributes save through `CDisplayPipelineAttributes`'s copy constructor and restore through its `operator=`, as `PopDisplayAttrs` is protected

## [06]-[RHINO_THREADS]

Rhino states where plug-in code changes a document:
- Event watcher overrides record what happened and change no document, as `rhinoSdkEventWatcher.h` names `CRhinoIsIdle::Notify` the only place a document change is safe
- User interface object handlers change a document through `RunCommand`, which runs `OnRunCommand` inside a command
- Worker threads read values copied out of SDK objects (point arrays, serials), never a `CRhino` pointer

## [07]-[UNREAL]

Unreal Build Tool compiles a plug-in's modules, and family `unreal` compiles packages a plug-in builds to match, each fact read from an installed engine's `UnrealBuildTool` source:
- `CppStandardVersion` sets `Default`, `EngineDefault`, and `Minimum` to `Cpp20`, with `Cpp23` experimental, so headers a module includes hold C++20 members alone
- `CppCompileEnvironment` defaults `bUseRTTI` to false, compiled `-fno-rtti`, and `bHideSymbolsByDefault` to true, compiled `-fvisibility-ms-compat -fvisibility-inlines-hidden`, the flags `unreal.cmake` repeats
- `bEnableExceptions` defaults to false, compiled `-fno-exceptions` on Linux, yet `MacToolChain.cs` compiles every Mac module `-fexceptions`, so exception support differs by platform and package code throws on neither
- `AppleToolChain.cs` compiles each Mac module source `-x objective-c++`, and `bEnableObjCAutomaticReferenceCounting` defaults to false, so a header a module includes compiles as Objective-C++ under manual reference counting
- `ModuleRules.cs` states a module setting `bEnableObjCAutomaticReferenceCounting` takes no shared precompiled header, as those compile without ARC
- Modules and packages compile against one libc++, Xcode's on macOS (`AppleToolChain.cs`) and the engine SDK's on Linux (`LinuxToolChain.cs`)
- Types crossing between a package and a module keep one layout, as both read that libc++
