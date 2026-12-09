# [C_API]

Covers a C API that C++, a binding generator, and Swift's Clang importer read from one header, and the C++ functions behind it.

## [01]-[HEADER]

Headers state types, nullability, and ownership in C, and leave annotations one client alone reads to its API notes or binding:

```c
#pragma once

#include <stddef.h>
#include <stdint.h>

#ifdef IMAGE_BUILD
#define IMAGE_API __attribute__((visibility("default"), nothrow))
#else
#define IMAGE_API __attribute__((nothrow))
#endif

#ifdef __cplusplus
extern "C" {
#endif

#pragma clang assume_nonnull begin

typedef enum ImageStatus : uint32_t {
    ImageStatusSuccess,
    ImageStatusInvalidArgument,
    ImageStatusOutOfMemory,
    ImageStatusFailed
} ImageStatus;

typedef struct Image Image;

typedef struct ImageOptions {
    uint32_t size;
    uint32_t width;
    uint32_t height;
} ImageOptions;

typedef void (*ImageChanged)(void *_Nullable context, uint64_t generation);
typedef void (*ImageContextReleased)(void *_Nullable context);

IMAGE_API uint64_t image_abi(void);
IMAGE_API ImageStatus image_create(const ImageOptions *options, const uint8_t *_Nullable bytes, size_t count, Image *_Nullable *_Nonnull image);
IMAGE_API void image_retain(Image *image);
IMAGE_API void image_release(Image *image);
IMAGE_API ImageStatus image_invert(Image *image);
IMAGE_API ImageStatus image_observe(Image *image, ImageChanged changed, ImageContextReleased released, void *_Nullable context, uint64_t *token);
IMAGE_API void image_unobserve(Image *image, uint64_t token);

#pragma clang assume_nonnull end

#ifdef __cplusplus
}
#endif
```

Functions ending in `_create`, `_copy`, or `_retain` give their caller one reference, following Core Foundation's Create Rule, and `_release` ends it. Pointers a caller passes are borrowed for the call, and a pointer a function returns into an object lives while the caller holds that object. `image_observe` owns a non-null `context` from a success alone, and calls `released` once, after the last `changed`. `changed` runs on the thread calling `image_invert`.

- Completions of submitted work run once each, with a cancelled status at shutdown, as the last use of their context in place of `released`
- Failures with a message write an error object to a nullable out parameter, which the caller releases, as a thread-local error stays on its thread

Header forms decide what each client reads:

| [INDEX] | [FORM]                                                         | [RESULT]                                                            |
| :-----: | :------------------------------------------------------------- | :------------------------------------------------------------------ |
|  [01]   | `enum X : uint32_t`                                            | C# enum of `uint`, Swift struct of constants until API notes        |
|  [02]   | `enum __attribute__((flag_enum)) X : uint32_t`                 | C# `[Flags]` enum, Swift option set                                 |
|  [03]   | `swift_name`, `swift_attr`, `enum_extensibility`               | ClangSharp warning each, so Swift forms go in API notes             |
|  [04]   | `visibility`, `nonnull`, `warn_unused_result`, `[[nodiscard]]` | ClangSharp warning each                                             |
|  [05]   | `CF_ENUM`, `CF_OPTIONS`                                        | ClangSharp failure, as Core Foundation headers need a hosted parse  |
|  [06]   | `__counted_by` on a field                                      | ClangSharp failure, with a file written                             |
|  [07]   | `long double`, `__int128`, vector, block                       | C# that fails to compile                                            |
|  [08]   | Aggregate aligned past its fields                              | C# layout of smaller alignment                                      |
|  [09]   | `#define X UINT32_C(4)`, `#define X 4`                         | Absent in Swift for the first, `Int32` for the second               |
|  [10]   | `static const uint32_t X = 4`                                  | Constant of its type in C# and Swift                                |
|  [11]   | Pointer to an incomplete `struct X`                            | Distinct C# type, one `OpaquePointer` type in Swift until API notes |

- `visibility` stays inside a macro the library's build defines, and `nothrow`, `_Nullable`, `assume_nonnull`, and `deprecated` read in each client
- C declarations take `nothrow` and C++ definitions `noexcept`, as a `noexcept` definition fails to compile against a declaration without `nothrow`
- Aggregates cross by pointer and open with their own `size`, as a field added to an aggregate passed by value makes an older caller crash

## [02]-[FUNCTIONS]

Functions decode arguments, call C++, and encode a status, with each throwing statement before ownership moves:

```cpp
#include "image.h"

#include <stdckdint.h>

#include <algorithm>
#include <atomic>
#include <cstring>
#include <map>
#include <memory>
#include <mutex>
#include <new>
#include <ranges>
#include <span>
#include <utility>
#include <vector>

namespace {

class Observer {
public:
    Observer(ImageChanged changed, ImageContextReleased released) noexcept : changed_{changed}, context_{nullptr, released} {}

    void adopt(void* context) noexcept { context_.reset(context); }
    void notify(std::uint64_t generation) const { changed_(context_.get(), generation); }

private:
    ImageChanged changed_;
    std::unique_ptr<void, ImageContextReleased> context_;
};

using Observers = std::map<std::uint64_t, std::shared_ptr<Observer>>;

}

struct Image {
    explicit Image(std::vector<std::uint8_t> values) : bytes{std::move(values)} {}

    std::atomic<std::size_t> references{1};
    std::mutex guard;
    std::vector<std::uint8_t> bytes;
    std::uint64_t generation{0};
    std::uint64_t next_token{1};
    Observers observers;
};

namespace {

template <class Operation>
ImageStatus status_of(Operation operation) noexcept {
    try {
        return operation();
    } catch (const std::bad_alloc&) {
        return ImageStatusOutOfMemory;
    } catch (...) {
        return ImageStatusFailed;
    }
}

#pragma clang unsafe_buffer_usage begin

ImageOptions options_of(const ImageOptions& given) noexcept {
    ImageOptions held{.size = sizeof(ImageOptions), .width = 0, .height = 1};
    std::memcpy(&held, &given, std::min<std::size_t>(given.size, sizeof held));
    return held;
}

std::span<const std::uint8_t> bytes_of(const std::uint8_t* bytes, std::size_t count) noexcept { return {bytes, count}; }

#pragma clang unsafe_buffer_usage end

}

std::uint64_t image_abi(void) noexcept { return IMAGE_ABI; }

ImageStatus image_create(const ImageOptions* options, const std::uint8_t* bytes, std::size_t count, Image** image) noexcept {
    return status_of([&] {
        *image = nullptr;
        const auto held = options_of(*options);
        std::size_t expected = 0;
        if (ckd_mul(&expected, std::size_t{held.width}, std::size_t{held.height}) || expected != count || (bytes == nullptr && count != 0)) {
            return ImageStatusInvalidArgument;
        }
        *image = std::make_unique<Image>(std::vector(std::from_range, bytes_of(bytes, count))).release();
        return ImageStatusSuccess;
    });
}

void image_retain(Image* image) noexcept { image->references.fetch_add(1, std::memory_order::relaxed); }

void image_release(Image* image) noexcept {
    if (image->references.fetch_sub(1, std::memory_order::acq_rel) == 1) {
        delete image;
    }
}

ImageStatus image_invert(Image* image) noexcept {
    return status_of([&] {
        Observers observers;
        std::uint64_t generation = 0;
        {
            const std::scoped_lock lock{image->guard};
            observers = image->observers;
            std::ranges::transform(image->bytes, image->bytes.begin(), [](std::uint8_t value) { return static_cast<std::uint8_t>(~value); });
            generation = ++image->generation;
        }
        for (const auto& [token, observer] : observers) {
            observer->notify(generation);
        }
        return ImageStatusSuccess;
    });
}

ImageStatus image_observe(Image* image, ImageChanged changed, ImageContextReleased released, void* context, std::uint64_t* token) noexcept {
    return status_of([&] {
        const auto observer = std::make_shared<Observer>(changed, released);
        const std::scoped_lock lock{image->guard};
        image->observers.emplace(image->next_token, observer);
        observer->adopt(context);
        *token = image->next_token++;
        return ImageStatusSuccess;
    });
}

void image_unobserve(Image* image, std::uint64_t token) noexcept {
    Observers::node_type ended;
    const std::scoped_lock lock{image->guard};
    ended = image->observers.extract(token);
}
```

- `IMAGE_ABI` is the digest a build passes, and `#pragma clang unsafe_buffer_usage` encloses each function turning a pointer and count into a span
- `observer->adopt` follows the last allocation, as a context released on failure is released twice by a caller keeping it on failure
- Notifications copy owners under the lock and call without it, as a callback removing itself deadlocks under that lock
- Copied owners deliver one notification after `image_unobserve` returns, so a caller keeps its context valid until `released`
- `ended` precedes `lock`, as destruction in reverse order runs `released` after the mutex opens
- `image` is unread after the first `notify`, as a callback can release the last reference
- Worker threads a library owns detach when a completion on the worker makes the last release, as `join` there throws `resource_deadlock_would_occur`
- Switches over a caller's enum return a status after their last case, as a fixed underlying type makes every integer a value
- `std::unreachable` after that switch returns another case's result for an unknown integer, and `-fsanitize=enum` reports none

## [03]-[VERSIONS]

Clients published with their library compare a digest of its headers before any other call:
1. Hash each header's content, then the sorted list of each path and its hash
2. Compile the digest into the library and into each binding from one script
3. Compare at load, and refuse a library of another digest by name

- `-compatibility_version` refuses nothing, as dyld loads a library of a lower version than its client was linked against
- Clients published apart compare no digest, and take `size` fields, open enums, and a new function name per changed signature
