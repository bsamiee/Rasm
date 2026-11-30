# [MODULES]

Module units compile in the `llvm` family alone: CMake 4.5.1 scans a `CXX_MODULES` file set with `clang-scan-deps` under Ninja and builds `import std` from libc++'s `std.cppm`, while AppleClang defines no `__cpp_modules`, Xcode ships no `clang-scan-deps`, and the `unreal` preset scans nothing. Named modules and `import std` belong to code the `llvm` family alone builds (test support, fuzz harnesses, tools), and interface units take `.cppm`.

## [01]-[PRIMARY_INTERFACE]

Primary interface units re-export their interface partitions and declare nothing of their own:

```cpp llvm
export module rasm.goldens;

export import :metrics;
export import :exposure;
```

Consumers write `import rasm.goldens;` and name no partition. `rasm.goldens` compares rendered frames against golden images in test support.

## [02]-[INTERFACE_PARTITIONS]

Interface partitions export the declarations of one concept:

```cpp llvm
export module rasm.goldens:metrics;

import std;

export namespace rasm::goldens {

[[nodiscard]] auto samples_for(std::uint32_t width, std::uint32_t height, std::uint32_t channels) noexcept -> std::optional<std::size_t>;

[[nodiscard]] auto psnr(std::span<const float> rendered, std::span<const float> golden) noexcept -> std::optional<double>;

}
```

## [03]-[GLOBAL_MODULE_FRAGMENT]

Headers supplying macros or C declarations enter through a global module fragment of the one partition calling them:

```cpp llvm
module;

#include <stdckdint.h>

module rasm.goldens:checked;

import std;

namespace rasm::goldens {

[[nodiscard]] constexpr auto product(std::size_t left, std::size_t right) noexcept -> std::optional<std::size_t> {
    std::size_t result{};
    return ckd_mul(&result, left, right) ? std::nullopt : std::optional{result};
}

}
```

`rasm.goldens:checked` is an internal partition: `module rasm.goldens:checked;` holds no `export`, and no consumer sees `product`. `ckd_mul` is a macro of `<stdckdint.h>`, and no module exports a macro.

## [04]-[IMPLEMENTATION_UNITS]

Implementation units define what an interface declares and import the internal partitions they read:

```cpp llvm
module rasm.goldens;

import std;
import :checked;

namespace rasm::goldens {

auto samples_for(std::uint32_t width, std::uint32_t height, std::uint32_t channels) noexcept -> std::optional<std::size_t> { return product(std::size_t{width} * height, channels); }

auto psnr(std::span<const float> rendered, std::span<const float> golden) noexcept -> std::optional<double> {
    if (rendered.size() != golden.size() || rendered.empty()) {
        return std::nullopt;
    }
    const auto error = std::ranges::fold_left(
        std::views::zip_transform(std::minus{}, rendered, golden) | std::views::transform([](float difference) { return double{difference} * double{difference}; }), 0.0, std::plus{});
    return -10.0 * std::log10(error / static_cast<double>(rendered.size()));
}

}
```

`module rasm.goldens;` imports the primary interface implicitly. `psnr` takes a peak of 1 for normalized float channels, and identical frames score positive infinity.

## [05]-[SHARED_PACKAGES]

Packages more than one family builds state their face in headers, define it in ordinary sources, and import no named module:

```cpp
#pragma once

#include <optional>
#include <span>

namespace rasm::imaging {

[[nodiscard]] auto mean(std::span<const float> samples) noexcept -> std::optional<float>;

}
```

Module units of `llvm`-only code read that header through their global module fragment, and no module unit re-exports a shared package's headers until a consumer imports one:

```cpp llvm
module;

#include <rasm/imaging/levels.hpp>

export module rasm.goldens:exposure;

import std;

export namespace rasm::goldens {

[[nodiscard]] auto exposure_shift(std::span<const float> rendered, std::span<const float> golden) noexcept -> std::optional<float> {
    return rasm::imaging::mean(rendered).and_then([&](float lit) { return rasm::imaging::mean(golden).transform([lit](float reference) { return lit - reference; }); });
}

}
```

Each family compiles a shared package with its consumers' standard library, so views cross its headers as they cross any declaration.
