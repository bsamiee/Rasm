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

- State nullability at each pointer level. An optional output slot and an optional value written through it have independent nullability
- Specify callback delivery threads, overlap, reentrancy, and which event allows context disposal. Separate cancellation from completion when accepted work can still own the context
- Use fixed-width C scalars where width is part of the ABI and opaque handles for private layout. Return the release operation with any ownership the caller acquires, including allocated error information

## [02]-[FILES]

- Keep public C declarations in `.h` with C linkage under `__cplusplus` and direct includes for the types they use
- Keep C++ declarations in `.hpp` and implementation in `.cpp`, including C-compatible system APIs where sufficient
- Use `.mm` with `-fobjc-arc` for Objective-C++ that uses ARC ownership or Objective-C syntax
- Match the C dialect and target across the C compiler, Swift importer, and binding generator. C++ interoperability parses headers as C++

## [03]-[FAILURE]

Validate nullability, numeric representation and extents before forming views. A nonnull pointer still requires the caller to supply live storage covering the declared extent. Keep output publication as the final success step and map exceptions to statuses inside the exported call.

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

Match the exception specification of the C++ declaration and definition. The refusal path must work with exhausted memory. Return its status even when optional diagnostics cannot be allocated.

## [04]-[COST]

- Pass buffers with their extent to process batches in one call. Carry capacity, initialized length, and ownership separately when their lifetimes differ
- Keep a synchronous borrow inside its call. For asynchronous processing, transfer a lease the worker returns on completion
