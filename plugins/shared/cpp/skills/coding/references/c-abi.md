# [C_ABI]

Covers C interfaces a library exports to another language, from header and units to the decisions each design makes.

## [01]-[HEADER]

Interface headers are plain C each binding generator and each unit of the library parse alike. One small interface serves this file, owning byte buffers and telling observers what changed in one:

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

`NativeBuffer` stays incomplete in C, so a caller holds a pointer it passes back and never reads.
- Headers include freestanding C headers (`<stddef.h>`, `<stdint.h>`) and other interface headers alone, as a generator parses each one with no hosted library
- Types more than one interface header reads sit in one shared header, recompiling every unit on each edit, or in a header per type
- Parameters and fields are fixed-width integers, `size_t`, `float`, `double`, enumerations, pointers, and aggregates of them
- `bool`, `char`, `long`, and `wchar_t` stay out, as their width, signedness, or managed mapping varies between targets
- Pointers take `_Nonnull` or `_Nullable` at each level, qualifiers Clang alone reads
- `-Wnullability-extension` reports both in C and C++ units, so they include the header as a system header, and Objective-C++ units as their own
- Link options state exports: `-exported_symbol,_<prefix>_*` on Darwin, a version script naming `<prefix>_*` on ELF, a `.def` file or `__declspec(dllexport)` on Windows
- Export lists keep the global symbols they name and export no symbol compiled hidden, so entries keep default visibility and `nm -gU` lists them alone
- Use `references/attributes.md` for the attributes an interface declaration takes

## [02]-[NAMES]

C has one scope for functions and enumerators, so each exported name starts with a prefix no other library takes, in the convention its project writes:

| [INDEX] | [CONVENTION]                      | [EXAMPLE]              | [TRADEOFF]                                                      |
| :-----: | :-------------------------------- | :--------------------- | :-------------------------------------------------------------- |
|  [01]   | `<prefix>_<object>_<verb>`        | `native_buffer_copy`   | One lowercase export pattern, types and entries told apart      |
|  [02]   | `<prefix>_<area>_<object>_<verb>` | `native_io_file_open`  | Areas keep one verb per object apart, names lengthen            |
|  [03]   | `<Prefix><Object><Verb>`          | `NativeBufferCopy`     | Matches Core Foundation and Win32, entries and types look alike |
|  [04]   | `<Prefix><Type>` for types        | `NativeBuffer`         | Managed languages take it unchanged                             |
|  [05]   | `<prefix>_<type>_t` for types     | `native_buffer_t`      | POSIX reserves `_t`, and bindings read a lowercase type         |
|  [06]   | Enumeration name on enumerators   | `NativeStatusNotFound` | Enumerators share one scope, a generator can strip it           |
|  [07]   | `<PREFIX>_<NAME>` for macros      | `NATIVE_VERSION`       | Macros ignore scope, so the prefix is their one protection      |

- Conventions hold across a library, so an export pattern, a generator option, and a reader each apply one rule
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
#include <flat_map>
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
    std::shared_ptr<native::Observers> observers = std::make_shared<native::Observers>();
};

namespace native {

namespace {

enum class Error : std::uint8_t {
    InvalidArgument = NativeStatusInvalidArgument,
    NotFound = NativeStatusNotFound,
    OutOfRange = NativeStatusOutOfRange,
};

constexpr auto status_of(const std::expected<void, Error>& result) noexcept -> NativeStatus { return result ? NativeStatusSuccess : static_cast<NativeStatus>(result.error()); }

template <typename Value>
    requires std::is_trivially_copyable_v<Value>
constexpr auto status_of(const std::expected<Value, Error>& result, Value& out) noexcept -> NativeStatus {
    return status_of(result.transform([&out](const Value& value) noexcept { out = value; }));
}

template <typename Owned, typename Out>
    requires std::assignable_from<Out&, Owned*>
auto status_of(std::expected<std::unique_ptr<Owned>, Error> result, Out& out) noexcept -> NativeStatus {
    return status_of(std::move(result).transform([&out](std::unique_ptr<Owned> owned) noexcept { out = owned.release(); }));
}

template <typename Element>
auto elements_of(Element* _Nullable first, std::size_t count) noexcept -> std::expected<std::span<Element>, Error> {
    if (count != 0 && first == nullptr) {
        return std::unexpected{Error::InvalidArgument};
    }
#pragma clang unsafe_buffer_usage begin
    return std::span<Element>{first, count};
#pragma clang unsafe_buffer_usage end
}

auto create(std::span<const std::uint8_t> bytes) -> std::unique_ptr<NativeBuffer> { return std::make_unique<NativeBuffer>(std::ranges::to<std::vector>(bytes)); }

auto copy(std::span<const std::uint8_t> source, std::uint64_t offset, std::span<std::uint8_t> destination) -> std::expected<void, Error> {
    if (offset > source.size() || destination.size() > source.size() - offset) {
        return std::unexpected{Error::OutOfRange};
    }
    std::ranges::copy(source.subspan(offset, destination.size()), destination.begin());
    return {};
}

auto find(std::span<const std::uint8_t> bytes, std::uint8_t value) -> std::expected<std::uint64_t, Error> {
    const auto found = std::ranges::find(bytes, value);
    return found != bytes.end() ? std::expected<std::uint64_t, Error>{static_cast<std::uint64_t>(std::ranges::distance(bytes.begin(), found))} : std::unexpected{Error::NotFound};
}

auto fill(NativeBuffer& buffer, NativeRange range, std::uint8_t value) -> std::expected<void, Error> {
    const std::span<std::uint8_t> bytes{buffer.bytes};
    if (range.offset > bytes.size() || range.length > bytes.size() - range.offset) {
        return std::unexpected{Error::OutOfRange};
    }
    std::ranges::fill(bytes.subspan(range.offset, range.length), value);
    const std::shared_ptr<const Observers> observers = buffer.observers;
    observers->notify(range);
    return {};
}

}

extern "C" uint32_t native_version() noexcept { return NATIVE_VERSION; }

extern "C" NativeStatus native_buffer_create(const uint8_t* _Nullable bytes, size_t count, NativeBuffer* _Nullable* _Nonnull buffer) noexcept {
    return status_of(elements_of(bytes, count).transform(create), *buffer);
}

extern "C" void native_buffer_destroy(NativeBuffer* _Nonnull buffer) noexcept {
    const std::unique_ptr<NativeBuffer> adopted{buffer};
    adopted->observers->clear();
}

extern "C" NativeStatus native_buffer_copy(const NativeBuffer* _Nonnull buffer, uint64_t offset, uint8_t* _Nullable bytes, size_t count) noexcept {
    return status_of(elements_of(bytes, count).and_then([buffer, offset](std::span<std::uint8_t> destination) { return copy(buffer->bytes, offset, destination); }));
}

extern "C" NativeStatus native_buffer_find(const NativeBuffer* _Nonnull buffer, uint8_t value, uint64_t* _Nonnull offset) noexcept { return status_of(find(buffer->bytes, value), *offset); }

extern "C" NativeStatus native_buffer_fill(NativeBuffer* _Nonnull buffer, NativeRange range, uint8_t value) noexcept { return status_of(fill(*buffer, range, value)); }

extern "C" NativeStatus native_buffer_observe(NativeBuffer* _Nonnull buffer, NativeObserver observer, uint64_t* _Nonnull token) noexcept {
    *token = buffer->observers->add(observer);
    return NativeStatusSuccess;
}

extern "C" void native_buffer_unobserve(NativeBuffer* _Nonnull buffer, uint64_t token) noexcept { buffer->observers->remove(token); }

}
```

One unit implements every entry of the header, and restates its declarations inside `extern "C"` to compile alone. Entries are defined `extern "C"` inside the library's namespace, as C linkage names one function from every namespace declaring it.
- `Error` gives each enumerator its status enumerator's value, so lowering is one `static_cast`, and success exists in the status alone
- Out parameters are references an entry binds through its `_Nonnull` pointer, written on success alone, so a failure leaves their storage as it was
- Owned results release their `std::unique_ptr` into the out parameter, and the destroying entry adopts that pointer again, the one place it is deleted
- Default member initializers construct what an entry dereferences, so no path creates a buffer without its observers
- `elements_of` takes the pointer itself beside its count and holds the library's one `unsafe_buffer_usage` region, the span construction alone
- Definitions state `noexcept`, which a call that throws turns into `std::terminate`, as an exception unwinding through C or managed frames is undefined
- Callees that throw on a caller's input enter through one function that catches and returns an error
- Checks run before the first write, so each entry either completes or changes nothing

## [04]-[LAYOUT]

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

template <typename Interface, typename Mirrored>
concept Mirrors = sizeof(Interface) == sizeof(Mirrored) && alignof(Interface) == alignof(Mirrored) && std::is_trivially_copyable_v<Interface>;

static_assert(Mirrors<NativeRange, Range> && offsetof(NativeRange, offset) == offsetof(Range, offset) && offsetof(NativeRange, length) == offsetof(Range, length));

inline auto range_of(const NativeRange& range) noexcept -> Range { return std::bit_cast<Range>(range); }

}
```

`Range` stands for the type the library's C++ names, and `std::bit_cast` converts where both are trivially copyable.
- Types with a user-provided copy or destructor convert field by field, as `std::bit_cast` rejects them
- Fields take the fixed-width type of the field they stand for (`uint32_t` for `unsigned int`), and one stated as `float` stays `float`
- Types an SDK declares change with its release, and the assert fails the build in place of the first call reading a moved field

## [05]-[RESULTS]

Interfaces report failure one way across every entry:

| [INDEX] | [FORM]                           | [STATES]                           | [COST]                                                     |
| :-----: | :------------------------------- | :--------------------------------- | :--------------------------------------------------------- |
|  [01]   | Status return, out parameters    | Which failure, at the call         | Values leave through pointers, and C lets a caller drop it |
|  [02]   | `errno`-style last error         | Which failure, in a second read    | Later calls or a managed runtime overwrite it              |
|  [03]   | In-band sentinel (null, -1, NaN) | Failure alone, in the value itself | No reason, and one value is never a result                 |

- Status returns serve entries with more than one failure, and a sentinel serves a lookup whose only failure is absence
- Last errors a library keeps per thread need an entry of their own, called next, as a managed runtime can overwrite one between calls
- Statuses hold no text, and the caller's language words each failure beside the subject it holds
- Success is one enumerator, and every other names a response a caller gives
- Callers map a status in one exhaustive switch, so an enumerator the interface adds reports at each caller
- Enumerations arrive holding any integer, so an entry decodes each through an exhaustive switch and returns an error for a value past its enumerators

## [06]-[OWNERSHIP]

C states no transfer, so each pointer parameter takes one row, and its entry's verb or type tells which:

| [INDEX] | [PARAMETER]                            | [OWNER_AFTER]                                                      |
| :-----: | :------------------------------------- | :----------------------------------------------------------------- |
|  [01]   | `const T* _Nonnull`                    | Caller, the library reading it during the call alone               |
|  [02]   | `T* _Nonnull` out parameter            | Caller, whose storage the entry writes                             |
|  [03]   | `T* _Nullable* _Nonnull` out parameter | Caller owns the object from success on, ended by its destroy entry |
|  [04]   | `T* _Nonnull` a destroy entry takes    | Library, which ends it                                             |
|  [05]   | `void* _Nonnull` callback context      | Library from success until its release entry, caller after failure |
|  [06]   | Pointer an SDK lends                   | SDK, valid for the call receiving it                               |

Handles name an object across calls, and their form follows who can end it:

| [INDEX] | [HANDLE]                                      | [FITS]                                  | [COST]                                         |
| :-----: | :-------------------------------------------- | :-------------------------------------- | :--------------------------------------------- |
|  [01]   | Host object's pointer (`void*`)               | Object kept alive for the call          | No type, and nothing tells a stale one         |
|  [02]   | Opaque pointer (`NativeBuffer*`)              | Object its creator alone ends           | Use after destroy is undefined                 |
|  [03]   | Index with generation (`{index, generation}`) | Object a host or another caller can end | Lookup per entry, in a pool each entry reaches |
|  [04]   | Host identifier (serial, UUID)                | Object a host owns and can delete       | Host lookup per entry                          |

- One aggregate per kind of index handle keeps a caller from passing one kind for another, as a generator writes a type per C struct
- Use `references/memory.md` for a pool of generation handles

## [07]-[CALLBACKS]

Callbacks cross as a function pointer beside a `void*` context, and their form follows how long the library keeps them:

| [INDEX] | [FORM]                  | [LIFETIME]                             | [COST]                                                       |
| :-----: | :---------------------- | :------------------------------------- | :----------------------------------------------------------- |
|  [01]   | Entry and context       | Entry's own call                       | None, as the context ends with its caller's scope            |
|  [02]   | Entry, release, context | Until the library calls `released`     | One `released` on every path, closing included               |
|  [03]   | Registration token      | Until the caller passes the token back | Calls in flight elsewhere outlive removal with no `released` |

Registrations that both the observed object and its observer can end take a token and a release entry together, as `Observers` does. Handlers can call back into the interface: one can observe, unobserve itself or another, or destroy the buffer while `notify` runs.
- `notify` reads tokens into a list of its own and looks each up again before its call, so an observer an earlier handler removed receives nothing
- Copied `std::shared_ptr` observations keep a context alive until its call returns
- `fill` holds `observers` through the calls and reads nothing of `buffer` after them, and `native_buffer_destroy` ends every registration, so `notify` finds none left
- `remove` and `clear` finish their change before an `Observation` ends, so a `released` entering the interface finds each container whole
- Destructors of `Observation` are the one caller of `released`, so it runs once, after the last call in flight
- Contexts pass to the library on success alone, so an entry runs each check before it stores one, and a failure calls no `released`
- Callbacks asking for an answer return the status or take an out pointer in their event, and the library reads that answer after success alone

## [08]-[SPANS_AND_TEXT]

Values of variable length cross in the form their size and owner allow:

| [INDEX] | [FORM]                               | [FITS]                             | [COST]                                   |
| :-----: | :----------------------------------- | :--------------------------------- | :--------------------------------------- |
|  [01]   | Pointer and `size_t` count, read     | Input of any length                | None                                     |
|  [02]   | Pointer and `size_t` count, written  | Output of a size its caller knows  | Second entry answering an unknown size   |
|  [03]   | Object the caller destroys           | Output whose size the work decides | Copy into managed memory, one more owner |
|  [04]   | Container of a host both sides reach | Output a host type already holds   | Host type behind a `void*`               |
|  [05]   | Entry and context per element        | Output streamed or stopped early   | Call per element                         |

- Entries pass `elements_of` each pointer and count, arrays inside an aggregate included, and every helper takes the span it returns
- Null pointers with a nonzero count are an error, and null with a zero count is an empty span
- Counts narrow in C++ after a `std::in_range` test
- Text crosses as `uint8_t` UTF-8 or `uint16_t` UTF-16 with a count, the encoding its caller's strings hold crossing without a copy

## [09]-[THREADS]

Interfaces state one thread contract, and the side that can meet it at least cost does:

| [INDEX] | [CONTRACT]                           | [FITS]                                | [COST]                                               |
| :-----: | :----------------------------------- | :------------------------------------ | :--------------------------------------------------- |
|  [01]   | One thread, a host's main thread     | Host whose objects live on one thread | Caller routes each call there, and no entry tests it |
|  [02]   | Any thread, one at a time per object | Objects with no state between them    | Caller serializes calls on one object                |
|  [03]   | Any thread at once                   | State more than one thread shares     | Mutex beside the state, held across no callback      |

- `native_buffer` entries take the second contract: a caller serializes calls on one buffer, its destroy included, and `Observers` holds no mutex
- Each callback states the thread it is delivered on, and its handler can enter the interface again from that thread
- Events a host raises off its main thread reach a main-thread callee through the main queue, as a blocking hop deadlocks while that thread waits
- Answers a host needs at once off its callee's thread take the host's default
- Objects a host is dispatching retire to the main queue and stay held while a callback runs, as a destructor inside the dispatch ends its receiver
- State another thread reaches shares one type with its mutex, each field `guarded_by` it
- Locked members return a copy and destroy what they removed after the lock, so a `released` or handler entering the interface finds the mutex free
- Clearing exchanges a container for an empty one under the lock and destroys the old one after it

## [10]-[VERSIONS]

Bindings and libraries deploy apart, so an interface detects a mismatch before one side reads the other's layout:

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

## [11]-[DECISIONS]

Designs answer each question before their first entry, and every entry follows the answer:

| [INDEX] | [QUESTION]                                         | [ANSWER_FROM]                                          |
| :-----: | :------------------------------------------------- | :----------------------------------------------------- |
|  [01]   | Which languages and generators parse the header    | Types, qualifiers, and attributes each of them accepts |
|  [02]   | Which prefix and naming convention                 | Project's names, and the export pattern they allow     |
|  [03]   | How many failures a caller tells apart             | Result form, and the status enumerators                |
|  [04]   | What an exhausted allocation does inside an entry  | Process end at `noexcept`, or a status a catch returns |
|  [05]   | Who can end each object                            | Handle form per kind of object                         |
|  [06]   | What each pointer parameter transfers              | Ownership row, stated by verb and type                 |
|  [07]   | How long the library keeps a callback              | Callback form, and who ends it first                   |
|  [08]   | What a handler can do during its call              | State read again after each call out                   |
|  [09]   | Who knows each output's size                       | Span form per output                                   |
|  [10]   | Which threads call and which threads call back     | Thread contract, and where the mutex sits              |
|  [11]   | Who deploys the library and its bindings           | Version form                                           |
|  [12]   | Which aggregates stand for another library's types | Layout asserts, and the SDK version compared           |

- Use `dotnet:coding` for generated C# bindings, handles, callbacks, and statuses over an interface
