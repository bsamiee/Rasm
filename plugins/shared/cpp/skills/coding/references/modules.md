# [MODULES]

Covers headers and named modules, from what a header holds to module units and the global module fragment.

## [01]-[HEADERS]

Headers are self-contained, and each includes what it names:
- Units include a header first in its own unit, or a build verifies each header set by compiling every header alone
- Declarations of a type a header only points to are forward declared, and a definition's includes stay in the unit that reads its fields
- Definitions sit in units, and templates, `constexpr`, `consteval`, and `inline` functions in headers
- Classes hiding a large dependency hold a `std::unique_ptr` to a type defined in the unit, with its destructor declared in the header and defined there
- Types whose layout crosses a library boundary take an `inline namespace` per layout, and a C interface takes the version form of `c-abi.md`
- Templates instantiated in many units for one type take an explicit instantiation in one unit and `extern template` in the header
- Headers hold no `using` directive, no object with dynamic initialization, and no macro a package can state another way
- `-ftime-trace` ranks headers by the time they cost, before one moves behind a forward declaration

## [02]-[TARGETS]

Targets holding module units turn scanning on, and list each importable unit in a `CXX_MODULES` file set:

```cmake
add_library(imaging STATIC imaging.cpp)
target_sources(imaging PUBLIC FILE_SET CXX_MODULES FILES extent.cppm metrics.cppm imaging.cppm)
set_target_properties(imaging PROPERTIES CXX_SCAN_FOR_MODULES ON)
```

CMake hands each compile only the modules its scan found, so every target importing `imaging` turns `CXX_SCAN_FOR_MODULES` on as well:
- Importable units (`export module m;`, `export module m:part;`, `module m:part;`) take `.cppm` and join a file set, which CMake always scans
- Implementation units and ordinary sources importing a module take `.cpp`, which CMake scans only where the property is on
- Modules other targets import sit in a `PUBLIC` file set, as CMake refuses an import from a `PRIVATE` set outside its target under Ninja
- Visual Studio generators diagnose an import of a `PRIVATE` set less, so the rule holds by review there
- Scanned targets of C++20 or later get `import std` under Ninja with no `CXX_MODULE_STD` property, built from the `std.cppm` LLVM holds
- Packages a toolchain without `clang-scan-deps` builds (Apple clang, whose CMake support states no scan command) hold no module unit

## [03]-[INTERFACE_PARTITIONS]

Interface partitions export the declarations of one concept and read a sibling partition through `import :<partition>;`:

```cpp llvm
export module imaging:extent;

import std;

export namespace imaging {

struct Extent {
    std::uint32_t width;
    std::uint32_t height;
    std::uint32_t channels;
};

auto samples_for(Extent extent) noexcept -> std::optional<std::size_t>;

}
```

```cpp llvm
export module imaging:metrics;

import std;
import :extent;

export namespace imaging {

auto psnr(Extent extent, std::span<const float> rendered, std::span<const float> reference) noexcept -> std::optional<double>;

}
```

Interfaces declare and implementation units define. Clang's `-Wmissing-prototypes` counts module linkage as external, so a function a module unit defines with no earlier declaration fails it, exported or not, and an edit to an interface rebuilds every importer where an implementation unit's edit rebuilds that unit alone:
- Templates and `constexpr` functions keep their definitions in the interface, where importers instantiate and evaluate them, and `-Wmissing-prototypes` skips both
- `export namespace imaging` exports each declaration inside it, and declarations no importer writes sit outside it
- Module names spell their package's namespace with dots, which state no hierarchy

## [04]-[PRIMARY_INTERFACE]

Primary interfaces re-export every interface partition and declare nothing of their own:

```cpp llvm
export module imaging;

export import :extent;
export import :metrics;
```

Importers write `import imaging;`, as `import :<partition>;` names a partition inside its own module alone. An interface partition the primary interface exports neither directly nor through another partition is ill-formed with no diagnostic required (`[module.unit]`).

## [05]-[IMPLEMENTATION_UNITS]

Implementation units define what interfaces declare, and headers supplying macros enter through a global module fragment before the module declaration:

```cpp llvm
module;

#include <stdckdint.h>

module imaging;

import std;

namespace imaging {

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

`module imaging;` imports the primary interface and each partition it re-exports. `psnr` scores normalized float channels against a peak of 1, and identical frames score positive infinity:
- `import std;` follows the module declaration in each unit naming a standard member, and `std.compat` stays out, as it adds global C names alone
- `import std` exports no macro, so `ckd_mul`, `stderr`, `EXIT_FAILURE`, and `errno` come from `<stdckdint.h>`, `<stdio.h>`, `<stdlib.h>`, and `<errno.h>` in the fragment
- Definitions no interface declares sit in an anonymous namespace, whose internal linkage `-Wmissing-prototypes` skips
- Implementation units declare `module m;` alone, as Clang reads `module m:part;` as an internal partition

## [06]-[INTERNAL_PARTITIONS]

Internal partitions (`module m:part;`) hold declarations more than one implementation unit reads and no importer sees:
- Implementation units alone import them, as Clang leaves an internal partition an interface imports unreachable to that interface's importers
- Declarations one unit reads stay in its anonymous namespace, and an internal partition takes them once a second unit reads them
- Internal partitions sit in a `PRIVATE` set (`FILE_SET internal TYPE CXX_MODULES`), which CMake refuses to `PUBLIC` interfaces and other targets

## [07]-[GLOBAL_FRAGMENT]

Packages every toolchain builds keep their interface in headers, and a module unit reads them, other packages' headers, and C headers through its global module fragment:
- Includes sit in the fragment alone, as one after the module declaration attaches its header's declarations to the module (`-Winclude-angled-in-module-purview`)
- Fragment declarations keep global module mangling, so a module unit calls the definitions a package's sources compile
- Declarations in a module purview mangle with their module (`NS::foo@M`), so a definition in an ordinary source never links to one
- Units mixing includes and imports put every `#include` first, as Clang rejects some headers included after an import that declared their names
- Standard types cross between a header and a module unit as one entity, as libc++'s `std.cppm` includes each header and exports `using` declarations
- Interfaces re-export what importers call by `export using imaging::mean;`, as Clang's reduced BMI drops fragment declarations its purview never reaches
- Headers partitions share enter one partition's fragment, which its siblings import, as declarations repeated across imports slow a compile
- Header units (`import <header>;`) stay out, as CMake builds none
