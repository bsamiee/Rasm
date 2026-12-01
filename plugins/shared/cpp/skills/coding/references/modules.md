# [MODULES]

Covers named modules and `import std` in targets the `llvm` family alone builds, from target setup to the headers of packages every family builds.

## [01]-[TARGETS]

Preset `tree` turns `CMAKE_CXX_SCAN_FOR_MODULES` off for every family, so a target holding module units turns scanning on itself and lists each importable unit in a `CXX_MODULES` file set:

```cmake
add_library(rasm-imaging STATIC imaging.cpp)
target_sources(rasm-imaging PUBLIC FILE_SET CXX_MODULES FILES extent.cppm metrics.cppm imaging.cppm)
set_target_properties(rasm-imaging PROPERTIES CXX_SCAN_FOR_MODULES ON)
```

`rasm-imaging` measures image extents and quality for the suites and tools `llvm` alone builds. CMake hands each compile only the modules its scan found, so every suite importing `rasm.imaging` turns `CXX_SCAN_FOR_MODULES` on as well:
- Importable units (`export module m;`, `export module m:part;`, `module m:part;`) take `.cppm` and join a file set, which CMake always scans
- Implementation units and ordinary sources importing a module take `.cpp`, which CMake scans only where the property is on
- Modules other targets import sit in a `PUBLIC` file set, as CMake refuses an import from a `PRIVATE` set outside its target
- Scanned targets of C++20 or later get `import std` under Ninja with no `CXX_MODULE_STD` property, built from the `std.cppm` LLVM ships
- Packages `xcode` also builds hold no module unit: CMake's `AppleClang-CXX.cmake` states no scan command, and Xcode ships no `clang-scan-deps`
- Packages an Unreal plug-in names hold none either, as the plug-in includes their headers
- Module targets are suites under `tests/libs/cpp`, fuzz harnesses, and tools `llvm` alone builds, as `xcode` and `unreal` disable `Catch2` and enable no testing

## [02]-[INTERFACE_PARTITIONS]

Interface partitions export the declarations of one concept and read a sibling partition through `import :<partition>;`:

```cpp llvm
export module rasm.imaging:extent;

import std;

export namespace rasm::imaging {

struct Extent {
    std::uint32_t width;
    std::uint32_t height;
    std::uint32_t channels;
};

auto samples_for(Extent extent) noexcept -> std::optional<std::size_t>;

}
```

```cpp llvm
export module rasm.imaging:metrics;

import std;
import :extent;

export namespace rasm::imaging {

auto psnr(Extent extent, std::span<const float> rendered, std::span<const float> reference) noexcept -> std::optional<double>;

}
```

Interfaces declare and implementation units define. Clang's `-Wmissing-prototypes` counts module linkage as external, so a function a module unit defines with no earlier declaration fails it, exported or not, and an edit to an interface rebuilds every importer where an implementation unit's edit rebuilds that unit alone:
- Templates and `constexpr` functions keep their definitions in the interface, where importers instantiate and evaluate them, and `-Wmissing-prototypes` skips both
- `export namespace rasm::imaging` exports each declaration inside it, and declarations no importer writes sit outside it
- Module names spell their package's namespace with dots, which carry no hierarchy

## [03]-[PRIMARY_INTERFACE]

Primary interfaces re-export every interface partition and declare nothing of their own:

```cpp llvm
export module rasm.imaging;

export import :extent;
export import :metrics;
```

Importers write `import rasm.imaging;`, as `import :<partition>;` names a partition inside its own module alone. An interface partition the primary interface exports neither directly nor through another partition is ill-formed with no diagnostic required (`[module.unit]`).

## [04]-[IMPLEMENTATION_UNITS]

Implementation units define what interfaces declare, and headers supplying macros enter through a global module fragment before the module declaration:

```cpp llvm
module;

#include <stdckdint.h>

module rasm.imaging;

import std;

namespace rasm::imaging {

auto samples_for(Extent extent) noexcept -> std::optional<std::size_t> {
    std::size_t samples{};
    return ckd_mul(&samples, std::size_t{extent.width} * extent.height, extent.channels) ? std::nullopt : std::optional{samples};
}

auto psnr(Extent extent, std::span<const float> rendered, std::span<const float> reference) noexcept -> std::optional<double> {
    return samples_for(extent)
        .and_then([&](std::size_t samples) { return samples != 0 && rendered.size() == samples && reference.size() == samples ? std::optional{samples} : std::nullopt; })
        .transform([&](std::size_t samples) {
            const auto squares = std::views::zip_transform(std::minus{}, rendered, reference) | std::views::transform([](float difference) { return double{difference} * double{difference}; });
            return -10.0 * std::log10(std::ranges::fold_left(squares, 0.0, std::plus{}) / static_cast<double>(samples));
        });
}

}
```

`module rasm.imaging;` imports the primary interface and each partition it re-exports. `psnr` scores normalized float channels against a peak of 1, and identical frames score positive infinity:
- `import std;` follows the module declaration in each unit naming a standard member, and `std.compat` stays out, as it adds global C names alone
- `import std` exports no macro, so `ckd_mul`, `stderr`, `EXIT_FAILURE`, and `errno` come from `<stdckdint.h>`, `<stdio.h>`, `<stdlib.h>`, and `<errno.h>` in the fragment
- Definitions no interface declares sit in an anonymous namespace, whose internal linkage `-Wmissing-prototypes` skips
- Implementation units declare `module m;` alone, as Clang reads `module m:part;` as an internal partition

## [05]-[INTERNAL_PARTITIONS]

Internal partitions (`module m:part;`) hold declarations more than one implementation unit reads and no importer sees:
- Implementation units alone import them, as Clang leaves an internal partition an interface imports unreachable to that interface's importers
- Declarations one unit reads stay in its anonymous namespace, and an internal partition takes them once a second unit reads them
- Internal partitions sit in a `PRIVATE` set (`FILE_SET internal TYPE CXX_MODULES`), which CMake refuses to `PUBLIC` interfaces and other targets

## [06]-[HEADERS]

Packages every family builds keep their face in headers, and a module unit reads them, vcpkg package headers, and C headers through its global module fragment:
- Includes sit in the fragment alone, as one after the module declaration attaches its header's declarations to the module (`-Winclude-angled-in-module-purview`)
- Fragment declarations keep global module mangling, so a module unit calls the definitions a shared package's sources compile
- Declarations in a module purview mangle with their module (`NS::foo@M`), so a definition in an ordinary source never links to one
- Units mixing includes and imports put every `#include` first, as Clang rejects some headers included after an import that declared their names
- Standard types cross between a shared header and a module unit as one entity, as libc++'s `std.cppm` includes each header and exports `using` declarations
- Interfaces re-export what importers call by `export using rasm::imaging::mean;`, as Clang's reduced BMI drops fragment declarations its purview never reaches
- Headers partitions share enter one partition's fragment, which its siblings import, as declarations repeated across imports slow a compile
- Header units (`import <header>;`) stay out, as CMake builds none
