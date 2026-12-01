# [C_ABI]

Covers C faces a library exports to another language, from header and bindings to the decisions each design makes.

## [01]-[FACE]

Face headers are plain C a binding generator and each unit of the library parse alike. One small face serves this file, owning byte buffers and telling observers what changed in one:

```c
#pragma once

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

#define NATIVE_VERSION UINT32_C(1)

typedef enum NativeStatus {
    NativeStatusSuccess,
    NativeStatusInvalidArgument,
    NativeStatusNotFound,
    NativeStatusOutOfRange,
} NativeStatus;

typedef struct NativeRange {
    uint64_t offset;
    uint64_t length;
} NativeRange;

typedef struct NativeBuffer NativeBuffer;

typedef struct NativeObserver {
    void (*_Nonnull changed)(void* _Nonnull context, NativeRange range);
    void (*_Nonnull released)(void* _Nonnull context);
    void* _Nonnull context;
} NativeObserver;

__attribute__((nothrow)) uint32_t native_version(void);

__attribute__((nothrow)) NativeStatus native_buffer_create(const uint8_t* _Nullable bytes, size_t count, NativeBuffer* _Nullable* _Nonnull buffer);

__attribute__((nothrow)) void native_buffer_destroy(NativeBuffer* _Nonnull buffer);

__attribute__((nothrow)) NativeStatus native_buffer_copy(const NativeBuffer* _Nonnull buffer, uint64_t offset, uint8_t* _Nullable bytes, size_t count);

__attribute__((nothrow)) NativeStatus native_buffer_find(const NativeBuffer* _Nonnull buffer, uint8_t value, uint64_t* _Nonnull offset);

__attribute__((nothrow)) NativeStatus native_buffer_fill(NativeBuffer* _Nonnull buffer, NativeRange range, uint8_t value);

__attribute__((nothrow)) NativeStatus native_buffer_observe(NativeBuffer* _Nonnull buffer, NativeObserver observer, uint64_t* _Nonnull token);

__attribute__((nothrow)) void native_buffer_unobserve(NativeBuffer* _Nonnull buffer, uint64_t token);

#ifdef __cplusplus
}
#endif
```

`NativeBuffer` stays incomplete in C, so a caller holds a `NativeBuffer*` it passes to each entry and never reads, and an internal header of the library defines it.
- Each header includes the freestanding C headers it names and at most one shared face header, which holds every type another face header reads
- Link options state exports, as no header does: `-exported_symbol,_<prefix>_*` on Darwin and a version script naming `<prefix>_*` on ELF
- Visibility stays default, as an `ld` export list keeps the global symbols it names and exports no symbol compiled hidden
- `nm -gU` on the built library lists entries alone
- Enumerations arrive holding any integer, so an entry decodes each through the switch `types.md` shows and refuses a value past its enumerators
- `-Wnullability-extension` reports qualifiers in C and C++ units, so they include a face as a system header, and Objective-C++ units as their own
- Use `references/attributes.md` for the attributes a face declaration carries

## [02]-[NAMES]

C has one scope for functions and enumerators, so each exported name starts with a prefix no other library takes, in the convention its project writes:

| [INDEX] | [CONVENTION]                      | [EXAMPLE]              | [TRADEOFF]                                                      |
| :-----: | :-------------------------------- | :--------------------- | :-------------------------------------------------------------- |
|  [01]   | `<prefix>_<object>_<verb>`        | `native_buffer_copy`   | One lowercase export pattern, types and entries told apart      |
|  [02]   | `<prefix>_<area>_<object>_<verb>` | `native_io_file_open`  | Areas keep one verb per object apart, names lengthen            |
|  [03]   | `<Prefix><Object><Verb>`          | `NativeBufferCopy`     | Matches Core Foundation and Win32, entries and types look alike |
|  [04]   | `<Prefix><Type>` for types        | `NativeBuffer`         | C# takes it unchanged                                           |
|  [05]   | `<prefix>_<type>_t` for types     | `native_buffer_t`      | POSIX reserves `_t`, and C# reads a lowercase type              |
|  [06]   | Enumeration name on enumerators   | `NativeStatusNotFound` | Enumerators share one scope, a generator strips it in C#        |
|  [07]   | `<PREFIX>_<NAME>` for macros      | `NATIVE_VERSION`       | Macros ignore scope, so the prefix is their one protection      |

- One convention holds across a library, so an export pattern, a generator option, and a reader each apply one rule
- Verbs tell an ownership transfer (`create`, `copy`, `destroy`) or its absence (`get`), as C has no other place to state one
- Entries wrapping one host or SDK function keep that function's verb, so a reader finds its contract

## [03]-[UNITS]

Units decode C arguments into C++ types, run one function returning an outcome, and lower that outcome onto the status:

```cpp objcxx
#include <algorithm>
#include <concepts>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <memory>
#include <ranges>
#include <span>
#include <type_traits>
#include <utility>
#include <vector>

extern "C" {

#define NATIVE_VERSION UINT32_C(1)

typedef enum NativeStatus {
    NativeStatusSuccess,
    NativeStatusInvalidArgument,
    NativeStatusNotFound,
    NativeStatusOutOfRange,
} NativeStatus;

typedef struct NativeBuffer NativeBuffer;

__attribute__((nothrow)) uint32_t native_version(void);

__attribute__((nothrow)) NativeStatus native_buffer_create(const uint8_t* _Nullable bytes, size_t count, NativeBuffer* _Nullable* _Nonnull buffer);

__attribute__((nothrow)) void native_buffer_destroy(NativeBuffer* _Nonnull buffer);

__attribute__((nothrow)) NativeStatus native_buffer_copy(const NativeBuffer* _Nonnull buffer, uint64_t offset, uint8_t* _Nullable bytes, size_t count);

__attribute__((nothrow)) NativeStatus native_buffer_find(const NativeBuffer* _Nonnull buffer, uint8_t value, uint64_t* _Nonnull offset);
}

struct NativeBuffer {
    std::vector<std::uint8_t> bytes;
};

namespace native {

namespace {

enum class Refusal : std::uint8_t {
    InvalidArgument = NativeStatusInvalidArgument,
    NotFound = NativeStatusNotFound,
    OutOfRange = NativeStatusOutOfRange,
};

constexpr auto status_of(const std::expected<void, Refusal>& result) noexcept -> NativeStatus { return result ? NativeStatusSuccess : static_cast<NativeStatus>(result.error()); }

template <typename Value>
    requires std::is_trivially_copyable_v<Value>
constexpr auto status_of(const std::expected<Value, Refusal>& result, Value& out) noexcept -> NativeStatus {
    return status_of(result.transform([&out](const Value& value) noexcept { out = value; }));
}

template <typename Owned, typename Out>
    requires std::assignable_from<Out&, Owned*>
auto status_of(std::expected<std::unique_ptr<Owned>, Refusal> result, Out& out) noexcept -> NativeStatus {
    return status_of(std::move(result).transform([&out](std::unique_ptr<Owned> owned) noexcept { out = owned.release(); }));
}

template <typename Element>
auto elements_of(Element* _Nullable first, std::size_t count) noexcept -> std::expected<std::span<Element>, Refusal> {
    if (count != 0 && first == nullptr) {
        return std::unexpected{Refusal::InvalidArgument};
    }
#pragma clang unsafe_buffer_usage begin
    return std::span<Element>{first, count};
#pragma clang unsafe_buffer_usage end
}

auto create(std::span<const std::uint8_t> bytes) -> std::unique_ptr<NativeBuffer> { return std::make_unique<NativeBuffer>(std::ranges::to<std::vector>(bytes)); }

auto copy(std::span<const std::uint8_t> source, std::uint64_t offset, std::span<std::uint8_t> destination) -> std::expected<void, Refusal> {
    if (offset > source.size() || destination.size() > source.size() - offset) {
        return std::unexpected{Refusal::OutOfRange};
    }
    std::ranges::copy(source.subspan(offset, destination.size()), destination.begin());
    return {};
}

auto find(std::span<const std::uint8_t> bytes, std::uint8_t value) -> std::expected<std::uint64_t, Refusal> {
    const auto found = std::ranges::find(bytes, value);
    return found != bytes.end() ? std::expected<std::uint64_t, Refusal>{static_cast<std::uint64_t>(std::ranges::distance(bytes.begin(), found))} : std::unexpected{Refusal::NotFound};
}

}

extern "C" uint32_t native_version() noexcept { return NATIVE_VERSION; }

extern "C" NativeStatus native_buffer_create(const uint8_t* _Nullable bytes, size_t count, NativeBuffer* _Nullable* _Nonnull buffer) noexcept {
    return status_of(elements_of(bytes, count).transform(create), *buffer);
}

extern "C" void native_buffer_destroy(NativeBuffer* _Nonnull buffer) noexcept { const std::unique_ptr<NativeBuffer> adopted{buffer}; }

extern "C" NativeStatus native_buffer_copy(const NativeBuffer* _Nonnull buffer, uint64_t offset, uint8_t* _Nullable bytes, size_t count) noexcept {
    return status_of(elements_of(bytes, count).and_then([buffer, offset](std::span<std::uint8_t> destination) { return copy(buffer->bytes, offset, destination); }));
}

extern "C" NativeStatus native_buffer_find(const NativeBuffer* _Nonnull buffer, uint8_t value, uint64_t* _Nonnull offset) noexcept {
    return status_of(find(buffer->bytes, value), *offset);
}

}
```

Blocks restate inside `extern "C"` the declarations their unit includes from the face header, so each compiles alone. Entries are defined `extern "C"` inside the library's namespace, as C linkage names one function from every namespace declaring it.
- `Refusal` gives each enumerator its status enumerator's value, so lowering is one `static_cast`, and success exists in the status alone
- Out parameters are references an entry binds through its `_Nonnull` pointer, written on success alone, so a refusal leaves their storage as it was
- Owned results release their `std::unique_ptr` into the out parameter, and the destroying entry adopts that pointer again, the one place it is deleted
- Exceptions end the process at a `noexcept` definition, as one unwinding through C or managed frames is undefined
- Callees that throw on a caller's input enter through one function that catches and refuses
- Refusals run before the first write, so each entry either completes or changes nothing

## [04]-[GENERATION]

`ClangSharpPInvokeGenerator` parses each face header as freestanding C17 for one target and writes one C# file of entries and types:

| [INDEX] | [OPTION]                                               | [EFFECT]                                                             |
| :-----: | :----------------------------------------------------- | :------------------------------------------------------------------- |
|  [01]   | `--language c --std c17`                               | Parses each header as C17, where the default is C++                  |
|  [02]   | `--additional -ffreestanding`                          | Reads `stddef.h` and `stdint.h` from clang's resource directory      |
|  [03]   | `--additional --target=<triple>`                       | Parses for the library's target, whatever the host                   |
|  [04]   | `--resource-directory <dir>`                           | Replaces the search for a clang of the generator's own LLVM major    |
|  [05]   | `--include-directory <dir>`                            | Resolves the shared face header other headers include                |
|  [06]   | `--config types=unix`                                  | Takes Unix type defaults, where the default follows the host         |
|  [07]   | `--config codegen=<level>`                             | Targets a .NET level, `default` its current LTS and `latest` its STS |
|  [08]   | `--generate disable-runtime-marshalling`               | Asks for `[assembly: DisableRuntimeMarshalling]`                     |
|  [09]   | `--generate helper-types`                              | Writes `NativeTypeNameAttribute` and assembly attributes             |
|  [10]   | `--generate generated-code=type`                       | Marks each generated type `[GeneratedCode]` in place of the assembly |
|  [11]   | `--generate macro-bindings`                            | Writes a value macro as a C# constant typed by its value             |
|  [12]   | `--generate enum-member-type-name=false`               | Strips the enumeration's name (`NativeStatus.Success`)               |
|  [13]   | `--generate file-scoped-namespaces`                    | Writes `namespace <name>;`                                           |
|  [14]   | `--exclude <Name> --remap <Name>=<Type>`               | Binds an aggregate or mask to a managed type of its layout           |
|  [15]   | `--namespace`, `--method-class-name`, `--library-path` | Names the namespace, the class of entries, the library               |
|  [16]   | `--with-access-specifier *=Internal`                   | Declares every generated member `internal`                           |

- Entries become `[DllImport("<library>", CallingConvention = CallingConvention.Cdecl, ExactSpelling = true)]` over blittable types
- `size_t` becomes `nuint`, and a function pointer field becomes `delegate* unmanaged[Cdecl]<...>`
- Binding assemblies declare `DisableRuntimeMarshalling` nowhere else, as a second one fails CS0579
- ClangSharp passes clang `-Wno-pragma-once-outside-header`, as each header is its parse's main file
- Headers holding a clang error are skipped, and each binding warning adds one to the generator's exit code
- Spellings the generator deprecates (`-c generate-*`, `latest-codegen`, `--libraryPath`, `--methodClassName`) warn at each run
- On macOS its `libclang.dylib` names Homebrew's `libzstd.1.dylib` by path, and `DYLD_FALLBACK_LIBRARY_PATH` names a folder holding another copy
- `dyld` searches that folder by leaf name, as the generator's ad hoc signature carries no hardened runtime
- Native code writes the fields of each generated struct, so CS0649 is off for the generated file alone
- C# declares no entry, aggregate, enumeration, or constant by hand, as the generated file holds each one the headers state

## [05]-[LAYOUT]

Aggregates standing for a type of the library or an SDK assert size, alignment, and each field offset against it, in the header converting them:

```cpp objcxx
#include <bit>
#include <cstddef>
#include <cstdint>
#include <type_traits>

extern "C" {

typedef struct NativeRange {
    uint64_t offset;
    uint64_t length;
} NativeRange;
}

namespace native {

struct Range {
    std::uint64_t offset;
    std::uint64_t length;
};

template <typename Face, typename Mirrored>
concept Mirrors = sizeof(Face) == sizeof(Mirrored) && alignof(Face) == alignof(Mirrored) && std::is_trivially_copyable_v<Face>;

static_assert(Mirrors<NativeRange, Range> && offsetof(NativeRange, offset) == offsetof(Range, offset) && offsetof(NativeRange, length) == offsetof(Range, length));

inline auto range_of(const NativeRange& face) noexcept -> Range { return std::bit_cast<Range>(face); }

}
```

`Range` stands for the type the library's C++ names, and `std::bit_cast` converts where both are trivially copyable.
- Types with a user-provided copy or destructor convert field by field, as `std::bit_cast` refuses them
- Fields take the fixed-width type of the field they stand for (`uint32_t` for `unsigned int`), and one stated as `float` stays `float`
- Types an SDK declares change with its release, and the assert fails the build in place of the first call reading a moved field
- Generated structs remapped to a managed type pass unconverted only where both state one layout in every release a product loads in

## [06]-[RESULTS]

Faces report failure one way across every entry:

| [INDEX] | [FORM]                           | [STATES]                           | [COST]                                                     |
| :-----: | :------------------------------- | :--------------------------------- | :--------------------------------------------------------- |
|  [01]   | Status return, out parameters    | Which failure, at the call         | Values leave through pointers, and C lets a caller drop it |
|  [02]   | `errno`-style last error         | Which failure, in a second read    | Later calls or a managed runtime overwrite it              |
|  [03]   | In-band sentinel (null, -1, NaN) | Failure alone, in the value itself | No reason, and one value is never a result                 |

- Status returns serve entries with more than one failure, and a sentinel serves a lookup whose only failure is absence
- Last errors need thread-local storage the caller reads before its next call, which `SetLastError = true` does for `DllImport`
- Statuses carry no text, and the caller's language words each failure beside the subject it holds
- Success is one enumerator, and every other names a response a caller gives

C# maps each status onto a result in one exhaustive switch, and success alone yields the value:

```csharp
namespace Native;

internal enum NativeStatus {
    Success,
    InvalidArgument,
    NotFound,
    OutOfRange,
}

internal enum Refusal {
    InvalidArgument,
    NotFound,
    OutOfRange,
}

internal abstract record Outcome<T> {
    internal sealed record Success(T Value) : Outcome<T>;

    internal sealed record Refused(Refusal Refusal) : Outcome<T>;
}

internal static class Statuses {
    extension(NativeStatus status) {
        public Outcome<T> ToOutcome<T>(T value) =>
            status switch {
                NativeStatus.Success => new Outcome<T>.Success(value),
                NativeStatus.InvalidArgument => new Outcome<T>.Refused(Refusal.InvalidArgument),
                NativeStatus.NotFound => new Outcome<T>.Refused(Refusal.NotFound),
                NativeStatus.OutOfRange => new Outcome<T>.Refused(Refusal.OutOfRange),
            };
    }
}
```

C# blocks of this file compile as one project, restating the generated declarations they read, and `NativeStatus` is one. A caller reads the entry's out parameter after the call and passes it as `value`.
- Switches naming every enumerator with no discard arm report CS8509 once the face adds one, and a discard arm would hide it
- CS8524 reports the same switch for integers outside every enumerator, which a discard arm alone answers, so it is off
- Integers no arm names throw `SwitchExpressionException`, so an entry returns enumerators alone
- Each C# call of an entry passes its status to `ToOutcome`, which stands in for the `warn_unused_result` a face declaration cannot carry

## [07]-[OWNERSHIP]

C states no transfer, so each pointer parameter takes one row, and its entry's verb or type tells which:

| [INDEX] | [PARAMETER]                            | [OWNER_AFTER]                                                      |
| :-----: | :------------------------------------- | :----------------------------------------------------------------- |
|  [01]   | `const T* _Nonnull`                    | Caller, the library reading it during the call alone               |
|  [02]   | `T* _Nonnull` out parameter            | Caller, whose storage the entry writes on success alone            |
|  [03]   | `T* _Nullable* _Nonnull` out parameter | Caller owns the object from success on, ended by its destroy entry |
|  [04]   | `T* _Nonnull` a destroy entry takes    | Library, which ends it                                             |
|  [05]   | `void* _Nonnull` callback context      | Library from success until its release entry, caller after refusal |
|  [06]   | Pointer an SDK lends                   | SDK, valid for the call receiving it                               |

Handles name an object across calls, and their form follows who can end it:

| [INDEX] | [HANDLE]                                      | [FITS]                                  | [COST]                                         |
| :-----: | :-------------------------------------------- | :-------------------------------------- | :--------------------------------------------- |
|  [01]   | Host object's pointer (`void*`)               | Object kept alive for the call          | No type, and nothing tells a stale one         |
|  [02]   | Opaque pointer (`NativeBuffer*`)              | Object its creator alone ends           | Use after destroy is undefined                 |
|  [03]   | Index with generation (`{index, generation}`) | Object a host or another caller can end | Lookup per entry, in a pool each entry reaches |
|  [04]   | Host identifier (serial, UUID)                | Object a host owns and can delete       | Host lookup per entry                          |

- One aggregate per kind of index handle keeps a caller from passing one kind for another, as a generator writes a type per C struct
- Generations starting at 1 make a zeroed handle (`default` in C#) name nothing, and a slot a later object took answers as missing
- Opaque pointers sit in a `SafeHandle`, which destroys once and after the last call in progress
- Finalizers run on a thread of their own, so a `SafeHandle` of a face bound to one thread releases only where `disposing` is true
- Managed owners a pointer depends on stay reachable through `GC.KeepAlive` after the call
- Use `references/memory.md` for a pool of generation handles

## [08]-[CALLBACKS]

Callbacks cross as a function pointer beside a `void*` context, and their form follows how long the library keeps them:

| [INDEX] | [FORM]                  | [LIFETIME]                             | [COST]                                                       |
| :-----: | :---------------------- | :------------------------------------- | :----------------------------------------------------------- |
|  [01]   | Entry and context       | Entry's own call                       | None, as the context ends with its caller's scope            |
|  [02]   | Entry, release, context | Until the library calls `released`     | One `released` on every path, closing included               |
|  [03]   | Registration token      | Until the caller passes the token back | Calls in flight elsewhere outlive removal with no `released` |

Registrations that both the observed object and its observer can end take a token and a release entry together:

```cpp objcxx
#include <algorithm>
#include <cstdint>
#include <expected>
#include <flat_map>
#include <memory>
#include <span>
#include <utility>
#include <vector>

extern "C" {

typedef enum NativeStatus {
    NativeStatusSuccess,
    NativeStatusInvalidArgument,
    NativeStatusNotFound,
    NativeStatusOutOfRange,
} NativeStatus;

typedef struct NativeRange {
    uint64_t offset;
    uint64_t length;
} NativeRange;

typedef struct NativeBuffer NativeBuffer;

typedef struct NativeObserver {
    void (*_Nonnull changed)(void* _Nonnull context, NativeRange range);
    void (*_Nonnull released)(void* _Nonnull context);
    void* _Nonnull context;
} NativeObserver;

__attribute__((nothrow)) void native_buffer_destroy(NativeBuffer* _Nonnull buffer);

__attribute__((nothrow)) NativeStatus native_buffer_fill(NativeBuffer* _Nonnull buffer, NativeRange range, uint8_t value);

__attribute__((nothrow)) NativeStatus native_buffer_observe(NativeBuffer* _Nonnull buffer, NativeObserver observer, uint64_t* _Nonnull token);

__attribute__((nothrow)) void native_buffer_unobserve(NativeBuffer* _Nonnull buffer, uint64_t token);
}

namespace native {

namespace {

class Observation {
public:
    explicit Observation(NativeObserver observer) noexcept
        : observer_{observer} {}

    Observation(const Observation&) = delete("an observation releases its context once");
    Observation(Observation&&) = delete("an observation releases its context once");
    auto operator=(const Observation&) -> Observation& = delete("an observation releases its context once");
    auto operator=(Observation&&) -> Observation& = delete("an observation releases its context once");

    ~Observation() { observer_.released(observer_.context); }

    auto notify(NativeRange range) const -> void { observer_.changed(observer_.context, range); }

private:
    NativeObserver observer_;
};

class Observers {
public:
    auto add(NativeObserver observer) -> std::uint64_t {
        next_ += 1;
        held_.emplace(next_, std::make_shared<const Observation>(observer));
        return next_;
    }

    auto remove(std::uint64_t token) -> void {
        if (const auto found = held_.find(token); found != held_.end()) {
            const std::shared_ptr<const Observation> ended = std::move(found->second);
            held_.erase(found);
        }
    }

    auto clear() -> void { const auto ended = std::exchange(held_, {}); }

    auto notify(NativeRange range) const -> void {
        const std::vector<std::uint64_t> tokens = held_.keys();
        for (const std::uint64_t token : tokens) {
            if (const std::shared_ptr<const Observation> observation = find(token)) {
                observation->notify(range);
            }
        }
    }

private:
    auto find(std::uint64_t token) const -> std::shared_ptr<const Observation> {
        const auto found = held_.find(token);
        return found != held_.end() ? found->second : nullptr;
    }

    std::flat_map<std::uint64_t, std::shared_ptr<const Observation>> held_;
    std::uint64_t next_{};
};

}

}

struct NativeBuffer {
    std::vector<std::uint8_t> bytes;
    std::shared_ptr<native::Observers> observers;
};

namespace native {

namespace {

enum class Refusal : std::uint8_t {
    InvalidArgument = NativeStatusInvalidArgument,
    NotFound = NativeStatusNotFound,
    OutOfRange = NativeStatusOutOfRange,
};

constexpr auto status_of(const std::expected<void, Refusal>& result) noexcept -> NativeStatus { return result ? NativeStatusSuccess : static_cast<NativeStatus>(result.error()); }

auto fill(NativeBuffer& buffer, NativeRange range, std::uint8_t value) -> std::expected<void, Refusal> {
    const std::span<std::uint8_t> bytes{buffer.bytes};
    if (range.offset > bytes.size() || range.length > bytes.size() - range.offset) {
        return std::unexpected{Refusal::OutOfRange};
    }
    std::ranges::fill(bytes.subspan(range.offset, range.length), value);
    const std::shared_ptr<const Observers> observers = buffer.observers;
    observers->notify(range);
    return {};
}

}

extern "C" void native_buffer_destroy(NativeBuffer* _Nonnull buffer) noexcept {
    const std::unique_ptr<NativeBuffer> adopted{buffer};
    adopted->observers->clear();
}

extern "C" NativeStatus native_buffer_fill(NativeBuffer* _Nonnull buffer, NativeRange range, uint8_t value) noexcept { return status_of(fill(*buffer, range, value)); }

extern "C" NativeStatus native_buffer_observe(NativeBuffer* _Nonnull buffer, NativeObserver observer, uint64_t* _Nonnull token) noexcept {
    *token = buffer->observers->add(observer);
    return NativeStatusSuccess;
}

extern "C" void native_buffer_unobserve(NativeBuffer* _Nonnull buffer, uint64_t token) noexcept { buffer->observers->remove(token); }

}
```

Handlers can call back into the face: one can observe, unobserve itself or another, or destroy the buffer while `notify` runs. `notify` reads tokens into a list of its own and looks each up again before its call, so an observer an earlier handler removed receives nothing, and the copied `std::shared_ptr` keeps a context alive until its call returns. `fill` holds `observers` through the calls and reads nothing of `buffer` after them, and `native_buffer_destroy` ends every registration, so `notify` finds none left.
- `remove` and `clear` finish their change before an `Observation` ends, so a `released` entering the face finds each container whole
- Destructors of `Observation` are the one caller of `released`, so it runs once, after the last call in flight
- Contexts pass to the library on success alone, so an entry runs each check before it stores one, and a refusal calls no `released`
- Callbacks asking for an answer return the status or take an out pointer in their event, and the library reads that answer after success alone

Managed callers pass static methods as function pointers and a handle of their delegate as context, and a disposable registration ends what it started:

```csharp
using System.Diagnostics;
using System.Runtime.CompilerServices;
using System.Runtime.InteropServices;
using Microsoft.Win32.SafeHandles;

[assembly: DisableRuntimeMarshalling]

namespace Native;

internal struct NativeBuffer;

internal struct NativeRange {
    public ulong offset;
    public ulong length;
}

internal unsafe struct NativeObserver {
    public delegate* unmanaged[Cdecl]<void*, NativeRange, void> changed;
    public delegate* unmanaged[Cdecl]<void*, void> released;
    public void* context;
}

internal static unsafe partial class NativeMethods {
    [LibraryImport("native")]
    [UnmanagedCallConv(CallConvs = [typeof(CallConvCdecl)])]
    public static partial void native_buffer_destroy(NativeBuffer* buffer);

    [LibraryImport("native")]
    [UnmanagedCallConv(CallConvs = [typeof(CallConvCdecl)])]
    public static partial NativeStatus native_buffer_observe(NativeBuffer* buffer, NativeObserver observer, ulong* token);

    [LibraryImport("native")]
    [UnmanagedCallConv(CallConvs = [typeof(CallConvCdecl)])]
    public static partial void native_buffer_unobserve(NativeBuffer* buffer, ulong token);
}

internal sealed unsafe class BufferHandle() : SafeHandleZeroOrMinusOneIsInvalid(ownsHandle: true) {
    public BufferHandle(NativeBuffer* created) : this() => SetHandle((nint)created);

    protected override bool ReleaseHandle() {
        NativeMethods.native_buffer_destroy((NativeBuffer*)handle);
        return true;
    }

    public T Call<T>(Func<nint, T> entry, T closed) {
        bool held = false;
        try {
            if (!IsClosed) {
                DangerousAddRef(ref held);
            }
            return held ? entry(handle) : closed;
        } finally {
            if (held) {
                DangerousRelease();
            }
        }
    }
}

internal sealed unsafe class Observation(BufferHandle buffer, ulong token) : IDisposable {
    public void Dispose() =>
        buffer.Call(
            pointer => {
                NativeMethods.native_buffer_unobserve((NativeBuffer*)pointer, token);
                return true;
            },
            closed: false);
}

internal static unsafe class Observers {
    public static Outcome<Observation> Observe(BufferHandle buffer, Action<NativeRange> changed) {
        GCHandle<object> context = new(changed);
        NativeStatus? status = null;
        try {
            (status, ulong token) = buffer.Call(
                pointer => {
                    ulong issued = 0;
                    NativeObserver observer = new() { changed = &Changed, released = &Released, context = (void*)GCHandle<object>.ToIntPtr(context) };
                    return (NativeMethods.native_buffer_observe((NativeBuffer*)pointer, observer, &issued), issued);
                },
                closed: (NativeStatus.NotFound, 0UL));
            return status.Value.ToOutcome(new Observation(buffer, token));
        } finally {
            if (status is not NativeStatus.Success) {
                context.Dispose();
            }
        }
    }

    [UnmanagedCallersOnly(CallConvs = [typeof(CallConvCdecl)])]
    private static void Changed(void* context, NativeRange range) =>
        Run(() => {
            if (GCHandle<object>.FromIntPtr((nint)context).Target is Action<NativeRange> changed) {
                changed(range);
            }
        });

    [UnmanagedCallersOnly(CallConvs = [typeof(CallConvCdecl)])]
    private static void Released(void* context) => Run(() => GCHandle<object>.FromIntPtr((nint)context).Dispose());

    private static void Run(Action body) {
        try {
            body();
        } catch (Exception failure) {
            Trace.TraceError(failure.ToString());
        }
    }
}
```

`LibraryImport` entries stand for the generated file's. ClangSharp types each callback field `delegate* unmanaged[Cdecl]<...>`, so `&Changed` converts to it only where `CallConvs` names `CallConvCdecl`, as the platform's default convention is another function pointer type in C#.
- `Observe` disposes its handle on every outcome but success, a throw included, and `Released` disposes it on success, so each context ends once
- Contexts are a `GCHandle<object>` whose target a type pattern tests, as `GCHandle<T>.FromIntPtr` trusts its caller for `T`
- Exceptions leaving an `[UnmanagedCallersOnly]` method end the process, so each such body is one call into a catch boundary
- `BufferHandle.Call` references its handle, so a `Dispose` from a handler or another thread destroys the buffer after the last call in progress
- Calls after that answer `closed` and enter no native code, so an `Observation` disposed after its buffer names no freed pointer
- Callback fields hold function pointers alone, as disabled runtime marshalling refuses delegates and `[UnmanagedFunctionPointer]` types

## [09]-[SPANS_AND_TEXT]

Values of variable length cross in the form their size and owner allow:

| [INDEX] | [FORM]                               | [FITS]                             | [COST]                                   |
| :-----: | :----------------------------------- | :--------------------------------- | :--------------------------------------- |
|  [01]   | Pointer and `size_t` count, read     | Input of any length                | None                                     |
|  [02]   | Pointer and `size_t` count, written  | Output of a size its caller knows  | Second entry answering an unknown size   |
|  [03]   | Object the caller destroys           | Output whose size the work decides | Copy into managed memory, one more owner |
|  [04]   | Container of a host both sides reach | Output a host type already holds   | Host type behind a `void*`               |
|  [05]   | Entry and context per element        | Output streamed or stopped early   | Call per element                         |

- `elements_of` takes the pointer itself beside its count and is the library's one `unsafe_buffer_usage` region, holding the span construction alone
- Entries pass it each pointer and count, arrays inside an aggregate included, and every helper takes the span it returns
- Null pointers with a nonzero count refuse, and null with a zero count is an empty span
- Elements of a C# span cross from a `fixed` block with `(nuint)span.Length`, and counts narrow in C++ after a `std::in_range` test
- Text crosses as `uint8_t` UTF-8 or `uint16_t` UTF-16 with a count, as `char` differs in signedness and `wchar_t` in width between targets
- UTF-16 is C#'s own encoding and crosses without a copy, where UTF-8 serves a library whose strings hold it

## [10]-[THREADS]

Faces state one thread contract, and the side that can meet it at least cost does:

| [INDEX] | [CONTRACT]                           | [FITS]                                | [COST]                                                 |
| :-----: | :----------------------------------- | :------------------------------------ | :----------------------------------------------------- |
|  [01]   | One thread, a host's main thread     | Host whose objects live on one thread | Caller routes each call there, and the face tests none |
|  [02]   | Any thread, one at a time per object | Objects with no state between them    | Caller serializes calls on one object                  |
|  [03]   | Any thread at once                   | State more than one thread shares     | Mutex beside the state, held across no callback        |

- Callbacks run on the thread that raised their event, and a handler can enter the face again from it
- State another thread reaches shares one type with its mutex, each field `guarded_by` it
- Locked members return a copy and destroy what they removed after the lock, so a `released` or handler entering the face finds the mutex free
- Clearing exchanges a container for an empty one under the lock and destroys the old one after it

## [11]-[VERSIONS]

Bindings and libraries deploy apart, so a face detects a mismatch before one side reads the other's layout:

| [INDEX] | [FORM]                                  | [DETECTS]                         | [COST]                                               |
| :-----: | :-------------------------------------- | :-------------------------------- | :--------------------------------------------------- |
|  [01]   | Header digest an opening entry compares | Any header edit, at one call      | Every other entry requires what that call returned   |
|  [02]   | Macro an opening entry compares         | Edits its author raised it for    | Changes that leave it as it was pass unseen          |
|  [03]   | Entry returning the library's macro     | Any difference its caller tests   | Callers that skip the test                           |
|  [04]   | Size or version field in each aggregate | Field added to one aggregate      | Entry reading each aggregate in more than one layout |
|  [05]   | Suffixed entry (`native_buffer_copy2`)  | Nothing, as both forms stay       | Entries no caller remains on                         |
|  [06]   | `SOVERSION` or Mach-O compatibility     | Difference, at load by the linker | Nothing for a library a runtime loads by name        |

- Digests come from the headers in both builds, as a definition the library compiles and a constant beside its generated bindings
- Digests of more than one header fold commutatively or follow a sorted list, as a file glob's order varies by build engine
- Products that bundle the library beside its bindings need one digest and one comparison, and a library other products load keeps old entries
- Aggregates mirroring an SDK depend on its release, so an opening entry compares the SDK's running version too

## [12]-[DECISIONS]

Designs answer each question before their first entry, and every entry follows the answer:

| [INDEX] | [QUESTION]                                         | [ANSWER_FROM]                                          |
| :-----: | :------------------------------------------------- | :----------------------------------------------------- |
|  [01]   | Which languages and generators parse the header    | Types, qualifiers, and attributes each of them accepts |
|  [02]   | Which prefix and naming convention                 | Project's names, and the export pattern they allow     |
|  [03]   | How many failures a caller tells apart             | Result form, and the status enumerators                |
|  [04]   | Who can end each object                            | Handle form per kind of object                         |
|  [05]   | What each pointer parameter transfers              | Ownership row, stated by verb and type                 |
|  [06]   | How long the library keeps a callback              | Callback form, and who ends it first                   |
|  [07]   | What a handler can do during its call              | State read again after each call out                   |
|  [08]   | Who knows each output's size                       | Span form per output                                   |
|  [09]   | Which threads call and which threads call back     | Thread contract, and where the mutex sits              |
|  [10]   | Who deploys the library and its bindings           | Version form                                           |
|  [11]   | Which aggregates stand for another library's types | Layout asserts, and the SDK version compared           |
