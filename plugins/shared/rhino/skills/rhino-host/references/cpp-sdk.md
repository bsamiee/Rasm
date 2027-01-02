# [CPP_SDK]

Covers C++ and Objective-C++ against the Rhino C++ SDK. Use `cpp:cpp-build` for CMake, toolchains, and checks.

## [01]-[BUILD]

Rhino units compile with the settings `Base.xcconfig`, `Debug.xcconfig`, and `Release.xcconfig` of `rhino_sdk_cpp` give plug-ins:
- Units are `.mm` files linking the system libc++, as SDK headers pass `std::shared_ptr` and `std::vector` across its boundary
- `-fno-operator-names` applies to every unit, which spells `&&`, `||`, and `!`
- Defines come from `GCC_PREPROCESSOR_DEFINITIONS`, where `Debug` adds `_DEBUG=1` and `ON__DEBUG` and `Release` adds `NDEBUG=1`
- `rhinoSdkStdafxPreamble.h`, `rhinoSdk.h`, `RhRdkHeaders.h`, and `rhinoSdkChecks.h` precede every other include in that order, precompiled
- Targets with `DISABLE_PRECOMPILE_HEADERS` on, header set verification targets among them, take the headers as `-include` options
- SDK tags spell the last version field in five digits (`v9.0.26300.09401`), where NuGet drops leading zeros (`9.0.26300.9401`)
- Compile managed code against the host's build or an older one. nuget.org holds no dailies, and a daily's installer holds its assemblies
- Libraries link the `.tbd` stub in `lib/` of each framework with types they name, and a member no stub exports fails the link

Rhino loads a `.rhp` built against its exact SDK version and a service release at most its own:
- `RHINO_PLUG_IN_DECLARE` exports both values, and `rhinoSdkPlugInDeclare.h` defines them as `RHINO_SDK_VERSION` and `RHINO_SDK_SERVICE_RELEASE`
- `RhinoSdkVersion()` and `RhinoSdkServiceRelease()` of `rhinoSdkUtilities.h` return the running values
- Libraries a managed plug-in loads skip the check, and their first entry compares both pairs

## [02]-[DIALECT]

Rhino code follows its SDK's names and dispatch:
- SDK types (`ON_3dPoint`, `ON_wString`, `ON_SimpleArray`) stay at SDK calls, and a C interface takes aggregates of their layout
- SDK objects downcast through `Cast` (`ON_NurbsCurve::Cast`), its null result becoming a `std::optional<T&>` at the call
- Overrides call their base first where Rhino keeps its own handling (`OnDrag` calls `SetGripLocation`)
- Compute runs on the pipeline's Metal device, as `CRhinoComputeShader` does nothing on macOS
- Wheel and trackpad events start at `SetReceivesMouseWheelEvents(true)` and `SetReceivesTrackpadScrollEvents(true)`
- Code reads the document its command, object, or caller names, as `rhinoSdkApp.h` marks `ActiveDoc()` for removal
- Modeless panels read `CRhinoDoc::ModelessUserInterfaceDocSerialNumber()` (0 for none), again on each `event_type_modeless_ui_doc_changed`
- `CRhinoHistory` keeps a command's inputs by value id, each `Set*Value` replacing the last, and `ReplayHistory` remakes an object from them
- `ON_UuidHasher` hashes `ON_UUID` keys of a standard container
- `CRhinoGumballFrame::StatusValue` returns an axis scale's grip distance and a planar scale's center travel, so `GetXform` states the scale
- `RhinoMeshEdgeSlider` and `RhinoSubDEdgeSlider` build their slide axes on the first `Slide`, and `ClosestPickPoint` finds none before it
- Edge slides, curve closest points, and intersections need RhCore's `TL_Begin`, which `MRhinoApp::Initialize` runs, or return unset points
- `RhinoFormatNumber` reads plug-in command settings and needs the running application
- `ON_TextContent::FormatLength` formats a length from a dimension style in any process, with a space where `RhinoFormatNumber` writes a hyphen

## [03]-[TYPES]

openNURBS `ON_` types hold geometry and values, `CRhino` classes hold the running application, and openNURBS arrays are contiguous ranges:

```cpp rhino
#include <algorithm>
#include <functional>
#include <optional>
#include <ranges>
#include <span>

namespace native {

inline constexpr auto rise_of = [](std::span<const ON_3dPoint> points, const ON_Plane& plane) -> std::optional<double> {
    return points.empty() ? std::nullopt : std::optional{std::ranges::max(points | std::views::transform(std::bind_front(&ON_Plane::DistanceTo, &plane)))};
};

}
```

- `ON_Polyline`, `ON_3dPointArray`, and `ON_SimpleArray<ON_3dPoint>` convert to `std::span<const ON_3dPoint>` at the call
- `ON_Plane::DistanceTo` returns a signed distance along the plane's z axis
- `ON_SimpleArray` relocates and copies elements as bytes and zeroes each `AppendNew` element, for trivially copyable types
- `ON_ClassArray` constructs, assigns, and destroys its elements, and relocates them as bytes
- `ON_ObjectArray` calls `MemoryRelocate` on each `ON_Object` after a move, for elements pointing into themselves
- `ON_wString` holds `wchar_t` text, UTF-32 on macOS, and some macOS SDK functions return UTF-16 in 4-byte units (`opennurbs_string.h`)
- UTF-8 enters an `ON_wString` through its `const char*` constructor and leaves through `ON_String(const ON_wString&)`

## [04]-[OWNERSHIP]

Declaration remarks state each transfer, and `std::unique_ptr` holds ownership until the call that takes it:

```cpp rhino
#include <memory>
#include <optional>
#include <utility>

namespace native {

inline auto undo_record(CRhinoDoc& document, const ON_wString& action) {
    auto end = [serial = document.BeginUndoRecordEx(action)](CRhinoDoc* open) { open->EndUndoRecord(serial); };
    return std::unique_ptr<CRhinoDoc, decltype(end)>{&document, std::move(end)};
}

inline auto add_curve(CRhinoDoc& document, std::unique_ptr<ON_Curve> curve) -> std::optional<const CRhinoCurveObject&> {
    const auto record = undo_record(document, L"Curve");
    auto object = std::make_unique<CRhinoCurveObject>();
    object->SetCurve(curve.release());
    return document.AddObject(object.get()) ? std::optional<const CRhinoCurveObject&>{*object.release()} : std::nullopt;
}

}
```

Transfers and lifetimes follow each signature:
- `SetCurve(ON_Curve*)` adopts its argument, `SetCurve(const ON_Curve&)` copies it, and `AddObject` adopts an object when it returns true
- `AddCurveObject` and its siblings add a copy of geometry their caller keeps
- Callers own successful `Duplicate()` and `RhinoMakeRadiusSpline` results. `ON_Curve::NurbsCurve` reuses a supplied output object
- `ON_PolyCurve::SegmentCurve` lends its `ON_Curve*`. `HarvestSegment` transfers ownership to the caller
- Functions writing a heap object through their last parameter (`RhinoSwapMeshEdge`) take `std::out_ptr`
- `BeginUndoRecordEx` returns 0 while a record is open or undo is off, and the outer record then holds every edit
- `CullUndoRecords(int, size_t)` returns 0 whatever it removes, so the culled count is `UndoRecordCount()` before less after
- Processes loading the SDK without the Rhino application never load RDK. `RhRdkIsAvailable()` returns false, and an untested RDK call crashes
- `CRhinoObject::FromRuntimeSerialNumber` and `FromId` lend a `const CRhinoObject*` its document owns, held for the call that looked it up
- `FromRuntimeSerialNumber` finds deleted objects and `FromId` misses them, so a lookup by serial tests `IsDeleted()`
- Documents and objects kept past a call are runtime serials, with `NullRuntimeSerialNumber` for none
- Serials of documents, views, viewports, and objects share `unsigned int`, so each kind takes its own enumeration over that type
- Render sessions are kept by id, and `RhRdkFindRenderSession` returns a pointer held for one call, or null for an id it no longer finds
- Shared SDK state arrives as `std::shared_ptr` (`GetMeshes` returns `std::vector<std::shared_ptr<const ON_Mesh>>`), copied where kept
- `CRhinoDoc::AddUserInterfaceObject` files objects under a group id that `RemoveUserInterfaceObjects` removes by
- Documents end user interface objects as they close, and a callback inside an override can end its own object through `RemoveUserInterfaceObject`
- Overrides reach state outside Rhino through a `std::weak_ptr`, and touch `this` after a callback once a lookup finds the object
- Display attributes save through the `CDisplayPipelineAttributes` copy constructor and restore through its `operator=`

## [05]-[METAL]

`RhinoSdkDisplayPipeline.h` declares `GetMetalDevice()`, `GetMetalCommandQueue()`, and `GetMetalRenderCommandEncoder()` as Metal protocol types in a `.mm` unit:
- Each returns a +0 object, nil where its pipeline draws on another technology, and strong fields of a C++ type retain it
- Encoders exist inside a conduit callback, and Rhino calls `endEncoding` itself

Passes reach a frame through one of these routes:

| [INDEX] | [ROUTE]                                           | [FITS]                                     | [COST]                               |
| :-----: | :------------------------------------------------ | :----------------------------------------- | :----------------------------------- |
|  [01]   | Draws on `GetMetalRenderCommandEncoder()`         | Geometry inside Rhino's own pass           | Formats and samples no header states |
|  [02]   | Own pass on Rhino's device, drawn by `DrawBitmap` | Frame-sized image composited over the view | Copy and upload per frame            |
|  [03]   | `CRhinoDisplayPipeline` draw members              | Geometry the SDK draws itself              | No shader of its own                 |

- `DrawBitmap` of the `CRhinoDisplayEngine` that `Engine()` returns takes raw pixels, a `PixelFormat`, and a `CRhinoCacheHandle`
- `CRhinoCacheHandle` keeps one uploaded bitmap between calls and its copies share that cache, so a caller keeps one per drawn image

## [06]-[THREADS]

Rhino states where plug-in code changes a document:
- Event watcher overrides record what happened, and `CRhinoIsIdle::Notify` changes the document
- User interface object handlers change a document through `RunCommand`, which runs `OnRunCommand` inside a command
- Worker threads read values copied out of SDK objects (point arrays, serials)
- One thread owns an `ON_RTree`, and changes follow the `Search` that collected their ids
- Managed code reaches the main thread through `RhinoApp.InvokeOnUiThread`, and a Rhino callback is on it only where `RhinoApp.IsOnMainThread` holds
- Rhino calls user interface objects and widgets on its main thread
- Rhino for Mac writes a saved document on a background queue while its main thread waits, and asks plug-ins for their document data there
- Watchers registered for headless documents or a headless application can run on another thread
- Rhino walks its watchers without a lock. Registering is safe inside an event, and unregistering frees an entry another thread can be reading
- Keep an event watcher registered and allocated for the life of the process, and switch it with `Enable`
- RhinoCommon's object and attribute event arguments keep raw pointers. Take the serial number while the event is raised
- Renderers call `IRhRdkRenderSession` from their own thread, except `SdkRender()`, whose stack object an asynchronous render outlives

## [07]-[INTEROP]

RhinoCommon's value types take the layout of openNURBS, so a C interface aggregate of that layout passes between C# and an SDK call:

```cpp rhino
#include <bit>
#include <optional>

extern "C" {

typedef struct NativeTriple {
    double x;
    double y;
    double z;
} NativeTriple;

typedef struct NativePlane {
    NativeTriple origin;
    NativeTriple xaxis;
    NativeTriple yaxis;
    NativeTriple zaxis;
    double equation[4];
} NativePlane;
}

namespace native {

static_assert(sizeof(NativeTriple) == sizeof(ON_3dPoint) && sizeof(NativePlane) == sizeof(ON_Plane));

inline auto plane_of(const NativePlane& plane) -> std::optional<ON_Plane> {
    const ON_Plane converted{std::bit_cast<ON_3dPoint>(plane.origin), std::bit_cast<ON_3dVector>(plane.xaxis), std::bit_cast<ON_3dVector>(plane.yaxis)};
    return converted.IsValid() ? std::optional{converted} : std::nullopt;
}

}
```

`ON_Plane` computes its z axis and equation from both axes, as C# sends the equation's 32 bytes as padding, and a degenerate frame fails `IsValid`:
- `std::bit_cast` converts `ON_UUID`, `ON_3dPoint`, `ON_3dVector`, and `ON_Xform`, which are trivially copyable
- `Point3d` holds `m_x`, `m_y`, and `m_z`, and `Transform` holds `m_00` to `m_33` row by row
- `Guid` holds `int`, `short`, `short`, and 8 bytes as `ON_UUID` does, which `rhinoSdkMacTypes.h` aliases as `GUID`
- Fields the SDK states as `float` (`ON_2fPoint`, a grip's radius) stay `float`
- `Interop.NativeGeometryConstPointer` and `RhinoObjectConstPointer` lend SDK objects, with `GC.KeepAlive` on their owner after the call
- `Interop.CreateFromNativePointer` adopts a heap geometry object
- Outputs of variable length fill an `InteropWrappers` container its C# caller disposes (`SimpleArrayPoint3d` wraps an `ON_3dPointArray`)
- Rhino text crosses as the `ON_wString` a `StringWrapper` owns, which RhinoCommon converts between UTF-16 and UTF-32 on macOS
