# [CPP_SDK]

Covers C++ and Objective-C++ against the Rhino C++ SDK, each fact read from an SDK header or McNeel's build settings. Use `cpp:build` for CMake, toolchains, and checks.

## [01]-[BUILD]

Rhino units compile with the settings McNeel's `XCConfig` files of `rhino_sdk_cpp` give plug-ins, and one SDK tag exists per Rhino build:
- Rhino loads `/usr/lib/libc++.1.dylib` and SDK headers pass `std::shared_ptr` and `std::vector`, so units build with Apple clang against that library, never a private one
- RhinoCommon publishes release candidates no SDK tag matches, so a project compiling both pins one build both publish, its oldest supported Rhino
- SDK tags spell the last version field in five digits (`v9.0.26300.09401`), where NuGet drops leading zeros (`9.0.26300.9401`)
- `Base.xcconfig` compiles every source as Objective-C++ under ARC with `-fno-operator-names`, so every Rhino unit is a `.mm` file
- `-fno-operator-names` keeps `or` from being a reserved word, so code spells `&&`, `||`, and `!`
- Units precompile `rhinoSdkStdafxPreamble.h`, `rhinoSdk.h`, `RhRdkHeaders.h`, and `rhinoSdkChecks.h` in `README.md`'s order, and `RhRdkHeaders.h` brings `<Metal/Metal.h>`
- Targets with `DISABLE_PRECOMPILE_HEADERS` on, header set verification targets among them, take the headers as `-include` options
- McNeel's `README.md` sample force-includes the headers, as `target_precompile_headers` conflicts with its `-x objective-c++` under the Xcode generator
- `rhinoSdkStdafxPreamble.h` stops a build with `#error` where an MFC header precedes it
- Defines come from `GCC_PREPROCESSOR_DEFINITIONS` of `Debug.xcconfig` or `Release.xcconfig`, `Debug` adding `_DEBUG=1` and `ON__DEBUG` and `Release` adding `NDEBUG=1`
- `RHINO_SDK_VERSION` and `RHINO_SDK_SERVICE_RELEASE` exist after `#define RHINO__SDK__VERSION__DEFINITION__`, `#include "rhinoSdkVersion.h"`, and `#undef RHINO__SDK__VERSION__DEFINITION__`, the form `rhinoSdkPlugInDeclare.h` writes
- Running values of both come from `RhinoSdkVersion()` and `RhinoSdkServiceRelease()` of `rhinoSdkUtilities.h`, which `RhCore.tbd` exports
- Rhino loads a `.rhp` built against its exact SDK version and a service release at most its own, reading both from the exports `RHINO_PLUG_IN_DECLARE` writes
- Libraries a managed plug-in loads skip that check, so their opening entry repeats it
- `lib/` holds `.tbd` stubs of `RhCore`, `OpenNURBS`, and `RhMaterialEditor` stating `arm64-macos`, exports, and `@rpath` install names
- Rhino loads the frameworks at run time, so a member no stub exports fails the link, and a library links each framework whose types it names
- `RHINO_SDK_CLASS`, `RHINO_SDK_DATA`, and `RHINO_SDK_FUNCTION` expand to `visibility("default")` on macOS, and a class the headers only forward-declare stays out of reach
- Exports a stub lists and no header declares (`RhUseDimensionLayer`, `ToMetalFloatFormat`) stay out, as no declaration states their contract

## [02]-[DIALECT]

Rhino code follows its SDK's names and dispatch:
- SDK types (`ON_3dPoint`, `ON_wString`, `ON_SimpleArray`) stay at SDK calls, and a C interface takes aggregates of their layout
- SDK objects downcast through openNURBS `Cast` (`ON_NurbsCurve::Cast`), its null result entering as `std::optional<T&>` at the call
- Overrides keep the SDK's member names and mark each `override`, and call the base first where Rhino keeps its own handling (`OnDrag` calls `SetGripLocation`)
- Classes behind MFC guards stay out, and compute runs on the Metal device, as `CRhinoComputeShader` does nothing on a Mac
- Wheel and trackpad events stay off until `SetReceivesMouseWheelEvents` and `SetReceivesTrackpadScrollEvents` turn them on
- `rhinoSdkApp.h` marks `ActiveDoc()` for removal, so code reads the document its command, object, or caller names
- Modeless panels read `CRhinoDoc::ModelessUserInterfaceDocSerialNumber()` (0 for none), again on each `event_type_modeless_ui_doc_changed`
- `CRhinoHistory` keeps a command's inputs by value id, each `Set*Value` replacing the last, and `ReplayHistory` remakes an object from them, so it holds no event log
- Dimension layers come from the declared `CRhinoDocProperties::UseDimensionLayer` and `DimensionLayerId`
- Hash adapters, interpolation, and closures the SDK declares serve their types (`ON_UuidHasher` for `ON_UUID` keys)

## [03]-[TYPES]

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

`ON_SimpleArray` and `ON_ClassArray` declare `begin` and `end`, so each is a contiguous sized range: `ON_Polyline`, an `ON_3dPointArray` over `ON_SimpleArray<ON_3dPoint>`, converts to `std::span<const ON_3dPoint>` at the call, and no pointer and count or `unsafe_buffer_usage` region stands between. `ON_Plane::DistanceTo` is signed along the plane's z axis.
- `ON_SimpleArray` relocates elements through `onrealloc`, copies them through `memcpy`, and zeroes each `AppendNew` element, so it holds trivially copyable elements alone
- `ON_ClassArray` constructs, assigns, and destroys its elements yet relocates them as bytes through `onrealloc`
- Elements pointing into themselves sit in an `ON_ObjectArray`, which calls `MemoryRelocate` on each `ON_Object` after a move
- `ON_wString` holds `wchar_t` text, UTF-32 on macOS, and `opennurbs_string.h` states some macOS SDK functions return UTF-16 in 4-byte units
- UTF-8 enters an `ON_wString` through its `const char*` constructor and leaves through `ON_String(const ON_wString&)`
- `CRhinoDisplayPipeline::DrawDot` reads NUL-terminated text, so a formatted label takes storage one element longer than the text

## [04]-[OWNERSHIP]

SDK signatures and remarks state each transfer, and plug-in code moves ownership where a declaration's remark states it:

```cpp rhino
#include <cstdint>
#include <expected>
#include <functional>
#include <memory>

namespace native {

enum class Error : std::uint8_t {
    Declined,
};

class UndoRecord {
public:
    UndoRecord(CRhinoDoc& document, const ON_wString& action)
        : document_{document}, serial_{document.BeginUndoRecordEx(action.Array())} {}

    UndoRecord(const UndoRecord&) = delete("an undo record ends in the scope that began it");
    UndoRecord(UndoRecord&&) = delete("an undo record ends in the scope that began it");
    auto operator=(const UndoRecord&) -> UndoRecord& = delete("an undo record ends in the scope that began it");
    auto operator=(UndoRecord&&) -> UndoRecord& = delete("an undo record ends in the scope that began it");

    ~UndoRecord() { document_.EndUndoRecord(serial_); }

private:
    CRhinoDoc& document_;
    unsigned int serial_;
};

inline auto add_curve(CRhinoDoc& document, std::unique_ptr<ON_Curve> curve) -> std::expected<std::reference_wrapper<const CRhinoCurveObject>, Error> {
    const UndoRecord record{document, L"Curve"};
    auto object = std::make_unique<CRhinoCurveObject>();
    object->SetCurve(curve.release());
    if (!document.AddObject(object.get())) {
        return std::unexpected{Error::Declined};
    }
    return std::cref(*object.release());
}

}
```

`~CRhinoCurveObject()` deletes the curve `SetCurve(ON_Curve*)` takes, so `curve.release()` is its transfer, and `AddObject` takes an object created by `new`, so `object` releases once the document owns it:
- Pointer overloads adopt and reference overloads copy: `SetCurve(const ON_Curve&)` copies its argument
- `AddCurveObject` and its siblings add a copy of geometry their caller keeps and deletes
- `Duplicate()` of an `ON_Object` descendant returns a heap deep copy its caller owns, and functions returning `ON_Curve*` or `ON_NurbsCurve*` (`RhinoMakeRadiusSpline`) a heap curve
- Functions writing a heap object through their last parameter (`RhinoSwapMeshEdge`) take `std::out_ptr`
- `BeginUndoRecordEx` returns 0 while a record is open or undo is off, so a nested owner ends nothing and the outer record holds every edit
- `RhRdkFindRenderSession` answers null for an id no render session holds, and `RhRdkPlugIn.h` has callers keep the id in place of its pointer
- Documents end user interface objects as they close, `RemoveUserInterfaceObject` ends one, and a callback inside an override can call either
- `CRhinoDoc::AddUserInterfaceObject` files objects under a group id that `RemoveUserInterfaceObjects` removes by
- Overrides reach state outside Rhino through a `std::weak_ptr` and touch `this` after a callback only once a lookup finds the object
- Lookups lend: `CRhinoObject::FromRuntimeSerialNumber` and `FromId` return a `const CRhinoObject*` its document owns, held for the call that looked it up
- Documents and objects kept past a call are runtime serials, as `rhinoSdkDoc.h` states documents can be deleted unexpectedly, and `NullRuntimeSerialNumber` names none
- Serials of documents, views, viewports, and objects share `unsigned int`, so a tagged type per kind keeps a swapped call from compiling
- `FromRuntimeSerialNumber` finds deleted objects and `FromId` misses them, so a lookup by serial tests `IsDeleted()`
- Shared SDK state arrives as `std::shared_ptr` (`GetMeshes` returns `std::vector<std::shared_ptr<const ON_Mesh>>`), copied where kept
- Display attributes save through `CDisplayPipelineAttributes`'s copy constructor and restore through its `operator=`, as `PopDisplayAttrs` is protected

## [05]-[METAL]

`rhinoSdkDisplayPipeline.h` declares `GetMetalDevice()`, `GetMetalCommandQueue()`, and `GetMetalRenderCommandEncoder()` as protocol types under `__OBJC__` and `void*` elsewhere, so a `.mm` unit sees the protocol type:
- Each returns a +0 object, nil where its pipeline draws on another technology, and an encoder exists inside a conduit callback alone
- `endEncoding` is never called on Rhino's encoder
- Strong fields of a C++ type retain each object while they hold it

Passes reach a frame through one of these routes:

| [INDEX] | [ROUTE]                                           | [FITS]                                     | [COST]                               |
| :-----: | :------------------------------------------------ | :----------------------------------------- | :----------------------------------- |
|  [01]   | Draws on `GetMetalRenderCommandEncoder()`         | Geometry inside Rhino's own pass           | Formats and samples no header states |
|  [02]   | Own pass on Rhino's device, drawn by `DrawBitmap` | Frame-sized image composited over the view | Copy and upload per frame            |
|  [03]   | `CRhinoDisplayPipeline` draw members              | Geometry the SDK draws itself              | No shader of its own                 |

- `DrawBitmap` takes `const void*` pixels, a `PixelFormat`, and a `CRhinoCacheHandle` that keeps the uploaded bitmap between calls
- `CRhinoCacheHandle` holds `std::shared_ptr` members and defaults its copy, so a copied handle shares its cache, and a caller keeps one per drawn image

## [06]-[THREADS]

Rhino states where plug-in code changes a document:
- Event watcher overrides record what happened and change no document, as `rhinoSdkEventWatcher.h` names `CRhinoIsIdle::Notify` the only place a document change is safe
- User interface object handlers change a document through `RunCommand`, which runs `OnRunCommand` inside a command
- Worker threads read values copied out of SDK objects (point arrays, serials), never a `CRhino` pointer
- `ON_RTree` forbids a change while a `Search` runs (`opennurbs_rtree.h`), so one thread owns an index
- Managed code reaches Rhino's main thread through `RhinoApp.InvokeOnUiThread` or inside a Rhino callback
- Callbacks run where Rhino raises their event, its main thread for user interface objects and widgets
- Watchers registered for headless documents or a headless application can run on another thread, as `rhinoSdkEventWatcher.h` states
- Renderers call `IRhRdkRenderSession` from their own thread, as `IRhRdkRenderWindow.h` states

## [07]-[INTEROP]

RhinoCommon's value types take the layout of openNURBS, so a C interface aggregate of that layout passes between C# and an SDK call:

```cpp rhino
#include <bit>
#include <optional>

extern "C" {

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

static_assert(sizeof(NativePoint) == sizeof(ON_3dPoint) && sizeof(NativeVector) == sizeof(ON_3dVector) && sizeof(NativePlane) == sizeof(ON_Plane));

inline auto plane_of(const NativePlane& plane) -> std::optional<ON_Plane> {
    ON_Plane converted;
    converted.origin = std::bit_cast<ON_3dPoint>(plane.origin);
    converted.xaxis = std::bit_cast<ON_3dVector>(plane.xaxis);
    converted.yaxis = std::bit_cast<ON_3dVector>(plane.yaxis);
    converted.zaxis = std::bit_cast<ON_3dVector>(plane.zaxis);
    return converted.UpdateEquation() && converted.IsValid() ? std::optional{converted} : std::nullopt;
}

}
```

`ON_UUID`, `ON_3dPoint`, `ON_3dVector`, and `ON_Xform` default their copies and destructor, so `std::bit_cast` converts each, and asserts of size, alignment, and each field offset stand beside their aggregates. `ON_Plane` declares its destructor and has no trivial copy, so `plane_of` copies its fields. RhinoCommon's `Plane` names its origin and axes in 96 of its 128 bytes and C# sends the other 32 as padding, so `UpdateEquation` recomputes the equation, and a degenerate frame fails `IsValid` before any SDK call reads it.
- `Point3d` is `[StructLayout(LayoutKind.Sequential, Pack = 8, Size = 24)]` over `m_x`, `m_y`, `m_z`, and `Transform` is `Size = 128` over `m_00` to `m_33` row by row
- `Guid` holds `int`, `short`, `short`, and 8 bytes as `ON_UUID` does, which `rhinoSdkMacTypes.h` aliases as `GUID`
- Fields the SDK states as `float` (`ON_2fPoint`, a grip's radius) stay `float`
- C# lends SDK objects from `Interop.NativeGeometryConstPointer`, `Interop.RhinoObjectConstPointer`, and `Interop.NativeNonConstPointer`, and keeps their RhinoCommon owner alive through `GC.KeepAlive`
- `Interop.CreateFromNativePointer` adopts a heap geometry object, and the library keeps no pointer to it
- Outputs of variable length fill an `InteropWrappers` container its C# caller owns and disposes, passed as `void*` (`SimpleArrayPoint3d` wraps an `ON_3dPointArray`, `SimpleArrayInt` an `ON_SimpleArray<int>`)
- Rhino text crosses as the `ON_wString` a `StringWrapper` owns (`NonConstPointer`), which RhinoCommon fills from C# UTF-16 as the UTF-32 `wchar_t` of macOS
