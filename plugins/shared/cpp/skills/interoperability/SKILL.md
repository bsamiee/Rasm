---
name: interoperability
description: "Use when writing, reviewing, binding, or measuring C++ or Objective-C++ that C#, Swift, or another language calls, or C++ that calls Apple frameworks, covering C interface design, file kinds, Objective-C++, Swift and .NET import, dynamic libraries, hosts, and call cost"
---

# [INTEROPERABILITY]

Compilers accept an interface that frees an object early, loses a type in its reader, or hangs its host. Imported declarations, export lists, failed allocations, and a run inside each host prove one.

[REFERENCES]:
- [01]-[C_API](references/c-api.md): C interface and its C++ entries
- [02]-[OBJECTIVE_CPP](references/objective-cpp.md): Objective-C++ sources
- [03]-[SWIFT](references/swift.md): Swift import of a C module
- [04]-[DYNAMIC_LIBRARIES](references/dynamic-libraries.md): Exports, loading, signing, and hosts

Use `swift:coding` for Swift callers, `dotnet:coding` for C# callers, `rhino:host` for the Rhino SDK, `cpp:metal` for GPU memory, `cpp:build` for CMake and hardening modes, and `cpp:debugging` for a defect in a running library.

## [01]-[TERMS]

| [INDEX] | [TERM]                           | [NAMES]                                                                   |
| :-----: | :------------------------------- | :------------------------------------------------------------------------ |
|  [01]   | Interoperability                 | Code of different languages calling each other in one process             |
|  [02]   | Foreign function interface (FFI) | One language's facility for calling functions of another                  |
|  [03]   | C API                            | C declarations a library publishes, whatever language implements them     |
|  [04]   | Application binary interface     | Symbol names, calling convention, and layouts compiled code agrees on     |
|  [05]   | Language linkage                 | `extern "C"`, which gives a C++ function a name and type C code can call  |
|  [06]   | Language binding                 | Declarations of a library in the language calling it                      |
|  [07]   | Binding generator                | Program writing a binding from headers (ClangSharp)                       |
|  [08]   | Platform Invoke (P/Invoke)       | .NET calls into exported functions of a native library                    |
|  [09]   | Clang importer                   | Swift's reader of Clang modules, C and C++                                |
|  [10]   | Module map, umbrella header      | Headers a Clang module holds, header including every other one            |
|  [11]   | API notes                        | File annotating declarations for Swift by name, headers unchanged         |
|  [12]   | Bridging                         | Conversion of an object between runtimes (Core Foundation to Objective-C) |
|  [13]   | System programming interface     | Vendor declarations outside public headers (SPI)                          |
|  [14]   | Install name, run path           | Path a library states for its loading, folders `@rpath` stands for        |
|  [15]   | Text-based stub (`.tbd`)         | Exports of a library without its code, read by a linker                   |

## [02]-[FILES]

| [INDEX] | [KIND]                      | [CRITERION]                                                                 |
| :-----: | :-------------------------- | :-------------------------------------------------------------------------- |
|  [01]   | `.h`                        | C declarations that C, a binding generator, or Swift's Clang importer reads |
|  [02]   | `.hpp`                      | C++ declarations that `.cpp` and `.mm` sources alone include                |
|  [03]   | `.cpp`                      | Every definition naming no Objective-C class                                |
|  [04]   | `.mm`                       | Names an Objective-C class or includes Foundation, AppKit, Metal, or Vision |
|  [05]   | `.m`                        | Objective-C holding no C++ type, its C functions called by other languages  |
|  [06]   | `.cppm`                     | Importers are all `.cpp`, compiled by one LLVM clang                        |
|  [07]   | `module.modulemap`          | Swift imports the headers it names                                          |
|  [08]   | `<Module>.apinotes`         | Swift needs an enum, owner, or span its C declaration cannot state          |
|  [09]   | Umbrella header             | Module map names one header that includes every other                       |
|  [10]   | Generated header or binding | Compiler or generator writes it from sources, and no one edits it           |

- `clang` parses `.h` as C, `clang++` as C++, and Swift's importer as Objective-C in `gnu11`, and an interface header compiles in each
- Core Foundation, Core Graphics, Core Video, IOSurface, IOKit, Accelerate, Security, Network, XPC, dispatch, and `objc/runtime.h` compile in `.cpp`
- VideoToolbox and AudioToolbox compile in `.cpp`, and a `.cpp` including Foundation, AppKit, Metal, or Vision fails
- C headers include `<stdint.h>` and `<stddef.h>`, as `<cstdint>` fails in Swift's importer outside C++ interoperability
- Objective-C++ takes headers, as Apple clang refuses `import` in `.mm` and LLVM clang refuses a module interface compiled as C++
- Apple clang compiles `.cppm` as plain C++, refusing `export module` without `-fcxx-modules`, and Xcode holds no `clang-scan-deps` or `std` module
- Interface headers hold no `static inline` function, which a binding generator rewrites in its own language

## [03]-[BOUNDARIES]

| [INDEX] | [BOUNDARY]                 | [CRITERION]                                                                   |
| :-----: | :------------------------- | :---------------------------------------------------------------------------- |
|  [01]   | C API                      | Readers in more than one language, or a library loaded apart from its readers |
|  [02]   | C++ header or module       | C++ alone reads, compiled by one compiler with one standard library           |
|  [03]   | Swift C++ interoperability | Swift alone reads, and every client of its Swift module can enable it         |
|  [04]   | Objective-C header         | Objective-C and Swift alone read, and instances cross as delegates            |
|  [05]   | Swift `@c` function        | Swift implements, and C or C++ reads                                          |

- Swift modules built under C++ interoperability fail to import in a client built without it, `internal import` included
- C++ exceptions end a process whose Swift caller is compiled under C++ interoperability, and `noexcept` moves that end to the throwing function
- Scoped enumerations import as open enums, `std::function` parameters accept no closure, and Swift classes derive from no C++ class
- `@c @implementation public func` checks a Swift signature against its C header, and `@c public func` alone declares one in `-emit-clang-header-path`

## [04]-[STEPS]

1. List what each entry passes (value, borrowed memory, owned object, callback), and give each callback a thread and an end
2. Compile the header as C23 and C++26 under the warning set below
3. Read each reader's declarations of it before an entry is implemented, and change the header or its API notes until each type is the one wanted
4. Implement each entry `noexcept` over C++ functions, compiled with the warning set, hidden visibility, and `-ftrap-function=abort`
5. Link against the export list derived from the header, which fails for a declared entry without an `extern "C"` definition
6. Fail each C++ allocation of each entry in turn under AddressSanitizer, and read status, out parameters, and context ends
7. Run callbacks that remove themselves and calls from concurrent threads under ThreadSanitizer
8. Load the library in each host, and make a defect end the host in place of hanging it
9. Measure each entry the profile names

```bash
warnings=(-Weverything -Werror -Wno-c++98-compat-pedantic -Wno-pre-c++26-compat -Wno-nullability-extension -Wno-switch-default -Wno-thread-safety-negative -Wno-padded)
xcrun -sdk macosx clang -x c -std=c23 -Weverything -Werror -Wno-pre-c23-compat -Wno-nullability-extension -Wno-pragma-once-outside-header -fsyntax-only <header>
xcrun -sdk macosx clang++ -x c++ -std=c++26 "${warnings[@]}" -Wno-pragma-once-outside-header -fsyntax-only <header>
xcrun -sdk macosx clang++ -std=c++26 "${warnings[@]}" -fvisibility=hidden -ftrap-function=abort -c <source> -o <dir>/<source>.o
xcrun swift-synthesize-interface -module-name <Module> -I <folder> -sdk "$(xcrun --show-sdk-path)" -target "arm64-apple-macos$(xcrun --show-sdk-version)"
```

| [INDEX] | [WARNING_OFF]                 | [REASON]                                                             |
| :-----: | :---------------------------- | :------------------------------------------------------------------- |
|  [01]   | `-Wno-c++98-compat-pedantic`  | Reports each form newer than C++98, designated initializers included |
|  [02]   | `-Wno-pre-c++26-compat`       | Reports each C++26 form in LLVM clang                                |
|  [03]   | `-Wno-nullability-extension`  | Reports `_Nullable` and `_Nonnull`, which Swift and ClangSharp read  |
|  [04]   | `-Wno-switch-default`         | Asks for the `default` label `-Wcovered-switch-default` refuses      |
|  [05]   | `-Wno-thread-safety-negative` | Asks each function locking a libc++ mutex to declare it unheld       |
|  [06]   | `-Wno-padded`                 | Reports layout, which `-Xclang -fdump-record-layouts` prints         |

- `xcrun -sdk macosx` keeps `/usr/local/include` off the search path, where `-Werror` fails on `-Wpoison-system-directories`
- Objective-C++ sources add `-fobjc-arc`
- Step 6 links a failing `operator new` into the library's test build, as one in the test program fails framework allocations and ends the process there

## [05]-[LANGUAGE]

Feature macros of each installed compiler decide what an entry's implementation uses, `__cpp_lib_` macros from `<version>` and `__cpp_` macros from an empty file:

```bash
echo '#include <version>' | xcrun clang++ -std=c++26 -x c++ -E -dM - | rg '__cpp_lib_(inplace_vector|simd|submdspan|expected)'
```

| [INDEX] | [NEED]                        | [FORM]                                                     | [UNAVAILABLE]                       |
| :-----: | :---------------------------- | :--------------------------------------------------------- | :---------------------------------- |
|  [01]   | Owner of a C object           | `std::unique_ptr` with a stateless deleter, `std::out_ptr` | `std::indirect`, `std::polymorphic` |
|  [02]   | Precondition of an entry      | Status, libc++ hardening behind it                         | Contracts                           |
|  [03]   | Callable stored past its call | Function pointer and owned context                         | `std::move_only_function`           |
|  [04]   | Callable called before return | Function template                                          | `std::function_ref`                 |
|  [05]   | Strided buffer                | `std::mdspan`                                              | `std::submdspan`                    |
|  [06]   | Fixed-capacity sequence       | `std::array` and a count                                   | `std::inplace_vector`               |
|  [07]   | Vector arithmetic             | `<simd/simd.h>`                                            | `<simd>`                            |
|  [08]   | Binding or digest from types  | Binding generator over headers                             | Reflection                          |
|  [09]   | Bounds of a caller's memory   | `std::span` under libc++ hardening                         | `-fbounds-safety` in C++            |
|  [10]   | Dangling view                 | `[[clang::lifetimebound]]`, LLVM clang `-Wlifetime-safety` | Reports of that flag in Apple clang |

- `#pragma clang unsafe_buffer_usage begin` and `end` enclose functions turning a pointer and count into a span, and `-Wunsafe-buffer-usage` covers the rest

## [06]-[COST]

Ratios compare calls on Apple silicon measured interleaved in one process, smallest round of each form, under light and heavy machine load.

Native calls, against a call through a function pointer:

| [INDEX] | [CALL]                        | [RATIO]    |
| :-----: | :---------------------------- | :--------- |
|  [01]   | Block, cached `IMP`           | 1          |
|  [02]   | C function in another library | 1.3 to 1.9 |
|  [03]   | Message send                  | 2 to 3     |
|  [04]   | `respondsToSelector:`         | 4 to 6     |
|  [05]   | `@autoreleasepool`            | 7 to 10    |
|  [06]   | `CFRetain` and `CFRelease`    | 8 to 12    |

.NET calls, against a `DllImport` entry of blittable types:

| [INDEX] | [CALL]                                                | [RATIO]        |
| :-----: | :---------------------------------------------------- | :------------- |
|  [01]   | `LibraryImport` entry of blittable types              | 1              |
|  [02]   | Entry marked `SuppressGCTransition`                   | 0.7 to 0.95    |
|  [03]   | `delegate* unmanaged` from `NativeLibrary.GetExport`  | 1.3            |
|  [04]   | Entry taking pinned UTF-16 text                       | 1.6            |
|  [05]   | `UnmanagedCallersOnly` callback from native code      | 3 to 4         |
|  [06]   | Delegate callback from native code                    | 5 to 6         |
|  [07]   | Entry taking a `SafeHandle`                           | 9              |
|  [08]   | Entry marshalling a `string` to UTF-8                 | 22 to 26       |
|  [09]   | Call per element of a loop, against one call per loop | 45 per element |

- Loops cross once with a pointer and count
- Entries called per frame or per event take any form, as a millisecond holds hundreds of thousands of plain calls
- `SuppressGCTransition` entries hold every collection until they return, and one calling back into managed code ends the process
- Cached `IMP` values and function pointers replace message sends in loops alone, and a batched entry replaces both
- One pool encloses a loop, with one per iteration where each iteration allocates
- Forms under comparison run interleaved in one process over many rounds beside a control call, and each form's smallest round counts
