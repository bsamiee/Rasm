---
name: build
description: "Use when configuring, building, packaging, or checking C, C++, or Objective-C++ under CMake, covering workspace layout, presets, toolchain files, vcpkg manifests and triplets, package export, clang-tidy, clang-format, clangd, sanitizer builds, and diagnosis of configure, link, and stale-tree failures"
---

# [BUILD]

Covers CMake workspaces of C23, C++26, Objective-C++26, mixed Swift-C++ targets, SwiftPM C/C++/Metal targets, and the vcpkg packages they build.

[REFERENCES]:
- [01]-[PACKAGES](references/packages.md): Manifests, triplets, and caches of vcpkg, Common Package Specification, and SBOM export
- [02]-[CHECKS](references/checks.md): Warnings, custom `clang-tidy` checks, `clang-format`, `clangd`, and bounds-safety checks

Use `cpp:testing` for test registration and runners, `cpp:debugging` for runtime defects, `cpp:interoperability` for C23 interfaces and language bindings, and `cpp:metal` for MSL compiler flags and validation layers.

## [01]-[WORKSPACE]

One root configures flat category packages in one tree, and each member declares its own `project()`:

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
foreach(member IN LISTS members)
    cmake_path(GET member PARENT_PATH folder)
    add_subdirectory("${folder}")
endforeach()
```

Each setting has one owning layer:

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
- `CMAKE_LINK_LIBRARIES_ONLY_TARGETS` accepts Apple framework paths from `find_library` or imported framework targets
- CMake drops repeated options, so `-Xclang <a> -Xclang <b>` becomes `-Xclang <a> <b>`; wrap pairs with `"SHELL:-Xclang <a>"`
- C++20 and later targets scan sources per flag set, which `CMAKE_CXX_SCAN_FOR_MODULES` set to `OFF` ends in workspaces without modules

### [01.1]-[FILE_SETS]

Members export headers as `FILE_SET HEADERS`, which installs them and gives each consumer the base directory as an include root:

```cmake
if(NOT <feature> IN_LIST VCPKG_MANIFEST_FEATURES)
    return()
endif()
project(<member> VERSION <version> LANGUAGES C CXX)
add_library(<member> SHARED <member>.cpp)
target_sources(
    <member>
    PUBLIC FILE_SET HEADERS BASE_DIRS ../.. FILES <member>.h
    PRIVATE FILE_SET private_headers TYPE HEADERS FILES <member>.hpp
)
install(TARGETS <member> EXPORT <member> FILE_SET HEADERS)
```

- `$<TARGET_PROPERTY:<member>,HEADER_SET>` lists headers for extract-API or generator commands with `COMMAND_EXPAND_LISTS`
- `CMAKE_VERIFY_INTERFACE_HEADER_SETS` and `CMAKE_VERIFY_PRIVATE_HEADER_SETS` enable include checks via target `all_verify_header_sets`
- For main-file diagnostics, add headers to `FILE_SET <set> TYPE SOURCES` and set its `LANGUAGE` and `COMPILE_OPTIONS`
- C header sets take `-xc-header`, C++ takes `-xc++-header`, Objective-C++ takes `-xobjective-c++-header`, and each takes `SHELL:-Xclang -emit-obj`
- Interface libraries compile no source, so main-file checks use an object library linking each interface and compiling its headers as `SOURCES`
- Pure-MSL headers stay in `FILE_SET msl_headers TYPE HEADERS` and take Metal compiler checks, outside C and C++ lint sets

### [01.2]-[SWIFT_AND_MIXED_TARGETS]

Swift imports C++ through Clang modules. Link targets, make their module maps discoverable, and enable C++ interoperability:

```cmake
project(<mixed_pkg> LANGUAGES CXX Swift)
add_library(core_cxx STATIC core.cpp)
target_sources(core_cxx PUBLIC FILE_SET HEADERS BASE_DIRS ../.. FILES engine.hpp)
target_compile_features(core_cxx PUBLIC cxx_std_26)

add_library(swift_bridge STATIC bridge.swift)
target_include_directories(swift_bridge PRIVATE "${CMAKE_CURRENT_SOURCE_DIR}")
target_compile_options(swift_bridge PRIVATE "$<$<COMPILE_LANGUAGE:Swift>:-cxx-interoperability-mode=default>")
target_compile_options(swift_bridge PRIVATE "$<$<COMPILE_LANGUAGE:Swift>:SHELL:-Xcc -std=c++26>")
target_link_libraries(swift_bridge PRIVATE core_cxx)
```

Place `module.modulemap` beside `engine.hpp` with module `core_cxx` exporting the header. Use Apple's toolchain for mixed-language targets, as `swiftc` refuses Clang's `--ld-path` option.

SwiftPM packages take C23 from the manifest and C++26 from compiler flags where the manifest lacks a corresponding standard:

```swift
let package = Package(
    name: "Platform",
    targets: [
        .target(name: "PlatformBridge", cxxSettings: [.unsafeFlags(["-std=c++26"])], linkerSettings: [.linkedFramework("AppKit")]),
        .target(name: "Platform", dependencies: ["PlatformBridge"], swiftSettings: [.unsafeFlags(["-Xcc", "-std=c23"])]),
    ],
    cLanguageStandard: .c2x
)
```

- `cLanguageStandard: .c2x` compiles C targets as C23, and Swift targets take `-Xcc -std=c23` to import headers holding C23 keywords
- Use `.interoperabilityMode(.Cxx)` for SwiftPM targets importing C++, with importer flags matching the C++ target
- SwiftPM compiles Objective-C++ under ARC, and CMake targets take `"$<$<COMPILE_LANGUAGE:OBJCXX>:-fobjc-arc>"`
- `internal import` prevents public signatures and inlinable code from referring to implementation-only imports
- `-warn-soft-deprecated` goes on targets without resources or plugins, as generated accessors call `URL(fileURLWithPath:)`
- Swift Build and Xcode process Metal resources into `default.metallib`; a `BuildToolPlugin` compiles shaders needing their own flags
- Plugins list each `.metal` file and each header under its `-I` roots in `inputFiles`

### [01.3]-[FILE_API]

External tools read configured trees through File API replies:
- Empty files `codemodel-v2`, `cache-v2`, `toolchains-v1`, or `cmakeFiles-v1` in `<tree>/.cmake/api/v1/query/client-<id>/` request replies
- User-wide queries go in `api/v1/query` under `CMAKE_CONFIG_DIR`, and replies appear in `<tree>/.cmake/api/v1/reply/`

## [02]-[PRESETS]

Hidden bases hold what presets share, and visible presets select build type, manifest features, and sanitizers:

```json
{
    "version": 13,
    "configurePresets": [
        { "name": "tree", "hidden": true, "generator": "Ninja", "binaryDir": "${sourceDir}/build/${presetName}",
          "toolchainFile": "$env{VCPKG_ROOT}/scripts/buildsystems/vcpkg.cmake",
          "errors": { "author": true, "unusedCli": true, "nonTargetDirective": true },
          "cacheVariables": { "CMAKE_C_STANDARD": "23", "CMAKE_CXX_STANDARD": "26", "CMAKE_CXX_SCAN_FOR_MODULES": false, "CMAKE_EXPORT_COMPILE_COMMANDS": true } },
        { "name": "llvm", "hidden": true, "inherits": "tree",
          "cacheVariables": { "VCPKG_TARGET_TRIPLET": "llvm", "VCPKG_INSTALLED_DIR": "${sourceDir}/build/llvm/vcpkg_installed", "VCPKG_CHAINLOAD_TOOLCHAIN_FILE": "${sourceDir}/cmake/llvm.cmake" } },
        { "name": "tidy", "hidden": true,
          "environment": { "CLANG_TIDY": "clang-tidy;--experimental-custom-checks;--config-file=${sourceDir}/.clang-tidy;--checks=custom-*" },
          "cacheVariables": { "CMAKE_C_CLANG_TIDY": "$env{CLANG_TIDY}", "CMAKE_CXX_CLANG_TIDY": "$env{CLANG_TIDY}", "CMAKE_OBJCXX_CLANG_TIDY": "$env{CLANG_TIDY}", "CMAKE_DISABLE_PRECOMPILE_HEADERS": true } },
        { "name": "asan", "inherits": "llvm", "cacheVariables": { "CMAKE_BUILD_TYPE": "RelWithDebInfo", "VCPKG_TARGET_TRIPLET": "llvm-asan", "VCPKG_INSTALLED_DIR": "${sourceDir}/build/llvm-asan/vcpkg_installed", "VCPKG_CHAINLOAD_TOOLCHAIN_FILE": "${sourceDir}/cmake/asan.cmake" } },
        { "name": "lint", "inherits": ["llvm", "tidy"], "cacheVariables": { "CMAKE_BUILD_TYPE": "Debug" } }
    ]
}
```

```json
"testPresets": [
    { "name": "asan", "configurePreset": "asan", "output": { "outputOnFailure": true }, "execution": { "noTestsAction": "error" } }
]
```

- `inherits` resolves left-to-right; first base defining a field wins
- `cmake --build` reconfigures after `CMakeLists.txt` edits, `CMakePresets.json` edits take `cmake --preset <name>`
- `$env{VAR}` reads preset environment variables before configure, while `$penv{VAR}` reads caller environment variables (`$penv{ASAN_OPTIONS}`)
- `errors.nonTargetDirective` refuses folder-wide commands (`add_compile_options`), which keeps each option on a target
- Presets of one triplet share one feature set, benchmark packages included, so each triplet builds one package tree

## [03]-[TOOLCHAINS]

CMake reads toolchain files during compiler detection and can reread them when enabling languages or running `try_compile()`:

```cmake
include_guard(GLOBAL)
cmake_policy(VERSION 4.5)
find_program(CMAKE_CXX_COMPILER clang++ REQUIRED)
execute_process(COMMAND "${CMAKE_CXX_COMPILER}" -print-prog-name=clang OUTPUT_VARIABLE clang OUTPUT_STRIP_TRAILING_WHITESPACE COMMAND_ERROR_IS_FATAL ANY)
find_program(CMAKE_C_COMPILER "${clang}" REQUIRED)
set(CMAKE_OBJCXX_COMPILER "${CMAKE_CXX_COMPILER}")
foreach(language IN ITEMS C CXX OBJCXX)
    string(APPEND CMAKE_${language}_FLAGS_INIT " -fstack-protector-strong -fstrict-flex-arrays=3 -ffp-contract=off -ftrap-function=abort -ffile-prefix-map=${CMAKE_SOURCE_DIR}=.")
    string(APPEND CMAKE_${language}_FLAGS_DEBUG_INIT " -ftrivial-auto-var-init=pattern")
    foreach(configuration IN ITEMS RELEASE RELWITHDEBINFO)
        string(APPEND CMAKE_${language}_FLAGS_${configuration}_INIT " -ftrivial-auto-var-init=zero")
    endforeach()
endforeach()
foreach(language IN ITEMS CXX OBJCXX)
    string(APPEND CMAKE_${language}_FLAGS_DEBUG_INIT " -D_LIBCPP_HARDENING_MODE=_LIBCPP_HARDENING_MODE_DEBUG")
    foreach(configuration IN ITEMS RELEASE RELWITHDEBINFO)
        string(APPEND CMAKE_${language}_FLAGS_${configuration}_INIT " -D_LIBCPP_HARDENING_MODE=_LIBCPP_HARDENING_MODE_EXTENSIVE")
    endforeach()
endforeach()
```

- `_INIT` variables seed first configure alone; toolchain changes reach an existing tree through `cmake --fresh --preset <name>`
- `vcpkg.cmake` runs chained toolchains under older policies unless the file opens with `cmake_policy(VERSION 4.5)`
- `-ftrap-function=abort` lowers compiler traps to calls to `abort`, giving `SIGABRT`
- Objective-C++ reads `CMAKE_OBJCXX_*_INIT` alone, so loops name `OBJCXX` beside `CXX`
- `SDKROOT` seeds `CMAKE_OSX_SYSROOT` and `MACOSX_DEPLOYMENT_TARGET` seeds `CMAKE_OSX_DEPLOYMENT_TARGET` at a tree's first configure alone
- Set environment variable `CMAKE_SYSTEM_ENVIRONMENT_ID` from SDK and deployment target, and `CMAKE_SYSTEM_ENVIRONMENT_ACTION=REFRESH`
- `-ffile-prefix-map=<source>=.` strips absolute workspace paths from `__FILE__` and debug info for reproducible build outputs

### [03.1]-[STANDARD_LIBRARY]

LLVM toolchains on macOS can use Apple's `ld` and a static `libc++.a` to avoid depending on an installed LLVM runtime:

```cmake
execute_process(COMMAND xcrun --find ld OUTPUT_VARIABLE linker OUTPUT_STRIP_TRAILING_WHITESPACE COMMAND_ERROR_IS_FATAL ANY)
execute_process(COMMAND "${CMAKE_CXX_COMPILER}" -print-file-name=libc++.a OUTPUT_VARIABLE libcxx OUTPUT_STRIP_TRAILING_WHITESPACE COMMAND_ERROR_IS_FATAL ANY)
foreach(kind IN ITEMS EXE SHARED MODULE)
    string(APPEND CMAKE_${kind}_LINKER_FLAGS_INIT " \"--ld-path=${linker}\"")
endforeach()
foreach(language IN ITEMS CXX OBJCXX)
    set(CMAKE_${language}_STANDARD_LIBRARIES_INIT "-nostdlib++ \"-Wl,-load_hidden,${libcxx}\" -lc++abi")
endforeach()
```

- `-load_hidden` hides loaded archive definitions, and C++ objects and exceptions must stay within one compatible C++ ABI

### [03.2]-[HARDENING_AND_SANITIZERS]

One toolchain file per sanitizer set extends the base, and preset and triplet both chain it, so members and packages compile under the same instrumentation:

```cmake
include_guard(GLOBAL)
include("${CMAKE_CURRENT_LIST_DIR}/llvm.cmake")
foreach(language IN ITEMS C CXX OBJCXX)
    string(APPEND CMAKE_${language}_FLAGS_INIT " -fsanitize=address,undefined,integer -fno-sanitize-recover=all -fno-omit-frame-pointer -fno-optimize-sibling-calls")
    foreach(configuration IN ITEMS RELEASE RELWITHDEBINFO)
        set(CMAKE_${language}_FLAGS_${configuration}_INIT "${CMAKE_${language}_FLAGS_DEBUG_INIT}")
    endforeach()
endforeach()
```

- `_LIBCPP_HARDENING_MODE` checks the units it compiles, so ports take it from the chained toolchain
- Optimized sanitizer builds take `_DEBUG_INIT`, which gives release-only packages debug hardening
- Compile fuzzing targets with `-fsanitize=fuzzer-no-link` and link `-fsanitize=fuzzer` on harnesses; compile harnesses as object libraries for lint

## [04]-[STEPS]

Build artifacts state what a tree does:
1. Inspect actual flags applied to a file: `jq -r '.[] | select(.file | endswith("<source>")).command' <tree>/compile_commands.json`
2. Add a vcpkg port to `"features"` in `vcpkg.json`, enable it in `VCPKG_MANIFEST_FEATURES`, and read `<port>/usage` for `find_package` targets
3. Run custom `.clang-tidy` rules by building the lint preset of each toolchain
4. Diagnose configure failures in `<tree>/CMakeFiles/CMakeConfigureLog.yaml`, or trace with `--trace-expand --trace-source=<file>`
5. Inspect link failures via `cmake --build --preset <name> --verbose`, `dyld_info -imports`, `nm -gjU`, `vtool -show-build`, and `ninja -d explain`
6. Read flags SwiftPM passes each target in `swift build -v`

## [05]-[ANTI_PATTERNS]

| [INDEX] | [WRONG_FORM]                                        | [CORRECT_FORM]                                                    |
| :-----: | :-------------------------------------------------- | :---------------------------------------------------------------- |
|  [01]   | `add_compile_options` in the root `CMakeLists.txt`  | Target options set by the function `CMAKE_PROJECT_INCLUDE` defers |
|  [02]   | Sanitizer preset over packages of the plain triplet | Triplet chaining the same sanitizer toolchain                     |
|  [03]   | Xcode path in preset JSON                           | `xcrun --show-sdk-path`                                           |
|  [04]   | `ld64.lld` or `llvm-ar` on Apple targets            | `ld`, `ar`, and `strip` from `xcrun --find`                       |
|  [05]   | `link framework` in `module.modulemap`              | `.linkedFramework` and `-weak_framework` in the manifest          |
