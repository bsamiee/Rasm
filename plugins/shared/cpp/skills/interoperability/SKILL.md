---
name: interoperability
description: "Use when writing, reviewing, or binding C++ or Objective-C++ that Swift calls directly or another language calls through a C API, covering interface choice, file kinds, API design, Objective-C++, Swift import, exports, allocation failures, host processes, and call cost"
---

# [INTEROPERABILITY]

Covers C++, C23, and Objective-C++26 libraries called by Swift, C#, or other languages through a C ABI or direct Swift C++ interoperability. Use `cpp:build` for warning flags, mixed-language CMake targets, and hardening modes, `dotnet:coding` for C# bindings, `swift:coding` for Apple framework callers, `cpp:metal` for host-shared shader headers, and `cpp:debugging` for runtime defects.

[REFERENCES]:
- [01]-[C_API](references/c-api.md): Freestanding C23 headers, C++ handle implementations, callbacks, and ABI versioning
- [02]-[OBJECTIVE_CPP](references/objective-cpp.md): Objective-C++26 under ARC, Swift concurrency audit headers, `@objc @implementation`, and teardown
- [03]-[SWIFT](references/swift.md): Swift import of C modules, API notes customization, and Swift `@c` exports to C and C++
- [04]-[SWIFT_CXX](references/swift-cxx.md): Swift C++26 interoperability, `<swift/bridging>` macros, `<ptrcheck.h>`, `-Swift.h`, and exclusions
- [05]-[DYNAMIC_LIBRARIES](references/dynamic-libraries.md): Linking, loading, code signing, and host process termination rules
- [06]-[ALLOCATION_FAILURES](references/allocation-failures.md): Test program failing each allocation to prove zero leaks

## [01]-[BOUNDARIES]

Client languages and deployment constraints decide the boundary shape before any header is written:

| [INDEX] | [BOUNDARY]                 | [CRITERION]                                                                  |
| :-----: | :------------------------- | :--------------------------------------------------------------------------- |
|  [01]   | C23 ABI header             | Clients in more than one language, dynamic plug-ins, or shared Swift SDKs    |
|  [02]   | C++ header or module       | C++ clients alone, built by one compiler and one standard library            |
|  [03]   | Swift C++ interoperability | Swift clients alone, each able to enable C++ interoperability                |
|  [04]   | Swift `@c` function        | Swift implements an operation, and C, C++, or Objective-C++ calls into Swift |

- `.interoperabilityMode(.Cxx)` propagates across `internal import` in SwiftPM, so shared Swift SDKs consume C23 headers
- Keep `std::expected`, `std::variant`, `std::mdspan`, reflection, and throwing functions behind C23 or `noexcept` facades (`references/swift-cxx.md`)

## [02]-[FILES]

Includes, ARC requirements, and client language readers decide each file's kind:

| [INDEX] | [KIND] | [CRITERION]                                                                                           |
| :-----: | :----- | :---------------------------------------------------------------------------------------------------- |
|  [01]   | `.h`   | Freestanding C23 declarations read by C, C++, Objective-C++, Swift, and binding generators            |
|  [02]   | `.hpp` | C++26 declarations included by `.cpp` and `.mm` implementation units alone                            |
|  [03]   | `.cpp` | C++26 implementation using standard C++ and C system subheaders (`dispatch`, Core Foundation, POSIX)  |
|  [04]   | `.mm`  | Objective-C++26 implementation referencing Objective-C classes or Cocoa frameworks under `-fobjc-arc` |

- Public C23 headers use `()`, `snake_case` types, `[[gnu::nothrow]]`, `#ifdef __cplusplus extern "C"`, and `<stdint.h>` / `<stddef.h>`
- Set the C dialect explicitly for C targets and Swift's Clang importer; C++ interoperability parses the same headers as C++
- Include direct defining subheaders (`<CoreFoundation/CFBase.h>`, `<dispatch/queue.h>`) in `.h` and `.cpp` files in place of umbrella headers
- `.mm` sources open with `#if !__has_feature(objc_arc) #error ... #endif`, as a build without ARC leaks strong fields with no warning
- Named modules (`import std;`) serve `.cpp` sources under LLVM, as Apple's toolchain holds no `clang-scan-deps`

## [03]-[BOUNDARY_FIREWALL]

Every fallible C entry decodes raw inputs once, chains steps through `std::expected`, and returns through the owning library's `boundary`. Its exception conversion stays at that boundary:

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
            .and_then([&] { return parse_frame(*raw, {bytes, count}); })
            .transform([&](const Frame& frame) {
                *out = frame.visit<std::uint64_t>(
                    Overloaded{[](const Header_frame& header) static { return header.tag; }, [](const Data_frame& data) static { return data.crc; }});
            });
    });
}
```

Members `packet_header::width` and `height` are `uint32_t`, so their product fits in `uint64_t`. Callers supply readable input and writable output storage. `require` returns `std::expected<void, packet_status>`; `parse_frame` returns an expected variant of frame types. Output is written on success alone.

## [04]-[STEPS]

1. List what each function passes (value, borrowed memory, owned handle, callback), setting each callback's thread, locks, and last call
2. Compile the freestanding header as C23 and C++26, and fix each warning and padding defect in the header
3. Inspect client projections (`swift-synthesize-interface`, ClangSharp output) and tune `.apinotes` or C23 types until signatures align
4. Compile with `-ftrap-function=abort` and default visibility for exported symbols; add `-fobjc-arc` to Objective-C++ units
5. Link dynamic libraries against an `-extract-api` export list until `nm -gjU` prints exact public symbols alone
6. Run allocation-failure cases for operations promising recovery, checking their specified outcome and leaks with `leaks --atExit`
7. Run AddressSanitizer and ThreadSanitizer suites across self-removing callbacks and concurrent callers
8. Run each client inside its host process; distinguish signals and exceptions from returned statuses

```bash
echo '#include "<header>"' | xcrun -sdk macosx clang -x c -std=c23 <warnings> -I <include> -fsyntax-only -
echo '#include "<header>"' | xcrun -sdk macosx clang++ -x c++ -std=c++26 <warnings> -I <include> -fsyntax-only -
xcrun swift-synthesize-interface -module-name <Module> -I <include> -Xcc -std=c23 -module-cache-path <dir>/modules -sdk "$(xcrun --show-sdk-path)" -target "arm64-apple-macos$(xcrun --show-sdk-version)"
xcrun -sdk macosx clang++ -std=c++26 -ftrap-function=abort -c <source> -o <object>
xcrun clang -extract-api -x c-header "$PWD/<header>" --product-name=<Module> -isysroot "$(xcrun --show-sdk-path)" -o <dir>/api.json
jq -r '.symbols[] | select(.kind.identifier == "c.func") | "_" + .names.title' <dir>/api.json > <dir>/exports.txt
xcrun -sdk macosx clang++ -dynamiclib <objects> -framework <Framework> -install_name @rpath/lib<name>.dylib -Wl,-exported_symbols_list,<dir>/exports.txt -o lib<name>.dylib
nm -gjU lib<name>.dylib
leaks --atExit -- <test-program>
```

- `<warnings>` is the project's warning list from `cpp:build`
- Export lists of exact names fail the link on a missing definition, and wildcards (`_prefix_*`) link an empty dylib
- Listed names compiled with `-fvisibility=hidden` stay unexported, and the link reports nothing

## [05]-[COST]

Measure native and managed boundary costs against a call through a function pointer or a blittable `LibraryImport` on the target host:
- Separate dispatch, ownership transitions, marshalling, and batch size in benchmark cases
- Bulk operations cross the ABI once with a pointer and count
- Microsoft limits `SuppressGCTransition` to calls under one microsecond that neither block, lock, throw, nor call managed code
- Enclose loops inside one `@autoreleasepool`; use per-iteration pools when autoreleased allocations otherwise accumulate

## [06]-[ANTI_PATTERNS]

| [INDEX] | [WRONG_FORM]                                               | [CORRECT_FORM]                                                    |
| :-----: | :--------------------------------------------------------- | :---------------------------------------------------------------- |
|  [01]   | Passing raw `long` or `char` scalars in C ABI signatures   | Use fixed-width `int32_t`, `uint64_t`, and explicit `uint8_t`     |
|  [02]   | Calling `dlopen` / `NSClassFromString` for known symbols   | Link weak frameworks or use `objc_runtime_visible` declarations   |
|  [03]   | Returning autoreleased `(__bridge void*)` from C functions | Return `+1` retained (`CF_RETURNS_RETAINED`/`__bridge_retained`)  |
|  [04]   | Allocating inside `*_destroy` or `*_release` C destructors | Pre-allocate control blocks at creation; keep teardown `noexcept` |
