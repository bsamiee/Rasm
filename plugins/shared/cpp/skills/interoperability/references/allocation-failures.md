# [ALLOCATION_FAILURES]

Covers a test program that fails each C++ allocation of a library call in turn, to prove each failure returns a status and leaks nothing.

## [01]-[PROGRAM]

`operator new` throws `std::bad_alloc` once a countdown armed before each call reaches zero, and counts only allocations the library asks for:

```cpp
#include "image.h"

#include <dlfcn.h>
#include <execinfo.h>

#include <array>
#include <atomic>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <memory>
#include <new>
#include <span>
#include <string_view>

namespace {

using Owned = std::unique_ptr<Image, decltype(&image_release)>;

std::atomic<long> countdown{-1};
std::string_view program;
std::string_view library;
const ImageOptions options{.size = sizeof(ImageOptions), .width = 4, .height = 1};
const std::array<std::uint8_t, 4> bytes{1, 2, 3, 4};

std::string_view image_of(const void* address) {
    Dl_info info{};
    return dladdr(address, &info) != 0 && info.dli_fname != nullptr ? info.dli_fname : "";
}

bool from_library() {
    std::array<void*, 32> frames{};
    const auto count = static_cast<std::size_t>(backtrace(frames.data(), static_cast<int>(frames.size())));
    for (const void* frame : std::span{frames}.first(count)) {
        const auto image = image_of(frame);
        if (image != program && !image.contains("/libc++")) {
            return image == library;
        }
    }
    return false;
}

Owned created() {
    Image* image = nullptr;
    return {image_create(&options, bytes.data(), bytes.size(), &image) == ImageStatusSuccess ? image : nullptr, &image_release};
}

template <class Prepare, class Call>
void fail_each(const char* name, Prepare prepare, Call call) {
    long failed = 0;
    for (;; ++failed) {
        auto state = prepare();
        countdown = failed;
        const ImageStatus status = call(state);
        if (countdown.exchange(-1) >= 0) {
            break;
        }
        if (status != ImageStatusOutOfMemory) {
            std::fprintf(stderr, "%s: failure %ld returned status %u\n", name, failed, static_cast<unsigned>(status));
        }
    }
    std::fprintf(stderr, "%s: %ld allocations failed in turn\n", name, failed);
}

}

void* operator new(std::size_t size) {
    if (countdown >= 0 && from_library() && countdown.fetch_sub(1) == 0) {
        throw std::bad_alloc{};
    }
    if (void* memory = std::malloc(size)) {
        return memory;
    }
    throw std::bad_alloc{};
}

int main() {
    program = image_of(reinterpret_cast<const void*>(&from_library));
    library = image_of(reinterpret_cast<const void*>(&image_create));
    fail_each("image_create", [] { return Owned{nullptr, &image_release}; }, [](Owned& image) {
        Image* made = nullptr;
        const ImageStatus status = image_create(&options, bytes.data(), bytes.size(), &made);
        image.reset(made);
        return status;
    });
    int released = 0;
    fail_each("image_observe", created, [&](const Owned& image) {
        const int before = released;
        std::uint64_t token = 0;
        const ImageStatus status = image_observe(
            image.get(), [](void*, std::uint64_t) {}, [](void* context) { ++*static_cast<int*>(context); }, &released, &token);
        if (status == ImageStatusSuccess) {
            image_unobserve(image.get(), token);
        }
        if (released - before != (status == ImageStatusSuccess ? 1 : 0)) {
            std::fprintf(stderr, "image_observe: context released %d times\n", released - before);
        }
        return status;
    });
}
```

`image.h` is the library's C API header, and each failure returning another status or releasing the caller's context prints a line:
- Replacements of `operator new` in the test program reach each allocation libc++ makes for the library, where one inside the library misses them
- AddressSanitizer sends each `new` compiled into the library to its own `operator new`, so the program runs in a build without sanitizers
- Apple frameworks the library calls end the process on a failed allocation, so `from_library` counts no allocation they make
- `from_library` tells images apart through `dladdr`, so the test program links the library as a dynamic library
- Countdowns are one atomic, as a `thread_local` countdown misses each allocation on a thread the library owns
- Calls handing work to a library thread wait inside `call` for its completion, so each allocation of that work meets the countdown
- `prepare` makes a new object for each failure, as capacity a reused object keeps skips later allocations
