# [C_ABI]

Covers the C face a native library exports to a managed host and the C# ClangSharp generates from it, from header to callback.

## [01]-[FACE]

Face headers are plain C that ClangSharp's C17 parse and the library's Objective-C++ units both read, and one face header declares what every other face header includes it for:

```c
#pragma once

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

#define NATIVE_ABI UINT32_C(1)

typedef struct NativeUuid {
    uint32_t data1;
    uint16_t data2;
    uint16_t data3;
    uint8_t data4[8];
} NativeUuid;

typedef enum NativeStatus {
    NativeStatusDone,
    NativeStatusDeclined,
    NativeStatusMissing,
    NativeStatusInvalid,
    NativeStatusOutside,
    NativeStatusMismatched,
    NativeStatusUnsupported,
} NativeStatus;

typedef struct NativeSession NativeSession;

__attribute__((nothrow)) NativeStatus native_open(uint32_t abi, NativeUuid product, NativeSession* _Nullable* _Nonnull session);

__attribute__((nothrow)) void native_close(NativeSession* _Nonnull session);

#ifdef __cplusplus
}
#endif
```

`NativeSession` stays incomplete in C, so C# holds a `NativeSession*` it passes to each entry and never reads, and the library's internal session header defines it as the owner of every engine pool. `product` is the calling plug-in's id, from which the session derives the class identities it registers, so each product's copy of the library claims classes of its own.
- Exports are a link fact the header never states, so `nm -gU` lists `_native_*` entries alone
- Visibility stays default, as an `ld` export list keeps the global symbols it names and exports no symbol compiled hidden
- `NATIVE_ABI` increments with each change to a face declaration's meaning or layout, and C# passes its generated constant to `native_open`
- Entries decode each enumeration C# passes through the switch `types.md` shows and refuse `Invalid` past its enumerators, as C# casts any integer to an enumeration
- Use `references/attributes.md` for the attributes a face declaration carries

`native_open` refuses `Unsupported` unless the face C# was generated from and the SDK the library compiled against match what runs, and `Invalid` for a nil product id:

```cpp rhino
#include <rhinoSdkPlugInDeclare.h>

#include <bit>
#include <concepts>
#include <cstdint>
#include <expected>
#include <memory>
#include <utility>

extern "C" {

#define NATIVE_ABI UINT32_C(1)

typedef struct NativeUuid {
    uint32_t data1;
    uint16_t data2;
    uint16_t data3;
    uint8_t data4[8];
} NativeUuid;

typedef enum NativeStatus {
    NativeStatusDone,
    NativeStatusDeclined,
    NativeStatusMissing,
    NativeStatusInvalid,
    NativeStatusOutside,
    NativeStatusMismatched,
    NativeStatusUnsupported,
} NativeStatus;

typedef struct NativeSession NativeSession;

__attribute__((nothrow)) NativeStatus native_open(uint32_t abi, NativeUuid product, NativeSession* _Nullable* _Nonnull session);

__attribute__((nothrow)) void native_close(NativeSession* _Nonnull session);
}

struct NativeSession {
    ON_UUID product;
};

namespace native {

namespace {

enum class Refusal : std::uint8_t {
    Declined = NativeStatusDeclined,
    Missing = NativeStatusMissing,
    Invalid = NativeStatusInvalid,
    Outside = NativeStatusOutside,
    Mismatched = NativeStatusMismatched,
    Unsupported = NativeStatusUnsupported,
};

constexpr auto status_of(const std::expected<void, Refusal>& result) noexcept -> NativeStatus { return result ? NativeStatusDone : static_cast<NativeStatus>(result.error()); }

template <typename Owned, typename Out>
    requires std::assignable_from<Out&, Owned*>
auto status_of(std::expected<std::unique_ptr<Owned>, Refusal> result, Out& out) noexcept -> NativeStatus {
    return status_of(std::move(result).transform([&out](std::unique_ptr<Owned> owned) noexcept { out = owned.release(); }));
}

auto open_session(std::uint32_t abi, const ON_UUID& product) -> std::expected<std::unique_ptr<NativeSession>, Refusal> {
    return abi != NATIVE_ABI || RhinoSdkVersion() != RHINO_SDK_VERSION || RhinoSdkServiceRelease() < RHINO_SDK_SERVICE_RELEASE ? std::unexpected{Refusal::Unsupported}
           : ON_UuidIsNil(product) ? std::unexpected{Refusal::Invalid}
                                   : std::expected<std::unique_ptr<NativeSession>, Refusal>{std::make_unique<NativeSession>(product)};
}

}

extern "C" NativeStatus native_open(uint32_t abi, NativeUuid product, NativeSession* _Nullable* _Nonnull session) noexcept {
    return status_of(open_session(abi, std::bit_cast<ON_UUID>(product)), *session);
}

extern "C" void native_close(NativeSession* _Nonnull session) noexcept { const std::unique_ptr<NativeSession> closed{session}; }

}
```

Blocks restate inside `extern "C"` the face declarations their unit includes from the shared face header, and what they read from the library's internal headers, which a block defining a face entry defines in an anonymous namespace, so each block compiles alone. Entries are defined `extern "C"` inside the library's namespace, as C linkage names one function from every namespace declaring it. `Refusal` and `status_of` lower outcomes onto the status as `results.md` describes, and the `status_of` overload taking a `std::unique_ptr` releases its object into the out parameter on `Done` alone. `native_close` adopts the pointer `native_open` released into a `std::unique_ptr` that ends as the entry returns, the one place the session is deleted. Rhino loads a `.rhp` built against its exact SDK version and a service release at most its own, reading both from the exports `RHINO_PLUG_IN_DECLARE` writes, and a library C# loads skips that check, so `open_session` repeats it:
- `rhinoSdkVersion.h` stops any unit including it without `RHINO__SDK__VERSION__DEFINITION__`, and `rhinoSdkPlugInDeclare.h` defines that macro around its include, so the one unit holding the check includes `rhinoSdkPlugInDeclare.h` for `RHINO_SDK_VERSION` and `RHINO_SDK_SERVICE_RELEASE`
- `RhinoSdkVersion()` and `RhinoSdkServiceRelease()` of `rhinoSdkUtilities.h` answer for the running Rhino, and `RhCore.tbd` exports both

## [02]-[GENERATION]

ClangSharpPInvokeGenerator parses each face header as freestanding C17 for the library's one target and writes one C# file of entries and structs:
- `-ffreestanding` reads `stdint.h` and `stddef.h` from clang's resource directory, and `--resource-directory` names that directory in place of the generator's search for a clang of its own LLVM major
- Entries become `[DllImport("<library>", CallingConvention = CallingConvention.Cdecl, ExactSpelling = true)]` over blittable types
- `size_t` becomes `nuint`, and a function pointer field becomes `delegate* unmanaged[Cdecl]<...>`
- `--generate disable-runtime-marshalling` asks for `[assembly: DisableRuntimeMarshalling]`, and binding assemblies declare it nowhere else, as a second one fails CS0579
- `--generate macro-bindings` writes `NATIVE_ABI` as a C# constant typed by its value
- `--generate enum-member-type-name=false` strips its enumeration's name from each enumerator (`NativeStatus.Done`)
- `--exclude <Aggregate> --remap <Aggregate>=<Type>` binds a face aggregate to a host value type of the same layout, and C# passes the value unconverted
- ClangSharp passes clang `-Wno-pragma-once-outside-header`, as each header is the main file of its parse
- Headers holding a clang error are skipped, and each binding warning adds one to the generator's exit code
- Spellings the generator deprecates (`-c generate-*`, `latest-codegen`, `--libraryPath`, `--methodClassName`) warn at each run
- Native code writes the fields of each generated struct, so CS0649 goes to none for the generated file alone
- C# declares no face entry, struct, enumeration, or constant by hand, as the generated file holds each one the headers state

## [03]-[LAYOUT]

Face aggregates take the layout of RhinoCommon's value types, which mirror openNURBS, and the header converting them asserts size, alignment, and each field offset against the SDK type:

```cpp rhino
#include <bit>
#include <cstddef>
#include <cstdint>
#include <expected>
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

typedef enum NativeStatus {
    NativeStatusDone,
    NativeStatusDeclined,
    NativeStatusMissing,
    NativeStatusInvalid,
    NativeStatusOutside,
    NativeStatusMismatched,
    NativeStatusUnsupported,
} NativeStatus;
}

namespace native {

enum class Refusal : std::uint8_t {
    Declined = NativeStatusDeclined,
    Missing = NativeStatusMissing,
    Invalid = NativeStatusInvalid,
    Outside = NativeStatusOutside,
    Mismatched = NativeStatusMismatched,
    Unsupported = NativeStatusUnsupported,
};

template <typename Face, typename Sdk>
concept Mirrors = sizeof(Face) == sizeof(Sdk) && alignof(Face) == alignof(Sdk) && std::is_trivially_copyable_v<Face>;

static_assert(Mirrors<NativeUuid, ON_UUID> && offsetof(NativeUuid, data2) == offsetof(ON_UUID, Data2) && offsetof(NativeUuid, data3) == offsetof(ON_UUID, Data3)
              && offsetof(NativeUuid, data4) == offsetof(ON_UUID, Data4));
static_assert(Mirrors<NativePoint, ON_3dPoint> && offsetof(NativePoint, y) == offsetof(ON_3dPoint, y) && offsetof(NativePoint, z) == offsetof(ON_3dPoint, z));
static_assert(Mirrors<NativeVector, ON_3dVector> && offsetof(NativeVector, y) == offsetof(ON_3dVector, y) && offsetof(NativeVector, z) == offsetof(ON_3dVector, z));
static_assert(Mirrors<NativePlane, ON_Plane> && offsetof(NativePlane, xaxis) == offsetof(ON_Plane, xaxis) && offsetof(NativePlane, yaxis) == offsetof(ON_Plane, yaxis)
              && offsetof(NativePlane, zaxis) == offsetof(ON_Plane, zaxis) && offsetof(NativePlane, equation) == offsetof(ON_Plane, plane_equation));

inline auto plane_of(const NativePlane& face) -> std::expected<ON_Plane, Refusal> {
    ON_Plane plane;
    plane.origin = std::bit_cast<ON_3dPoint>(face.origin);
    plane.xaxis = std::bit_cast<ON_3dVector>(face.xaxis);
    plane.yaxis = std::bit_cast<ON_3dVector>(face.yaxis);
    plane.zaxis = std::bit_cast<ON_3dVector>(face.zaxis);
    return plane.UpdateEquation() && plane.IsValid() ? std::expected<ON_Plane, Refusal>{plane} : std::unexpected{Refusal::Invalid};
}

}
```

`ON_UUID` is `ON_UUID_struct`, which `rhinoSdkMacTypes.h` aliases as `GUID` on macOS, and `ON_3dPoint`, `ON_3dVector`, and `ON_Xform` default their copies and destructor, so `std::bit_cast` converts each at an SDK call. `ON_Plane` declares its destructor and has no trivial copy, so `plane_of` copies its fields, and `UpdateEquation` recomputes the equation, as RhinoCommon's `Plane` names its origin and axes in 96 of its 128 bytes and C# sends the other 32 as padding. A degenerate frame fails `ON_Plane::IsValid` and refuses `Invalid` before any SDK call reads it.
- Fields take the fixed-width type of the SDK field (`uint32_t` for `unsigned int`, `uint8_t` for `unsigned char`), so alignment matches beside size
- Fields the SDK states as `float` (`ON_2fPoint`, a grip's radius) stay `float`, as widening one to `double` changes the aggregate's layout
- Aggregates matching a RhinoCommon value type in every release a product loads in take the generator's remap, and C# passes the value unconverted
- `Point3d` is `[StructLayout(LayoutKind.Sequential, Pack = 8, Size = 24)]` over `m_x`, `m_y`, `m_z`, `Transform` is `Size = 128` over `m_00` to `m_33` row by row as `ON_Xform::m_xform` stores them, and `Guid` holds `int`, `short`, `short`, and 8 bytes as `ON_UUID` does

## [04]-[STATUS]

C# maps each status onto the reason of the same name in one exhaustive switch, and `Done` alone yields the value:

```csharp
internal static class Statuses {
    extension(NativeStatus status) {
        public Fin<T> ToFin<T>(object subject, T value) =>
            status switch {
                NativeStatus.Done => value,
                NativeStatus.Declined => Fault.Of(Reason.Declined, subject),
                NativeStatus.Missing => Fault.Of(Reason.Missing, subject),
                NativeStatus.Invalid => Fault.Of(Reason.Invalid, subject),
                NativeStatus.Outside => Fault.Of(Reason.Outside, subject),
                NativeStatus.Mismatched => Fault.Of(Reason.Mismatched, subject),
                NativeStatus.Unsupported => Fault.Of(Reason.Unsupported, subject),
            };
    }
}
```

`NativeStatus` comes from the generated file, and the switch names each enumerator with no discard arm, so an enumerator the face adds fails the switch until it gains an arm, and CS8524, which reports unnamed integer values, goes off. A caller reads the entry's out parameter after the call and passes it as `value`, so `status.ToFin(location, added)` returns `added` on `Done` and a fault naming `location` otherwise.
- Statuses carry no text, and `Fault.Of` adds the subject C# holds, so `Reason` states each message once
- Every C# call of an entry passes its status to `ToFin`, which stands in for the `warn_unused_result` a face declaration cannot carry

## [05]-[HANDLES]

Values cross by the identity their owner gives them:

| [INDEX] | [VALUE]                                            | [CROSSES_AS]                                                  |
| :-----: | :------------------------------------------------- | :------------------------------------------------------------ |
|  [01]   | Document                                           | Runtime serial, `uint32_t`                                    |
|  [02]   | Document object                                    | `NativeObject`: document serial and object id                 |
|  [03]   | Engine (user interface object, widget, cache)      | `{uint32_t index; uint32_t generation;}` handle, one per kind |
|  [04]   | SDK object C# holds (geometry, pipeline, viewport) | `const void* _Nonnull` or `void* _Nonnull` valid for the call |
|  [05]   | Geometry leaving for C#                            | Heap object `Interop.CreateFromNativePointer` adopts          |

- `rhinoSdkDoc.h` has code keep a document's runtime serial in place of a `CRhinoDoc*`, as documents are deleted unexpectedly
- One struct per kind keeps C# from passing a widget's handle for a user interface object, as ClangSharp writes a C# struct per C struct
- Pools start each slot's generation at 1, so a zeroed handle (`default` in C#) answers `Missing`, as does a handle whose slot a later engine took
- Concepts holding engines declare their state type beside their units, and the session holds each in a `std::shared_ptr`
- Removal destroys the engine, and an engine Rhino destroys frees its own slot through a `std::weak_ptr` into its concept's state
- `native_close` destroys each state, whose registrations call `released` for every live context, so an engine Rhino destroys later calls nothing
- C# takes SDK pointers from `Interop.NativeGeometryConstPointer`, `Interop.RhinoObjectConstPointer`, and `Interop.NativeNonConstPointer`, and keeps their RhinoCommon owner alive through `GC.KeepAlive` after the call

## [06]-[CALLBACKS]

Engines call one `on` per event with a tagged event and an answer slot, and `released` runs once, as the pool slot holding the engine's registration empties or the session closes:

```cpp rhino
#include <bit>
#include <cstdint>
#include <memory>
#include <optional>
#include <utility>

extern "C" {

typedef struct NativePoint {
    double x;
    double y;
    double z;
} NativePoint;

typedef struct NativeHandle {
    uint32_t index;
    uint32_t generation;
} NativeHandle;

typedef enum NativeStatus {
    NativeStatusDone,
    NativeStatusDeclined,
    NativeStatusMissing,
    NativeStatusInvalid,
    NativeStatusOutside,
    NativeStatusMismatched,
    NativeStatusUnsupported,
} NativeStatus;

typedef struct NativeSession NativeSession;

typedef struct NativeUserInterfaceObject {
    uint32_t index;
    uint32_t generation;
} NativeUserInterfaceObject;

typedef enum NativeUserInterfaceObjectEventKind {
    NativeUserInterfaceObjectEventKindDrag,
    NativeUserInterfaceObjectEventKindMouseWheel,
} NativeUserInterfaceObjectEventKind;

typedef union NativeUserInterfaceObjectInput {
    NativePoint drag;
    int32_t mouse_wheel;
} NativeUserInterfaceObjectInput;

typedef struct NativeUserInterfaceObjectEvent {
    NativeUserInterfaceObjectEventKind kind;
    NativeUserInterfaceObjectInput input;
    NativePoint* _Nonnull answer;
} NativeUserInterfaceObjectEvent;

typedef struct NativeUserInterfaceObjectCallbacks {
    NativeStatus (*_Nonnull on)(void* _Nonnull context, const NativeUserInterfaceObjectEvent* _Nonnull event);
    void (*_Nonnull released)(void* _Nonnull context);
    void* _Nonnull context;
} NativeUserInterfaceObjectCallbacks;

__attribute__((nothrow)) NativeStatus
native_input_grip_add(NativeSession* _Nonnull session, uint32_t document, NativePoint location, NativeUserInterfaceObjectCallbacks callbacks, NativeUserInterfaceObject* _Nonnull grip);

__attribute__((nothrow)) NativeStatus native_input_grip_remove(NativeSession* _Nonnull session, NativeUserInterfaceObject grip);
}

namespace native {

class Grips {
public:
    auto callbacks(NativeHandle handle) const noexcept -> std::optional<NativeUserInterfaceObjectCallbacks>;

    auto release(NativeHandle handle) noexcept -> void;
};

class Grip final : public CRhinoGripUserInterfaceObject {
public:
    Grip(std::weak_ptr<Grips> grips, NativeHandle handle, const ON_3dPoint& location)
        : CRhinoGripUserInterfaceObject{location}, grips_{std::move(grips)}, handle_{handle} {
        SetReceivesMouseWheelEvents(true);
    }

    Grip(const Grip&) = delete("Rhino holds one grip at the address its document received");
    Grip(Grip&&) = delete("Rhino holds one grip at the address its document received");
    auto operator=(const Grip&) -> Grip& = delete("Rhino holds one grip at the address its document received");
    auto operator=(Grip&&) -> Grip& = delete("Rhino holds one grip at the address its document received");

    ~Grip() override {
        if (const std::shared_ptr<Grips> grips = grips_.lock()) {
            grips->release(handle_);
        }
    }

    void OnDrag(const ON_3dPoint& point, const CRhinoMouseEventArgs& mouse) override {
        if (dispatch(NativeUserInterfaceObjectEventKindDrag, {.drag = std::bit_cast<NativePoint>(point)}, point) == NativeStatusDeclined) {
            CRhinoGripUserInterfaceObject::OnDrag(point, mouse);
        }
    }

    void OnMouseWheel(const CRhinoMouseEventArgs& mouse, int delta) override {
        if (dispatch(NativeUserInterfaceObjectEventKindMouseWheel, {.mouse_wheel = delta}, GripLocation()) == NativeStatusDeclined) {
            CRhinoGripUserInterfaceObject::OnMouseWheel(mouse, delta);
        }
    }

private:
    auto dispatch(NativeUserInterfaceObjectEventKind kind, NativeUserInterfaceObjectInput input, const ON_3dPoint& location) -> NativeStatus {
        const std::shared_ptr<Grips> grips = grips_.lock();
        if (grips == nullptr) {
            return NativeStatusDeclined;
        }
        const NativeHandle handle = handle_;
        return grips->callbacks(handle)
            .transform([this, &grips, handle, kind, input, &location](const NativeUserInterfaceObjectCallbacks& callbacks) {
                auto answer = std::bit_cast<NativePoint>(location);
                const NativeUserInterfaceObjectEvent event{.kind = kind, .input = input, .answer = &answer};
                const NativeStatus status = callbacks.on(callbacks.context, &event);
                if (!grips->callbacks(handle)) {
                    return NativeStatusMissing;
                }
                if (status == NativeStatusDone) {
                    SetGripLocation(std::bit_cast<ON_3dPoint>(answer));
                }
                return status;
            })
            .value_or(NativeStatusDeclined);
    }

    std::weak_ptr<Grips> grips_;
    NativeHandle handle_;
};

}
```

`Grips` stands for the grip state the session holds in a `std::shared_ptr`, whose pool keeps each grip's registration of its callbacks: `callbacks` copies them from a live slot, and `release` empties a slot, ending its registration, which calls `released`. A grip Rhino destroys (a closing document, `RemoveUserInterfaceObject`) frees its slot from its destructor through the `std::weak_ptr`, and once `native_close` destroyed the state, `lock` answers null and the grip calls nothing. A handler can call back into the face and remove this grip, ending `this` inside `on`, so `dispatch` holds the state through the call, reads the pool again after it, and touches `this` only while the slot lives, reporting `Missing` once it went. `OnDrag` and `OnMouseWheel` keep Rhino's handling on `Declined`, and the constructor turns on wheel events, which `rhinoSdkUserInterfaceObject.h` leaves off by default.
- Contexts pass to native code on `Done` alone, as an entry runs each check before its pool's `add`, which constructs the engine once a slot exists
- Refusals construct no engine and call no `released`, and `released` runs once after `Done`
- `on` returns `Done` where the handler answered and `Declined` where it left the event to Rhino, and the engine reads `answer` after `Done` alone
- Registrations are move-only owners of their callbacks, so a pool slot destroying one calls `released` exactly once

```csharp
using System.Runtime.CompilerServices;
using System.Runtime.InteropServices;
using System.Runtime.Versioning;
using Rhino.Geometry;

internal sealed record GripHandler(Func<NativeUserInterfaceObjectEvent, IO<Option<Point3d>>> Answer);

[SupportedOSPlatform("macos27.0")]
internal static unsafe class Grips {
    public static IO<NativeUserInterfaceObject> Add(uint document, Point3d location, GripHandler handler) =>
        Face.Register<GripHandler, NativeUserInterfaceObject>(
            location,
            handler,
            (session, context, grip) => NativeMethods.native_input_grip_add(session, document, location, new() { on = &On, released = &Face.Released, context = context }, grip),
            NativeMethods.native_input_grip_remove);

    [UnmanagedCallersOnly(CallConvs = [typeof(CallConvCdecl)])]
    private static NativeStatus On(void* context, NativeUserInterfaceObjectEvent* @event) =>
        Face.Dispatch<GripHandler>(context, handler =>
            from answer in handler.Answer(*@event)
            from status in answer.Match(
                Some: point => IO.lift(() => {
                    *@event->answer = point;
                    return NativeStatus.Done;
                }),
                None: () => IO.pure(NativeStatus.Declined))
            select status);
}
```

`NativeUserInterfaceObject`, `NativeUserInterfaceObjectEvent`, and `NativeMethods` come from the generated file, with `NativePoint` remapped to `Point3d`. `Face` stands for the library's managed bridge, and ClangSharp types each callback field `delegate* unmanaged[Cdecl]<...>`, so `&On` and `&Face.Released` convert to that type alone where `CallConvs` names `CallConvCdecl`, as the platform default convention is another function pointer type in C#.
- `Face.Register` passes the handler through one `GCHandle<object>` context and disposes it on every outcome but `Done`, a throw included, and `released` disposes it through `Face.Released`
- `Face.Register` holds the grip as a scoped resource whose release calls the removal entry, taking `Missing` as a grip Rhino destroyed
- `Face.Dispatch` tests the handle's target against its handler type and runs the handler in one catch boundary answering `Declined` on failure
- Exceptions leaving an `[UnmanagedCallersOnly]` method end the process, so each such body, `Face.Released` included, is one call into a catch boundary
- Callback fields hold function pointers alone, as disabled runtime marshalling refuses delegates and `[UnmanagedFunctionPointer]` types

## [07]-[SPANS_AND_TEXT]

Inputs of variable length cross as a pointer and a count from a C# span, and one function template turns each pair into a `std::span` inside the library's one `unsafe_buffer_usage` region:

```cpp rhino
#include <algorithm>
#include <bit>
#include <cmath>
#include <concepts>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <functional>
#include <iterator>
#include <memory>
#include <span>
#include <utility>

extern "C" {

typedef enum NativeStatus {
    NativeStatusDone,
    NativeStatusDeclined,
    NativeStatusMissing,
    NativeStatusInvalid,
    NativeStatusOutside,
    NativeStatusMismatched,
    NativeStatusUnsupported,
} NativeStatus;

typedef struct NativeInterval {
    double t0;
    double t1;
} NativeInterval;

typedef struct NativeRadiusSplineData {
    double t;
    double distance;
} NativeRadiusSplineData;

__attribute__((nothrow)) NativeStatus native_modeling_radius_spline_make(NativeInterval domain, const NativeRadiusSplineData* _Nullable data, size_t count, void* _Nullable* _Nonnull spline);
}

namespace native {

namespace {

enum class Refusal : std::uint8_t {
    Declined = NativeStatusDeclined,
    Missing = NativeStatusMissing,
    Invalid = NativeStatusInvalid,
    Outside = NativeStatusOutside,
    Mismatched = NativeStatusMismatched,
    Unsupported = NativeStatusUnsupported,
};

constexpr auto status_of(const std::expected<void, Refusal>& result) noexcept -> NativeStatus { return result ? NativeStatusDone : static_cast<NativeStatus>(result.error()); }

template <typename Owned, typename Out>
    requires std::assignable_from<Out&, Owned*>
auto status_of(std::expected<std::unique_ptr<Owned>, Refusal> result, Out& out) noexcept -> NativeStatus {
    return status_of(std::move(result).transform([&out](std::unique_ptr<Owned> owned) noexcept { out = owned.release(); }));
}

template <std::contiguous_iterator Iterator>
auto elements_of(Iterator first, std::size_t count) noexcept -> std::expected<std::span<const std::iter_value_t<Iterator>>, Refusal> {
    if (count != 0 && std::to_address(first) == nullptr) {
        return std::unexpected{Refusal::Invalid};
    }
#pragma clang unsafe_buffer_usage begin
    return std::span<const std::iter_value_t<Iterator>>{first, count};
#pragma clang unsafe_buffer_usage end
}

static_assert(sizeof(NativeRadiusSplineData) == sizeof(MakeRadiusSplineData) && offsetof(NativeRadiusSplineData, t) == offsetof(MakeRadiusSplineData, m_t)
              && offsetof(NativeRadiusSplineData, distance) == offsetof(MakeRadiusSplineData, m_distance));

auto radius_spline(const ON_Interval& domain, std::span<const NativeRadiusSplineData> data) -> std::expected<std::unique_ptr<ON_NurbsCurve>, Refusal> {
    if (data.size() < 2 || !std::in_range<int>(data.size())) {
        return std::unexpected{Refusal::Outside};
    }
    if (!domain.IsValid() || !std::ranges::all_of(data, [](const NativeRadiusSplineData& entry) { return std::isfinite(entry.t) && std::isfinite(entry.distance); })
        || std::ranges::adjacent_find(data, std::ranges::greater_equal{}, &NativeRadiusSplineData::t) != data.end()) {
        return std::unexpected{Refusal::Invalid};
    }
    ON_SimpleArray<MakeRadiusSplineData> distances{data.size()};
    for (const NativeRadiusSplineData& entry : data) {
        distances.Append(std::bit_cast<MakeRadiusSplineData>(entry));
    }
    std::unique_ptr<ON_NurbsCurve> spline{RhinoMakeRadiusSpline(domain, distances, false)};
    return spline != nullptr ? std::expected<std::unique_ptr<ON_NurbsCurve>, Refusal>{std::move(spline)} : std::unexpected{Refusal::Declined};
}

}

extern "C" NativeStatus native_modeling_radius_spline_make(NativeInterval domain, const NativeRadiusSplineData* _Nullable data, size_t count, void* _Nullable* _Nonnull spline) noexcept {
    return status_of(elements_of(data, count).and_then([domain](std::span<const NativeRadiusSplineData> entries) { return radius_spline(std::bit_cast<ON_Interval>(domain), entries); }), *spline);
}

}
```

C# passes `data` from a `fixed` span with `(nuint)span.Length`, and `elements_of` refuses `Invalid` for a null pointer with a nonzero count before any helper reads the pair. `RhinoMakeRadiusSpline` takes its distances as an `ON_SimpleArray<MakeRadiusSplineData>`, which the loop fills once from the span, each element a `std::bit_cast` the layout assert proves, and `spline` receives the heap `ON_NurbsCurve` it returns, which `Interop.CreateFromNativePointer` adopts as a `NurbsCurve`.
- `elements_of` takes a contiguous iterator, so a pointer and an `ON_SimpleArray` iterator pass alike, and its region holds the span construction alone
- Entries pass each pointer and count to it, and every helper takes the span it returns
- Null pointers with a zero count are an empty span, and an operation needing an element refuses `Outside` on one
- Arrays inside a face aggregate read through the same call over the aggregate's pointer and count fields (`elements_of(face.points, face.point_count)`)
- Outputs of variable length fill a RhinoCommon `InteropWrappers` container the caller owns and disposes, passed as `void* _Nonnull` (`SimpleArrayPoint3d` wraps an `ON_3dPointArray`, `SimpleArrayInt` an `ON_SimpleArray<int>`)
- Failure text never crosses, and Rhino text crosses as the `ON_wString` a `StringWrapper` owns (`NonConstPointer`), which RhinoCommon fills from C# UTF-16 as the UTF-32 `wchar_t` of macOS

## [08]-[THREADS]

Face entries run on Rhino's main thread, and the managed side routes each call there:
- C# runs each entry call on Rhino's main thread (`RhinoApp.InvokeOnUiThread`) or inside a Rhino callback, so face code tests no thread
- Callbacks run where Rhino raises their event, its main thread for user interface objects and widgets, and a handler can enter the face again
- Watchers registered for headless documents or a headless application can run on another thread, as `rhinoSdkEventWatcher.h` states
- Renderers call `IRhRdkRenderSession` from their own thread, as `IRhRdkRenderWindow.h` states

Pools reached from Rhino's main thread alone take no lock, and a pool another thread reaches shares one type with its mutex:
- Locked members return a copy and destroy what they removed after the lock, so a `released` or handler entering the face again finds the mutex free
- Pools stay move-assignable, as clearing one exchanges it for an empty pool under the lock and destroys the old one after it
