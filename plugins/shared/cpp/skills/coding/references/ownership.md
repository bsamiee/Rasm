# [OWNERSHIP]

## [01]-[VIEWS]

Members returning a view into their object take an explicit object parameter marked `[[clang::lifetimebound]]`:

```cpp
#include <array>
#include <cstddef>
#include <mdspan>
#include <span>
#include <vector>

class Raster {
public:
    explicit Raster(std::dims<2> extents)
        : texels_(extents.extent(0) * extents.extent(1)), extents_{extents} {}

    template <typename Self>
    [[nodiscard]] auto row(this Self& self [[clang::lifetimebound]], std::size_t index) noexcept {
        return std::span{self.texels_}.subspan(index * self.extents_.extent(1), self.extents_.extent(1));
    }

    template <typename Self>
    [[nodiscard]] auto grid(this Self& self [[clang::lifetimebound]]) noexcept {
        return std::mdspan{self.texels_.data(), self.extents_};
    }

private:
    std::vector<std::array<float, 4>> texels_;
    std::dims<2> extents_;
};
```

One `row` returns `std::span<const std::array<float, 4>>` from a `const` raster and `std::span<std::array<float, 4>>` from a mutable one, and `grid()[row, column]` reads one texel of the same storage. Neither binds to a temporary `Raster`, as `Self&` takes an lvalue alone.

## [02]-[OPTIONAL_BORROWS]

Borrows that can be absent return `std::optional<T&>`:

```cpp
#include <cstdint>
#include <flat_map>
#include <optional>

struct Look {
    float exposure;
    float contrast;
    float saturation;
};

class Looks {
public:
    auto assign(std::uint32_t viewport, Look look) -> void { looks_.insert_or_assign(viewport, look); }

    [[nodiscard]] auto find(std::uint32_t viewport) noexcept [[clang::lifetimebound]] -> std::optional<Look&> {
        const auto found = looks_.find(viewport);
        return found == looks_.end() ? std::nullopt : std::optional<Look&>{found->second};
    }

private:
    std::flat_map<std::uint32_t, Look> looks_;
};
```

Darkroom holds one look per Rhino viewport serial, and `looks.find(viewport).transform(<step>)` runs a step on a present look. References from `find` end at the next `assign`, which can move every element of the flat map.

## [03]-[CAPTURES]

Lambdas returned or stored hold copies or moved values, and their borrowed subject arrives as a parameter:

```cpp
#include <algorithm>
#include <array>
#include <span>

[[nodiscard]] inline auto painter(std::array<float, 4> color) {
    return [color](std::span<std::array<float, 4>> texels) { std::ranges::fill(texels, color); };
}
```

## [04]-[ARENAS]

Functions whose caller picks the source of their temporary storage take a memory resource:

```cpp
#include <algorithm>
#include <array>
#include <iterator>
#include <memory_resource>
#include <optional>
#include <ranges>
#include <span>
#include <vector>

[[nodiscard]] inline auto median_luminance(std::span<const std::array<float, 4>> row, std::pmr::memory_resource& scratch) -> std::optional<float> {
    std::pmr::vector<float> levels{&scratch};
    levels.append_range(row | std::views::transform([](const std::array<float, 4>& texel) { return (0.2126F * texel[0]) + (0.7152F * texel[1]) + (0.0722F * texel[2]); }));
    const auto middle = levels.begin() + (std::ssize(levels) / 2);
    std::ranges::nth_element(levels, middle);
    return middle == levels.end() ? std::nullopt : std::optional{*middle};
}
```

Weights are Rec. 709 luminance coefficients. Callers on a hot path pass a `std::pmr::monotonic_buffer_resource` over a `std::array<std::byte, N>` sized for their widest row, and a wider row allocates from its upstream resource.
