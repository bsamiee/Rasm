# [SEQUENCES]

## [01]-[PROJECTIONS]

Algorithms take a member pointer as projection, and reductions name their fold:

```cpp
#include <algorithm>
#include <cstdint>
#include <functional>
#include <ranges>
#include <span>
#include <string>

struct Layer {
    std::string name;
    std::uint32_t index;
    std::uint64_t objects;
};

[[nodiscard]] constexpr auto ordered(std::span<const Layer> layers) noexcept -> bool { return std::ranges::is_sorted(layers, {}, &Layer::index); }

[[nodiscard]] constexpr auto objects(std::span<const Layer> layers) noexcept -> std::uint64_t {
    return std::ranges::fold_left(layers | std::views::transform(&Layer::objects), std::uint64_t{0}, std::plus{});
}
```

`Layer` holds one row of a Rhino layer table.

## [02]-[PIPELINES]

Views filter and transform a sequence, and one `std::ranges::to` collects it:

```cpp
#include <cstdint>
#include <ranges>
#include <span>
#include <string>
#include <string_view>
#include <vector>

struct Layer {
    std::string name;
    std::uint32_t index;
    std::uint64_t objects;
};

[[nodiscard]] constexpr auto occupied(std::span<const Layer> layers) -> std::vector<std::string_view> {
    return layers | std::views::filter([](const Layer& layer) { return layer.objects != 0; }) | std::views::transform(&Layer::name) | std::ranges::to<std::vector<std::string_view>>();
}
```

Names in the result borrow `layers`, and one pass filters, projects, and collects with no vector between stages.

## [03]-[POSITIONS]

Neighbors and positions come from adaptors in place of an index variable:

```cpp
#include <array>
#include <cmath>
#include <format>
#include <ranges>
#include <span>
#include <string>
#include <vector>

struct Point3d {
    double x;
    double y;
    double z;
};

[[nodiscard]] inline auto segment_lengths(std::span<const Point3d> polyline) -> std::vector<double> {
    return polyline | std::views::pairwise_transform([](const Point3d& start, const Point3d& end) { return std::hypot(end.x - start.x, end.y - start.y, end.z - start.z); })
           | std::ranges::to<std::vector>();
}

[[nodiscard]] inline auto labels(std::span<const Point3d> outer, std::span<const Point3d> inner) -> std::vector<std::string> {
    return std::views::zip(std::views::iota(0uz), std::array{outer, inner} | std::views::join) | std::views::transform([](const auto& entry) {
               const auto& [index, vertex] = entry;
               return std::format("{} {} {} {}", index, vertex.x, vertex.y, vertex.z);
           })
           | std::ranges::to<std::vector>();
}
```

`segment_lengths` reads each pair of neighbors on a Rhino polyline, and `labels` numbers the vertices of a curve's outer and inner loops as one sequence, `zip` ending with the joined loops. `std::views::enumerate` and `std::views::concat` state both positions and joins directly and compile in LLVM 23 alone:

```cpp llvm
#include <format>
#include <ranges>
#include <span>
#include <string>
#include <vector>

struct Point3d {
    double x;
    double y;
    double z;
};

[[nodiscard]] inline auto labels(std::span<const Point3d> outer, std::span<const Point3d> inner) -> std::vector<std::string> {
    return std::views::concat(outer, inner) | std::views::enumerate | std::views::transform([](const auto& entry) {
               const auto& [index, vertex] = entry;
               return std::format("{} {} {} {}", index, vertex.x, vertex.y, vertex.z);
           })
           | std::ranges::to<std::vector>();
}
```

## [04]-[MOVES]

Elements leave an owned sequence through `std::views::as_rvalue`:

```cpp
#include <cstdint>
#include <ranges>
#include <string>
#include <vector>

struct Layer {
    std::string name;
    std::uint32_t index;
    std::uint64_t objects;
};

[[nodiscard]] constexpr auto names(std::vector<Layer> layers) -> std::vector<std::string> {
    return layers | std::views::transform(&Layer::name) | std::views::as_rvalue | std::ranges::to<std::vector>();
}
```

`names(std::move(layers))` moves each name out of its layer, and `names(layers)` copies its argument once at that call.
