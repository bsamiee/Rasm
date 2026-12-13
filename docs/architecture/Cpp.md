# [CPP]

Native package layout, language boundaries, and distribution for `libs/cpp/`.

## [01]-[TAXONOMY]

C++, Objective-C, Objective-C++, and MSL packages use `libs/cpp/<category>/<package>/`, with matching categories in `tests/libs/cpp/` and `tests/benchmarks/cpp/`. The root `CMakeLists.txt` adds each package explicitly in dependency order.

| [INDEX] | [CATEGORY] | [PACKAGES]                                                                               |
| :-----: | :--------- | :--------------------------------------------------------------------------------------- |
|  [01]   | `data`     | `handles`                                                                                |
|  [02]   | `graphics` | `shading`, `imaging`, `vector`, `denoising`                                              |
|  [03]   | `rhino`    | `core`, `modeling`, `document`, `events`, `viewport`, `interactive`, `render`, `session` |

Keep shared C23/MSL headers in `libs/cpp/graphics/`. Swift, .NET, and product code depend on native packages through their headers and bindings.

## [02]-[PROMOTION]

Package boundaries follow SDK, runtime, and dependency requirements.

- Keep reusable data structures independent of host SDKs, as in `data/handles`
- Group Metal sources by domain so related compute and graphics stages belong to one library
- Compose subsystem state in the package that publishes the combined ABI, as in `rhino/session`

## [03]-[PACKAGE_LAYOUT]

Keep sources and headers in their domain directories. Use `BASE_DIRS ../..` for installed file sets to preserve `<category>/<package>/` paths from `libs/cpp/` through installation.

- List public C, shared C/MSL, and public C++ headers in the exposing target's `HEADERS` file set
- Declare public language requirements on the target (`cxx_std_26` for `rasm-handles`, `c_std_23` for `rasm-shading`)
- Put private C++ and Objective-C++ headers in `private_headers` beside their implementation files
- Put shader-only headers in `msl_headers` and reusable Metal sources in `kernels`
- Keep CPU math in `graphics/shading/` available to consumers without a Metal host dependency

### [03.1]-[CLANG_MODULES]

Keep `module.modulemap` and matching `<Module>.apinotes` in the package's `clang_module` file set. Module maps select headers for Clang import. API Notes supply Swift names and enum import rules for declarations in each module. CMake adds each module map directory to Swift's include paths in both trees.

- SwiftPM exposes `ShadingLayout` and `VectorLayout` as system library targets and compiles `pixel_format.m` in `ImagingLayout`
- `pixel_format.h` exposes Metal block dimensions, storage sizes, and row limits to Objective-C and Swift on macOS
- Keep Swift renderer and UI layouts in `libs/swift/graphics/ShaderLayout`
- Metal sources include shared headers directly. ClangSharp parses configured C headers in freestanding mode

### [03.2]-[INSTALL]

Versioned libraries with a public `HEADERS` file set install through [package.cmake](../../.config/cmake/package.cmake). Call `find_package(<package> CONFIG REQUIRED)` and link the imported target.

- Shared C ABI packages (`rasm-denoising`, `rasm-rhino`) use `install(PACKAGE_INFO)` to write Common Package Specification metadata
- Shared C ABI builds derive the interface digest from public `HEADERS` and export external C functions from those headers using Clang's symbol graph
- Header-only and static packages use `install(EXPORT)` with `*Config.cmake` to preserve language requirements and named Metal source sets
- Installed configs resolve public dependencies. `rasm-handles` requires Boost.Scope, and imaging and vector require shading
- Imaging and vector install `.metal` sources for consumers to compile. Imaging provides a static library on macOS and an interface target elsewhere
- `rasm-denoising` installs the OpenImageDenoise runtime libraries alongside its C ABI library

## [04]-[RHINO_SDK_ARCHITECTURE]

Rhino host libraries build on arm64 macOS against headers and link stubs from `RHINO_SDK_CPP_ROOT`. `rhino_sdk_cpp::RhCommon` weak-links the workspace's `RhCommon.tbd`. See [Findrhino_sdk_cpp.cmake](../../.config/cmake/Findrhino_sdk_cpp.cmake).

Optional component `Runtime` locates an installed Rhino application for native host suites. Set `rhino_sdk_cpp_Runtime_ROOT` for a custom app location and `RASM_REQUIRE_RHINO_RUNTIME` to fail configure when the runtime is absent. Internal target `rasm-rhino-abi` exposes status decoding without Rhino SDK headers.

| [INDEX] | [PACKAGE]     | [RESPONSIBILITY]                                                      | [DEPS]             |
| :-----: | :------------ | :-------------------------------------------------------------------- | :----------------- |
|  [01]   | `core`        | OpenNURBS conversion, main-thread calls, handle and error conventions | `data/handles`     |
|  [02]   | `modeling`    | Geometry operations, edge sliders, and cages                          | `core`             |
|  [03]   | `document`    | Document edits, properties, materials, and pick filters               | `core`             |
|  [04]   | `events`      | Document, RDK, and render window event watchers                       | `core`             |
|  [05]   | `viewport`    | Display pipelines and viewport drawing                                | `core`             |
|  [06]   | `interactive` | Scenes, drag gestures, and display hosts                              | `core`, `viewport` |
|  [07]   | `render`      | RDK content, render windows, and post effects                         | `core`             |
|  [08]   | `session`     | Composition root for `librasm-rhino.dylib`                            | All subsystems     |

`session` owns subsystem composition and combines object libraries into `librasm-rhino.dylib`. `Rasm.Rhino.csproj` binds the shared C ABI for managed consumers including `Rasm.Rhino.Modeling`.

## [05]-[API_AND_SHADER_DISCIPLINE]

C ABI headers, C++ units, and MSL shaders share layouts and math where both CPU and GPU use them.

- `graphics/shading/fields.h` owns SDF and coverage helpers. `graphics/shading/primitives.h` owns shared scalar and vector types
- Declare shared C ABI entry points with `[[gnu::nothrow]]` and C23 `()`. Define C++ implementations `noexcept`
- Use per-library names for MSL entry points (`vector_winding_fragment`, `focus_border_vertex`) and [Naming](../Naming.md) for C ABI names
- Rhino C entries translate failures through `boundary()`. Callbacks that can throw contain exceptions through `contain()`

## [06]-[ENFORCEMENT]

Checks cover C ABI headers and Objective-C, C++, Objective-C++, and MSL sources.

| [INDEX] | [CHECKER]                | [SOURCE]                                                                       |
| :-----: | :----------------------- | :----------------------------------------------------------------------------- |
|  [01]   | `clang-tidy`             | `Checks`, `CustomChecks`, and `WarningsAsErrors` in `.clang-tidy`              |
|  [02]   | `metal` hk step          | `xcrun metal -fsyntax-only` and `--analyze` with `.config/xcode/metal.cfg`     |
|  [03]   | `cmake --build --preset` | Build, sanitizer, and lint presets in `CMakePresets.json`                      |
|  [04]   | `clang-format`           | `.clang-format` over C, C++, Objective-C, Objective-C++, and MSL in `hk check` |
