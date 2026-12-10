---
name: interoperability
description: "Use when writing, reviewing, or binding C++ or Objective-C++ that C#, Swift, or another language calls through a C API, covering interface choice, file kinds, API design, Objective-C++, Swift import, exports, allocation failures, host processes, and call cost"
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
- Swift's Clang importer and CMake C targets compile `.h` files with `-std=c23`, preserving `_Nullable` while rejecting templates
- Include direct defining subheaders (`<CoreFoundation/CFBase.h>`, `<dispatch/queue.h>`) in `.h` and `.cpp` files in place of umbrella headers
- Every `.mm` source enforces `#if !__has_feature(objc_arc) #error ... #endif` so non-ARC builds fail instead of leaking Objective-C ivars
- C++20/26 named modules (`import std;`) stay out of `.mm` sources and Apple Clang targets lacking `clang-scan-deps` support

## [03]-[BOUNDARY_FIREWALL]

Every `extern "C"` entry point decodes raw inputs once, folds algebraic states via `std::variant::visit`, chains fallible steps via `std::expected`, and traps C++/Objective-C exceptions inside one `boundary()` combinator:

```cpp
template <typename... Arms> struct Overloaded : Arms... { using Arms::operator()...; };

template <typename Work> auto boundary(Work work) noexcept -> packet_status {
    try { return std::move(work)().error_or(packet_status_ok); }
    catch (const std::bad_alloc&) { return packet_status_out_of_memory; }
    catch (...) { return packet_status_failed; }
}

extern "C" auto decode_packet(const packet_header* raw, const std::uint8_t* bytes, std::size_t count, std::uint64_t* out) noexcept -> packet_status {
    if (out != nullptr) *out = 0;
    return boundary([&]() -> std::expected<void, packet_status> {
        std::size_t expected = 0;
        return (raw == nullptr || out == nullptr || ckd_mul(&expected, std::size_t{raw->width}, std::size_t{raw->height}) || expected != count)
            ? std::unexpected{packet_status_invalid_argument}
            : parse_frame(*raw, {bytes, count}).transform([&](const Frame& frame) {
                  *out = frame.visit(Overloaded{[](const Header_frame& h) { return h.tag; }, [](const Data_frame& d) { return d.crc; }}); });
    });
}
```

- `boundary` isolates `try`/`catch` once so internal functions return `std::expected` or `std::optional` without scattered `try` blocks
- For Objective-C++ `.mm` units, `@autoreleasepool` encloses `try` (`@autoreleasepool { try { ... } catch (...) }`) so unwind drains the pool
- `std::ranges::copy` over `std::as_bytes` and `std::bit_cast` replace raw `::memcpy` banned by `bugprone-unsafe-functions`
- `frame.visit(Overloaded{...})` folds `std::variant` exhaustively, banning `std::get`, `std::get_if`, `.value()`, and `.at()`

## [04]-[STEPS]

1. List what each function passes (value, borrowed memory, owned handle, callback), setting each callback's thread, locks, and last call
2. Compile the freestanding header as C23 and C++26, fixing every warning and padding defect in the header first
3. Inspect client projections (`swift-synthesize-interface`, ClangSharp output) and tune `.apinotes` or C23 types until signatures align
4. Compile `.cpp` and `.mm` with hidden visibility, `-ftrap-function=abort`, and `-fobjc-arc`, defining C entries `noexcept` behind `boundary()`
5. Link dynamic libraries against an `-extract-api` export list until `nm -gjU` prints exact public symbols alone
6. Run the allocation-failure harness under `leaks --atExit`, proving every allocation failure returns `OutOfMemory` with zero leaks
7. Run AddressSanitizer and ThreadSanitizer suites across self-removing callbacks and concurrent callers
8. Run each client inside the host process, where exit `134` marks a trap or uncaught exception reaching `noexcept`

```bash
echo '#include "<header>"' | xcrun -sdk macosx clang -x c -std=c23 -Weverything -Werror -Wno-nullability-extension -I <include> -fsyntax-only -
echo '#include "<header>"' | xcrun -sdk macosx clang++ -x c++ -std=c++26 -Weverything -Werror -Wno-nullability-extension -I <include> -fsyntax-only -
xcrun swift-synthesize-interface -module-name <Module> -I <include> -Xcc -std=c23 -module-cache-path <dir>/modules -sdk "$(xcrun --show-sdk-path)" -target "arm64-apple-macos$(xcrun --show-sdk-version)"
xcrun -sdk macosx clang++ -std=c++26 -fvisibility=hidden -ftrap-function=abort -c <source> -o <object>
xcrun clang -extract-api -x c-header "$PWD/<header>" --product-name=<Module> -isysroot "$(xcrun --show-sdk-path)" -o <dir>/api.json
jq -r '.symbols[] | select(.kind.identifier == "c.func") | "_" + .names.title' <dir>/api.json > <dir>/exports.txt
xcrun -sdk macosx clang++ -dynamiclib <objects> -framework <Framework> -install_name @rpath/lib<name>.dylib -Wl,-exported_symbols_list,<dir>/exports.txt -o lib<name>.dylib
nm -gjU lib<name>.dylib && leaks --atExit -- <test-program>
```

- `-Wnullability-extension` reports `_Nullable` and `_Nonnull` in C headers, so suppress it when targeting Swift and ClangSharp
- Export lists using exact symbol names fail the link on missing definitions, whereas wildcard patterns (`_prefix_*`) silently emit empty dylibs

## [05]-[COST]

Native boundary calls relative to an indirect C function pointer call:

| [INDEX] | [CALL]                          | [RATIO] |
| :-----: | :------------------------------ | :------ |
|  [01]   | Block, cached `IMP`, Swift `@c` | 1       |
|  [02]   | C function in another dylib     | 1.3     |
|  [03]   | Objective-C message send        | 2       |
|  [04]   | `respondsToSelector:`           | 4       |
|  [05]   | Empty `@autoreleasepool`        | 6.7     |
|  [06]   | `CFRetain` and `CFRelease`      | 8       |

.NET calls relative to a `LibraryImport` of blittable types under `DisableRuntimeMarshalling`:

| [INDEX] | [CALL]                                                   | [RATIO]      |
| :-----: | :------------------------------------------------------- | :----------- |
|  [01]   | `LibraryImport`, `delegate*` from `NativeLibrary`        | 1            |
|  [02]   | Function marked `SuppressGCTransition`                   | 0.55 to 0.75 |
|  [03]   | Function taking pinned UTF-16 text                       | 1.25         |
|  [04]   | `UnmanagedCallersOnly` callback from native code         | 2.1 to 2.4   |
|  [05]   | Delegate callback from native code                       | 3.5 to 3.7   |
|  [06]   | Function taking a `SafeHandle`                           | 5 to 7       |
|  [07]   | Function marshalling a 21-character `string` to UTF-8    | 6.7          |
|  [08]   | Call per element of 1024, against one call over all 1024 | 55 to 60     |

- Bulk operations cross the ABI once with a span/pointer and count, reserving per-call wrappers for frame-level or event-level operations
- `SuppressGCTransition` stalls garbage collection for its call duration and aborts if native code calls back into managed code
- Enclose loops inside one `@autoreleasepool`, adding a per-iteration pool only when each step allocates autoreleased objects

## [06]-[ANTI_PATTERNS]

| [INDEX] | [WRONG_FORM]                                                 | [CORRECT_FORM]                                                    |
| :-----: | :----------------------------------------------------------- | :---------------------------------------------------------------- |
|  [01]   | Enabling `.interoperabilityMode(.Cxx)` on shared Swift SDKs  | Expose freestanding C23 headers; keep C++ interop off in SDKs     |
|  [02]   | Exporting C++ `std::expected` or `std::variant` across ABI   | Translate `expected`/`variant` behind C23 status APIs             |
|  [03]   | Leaving `try`/`catch` inside `@autoreleasepool` inner block  | Place `@autoreleasepool` outside `try` inside `boundary()`        |
|  [04]   | Scattering `try`/`catch` across C API entry functions        | Route all `extern "C"` bodies through one `boundary` helper       |
|  [05]   | Writing `(void)` or `_t` typedefs in C23 headers             | Use `()` and `snake_case` names without POSIX `_t` suffixes       |
|  [06]   | Omitting `[[gnu::nothrow]]` on `extern "C"` C declarations   | Declare `[[gnu::nothrow]]` in headers and `noexcept` on C++       |
|  [07]   | Including umbrella `<Foundation/Foundation.h>` in `.cpp`     | Include direct defining subheaders; reserve Cocoa for `.mm`       |
|  [08]   | Passing raw `long` or `char` scalars in C ABI signatures     | Use fixed-width `int32_t`, `uint64_t`, and explicit `uint8_t`     |
|  [09]   | Passing parameter structs by value across dynamic boundaries | Pass `const T*` opening with `uint32_t struct_size`               |
|  [10]   | Raw `::memcpy` / `::memset` / `::strlen` in C++26 bodies     | Use `std::ranges::copy`, `std::bit_cast`, `std::string_view`      |
|  [11]   | Unchecked integer multiplication for buffer byte sizes       | Compute byte counts with `ckd_mul` from `<stdckdint.h>`           |
|  [12]   | Unwrapping `std::variant` with `std::get` or `std::get_if`   | Fold variants exhaustively via `.visit(Overloaded{...})`          |
|  [13]   | Using `.value()` or `.at()` inside `noexcept` C entry points | Chain `.transform`, `.and_then`, `.or_else`, `.value_or`          |
|  [14]   | Defining `.mm` without `-fobjc-arc` feature guard            | Enforce `#if !__has_feature(objc_arc) #error` in every `.mm`      |
|  [15]   | Placing `swift_name` or `visibility` inside shared C headers | Keep Swift customizations in `.apinotes`; link via export list    |
|  [16]   | Calling `dlopen` / `NSClassFromString` for known symbols     | Link weak frameworks or use `objc_runtime_visible` declarations   |
|  [17]   | Writing per-call FFI loops over 1000+ elements               | Cross boundary once with pointer + count (`Span`)                 |
|  [18]   | Returning autoreleased `(__bridge void*)` from C functions   | Return `+1` retained (`CF_RETURNS_RETAINED`/`__bridge_retained`)  |
|  [19]   | Allocating inside `*_destroy` or `*_release` C destructors   | Pre-allocate control blocks at creation; keep teardown `noexcept` |
|  [20]   | Calling `objc_msgSend` cast to variadic function pointer     | Declare typed `@interface` or `@protocol` and send directly       |
|  [21]   | Mutating caller context before last throwing C++ allocation  | Construct and insert owners first; `adopt(context)` last          |
|  [22]   | Calling `SuppressGCTransition` on callbacks back into .NET   | Reserve `SuppressGCTransition` for pure leaf native functions     |
