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
    const auto count = backtrace(frames.data(), static_cast<int>(frames.size()));
    auto callers = frames | std::views::take(count) | std::views::transform(image_of) | std::views::filter([](std::string_view image) static {
                       return image != program && !image.contains("/libc++");
                   });
    return std::ranges::contains(callers | std::views::take(1), library);
}

auto operator new(std::size_t size) -> void* {
    const auto refused = countdown.load(std::memory_order::relaxed) >= 0 && from_library() && countdown.fetch_sub(1, std::memory_order::acq_rel) == 0;
    auto* const memory = refused ? nullptr : std::malloc(size);
    return memory != nullptr ? memory : throw std::bad_alloc{};
}
```

`program` and `library` hold the paths `dladdr` reports for the test executable and the tested library, and `countdown` is one `std::atomic<long>` every thread shares, worker threads of the library included.

- Replacing `operator new` in the test executable intercepts `libc++` allocations inside the library, whereas a hook inside the library misses them
- Run without AddressSanitizer, as ASan routes library `new` calls through its own runtime allocator
- First callers outside the program and `libc++` decide, so allocations of Apple frameworks, which abort on failure, pass

## [02]-[HARNESS]

Each attempt prepares fresh state, sets the countdown, and calls the C entry, until a call completes before its countdown ends:

```cpp
auto fail_each(auto prepare, auto call, long allocation = 0) -> std::expected<long, image_status> {
    const auto [completed, status] = [&] {
        auto state = prepare();
        countdown.store(allocation, std::memory_order::release);
        const image_status returned = call(state);
        return std::pair{countdown.exchange(-1, std::memory_order::acq_rel) >= 0, returned};
    }();
    return completed ? std::expected<long, image_status>{allocation}
                     : require(status == image_status_out_of_memory, status).and_then([&] { return fail_each(prepare, call, allocation + 1); });
}
```

`fail_each` holds the number of allocations refused in turn, or the first status other than out of memory.

- Calls handing work to a library worker wait for completion inside `call` so every worker allocation observes the armed countdown
- `prepare` builds a fresh object per attempt so reused container capacity never masks allocations on later calls
