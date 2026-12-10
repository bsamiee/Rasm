# [C_API]

Covers a freestanding C23 header that C++, binding generators, and Swift's Clang importer share, and the C++26 ownership and callback patterns behind it.

## [01]-[HEADER]

Headers state types, nullability, and ownership in C23, leaving single-client attributes to API notes or bindings:

```c
#pragma once
#include <stdint.h>
#include <stddef.h>

#ifdef __cplusplus
extern "C" {
#endif
#pragma clang assume_nonnull begin

typedef enum image_status : uint32_t {
    image_status_success,
    image_status_invalid_argument,
    image_status_out_of_memory,
    image_status_failed,
} image_status;
typedef struct image image;

typedef struct image_options {
    uint32_t size;
    uint32_t width;
    uint32_t height;
} image_options;

typedef void (*image_changed)(void* _Nullable context, uint64_t generation);
typedef void (*image_context_released)(void* _Nullable context);
[[gnu::nothrow]] image_status
image_create(const image_options* options, const uint8_t* _Nullable bytes, size_t count, image* _Nullable* _Nonnull out_image);
[[gnu::nothrow]] void image_retain(image* handle);
[[gnu::nothrow]] void image_release(image* handle);
[[gnu::nothrow]] image_status
image_observe(image* handle, image_changed changed, image_context_released released, void* _Nullable context, uint64_t* token);
[[gnu::nothrow]] image_status image_unobserve(image* handle, uint64_t token);
#pragma clang assume_nonnull end
#ifdef __cplusplus
}
#endif
```

Functions ending in `_create`, `_copy`, or `_retain` transfer one reference under Core Foundation's Create Rule, and `_release` ends it. Caller pointers are borrowed for the call. Returned interior pointers depend on ownership and storage invalidation rules. `image_observe` takes ownership of a non-null `context` on success alone and calls `released` once for that context after the last `changed` callback.

- Completions of submitted work run once each, using a cancelled status at shutdown as the final use of their context in place of `released`
- Failures carrying prose write an error object to a nullable out parameter released by the caller, as thread-local state stays on its thread
- Independent clients use size-prefixed option structs when fields can grow; same-release bindings need no compatibility adapters

Check projections under the selected importer and generator configuration:

| [INDEX] | [FORM]                                                         | [RESULT]                                                         |
| :-----: | :------------------------------------------------------------- | :--------------------------------------------------------------- |
|  [01]   | `enum x : uint32_t`                                            | C# enum of `uint`, Swift struct of constants until API notes     |
|  [02]   | `enum __attribute__((flag_enum)) x : uint32_t`                 | Repository-patched ClangSharp `[Flags]`, Swift `OptionSet`       |
|  [03]   | `swift_name`, `swift_attr`, `enum_extensibility`               | ClangSharp warning each; keep Swift customization in `.apinotes` |
|  [04]   | `visibility`, `nonnull`, `warn_unused_result`, `[[nodiscard]]` | ClangSharp warnings and `.clang-tidy` bans; use export lists     |
|  [05]   | `CF_ENUM`, `CF_OPTIONS`                                        | Requires a hosted Core Foundation parse                          |
|  [06]   | `__counted_by` on a struct field                               | Clang dialect and bounds attributes must support field form      |
|  [07]   | `long double`, `__int128`, vector, block                       | Target-specific ABI; use C scalar or aggregate instead           |
|  [08]   | Aggregate aligned past its fields                              | Verify native and managed alignment before passing by value      |
|  [09]   | `#define X UINT32_C(4)`, `#define X 4`                         | Absent in Swift for the first, `Int32` for the second            |
|  [10]   | `static const uint32_t X = 4`                                  | Constant of its type in C# and Swift                             |
|  [11]   | Pointer to an incomplete `struct x`                            | Distinct C# type, `OpaquePointer` in Swift until API notes       |

## [02]-[IMPLEMENTATION]

For independently versioned clients, decode option bytes over defaults only after validating a complete supported prefix. The caller supplies readable storage for the stated size. Avoid references to the current C++ aggregate when old clients allocate less storage.

```cpp
auto options_of(std::span<const std::byte> bytes) noexcept -> std::expected<image_options, image_status> {
    constexpr auto minimum = offsetof(image_options, height);
    return require(bytes.size() == minimum || bytes.size() >= sizeof(image_options), image_status_invalid_argument)
        .transform([&] {
            image_options held{.height = 1U};
            std::ranges::copy(bytes.first(std::min(bytes.size(), sizeof(held))),
                              std::as_writable_bytes(std::span{&held, 1}).begin());
            return held;
        });
}
```

Constant `minimum` represents the prior layout ending at `width`; decode the size field into the byte span before calling `options_of`. Use `boost::intrusive_ref_counter` for counted handles:

```cpp
struct Observer {
    image_changed changed;
    std::unique_ptr<void, image_context_released> context;
};

struct image : boost::intrusive_ref_counter<image> {
    std::mutex guard;
    std::map<std::uint64_t, std::shared_ptr<Observer>> observers;
    std::uint64_t last_token{};
};

extern "C" auto image_retain(image* handle) noexcept -> void { intrusive_ptr_add_ref(handle); }

extern "C" auto image_release(image* handle) noexcept -> void { intrusive_ptr_release(handle); }
```

Counters start at 0, so `image_create` transfers `boost::intrusive_ptr<image>{new image}.detach()` through its output on success.

Registration adopts the caller's context after insertion succeeds; removal extracts the node under the lock and destroys it after. Tokens cannot wrap onto a live registration:

```cpp
extern "C" auto image_observe(image* handle, image_changed changed, image_context_released released, void* context, std::uint64_t* token) noexcept
    -> image_status {
    return boundary([&] {
        return require(handle != nullptr && changed != nullptr && released != nullptr && token != nullptr, image_status_invalid_argument)
            .and_then([&] {
                auto observer = std::make_shared<Observer>(changed, std::unique_ptr<void, image_context_released>{nullptr, released});
                const std::scoped_lock lock{handle->guard};
                return require(handle->last_token < std::numeric_limits<std::uint64_t>::max(), image_status_failed)
                    .transform([&] {
                        const auto slot = handle->observers.try_emplace(handle->last_token + 1U, std::move(observer)).first;
                        slot->second->context.reset(context);
                        *token = ++handle->last_token;
                    });
            });
    });
}

extern "C" auto image_unobserve(image* handle, std::uint64_t token) noexcept -> image_status {
    return boundary([&] {
        return require(handle != nullptr, image_status_invalid_argument).transform([&] {
            const auto removed = [&] {
                const std::scoped_lock lock{handle->guard};
                return handle->observers.extract(token);
            }();
        });
    });
}
```

- Notifications copy `observers` under the lock and call back outside it, so a callback can call `image_unobserve`
- Callback implementations contain exceptions at the foreign ABI
- Copied observers can still run after `image_unobserve` returns, so callers free `context` in `released` alone
- Notifications retain the handle until their last use, as a callback can release the caller's last reference
- Worker teardown runs on an owner that can join, with storage and callbacks retained until completion; a worker cannot join itself
- Enumerations of a fixed underlying type hold any caller integer, so each lookup over one returns a status for an unlisted value

## [03]-[VERSIONS]

Clients published alongside their library compare a header digest before any operation:
1. Hash each header's bytes, then hash the sorted list of paths and file digests
2. Embed the digest in both library and client bindings from one build step, refusing mismatched digests on open

- `-compatibility_version` states the version required by linked clients; dyld rejects libraries below the requirement
- Independent clients omit digest checks and rely on `size`-prefixed option structs, open enums, and new entry names for changed signatures
