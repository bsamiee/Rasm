---
name: interoperability
description: "Use when writing, reviewing, or binding C++ or Objective-C++ that C#, Swift, or another language calls through a C API, covering interface choice, file kinds, API design, Objective-C++, Swift import, exports, allocation failures, host processes, and call cost"
---

# [INTEROPERABILITY]

Covers C++ and Objective-C++ libraries that other languages call through a C API. Use `cpp:build` for warning flags and hardening modes, `dotnet:coding` for C# bindings and their callers, `swift:coding` for Swift callers of Apple frameworks, `cpp:metal` for headers Metal kernels share with a host, and `cpp:debugging` for a defect in a running library.

[REFERENCES]:
- [01]-[C_API](references/c-api.md): C API header, its C++ functions, and versions
- [02]-[OBJECTIVE_CPP](references/objective-cpp.md): Objective-C++ sources under ARC
- [03]-[SWIFT](references/swift.md): Swift import of a C module, and Swift functions C calls
- [04]-[DYNAMIC_LIBRARIES](references/dynamic-libraries.md): Linking, loading, signing, and host processes
- [05]-[ALLOCATION_FAILURES](references/allocation-failures.md): Test program failing each allocation a library makes

## [01]-[BOUNDARIES]

Clients decide the interface:

| [INDEX] | [BOUNDARY]                 | [CRITERION]                                                                   |
| :-----: | :------------------------- | :---------------------------------------------------------------------------- |
|  [01]   | C API                      | Clients in more than one language, or a library loaded apart from its clients |
|  [02]   | C++ header or module       | C++ clients alone, built by one compiler and one standard library             |
|  [03]   | Swift C++ interoperability | Swift clients alone, each able to enable C++ interoperability                 |
|  [04]   | Swift `@c` function        | Swift implements, and C or C++ calls                                          |

- Swift modules built with C++ interoperability fail to import into a client built without it, `internal import` included
- Swift C++ interoperability imports scoped enumerations as open enums and derives no Swift class from a C++ class

## [02]-[FILES]

Includes and declarations decide each file's kind:

| [INDEX] | [KIND] | [CRITERION]                                                                                            |
| :-----: | :----- | :----------------------------------------------------------------------------------------------------- |
|  [01]   | `.h`   | C declarations each client language reads                                                              |
|  [02]   | `.hpp` | C++ declarations that C++ and Objective-C++ sources alone include                                      |
|  [03]   | `.cpp` | Source whose frameworks are C APIs (Core Foundation, Core Graphics, IOSurface, Accelerate, `dispatch`) |
|  [04]   | `.mm`  | Source naming an Objective-C class or including Foundation, AppKit, Metal, or Vision                   |

- Swift's Clang importer reads `.h` as Objective-C in `gnu11`, so a C API header holds no `constexpr`, which C23 accepts
- C++ modules stay out of `.mm` sources and Apple clang builds, as `.mm` refuses `import` and Xcode holds no `clang-scan-deps` or `std` module

## [03]-[STEPS]

1. List what each function passes (value, borrowed memory, owned object, callback), and give each callback its thread, held locks, and last call
2. Compile the header alone as C and as C++, and fix each warning in the header
3. Read each client's declarations (`swift-synthesize-interface`, the generated C# file), and change the header or API notes until each type is right
4. Compile each source with hidden visibility and `-ftrap-function=abort`, defining each C API function `noexcept` around C++ code
5. Link against the export list the header derives, until `nm -gjU` prints each listed name
6. Run the allocation-failure test program under `leaks --atExit`, until its own lines are one nonzero count per function and `leaks` finds 0 leaks
7. Build the library and test program with `-fsanitize=address`, then `-fsanitize=thread`, and run callbacks removing themselves and concurrent calls
8. Run each client in the process that loads the library, where exit 134 marks a trap or uncaught exception

```bash
echo '#include "<header>"' | xcrun -sdk macosx clang -x c -std=c23 <warnings> -Wno-nullability-extension -I <include> -fsyntax-only -
echo '#include "<header>"' | xcrun -sdk macosx clang++ -x c++ -std=c++26 <warnings> -Wno-nullability-extension -I <include> -fsyntax-only -
xcrun swift-synthesize-interface -module-name <Module> -I <include> -module-cache-path <dir>/modules -sdk "$(xcrun --show-sdk-path)" -target "arm64-apple-macos$(xcrun --show-sdk-version)"
xcrun -sdk macosx clang++ -std=c++26 <warnings> -Wno-nullability-extension -D<API>_BUILD -fvisibility=hidden -ftrap-function=abort -c <source> -o <object>
xcrun clang -extract-api -x c-header "$PWD/<header>" --product-name=<Module> -isysroot "$(xcrun --show-sdk-path)" -o <dir>/api.json
jq -r '.symbols[] | select(.kind.identifier == "c.func") | "_" + .names.title' <dir>/api.json > <dir>/exports.txt
xcrun -sdk macosx clang++ -dynamiclib <objects> -framework <Framework> -install_name @rpath/lib<name>.dylib -Wl,-exported_symbols_list,<dir>/exports.txt -o lib<name>.dylib
nm -gjU lib<name>.dylib
leaks --atExit -- <test-program>
```

- `<warnings>` is the warning list of `cpp:build`, and Objective-C++ sources add `-fobjc-arc`
- `-framework <Framework>` repeats for each framework the sources include, as the link resolves their symbols no other way
- `-Wnullability-extension` reports each `_Nullable` in a source including the header, the form Swift and ClangSharp read
- `-ftrap-function=abort` makes `__builtin_trap`, `__builtin_verbose_trap`, libc++ hardening checks, and `-fsanitize-trap` call `abort`
- Listed names without a definition fail the link, and listed names of hidden visibility stay unexported with no message
- Patterns in place of names (`_image_*`) link an empty library with no message when none matches

## [04]-[COST]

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
