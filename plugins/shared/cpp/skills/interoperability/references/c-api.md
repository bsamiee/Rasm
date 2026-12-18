# [C_API]

Covers shared C declarations and their C++ resource implementations.

## [01]-[HEADER]

Declare types and ownership for all callers. The header uses Clang's nullability annotations. Keep client-specific projections in binding configuration.

```c
#pragma once
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#define IMAGE_NOEXCEPT noexcept
#else
#define IMAGE_NOEXCEPT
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
image_status image_create(const void* options, const uint8_t* _Nullable bytes, size_t count, image* _Nullable* _Nonnull out_image) IMAGE_NOEXCEPT;
void image_retain(image* handle) IMAGE_NOEXCEPT;
void image_release(image* handle) IMAGE_NOEXCEPT;
image_status image_observe(image* handle, image_changed changed, image_context_released released, void* _Nullable context, uint64_t* token) IMAGE_NOEXCEPT;
image_status image_unobserve(image* handle, uint64_t token) IMAGE_NOEXCEPT;
#pragma clang assume_nonnull end
#undef IMAGE_NOEXCEPT
#ifdef __cplusplus
}
#endif
```

`image_create` transfers a reference through `out_image` on success. `image_observe` adopts a nonnull context on success. The registration owns it until delivery has finished, then calls `released` once. The caller keeps ownership when registration fails.

- Invoke accepted one-shot completions exactly once, including cancellation. The completion ends ownership of its context
- Return detailed errors through an optional out parameter with a documented release operation. Thread-local diagnostics belong to the calling thread
- For interior pointers, specify both the lifetime of the owner and the operations that invalidate the pointed-to storage
- Use typed constants (`static const uint32_t`) to preserve integral width through importers
- Prefer C scalars and plain aggregates. Vector types, blocks, `long double`, and `__int128` depend on target ABI and importer support

## [02]-[IMPLEMENTATION]

Decode size-prefixed options from bytes over defaults. The caller supplies a readable size field at offset zero and storage for the advertised extent. Keep the parameter type stable for every supported extent.

```cpp
auto options_of(const void* raw) noexcept -> std::expected<image_options, image_status> {
    std::uint32_t size{};
    std::memcpy(&size, raw, sizeof(size));
    constexpr auto width_end = offsetof(image_options, width) + sizeof(image_options::width);
    constexpr auto height_end = offsetof(image_options, height) + sizeof(image_options::height);
    return require(size >= width_end && (size <= offsetof(image_options, height) || size >= height_end), image_status_invalid_argument)
        .transform([&] {
            image_options held{.size = size, .width = 0, .height = 1};
            std::memcpy(&held, raw, std::min<std::size_t>(size, sizeof(held)));
            return held;
        });
}
```

The shortest accepted prefix includes `width`. Intermediate sizes inside `height` fail. Append fields beyond the full previously published object size, including its padding. Treat the decoded object as a local value and normalize it before passing values to the core.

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

- Snapshot owning observer references under the lock and invoke them unlocked. The callback may run before registration returns, so the caller initializes its context before registering
- This removal prevents future snapshots. Earlier snapshots may still deliver concurrently, including after self-removal. The final reference drop invokes `released` on that thread for a nonnull context
- Keep caller-side context disposal in `released`. Retain the library handle across delivery since a callback can release the last external reference. A context release supplies no borrow of the handle
- Make callbacks nonthrowing at their source runtime. If a caller reevaluates registration state from a callback, publish that state before invoking foreign code
- If the API promises a drain, signal it once after all snapshots and callbacks finish. A callback may request its own removal and observe a separate drain asynchronously. Waiting for its own drain deadlocks
- Validate caller enum values against supported cases before converting them into domain types

## [03]-[VERSIONS]

Keep exported signatures and numeric constants stable for existing clients. Add entry points for incompatible signatures and negotiate capability before calling optional entries. Use size-prefixed options for append-only growth and keep old defaults. When client and native builds must match exactly, generate a shared ABI identifier and compare it before calling other functions.
