# [HOSTS]

Covers toolchains each host decides, Objective-C++ under ARC, and Rhino SDK and Unreal Engine dialects, each fact read from the SDK header, engine source, or tool documentation stating it.

## [01]-[TOOLCHAINS]

Toolchains decide which standard library a binary holds, and code passing standard types to a host builds against the library that host loads:
- Rhino and Apple frameworks load `/usr/lib/libc++.1.dylib`, so Rhino and macOS code builds with `/usr/bin/clang++` against it, for the host architecture, as macOS 27 runs on arm64 alone
- Private standard libraries on macOS link LLVM's `libc++.a` through `-Wl,-load_hidden,` beside `-lc++abi` under `-nostdlib++`
- On Linux they link `libc++.a` and `libc++abi.a` through LLD, compiler-rt, and libunwind, position-independent and exporting neither archive's symbols (`-Wl,--exclude-libs`)
- Unreal Engine modules build with `/usr/bin/clang++` and system libc++ on macOS, universal `arm64;x86_64` at the engine's `Mac_SDK.json` `DeploymentTarget`
- On Linux, Unreal modules build with clang and libc++ of the SDK `LINUX_MULTIARCH_ROOT` names, else the in-tree one `Linux_SDK.json` names, under `-nostdinc++`, linking its `libc++.a` and `libc++abi.a`
- Unreal Build Tool compiles modules `-fno-rtti`, `-fvisibility-ms-compat`, and `-fvisibility-inlines-hidden`, so a package an Unreal plug-in builds compiles alike
- Standard library, hardening, and sanitizer flags go through a toolchain file's `CMAKE_<LANG>_*_INIT` variables, which reach every unit, `try_compile`, and port its triplet builds
- Targets name no `-stdlib`, `_LIBCPP_*`, or `-fsanitize` flag, as a flag one target adds misses `try_compile` and the ports it links
- `-mbranch-protection` stays out, as x86-64 targets refuse it and arm64 processes on macOS run its PAC and BTI instructions as no-ops
- Extensive libc++ hardening keeps bounds, input-range, and null checks and drops internal and semantic-requirement checks (`__assert`)
- `_FORTIFY_SOURCE=3` serves Linux builds outside `Debug` alone, routing glibc calls through `__*_chk`, as macOS SDK headers fortify C units alone

## [02]-[OBJECTIVE_CPP]

Objective-C++ units hold framework objects in C++ types under ARC, and Rhino's SDK headers declare framework types for them under `__OBJC__`:

```cpp rhino
#include <optional>

namespace native {

struct Metal {
    id<MTLDevice> device;
    id<MTLCommandQueue> queue;
};

inline auto metal_of(CRhinoDisplayPipeline& display) -> std::optional<Metal> {
    const id<MTLDevice> device = display.GetMetalDevice();
    const id<MTLCommandQueue> queue = display.GetMetalCommandQueue();
    return device != nil && queue != nil ? std::optional{Metal{.device = device, .queue = queue}} : std::nullopt;
}

}
```

`RhinoSdkDisplayPipeline.h` forward-declares the Metal protocols and declares `GetMetalDevice()` and `GetMetalCommandQueue()` returning `id<MTLDevice>` and `id<MTLCommandQueue>` under `__OBJC__` and `void*` elsewhere, so a `.cpp` unit sees `void*` where a `.mm` unit sees the protocol type. Both return +0 objects Rhino keeps, with or without a frame, and nil where its pipeline draws on another technology, and each strong field of `Metal` retains the object while it holds it.
- `(__bridge void*)` passes an object across a C face with no retain, so a managed caller wraps it unowned (`Runtime.GetINativeObject<T>(handle, owns: false)`) for one call
- Rhino's own encoder states no pass format in any SDK declaration, so a pass encodes on Rhino's device and composites through `CRhinoDisplayEngine::DrawBitmap`
- `__bridge` casts transfer no ownership, and a strong local or member assigned from one retains its object while it holds it
- `__bridge_retained` (`CFBridgingRetain`) hands its reader a +1 to balance and `__bridge_transfer` (`CFBridgingRelease`) hands ARC a +1 it releases
- ARC gives a C++ class holding a `__strong` member non-trivial copy, move, and destruction
- Such a class is no `std::bit_cast` source, `ON_SimpleArray` element, or face aggregate
- ARC retains a returned value as its `return` evaluates, before leaving each scope, so a function returns from inside `@autoreleasepool` with its result alive
- Framework headers the SDK leaves out enter through `#import <Framework/Framework.h>`, and a target calling a framework class or function links it through `$<LINK_LIBRARY:FRAMEWORK,<Framework>>`
- Protocol types bind no framework symbol, so a library naming them alone links no framework, and `-fobjc-link-runtime` supplies the Objective-C runtime
- `-Wl,-dead_strip_dylibs` drops each framework a binary binds no symbol of, and `dyld_info -imports` lists those symbols
- `IRhRdkRenderWindow.h` imports `<Metal/Metal.h>` into every Rhino unit through `RhRdkHeaders.h`
- Objective-C++ units compile `-fobjc-arc` with ARC and selector warnings (`-Warc-repeated-use-of-weak`, `-Wimplicit-retain-self`, `-Wundeclared-selector`)

## [03]-[RHINO_BUILD]

Rhino units compile with the settings McNeel's `XCConfig` files of `rhino_sdk_cpp` give plug-ins, and one SDK tag exists per Rhino build:
- RhinoCommon's NuGet release moves apart from the SDK tag, so a native feature requires the tag's Rhino release
- `Base.xcconfig` compiles every source as Objective-C++ (`GCC_INPUT_FILETYPE = sourcecode.cpp.objcpp`) under ARC with `-fno-operator-names`, so every Rhino unit is a `.mm` file
- `-fno-operator-names` keeps `or` from being a reserved word, as `Base.xcconfig` states, so `and`, `or`, and `not` are identifiers in Rhino units and code spells `&&`, `||`, and `!`
- Units precompile `rhinoSdkStdafxPreamble.h`, `rhinoSdk.h`, `RhRdkHeaders.h`, and `rhinoSdkChecks.h` in `README.md`'s order
- `rhinoSdkStdafxPreamble.h` stops a build with `#error` where an MFC header precedes it
- Targets turning `DISABLE_PRECOMPILE_HEADERS` on take the four headers as `-include` options, CMake's header set verification targets included
- Lint builds turn precompiled headers off, as LLVM's `clang-tidy` refuses a precompiled header Apple clang writes
- McNeel's `README.md` sample force-includes the four headers, as `target_precompile_headers` conflicts with its `-x objective-c++` under the Xcode generator
- Defines come from the `GCC_PREPROCESSOR_DEFINITIONS` row of `Debug.xcconfig` or `Release.xcconfig`, `Debug` adding `_DEBUG=1` and `ON__DEBUG` and `Release` adding `NDEBUG=1`, and code tests none
- `RHINO_SDK_VERSION` and `RHINO_SDK_SERVICE_RELEASE` exist after `#define RHINO__SDK__VERSION__DEFINITION__`, `#include "rhinoSdkVersion.h"`, and `#undef RHINO__SDK__VERSION__DEFINITION__`, the form `rhinoSdkPlugInDeclare.h` writes, as `rhinoSdkVersion.h` stops with `#error` otherwise
- Running values of both come from `RhinoSdkVersion()` and `RhinoSdkServiceRelease()` of `rhinoSdkUtilities.h`, and `RhCore.tbd` exports both
- Rhino loads a `.rhp` built against its exact SDK version and a service release at most its own, reading both from the exports `RHINO_PLUG_IN_DECLARE` writes
- Libraries a managed plug-in loads skip that check, so their opening entry repeats it, its unit including `rhinoSdkPlugInDeclare.h` for both macros
- `lib/` holds `.tbd` stubs of `RhCore`, `OpenNURBS`, and `RhMaterialEditor` stating `arm64-macos`, exports, and `@rpath` install names
- Rhino loads the frameworks at run time, so a member no stub exports fails the link, and a library links each framework whose types it names
- `RHINO_SDK_CLASS`, `RHINO_SDK_DATA`, and `RHINO_SDK_FUNCTION` expand to `visibility("default")` on macOS, and a class the headers only forward-declare (`CRhUserInterfaceObjectPrivate`) stays out of reach
- Exports a stub lists and no header declares (`RhUseDimensionLayer`, `ToMetalFloatFormat`) stay out, as no declaration states their contract
- Dimension layers come from the declared `CRhinoDocProperties::UseDimensionLayer` and `DimensionLayerId`

## [04]-[RHINO_TYPES]

openNURBS `ON_` types hold geometry and values, `CRhino` classes hold the running application, and openNURBS arrays are contiguous ranges standard code reads in place:

```cpp rhino
#include <algorithm>
#include <optional>
#include <span>

namespace native {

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

SDK signatures and remarks state each transfer, and plug-in code moves ownership where a declaration's remark states it:

```cpp rhino
#include <array>
#include <cstdint>
#include <expected>
#include <mdspan>
#include <utility>

namespace native {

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

`composite` draws a frame-sized pass rendered on Rhino's Metal device into a shared-storage buffer, its rows top first and its texels half-float RGBA, tightly packed as `layout_right` and a row stride of 0 state. `Engine()` is a `const` member returning its pipeline's engine, null until one exists, so `composite` reads its pipeline through `const&`, and `DrawBitmap` takes `pixels` as an `[in]` parameter and keeps each uploaded bitmap in `cache` between calls (`RhinoSdkDisplayEngine.h`), so a caller keeps one `CRhinoCacheHandle` per drawn image across frames. `CRhinoCacheHandle` holds `std::shared_ptr` members and defaults its copy, so a copied handle shares its cache.
- Pointer overloads adopt and reference overloads copy: `~CRhinoCurveObject()` deletes the curve `SetCurve(ON_Curve*)` takes, and `SetCurve(const ON_Curve&)` copies its argument
- `CRhinoDoc::AddObject` takes an object created by `new`, and `AddCurveObject` and its siblings add a copy of geometry their caller keeps and deletes
- `Duplicate()` of an `ON_Object` descendant returns a heap deep copy its caller owns, and functions returning `ON_Curve*` or `ON_NurbsCurve*` (`RhinoMakeRadiusSpline`) a heap curve
- `RhRdkFindRenderSession` answers null for an id no render session holds, and `RhRdkPlugIn.h` has callers keep the id in place of its pointer
- Documents end user interface objects as they close, `RemoveUserInterfaceObject` ends one, and a callback inside an override can call either
- Overrides reach state outside Rhino through a `std::weak_ptr` and touch `this` after a callback only once a lookup finds the object
- Lookups lend: `CRhinoObject::FromRuntimeSerialNumber` and `FromId` return a `const CRhinoObject*` its document owns, held for the call that looked it up
- Documents and objects kept past a call are runtime serials, as `rhinoSdkDoc.h` states documents can be deleted unexpectedly
- `FromRuntimeSerialNumber` finds deleted objects and `FromId` misses them, so a lookup by serial tests `IsDeleted()`
- `CRhinoDoc::NullRuntimeSerialNumber` names no document, as `rhinoSdkDoc.h` states
- Shared SDK state arrives as `std::shared_ptr` (`GetMeshes` returns `std::vector<std::shared_ptr<const ON_Mesh>>`), copied where kept and read by `const&` elsewhere
- Display attributes save through `CDisplayPipelineAttributes`'s copy constructor and restore through its `operator=`, as `PopDisplayAttrs` is protected

## [06]-[RHINO_THREADS]

Rhino states where plug-in code changes a document:
- Event watcher overrides record what happened and change no document, as `rhinoSdkEventWatcher.h` names `CRhinoIsIdle::Notify` the only place a document change is safe
- User interface object handlers change a document through `RunCommand`, which runs `OnRunCommand` inside a command
- Worker threads read values copied out of SDK objects (point arrays, serials), never a `CRhino` pointer
- Managed code reaches Rhino's main thread through `RhinoApp.InvokeOnUiThread` or inside a Rhino callback
- Callbacks run where Rhino raises their event, its main thread for user interface objects and widgets
- Watchers registered for headless documents or a headless application can run on another thread, as `rhinoSdkEventWatcher.h` states
- Renderers call `IRhRdkRenderSession` from their own thread, as `IRhRdkRenderWindow.h` states

## [07]-[RHINO_INTEROP]

RhinoCommon's value types take the layout of openNURBS, so a face aggregate of that layout passes between C# and an SDK call:

```cpp rhino
#include <bit>
#include <cstddef>
#include <cstdint>
#include <optional>
#include <type_traits>

extern "C" {

typedef struct NativeUuid {
    uint32_t data1;
    uint16_t data2;
    uint16_t data3;
    uint8_t data4[8];
} NativeUuid;

typedef struct NativePoint {
    double x;
    double y;
    double z;
} NativePoint;

typedef struct NativeVector {
    double x;
    double y;
    double z;
} NativeVector;

typedef struct NativePlane {
    NativePoint origin;
    NativeVector xaxis;
    NativeVector yaxis;
    NativeVector zaxis;
    double equation[4];
} NativePlane;
}

namespace native {

template <typename Face, typename Sdk>
concept Mirrors = sizeof(Face) == sizeof(Sdk) && alignof(Face) == alignof(Sdk) && std::is_trivially_copyable_v<Face>;

static_assert(Mirrors<NativeUuid, ON_UUID> && offsetof(NativeUuid, data2) == offsetof(ON_UUID, Data2) && offsetof(NativeUuid, data3) == offsetof(ON_UUID, Data3)
              && offsetof(NativeUuid, data4) == offsetof(ON_UUID, Data4));
static_assert(Mirrors<NativePoint, ON_3dPoint> && offsetof(NativePoint, y) == offsetof(ON_3dPoint, y) && offsetof(NativePoint, z) == offsetof(ON_3dPoint, z));
static_assert(Mirrors<NativeVector, ON_3dVector> && offsetof(NativeVector, y) == offsetof(ON_3dVector, y) && offsetof(NativeVector, z) == offsetof(ON_3dVector, z));
static_assert(Mirrors<NativePlane, ON_Plane> && offsetof(NativePlane, xaxis) == offsetof(ON_Plane, xaxis) && offsetof(NativePlane, yaxis) == offsetof(ON_Plane, yaxis)
              && offsetof(NativePlane, zaxis) == offsetof(ON_Plane, zaxis) && offsetof(NativePlane, equation) == offsetof(ON_Plane, plane_equation));

inline auto plane_of(const NativePlane& face) -> std::optional<ON_Plane> {
    ON_Plane plane;
    plane.origin = std::bit_cast<ON_3dPoint>(face.origin);
    plane.xaxis = std::bit_cast<ON_3dVector>(face.xaxis);
    plane.yaxis = std::bit_cast<ON_3dVector>(face.yaxis);
    plane.zaxis = std::bit_cast<ON_3dVector>(face.zaxis);
    return plane.UpdateEquation() && plane.IsValid() ? std::optional{plane} : std::nullopt;
}

}
```

`ON_UUID` is `ON_UUID_struct`, which `rhinoSdkMacTypes.h` aliases as `GUID` on macOS, and `ON_3dPoint`, `ON_3dVector`, and `ON_Xform` default their copies and destructor, so `std::bit_cast` converts each. `ON_Plane` declares its destructor and has no trivial copy, so `plane_of` copies its fields. RhinoCommon's `Plane` names its origin and axes in 96 of its 128 bytes and C# sends the other 32 as padding, so `UpdateEquation` recomputes the equation, and a degenerate frame fails `IsValid` before any SDK call reads it.
- `Point3d` is `[StructLayout(LayoutKind.Sequential, Pack = 8, Size = 24)]` over `m_x`, `m_y`, `m_z`, and `Transform` is `Size = 128` over `m_00` to `m_33` row by row as `ON_Xform::m_xform` stores them
- `Guid` holds `int`, `short`, `short`, and 8 bytes as `ON_UUID` does
- Fields the SDK states as `float` (`ON_2fPoint`, a grip's radius) stay `float`, as widening one to `double` changes the aggregate's layout
- C# lends SDK objects from `Interop.NativeGeometryConstPointer`, `Interop.RhinoObjectConstPointer`, and `Interop.NativeNonConstPointer`, and keeps their RhinoCommon owner alive through `GC.KeepAlive` after the call
- `Interop.CreateFromNativePointer` adopts a heap geometry object, and the library keeps no pointer to it
- Outputs of variable length fill an `InteropWrappers` container its C# caller owns and disposes, passed as `void*` (`SimpleArrayPoint3d` wraps an `ON_3dPointArray`, `SimpleArrayInt` an `ON_SimpleArray<int>`)
- Rhino text crosses as the `ON_wString` a `StringWrapper` owns (`NonConstPointer`), which RhinoCommon fills from C# UTF-16 as the UTF-32 `wchar_t` of macOS

## [08]-[UNREAL]

Unreal Build Tool compiles a plug-in's modules, and packages a plug-in builds compile to match, each fact read from an installed engine's `UnrealBuildTool` source:
- `CppStandardVersion` sets `Default`, `EngineDefault`, and `Minimum` to `Cpp20`, with `Cpp23` experimental, so headers a module includes hold C++20 members alone
- `CppCompileEnvironment` defaults `bUseRTTI` to false, compiled `-fno-rtti`, and `bHideSymbolsByDefault` to true, compiled `-fvisibility-ms-compat -fvisibility-inlines-hidden`
- `bEnableExceptions` defaults to false, compiled `-fno-exceptions` on Linux, yet `MacToolChain.cs` compiles every Mac module `-fexceptions`, so exception support differs by platform and package code throws on neither
- `AppleToolChain.cs` compiles each Mac module source `-x objective-c++`, and `bEnableObjCAutomaticReferenceCounting` defaults to false, so a header a module includes compiles as Objective-C++ under manual reference counting
- `ModuleRules.cs` states a module setting `bEnableObjCAutomaticReferenceCounting` takes no shared precompiled header, as those compile without ARC
- Modules and packages compile against one libc++, Xcode's on macOS (`AppleToolChain.cs`) and the engine SDK's on Linux (`LinuxToolChain.cs`)
- Types crossing between a package and a module keep one layout, as both read that libc++
