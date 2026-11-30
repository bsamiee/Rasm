# [C_ABI]

Covers the C face a native package exports and the C# that ClangSharp generates and Rasm writes against it, from header to callback.

## [01]-[EXPORTS]

Face headers declare the package's version, status, opaque types, and entries, and the opening entry checks both versions before any other entry runs:

```c
#pragma once

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

#define RASM_RHINO_ABI UINT32_C(1)

typedef enum RasmRhinoStatus {
    RasmRhinoStatusDone,
    RasmRhinoStatusDeclined,
    RasmRhinoStatusMissing,
    RasmRhinoStatusInvalid,
    RasmRhinoStatusOutside,
    RasmRhinoStatusMismatched,
    RasmRhinoStatusUnsupported,
} RasmRhinoStatus;

typedef struct RasmRhinoSession RasmRhinoSession;

__attribute__((nothrow)) RasmRhinoStatus rasm_rhino_open(uint32_t abi, RasmRhinoSession* _Nullable* _Nonnull session);

#ifdef __cplusplus
}
#endif
```

`scripting.h` declares what every other face header of `rasm-rhino` includes it for. `RasmRhinoSession` stays incomplete in C, so C# holds a `RasmRhinoSession*` it passes to each entry and never reads, and the package's unit defines it as the owner of the package's pools. Exports are a link fact the header never states: the root tree links each Darwin shared library with `-exported_symbol,_rasm_*`, so `nm -gU` on the dylib lists `_rasm_*` entries alone, and visibility stays default, as ld64 keeps a hidden symbol hidden when an export list names it.

```cpp rhino
#include <cstdint>
#include <expected>
#include <memory>
#include <type_traits>
#include <stddef.h>
#include <stdint.h>

extern "C" {

#define RASM_RHINO_ABI UINT32_C(1)

typedef enum RasmRhinoStatus {
    RasmRhinoStatusDone,
    RasmRhinoStatusDeclined,
    RasmRhinoStatusMissing,
    RasmRhinoStatusInvalid,
    RasmRhinoStatusOutside,
    RasmRhinoStatusMismatched,
    RasmRhinoStatusUnsupported,
} RasmRhinoStatus;

typedef struct RasmRhinoSession RasmRhinoSession;

__attribute__((nothrow)) RasmRhinoStatus rasm_rhino_open(uint32_t abi, RasmRhinoSession* _Nullable* _Nonnull session);

}

struct RasmRhinoSession {};

namespace rasm::rhino {

enum class Refusal : std::underlying_type_t<RasmRhinoStatus> {
    Declined = RasmRhinoStatusDeclined,
    Missing = RasmRhinoStatusMissing,
    Invalid = RasmRhinoStatusInvalid,
    Outside = RasmRhinoStatusOutside,
    Mismatched = RasmRhinoStatusMismatched,
    Unsupported = RasmRhinoStatusUnsupported,
};

template <typename Value>
[[nodiscard]] auto status_of(const std::expected<Value, Refusal>& result, Value* _Nonnull out) noexcept -> RasmRhinoStatus;

[[nodiscard]] inline auto open_session(std::uint32_t abi) -> std::expected<RasmRhinoSession*, Refusal> {
    return abi == RASM_RHINO_ABI && RhinoSdkVersion() == RHINO_SDK_VERSION && RhinoSdkServiceRelease() >= RHINO_SDK_SERVICE_RELEASE
               ? std::expected<RasmRhinoSession*, Refusal>{std::make_unique<RasmRhinoSession>().release()}
               : std::unexpected{Refusal::Unsupported};
}

}

RasmRhinoStatus rasm_rhino_open(uint32_t abi, RasmRhinoSession* _Nullable* _Nonnull session) noexcept { return rasm::rhino::status_of(rasm::rhino::open_session(abi), session); }
```

Declarations inside `extern "C"` repeat `scripting.h`, which the package's `.mm` unit includes in their place, `Refusal` with `status_of` is the lowering `results.md` defines, and the definition states `noexcept` for the `nothrow` its declaration carries. Rhino loads a `.rhp` built with its exact SDK version and a service release at most its own, reading both through `RhinoPlugInSdkVersion` and `RhinoPlugInSdkServiceRelease` (`rhinoSdkPlugInDeclare.h`), and a dylib C# loads skips that check, so `open_session` compares `RHINO_SDK_VERSION` and `RHINO_SDK_SERVICE_RELEASE` against `RhinoSdkVersion()` and `RhinoSdkServiceRelease()` (`rhinoSdkUtilities.h`) beside the face version C# passes.
- `RASM_RHINO_ABI` increments with each change to a face declaration's meaning or layout, and C# passes its generated constant to `rasm_rhino_open`
- Every face header is the input of `GenerateNativeMethods`, which runs ClangSharpPInvokeGenerator 21.1.8.4 with `--language c --std c17 --additional -ffreestanding --additional --target=arm64-apple-macos`
- Generation takes `--config codegen=latest`, `--generate disable-runtime-marshalling`, `--generate macro-bindings`, and `--generate enum-member-type-name=false`, and the deprecated `-c generate-*`, `latest-codegen`, `--libraryPath`, and `--methodClassName` spellings stay out
- Output names `--namespace Rasm.Rhino --method-class-name NativeMethods --library-path rasm-rhino --with-access-specifier *=Internal`
- Entries become `[DllImport("rasm-rhino", CallingConvention = CallingConvention.Cdecl, ExactSpelling = true)]` over blittable types, `size_t` becomes `nuint`, and function pointers become `delegate* unmanaged[Cdecl]<...>`
- `--generate macro-bindings` turns `RASM_RHINO_ABI` into a C# constant typed by its value, and `enum-member-type-name=false` strips `RasmRhinoStatus` from `RasmRhinoStatusDone`, leaving `RasmRhinoStatus.Done`
- Single-file output carries no `[assembly: DisableRuntimeMarshalling]`, so the binding assembly declares it, and every import in that assembly passes blittable types
- C# declares no face entry, struct, enumeration, or constant by hand, as `NativeMethods.g.cs` holds each one the headers state

## [02]-[LAYOUT]

Face aggregates mirroring an SDK type assert size, alignment, trivial copying, and each field offset in the unit converting them, and cross through `std::bit_cast`:

```cpp rhino
#include <cstddef>
#include <type_traits>
#include <stdint.h>

extern "C" {

typedef struct RasmRhinoUuid {
    uint32_t data1;
    uint16_t data2;
    uint16_t data3;
    uint8_t data4[8];
} RasmRhinoUuid;

typedef struct RasmRhinoPoint {
    double x;
    double y;
    double z;
} RasmRhinoPoint;

typedef struct RasmRhinoXform {
    double m_xform[4][4];
} RasmRhinoXform;

}

namespace rasm::rhino {

template <typename Face, typename Sdk>
concept Mirrors = sizeof(Face) == sizeof(Sdk) && alignof(Face) == alignof(Sdk) && std::is_trivially_copyable_v<Face> && std::is_trivially_copyable_v<Sdk>;

static_assert(Mirrors<RasmRhinoUuid, ON_UUID> && offsetof(RasmRhinoUuid, data2) == offsetof(ON_UUID, Data2) && offsetof(RasmRhinoUuid, data3) == offsetof(ON_UUID, Data3)
              && offsetof(RasmRhinoUuid, data4) == offsetof(ON_UUID, Data4));
static_assert(Mirrors<RasmRhinoPoint, ON_3dPoint> && offsetof(RasmRhinoPoint, y) == offsetof(ON_3dPoint, y) && offsetof(RasmRhinoPoint, z) == offsetof(ON_3dPoint, z));
static_assert(Mirrors<RasmRhinoXform, ON_Xform> && offsetof(RasmRhinoXform, m_xform) == offsetof(ON_Xform, m_xform));

}
```

`ON_UUID` is `ON_UUID_struct` on macOS, where `rhinoSdkMacTypes.h` declares `GUID` as its alias, and `ON_3dPoint` and `ON_Xform` default their copies, so `std::bit_cast<ON_3dPoint>(point)` converts at each SDK call. `std::start_lifetime_as_array` is absent from both libraries, so a face array of aggregates converts element by element through `std::bit_cast`, never through a `reinterpret_cast` of its pointer.
- Field types follow the SDK field (`uint32_t` for `unsigned int`, `uint8_t` for `unsigned char`), so alignment matches as well as size
- Aggregates with a managed twin bind to it through `--exclude <Aggregate> --remap <Aggregate>=<Type>`, and C# passes RhinoCommon's value unconverted
- `Point3d` is `[StructLayout(LayoutKind.Sequential, Pack = 8, Size = 24)]` over `x`, `y`, `z`, `Transform` is `Size = 128` over `m_00` to `m_33` row by row as `ON_Xform::m_xform` stores them, and `Guid` holds `int`, `short`, `short`, and 8 bytes as `ON_UUID` does

## [03]-[STATUS]

C# maps each status onto the reason of the same name in one exhaustive switch, and `Done` alone yields the value:

```csharp
using System.Runtime.CompilerServices;

[assembly: DisableRuntimeMarshalling]

namespace Rasm.Rhino;

internal static class Sdk {
    public static Fin<T> Checked<T>(RasmRhinoStatus status, object subject, T value) =>
        status switch {
            RasmRhinoStatus.Done => value,
            RasmRhinoStatus.Declined => Fault.Of(RhinoReason.Declined, subject),
            RasmRhinoStatus.Missing => Fault.Of(RhinoReason.Missing, subject),
            RasmRhinoStatus.Invalid => Fault.Of(RhinoReason.Invalid, subject),
            RasmRhinoStatus.Outside => Fault.Of(RhinoReason.Outside, subject),
            RasmRhinoStatus.Mismatched => Fault.Of(RhinoReason.Mismatched, subject),
            RasmRhinoStatus.Unsupported => Fault.Of(RhinoReason.Unsupported, subject),
        };
}
```

`RasmRhinoStatus` comes from `NativeMethods.g.cs`, and `.config/.globalconfig` silences CS8524, as analyzers RASM3002 and RASM3004 refuse a catch-all arm for unnamed enum values. A caller reads the entry's out parameter after the call and passes it as `value`, so `Checked(status, location, added)` returns `added` on `Done` and a fault naming `location` otherwise.
- Statuses carry no text, and `Fault.Of` adds the subject C# holds, so `RhinoReason` states each message once
- Enumerations from C# can hold any underlying value, as clang omits `-fstrict-enums`, so entries decode each one and refuse `Invalid` past its cases
- Every C# call of an entry passes its status to `Checked`, which stands in for the `warn_unused_result` a face declaration cannot carry

## [04]-[HANDLES]

Engines cross as one handle type per kind, an index and a generation into a pool the session owns:

```c
#pragma once

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef enum RasmRhinoStatus {
    RasmRhinoStatusDone,
    RasmRhinoStatusDeclined,
    RasmRhinoStatusMissing,
    RasmRhinoStatusInvalid,
    RasmRhinoStatusOutside,
    RasmRhinoStatusMismatched,
    RasmRhinoStatusUnsupported,
} RasmRhinoStatus;

typedef struct RasmRhinoSession RasmRhinoSession;

typedef struct RasmRhinoPoint {
    double x;
    double y;
    double z;
} RasmRhinoPoint;

typedef struct RasmRhinoUserInterfaceObject {
    uint32_t index;
    uint32_t generation;
} RasmRhinoUserInterfaceObject;

typedef struct RasmRhinoKey {
    uint32_t key;
    uint32_t flags;
} RasmRhinoKey;

typedef enum RasmRhinoUserInterfaceObjectEventKind {
    RasmRhinoUserInterfaceObjectEventKindDragged,
    RasmRhinoUserInterfaceObjectEventKindKeyDown,
} RasmRhinoUserInterfaceObjectEventKind;

typedef union RasmRhinoUserInterfaceObjectInput {
    RasmRhinoPoint dragged;
    RasmRhinoKey key_down;
} RasmRhinoUserInterfaceObjectInput;

typedef struct RasmRhinoUserInterfaceObjectEvent {
    RasmRhinoUserInterfaceObjectEventKind kind;
    RasmRhinoUserInterfaceObjectInput input;
    RasmRhinoPoint* _Nonnull answer;
} RasmRhinoUserInterfaceObjectEvent;

typedef struct RasmRhinoUserInterfaceObjectCallbacks {
    RasmRhinoStatus (*_Nonnull on)(void* _Nonnull context, const RasmRhinoUserInterfaceObjectEvent* _Nonnull event);
    void (*_Nonnull released)(void* _Nonnull context);
    void* _Nonnull context;
} RasmRhinoUserInterfaceObjectCallbacks;

__attribute__((nothrow)) RasmRhinoStatus rasm_rhino_user_interface_object_add(
    RasmRhinoSession* _Nonnull session, RasmRhinoPoint location, RasmRhinoUserInterfaceObjectCallbacks callbacks, RasmRhinoUserInterfaceObject* _Nonnull object);

__attribute__((nothrow)) RasmRhinoStatus rasm_rhino_user_interface_object_remove(
    RasmRhinoSession* _Nonnull session, RasmRhinoUserInterfaceObject object);

#ifdef __cplusplus
}
#endif
```

`workspace.h` includes `scripting.h` for the status and session this block repeats, and its one handle type per engine kind keeps C# from passing a widget's handle where a user interface object's belongs. `rasm_rhino_user_interface_object_remove` answers `Missing` for a handle whose slot a later object took.
- Pools behind a face start each slot's generation at 1, so a zeroed handle (`default` in C#) answers `Missing` and never names a live engine
- Removal destroys the engine, and an engine Rhino deletes (a widget, a cage) frees its own slot from its destructor
- Documents cross as their runtime serial number, as `rhinoSdkDoc.h` states documents are deleted unexpectedly
- Document objects cross as their document's serial with their `RasmRhinoUuid`, never as a handle, as Rhino owns them
- SDK pointers C# holds (`Interop.RhinoObjectConstPointer`, `Interop.NativeNonConstPointer`) cross as `const void* _Nonnull` or `void* _Nonnull` valid for the call, and C# keeps the owning RhinoCommon object alive through `GC.KeepAlive` after it

## [05]-[CALLBACKS]

Engines call one `on` per event with a tagged event and an answer slot, and `released` once as the engine ends, from its destructor:

```cpp rhino
#include <bit>
#include <cstdint>
#include <optional>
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

typedef struct RasmRhinoPoint {
    double x;
    double y;
    double z;
} RasmRhinoPoint;

typedef struct RasmRhinoKey {
    uint32_t key;
    uint32_t flags;
} RasmRhinoKey;

typedef enum RasmRhinoUserInterfaceObjectEventKind {
    RasmRhinoUserInterfaceObjectEventKindDragged,
    RasmRhinoUserInterfaceObjectEventKindKeyDown,
} RasmRhinoUserInterfaceObjectEventKind;

typedef union RasmRhinoUserInterfaceObjectInput {
    RasmRhinoPoint dragged;
    RasmRhinoKey key_down;
} RasmRhinoUserInterfaceObjectInput;

typedef struct RasmRhinoUserInterfaceObjectEvent {
    RasmRhinoUserInterfaceObjectEventKind kind;
    RasmRhinoUserInterfaceObjectInput input;
    RasmRhinoPoint* _Nonnull answer;
} RasmRhinoUserInterfaceObjectEvent;

typedef struct RasmRhinoUserInterfaceObjectCallbacks {
    RasmRhinoStatus (*_Nonnull on)(void* _Nonnull context, const RasmRhinoUserInterfaceObjectEvent* _Nonnull event);
    void (*_Nonnull released)(void* _Nonnull context);
    void* _Nonnull context;
} RasmRhinoUserInterfaceObjectCallbacks;

}

namespace rasm::rhino {

struct Slot {
    std::uint32_t index;
    std::uint32_t generation;
};

class Grip;

class Grips {
public:
    [[nodiscard]] auto find(Slot slot) noexcept [[clang::lifetimebound]] -> std::optional<Grip&>;
};

class Grip final : public CRhinoGripUserInterfaceObject {
public:
    Grip(Grips& grips, Slot slot, const ON_3dPoint& location, RasmRhinoUserInterfaceObjectCallbacks callbacks)
        : CRhinoGripUserInterfaceObject{location}, grips_{grips}, slot_{slot}, callbacks_{callbacks} {}

    Grip(const Grip&) = delete("the session's pool and Rhino point at one grip");
    Grip(Grip&&) = delete("the session's pool and Rhino point at one grip");
    auto operator=(const Grip&) -> Grip& = delete("the session's pool and Rhino point at one grip");
    auto operator=(Grip&&) -> Grip& = delete("the session's pool and Rhino point at one grip");

    ~Grip() override { callbacks_.released(callbacks_.context); }

    void OnDrag(const ON_3dPoint& point, const CRhinoMouseEventArgs& mouse) override {
        if (dispatch(RasmRhinoUserInterfaceObjectEventKindDragged, {.dragged = std::bit_cast<RasmRhinoPoint>(point)}, point) == RasmRhinoStatusDeclined) {
            CRhinoGripUserInterfaceObject::OnDrag(point, mouse);
        }
    }

    bool OnKeyDown(unsigned int key, unsigned int flags) override {
        return dispatch(RasmRhinoUserInterfaceObjectEventKindKeyDown, {.key_down = {.key = key, .flags = flags}}, GripLocation()) == RasmRhinoStatusDone;
    }

private:
    auto dispatch(RasmRhinoUserInterfaceObjectEventKind kind, RasmRhinoUserInterfaceObjectInput input, const ON_3dPoint& location) -> RasmRhinoStatus {
        Grips& grips = grips_;
        const Slot slot = slot_;
        RasmRhinoPoint answer = std::bit_cast<RasmRhinoPoint>(location);
        const RasmRhinoUserInterfaceObjectEvent event{.kind = kind, .input = input, .answer = &answer};
        const RasmRhinoStatus status = callbacks_.on(callbacks_.context, &event);
        const auto grip = grips.find(slot);
        if (grip && status == RasmRhinoStatusDone) {
            grip->SetGripLocation(std::bit_cast<ON_3dPoint>(answer));
        }
        return grip ? status : RasmRhinoStatusMissing;
    }

    Grips& grips_;
    Slot slot_;
    RasmRhinoUserInterfaceObjectCallbacks callbacks_;
};

}
```

`Grips` stands for the session's pool, its `find` defined with the pool of `memory.md`. A handler can call back into the face and remove this grip, ending `this` inside `on`, so `dispatch` copies the pool reference and slot into locals first and acts through the grip the pool finds after the call, reporting `Missing` when it went. `OnDrag` keeps Rhino's default drag on `Declined`, and `OnKeyDown` reports the key used on `Done`, as `rhinoSdkUserInterfaceObject.h` states a key an object leaves unused carries on to the command line.

```csharp
using System.Runtime.CompilerServices;
using System.Runtime.InteropServices;
using Rhino.Geometry;

namespace Rasm.Rhino;

internal sealed record GripHandler(Func<RasmRhinoUserInterfaceObjectEvent, IO<Option<Point3d>>> Answer);

internal static unsafe class Grips {
    public static Fin<RasmRhinoUserInterfaceObject> Added(RasmRhinoSession* session, Point3d location, GripHandler handler) {
        GCHandle<GripHandler> handle = new(handler);
        RasmRhinoUserInterfaceObjectCallbacks callbacks = new() { on = &On, released = &Released, context = (void*)GCHandle<GripHandler>.ToIntPtr(handle) };
        RasmRhinoUserInterfaceObject added = default;
        RasmRhinoStatus status = NativeMethods.rasm_rhino_user_interface_object_add(session, location, callbacks, &added);
        return Sdk.Checked(status, location, added).MapFail(error => {
            handle.Dispose();
            return error;
        });
    }

    [UnmanagedCallersOnly(CallConvs = [typeof(CallConvCdecl)])]
    private static RasmRhinoStatus On(void* context, RasmRhinoUserInterfaceObjectEvent* @event) =>
        Session.Run(
            from handler in IO.lift(() => GCHandle<GripHandler>.FromIntPtr((nint)context).Target)
            from answer in handler.Answer(*@event)
            select answer.Match(
                Some: point => {
                    *@event->answer = point;
                    return RasmRhinoStatus.Done;
                },
                None: () => RasmRhinoStatus.Declined),
            RasmRhinoStatus.Declined);

    [UnmanagedCallersOnly(CallConvs = [typeof(CallConvCdecl)])]
    private static void Released(void* context) => Session.Run(IO.lift(() => GCHandle<GripHandler>.FromIntPtr((nint)context).Dispose()));
}
```

`RasmRhinoSession`, `RasmRhinoUserInterfaceObject`, `RasmRhinoUserInterfaceObjectCallbacks`, `RasmRhinoUserInterfaceObjectEvent`, and `NativeMethods` come from `NativeMethods.g.cs`, with `RasmRhinoPoint` remapped to `Point3d`. ClangSharp types each callback field `delegate* unmanaged[Cdecl]<...>`, and `&On` converts to that type alone where `CallConvs` names `CallConvCdecl`, as the default platform convention is another function pointer type in C#.
- Contexts are `GCHandle<T>` values, freed in `released` alone, and a registration refusing its status never took the context, so its caller disposes it
- `on` returns the face status, `Done` where the handler answered and `Declined` where it left the event to Rhino, and the engine reads `answer` after `Done` alone
- Each `[UnmanagedCallersOnly]` body is one `Session.Run`, which analyzer RASM2204 requires, as an exception leaving it aborts Rhino
- Managed delegates and `[UnmanagedFunctionPointer]` types stay out, as disabled runtime marshalling refuses them

## [06]-[SPANS_AND_TEXT]

Inputs of variable length cross as a pointer and a count from a C# span, and each element type becomes a `std::span` once, in its own `unsafe_buffer_usage` region:

```cpp rhino
#include <cstddef>
#include <cstdint>
#include <expected>
#include <memory>
#include <span>
#include <type_traits>
#include <utility>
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

typedef struct RasmRhinoEdgeSlide {
    double tolerance;
    double amount;
    double smoothness;
} RasmRhinoEdgeSlide;

__attribute__((nothrow)) RasmRhinoStatus rasm_rhino_mesh_slide(
    const void* _Nonnull mesh, const int32_t* _Nullable edges, size_t count, RasmRhinoEdgeSlide slide, void* _Nullable* _Nonnull output);

}

namespace rasm::rhino {

enum class Refusal : std::underlying_type_t<RasmRhinoStatus> {
    Declined = RasmRhinoStatusDeclined,
    Missing = RasmRhinoStatusMissing,
    Invalid = RasmRhinoStatusInvalid,
    Outside = RasmRhinoStatusOutside,
    Mismatched = RasmRhinoStatusMismatched,
    Unsupported = RasmRhinoStatusUnsupported,
};

template <typename Value>
[[nodiscard]] auto status_of(const std::expected<Value, Refusal>& result, Value* _Nonnull out) noexcept -> RasmRhinoStatus;

#pragma clang unsafe_buffer_usage begin
[[nodiscard]] inline auto edges_of(const std::int32_t* _Nullable edges, std::size_t count) noexcept -> std::span<const std::int32_t> { return {edges, count}; }
#pragma clang unsafe_buffer_usage end

[[nodiscard]] inline auto slide_edges(const ON_Mesh& mesh, std::span<const std::int32_t> edges, RasmRhinoEdgeSlide slide) -> std::expected<void*, Refusal> {
    if (edges.empty() || !std::in_range<int>(edges.size())) {
        return std::unexpected{Refusal::Outside};
    }
    ON_SimpleArray<int> indices{edges.size()};
    indices.Append(static_cast<int>(edges.size()), edges.data());
    RhinoMeshEdgeSlider slider{mesh, indices, slide.tolerance};
    auto moved = std::make_unique<ON_Mesh>();
    return slider.SlideAbsolute(*moved, slide.amount, slide.smoothness) ? std::expected<void*, Refusal>{moved.release()} : std::unexpected{Refusal::Declined};
}

}

RasmRhinoStatus rasm_rhino_mesh_slide(const void* _Nonnull mesh, const int32_t* _Nullable edges, size_t count, RasmRhinoEdgeSlide slide, void* _Nullable* _Nonnull output) noexcept {
    const ON_Mesh* const source = ON_Mesh::Cast(static_cast<const ON_Geometry*>(mesh));
    return rasm::rhino::status_of(
        source == nullptr ? std::expected<void*, rasm::rhino::Refusal>{std::unexpected{rasm::rhino::Refusal::Mismatched}} : rasm::rhino::slide_edges(*source, rasm::rhino::edges_of(edges, count), slide),
        output);
}
```

`mesh` is the `const ON_Geometry*` RhinoCommon's `Interop.NativeGeometryConstPointer` returns, and `output` receives a heap `ON_Mesh` that `Interop.CreateFromNativePointer` adopts as a `Mesh`. C# passes `edges` from a `fixed` span with `(nuint)span.Length` and `slide.tolerance` from the document's `ModelAbsoluteTolerance`, and `RhinoMeshEdgeSlider` takes its edges as an `ON_SimpleArray<int>`, filled once from the span.
- Regions span one element type each, so a pointer of another type the face later receives stays under `-Wunsafe-buffer-usage` until its own region is written
- Null pointers with a zero count are an empty span, and an operation needing an element refuses `Outside` on one
- Outputs of variable length fill a RhinoCommon `InteropWrappers` container the caller owns and disposes, passed as `void* _Nonnull` (`SimpleArrayPoint3d` wraps an `ON_3dPointArray`, `SimpleArrayInt` an `ON_SimpleArray<int>`)
- Failure text never crosses, and Rhino text crosses as the `ON_wString` a `StringWrapper` owns (`NonConstPointer`)
- RhinoCommon converts between C# UTF-16 and the macOS UTF-32 `wchar_t`, so native code reads and writes text through `ON_wString` members
- `char`, `char16_t`, and `wchar_t` buffers stay off the face, as `wchar_t` is 4 bytes on macOS and 2 on Windows and ClangSharp maps each `char` by `--config types`

## [07]-[THREADS]

Face entries run on their caller's thread and take no lock, and the managed side picks the thread:
- C# calls `rasm-rhino` entries on Rhino's main thread through `Session`, where analyzer RASM2003 keeps every `RhinoDoc` read, so face code calls no `RhinoIsMainThread()` test
- Callbacks run where Rhino raises their event, its main thread for user interface objects and widgets, and a handler can enter the face again
- Sessions hold their pools without a lock, as every entry and callback reaching one runs on Rhino's main thread
- `rasm-tensors` entries encode on the command buffer their caller passes and keep no queue or buffer past their return, so the caller's thread owns each encode
