---
name: interoperability
description: "Use when designing, implementing, or reviewing C and C++ interoperability, including foreign ownership, callbacks, Objective-C++, Swift imports and exports, and dynamic libraries"
---

# [INTEROPERABILITY]

Use `cpp:build` for mixed-language targets and `dotnet:coding` for .NET bindings.

[REFERENCES]:
- [01]-[C_API](references/c-api.md): C headers, counted handles, callback ownership, and ABI evolution
- [02]-[OBJECTIVE_CPP](references/objective-cpp.md): ARC, blocks, optional symbols, Swift concurrency annotations, and teardown
- [03]-[SWIFT](references/swift.md): C modules, API notes, and Swift `@c` exports
- [04]-[SWIFT_CXX](references/swift-cxx.md): C++ projections, lifetime annotations, and generated Swift headers
- [05]-[DYNAMIC_LIBRARIES](references/dynamic-libraries.md): Mach-O exports, loading, and code signing
- [06]-[ALLOCATION_FAILURES](references/allocation-failures.md): Allocator interception and failure injection

## [01]-[BOUNDARIES]

Choose the interface by client language and deployment:

| [INDEX] | [BOUNDARY]                 | [CRITERION]                                               |
| :-----: | :------------------------- | :-------------------------------------------------------- |
|  [01]   | C ABI                      | Foreign bindings or independently built plug-ins          |
|  [02]   | C++ header or module       | C++ clients with a compatible compiler and library ABI    |
|  [03]   | Swift C++ interoperability | Clients can enable C++ interoperability and use its types |
|  [04]   | Swift `@c` function        | Swift implements a function callable through a C ABI      |

- Declare whether each pointer is nullable, owns storage, or borrows it, and state the extent and end of each borrow
- Specify callback delivery threads, possible overlap, reentrancy, and how the caller knows delivery has ended
- Use fixed-width C scalars where width is part of the ABI and opaque handles for resources with private layout
- Pair each ownership transfer with its release operation, including allocations returned to another runtime

## [02]-[FILES]

- Keep public C declarations in `.h` with C linkage under `__cplusplus` and direct includes for the types they use
- Keep C++ declarations in `.hpp` and implementation in `.cpp`, including C-compatible system APIs where sufficient
- Use `.mm` with `-fobjc-arc` for Objective-C++ that uses ARC ownership or Objective-C syntax
- Match the C dialect and target across the C compiler, Swift importer, and binding generator. C++ interoperability parses headers as C++

## [03]-[FAILURE]

Validate nullable pointers and extents before dereferencing or forming views. Continue through `std::expected`, converting exceptions to statuses inside the exported call.

```cpp
template <std::invocable Work>
auto boundary(Work&& work) noexcept -> packet_status try {
    return std::invoke(std::forward<Work>(work)).error_or(packet_status_ok);
} catch (const std::bad_alloc&) {
    return packet_status_out_of_memory;
} catch (...) {
    return packet_status_failed;
}

extern "C" auto decode_packet(const packet_header* raw, const std::uint8_t* bytes, std::size_t count, std::uint64_t* out) noexcept -> packet_status {
    return boundary([&] {
        return require(raw != nullptr && out != nullptr && (bytes != nullptr || count == 0)
                           && std::uint64_t{raw->width} * raw->height == count, packet_status_invalid_argument)
            .and_then([&] { return checksum(*raw, {bytes, count}); })
            .transform([&](std::uint64_t value) { *out = value; });
    });
}
```

Members `width` and `height` are `uint32_t`, so their product fits in `uint64_t`. `require` returns `std::expected<void, packet_status>` and `checksum` returns `std::expected<std::uint64_t, packet_status>`. The caller supplies readable input and writable output storage for the stated extents. The call writes `out` on success alone.

Use `[[gnu::nothrow]]` only on declarations that prevent exception propagation. The compiler can omit unwind handling at those call sites.

## [04]-[STEPS]

1. Compile the C header on its own in C and C++ at each supported target, with the production warning flags
2. Inspect Swift's synthesized interface or generated bindings for type widths, layout, nullability, ownership, and calling conventions
3. Compare a dynamic library's exported symbols with its public declarations
4. Exercise recovery from allocation failure and verify handle, buffer, and callback lifetimes across failure, cancellation, and teardown
5. Run separate AddressSanitizer and ThreadSanitizer suites for concurrent calls and callback removal during delivery
6. Load and call the library through each client in its actual host. Exercise termination paths in separate processes

## [05]-[COST]

- Use a native function pointer or a blittable `LibraryImport` as a benchmark baseline
- Measure dispatch, ownership, marshalling, and batch size separately
- Pass buffers with their extent to process batches in one call
- Use `SuppressGCTransition` only for calls that always take under one microsecond and never block, lock, throw, or call managed code
