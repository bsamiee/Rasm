# [CPP]

Package taxonomy, CMake 4.5 flat layouts, Metal 4.1 shader libraries, Rhino 9.2+ SDK boundaries, and checks for `libs/cpp/`.

## [01]-[TAXONOMY]

C++, Objective-C++, and MSL packages use uniform 2-level paths, `libs/cpp/<category>/<package>/`, matching `tests/libs/cpp/*/*`, `tests/benchmarks/cpp/*/*`, and sibling languages. Root `CMakeLists.txt` discovers 2-level packages via `libs/cpp/*/*/CMakeLists.txt`, replacing single-level `libs/cpp/*`.

| [INDEX] | [CATEGORY] | [PACKAGES]                                                                     | [BOUNDARY]                               |
| :-----: | :--------- | :----------------------------------------------------------------------------- | :--------------------------------------- |
|  [01]   | `data`     | `handles`                                                                      | Zero-SDK C++26 handle pool and status    |
|  [02]   | `graphics` | `shading`, `imaging`, `vector`, `denoising`                                    | Dual C23/MSL math, imaging, vector, OIDN |
|  [03]   | `rhino`    | `core`, `modeling`, `document`, `events`, `viewport`, `interactive`, `session` | Acyclic Rhino 9.2+ C++ SDK and C ABI     |

Category vocabulary stays shared across `libs/` (`data`, `developer`, `documents`, `drawing`, `geometry`, `graphics`, `macos`, `messaging`, `network`, `observability`, `rhino`, `system`, `typography`, `ui`, `web`). Category boundaries reject vendor buckets, empty placeholders, mechanism names (`runtime`, `services`, `terminal`, `shared`, `common`, `utils`, `helpers`, `misc`, `types`, `internal`, `bridge`), and upward cross-language includes:
- Category `graphics/` replaces vendor folder `metal/` and matches `libs/{dotnet,python,swift,typescript}/graphics/`
- Empty placeholder folders (`libs/cpp/unreal/.gitkeep`) stay absent until a package with real sources exists
- `libs/cpp/` never includes headers from `libs/swift/`, `libs/dotnet/`, or `products/`; dual C23/MSL headers sit in `libs/cpp/graphics/`
- Swift-only macOS UI compositor shaders belong in `libs/swift/graphics/MetalPipeline/` and include `libs/cpp/graphics/shading/*.h` one-way

## [02]-[PROMOTION]

Package boundaries inside `libs/cpp/` follow SDK, runtime, and dependency lines:

| [INDEX] | [ACTION]            | [CONDITION]                                         | [EXAMPLE]                                                 |
| :-----: | :------------------ | :-------------------------------------------------- | :-------------------------------------------------------- |
|  [01]   | Create category     | Package enters an unrepresented shared domain       | Handle pool opens `data/`, never `runtime/`               |
|  [02]   | Split monolith      | Folder mixes host dylibs, `.NET`, and Swift shaders | `metal/` -> `graphics/{shading,imaging,vector,denoising}` |
|  [03]   | Promote by domain   | Metal 4 pipelines combine shader stages             | Delete `compute/`/`render/` -> `imaging/{analysis,...}`   |
|  [04]   | Extract composition | Central session header creates subsystem cycles     | `rhino/runtime/` -> `data/handles/` + `rhino/session/`    |
|  [05]   | Fold tiny sibling   | Stateless SDK folder shares one domain              | `rhino/cages/` -> `rhino/modeling/cages.mm`               |
|  [06]   | Rename misnomer     | Folder names desktop UI in place of Rhino SDK class | `rhino/ui/` -> `rhino/interactive/hosts/overlay/`         |

## [03]-[PACKAGE_LAYOUT]

CMake 4.5 `FILE_SET HEADERS` and Common Package Specification (`install(PACKAGE_INFO)` in `.config/cmake/package.cmake`) support flat packages without wrapper directories:
- `src/`, `internal/`, `shared/`, `shared/msl/`, and `include/<pkg>/<pkg>/` wrapper trees stay banned
- Public C23 and dual C23/MSL headers (`*.h`) sit in `libs/cpp/<category>/<package>/` under `PUBLIC FILE_SET HEADERS BASE_DIRS ../..`
- Public base dir `../..` yields `#include "<category>/<package>/<header>.h"` across CMake, MSBuild, SwiftPM, and `clangd`
- Private C++26 and Objective-C++26 headers (`*.hpp`) sit beside `.cpp` and `.mm` files under `PRIVATE FILE_SET private_headers TYPE HEADERS`
- Pure-MSL helper headers sit in the owning package under `FILE_SET msl_headers`, removing CMake `EXCLUDE REGEX` workarounds
- `Rasm.Imaging` and CPU-only consumers include pure math headers from `graphics/shading/` without depending on Metal host packages

```text
libs/cpp/graphics/vector/
├── CMakeLists.txt     # project(rasm-vector-shaders), depends on rasm-shading
├── vector.h           # Dual C23/MSL ABI structs (zero pad, AllowedPad=0)
├── bezier.h           # Quadratic Bezier winding and distance helpers
├── winding.metal      # [[kernel]] tile binning + [[vertex]]/[[fragment]] winding
└── fill.metal         # [[vertex]]/[[fragment]] + [[kernel]] resolve
```

## [04]-[RHINO_SDK_ARCHITECTURE]

Rhino C++ packages map directly to the installed Rhino 9.2+ C++ SDK (`OpenNURBS.tbd`, `RhCore.tbd`, `RhMaterialEditor.tbd`) in a strict acyclic graph:

| [INDEX] | [PACKAGE]     | [RHINO_SDK_CLASSES]                                                     | [DEPS]             |
| :-----: | :------------ | :---------------------------------------------------------------------- | :----------------- |
|  [01]   | `core`        | `ON_*` interop, `CRhinoDoc`, `CRhinoApp`, `boundary()`, `contain()`     | `data/handles`     |
|  [02]   | `modeling`    | `RhinoStraightenBrep`, `RhinoMeshEdgeSlider`, `CRhinoCageObject`        | `core`             |
|  [03]   | `document`    | `CRhinoDocProperties`, `ON_DisplayMaterialRef`, `CRhinoPickFilter`      | `core`             |
|  [04]   | `events`      | `CRhinoEventWatcher`, `CRhinoEventWatcherEx`, `CRhRdkEventWatcher`      | `core`             |
|  [05]   | `viewport`    | `CRhinoDisplayPipeline`, `CRhinoDisplayEngine`, `CRhinoDib`             | `core`             |
|  [06]   | `interactive` | `scene/`, `gestures/` (`CRhinoGetXform`), `hosts/{conduit,overlay,...}` | `core`, `viewport` |
|  [07]   | `session`     | Top-down `rasm_rhino_session` composition root exporting C ABI dylib    | All subsystems     |

Subsystems never include `session.hpp`; `session` alone aggregates subsystem state pointers. `modeling/` can build as `librasm-rhino-modeling.dylib` bound directly by `Rasm.Rhino.Modeling.csproj` to delete `InternalsVisibleTo`.

## [05]-[API_AND_SHADER_DISCIPLINE]

C ABI headers, C++26 units, and MSL 4.1 shaders keep exported C ABIs small and eliminate duplicated math:
- `graphics/shading/fields.h` owns SDF and coverage helpers; `graphics/shading/primitives.h` replaces `shader_types.h` and premultiply copies
- Exported C functions use `rasm_<library>_<snake_case>` ending in a verb, `[[gnu::nothrow]]`, and C23 `()`
- Exported C flag enums end in `_flags` with `__attribute__((flag_enum))` to bind as `[Flags]` in C# and `OptionSet` in Swift
- MSL entry points omit `rasm_` prefixes (`winding_fragment`, `focus_border_vertex`), scoped by `.metallib` target
- Every `extern "C"` entry point and Rhino virtual override routes exceptions through `boundary()` or `contain()`; raw `try`/`catch` stays banned
- Banned filenames (`bridge.h`, `shader_types.h`, `interop.mm`, `shared/`) take domain names (`denoiser.h`, `primitives.h`, `metalfx.mm`, `shading/`)

## [06]-[ENFORCEMENT]

Checks cover C23 ABI headers, C++26 and Objective-C++26 units, and MSL 4.1 shaders with zero warning suppressions:

| [INDEX] | [CHECKER]                    | [ENFORCED_INVARIANTS]                                                                                  |
| :-----: | :--------------------------- | :----------------------------------------------------------------------------------------------------- |
|  [01]   | `clang-tidy` (`.clang-tidy`) | `WarningsAsErrors: '*'`, `AllowedPad: 0`, `custom-type-name`, `custom-c-export`, `custom-try-boundary` |
|  [02]   | `xcrun metal --analyze`      | `.config/xcode/metal.cfg`: `-std=metal4.1 -Weverything -Werror`, `--analyzer-output text`              |
|  [03]   | `cmake --build --preset`     | `default`, `release`, `asan`, `tsan`, `lint`, `xcode`, `xcode-asan`, `xcode-lint`, `xcode-bench`       |
|  [04]   | `clang-format`               | Uniform C, C++, Objective-C++, and MSL formatting via `hk check`                                       |
|  [05]   | `nx conformance:check`       | Target rules to add: enforce `libs/cpp/*/*`, ban `src/`/`internal/`/`shared/`, block `cpp` -> `swift`  |
