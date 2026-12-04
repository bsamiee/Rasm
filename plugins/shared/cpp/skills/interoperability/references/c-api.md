# [C_API]

Covers a C interface that a binding generator, Swift's Clang importer, and C++ read from one header, and its C++ entries.

## [01]-[HEADER]

Headers state types, nullability, and ownership by name, and leave annotations of one reader to its API notes or binding:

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

Entries ending in `_create`, `_copy`, or `_retain` give their caller one reference, `_release` takes it back, and every other pointer is borrowed for its call. `image_observe` owns `context` from a success alone, and calls `released` once, after the last `changed`. `changed` runs on the thread that called `image_invert`.

Each form decides what a reader sees, read as generated declarations:

| [INDEX] | [DECLARATION]                                          | [RESULT]                                                            |
| :-----: | :----------------------------------------------------- | :------------------------------------------------------------------ |
|  [01]   | `enum X : uint32_t`                                    | C# enum of `uint`, Swift struct until its API notes                 |
|  [02]   | `enum_extensibility`, `flag_enum`                      | Generator warning per enum, Swift form stated in API notes instead  |
|  [03]   | `CF_ENUM`, `CF_OPTIONS`                                | Generator failure, as Core Foundation's header needs a hosted parse |
|  [04]   | `swift_attr`, `swift_name`, `availability`, `nonnull`  | Generator warning per declaration                                   |
|  [05]   | `visibility`, `warn_unused_result`, `[[nodiscard]]`    | Generator warning per declaration                                   |
|  [06]   | `nothrow`, `_Nullable`, `assume_nonnull`, `deprecated` | Read by each                                                        |
|  [07]   | `__counted_by` on a field                              | Generator failure, with a file written                              |
|  [08]   | `long double`, `__int128`, vector, block               | Generated C# that does not compile                                  |
|  [09]   | Aggregate aligned past its fields                      | .NET layout of smaller alignment                                    |
|  [10]   | `#define X UINT32_C(4)`                                | Absent in Swift, `static const uint32_t` in both                    |
|  [11]   | `constexpr`                                            | Swift importer failure under its default C standard                 |
|  [12]   | `X *` of an incomplete `struct X`                      | Distinct C# pointer type, one `OpaquePointer` type in Swift         |

- `visibility` stays inside a macro the library's build defines, as a reader's parse reports it
- `noexcept` definitions need `nothrow` in their C declaration, an error without it, and `nothrow` alone reports `-Wmissing-exception-spec` at a definition
- Exceptions leaving a function declared `nothrow` end the process at the throw, `noexcept` in its definition or not
- Definitions include their header and sit outside every namespace, as a namespace gives an entry a mangled name with a warning alone
- Aggregates cross by pointer and open with their own `size`, as one field added to an aggregate passed by value makes an older caller crash
- Enumerators hold every status an entry returns, and Swift ends its process at a value outside an enum its notes close

## [02]-[ENTRIES]

Entries decode arguments, call C++, and encode a status, with each throwing statement before ownership moves:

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

- `IMAGE_ABI` is the digest a build passes
- `catch (...)` in `status_of` takes Objective-C exceptions in a `.mm` source, where `catch (const std::exception&)` takes none
- `observer->adopt` follows the last allocation, as a context released on failure ends twice in a caller keeping it on failure
- Notifications copy owners under the lock and call without it
- Callbacks that remove themselves deadlock under that lock, and free their own context mid-call where nothing else owns it
- Copied owners keep delivering one notification after `image_unobserve` returns, and a caller keeps its context valid until `released`
- `ended` is declared before `lock`, as destruction in reverse order runs `released` after the mutex opens
- `image` is unread after the first `notify`, as a callback can release the last reference
- Switches over a caller's enum return a status after their last case, as a fixed underlying type makes every integer a value and `-fsanitize=enum` reports none
- `std::unreachable` after that switch returns another case's result for an unknown integer
- Extents multiply through `ckd_mul`, as a product that wraps passes a size check
- Null with count 0 is a valid empty span, and null with any other count returns invalid argument
- Documentation of each entry names its callbacks' thread and each lock it holds across them
- Callbacks blocking on the main queue stop both threads once main waits on the thread calling them

## [03]-[VERSIONS]

Readers published with their library compare a digest of its headers before any other call:
1. Hash each interface header's content, then the sorted list of its path and hash, as an order-free sum of hashes misses headers trading content
2. Compile the digest into the library and into each binding from one script
3. Compare at load, and refuse a library of another digest by name

- `-compatibility_version` refuses nothing, as dyld loads a library of a lower version than its client was linked against
- Readers published apart compare no digest, and take `size` fields, open enums, and another function name per changed signature
