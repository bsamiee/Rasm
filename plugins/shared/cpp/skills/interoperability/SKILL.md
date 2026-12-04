---
name: interoperability
description: "Use when writing, reviewing, or binding C++ or Objective-C++ that C#, Swift, or another language calls through a C API, covering API design, file kinds, Objective-C++, Swift import, dynamic libraries, host processes, and call cost"
---

# [INTEROPERABILITY]

Covers C++ and Objective-C++ libraries that other languages call through a C API. Use `cpp:build` for warning flags and hardening modes, `dotnet:coding` for C# bindings and their callers, `swift:coding` for Swift callers of Apple frameworks, and `cpp:debugging` for a defect in a running library.

[REFERENCES]:
- [01]-[C_API](references/c-api.md): C API header, its C++ functions, and versions
- [02]-[OBJECTIVE_CPP](references/objective-cpp.md): Objective-C++ sources under ARC
- [03]-[SWIFT](references/swift.md): Swift import of a C module, and Swift functions C calls
- [04]-[DYNAMIC_LIBRARIES](references/dynamic-libraries.md): Exports, loading, signing, and host processes

## [01]-[BOUNDARIES]

| [INDEX] | [BOUNDARY]                 | [CRITERION]                                                                   |
| :-----: | :------------------------- | :---------------------------------------------------------------------------- |
|  [01]   | C API                      | Clients in more than one language, or a library loaded apart from its clients |
|  [02]   | C++ header or module       | C++ clients alone, built by one compiler and one standard library             |
|  [03]   | Swift C++ interoperability | Swift clients alone, each able to enable C++ interoperability                 |
|  [04]   | Swift `@c` function        | Swift implements, and C or C++ calls                                          |

- Swift modules built with C++ interoperability fail to import into a client built without it, `internal import` included
- Swift C++ interoperability imports scoped enumerations as open enums, passes no closure to a `std::function` parameter, and derives no Swift class from a C++ class

## [02]-[FILES]

| [INDEX] | [KIND] | [CRITERION]                                                              |
| :-----: | :----- | :----------------------------------------------------------------------- |
|  [01]   | `.h`   | C declarations each client language reads                                |
|  [02]   | `.hpp` | C++ declarations that C++ and Objective-C++ sources alone include        |
|  [03]   | `.cpp` | Source naming no Objective-C class                                       |
|  [04]   | `.mm`  | Source naming an Objective-C class or including an Objective-C framework |

- Clang parses `.h` as C, and Swift's Clang importer as Objective-C in `gnu11`, so a C API header includes `<stdint.h>` and holds no `constexpr`
- Core Foundation, Core Graphics, IOSurface, Accelerate, dispatch, and `objc/runtime.h` compile in `.cpp`, and Foundation, AppKit, Metal, and Vision fail there
- Objective-C++ sources include headers, as Apple clang refuses `import` in `.mm` and LLVM clang compiles no Objective-C++ module interface
- Apple clang compiles `.cppm` as plain C++ and refuses `export module` without `-fcxx-modules`, and Xcode holds no `clang-scan-deps` or `std` module

## [03]-[STEPS]

1. List what each function passes (value, borrowed memory, owned object, callback), and give each callback its thread, held locks, and last call
2. Compile the header as C and as C++
3. Read each client's declarations (`swift-synthesize-interface`, the C# file of `dotnet:coding`), and change the header or its API notes until each type is right
4. Implement each function `noexcept` over C++ functions, compiled with hidden visibility and `-ftrap-function=abort`
5. Link against the export list the header derives
6. Fail each C++ allocation of each function in turn under AddressSanitizer, and check its status, out parameters, and context releases
7. Run callbacks that remove themselves and calls from concurrent threads under ThreadSanitizer
8. Run each client in its host process

```bash
echo '#include "<header>"' | xcrun -sdk macosx clang -x c -std=c23 <warnings> -Wno-nullability-extension -I <include> -fsyntax-only -
echo '#include "<header>"' | xcrun -sdk macosx clang++ -x c++ -std=c++26 <warnings> -Wno-nullability-extension -I <include> -fsyntax-only -
xcrun -sdk macosx clang++ -std=c++26 <warnings> -Wno-nullability-extension -D<API>_BUILD -fvisibility=hidden -ftrap-function=abort -c <source> -o <object>
xcrun swift-synthesize-interface -module-name <Module> -I <include> -sdk "$(xcrun --show-sdk-path)" -target "arm64-apple-macos$(xcrun --show-sdk-version)"
```

- `<warnings>` is the warning list of `cpp:build`, and Objective-C++ sources add `-fobjc-arc`
- `-Wnullability-extension` reports each `_Nullable` in a source including the header, the form Swift and ClangSharp read
- `-ftrap-function=abort` makes `__builtin_trap`, `__builtin_verbose_trap`, libc++ hardening checks, and `-fsanitize-trap` call `abort`
- Step 6 arms a countdown before each call, the test program's `operator new` throws `std::bad_alloc` at zero, and a call leaving it unspent ends the loop
- Replacements of `operator new` inside a library linked against its export list miss each allocation libc++ makes for that library

## [04]-[COST]

Ratios compare the smallest of 300 interleaved rounds per form in one process on Apple silicon, measured again under another machine load.

Native calls, against a call through a function pointer:

| [INDEX] | [CALL]                        | [RATIO] |
| :-----: | :---------------------------- | :------ |
|  [01]   | Block, cached `IMP`           | 1       |
|  [02]   | C function in another library | 1.3     |
|  [03]   | Message send                  | 2       |
|  [04]   | `respondsToSelector:`         | 4       |
|  [05]   | Empty `@autoreleasepool`      | 6.7     |
|  [06]   | `CFRetain` and `CFRelease`    | 8       |

.NET calls, against a `DllImport` function of blittable types under `DisableRuntimeMarshalling`:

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

- Loops cross once with a pointer and count, and functions called once per frame or event take any form
- `SuppressGCTransition` functions hold every garbage collection until they return, and one calling back into managed code ends the process
- One `@autoreleasepool` encloses a loop, with one per iteration where each iteration allocates objects
