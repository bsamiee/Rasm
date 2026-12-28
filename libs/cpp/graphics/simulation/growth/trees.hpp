#pragma once

#include <algorithm>
#include <array>
#include <bit>
#include <cmath>
#include <concepts>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <functional>
#include <limits>
#include <optional>
#include <ranges>
#include <span>
#include <tuple>
#include <vector>

#include "data/outcomes/borrowed.hpp"
#include "data/outcomes/traversal.hpp"
#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hpp"
#include "graphics/shading/fields/paths.h"
#include "graphics/shading/random/hash.h"
#include "graphics/shading/vectors.h"
#include "graphics/simulation/domain.h"
#include "ground.h"

#pragma clang assume_nonnull begin

namespace graphics::simulation {

// --- [VECTORS] -------------------------------------------------------------------------

inline auto placed(packed_float3 position) -> simd_float3 { return simd_make_float3(position.x, position.y, position.z); }

inline auto unit(simd_float3 way) -> simd_float3 {
    const auto length = simd_length(way);
    return length > 0.0F ? way / length : simd_float3{};
}

inline auto cell_of(std::size_t number, simd_int3 counts) -> simd_int3 {
    const auto across = static_cast<std::size_t>(counts.x);
    const auto sheet = across * static_cast<std::size_t>(counts.y);
    return simd_make_int3(static_cast<std::int32_t>(number % across), static_cast<std::int32_t>(number % sheet / across), static_cast<std::int32_t>(number / sheet));
}

// --- [TYPES] ---------------------------------------------------------------------------

struct Draws {
    std::uint32_t field;

    explicit Draws(const metal_seed_parameters& seed)
        : field{keyed(std::bit_cast<std::uint32_t>(seed.seed), seed.draw, seed.stream)} {}

    static auto keyed(std::same_as<std::uint32_t> auto... words) -> std::uint32_t {
        return std::ranges::fold_left(std::array{words...}, 0x9E3779B9U, [](std::uint32_t held, std::uint32_t word) static { return mixed_word(held ^ word); });
    }

    auto operator()(std::same_as<std::uint32_t> auto... words) const -> float { return std::ldexp(static_cast<float>(keyed(field, words...) >> 8U), -24); }
};

struct Lattice {
    static constexpr auto axes = 3UZ;

    simd_float3 side;
    simd_int3 counts;
    simd_int3 repeating;

    auto total() const -> std::size_t { return static_cast<std::size_t>(counts.x) * static_cast<std::size_t>(counts.y) * static_cast<std::size_t>(counts.z); }

    auto cell(simd_float3 place) const -> simd_int3 { return simd_int(__builtin_elementwise_floor(place / side)); }

    auto row(simd_int3 cell) const -> std::optional<std::size_t> {
        const auto at = (repeating & (((cell % counts) + counts) % counts)) | (~repeating & cell);
        const auto lane = [&](std::size_t axis) { return static_cast<std::size_t>(at[axis]); };
        return simd_all((at >= 0) & (at < counts)) ? std::optional{lane(0U) + (static_cast<std::size_t>(counts.x) * (lane(1U) + (static_cast<std::size_t>(counts.y) * lane(2U))))} : std::nullopt;
    }
};

class Ground : public Lattice {
public:
    Ground(const simulation_growth_ground& stated, float step)
        : Lattice{lattice_of(stated, step)},
          origin_{placed(stated.domain.origin)},
          size_{placed(stated.domain.size)},
          period_{-simd_float(repeating) * size_},
          flat_{size_.z < step},
          openness_{data::outcomes::borrowed(stated.openness, total())},
          opening_{data::outcomes::borrowed(stated.opening, total())} {}

    auto size() const -> simd_float3 { return size_; }

    auto flat() const -> bool { return flat_; }

    auto walled() const -> bool { return !openness_.empty(); }

    auto laid(simd_float3 place) const -> simd_float3 { return flat_ ? simd_make_float3(place.x, place.y, 0.0F) : place; }

    auto within(packed_float3 place) const -> simd_float3 { return laid(placed(place) - origin_); }

    auto nearest(simd_float3 way) const -> simd_float3 { return way - (period_ * __builtin_elementwise_round(way / size_)); }

    auto middle(simd_int3 cell) const -> simd_float3 { return laid((simd_float(cell) + 0.5F) * side); }

    auto openness(simd_int3 cell) const -> float { return read(openness_, cell, 1.0F, 0.0F); }

    auto openness(simd_float3 place) const -> float { return openness(cell(place)); }

    auto opening(simd_float3 place) const -> float { return read(opening_, cell(place), 0.0F, std::numeric_limits<float>::infinity()); }

    auto clear(simd_float3 from, simd_float3 way) const -> bool {
        const auto start = from / side;
        const auto run = way / side;
        const auto first = cell(from);
        const auto crossed = simd_abs(cell(from + way) - first);
        const auto entered = [&](std::size_t axis, std::int32_t crossing) {
            const bool forward = run[axis] > 0.0F;
            const auto border = forward ? first[axis] + 1 + crossing : first[axis] - crossing;
            auto next = simd_int(__builtin_elementwise_floor(start + ((static_cast<float>(border) - start[axis]) / run[axis] * run)));
            next[axis] = forward ? border : border - 1;
            return openness(next) > 0.0F;
        };
        return openness(first) > 0.0F && std::ranges::all_of(std::views::indices(axes), [&](std::size_t axis) {
            return std::ranges::all_of(std::views::indices(+crossed[axis]), [&](std::int32_t crossing) { return entered(axis, crossing); });
        });
    }

private:
    static auto lattice_of(const simulation_growth_ground& stated, float step) -> Lattice {
        const auto size = placed(stated.domain.size);
        const bool flat = size.z < step;
        const bool celled = stated.openness != nullptr || stated.opening != nullptr;
        const auto count = [&](std::size_t axis) { return celled && (axis != 2U || !flat) ? static_cast<std::int32_t>(std::span{stated.cells}[axis]) : 1; };
        const auto repeats = [&](std::size_t axis) { return std::span{stated.domain.lower}[axis] == simulation_side_periodic && (axis != 2U || !flat) ? -1 : 0; };
        const auto counts = simd_make_int3(count(0U), count(1U), count(2U));
        return {.side = size / simd_float(counts), .counts = counts, .repeating = simd_make_int3(repeats(0U), repeats(1U), repeats(2U))};
    }

    auto read(std::span<const float> cells, simd_int3 cell, float unstated, float outside) const -> float {
        return row(cell).transform([&](std::size_t at) { return cells.empty() ? unstated : cells[at]; }).value_or(outside);
    }

    simd_float3 origin_;
    simd_float3 size_;
    simd_float3 period_;
    bool flat_;
    std::span<const float> openness_;
    std::span<const float> opening_;
};

class Buckets : Lattice {
public:
    Buckets(const Ground& ground, float reach)
        : Lattice{lattice_of(ground, reach)}, span_{(repeating & simd_min(counts, simd_make_int3(3, 3, 3))) | (~repeating & (1 - (2 * (counts > 1))))}, rows_(total()) {}

    auto add(simd_float3 place, std::uint32_t item) -> void { rows_[*row(held(place))].push_back(item); }

    auto near(simd_float3 place, std::invocable<std::uint32_t> auto visit) const -> void {
        const auto first = held(place) - (span_ / 2);
        std::ranges::for_each(std::views::indices(span_.x * span_.y * span_.z), [&](std::int32_t number) {
            const auto found = row(first + cell_of(static_cast<std::size_t>(number), span_));
            std::ranges::for_each(found.transform([&](std::size_t at) { return std::span{rows_[at]}; }).value_or(std::span<const std::uint32_t>{}), std::ref(visit));
        });
    }

private:
    static auto lattice_of(const Ground& ground, float reach) -> Lattice {
        const auto most = ground.flat() ? 2048 : 128;
        const auto counts = simd_clamp(simd_int(simd_min(ground.size() / reach, simd_make_float3(2048.0F, 2048.0F, 2048.0F))), simd_make_int3(1, 1, 1), simd_make_int3(most, most, most));
        return {.side = ground.size() / simd_float(counts), .counts = counts, .repeating = ground.repeating};
    }

    auto held(simd_float3 place) const -> simd_int3 {
        const auto at = cell(place);
        return (repeating & at) | (~repeating & simd_clamp(at, simd_make_int3(0, 0, 0), counts - 1));
    }

    simd_int3 span_;
    std::vector<std::vector<std::uint32_t>> rows_;
};

struct Grown {
    simd_float3 place;
    float distance;
    float arrival;
    std::uint32_t parent{field_none};
    bool struck{};
};

struct Stations {
    std::vector<field_branch_station> rows;

    auto write(std::span<std::byte> room) const -> std::size_t {
        const auto bytes = std::as_bytes(std::span{rows});
        std::ranges::copy(bytes.first(bytes.size() <= room.size() ? bytes.size() : 0UZ), room.begin());
        return rows.size();
    }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

inline auto bounded(const simulation_growth_ground& ground, float step, const simulation_growth_girth& girth) -> std::expected<void, scheduling_refusal> {
    const bool celled = ground.openness != nullptr || ground.opening != nullptr;
    const std::array sizes{ground.domain.size.x, ground.domain.size.y, ground.domain.size.z};
    return scheduling::each_row(std::views::zip(sizes, ground.cells, ground.domain.lower, ground.domain.upper), [&](const auto& axis, std::uint32_t row) {
        const auto& [size, cells, lower, upper] = axis;
        return scheduling::every(scheduling::within("ground.domain.size", size, row == 3U ? scheduling::least_normal : double{step}, scheduling::greatest_finite, row),
            scheduling::within("ground.cells", celled ? cells : 1U, 1U, 1U << 14U, row),
            scheduling::within("ground.domain.upper", (lower == simulation_side_periodic) != (upper == simulation_side_periodic), 0U, 0U, row));
    }).and_then([&] {
        return scheduling::every(scheduling::within("girth.tip", girth.tip, 0.0, scheduling::greatest_finite),
            scheduling::within("girth.widest", girth.widest, girth.tip, scheduling::greatest_finite),
            scheduling::within("girth.power", girth.power, 1.0, 8.0),
            scheduling::within("girth.thickening", girth.thickening, 0.0, 1.0));
    });
}

inline auto rowed(std::span<const Grown> grown, packed_float3 origin, const simulation_growth_girth& girth, float least) -> Stations {
    const auto nodes = std::views::indices(static_cast<std::uint32_t>(grown.size()));
    const auto starts = [&](std::uint32_t node) { return grown[node].parent == field_none; };

    // --- [WAYS]

    std::vector<float> reach(std::from_range, grown | std::views::transform(&Grown::distance));
    std::vector<bool> struck(std::from_range, grown | std::views::transform(&Grown::struck));
    std::vector<std::uint32_t> next(grown.size(), field_none);
    const auto leading = [&](std::uint32_t node) { return std::tuple{bool{struck[node]}, reach[node]}; };
    std::ranges::for_each(nodes | std::views::reverse | std::views::filter(std::not_fn(starts)), [&](std::uint32_t node) {
        const auto parent = grown[node].parent;
        next[parent] = next[parent] == field_none || leading(node) >= leading(next[parent]) ? node : next[parent];
        reach[parent] = std::max(reach[parent], reach[node]);
        struck[parent] = struck[parent] || struck[node];
    });
    const auto follows = [&](std::uint32_t node) { return !starts(node) && next[grown[node].parent] == node; };

    std::vector<bool> kept(grown.size());
    std::vector<std::uint32_t> order(grown.size());
    std::ranges::for_each(nodes, [&](std::uint32_t node) {
        const auto parent = grown[node].parent;
        const auto fork = [&] { return struck[node] || reach[node] - grown[parent].distance >= least; };
        kept[node] = starts(node) || (kept[parent] && (follows(node) || fork()));
        order[node] = starts(node) || struck[node] ? 0U : order[parent] + (follows(node) ? 0U : 1U);
    });

    // --- [RADII]

    std::vector<float> joined(grown.size());
    std::vector<float> radius(grown.size());
    std::ranges::for_each(nodes | std::views::reverse | std::views::filter([&](std::uint32_t node) { return bool{kept[node]}; }), [&](std::uint32_t node) {
        const auto parent = starts(node) ? node : grown[node].parent;
        radius[node] = joined[node] > 0.0F ? std::min(std::pow(joined[node], 1.0F / girth.power), girth.widest) : girth.tip;
        joined[parent] += std::pow(radius[node] + (girth.thickening * (grown[node].distance - grown[parent].distance)), girth.power);
    });

    // --- [ROWS]

    auto heads = nodes | std::views::filter([&](std::uint32_t node) { return kept[node] && !follows(node); }) | std::ranges::to<std::vector>();
    std::ranges::stable_sort(heads, {}, [&](std::uint32_t head) { return std::tuple{order[head], grown[head].arrival, head}; });
    Stations stations{};
    std::vector<std::uint32_t> numbers(grown.size());
    const auto write = [&](std::uint32_t node) {
        const auto& held = grown[node];
        const auto place = held.place + placed(origin);
        stations.rows.push_back(
            {.position = {place.x, place.y, place.z},
                .radius = radius[node],
                .distance = held.distance,
                .arrival = held.arrival,
                .parent = starts(node) ? 0U : numbers[held.parent],
                .order = order[node]});
        numbers[node] = static_cast<std::uint32_t>(stations.rows.size());
        return next[node];
    };
    std::ranges::for_each(heads, [&](std::uint32_t head) { data::outcomes::iterate(write(head), [&](std::uint32_t node) { return node != field_none ? std::optional{write(node)} : std::nullopt; }); });
    return stations;
}

}

#pragma clang assume_nonnull end
