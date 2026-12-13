# [CPP]

Package taxonomy, CMake 4.5 flat layouts, Metal 4.1 shader libraries, Rhino SDK boundaries, and checks for `libs/cpp/`.

## [01]-[TAXONOMY]

C++, Objective-C, Objective-C++, and MSL packages use `libs/cpp/<category>/<package>/`, with matching categories in `tests/libs/cpp/` and `tests/benchmarks/cpp/`. The root `CMakeLists.txt` adds each package explicitly in dependency order.

| [INDEX] | [CATEGORY] | [PACKAGES]                                                                               | [BOUNDARY]                      |
| :-----: | :--------- | :--------------------------------------------------------------------------------------- | :------------------------------ |
|  [01]   | `data`     | `handles`                                                                                | C++26 handle pool, no host SDK  |
|  [02]   | `graphics` | `shading`, `imaging`, `vector`, `denoising`                                              | Shading, imaging, OIDN, MetalFX |
|  [03]   | `rhino`    | `core`, `modeling`, `document`, `events`, `viewport`, `interactive`, `render`, `session` | Rhino SDK subsystems, one C ABI |

Category vocabulary stays shared across `libs/` (`data`, `developer`, `documents`, `drawing`, `geometry`, `graphics`, `macos`, `messaging`, `network`, `observability`, `rhino`, `system`, `typography`, `ui`, `web`). Category boundaries reject vendor buckets, empty placeholders, mechanism names (`runtime`, `services`, `terminal`, `shared`, `common`, `utils`, `helpers`, `misc`, `types`, `internal`, `bridge`), and upward cross-language includes:
- Category `graphics/` replaces vendor folder `metal/` and matches `libs/{dotnet,python,swift,typescript}/graphics/`
- Empty placeholder folders (`libs/cpp/unreal/.gitkeep`) stay absent until a package with real sources exists
- `libs/cpp/` never includes headers from `libs/swift/`, `libs/dotnet/`, or `products/`; dual C23/MSL headers sit in `libs/cpp/graphics/`
- Swift-only shaders sit in `libs/swift/graphics/Rendering/Metal/` and `libs/swift/ui/Effects/Metal/`
- Swift shader targets use `MetalShaderPlugin` and can include shared headers from `libs/cpp/graphics/`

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

CMake 4.5 `FILE_SET HEADERS` and Common Package Specification (`install(PACKAGE_INFO)` in `.config/cmake/package.cmake`) support flat packages.

- `src/`, `internal/`, `shared/`, `shared/msl/`, and `include/<pkg>/<pkg>/` wrapper trees stay banned
- Public C23 and dual C23/MSL headers (`*.h`) live in their owning packages and enter the public `HEADERS` file set of the exposing target
- Public base dir `../..` yields `#include "<category>/<package>/<header>.h"` across CMake, MSBuild, SwiftPM, and `clangd`
- `imaging/pixel_format.m` supplies Metal block dimensions and storage sizes to Swift and Objective-C++ through `pixel_format.h`
- Private C++26 and Objective-C++26 headers (`*.hpp`) sit beside `.cpp` and `.mm` files under `PRIVATE FILE_SET private_headers TYPE HEADERS`
- Shader-only helpers in `shading` and `vector` use `FILE_SET msl_headers`
- Swift imports shared layouts through Clang modules `ImagingLayout`, `ShadingLayout`, and `VectorLayout`
- `Rasm.Imaging` and CPU-only consumers include pure math headers from `graphics/shading/` without depending on Metal host packages

```text
libs/cpp/graphics/vector/
├── CMakeLists.txt     # project(rasm-vector-shaders), depends on rasm-shading
├── vector.h           # Dual C23/MSL ABI records
├── bezier.h           # Quadratic Bezier winding and distance helpers
├── winding.metal      # [[kernel]] tile binning + [[vertex]]/[[fragment]] winding
└── fill.metal         # [[fragment]] + [[kernel]] resolve
```

## [04]-[RHINO_SDK_ARCHITECTURE]

Rhino C++ packages use the arm64 macOS Rhino C++ SDK from `RHINO_SDK_CPP_ROOT`. The SDK supplies `OpenNURBS.tbd`, `RhCore.tbd`, and `RhMaterialEditor.tbd`. The workspace supplies the `RhCommon.tbd` weak link.

| [INDEX] | [PACKAGE]     | [RHINO_SDK_CLASSES]                                                     | [DEPS]             |
| :-----: | :------------ | :---------------------------------------------------------------------- | :----------------- |
|  [01]   | `core`        | `ON_*` interop, `CRhinoDoc`, `CRhinoApp`, `boundary()`, `contain()`     | `data/handles`     |
|  [02]   | `modeling`    | `RhinoStraightenBrep`, `RhinoMeshEdgeSlider`, `CRhinoCageObject`        | `core`             |
|  [03]   | `document`    | `CRhinoDocProperties`, `ON_DisplayMaterialRef`, `CRhinoPickFilter`      | `core`             |
|  [04]   | `events`      | `CRhinoEventWatcher`, `CRhinoEventWatcherEx`, `CRhRdkEventWatcher`      | `core`             |
|  [05]   | `viewport`    | `CRhinoDisplayPipeline`, `CRhinoDisplayEngine`, `CRhinoDib`             | `core`             |
|  [06]   | `interactive` | `scene/`, `gestures/` (`CRhinoGetXform`), `hosts/{conduit,overlay,...}` | `core`, `viewport` |
|  [07]   | `render`      | `CRhRdkContent`, `IRhRdkRenderWindow`, `IRhRdkPostEffectPipeline`       | `core`             |
|  [08]   | `session`     | Composition root for `librasm-rhino.dylib`                              | All subsystems     |

`session` aggregates subsystem state and object libraries into `librasm-rhino.dylib`. `Rasm.Rhino.csproj` binds the shared C ABI, which `Rasm.Rhino.Modeling` consumes through `Rasm.Rhino`.

## [05]-[API_AND_SHADER_DISCIPLINE]

C ABI headers, C++26 units, and MSL 4.1 shaders share layouts and math where both CPU and GPU use them.

- `graphics/shading/fields.h` owns SDF and coverage helpers. `graphics/shading/primitives.h` owns shared scalar and vector types
- Exported C functions use `rasm_<library>_<snake_case>` ending in a verb, `[[gnu::nothrow]]`, and C23 `()`
- Exported C flag enums end in `_flags` with `__attribute__((flag_enum))` to bind as `[Flags]` in C# and `OptionSet` in Swift
- MSL entry points such as `vector_winding_fragment` and `focus_border_vertex` omit `rasm_` and are scoped by the compiled Metal library
- Rhino C entries translate failures through `boundary()`. Callbacks that can throw contain exceptions through `contain()`
- Banned filenames (`bridge.h`, `shader_types.h`, `interop.mm`, `shared/`) take domain names (`denoiser.h`, `primitives.h`, `metalfx.mm`, `shading/`)

## [06]-[ENFORCEMENT]

Checks cover C23 ABI headers, Objective-C, C++26 and Objective-C++26 units, and MSL 4.1 shaders.

| [INDEX] | [CHECKER]                    | [ENFORCED_INVARIANTS]                                                                                  |
| :-----: | :--------------------------- | :----------------------------------------------------------------------------------------------------- |
|  [01]   | `clang-tidy` (`.clang-tidy`) | `WarningsAsErrors: '*'`, `AllowedPad: 0`, `custom-type-name`, `custom-c-export`, `custom-try-boundary` |
|  [02]   | `hk check` (`metal`)         | `xcrun metal -fsyntax-only` and `--analyze` using `.config/xcode/metal.cfg`                            |
|  [03]   | `cmake --build --preset`     | Build, sanitizer, and lint presets in `CMakePresets.json`                                              |
|  [04]   | `clang-format`               | Uniform C, C++, Objective-C, Objective-C++, and MSL formatting via `hk check`                          |
