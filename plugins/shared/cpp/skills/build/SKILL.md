---
name: build
description: "Use when configuring, building, packaging, or checking C, C++, or Objective-C++ under CMake, covering workspace layout, presets, toolchain files, vcpkg manifests and triplets, package export, clang-tidy, clang-format, clangd, sanitizer builds, and diagnosis of configure, link, and stale-tree failures"
---

# [BUILD]

Covers CMake workspaces of C23, C++26, Objective-C++26, mixed Swift-C++ targets, SwiftPM C/C++/Metal targets, and the vcpkg packages they build.

[REFERENCES]:
- [01]-[PACKAGES](references/packages.md): Manifests, triplets, and caches of vcpkg, Common Package Specification, and SBOM export
- [02]-[CHECKS](references/checks.md): Warnings, custom `clang-tidy` checks, `clang-format`, `clangd`, and bounds-safety checks

Use `cpp:debugging` for a sanitizer report or a defect at run time, `cpp:interoperability` for C23 interfaces, Swift bridging annotations, and symbol exports, and `cpp:metal` for MSL compiler flags and validation layers.

## [01]-[WORKSPACE]

One root configures every member in one tree, and each member declares its own `project()`:

```cmake
cmake_minimum_required(VERSION 4.5)
project(<workspace> LANGUAGES C CXX SPDX_LICENSE <license> HOMEPAGE_URL <url>)
set(CMAKE_COMPILE_WARNING_AS_ERROR ON)
set(CMAKE_LINK_WARNING_AS_ERROR ON)
set(CMAKE_C_STANDARD_REQUIRED ON)
set(CMAKE_C_EXTENSIONS OFF)
set(CMAKE_CXX_STANDARD_REQUIRED ON)
set(CMAKE_CXX_EXTENSIONS OFF)
set(CMAKE_LINK_LIBRARIES_ONLY_TARGETS ON)
set(CMAKE_VISIBILITY_INLINES_HIDDEN ON)
set(CMAKE_PROJECT_INCLUDE "${CMAKE_CURRENT_SOURCE_DIR}/cmake/member.cmake")
enable_testing()
file(GLOB members CONFIGURE_DEPENDS RELATIVE "${CMAKE_CURRENT_SOURCE_DIR}" "packages/*/*/CMakeLists.txt" "tests/*/*/CMakeLists.txt")
list(TRANSFORM members REPLACE "/CMakeLists.txt$" "")
foreach(member IN LISTS members)
    add_subdirectory("${member}")
endforeach()
```

Each setting owns one layer, and restating it in another layer splits configuration once either changes:

| [INDEX] | [LAYER]                 | [OWNS]                                                                      |
| :-----: | :---------------------- | :-------------------------------------------------------------------------- |
|  [01]   | Preset                  | Generator, tree folder, build type, language standard, toolchain, features  |
|  [02]   | Toolchain file          | Compilers, standard library, and flags every target and every package takes |
|  [03]   | Triplet                 | Architecture, linkage, and toolchain of packages vcpkg builds               |
|  [04]   | Root `CMakeLists.txt`   | Defaults every member reads, member discovery list                          |
|  [05]   | `CMAKE_PROJECT_INCLUDE` | Warnings, export, and metadata every member's `project()` would repeat      |
|  [06]   | Member `CMakeLists.txt` | Targets, sources, file sets, and links                                      |

- `CMAKE_PROJECT_INCLUDE` runs after each `project()`, and `cmake_language(DEFER CALL <fn>)` runs after the member declares its targets
- Members gate on a vcpkg feature before `project()`, as `CMAKE_DISABLE_FIND_PACKAGE_<Package>` skips non-`REQUIRED` packages alone
- Members holding a header-only target every tree reads declare it after `project()`, then gate remaining targets and languages
- `CMAKE_LINK_LIBRARIES_ONLY_TARGETS` rejects bare frameworks; link Apple frameworks via `"SHELL:-framework AppKit"` or `find_library` targets
- CMake drops repeated options, so `-Xclang <a> -Xclang <b>` becomes `-Xclang <a> <b>`; wrap pairs with `"SHELL:-Xclang <a>"`
- C++20/26 targets scan sources per flag set, so workspaces without C++ modules set `CMAKE_CXX_SCAN_FOR_MODULES` to `OFF`

### [01.1]-[FILE_SETS]

Members export headers as `FILE_SET HEADERS`, which installs them and gives each consumer the base directory as an include root:

```cmake
if(NOT <feature> IN_LIST VCPKG_MANIFEST_FEATURES)
    return()
endif()
project(<member> VERSION <version> LANGUAGES C CXX)
add_library(<member> SHARED src/<member>.cpp)
target_sources(<member> PUBLIC FILE_SET HEADERS BASE_DIRS include FILES include/<member>/<member>.h)
target_sources(<member> PRIVATE FILE_SET private_headers TYPE HEADERS BASE_DIRS src FILES src/<member>.hpp)
install(TARGETS <member> EXPORT <member> FILE_SET HEADERS)
```

- `$<TARGET_PROPERTY:<member>,HEADER_SET>` lists headers for extract-API or generator commands with `COMMAND_EXPAND_LISTS`
- `VERIFY_INTERFACE_HEADER_SETS` compiles generated stubs per header, whereas main-file checks skip headers unless added to a `SOURCES` set
- Headers added to `SOURCES` with `-xc-header` or `-xc++-header` and `SHELL:-Xclang -emit-obj` run through `clang-tidy` and `clangd` directly
- Interface libraries compile no source, so a lint build adds an object library linking the interface target and compiling its headers as `SOURCES`
- Pure-MSL shader headers stay in `FILE_SET msl_headers` outside C23 header lint targets so `-xc-header` skips `-Wempty-translation-unit`

### [01.2]-[SWIFT_AND_MIXED_TARGETS]

CMake 4.5 builds mixed Swift and C++26 targets cleanly when Swift modules enable C++ interoperability via target compile options:

```cmake
project(<mixed_pkg> LANGUAGES CXX Swift)
add_library(core_cxx STATIC core.cpp)
target_sources(core_cxx PUBLIC FILE_SET HEADERS BASE_DIRS include FILES include/core/engine.hpp)
target_compile_features(core_cxx PUBLIC cxx_std_26)

add_library(swift_bridge STATIC bridge.swift)
set_target_properties(swift_bridge PROPERTIES Swift_COMPILATION_MODE wholemodule)
target_compile_options(swift_bridge PRIVATE "$<$<COMPILE_LANGUAGE:Swift>:-cxx-interoperability-mode=default>")
target_link_libraries(swift_bridge PRIVATE core_cxx)
```

SwiftPM packages configure C23, Objective-C++26, and Metal `BuildToolPlugin` targets explicitly in `Package.swift`:

```swift
.target(
    name: "PlatformBridge",
    path: "Sources/PlatformBridge",
    cSettings: [.unsafeFlags(["-std=c23"])],
    cxxSettings: [.unsafeFlags(["-std=c++26", "-fobjc-arc"])],
    linkerSettings: [.linkedFramework("AppKit")]
),
.target(
    name: "RenderShaders",
    dependencies: ["ShaderLayout"],
    path: "Sources/RenderShaders",
    exclude: ["shaders.json"],
    plugins: [.plugin(name: "ShaderPlugin")]
)
```

- Swift `CXXLanguageStandard` caps at `.cxx2b`, so C++26/ObjC++26 SwiftPM targets pass `cxxSettings: [.unsafeFlags(["-std=c++26", "-fobjc-arc"])]`
- Pair C target `cSettings` (`-std=c23`) with `.unsafeFlags(["-Xcc", "-std=c23"])` in Swift `swiftSettings` so `ClangImporter` matches C23
- Use `internal import` for C23/C++ targets in exported Swift `.library` products so `.unsafeFlags` never leak into `.swiftinterface` files
- Gate `-warn-soft-deprecated` on `resources == nil && (plugins?.isEmpty ?? true)` because SwiftPM generates `URL(fileURLWithPath:)` accessors
- Build `.metal` shaders in a `BuildToolPlugin` reading `shaders.json` and `metal.cfg`, listing headers under `-I` roots in `inputFiles`

### [01.3]-[FILE_API]

External tools inspect configured CMake trees through File API replies rather than parsing `CMakeCache.txt` or `build.ninja`:
- Empty query files `codemodel-v2`, `cache-v2`, `toolchains-v1`, or `cmakeFiles-v1` under `<tree>/.cmake/api/v1/query/client-<id>/` request replies
- Queries inside `CMAKE_CONFIG_DIR` (`~/Library/Application Support/CMake`) apply to all trees; replies appear in `<tree>/.cmake/api/v1/reply/`

## [02]-[PRESETS]

Hidden bases own shared families (`tree`, `llvm`, `xcode`, `tidy`, `tidy-fix`), while visible presets select build type, vcpkg manifest features, and sanitizer sets:

```json
{
    "version": 13,
    "configurePresets": [
        { "name": "tree", "hidden": true, "generator": "Ninja", "binaryDir": "${sourceDir}/.artifacts/cmake/${presetName}",
          "toolchainFile": "$env{VCPKG_ROOT}/scripts/buildsystems/vcpkg.cmake",
          "errors": { "author": true, "unusedCli": true, "nonTargetDirective": true },
          "cacheVariables": { "CMAKE_C_STANDARD": "23", "CMAKE_CXX_STANDARD": "26", "CMAKE_CXX_SCAN_FOR_MODULES": false, "CMAKE_EXPORT_COMPILE_COMMANDS": true } },
        { "name": "llvm", "hidden": true, "inherits": "tree",
          "cacheVariables": { "VCPKG_TARGET_TRIPLET": "llvm", "VCPKG_CHAINLOAD_TOOLCHAIN_FILE": "${sourceDir}/.config/cmake/toolchains/llvm.cmake" } },
        { "name": "tidy", "hidden": true,
          "environment": { "CLANG_TIDY": "clang-tidy;--experimental-custom-checks;--config-file=${sourceDir}/.clang-tidy;--checks=custom-*" },
          "cacheVariables": { "CMAKE_C_CLANG_TIDY": "$env{CLANG_TIDY}", "CMAKE_CXX_CLANG_TIDY": "$env{CLANG_TIDY}", "CMAKE_OBJCXX_CLANG_TIDY": "$env{CLANG_TIDY}", "CMAKE_DISABLE_PRECOMPILE_HEADERS": true } },
        { "name": "asan", "inherits": "llvm", "cacheVariables": { "CMAKE_BUILD_TYPE": "RelWithDebInfo", "APP_SANITIZERS": "address;undefined;integer", "VCPKG_TARGET_TRIPLET": "llvm-asan" } },
        { "name": "lint", "inherits": ["llvm", "tidy"], "cacheVariables": { "CMAKE_BUILD_TYPE": "Debug" } }
    ]
}
```

```json
"testPresets": [
    { "name": "asan", "configurePreset": "asan", "output": { "outputOnFailure": true }, "execution": { "noTestsAction": "error" },
      "environment": { "MTL_DEBUG_LAYER": "1", "MTL_SHADER_VALIDATION": "1", "MTL_SHADER_VALIDATION_REPORT_TO_STDERR": "1", "MTL_SHADER_VALIDATION_ABORT_ON_FAULT": "1" } }
]
```

- `inherits` resolves left-to-right; first base defining a field wins
- `cmake --build` reconfigures after `CMakeLists.txt` or toolchain edits, whereas `CMakePresets.json` edits require `cmake --preset <name>`
- `$env{VAR}` reads preset environment variables before configure, while `$penv{VAR}` reads caller environment variables (`$penv{ASAN_OPTIONS}`)
- `errors.author` plus `nonTargetDirective` rejects folder-wide commands (`add_compile_options`), keeping settings per-target
- Benchmark presets (`xcode-bench` / `release`) share the base feature set (`benchmark` included) so CI avoids building duplicate vcpkg trees

## [03]-[TOOLCHAINS]

Toolchain files run at each `project()`, `enable_language()`, and try-compile, seeding `_INIT` cache variables:

```cmake
include_guard(GLOBAL)
cmake_policy(VERSION 4.5)
find_program(CMAKE_CXX_COMPILER clang++ REQUIRED)
execute_process(COMMAND "${CMAKE_CXX_COMPILER}" -print-prog-name=clang OUTPUT_VARIABLE clang OUTPUT_STRIP_TRAILING_WHITESPACE COMMAND_ERROR_IS_FATAL ANY)
find_program(CMAKE_C_COMPILER "${clang}" REQUIRED)
foreach(language IN ITEMS C CXX)
    string(APPEND CMAKE_${language}_FLAGS_INIT " -fstack-protector-strong -fstrict-flex-arrays=3 -ffp-contract=off -ftrap-function=abort -ffile-prefix-map=${CMAKE_SOURCE_DIR}=.")
    string(APPEND CMAKE_${language}_FLAGS_DEBUG_INIT " -ftrivial-auto-var-init=pattern")
    string(APPEND CMAKE_${language}_FLAGS_RELEASE_INIT " -ftrivial-auto-var-init=zero")
endforeach()
string(APPEND CMAKE_CXX_FLAGS_DEBUG_INIT " -D_LIBCPP_HARDENING_MODE=_LIBCPP_HARDENING_MODE_DEBUG")
string(APPEND CMAKE_CXX_FLAGS_RELEASE_INIT " -D_LIBCPP_HARDENING_MODE=_LIBCPP_HARDENING_MODE_EXTENSIVE")
set(CMAKE_OBJCXX_COMPILER "${CMAKE_CXX_COMPILER}")
foreach(var IN ITEMS FLAGS FLAGS_DEBUG FLAGS_RELEASE FLAGS_RELWITHDEBINFO STANDARD_LIBRARIES)
    if(DEFINED CMAKE_CXX_${var}_INIT)
        set(CMAKE_OBJCXX_${var}_INIT "${CMAKE_CXX_${var}_INIT}")
    endif()
endforeach()
```

- `_INIT` variables seed first configure alone; toolchain changes reach an existing tree through `cmake --fresh --preset <name>`
- `vcpkg.cmake` runs chained toolchains under older policies unless the file opens with `cmake_policy(VERSION 4.5)`
- `-ftrap-function=abort` ensures `__builtin_verbose_trap`, libc++ hardening traps, and UBSan traps emit `SIGABRT` (`134`) instead of spinning
- Objective-C++ reads `CMAKE_OBJCXX_*_INIT` instead of `CMAKE_CXX_*_INIT`, so copy C++ compiler and `_INIT` variables to `OBJCXX`
- Propagate `SDKROOT` into `CMAKE_OSX_SYSROOT` and `MACOSX_DEPLOYMENT_TARGET` in `CMAKE_SYSTEM_ENVIRONMENT_ID` so SDK upgrades refresh caches
- `-ffile-prefix-map=<source>=.` strips absolute workspace paths from `__FILE__` and debug info for reproducible build outputs

### [03.1]-[STANDARD_LIBRARY]

Non-Apple LLVM toolchains on macOS swap out LLVM `ld64` and dynamic `@rpath/libc++.1.dylib` so binaries run without an LLVM install:

```cmake
execute_process(COMMAND xcrun --find ld OUTPUT_VARIABLE linker OUTPUT_STRIP_TRAILING_WHITESPACE COMMAND_ERROR_IS_FATAL ANY)
execute_process(COMMAND "${CMAKE_CXX_COMPILER}" -print-file-name=libc++.a OUTPUT_VARIABLE libcxx OUTPUT_STRIP_TRAILING_WHITESPACE COMMAND_ERROR_IS_FATAL ANY)
foreach(kind IN ITEMS EXE SHARED MODULE)
    string(APPEND CMAKE_${kind}_LINKER_FLAGS_INIT " --ld-path=${linker}")
endforeach()
foreach(language IN ITEMS CXX OBJCXX)
    set(CMAKE_${language}_STANDARD_LIBRARIES_INIT "-nostdlib++ -Wl,-load_hidden,${libcxx} -lc++abi")
endforeach()
```

- `-Wl,-load_hidden,${libcxx}` embeds `libc++.a` hidden so dylibs loaded inside host processes keep private C++26 symbols without clashes

### [03.2]-[HARDENING_AND_SANITIZERS]

Hardening and sanitizer flags live in `_INIT` variables so chained vcpkg triplets instrument all dependencies identically:

```cmake
include_guard(GLOBAL)
include("${CMAKE_CURRENT_LIST_DIR}/llvm.cmake")
set(APP_SANITIZERS "" CACHE STRING "Sanitizers enabled across workspace and vcpkg")
if(APP_SANITIZERS)
    list(JOIN APP_SANITIZERS "," sanitizers)
    foreach(language IN ITEMS C CXX OBJCXX)
        string(APPEND CMAKE_${language}_FLAGS_INIT " -fsanitize=${sanitizers} -fno-sanitize-recover=all -fno-omit-frame-pointer -fno-optimize-sibling-calls")
        set(CMAKE_${language}_FLAGS_RELEASE_INIT "${CMAKE_${language}_FLAGS_DEBUG_INIT}")
    endforeach()
endif()
```

- `_LIBCPP_HARDENING_MODE` checks compiled units alone, so vcpkg ports skip bounds checks unless compiled under the same toolchain
- Copying `_DEBUG_INIT` into `_RELEASE_INIT` in sanitizer builds aligns `RelWithDebInfo` and `Release` dependencies with debug assertions
- Compile fuzzing targets with `-fsanitize=fuzzer-no-link` and link `-fsanitize=fuzzer` on harnesses; compile harnesses as object libraries for lint

## [04]-[STEPS]

Read build artifacts (`compile_commands.json`, File API replies, `CMakeConfigureLog.yaml`, binaries) rather than inferring behavior from preset text:
1. Inspect actual flags applied to a file: `jq -r '.[] | select(.file | endswith("<source>")).command' <tree>/compile_commands.json`
2. Add a vcpkg port to `"features"` in `vcpkg.json`, enable it in `VCPKG_MANIFEST_FEATURES`, and read `<port>/usage` for `find_package` targets
3. Verify custom `.clang-tidy` rules with `cmake --build --preset lint` and `xcode-lint` for Apple SDK targets
4. Diagnose configure failures in `<tree>/CMakeFiles/CMakeConfigureLog.yaml`, or trace with `--trace-expand --trace-source=<file>`
5. Inspect link failures via `cmake --build --preset <name> --verbose`, `dyld_info -imports`, `nm -gjU`, `vtool -show-build`, and `ninja -d explain`
6. Run `swift build` on mixed SwiftPM targets and see `references/checks.md` for `clang-tidy`, `-fbounds-safety`, and `clangd` integration

## [05]-[ANTI_PATTERNS]

| [INDEX] | [WRONG_FORM]                                                 | [CORRECT_FORM]                                                       |
| :-----: | :----------------------------------------------------------- | :------------------------------------------------------------------- |
|  [01]   | Calling `add_compile_options` in root `CMakeLists.txt`       | Configure target options inside `CMAKE_PROJECT_INCLUDE` deferred     |
|  [02]   | Copying `CMAKE_CXX_FLAGS_INIT` without `CMAKE_OBJCXX_*_INIT` | Mirror compiler and `_INIT` flags to `OBJCXX` explicitly             |
|  [03]   | Enabling `CMAKE_CXX_SCAN_FOR_MODULES` in header-only trees   | Set `CMAKE_CXX_SCAN_FOR_MODULES` to `OFF` without C++26 modules      |
|  [04]   | Passing bare `-framework AppKit` under `ONLY_TARGETS ON`     | Pass `"SHELL:-framework AppKit"` or `find_library` target path       |
|  [05]   | Leaving precompiled headers on in `clang-tidy` presets       | Set `CMAKE_DISABLE_PRECOMPILE_HEADERS` to `true` in `tidy` base      |
|  [06]   | Listing MSL-only `.h` files inside C23 `FILE_SET HEADERS`    | Separate `FILE_SET msl_headers` from C23 header lint targets         |
|  [07]   | Creating duplicate CMake `.metallib` targets beside SwiftPM  | Own `.metallib` builds in MSBuild or SwiftPM `BuildToolPlugin`       |
|  [08]   | Omitting `-Xcc -std=c23` on Swift targets importing C23      | Pass `-Xcc -std=c23` in `swiftSettings` alongside C `-std=c23`       |
|  [09]   | Exposing `.unsafeFlags` C/C++ targets via `public import`    | Keep C/C++ imports `internal import` in exported Swift libraries     |
|  [10]   | Enabling `-warn-soft-deprecated` on plugin/resource targets  | Gate `-warn-soft-deprecated` to exclude resource/plugin targets      |
|  [11]   | Omitting `-ftrap-function=abort` in toolchain hardening      | Pass `-ftrap-function=abort` so traps exit `134` cleanly             |
|  [12]   | Mixing sanitizer build with un-instrumented vcpkg triplets   | Pair each sanitizer preset with its dedicated triplet and cache      |
|  [13]   | Editing `CMakePresets.json` and running `cmake --build`      | Re-run `cmake --preset <name>` after preset changes                  |
|  [14]   | Editing toolchain files without refreshing existing trees    | Run `cmake --fresh --preset <name>` after toolchain edits            |
|  [15]   | Hardcoding Xcode paths inside Nx / CMake preset JSON         | Resolve SDK paths dynamically via `xcrun --show-sdk-path`            |
|  [16]   | Linking `llvm-ar` or LLVM `ld64` on macOS Apple targets      | Use Apple `xcrun --find ld`, `ar`, and `strip`                       |
|  [17]   | Leaving `-fobjc-arc` off `cxxSettings` in `.mm` targets      | Pass `-fobjc-arc` in `OBJCXX` compile options and `cxxSettings`      |
|  [18]   | Writing `link framework` inside `module.modulemap`           | Declare `.linkedFramework` and `-weak_framework` in manifest         |
|  [19]   | Using `publicHeadersPath` for non-standard `src/` wrappers   | Keep standard `include/` public headers and flat root sources        |
|  [20]   | Building separate vcpkg trees per benchmark preset           | Share `benchmark` feature in base `llvm` and `xcode` presets         |
|  [21]   | Relying on `VERIFY_INTERFACE_HEADER_SETS` for `clang-tidy`   | Add headers to `SOURCES` file set with `-xc-header` / `-xc++-header` |
|  [22]   | Forgetting `MTL_DEBUG_LAYER` in sanitizer `testPresets`      | Enable Metal validation env vars in `asan` / `xcode-asan` tests      |
