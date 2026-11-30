# [SEQUENCES]

Covers work over ranges, from projected keys and folds to pipelines, positions, and moved elements.

## [01]-[PROJECTIONS]

Algorithms take the key each comparison reads as a projection, and a key costing more than a member read is computed once into a column sorted with its values:

```cpp
#include <algorithm>
#include <cstddef>
#include <functional>
#include <optional>
#include <ranges>
#include <span>
#include <vector>

namespace rasm::rhino {

struct Point3d {
    double x;
    double y;
    double z;
};

struct Vector3d {
    double x;
    double y;
    double z;
};

constexpr auto distance_squared(const Point3d& from, const Point3d& to) noexcept -> double {
    const auto dx = to.x - from.x;
    const auto dy = to.y - from.y;
    const auto dz = to.z - from.z;
    return (dx * dx) + (dy * dy) + (dz * dz);
}

constexpr auto snap(std::span<const Point3d> snaps, double tolerance, const Point3d& cursor) noexcept -> std::optional<Point3d> {
    const auto nearest = std::ranges::min_element(snaps, {}, std::bind_front(distance_squared, cursor));
    return nearest != snaps.end() && distance_squared(cursor, *nearest) <= tolerance * tolerance ? std::optional{*nearest} : std::nullopt;
}

constexpr auto depth(const Vector3d& direction, const Point3d& point) noexcept -> double { return (direction.x * point.x) + (direction.y * point.y) + (direction.z * point.z); }

constexpr auto draw_order(std::span<const Point3d> centers, const Vector3d& direction) -> std::vector<std::size_t> {
    auto depths = centers | std::views::transform(std::bind_front(depth, direction)) | std::ranges::to<std::vector>();
    auto order = std::views::indices(centers.size()) | std::ranges::to<std::vector>();
    std::ranges::sort(std::views::zip(depths, order), std::ranges::greater{});
    return order;
}

}
```

`snap` returns the snap point nearest a dragged grip within `tolerance`, and `min_element` calls its projection, `std::bind_front(distance_squared, cursor)`, on both operands of each comparison. `draw_order` computes each depth once and lists translucent primitives farthest first along the view direction, as blending composites back to front. `sort` reorders depths and indices together through `std::views::zip`, and comparing whole `(depth, index)` tuples draws equal depths in descending index order every frame:
- Data member pointers project a field (`std::ranges::find(grips, id, &Grip::id)`), and a lambda or `std::bind_front` projects a computed key
- Orders over more than one key project a `std::tuple` of the keys, compared field by field, scalars by value and other keys through `std::tie`
- Searches over a range sorted by a projection (`lower_bound`, `equal_range`, `binary_search`) take that projection and its comparator

## [02]-[REDUCTIONS]

Reductions take their named algorithm, and a result no algorithm names folds through `std::ranges::fold_left` into an aggregate holding each running value, in one pass:

```cpp
#include <algorithm>
#include <array>
#include <cstdint>
#include <optional>
#include <span>

namespace rasm::imaging {

struct Moments {
    std::uint64_t count;
    double mean;
    double squared_deviations;
};

constexpr auto moments_of(std::span<const float> samples) noexcept -> Moments {
    return std::ranges::fold_left(samples, Moments{.count = 0, .mean = 0.0, .squared_deviations = 0.0}, [](Moments running, float sample) {
        const auto count = running.count + 1;
        const auto delta = double{sample} - running.mean;
        const auto mean = running.mean + (delta / static_cast<double>(count));
        return Moments{.count = count, .mean = mean, .squared_deviations = running.squared_deviations + (delta * (double{sample} - mean))};
    });
}

constexpr auto variance(const Moments& moments) noexcept -> std::optional<double> {
    return moments.count > 1 ? std::optional{moments.squared_deviations / static_cast<double>(moments.count - 1)} : std::nullopt;
}

static_assert(variance(moments_of(std::array{1.0F, 2.0F, 3.0F})) == 1.0);

}
```

`moments_of` folds a frame region's luminance samples through Welford's update, each step reading a sample's deviation from the mean so far, and `variance` divides squared deviations by `count - 1`. A sum of squares less a squared sum cancels to noise in floating point once a region's mean dwarfs its spread:
- `fold_left` takes no projection, so a member's sum folds over `std::views::transform(&T::member)`, where `count_if`, `any_of`, `contains`, `find`, `max_element`, and `minmax` each take one
- Accumulators take the type `f(seed, element)` returns, so `std::plus{}` sums `double` samples from an `int` seed in `double`, where `std::accumulate` keeps its seed's type and truncates each partial sum
- Channels of `std::uint8_t` sum in `int` from any seed no wider than `int`, which one 4096 × 2160 channel at full scale overflows, so a seed states its sum's width (`std::uint64_t{0}`)
- `std::ranges::max`, `min`, and `minmax` copy their result and assert a non-empty range, trapping in every Rasm build, so a range that can be empty takes `max_element` tested against `end()`

## [03]-[PIPELINES]

Views run each stage per element as a consumer pulls it, and one `std::ranges::to` collects a pipeline:

```cpp
#include <cmath>
#include <functional>
#include <optional>
#include <ranges>
#include <span>
#include <vector>

namespace rasm::geometry {

struct Point3d {
    double x;
    double y;
    double z;
};

constexpr auto crossing(double height, const Point3d& start, const Point3d& end) noexcept -> std::optional<Point3d> {
    const auto start_offset = start.z - height;
    const auto end_offset = end.z - height;
    if ((start_offset < 0.0) == (end_offset < 0.0)) {
        return std::nullopt;
    }
    const auto parameter = start_offset / (start_offset - end_offset);
    return Point3d{.x = std::lerp(start.x, end.x, parameter), .y = std::lerp(start.y, end.y, parameter), .z = height};
}

constexpr auto contour(std::span<const Point3d> polyline, double height) -> std::vector<Point3d> {
    return polyline | std::views::pairwise_transform(std::bind_front(crossing, height)) | std::views::join | std::ranges::to<std::vector>();
}

}
```

`contour` returns the points where a polyline crosses one height, running `crossing` once per segment. Both libraries make `std::optional` a view of zero or one element, so `std::views::join` keeps each crossing and skips each segment holding none:
- Stages finding nothing for an element return `std::optional` under `join`, as a `filter` testing `has_value` before a dereferencing `transform` runs that stage once per test and again per read
- `transform` calls its function at each dereference, so a costly value a `filter` reads is collected once and filtered in place through `std::erase_if`
- `std::ranges::to` and `append_range` measure a forward range by `std::ranges::distance` before copying, so an unsized one (`filter`, `chunk_by`) runs each stage twice
- Input ranges (`join` over prvalues) run once, appended into a growing vector
- `filter`, `chunk_by`, `split`, and `drop_while` cache their first position and declare no `const` `begin`, so a function receiving one takes it by value
- Writes through a `filter` view that make an element fail its predicate are undefined behavior over a forward range (`[range.filter.iterator]`)
- Pipelines borrow an lvalue through `ref_view` and own an rvalue container through a move-only `owning_view`
- Functions return a view only over a borrowed range their caller passes (`std::span`, `std::string_view`), and collected values otherwise

## [04]-[POSITIONS]

Positions come from zipping a range with its indices, neighbors from the `adjacent` views, and runs of one key from `chunk_by`:

```cpp
#include <cstddef>
#include <cstdint>
#include <functional>
#include <ranges>
#include <span>
#include <tuple>
#include <vector>

namespace rasm::rhino {

struct Point3d {
    double x;
    double y;
    double z;
};

struct Batch {
    std::uint32_t material;
    std::size_t count;
};

constexpr auto distance_squared(const Point3d& from, const Point3d& to) noexcept -> double {
    const auto dx = to.x - from.x;
    const auto dy = to.y - from.y;
    const auto dz = to.z - from.z;
    return (dx * dx) + (dy * dy) + (dz * dz);
}

constexpr auto short_segments(std::span<const Point3d> polyline, double tolerance) -> std::vector<std::size_t> {
    return std::views::zip(std::views::indices(polyline.size()), polyline | std::views::pairwise_transform(distance_squared))
           | std::views::filter([tolerance](const auto& segment) { return std::get<1>(segment) <= tolerance * tolerance; }) | std::views::keys | std::ranges::to<std::vector>();
}

constexpr auto batches(std::span<const std::uint32_t> materials) -> std::vector<Batch> {
    return materials | std::views::chunk_by(std::ranges::equal_to{}) | std::views::transform([](const auto& run) { return Batch{.material = run.front(), .count = std::ranges::size(run)}; })
           | std::ranges::to<std::vector>();
}

}
```

`short_segments` numbers each segment of a polyline and keeps the index of each one shorter than `tolerance`, the positions a refusal names. `batches` turns a primitive list sorted by material into one draw call per run of a material, each draw starting where its predecessor ended:
- `std::views::zip(std::views::indices(std::ranges::size(range)), range)` stays sized and common over a sized random-access range, so `std::ranges::to` allocates once, and `std::views::iota(0UZ)` numbers an unsized range (`filter`, `join`), whose zip is neither
- `zip` ends with its shortest range, so indices of a polyline's points number the segments `pairwise_transform` yields, one fewer
- Iota views over 64-bit integers take an `__int128` difference type in libc++, so run sizes come from the range itself (`batches`), never a run of their zip
- `pairwise` and `pairwise_transform` read consecutive pairs, and `adjacent<N>` and `adjacent_transform<N>` read windows of compile-time width in place of `slide`, as both libraries lack `slide` and `chunk`
- Closed `ON_Polyline`s repeat their start point at the end (`ON_Polyline::IsClosed`), so `pairwise` over one yields its closing segment with the rest
- `chunk_by` splits between neighbors its predicate rejects, so one run per key reads input grouped by that key
- Ranges of one type concatenate as a `std::array` of views under `std::views::join`, where `concat` builds under LLVM 23 alone
- Units the `llvm` family alone builds take `std::views::enumerate`, whose index is the signed `range_difference_t`, and `std::views::stride`

## [05]-[MOVES]

Elements leave an owned sequence through `std::views::as_rvalue`, which makes each element reference an rvalue its collecting container moves from:

```cpp
#include <cstdint>
#include <ranges>
#include <vector>

namespace rasm::imaging {

struct Tile {
    std::uint32_t index;
    std::vector<float> pixels;
};

constexpr auto pixels_of(std::vector<Tile> tiles) -> std::vector<std::vector<float>> { return tiles | std::views::transform(&Tile::pixels) | std::views::as_rvalue | std::ranges::to<std::vector>(); }

}
```

`pixels_of(std::move(tiles))` hands each tile's buffer to the result with no pixel copied, and `pixels_of(tiles)` copies the tiles once at its call:
- Moving a container into a pipeline moves it into an `owning_view` whose elements still read as lvalues, so `std::move(tiles) | std::views::transform(&Tile::pixels)` copies each buffer
- `as_rvalue` over `const` elements yields `const T&&`, which binds the copy constructor, so a moving pipeline reads an owned, non-`const` sequence
- `append_range(source | std::views::as_rvalue)` moves elements into a vector already holding others

## [06]-[ANTI_PATTERNS]

| [INDEX] | [WRONG_FORM]                                                       | [CORRECT_FORM]                                            |
| :-----: | :----------------------------------------------------------------- | :-------------------------------------------------------- |
|  [01]   | Comparator lambda reading one member of each operand               | Member pointer projection                                 |
|  [02]   | Key computed per comparison, or index sort applied to second array | Key column computed once, `sort` over `zip(keys, values)` |
|  [03]   | `std::ranges::max` or `min` over range that can be empty           | `max_element` or `min_element` tested against `end()`     |
|  [04]   | `std::uint8_t` samples summed from `int` seed                      | Seed of sum's width (`std::uint64_t{0}`)                  |
|  [05]   | Variance from sum of squares less squared sum                      | Welford fold over aggregate                               |
|  [06]   | `filter` on `has_value`, then dereferencing `transform`            | `std::views::join` over optionals                         |
|  [07]   | `filter` reading costly `transform` in one pipeline                | Column collected once, then `std::erase_if`               |
|  [08]   | `erase(remove_if(...), end())`                                     | `std::erase_if`                                           |
|  [09]   | `filter`, `chunk_by`, or `split` view taken by `const&`            | View taken by value                                       |
|  [10]   | `std::move(container)` piped into views to move elements           | `std::views::as_rvalue`                                   |
|  [11]   | `std::istringstream` and `std::getline` splitting text             | `std::views::split`, pieces read as `std::string_view`    |
|  [12]   | `zip(iota(0UZ), range)` over sized range                           | `zip(indices(size(range)), range)`                        |
