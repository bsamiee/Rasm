---
name: cpp-build
description: "Use when configuring, building, packaging, or checking C, C++, Objective-C++, or mixed Swift targets with CMake, vcpkg, and SwiftPM, covering presets, toolchains, package export, compiler diagnostics, and clang tooling"
---

# [BUILD]

[REFERENCES]:
- [01]-[PACKAGES](references/packages.md): Manifests, triplets, and caches of vcpkg, Common Package Specification, and SBOM export
- [02]-[CHECKS](references/checks.md): Warnings, custom `clang-tidy` checks, `clang-format`, `clangd`, and bounds-safety checks

Use `cpp:cpp-testing` for test registration and runners, `cpp:cpp-debugging` for runtime defects, `cpp:interoperability` for language boundaries, and `cpp:metal` for shader builds.

## [01]-[WORKSPACE]

From the checkout, compile and run heavy portable probes together with `navgan run --scratch <dir> sh -c 'clang++ -O3 probe.cpp -o probe && ./probe'`. Use `navgan run --commit HEAD <command>` for committed sources in a shared checkout.

Use a root project to set shared defaults and add members in dependency order. Give independently configurable members their own `project()`.

```cmake
cmake_minimum_required(VERSION <minimum>)
project(<workspace> LANGUAGES C CXX)
set(CMAKE_COMPILE_WARNING_AS_ERROR ON)
set(CMAKE_LINK_WARNING_AS_ERROR ON)
set(CMAKE_C_STANDARD_REQUIRED ON)
set(CMAKE_C_EXTENSIONS OFF)
set(CMAKE_CXX_STANDARD_REQUIRED ON)
set(CMAKE_CXX_EXTENSIONS OFF)
set(CMAKE_LINK_LIBRARIES_ONLY_TARGETS ON)
set(CMAKE_PROJECT_INCLUDE "${CMAKE_CURRENT_SOURCE_DIR}/cmake/member.cmake")
add_subdirectory(core)
add_subdirectory(app)
```

Keep each setting in the layer that controls it.

| [INDEX] | [LAYER]                 | [OWNS]                                                           |
| :-----: | :---------------------- | :--------------------------------------------------------------- |
|  [01]   | Preset                  | Generator, binary directory, configuration, toolchain, features  |
|  [02]   | Toolchain file          | Compilers, sysroot, standard library, flags shared across builds |
|  [03]   | Triplet                 | Architecture, linkage, and toolchain of packages vcpkg builds    |
|  [04]   | Root `CMakeLists.txt`   | Target defaults and member order                                 |
|  [05]   | `CMAKE_PROJECT_INCLUDE` | Shared project configuration and deferred target processing      |
|  [06]   | Member `CMakeLists.txt` | Targets, sources, file sets, usage requirements                  |

- `CMAKE_PROJECT_INCLUDE` runs as the last step of each `project()` call. Use `cmake_language(DEFER CALL <fn>)` to inspect targets at directory end
- Gate optional members before enabling languages or finding dependencies. Declare targets needed by every configuration before the gate
- With `CMAKE_LINK_LIBRARIES_ONLY_TARGETS`, link frameworks through an imported target or the absolute path returned by `find_library`
- Group repeated driver options as `"SHELL:-Xclang <a>" "SHELL:-Xclang <b>"` to preserve the argument pairs through option deduplication
- Disable automatic module scanning with `CMAKE_CXX_SCAN_FOR_MODULES=OFF` for trees without named modules

### [01.1]-[FILE_SETS]

Declare public include roots with a `HEADERS` file set. Declare required language features on the target so consumers inherit them.

```cmake
add_library(core SHARED core.cpp)
target_compile_features(core PUBLIC cxx_std_26)
target_sources(
    core
    PUBLIC FILE_SET HEADERS BASE_DIRS include FILES include/core/engine.hpp
    PRIVATE FILE_SET private_headers TYPE HEADERS FILES detail.hpp
)
install(TARGETS core EXPORT core FILE_SET HEADERS)
```

- List headers in generator commands with `$<TARGET_PROPERTY:<target>,HEADER_SET_<set>>` and `COMMAND_EXPAND_LISTS`. Use `HEADER_SET` for `HEADERS`
- Name every public and interface file set in the exported target's install rule. Install additional runtime files separately
- Select generator inputs by role. Module maps select declarations for import, API notes refine them and linker rules control symbol visibility
- For self-contained include checks, enable `CMAKE_VERIFY_INTERFACE_HEADER_SETS` and `CMAKE_VERIFY_PRIVATE_HEADER_SETS` in a development preset
- Target `all_verify_header_sets` compiles each header by itself in its usage contexts. Set a header's `LANGUAGE` when inference picks the wrong one

### [01.2]-[SWIFT_AND_MIXED_TARGETS]

Swift imports C++ through Clang modules. Link the native target and match its language mode in Swift's Clang importer:

```cmake
project(<mixed_pkg> LANGUAGES CXX Swift)
set(standard 26)
add_library(core_cxx STATIC core.cpp)
target_sources(core_cxx PUBLIC FILE_SET HEADERS FILES engine.hpp)
target_compile_features(core_cxx PUBLIC cxx_std_${standard})
set_target_properties(core_cxx PROPERTIES CXX_EXTENSIONS OFF)
target_compile_options(core_cxx INTERFACE "$<$<COMPILE_LANGUAGE:Swift>:SHELL:-Xcc -std=c++${standard}>")

add_library(swift_bridge STATIC bridge.swift)
target_compile_options(swift_bridge PRIVATE "$<$<COMPILE_LANGUAGE:Swift>:-cxx-interoperability-mode=default>")
target_link_libraries(swift_bridge PRIVATE core_cxx)
```

Place `module.modulemap` beside `engine.hpp` with module `core_cxx` exporting the header. Scope CMake link options to the driver with `LINK_LANGUAGE` when drivers take different flags.

In SwiftPM, use the manifest's language standard settings where available. Otherwise, set the Clang and Swift importer flags together.

```swift
.target(name: "Core", cxxSettings: [.unsafeFlags(["-std=c++2d"])]),
.target(
    name: "Bridge",
    dependencies: ["Core"],
    swiftSettings: [.interoperabilityMode(.Cxx), .unsafeFlags(["-Xcc", "-std=c++2d"])]
),
```

- Use the same C dialect in `cSettings` and the Swift importer, passing `-Xcc -std=c2y` to Swift
- Importer flags can stay local to the target, while unsafe linker flags can affect the client’s final link
- For CMake targets requiring ARC, set `"$<$<COMPILE_LANGUAGE:OBJCXX>:-fobjc-arc>"`
- Declare frameworks through `.linkedFramework` in the package manifest
- Use a SwiftPM `BuildToolPlugin` to compile Metal with custom flags. Declare transitive shader headers as command inputs

### [01.3]-[FILE_API]

- Create empty query files under `<tree>/.cmake/api/v1/query/client-<id>/` before configure
- Name stateless queries `<kind>-v<major>` (`codemodel-v2`, `cache-v2`, `toolchains-v1`, or `cmakeFiles-v1`)
- Store user-wide queries in `api/v1/query` under `CMAKE_CONFIG_DIR`
- Follow references in `index-*.json` under `<tree>/.cmake/api/v1/reply/` to read the current reply objects

## [02]-[PRESETS]

Put shared inputs in hidden presets. Use visible presets to select configurations and their task entry points.

```json
{
    "version": 13,
    "configurePresets": [
        { "name": "native", "hidden": true, "generator": "Ninja", "binaryDir": "${sourceDir}/build/${presetName}",
          "toolchainFile": "$env{VCPKG_ROOT}/scripts/buildsystems/vcpkg.cmake",
          "errors": { "nonTargetDirective": true },
          "cacheVariables": { "CMAKE_C_STANDARD": "23", "CMAKE_CXX_STANDARD": "26", "CMAKE_EXPORT_COMPILE_COMMANDS": true } },
        { "name": "debug", "inherits": "native",
          "cacheVariables": { "CMAKE_BUILD_TYPE": "Debug", "VCPKG_TARGET_TRIPLET": "llvm",
                              "VCPKG_CHAINLOAD_TOOLCHAIN_FILE": "${sourceDir}/cmake/llvm.cmake" } },
        { "name": "asan", "inherits": "native",
          "cacheVariables": { "CMAKE_BUILD_TYPE": "RelWithDebInfo", "VCPKG_TARGET_TRIPLET": "llvm-asan",
                              "VCPKG_CHAINLOAD_TOOLCHAIN_FILE": "${sourceDir}/cmake/asan.cmake" } }
    ],
    "buildPresets": [
        { "name": "asan", "configurePreset": "asan" }
    ],
    "testPresets": [
        { "name": "asan", "configurePreset": "asan", "output": { "outputOnFailure": true },
          "execution": { "noTestsAction": "error" } }
    ]
}
```

- Explicit fields override inherited fields. When parents define the same field, the first parent in `inherits` takes precedence
- Set an inherited cache variable to `null` to omit it from a configure preset
- `cmake --preset <name>` reads configure preset edits. Build regeneration reuses the existing configure cache
- `$env{VAR}` reads the preset environment with fallback to the process. `$penv{VAR}` reads the process value even when the preset sets it
- `errors.nonTargetDirective` catches directory-wide build directives such as `add_compile_options`

## [03]-[TOOLCHAINS]

CMake loads a toolchain before enabling languages and again for compiler probes. In a native Clang toolchain, resolve the C compiler through the selected C++ driver.

```cmake
include_guard(GLOBAL)
find_program(CMAKE_CXX_COMPILER clang++ REQUIRED)
if(NOT CMAKE_C_COMPILER)
    execute_process(COMMAND ${CMAKE_CXX_COMPILER} -print-prog-name=clang
        OUTPUT_VARIABLE clang OUTPUT_STRIP_TRAILING_WHITESPACE COMMAND_ERROR_IS_FATAL ANY)
    find_program(CMAKE_C_COMPILER NAMES "${clang}" REQUIRED)
endif()
set(CMAKE_OBJCXX_COMPILER "${CMAKE_CXX_COMPILER}")
foreach(language IN ITEMS C CXX OBJCXX)
    string(APPEND CMAKE_${language}_FLAGS_INIT " -fstack-protector-strong -fstrict-flex-arrays=3")
    string(APPEND CMAKE_${language}_FLAGS_DEBUG_INIT " -ftrivial-auto-var-init=pattern")
    foreach(configuration IN ITEMS RELEASE RELWITHDEBINFO MINSIZEREL)
        string(APPEND CMAKE_${language}_FLAGS_${configuration}_INIT " -ftrivial-auto-var-init=zero")
    endforeach()
endforeach()
foreach(language IN ITEMS CXX OBJCXX)
    string(APPEND CMAKE_${language}_FLAGS_INIT " -stdlib=libc++")
    string(APPEND CMAKE_${language}_FLAGS_DEBUG_INIT " -D_LIBCPP_HARDENING_MODE=_LIBCPP_HARDENING_MODE_DEBUG")
    foreach(configuration IN ITEMS RELEASE RELWITHDEBINFO MINSIZEREL)
        string(APPEND CMAKE_${language}_FLAGS_${configuration}_INIT " -D_LIBCPP_HARDENING_MODE=_LIBCPP_HARDENING_MODE_EXTENSIVE")
    endforeach()
endforeach()
```

- Use `CMAKE_CURRENT_LIST_DIR` for paths to toolchain inputs. `try_compile()` uses its own source and binary directories
- List custom toolchain inputs in `CMAKE_TRY_COMPILE_PLATFORM_VARIABLES` so probe projects use the selected settings
- `_INIT` variables seed cache entries. Use `cmake --fresh --preset <name>` to reseed them after a toolchain change
- Set required CMake policies in a chainloaded toolchain. vcpkg sets its own policy scope before including it
- `SDKROOT` and `MACOSX_DEPLOYMENT_TARGET` seed `CMAKE_OSX_SYSROOT` and `CMAKE_OSX_DEPLOYMENT_TARGET` respectively
- Set environment variable `CMAKE_SYSTEM_ENVIRONMENT_ID` from toolchain and SDK inputs. `CMAKE_SYSTEM_ENVIRONMENT_ACTION=REFRESH` resets a stale cache
- Pair `-ffile-prefix-map=<source>=.` with `-ffile-compilation-dir=.` to normalize source paths and compilation directories in debug records

### [03.1]-[STANDARD_LIBRARY]

LLVM toolchains on macOS can use Apple's `ld` and a static `libc++.a` to avoid depending on an installed LLVM runtime:

```cmake
execute_process(COMMAND xcrun --find ld OUTPUT_VARIABLE linker OUTPUT_STRIP_TRAILING_WHITESPACE COMMAND_ERROR_IS_FATAL ANY)
execute_process(COMMAND "${CMAKE_CXX_COMPILER}" -print-file-name=libc++.a OUTPUT_VARIABLE libcxx OUTPUT_STRIP_TRAILING_WHITESPACE COMMAND_ERROR_IS_FATAL ANY)
if(NOT IS_ABSOLUTE "${libcxx}" OR NOT EXISTS "${libcxx}")
    message(FATAL_ERROR "Clang did not locate a libc++ archive")
endif()
foreach(kind IN ITEMS EXE SHARED MODULE)
    string(APPEND CMAKE_${kind}_LINKER_FLAGS_INIT " \"--ld-path=${linker}\"")
endforeach()
foreach(language IN ITEMS CXX OBJCXX)
    set(CMAKE_${language}_STANDARD_LIBRARIES_INIT "-nostdlib++ \"-Wl,-load_hidden,${libcxx}\" -lc++abi")
endforeach()
```

- Apply `--ld-path` to Clang link drivers
- `-load_hidden` hides archive symbols. Use a shared, compatible C++ runtime when C++ library objects or exceptions cross library boundaries
- For features selected by `-fexperimental-library`, include `libc++experimental` when explicit runtime selection disables automatic linkage

### [03.2]-[HARDENING_AND_SANITIZERS]

Give each sanitizer configuration a toolchain that extends its base. Select it for both the application and its vcpkg ports.

```cmake
include_guard(GLOBAL)
include("${CMAKE_CURRENT_LIST_DIR}/llvm.cmake")
foreach(language IN ITEMS C CXX OBJCXX)
    string(APPEND CMAKE_${language}_FLAGS_INIT " -fsanitize=address,undefined -fno-omit-frame-pointer -fno-optimize-sibling-calls")
endforeach()
```

- Pass sanitizer selection through the final executable's compiler driver so it links the runtime, including when dependencies are static archives
- Select libc++ hardening on the translation units to check, including release-only ports. Hardening and sanitizer instrumentation are independent
- Compile fuzzing targets with `-fsanitize=fuzzer-no-link` and link `-fsanitize=fuzzer` on harnesses

## [04]-[DIAGNOSIS]

1. Inspect compiler and feature probes in `<tree>/CMakeFiles/CMakeConfigureLog.yaml`. Trace configure with `--trace-expand --trace-source=<file>`
2. Compare the working directory, compiler, SDK, and flags in `compile_commands.json` or `swift build -v`
3. Read the link invocation with `cmake --build --preset <name> --verbose`
4. Inspect linked imports, exports, and deployment metadata on macOS with `dyld_info -imports`, `nm -gjU`, and `vtool -show-build`
5. Explain stale or unexpectedly rebuilt outputs with `ninja -C <tree> -d explain -n <target>`
