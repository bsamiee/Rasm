# [WORKSPACE]

CMake tree of the C++ packages Nx runs.

## [01]-[TREE]

Root `CMakeLists.txt` adds every package and suite to one tree:
- Root adds each outermost `CMakeLists.txt` under `libs/cpp/*` and `libs/cpp/*/*`, then each suite under `tests/libs/cpp/*` and `tests/libs/cpp/*/*`, with testing enabled in every preset
- `CMAKE_MODULE_PATH` holds `.config/cmake` and `tests/support/cpp`, and `CMAKE_PROJECT_INCLUDE` runs `package.cmake` after each `project()`
- `CMAKE_COMPILE_WARNING_AS_ERROR` fails each build on any warning, and `CMAKE_LINK_LIBRARIES_ONLY_TARGETS` refuses a link item naming no target
- `tests` joins `VCPKG_MANIFEST_FEATURES` before `project()` wherever `Catch2` stays enabled
- Root configure depends on `.config/cmake/triplets/llvm.cmake`, which the `xcode` and `unreal` triplets include
- Rules reach C++ through compiler warnings and clang-tidy alone, as ast-grep fails on C++26 forms and on Objective-C++

## [02]-[FAMILIES]

Families are configure presets of `CMakePresets.json` whose vcpkg triplet `.config/cmake/triplets/<family>.cmake` chainloads `.config/cmake/toolchains/<family>.cmake`, and each preset fixes one configuration:

| [INDEX] | [PRESET]     | [FAMILY] | [CONFIGURATION]  | [ADDS]                                        |
| :-----: | :----------- | :------- | :--------------- | :-------------------------------------------- |
|  [01]   | `default`    | `llvm`   | `Debug`          | `ctest` suites                                |
|  [02]   | `release`    | `llvm`   | `Release`        | Suites, `bench` benchmarks, `TXZ` package     |
|  [03]   | `asan`       | `llvm`   | `RelWithDebInfo` | Sanitizers `address;undefined`                |
|  [04]   | `tsan`       | `llvm`   | `RelWithDebInfo` | Sanitizer `thread`, Darwin and Linux alone    |
|  [05]   | `fuzz`       | `llvm`   | `RelWithDebInfo` | Sanitizers `fuzzer-no-link;address;undefined` |
|  [06]   | `lint`       | `llvm`   | `Debug`          | `clang-tidy` launchers, header-set checks     |
|  [07]   | `unreal`     | `unreal` | `Release`        | C++20, a build folder per engine root         |
|  [08]   | `xcode`      | `xcode`  | `RelWithDebInfo` | Package `rhino_sdk_cpp`, consumer tests       |
|  [09]   | `xcode-lint` | `xcode`  | `Debug`          | `rhino_sdk_cpp`, launchers, header-set checks |

Each family builds what its toolchain serves:
- `llvm` builds portable packages, suites, fuzz targets, and named modules with LLVM's clang and a private static libc++
- `xcode` builds portable packages, OS packages, and `libs/cpp/rhino` with Apple clang and the system libc++ Rhino and Apple frameworks load
- `unreal` builds the portable packages an Unreal plug-in names in its `.uplugin` `nx.packages`, at the engine's C++20
- Workflow presets serve a member when they disable no package a `REQUIRED` call of it or a member it links names (`@rasm/nx-cmake`)
- Members default to the first serving preset whose binary dir the workspace holds, and their cached Nx targets take those alone
- Members return before `project()` under `if(CMAKE_DISABLE_FIND_PACKAGE_<P> OR ...)` over each package their calls and linked members require, as configure refuses either
- Members leave `CMAKE_FIND_REQUIRED` unset, and find a package one platform needs through a call without `REQUIRED` read through `<P>_FOUND`, as the plugin reads `REQUIRED` per call
- Suites return before `project()` when the member they link is no target, as the root adds them after every member
- Suites requiring Catch2 return before `project()` where `CMAKE_DISABLE_FIND_PACKAGE_Catch2` is set, so a preset disabling `Catch2` serves no suite
- Root adds each outermost manifest alone, as the plugin folds a `project()` under a member's folder into that member
- List file paths opening `${CMAKE_SOURCE_DIR}`, `${CMAKE_CURRENT_SOURCE_DIR}`, `${CMAKE_CURRENT_LIST_DIR}`, or `${PROJECT_SOURCE_DIR}` into another member's folder draw a static edge to that member, which adds none of the packages it requires (`@rasm/nx-cmake`)
- `tree` sets `CMAKE_DISABLE_FIND_PACKAGE_rhino_sdk_cpp` and `xcode` clears it, so a member requiring the Rhino SDK builds in `xcode` alone under tag `os:darwin`, and a portable member builds in every family, `default` first
- `xcode` and `unreal` set `CMAKE_DISABLE_FIND_PACKAGE_Catch2`, so Catch2 suites build in `llvm` alone, and `xcode` runs the consumer test of a package requiring `rhino_sdk_cpp`
- `tree` sets `CMAKE_CXX_SCAN_FOR_MODULES` off for every family, so named modules build in a target turning `CXX_SCAN_FOR_MODULES` on, in code `llvm` alone builds
- `tidy` sets `CMAKE_VERIFY_INTERFACE_HEADER_SETS` and `CMAKE_VERIFY_PRIVATE_HEADER_SETS`, and `package.cmake` adds `<target>_verify_header_sets` to `all`, so `lint` and `xcode-lint` compile each header of a member's file sets alone
- `package.cmake` makes each member source depend on the clang-tidy program and `--config-file` its launcher names, so a config or tool change lints every unit again
- Members take `package.cmake`'s warning set as target options, so a member's CMake names no warning flag
- `package.cmake` links each shared member with `-exported_symbol,_rasm_*` on Darwin and a version script exporting `rasm_*` on Linux, so its binary exports the C face alone

## [03]-[TOOLCHAINS]

Toolchain files set standard library, hardening, and sanitizer flags through `CMAKE_<LANG>_*_INIT` variables, which reach every unit, every `try_compile`, and each vcpkg port a family's triplet builds static and release with that toolchain:
- `llvm` runs the first `clang++` on `PATH`, mise's LLVM row, with `-nostdlib++`, linking `libc++.a` through `-Wl,-load_hidden,` beside `-lc++abi` on macOS
- `llvm` links `libc++.a` and `libc++abi.a` through LLD, compiler-rt, and libunwind on Linux, building position-independent code and exporting neither archive's symbols
- Each toolchain includes `.config/cmake/toolchain.cmake`, which takes `/usr/bin/clang`, `/usr/bin/clang++`, and `.config/xcode.xcconfig`'s `MACOSX_DEPLOYMENT_TARGET` on macOS, each where its family names none, gives Objective-C++ the C++ flags, and includes `hardening.cmake`
- Toolchain files scope scratch names in `block(SCOPE_FOR VARIABLES PROPAGATE <result>)` and loop names through `CMP0124`, which vcpkg's policy version 3.16 leaves `OLD`
- `xcode` runs `/usr/bin/clang++` against `/usr/lib/libc++.1.dylib` for the host architecture, as macOS 27 runs on arm64 alone
- `unreal` runs `/usr/bin/clang++` and system libc++ on macOS, universal `arm64;x86_64` at the engine's `Mac_SDK.json` `DeploymentTarget`
- On Linux, `unreal` runs clang and libc++ of the SDK `LINUX_MULTIARCH_ROOT` names, else the in-tree one `Linux_SDK.json` names, as Unreal Build Tool does, under `-nostdinc++`, linking that SDK's `libc++.a` and `libc++abi.a`
- `unreal` compiles `-fno-rtti`, `-fvisibility-ms-compat`, and `-fvisibility-inlines-hidden`, and `-fno-exceptions` on Linux, as Unreal Build Tool compiles modules
- `.config/cmake/hardening.cmake` holds every hardening and sanitizer flag of C and C++ units in every family
- Hardening defines a libc++ mode on every host and `_MSVC_STL_HARDENING` on Windows alone, where `llvm` compiles against the MSVC STL
- `_FORTIFY_SOURCE=3` joins Linux builds outside `Debug` alone, and `-Wl,-dead_strip_dylibs` drops each Apple framework a binary binds no symbol of
- Members name no `-stdlib`, `_LIBCPP_*`, or `-fsanitize` flag, as a flag one target adds misses `try_compile` and the ports it links
- Nx hashes into a member the toolchain and triplets of its serving workflows, their includes, and files a triplet lists in `VCPKG_HASH_ADDITIONAL_FILES`

## [04]-[RHINO_SDK]

mise installs the newest `rhino_sdk_cpp` tag through row `http:rhino-sdk-cpp` at `RHINO_SDK_CPP_ROOT`, and `.config/cmake/Findrhino_sdk_cpp.cmake` reads it there:
- RhinoCommon keeps its NuGet `RhinoVersion` apart from that tag, so a native feature requires the tag's Rhino release
- Every search passes `PATHS ENV RHINO_SDK_CPP_ROOT NO_DEFAULT_PATH`, so no other SDK install mixes in, and `rhino_sdk_cpp_VERSION` comes from `Version.h`
- `rhino_sdk_cpp::RhCore`, `::OpenNURBS`, and `::RhMaterialEditor` are `SHARED IMPORTED` targets over the `.tbd` stubs of `lib/`, and `rasm-rhino` links each one it names
- `rhino_sdk_cpp::RhCore` gives `OBJCXX` units the defines, ARC, and other flags of the SDK's `XCConfig` files, its `inc` folder as a system include, and `-fobjc-link-runtime`
- Defines come from the `GCC_PREPROCESSOR_DEFINITIONS` row of `Debug.xcconfig` under `Debug` and of `Release.xcconfig` elsewhere
- Each xcconfig file and `Version.h` join `CMAKE_CONFIGURE_DEPENDS`, so an SDK release configures the tree again
- `rhino_sdk_cpp::RhCore` precompiles `rhinoSdkStdafxPreamble.h`, `rhinoSdk.h`, `RhRdkHeaders.h`, and `rhinoSdkChecks.h`, and a target turning `DISABLE_PRECOMPILE_HEADERS` on takes them as `-include` options
- Preset `tidy` sets `CMAKE_DISABLE_PRECOMPILE_HEADERS`, as LLVM's clang-tidy refuses a precompiled header Apple clang writes
- No Apple framework target exists, as `rasm-rhino` binds no Foundation or Metal symbol (`dyld_info -imports`) and passes protocol types alone
- Nx hashes the SDK through `$env{RHINO_SDK_CPP_ROOT}/Version.h` for members requiring `rhino_sdk_cpp`

## [05]-[RASM_RHINO]

`libs/cpp/rhino` is package `rasm-rhino`, `librasm-rhino.dylib`, namespace `rasm::rhino`, and one folder per Rhino SDK concept it covers:
- Concept folders are `runtime`, `input`, `display`, `document`, `events`, `modeling`, `render`, and `widgets`, each holding its face `<concept>/<concept>.h`, its `.mm` units, and its `state.hpp`
- `runtime/runtime.h` holds the status, session, handle, and aggregates every concept reads, and each other face header includes it alone
- Package includes name their path from the package folder (`"runtime/handles.hpp"`), the base directory of its header file sets
- `install(TARGETS)` puts the face file set under `${CMAKE_INSTALL_INCLUDEDIR}/rasm-rhino`, which exported targets and `.cps` files name as their include directory
- Package preset `xcode` packs the install tree as a `TXZ`, and release version actions move `project(VERSION)` by the package's own commits
- Release version actions move `COMPAT_VERSION` too, once the new version leaves the caret range of the stated one
- Entries are `rasm_rhino_<concept>_<object>_<verb>`: queries end `_read`, objects precede verbs, and creators take the SDK's verb (`rasm_rhino_modeling_radius_spline_make`)
- Types are `RasmRhino<Kind>` and macros `RASM_RHINO_<NAME>`, and `RASM_RHINO_ABI` (2) rises with each change to a face declaration's meaning or layout
- Each unit opens one `rasm::rhino::<concept>` namespace and defines its entries `extern "C"` inside it
- `runtime/handles.hpp` holds `Refusal`, `Pool`, `Registration<Callbacks>`, `ask`, and the `status_of` overloads every entry returns through
- `Pool` keeps one vector of slots chained through a free list and reserves a slot before its factory runs
- Slots a refusing or throwing factory held return to the free list with their generation advanced
- `Registration<Callbacks>` is move-only and calls `released` once, and `ask` calls `on` and answers `Missing` once the callback removed its engine's slot
- `runtime/decoding.hpp` decodes face values without an SDK type, so suites compile it in the `llvm` family: `elements_of(first, count)`, the package's one `unsafe_buffer_usage` region, `decode_each`, `build_from`, `boolean_of`, `flag_set_of`, and `positive`
- `runtime/interop.hpp` includes `decoding.hpp` beside `simple_array_of`, the `Mirrors` layout asserts, and the face geometry decoders
- `runtime/session.hpp` forward-declares each concept's state, which `runtime/library.mm` constructs, so a state edit recompiles its own concept alone
- Pools another thread reaches share one type with their mutex, as `Subscriptions` of `events/state.hpp` does

## [06]-[BINDINGS]

Target `GenerateNativeMethods` of `libs/dotnet/rhino/Rasm.Rhino/Rasm.Rhino.csproj` runs ClangSharpPInvokeGenerator over every face header into one `NativeMethods.g.cs`:

| [INDEX] | [ARGUMENT]                                             | [EFFECT]                                                                        |
| :-----: | :----------------------------------------------------- | :------------------------------------------------------------------------------ |
|  [01]   | `--language c --std c17`                               | Parses each header as C17                                                       |
|  [02]   | `--additional -ffreestanding`                          | Reads `stdint.h` and `stddef.h` from clang's resource directory                 |
|  [03]   | `--additional --target=arm64-apple-macos`              | Parses for the dylib's one target                                               |
|  [04]   | `--resource-directory <dir>`                           | Takes the resource directory `clang++ -print-resource-dir` prints               |
|  [05]   | `--include-directory <package>`                        | Resolves `"runtime/runtime.h"`, which each face header includes                 |
|  [06]   | `--config types=unix`                                  | Takes Unix type defaults on every host                                          |
|  [07]   | `--generate disable-runtime-marshalling`               | Asks for `[assembly: DisableRuntimeMarshalling]`                                |
|  [08]   | `--generate helper-types`                              | Writes `NativeTypeNameAttribute` and the assembly attributes asked for          |
|  [09]   | `--generate generated-code=type`                       | Marks each generated type `[GeneratedCode]`                                     |
|  [10]   | `--generate macro-bindings`                            | Writes `RASM_RHINO_ABI` as a C# constant typed by its value                     |
|  [11]   | `--generate enum-member-type-name=false`               | Strips its enumeration's name from each enumerator (`RasmRhinoStatus.Done`)     |
|  [12]   | `--generate file-scoped-namespaces`                    | Writes the namespace form `.editorconfig` requires                              |
|  [13]   | `--exclude <Name> --remap <Name>=<Type>`               | Binds a face aggregate or flag mask to its C# type, one per `_FaceRemap`        |
|  [14]   | `--namespace`, `--method-class-name`, `--library-path` | Names the namespace, the class `NativeMethods` holding entries, the dylib       |
|  [15]   | `--with-access-specifier *=Internal`                   | Declares every generated member `internal`                                      |
|  [16]   | `--output NativeMethods.g.cs.tmp`                      | Writes a file the target moves over `NativeMethods.g.cs` once generation passes |

Generation reads one LLVM and keeps its inputs:
- Generator releases follow the `latest` mise row, and an explicit resource directory replaces its search for an installed clang of its own LLVM major
- `clang++` on `PATH` is the repository's LLVM, so generation, clang-tidy, and clang-format read one LLVM major
- ClangSharp's native library names Homebrew's `libzstd.1.dylib` by absolute path, so on macOS hosts alone the Exec sets `DYLD_FALLBACK_LIBRARY_PATH` to the `lib/` folder holding the resource directory
- `dyld` finds `libzstd.1.dylib` there by leaf name once the absolute path misses, as the generator's ad hoc signature carries no hardened runtime
- `ListNativeMethodsInputs` writes the generator's release and `clang++ -dumpversion` beside the face headers, so a new release generates again in MSBuild as in the Nx hash
- Code generation keeps the generator's default .NET release, the one the repository builds, as `--config codegen=latest` names a newer one
- Native code writes the fields of each generated struct, so a `[NativeMethods.g.cs]` section of `.editorconfig` sets CS0649 to none
- `_FaceRemap` rows bind aggregates matching a RhinoCommon value type in every release a product loads in, and C# passes the value unconverted
- `_FaceRemap` rows bind each `uint32_t` flag mask to its `FlagBits` enumeration, which the generator declares over `uint`, so C# fields and parameters hold typed bits
- Projects referencing Rasm.Rhino copy each `NativeAsset` row of their `RuntimeIdentifier`, else the SDK's, through root `Directory.Build.targets`
- `librasm-rhino.dylib` sits beside `Rasm.Rhino.dll` in a `.rhp`'s `lib/` and a test project's output, and packs at `runtimes/osx-arm64/native/`

`Rasm.Rhino/Native.cs` holds the managed side of every entry:
- `NativeSession.Open` passes the product's plug-in id and the generated `RASM_RHINO_ABI` to `rasm_rhino_open`
- `NativeSession` is a `SafeHandle` that `Session` disposes on Rhino's UI thread, and no finalizer calls `rasm_rhino_close`
- `NativeSession.Invoke` references the handle during its call, so the close follows the last call in progress and later calls answer `Missing`
- `ToFin` maps each status onto the `RhinoReason` of the same name in one exhaustive switch
- `.config/.globalconfig` silences CS8524, as analyzers RASM3002 and RASM3004 refuse a catch-all arm
- `Native.Call`, `Native.Find`, and `Native.Acquire` run each native call on Rhino's UI thread through `.OnUiThread()`, so face code tests no thread
- `Native.Acquire` holds each engine as a scoped resource whose release calls the removal entry, taking `Missing` as an engine Rhino destroyed
- `NativeHandle` passes its handle to its issuing session alone, as handle generations start at 1 in each session
- `Native.Register` passes a handler through one `GCHandle<object>`, disposed on every outcome but `Done`, a throw included
- `Native.Dispatch` tests `Target is TContext` and runs the handler in one `Session.Run` answering `Declined` on failure, and `Native.Released` disposes the handle in one of its own
- Analyzer RASM2204 requires one `Session.Run` per `[UnmanagedCallersOnly]` body, as an exception leaving one aborts Rhino
- C# takes SDK pointers from `Interop.NativeGeometryConstPointer`, `Interop.RhinoObjectConstPointer`, and `Interop.NativeNonConstPointer`, and keeps their RhinoCommon owner alive through `GC.KeepAlive` after the call

## [07]-[CHECKS]

Every finding fails its run:
- `nx check <project>` builds a member under its first workflow whose preset sets `CMAKE_CXX_CLANG_TIDY` and `CMAKE_OBJCXX_CLANG_TIDY` (`lint` for `llvm`, `xcode-lint` for `xcode`)
- Lint builds run clang-tidy beside each compile with `--experimental-custom-checks` and `--config-file=.config/.clang-tidy`
- `WarningsAsErrors: '*'` raises each check, each compiler warning clang-tidy reports as `clang-diagnostic-<flag>`, and a query check failing to parse (`clang-tidy-config`)
- Every header outside a system include directory reports its findings under clang-tidy's default header filter, and SDK headers stay silent
- `nx fix <project>` runs the lint build with findings as warnings, exports each fix-it, and applies them through `clang-apply-replacements --format`
- `hk fix <paths>` formats C++, Objective-C++, and Metal units through clang-format and root `.clang-format`, and runs no clang-tidy
- Findings are fixed at their cause, so `NOLINT` comments and `#pragma clang diagnostic` suppressions stay out

Options of `.config/.clang-tidy` that depart from each check's default:
- `bugprone-unused-return-value.CheckedFunctions` repeats the built-in list beside `^::rasm::.*$`, and `CheckedReturnTypes` repeats it beside `std::expected`, `std::optional`, and `std::unique_ptr`, as a set value replaces the default
- `bugprone-exception-escape` ignores `bad_array_new_length` and `length_error`, a size past `max_size`, as it ignores `bad_alloc`
- It ignores `bad_optional_access` and `bad_variant_access`, which `custom-throwing-member` and `custom-variant-access` report at each access, as libc++ throws them only after a test exception analysis cannot read
- It ignores stdexec's `__assertion_failure`, which `STDEXEC_ASSERT` throws inside `if consteval` alone, ending constant evaluation
- `cppcoreguidelines-special-member-functions.AllowImplicitlyDeletedCopyOrMove` passes a class whose base deletes copy and move
- `readability-function-size.NestingThreshold` is 4, and `readability-identifier-length` minimums are 2
- `readability-qualified-auto.IgnoreAliasing` is false, as libc++ declares array and string view iterators as pointers and Microsoft's STL as classes

Rules no published check reads are query checks under `CustomChecks`, each reporting as `custom-<name>`:

| [INDEX] | [CHECK]              | [REPORTS]                                                               | [WRITE]                                |
| :-----: | :------------------- | :---------------------------------------------------------------------- | :------------------------------------- |
|  [01]   | `member-visit`       | `std::visit` over one variant                                           | Variant's `visit` member               |
|  [02]   | `variant-access`     | `std::get`, `std::get_if` on a variant                                  | Variant's `visit` member               |
|  [03]   | `type-test`          | `holds_alternative`, `index()`, `is_same_v` in `if constexpr`           | `visit` member, overload per type      |
|  [04]   | `rtti`               | `dynamic_cast`, `typeid`                                                | `visit` member, virtual member         |
|  [05]   | `const-cast`         | `const_cast` outside a system header function's argument                | Mutable reference from the owner       |
|  [06]   | `base-copy`          | Copy constructor default-constructing a copyable base                   | Base initialized from the source       |
|  [07]   | `unscoped-enum`      | Unscoped `enum` outside `extern "C"`                                    | `enum class` over a stated type        |
|  [08]   | `union-access`       | Member access of a union outside `extern "C"`                           | `std::variant`, its `visit` member     |
|  [09]   | `index-sequence`     | `std::index_sequence`, `std::integer_sequence` family                   | Pack index, binding pack, `std::apply` |
|  [10]   | `leading-return`     | Return type other than `void` before a function's name                  | `auto <name>(<parameters>) -> <type>`  |
|  [11]   | `nullable-pointer`   | Pointer parameter or return                                             | Reference, `std::optional<T&>`, view   |
|  [12]   | `pair-signature`     | `std::pair` or `std::tuple` parameter or return                         | Aggregate naming each field            |
|  [13]   | `sentinel-return`    | `return -1`, `npos`, `NSNotFound`                                       | `std::optional`, `std::expected`       |
|  [14]   | `throw-expression`   | `throw`                                                                 | `std::expected` return                 |
|  [15]   | `throwing-member`    | `at`, `value` of an outcome, `std::sto*`                                | `operator[]`, `and_then`, `from_chars` |
|  [16]   | `static-local-state` | `static` or `thread_local` local other than `constexpr`                 | `constexpr`, state passed in           |
|  [17]   | `lambda-state`       | `mutable` lambda                                                        | State passed in, `this auto&& self`    |
|  [18]   | `loop-accumulator`   | Loop folding into an outer local or parameter                           | Named reduction, `std::ranges::to`     |
|  [19]   | `ambient-input`      | Clock, environment, locale, or random read off an entry point           | Argument its entry point reads         |
|  [20]   | `stop-aware-thread`  | `std::thread`, `detach`, `std::async`, `pthread_create`, sleep          | `std::jthread` and its `stop_token`    |
|  [21]   | `runtime-binding`    | `dlopen`, `dlsym`, `NSClassFromString`, key-value coding                | Symbol named in code                   |
|  [22]   | `c-export`           | Entry without `nothrow`, `bool`, character, `long`, unqualified pointer | `nothrow`, fixed width, nullability    |
|  [23]   | `attribute-ban`      | Attribute the C++ skill bans                                            | Form the C++ skill names               |

Each query check reads what its rule needs and skips what its rule permits:
- `member-visit` skips `std::visit` over more than one variant, which no member form takes
- `throwing-member` reads `at` of standard and `immer` classes, and `value` of `std::optional` and `std::expected` alone, so `std::error_code::value` passes
- `unscoped-enum`, `union-access`, `nullable-pointer`, and `leading-return` skip C declarations, and `c-export` reads those in headers alone, as a face's definitions sit in `.mm` units
- `union-access` takes the place of `cppcoreguidelines-pro-type-union-access`, which reports a C face's tagged union, and skips unions a system header declares (`ON_U`)
- `rtti` skips a `dynamic_cast` to a class a system header declares outside `std`, as an SDK extending an interface through derived versions states no other route
- `const-cast` takes the place of `cppcoreguidelines-pro-type-const-cast` and skips a cast passed straight to a function a system header declares outside `std`
- SDK lookups return `const` objects that the SDK's own functions take as mutable pointers, so the cast sits in that call's argument list
- `base-copy` takes the place of `bugprone-copy-constructor-init` and skips a base outside `std` a system header declares with a deprecated implicit copy constructor
- Implicit copy constructors copy an owning pointer as a value, so a copy default-constructs such a base and copies state through its declared members
- `leading-return` reads overrides, so an SDK override writes `auto OnKeyDown(unsigned int key, unsigned int flags) -> bool override`
- `nullable-pointer` and `pair-signature` skip overrides, whose base states the signature, and read a template's pattern alone
- `nullable-pointer` skips lambda parameters, which the lambda's caller states (a `dispatch_apply_f` context), and reads lambda returns
- `nullable-pointer` reports a parameter referring to a pointer (`const T* const&`)
- `nullable-pointer` passes the pointer of a function taking it and its `std::size_t` count and returning a `std::span` or a template over it, the C span form
- `nullable-pointer` passes Objective-C object pointers (`id<MTLDevice>`) and pointer typedefs Clang or a system header declares (`SEL`, `CFStringRef`)
- `pair-signature` skips a pair or tuple depending on a template parameter, as a tuple over a pack holds unlike values with no field names
- `pair-signature` skips lambdas, whose `std::pair` return orders a projection lexicographically
- `lambda-state` skips `static` lambdas and lambdas taking `this auto&& self`, which reach captures through the closure's value category
- `loop-accumulator` skips a variable its loop condition reads, as that variable controls the loop
- `loop-accumulator` skips a variable its loop reads outside the fold, as that loop performs an effect per element
- `sentinel-return` reports `-1` alone among negative literals
- `type-test` reports a bare `std::is_same_v` condition, which an uninstantiated template holds with no enclosing expression
- `ambient-input` reads no body of `main`, an `extern "C"` function (a face entry, `LLVMFuzzerTestOneInput`), or a host callback, and a lambda inside one is a callable of its own
- Host callbacks are overrides of a system header's method (`ExecConduit`), and overrides in a template over a parameter base, unknown until instantiation
- `ambient-input` skips template instantiations, so an injected clock type's `now()` is its caller's choice, and reports a clock a template's own body names
- `c-export` requires a nullability qualifier on each top-level pointer, and `-Wnullability-completeness` reports every inner level once one is qualified
- `attribute-ban` matches a declaration attribute by kind, so `[[gnu::noinline]]`, `__attribute__((noinline))`, and `[[clang::noinline]]` report alike
- `attribute-ban` reports every attributed loop, loop pragmas included, as Clang attaches `#pragma clang loop` and `#pragma unroll` to their loop as statement attributes

Forms below pass every check, so review refuses each:
- `_Null_unspecified`, `_Nullable_result`, `clang::blocking`, `clang::allocating`, and `clang::nonallocating`, type attributes no registered matcher reads
- `#pragma clang assume_nonnull`, which leaves no node and makes each unqualified pointer in its region `_Nonnull`
- `lifetime_capture_by` naming `this`, `global`, or `unknown` in either spelling, one attribute kind with a required `lifetime_capture_by(p)`
- `nothrow` outside a C face header, a non-throwing exception specification no matcher tells from `noexcept`
- `if constexpr (std::same_as<T, U>)`, as no registered matcher names a concept specialization
- `[[likely]]` or `[[unlikely]]` on `return f(x)`, the position `attribute-ban` leaves to `[[clang::musttail]]`
- Clock, environment, or random read in an override of a template whose base parameter a Rasm class fills, which `ambient-input` reads as a host callback
- `std::ignore = f()`, which `bugprone-unused-return-value` reads as a use of its result
- `const_cast` in a system header function's argument over an object Rasm holds `const` by its own choice, which `const-cast` reads as an SDK lookup's result
- Accumulation through a reference capture in an algorithm's lambda, or into a member, which `loop-accumulator` reads past

## [08]-[TESTS]

`tests/support/cpp/tests.cmake` declares the test kinds a suite adds:
- `add_reject_tests` compiles each case expecting a refusal, reading its object's command from `compile_commands.json` in `reject.cmake` under `cmake -P`
- `add_fuzz_test` links a harness against libFuzzer under `fuzz` alone, running it over its corpus for `RUNS` inputs
- Other workflows compile a harness's sources as an object library, which `lint` reads
- `add_consumer_test` builds a member with the suite, installs it into a prefix a setup fixture empties, and builds and tests a consumer project against that prefix
- `tests/libs/cpp/rhino/runtime` tests `runtime/handles.hpp` and `runtime/decoding.hpp` through Catch2 cases, reject cases, and a `Pool` model fuzz harness in the `llvm` family
- `tests/libs/cpp/rhino/package` installs `rasm-rhino` and builds a C consumer of every face header in `xcode`
- `nx test <project> -c <workflow>` runs a package's suites under one sanitizer workflow, each building `llvm` at `RelWithDebInfo` with debug hardening

| [INDEX] | [WORKFLOW] | [SANITIZERS]                             | [REPORTS]                                                                   |
| :-----: | :--------- | :--------------------------------------- | :-------------------------------------------------------------------------- |
|  [01]   | `asan`     | `address`, `undefined`                   | Out of bounds, use after free, return, or scope, leak, initialization order |
|  [02]   | `tsan`     | `thread`                                 | Data race, lock order inversion                                             |
|  [03]   | `fuzz`     | `fuzzer-no-link`, `address`, `undefined` | Crash or `asan` report on an input libFuzzer generates                      |

- Hidden test preset `sanitizers` sets `ASAN_OPTIONS`, `LSAN_OPTIONS`, and `UBSAN_OPTIONS` for `asan` and `fuzz`, and `tsan` sets `TSAN_OPTIONS`, each with `halt_on_error` where its runtime reads it
- `LSAN_OPTIONS` turns on leak detection, as `detect_leaks=1` in `ASAN_OPTIONS` ended every process on Windows

## [09]-[DEBUGGING]

Native stops run through the `debugger` MCP server (`mcp-debugger`, language `cpp`):
- `CODELLDB_PATH` of mise `[env]` names the adapter of row `github:vadimcn/codelldb`, which `mcp-debugger` runs in place of the CodeLLDB it bundles
