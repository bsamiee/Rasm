# [C_ABI]

Covers the C face a native package exports and the C# ClangSharp generates from it, from header to callback.

## [01]-[FACE]

Face headers are plain C that ClangSharp's C17 parse and the package's Objective-C++ units both read, and `scripting.h` declares what every other face header of `rasm-rhino` includes it for:

```c
#pragma once

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

#define RASM_RHINO_ABI UINT32_C(1)

typedef struct RasmRhinoUuid {
    uint32_t data1;
    uint16_t data2;
    uint16_t data3;
    uint8_t data4[8];
} RasmRhinoUuid;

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

__attribute__((nothrow)) RasmRhinoStatus rasm_rhino_open(uint32_t abi, RasmRhinoUuid product, RasmRhinoSession* _Nullable* _Nonnull session);

__attribute__((nothrow)) void rasm_rhino_close(RasmRhinoSession* _Nonnull session);

#ifdef __cplusplus
}
#endif
```

`RasmRhinoSession` stays incomplete in C, so C# holds a `RasmRhinoSession*` it passes to each entry and never reads, and the package's internal session header defines it as the owner of every engine pool. `product` is the calling plug-in's id, from which the session derives the class identities it registers, so each product's copy of the dylib claims classes of its own.
- Exports are a link fact `.config/cmake/package.cmake` states and the header never does, so `nm -gU` lists `_rasm_*` entries alone
- Visibility stays default, as an `ld` export list keeps the global symbols it names and exports no symbol compiled hidden
- `RASM_RHINO_ABI` increments with each change to a face declaration's meaning or layout, and C# passes its generated constant to `rasm_rhino_open`
- Entries decode each enumeration C# passes through the switch `types.md` shows and refuse `Invalid` past its enumerators, as C# casts any integer to an enumeration
- Use `references/attributes.md` for the attributes a face declaration carries

`rasm_rhino_open` refuses `Unsupported` unless the face C# was generated from and the SDK the package compiled against match what runs, and `Invalid` for a nil product id:

```cpp rhino
#include <rhinoSdkPlugInDeclare.h>

#include <bit>
#include <concepts>
#include <cstdint>
#include <expected>
#include <memory>
#include <utility>

extern "C" {

#define RASM_RHINO_ABI UINT32_C(1)

typedef struct RasmRhinoUuid {
    uint32_t data1;
    uint16_t data2;
    uint16_t data3;
    uint8_t data4[8];
} RasmRhinoUuid;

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

__attribute__((nothrow)) RasmRhinoStatus rasm_rhino_open(uint32_t abi, RasmRhinoUuid product, RasmRhinoSession* _Nullable* _Nonnull session);

__attribute__((nothrow)) void rasm_rhino_close(RasmRhinoSession* _Nonnull session);
}

struct RasmRhinoSession {
    ON_UUID product;
};

namespace rasm::rhino {

namespace {

enum class Refusal : std::uint8_t {
    Declined = RasmRhinoStatusDeclined,
    Missing = RasmRhinoStatusMissing,
    Invalid = RasmRhinoStatusInvalid,
    Outside = RasmRhinoStatusOutside,
    Mismatched = RasmRhinoStatusMismatched,
    Unsupported = RasmRhinoStatusUnsupported,
};

constexpr auto status_of(const std::expected<void, Refusal>& result) noexcept -> RasmRhinoStatus { return result ? RasmRhinoStatusDone : static_cast<RasmRhinoStatus>(result.error()); }

template <typename Owned, typename Out>
    requires std::assignable_from<Out&, Owned*>
auto status_of(std::expected<std::unique_ptr<Owned>, Refusal> result, Out& out) noexcept -> RasmRhinoStatus {
    return status_of(std::move(result).transform([&out](std::unique_ptr<Owned> owned) noexcept { out = owned.release(); }));
}

auto open_session(std::uint32_t abi, const ON_UUID& product) -> std::expected<std::unique_ptr<RasmRhinoSession>, Refusal> {
    return abi != RASM_RHINO_ABI || RhinoSdkVersion() != RHINO_SDK_VERSION || RhinoSdkServiceRelease() < RHINO_SDK_SERVICE_RELEASE ? std::unexpected{Refusal::Unsupported}
           : ON_UuidIsNil(product) ? std::unexpected{Refusal::Invalid}
                                   : std::expected<std::unique_ptr<RasmRhinoSession>, Refusal>{std::make_unique<RasmRhinoSession>(product)};
}

}

}

RasmRhinoStatus rasm_rhino_open(uint32_t abi, RasmRhinoUuid product, RasmRhinoSession* _Nullable* _Nonnull session) noexcept {
    return rasm::rhino::status_of(rasm::rhino::open_session(abi, std::bit_cast<ON_UUID>(product)), *session);
}

void rasm_rhino_close(RasmRhinoSession* _Nonnull session) noexcept { std::default_delete<RasmRhinoSession>{}(session); }
```

C++ blocks restate inside `extern "C"` the face declarations their unit includes from `"scripting/scripting.h"`, and what they read from the package's internal headers, which a block defining a face entry defines in an anonymous namespace, so each block compiles alone. `Refusal` and `status_of` lower outcomes onto the status as `results.md` describes, and the `status_of` overload taking a `std::unique_ptr` releases its object into the out parameter on `Done` alone. Rhino loads a `.rhp` built against its exact SDK version and a service release at most its own, reading both from the exports `RHINO_PLUG_IN_DECLARE` writes, and a dylib C# loads skips that check, so `open_session` repeats it:
- `rhinoSdkVersion.h` stops any unit including it without `RHINO__SDK__VERSION__DEFINITION__`, and `rhinoSdkPlugInDeclare.h` defines that macro around its include, so the one unit holding the check includes `rhinoSdkPlugInDeclare.h` for `RHINO_SDK_VERSION` and `RHINO_SDK_SERVICE_RELEASE`
- `RhinoSdkVersion()` and `RhinoSdkServiceRelease()` of `rhinoSdkUtilities.h` answer for the running Rhino, and `RhCore.tbd` exports both

## [02]-[GENERATION]

Target `GenerateNativeMethods` of `Rasm.Rhino.csproj` runs ClangSharpPInvokeGenerator over every face header into one `NativeMethods.g.cs`:

| [INDEX] | [ARGUMENT]                                             | [EFFECT]                                                                        |
| :-----: | :----------------------------------------------------- | :------------------------------------------------------------------------------ |
|  [01]   | `--language c --std c17`                               | Parses each header as C17                                                       |
|  [02]   | `--additional -ffreestanding`                          | Reads `stdint.h` and `stddef.h` from clang's resource directory                 |
|  [03]   | `--additional --target=arm64-apple-macos`              | Parses for the dylib's one target                                               |
|  [04]   | `--resource-directory <dir>`                           | Takes the resource directory `clang++ -print-resource-dir` prints               |
|  [05]   | `--include-directory <package>`                        | Resolves `"runtime/runtime.h"`, which each face header includes                 |
|  [06]   | `--config types=unix`                                  | Takes Unix type defaults on every host                                          |
|  [07]   | `--generate disable-runtime-marshalling`               | Asks for `[assembly: DisableRuntimeMarshalling]`                                |
|  [08]   | `--generate helper-types`                              | Writes `NativeTypeNameAttribute` and the assembly attributes asked for          |
|  [09]   | `--generate generated-code=type`                       | Marks each generated type `[GeneratedCode]`                                     |
|  [10]   | `--generate macro-bindings`                            | Writes `RASM_RHINO_ABI` as a C# constant typed by its value                     |
|  [11]   | `--generate enum-member-type-name=false`               | Strips its enumeration's name from each enumerator (`RasmRhinoStatus.Done`)     |
|  [12]   | `--generate file-scoped-namespaces`                    | Writes the namespace form `.editorconfig` requires                              |
|  [13]   | `--exclude <Aggregate> --remap <Aggregate>=<Type>`     | Binds a face aggregate to its RhinoCommon value type, one per `_FaceRemap`      |
|  [14]   | `--namespace`, `--method-class-name`, `--library-path` | Names the namespace, the class `NativeMethods` holding entries, the dylib       |
|  [15]   | `--with-access-specifier *=Internal`                   | Declares every generated member `internal`                                      |
|  [16]   | `--output NativeMethods.g.cs.tmp`                      | Writes a file the target moves over `NativeMethods.g.cs` once generation passes |

- Generator releases follow the `latest` mise row, and an explicit resource directory replaces its search for an installed clang of its own LLVM major
- `clang++` on `PATH` is the repository's LLVM, so generation, clang-tidy, and clang-format read one LLVM major
- ClangSharp's native library names Homebrew's `libzstd.1.dylib` by absolute path, so the Exec sets `DYLD_FALLBACK_LIBRARY_PATH` to the `lib/` folder holding the resource directory
- `dyld` finds `libzstd.1.dylib` there by leaf name once the absolute path misses, as the generator's ad hoc signature carries no hardened runtime
- `ListNativeMethodsInputs` writes the generator's release and `clang++ -dumpversion` beside the face headers, so a new release generates again in MSBuild as in the Nx hash
- Code generation keeps the generator's default .NET release, the one the repository builds, as `--config codegen=latest` names a newer one
- Entries become `[DllImport("rasm-rhino", CallingConvention = CallingConvention.Cdecl, ExactSpelling = true)]` over blittable types
- `size_t` becomes `nuint`, and a function pointer field becomes `delegate* unmanaged[Cdecl]<...>`
- Binding assemblies declare neither attribute, as a second `[assembly: DisableRuntimeMarshalling]` fails CS0579
- ClangSharp passes clang `-Wno-pragma-once-outside-header`, as each header is the main file of its parse
- Headers holding a clang error are skipped, and each binding warning adds one to the generator's exit code
- Spellings the generator deprecates (`-c generate-*`, `latest-codegen`, `--libraryPath`, `--methodClassName`) warn at each run
- Native code writes the fields of each generated struct, so a `[NativeMethods.g.cs]` section of `.editorconfig` sets CS0649 to none
- C# declares no face entry, struct, enumeration, or constant by hand, as `NativeMethods.g.cs` holds each one the headers state

## [03]-[LAYOUT]

Face aggregates take the layout of RhinoCommon's value types, which mirror openNURBS, and the header converting them asserts size, alignment, and each field offset against the SDK type:

```cpp rhino
#include <bit>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <type_traits>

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

typedef struct RasmRhinoVector {
    double x;
    double y;
    double z;
} RasmRhinoVector;

typedef struct RasmRhinoPlane {
    RasmRhinoPoint origin;
    RasmRhinoVector xaxis;
    RasmRhinoVector yaxis;
    RasmRhinoVector zaxis;
    double equation[4];
} RasmRhinoPlane;

typedef enum RasmRhinoStatus {
    RasmRhinoStatusDone,
    RasmRhinoStatusDeclined,
    RasmRhinoStatusMissing,
    RasmRhinoStatusInvalid,
    RasmRhinoStatusOutside,
    RasmRhinoStatusMismatched,
    RasmRhinoStatusUnsupported,
} RasmRhinoStatus;
}

namespace rasm::rhino {

enum class Refusal : std::uint8_t {
    Declined = RasmRhinoStatusDeclined,
    Missing = RasmRhinoStatusMissing,
    Invalid = RasmRhinoStatusInvalid,
    Outside = RasmRhinoStatusOutside,
    Mismatched = RasmRhinoStatusMismatched,
    Unsupported = RasmRhinoStatusUnsupported,
};

template <typename Face, typename Sdk>
concept Mirrors = sizeof(Face) == sizeof(Sdk) && alignof(Face) == alignof(Sdk) && std::is_trivially_copyable_v<Face>;

static_assert(Mirrors<RasmRhinoUuid, ON_UUID> && offsetof(RasmRhinoUuid, data2) == offsetof(ON_UUID, Data2) && offsetof(RasmRhinoUuid, data3) == offsetof(ON_UUID, Data3)
              && offsetof(RasmRhinoUuid, data4) == offsetof(ON_UUID, Data4));
static_assert(Mirrors<RasmRhinoPoint, ON_3dPoint> && offsetof(RasmRhinoPoint, y) == offsetof(ON_3dPoint, y) && offsetof(RasmRhinoPoint, z) == offsetof(ON_3dPoint, z));
static_assert(Mirrors<RasmRhinoVector, ON_3dVector> && offsetof(RasmRhinoVector, y) == offsetof(ON_3dVector, y) && offsetof(RasmRhinoVector, z) == offsetof(ON_3dVector, z));
static_assert(Mirrors<RasmRhinoPlane, ON_Plane> && offsetof(RasmRhinoPlane, xaxis) == offsetof(ON_Plane, xaxis) && offsetof(RasmRhinoPlane, yaxis) == offsetof(ON_Plane, yaxis)
              && offsetof(RasmRhinoPlane, zaxis) == offsetof(ON_Plane, zaxis) && offsetof(RasmRhinoPlane, equation) == offsetof(ON_Plane, plane_equation));

inline auto plane_of(const RasmRhinoPlane& face) -> std::expected<ON_Plane, Refusal> {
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
- Aggregates matching a RhinoCommon value type in every release a product loads in take a `_FaceRemap` row of `Rasm.Rhino.csproj`, and C# passes the value unconverted
- `Point3d` is `[StructLayout(LayoutKind.Sequential, Pack = 8, Size = 24)]` over `m_x`, `m_y`, `m_z`, `Transform` is `Size = 128` over `m_00` to `m_33` row by row as `ON_Xform::m_xform` stores them, and `Guid` holds `int`, `short`, `short`, and 8 bytes as `ON_UUID` does

## [04]-[STATUS]

C# maps each status onto the reason of the same name in one exhaustive switch, and `Done` alone yields the value:

```csharp
namespace Rasm.Rhino;

internal static class Sdk {
    extension(RasmRhinoStatus status) {
        public Fin<T> ToFin<T>(object subject, T value) =>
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
}
```

`RasmRhinoStatus` comes from `NativeMethods.g.cs`, and `.config/.globalconfig` silences CS8524, as analyzers RASM3002 and RASM3004 refuse a catch-all arm for unnamed enum values. A caller reads the entry's out parameter after the call and passes it as `value`, so `status.ToFin(location, added)` returns `added` on `Done` and a fault naming `location` otherwise.
- Statuses carry no text, and `Fault.Of` adds the subject C# holds, so `RhinoReason` states each message once
- Every C# call of an entry passes its status to `ToFin`, which stands in for the `warn_unused_result` a face declaration cannot carry

## [05]-[HANDLES]

Values cross by the identity their owner gives them:

| [INDEX] | [VALUE]                                            | [CROSSES_AS]                                                  |
| :-----: | :------------------------------------------------- | :------------------------------------------------------------ |
|  [01]   | Document                                           | Runtime serial, `uint32_t`                                    |
|  [02]   | Document object                                    | `RasmRhinoObject`: document serial and object id              |
|  [03]   | Engine (user interface object, widget, cache)      | `{uint32_t index; uint32_t generation;}` handle, one per kind |
|  [04]   | SDK object C# holds (geometry, pipeline, viewport) | `const void* _Nonnull` or `void* _Nonnull` valid for the call |
|  [05]   | Geometry leaving for C#                            | Heap object `Interop.CreateFromNativePointer` adopts          |

- `rhinoSdkDoc.h` has code keep a document's runtime serial in place of a `CRhinoDoc*`, as documents are deleted unexpectedly
- One struct per kind keeps C# from passing a widget's handle for a user interface object, as ClangSharp writes a C# struct per C struct
- Pools start each slot's generation at 1, so a zeroed handle (`default` in C#) answers `Missing`, as does a handle whose slot a later engine took
- Concepts holding engines declare their state type in their own folder (`workspace/state.hpp`), and the session holds each in a `std::shared_ptr`
- Removal destroys the engine, and an engine Rhino destroys frees its own slot through a `std::weak_ptr` into its concept's state
- `rasm_rhino_close` destroys each state, whose registrations call `released` for every live context, so an engine Rhino destroys later calls nothing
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

typedef struct RasmRhinoPoint {
    double x;
    double y;
    double z;
} RasmRhinoPoint;

typedef struct RasmRhinoHandle {
    uint32_t index;
    uint32_t generation;
} RasmRhinoHandle;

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

typedef struct RasmRhinoUserInterfaceObject {
    uint32_t index;
    uint32_t generation;
} RasmRhinoUserInterfaceObject;

typedef enum RasmRhinoUserInterfaceObjectEventKind {
    RasmRhinoUserInterfaceObjectEventKindDrag,
    RasmRhinoUserInterfaceObjectEventKindMouseWheel,
} RasmRhinoUserInterfaceObjectEventKind;

typedef union RasmRhinoUserInterfaceObjectInput {
    RasmRhinoPoint drag;
    int32_t mouse_wheel;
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

__attribute__((nothrow)) RasmRhinoStatus rasm_rhino_workspace_grip_add(
    RasmRhinoSession* _Nonnull session, uint32_t document, RasmRhinoPoint location, RasmRhinoUserInterfaceObjectCallbacks callbacks, RasmRhinoUserInterfaceObject* _Nonnull grip);

__attribute__((nothrow)) RasmRhinoStatus rasm_rhino_workspace_grip_remove(RasmRhinoSession* _Nonnull session, RasmRhinoUserInterfaceObject grip);
}

namespace rasm::rhino {

class Grips {
public:
    auto callbacks(RasmRhinoHandle handle) const noexcept -> std::optional<RasmRhinoUserInterfaceObjectCallbacks>;

    auto release(RasmRhinoHandle handle) noexcept -> void;
};

class Grip final : public CRhinoGripUserInterfaceObject {
public:
    Grip(std::weak_ptr<Grips> grips, RasmRhinoHandle handle, const ON_3dPoint& location)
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
        if (dispatch(RasmRhinoUserInterfaceObjectEventKindDrag, {.drag = std::bit_cast<RasmRhinoPoint>(point)}, point) == RasmRhinoStatusDeclined) {
            CRhinoGripUserInterfaceObject::OnDrag(point, mouse);
        }
    }

    void OnMouseWheel(const CRhinoMouseEventArgs& mouse, int delta) override {
        if (dispatch(RasmRhinoUserInterfaceObjectEventKindMouseWheel, {.mouse_wheel = delta}, GripLocation()) == RasmRhinoStatusDeclined) {
            CRhinoGripUserInterfaceObject::OnMouseWheel(mouse, delta);
        }
    }

private:
    auto dispatch(RasmRhinoUserInterfaceObjectEventKind kind, RasmRhinoUserInterfaceObjectInput input, const ON_3dPoint& location) -> RasmRhinoStatus {
        const std::shared_ptr<Grips> grips = grips_.lock();
        if (grips == nullptr) {
            return RasmRhinoStatusDeclined;
        }
        const RasmRhinoHandle handle = handle_;
        return grips->callbacks(handle)
            .transform([this, &grips, handle, kind, input, &location](const RasmRhinoUserInterfaceObjectCallbacks& callbacks) {
                auto answer = std::bit_cast<RasmRhinoPoint>(location);
                const RasmRhinoUserInterfaceObjectEvent event{.kind = kind, .input = input, .answer = &answer};
                const RasmRhinoStatus status = callbacks.on(callbacks.context, &event);
                if (!grips->callbacks(handle)) {
                    return RasmRhinoStatusMissing;
                }
                if (status == RasmRhinoStatusDone) {
                    SetGripLocation(std::bit_cast<ON_3dPoint>(answer));
                }
                return status;
            })
            .value_or(RasmRhinoStatusDeclined);
    }

    std::weak_ptr<Grips> grips_;
    RasmRhinoHandle handle_;
};

}
```

`Grips` stands for the grip state the session holds in a `std::shared_ptr`, whose pool keeps each grip's registration of its callbacks: `callbacks` copies them from a live slot, and `release` empties a slot, ending its registration, which calls `released`. A grip Rhino destroys (a closing document, `RemoveUserInterfaceObject`) frees its slot from its destructor through the `std::weak_ptr`, and once `rasm_rhino_close` destroyed the state, `lock` answers null and the grip calls nothing. A handler can call back into the face and remove this grip, ending `this` inside `on`, so `dispatch` holds the state through the call, reads the pool again after it, and touches `this` only while the slot lives, reporting `Missing` once it went. `OnDrag` and `OnMouseWheel` keep Rhino's handling on `Declined`, and the constructor turns on wheel events, which `rhinoSdkUserInterfaceObject.h` leaves off by default.
- Contexts pass to native code on `Done` alone, as an entry runs each check before its pool's `add`, which constructs the engine once a slot exists
- Refusals construct no engine and call no `released`, and `released` runs once after `Done`
- `on` returns `Done` where the handler answered and `Declined` where it left the event to Rhino, and the engine reads `answer` after `Done` alone

```csharp
using System.Runtime.CompilerServices;
using System.Runtime.InteropServices;
using System.Runtime.Versioning;
using Rhino.Geometry;

namespace Rasm.Rhino;

internal sealed record GripHandler(Func<RasmRhinoUserInterfaceObjectEvent, IO<Option<Point3d>>> Answer);

[SupportedOSPlatform("macos27.0")]
internal static unsafe class Grips {
    public static IO<RasmRhinoUserInterfaceObject> Add(uint document, Point3d location, GripHandler handler) =>
        Sdk.Register<GripHandler, RasmRhinoUserInterfaceObject>(
            location,
            handler,
            (session, context, grip) => NativeMethods.rasm_rhino_workspace_grip_add(session, document, location, new() { on = &On, released = &Sdk.Released, context = context }, grip),
            NativeMethods.rasm_rhino_workspace_grip_remove);

    [UnmanagedCallersOnly(CallConvs = [typeof(CallConvCdecl)])]
    private static RasmRhinoStatus On(void* context, RasmRhinoUserInterfaceObjectEvent* @event) =>
        Sdk.Dispatch<GripHandler>(context, handler =>
            from answer in handler.Answer(*@event)
            from status in answer.Match(
                Some: point => IO.lift(() => {
                    *@event->answer = point;
                    return RasmRhinoStatus.Done;
                }),
                None: () => IO.pure(RasmRhinoStatus.Declined))
            select status);
}
```

`RasmRhinoUserInterfaceObject`, `RasmRhinoUserInterfaceObjectEvent`, and `NativeMethods` come from `NativeMethods.g.cs`, with `RasmRhinoPoint` remapped to `Point3d`. ClangSharp types each callback field `delegate* unmanaged[Cdecl]<...>`, and `&On` and `&Sdk.Released` convert to that type alone where `CallConvs` names `CallConvCdecl`, as the platform default convention is another function pointer type in C#.
- `Sdk.Register` passes the handler as a `GCHandle<T>` context and frees it on any status but `Done`, and `released` frees it through `Sdk.Released`
- `Sdk.Register` holds the grip as a scoped resource whose release calls the removal entry, taking `Missing` as a grip Rhino destroyed
- `Sdk.Dispatch` runs the handler in one `Session.Run` answering `Declined` on failure, and `Sdk.Released` runs in one of its own
- Analyzer RASM2204 requires one `Session.Run` per `[UnmanagedCallersOnly]` body, as an exception leaving one aborts Rhino
- Callback fields hold function pointers alone, as disabled runtime marshalling refuses delegates and `[UnmanagedFunctionPointer]` types

## [07]-[SPANS_AND_TEXT]

Inputs of variable length cross as a pointer and a count from a C# span, and the entry turns each pair into a `std::span` in one `unsafe_buffer_usage` region at its top:

```cpp rhino
#include <concepts>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <functional>
#include <memory>
#include <span>
#include <utility>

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

typedef struct RasmRhinoMeshEdgeSlide {
    double min_edge_length;
    double amount;
    double smoothness;
} RasmRhinoMeshEdgeSlide;

__attribute__((nothrow)) RasmRhinoStatus
rasm_rhino_workspace_mesh_edges_slide(const void* _Nonnull mesh, const int32_t* _Nullable edges, size_t count, RasmRhinoMeshEdgeSlide slide, void* _Nullable* _Nonnull slid);
}

namespace rasm::rhino {

namespace {

enum class Refusal : std::uint8_t {
    Declined = RasmRhinoStatusDeclined,
    Missing = RasmRhinoStatusMissing,
    Invalid = RasmRhinoStatusInvalid,
    Outside = RasmRhinoStatusOutside,
    Mismatched = RasmRhinoStatusMismatched,
    Unsupported = RasmRhinoStatusUnsupported,
};

constexpr auto status_of(const std::expected<void, Refusal>& result) noexcept -> RasmRhinoStatus { return result ? RasmRhinoStatusDone : static_cast<RasmRhinoStatus>(result.error()); }

template <typename Owned, typename Out>
    requires std::assignable_from<Out&, Owned*>
auto status_of(std::expected<std::unique_ptr<Owned>, Refusal> result, Out& out) noexcept -> RasmRhinoStatus {
    return status_of(std::move(result).transform([&out](std::unique_ptr<Owned> owned) noexcept { out = owned.release(); }));
}

template <std::derived_from<ON_Object> Derived>
auto cast(const ON_Object& object) -> std::expected<std::reference_wrapper<const Derived>, Refusal> {
    const Derived* const derived = Derived::Cast(&object);
    return derived == nullptr ? std::unexpected{Refusal::Mismatched} : std::expected<std::reference_wrapper<const Derived>, Refusal>{*derived};
}

auto slide_edges(const ON_Mesh& mesh, std::span<const std::int32_t> edges, RasmRhinoMeshEdgeSlide slide) -> std::expected<std::unique_ptr<ON_Mesh>, Refusal> {
    if (edges.empty() || !std::in_range<int>(edges.size())) {
        return std::unexpected{Refusal::Outside};
    }
    ON_SimpleArray<int> indices{edges.size()};
    indices.Append(static_cast<int>(edges.size()), edges.data());
    RhinoMeshEdgeSlider slider{mesh, indices, slide.min_edge_length};
    auto slid = std::make_unique<ON_Mesh>();
    return slider.SlideAbsolute(*slid, slide.amount, slide.smoothness) ? std::expected<std::unique_ptr<ON_Mesh>, Refusal>{std::move(slid)} : std::unexpected{Refusal::Declined};
}

}

}

RasmRhinoStatus rasm_rhino_workspace_mesh_edges_slide(const void* _Nonnull mesh, const int32_t* _Nullable edges, size_t count, RasmRhinoMeshEdgeSlide slide, void* _Nullable* _Nonnull slid) noexcept {
#pragma clang unsafe_buffer_usage begin
    const std::span<const std::int32_t> indices{edges, count};
#pragma clang unsafe_buffer_usage end
    return rasm::rhino::status_of(
        rasm::rhino::cast<ON_Mesh>(*static_cast<const ON_Geometry*>(mesh)).and_then([indices, slide](const ON_Mesh& source) { return rasm::rhino::slide_edges(source, indices, slide); }), *slid);
}
```

`mesh` is the `const ON_Geometry*` RhinoCommon's `Interop.NativeGeometryConstPointer` returns, `cast` refuses `Mismatched` for geometry of another type, and `slid` receives a heap `ON_Mesh` that `Interop.CreateFromNativePointer` adopts as a `Mesh`. C# passes `edges` from a `fixed` span with `(nuint)span.Length`, and `RhinoMeshEdgeSlider` takes its edges as an `ON_SimpleArray<int>`, filled once from the span.
- Regions hold span constructions alone and sit in the `extern "C"` entry, as `custom-nullable-pointer` refuses a pointer parameter on every other function
- Null pointers with a zero count are an empty span, and an operation needing an element refuses `Outside` on one
- Outputs of variable length fill a RhinoCommon `InteropWrappers` container the caller owns and disposes, passed as `void* _Nonnull` (`SimpleArrayPoint3d` wraps an `ON_3dPointArray`, `SimpleArrayInt` an `ON_SimpleArray<int>`)
- Failure text never crosses, and Rhino text crosses as the `ON_wString` a `StringWrapper` owns (`NonConstPointer`), which RhinoCommon fills from C# UTF-16 as the UTF-32 `wchar_t` of macOS

## [08]-[THREADS]

Face entries run on their caller's thread, and the managed side picks the thread:
- C# calls `rasm-rhino` entries from an effect run on Rhino's main thread (`OnUiThread()`) or from a Rhino callback, so face code tests no thread
- Callbacks run where Rhino raises their event, its main thread for user interface objects and widgets, and a handler can enter the face again
- Watchers registered for headless documents or a headless application can run on another thread, as `rhinoSdkEventWatcher.h` states
- Renderers call `IRhRdkRenderSession` from their own thread, as `IRhRdkRenderWindow.h` states

Pools reached from Rhino's main thread alone take no lock, and a pool another thread reaches shares one type with its mutex, as `Registrations` does in `libs/cpp/rhino/events/state.hpp`:
- Locked members return a copy and destroy what they removed after the lock, so a `released` or handler entering the face again finds the mutex free
- `Pool` stays move-assignable, as `clear` exchanges the pool for an empty one under the lock and destroys the old one after it
