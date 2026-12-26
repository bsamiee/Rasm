# [C_API]

Covers shared C declarations and their C++ resource implementations.

## [01]-[HEADER]

Declare types and ownership for all callers. The header uses Clang's nullability annotations. Projections another reader refuses go in binding configuration.

```c
#pragma once
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif
#pragma clang assume_nonnull begin

typedef enum image_status : uint32_t { image_status_success = 0, image_status_invalid_argument = 1, image_status_out_of_memory = 2, image_status_failed = 3 } image_status;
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

`image_create` borrows `count` bytes for the call and accepts a null address for zero bytes. Success writes one owned reference to `out_image`. Failure leaves it unchanged. Keep a live reference for each call. `image_retain` adds one and `image_release` consumes one.

`image_observe` writes a token and adopts a non-null `context` on success. It calls `released` exactly once after the last delivery using that context. A null context needs no release. On failure the caller keeps the context and the token slot stays unchanged.

- When a one-shot completion ends context ownership, invoke it exactly once for every accepted request, including cancellation
- Return detailed errors through an optional out parameter with a documented release operation. Thread-local diagnostics belong to the calling thread
- For interior pointers, specify both the lifetime of the owner and the operations that invalidate the pointed-to storage
- Use typed constants (`static const uint32_t`) to preserve integral width through importers
- Prefer C scalars and plain aggregates. Vector types, blocks, `long double`, and `__int128` depend on target ABI and importer support

## [02]-[IMPLEMENTATION]

Decode size-prefixed options from bytes over defaults. The caller supplies a readable size field at offset zero and storage for the advertised extent.

```cpp
auto options_of(const void* raw) noexcept -> std::expected<image_options, image_status> {
    std::uint32_t size{};
    std::memcpy(&size, raw, sizeof(size));
    constexpr auto minimum = offsetof(image_options, height);
    return require(size == minimum || size >= sizeof(image_options), image_status_invalid_argument)
        .transform([&] {
            image_options held{.size = 0, .width = 0, .height = 1};
            std::memcpy(&held, raw, std::min<std::size_t>(size, sizeof(held)));
            return held;
        });
}
```

`minimum` is the supported older size, which ends at `width`. Reject incomplete fields and add new fields beyond all bytes of an older layout, including tail padding. Read through byte copies because an old caller can allocate less than the current aggregate. Use `boost::intrusive_ref_counter` for counted handles.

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

`image_create` constructs `boost::intrusive_ptr<image>{new image}` to add the first reference. Detach it into the output as the final successful step.

Insert the observer before adopting the context. Issue each token at most once per handle. Removal is idempotent and drops the extracted node after unlocking.

```cpp
template <std::invocable Work>
auto image_boundary(Work&& work) noexcept -> image_status try {
    return std::invoke(std::forward<Work>(work)).error_or(image_status_success);
} catch (const std::bad_alloc&) {
    return image_status_out_of_memory;
} catch (...) {
    return image_status_failed;
}

extern "C" auto image_observe(image* handle, image_changed changed, image_context_released released, void* context, std::uint64_t* token) noexcept
    -> image_status {
    return image_boundary([&] {
        auto observer = std::make_shared<Observer>(changed, std::unique_ptr<void, image_context_released>{nullptr, released});
        const std::scoped_lock lock{handle->guard};
        return require(handle->last_token < std::numeric_limits<std::uint64_t>::max(), image_status_failed)
            .transform([&] {
                const auto slot = handle->observers.try_emplace(handle->last_token + 1U, std::move(observer)).first;
                slot->second->context.reset(context);
                *token = ++handle->last_token;
            });
    });
}

extern "C" auto image_unobserve(image* handle, std::uint64_t token) noexcept -> image_status {
    return image_boundary([&] -> std::expected<void, image_status> {
        std::unique_lock lock{handle->guard};
        const auto removed = handle->observers.extract(token);
        lock.unlock();
        return {};
    });
}
```

- The header requires a live handle, both callback functions and writable token storage. Neither callback may unwind through C
- Copy observer references under the lock and invoke them unlocked. Callbacks can remove themselves
- Concurrent emitters can deliver before `image_observe` returns, so callers initialize the context before registering
- Concurrent emitters can call the same observer. A prior snapshot can deliver after `image_unobserve` succeeds, even for self-removal
- `released` runs on the thread dropping the final observer reference, including during handle destruction
- Retain the handle across delivery, since a callback can release the last external reference. Releasing a context supplies no borrow of the handle
- Keep worker storage alive until completion and join from an owner outside the worker. Reserve any storage required by teardown at creation
- Validate caller enum values against supported cases before converting them into domain types

## [03]-[VERSIONS]

Keep exported signatures and numeric constants stable for existing clients. Add entry points for incompatible signatures and negotiate capability before calling optional entries. Use size-prefixed options for append-only growth and keep old defaults. When client and native builds must match exactly, generate a shared ABI identifier and compare it before calling other functions.
