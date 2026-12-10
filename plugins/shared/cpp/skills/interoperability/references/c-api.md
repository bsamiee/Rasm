# [C_API]

Covers a freestanding C23 header that C++, binding generators, and Swift's Clang importer share, and the C++26 ownership and callback patterns behind it.

## [01]-[HEADER]

Headers state types, nullability, and ownership in C23, leaving single-client attributes to API notes or bindings:

```c
#pragma clang assume_nonnull begin
typedef enum image_status : uint32_t {
    image_status_success, image_status_invalid_argument, image_status_out_of_memory, image_status_failed
} image_status;
typedef struct image image;
typedef struct image_options { uint32_t size; uint32_t width; uint32_t height; } image_options;
typedef void (*image_changed)(void *_Nullable context, uint64_t generation);
typedef void (*image_context_released)(void *_Nullable context);
[[gnu::nothrow]] image_status image_create(const image_options *options, const uint8_t *_Nullable bytes, size_t count, image *_Nullable *_Nonnull out_image);
[[gnu::nothrow]] void image_retain(image *handle);
[[gnu::nothrow]] void image_release(image *handle);
[[gnu::nothrow]] image_status image_observe(image *handle, image_changed changed, image_context_released released, void *_Nullable context, uint64_t *token);
#pragma clang assume_nonnull end
```

Functions ending in `_create`, `_copy`, or `_retain` transfer one reference under Core Foundation's Create Rule, and `_release` ends it. Caller pointers are borrowed for the call, and returned interior pointers stay valid while the caller holds the owner. `image_observe` takes ownership of a non-null `context` on success alone and calls `released` once after the last `changed` callback.

- Completions of submitted work run once each, using a cancelled status at shutdown as the final use of their context in place of `released`
- Failures carrying prose write an error object to a nullable out parameter released by the caller, as thread-local state stays on its thread
- Aggregates cross by pointer opening with `size`, because passing structs by value across dynamic boundaries breaks older callers when fields grow

Header forms map to these client projections:

| [INDEX] | [FORM]                                                         | [RESULT]                                                           |
| :-----: | :------------------------------------------------------------- | :----------------------------------------------------------------- |
|  [01]   | `enum x : uint32_t`                                            | C# enum of `uint`, Swift struct of constants until API notes       |
|  [02]   | `enum __attribute__((flag_enum)) x : uint32_t`                 | C# `[Flags]` enum, Swift `OptionSet`                               |
|  [03]   | `swift_name`, `swift_attr`, `enum_extensibility`               | ClangSharp warning each; keep Swift customization in `.apinotes`   |
|  [04]   | `visibility`, `nonnull`, `warn_unused_result`, `[[nodiscard]]` | ClangSharp warnings and `.clang-tidy` bans; use export lists       |
|  [05]   | `CF_ENUM`, `CF_OPTIONS`                                        | ClangSharp failure, as Core Foundation headers need a hosted parse |
|  [06]   | `__counted_by` on a struct field                               | ClangSharp parse failure                                           |
|  [07]   | `long double`, `__int128`, vector, block                       | Uncompilable C# binding                                            |
|  [08]   | Aggregate aligned past its fields                              | C# layout of smaller alignment                                     |
|  [09]   | `#define X UINT32_C(4)`, `#define X 4`                         | Absent in Swift for the first, `Int32` for the second              |
|  [10]   | `static const uint32_t X = 4`                                  | Constant of its type in C# and Swift                               |
|  [11]   | Pointer to an incomplete `struct x`                            | Distinct C# type, `OpaquePointer` in Swift until API notes         |

## [02]-[IMPLEMENTATION]

Versioned option structs copy only the prefix stated by `given.size` into defaults, and intrusive reference counts release on an `acq_rel` transition to `1`:

```cpp
auto options_of(const image_options& given) noexcept -> image_options {
    image_options held{.size = sizeof(image_options), .width = 0, .height = 1};
    std::ranges::copy(std::as_bytes(std::span{&given, 1}).first(std::min<std::size_t>(given.size, sizeof(held))),
                      std::as_writable_bytes(std::span{&held, 1}).data());
    return held;
}

extern "C" auto image_retain(image* handle) noexcept -> void { handle->references.fetch_add(1, std::memory_order::relaxed); }

extern "C" auto image_release(image* handle) noexcept -> void {
    if (handle->references.fetch_sub(1, std::memory_order::acq_rel) == 1) delete handle;
}
```

Observer registration adopts caller context only after the final throwing allocation succeeds, while removal extracts the node before the lock unlocks so `released` runs outside the mutex:

```cpp
extern "C" auto image_observe(image* handle, image_changed changed, image_context_released released, void* context, std::uint64_t* token) noexcept -> image_status {
    return boundary([&]() -> std::expected<void, image_status> {
        auto observer = std::make_shared<Observer>(changed, released);
        const std::scoped_lock lock{handle->guard};
        const auto [slot, inserted] = handle->observers.try_emplace(handle->next_token, std::move(observer));
        if (!inserted) return std::unexpected{image_status_failed};
        slot->second->adopt(context);
        *token = handle->next_token++;
        return {};
    });
}

extern "C" auto image_unobserve(image* handle, std::uint64_t token) noexcept -> void {
    const auto extracted = [&] {
        const std::scoped_lock lock{handle->guard};
        return handle->observers.extract(token);
    }();
}
```

- Notifications copy `Observers` under `std::scoped_lock` and invoke callbacks outside it so a callback calling `image_unobserve` never deadlocks
- Read no member of `handle` after the first callback fires, as a callback may release the final reference on `handle`
- Library worker threads detach when a worker completion drops the last reference, as self-`join` throws `resource_deadlock_would_occur`
- Return an explicit status after enum switches over caller integers, as fixed underlying types permit unenumerated values without sanitizer traps

## [03]-[VERSIONS]

Clients published alongside their library compare a header digest before any operation:
1. Hash each header's bytes, then hash the sorted list of paths and file digests
2. Embed the digest in both library and client bindings from one build step, refusing mismatched digests on open

- `-compatibility_version` prevents nothing at load time, because `dyld` loads libraries older than the linked version
- Independent clients omit digest checks and rely on `size`-prefixed option structs, open enums, and new entry names for changed signatures
