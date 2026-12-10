# [ALLOCATION_FAILURES]

Covers a test program failing each C++ allocation of a library call in turn, proving each failure returns an out-of-memory status and leaks nothing under `leaks --atExit`.

## [01]-[ALLOCATION_HOOK]

Global `operator new` throws `std::bad_alloc` once an atomic countdown reaches zero for calls originating inside the tested dynamic library:

```cpp
auto image_of(const void* address) -> std::string_view {
    Dl_info info{};
    return dladdr(address, &info) != 0 && info.dli_fname != nullptr ? info.dli_fname : "";
}

auto from_library() -> bool {
    std::array<void*, 32> frames{};
    const auto count = static_cast<std::size_t>(backtrace(frames.data(), static_cast<int>(frames.size())));
    for (const void* frame : std::span{frames}.first(count)) {
        const auto image = image_of(frame);
        if (image != program && !image.contains("/libc++")) return image == library;
    }
    return false;
}
```

```cpp
void* operator new(std::size_t size) {
    if (countdown.load(std::memory_order::relaxed) >= 0 && from_library() && countdown.fetch_sub(1, std::memory_order::acq_rel) == 0)
        throw std::bad_alloc{};
    if (void* memory = std::malloc(size)) return memory;
    throw std::bad_alloc{};
}
```

- Replacing `operator new` in the test executable intercepts `libc++` allocations inside the library, whereas a hook inside the library misses them
- Run without AddressSanitizer, as ASan routes library `new` calls through its own runtime allocator
- `from_library` checks `dladdr` against the dynamically linked library path, ignoring Apple frameworks whose allocation failures abort directly
- Use one atomic countdown instead of `thread_local` so library worker threads encounter the same failure sequence

## [02]-[HARNESS]

Each iteration prepares a fresh handle, sets the countdown to `failed`, invokes the C entry, and verifies `image_status_out_of_memory` plus context release counts:

```cpp
template <class Prepare, class Call>
auto fail_each(std::string_view name, Prepare prepare, Call call) -> void {
    for (long failed = 0;; ++failed) {
        auto state = prepare();
        countdown.store(failed, std::memory_order::release);
        const image_status status = call(state);
        if (countdown.exchange(-1, std::memory_order::acq_rel) >= 0) {
            std::println(stderr, "{}: {} allocations failed in turn", name, failed);
            break;
        }
        if (status != image_status_out_of_memory) {
            std::println(stderr, "{}: failure {} returned {}", name, failed, static_cast<unsigned>(status));
        }
    }
}
```

- Calls handing work to a library worker wait for completion inside `call` so every worker allocation observes the armed countdown
- `prepare` builds a fresh object per attempt so reused container capacity never masks allocations on later calls
