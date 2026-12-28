#include "branches.h"

#include <simd/common.h>
#include <simd/geometry.h>
#include <simd/vector_make.h>
#include <simd/vector_types.h>

#include <algorithm>
#include <bit>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <functional>
#include <numeric>
#include <ranges>
#include <span>
#include <vector>

#include "graphics/shading/primitives.h"
#include "graphics/shading/random/hash.h"

namespace {

// --- [TYPES] ---------------------------------------------------------------------------

struct Sides {
    simd_float3 first;
    simd_float3 second;

    static auto of(simd_float3 along, simd_float3 facing) -> Sides {
        const auto free = simd_length_squared(facing) == 0.0F;
        const auto least = std::abs(along.x) < 0.6F ? simd_make_float3(1.0F, 0.0F, 0.0F) : simd_make_float3(0.0F, 1.0F, 0.0F);
        const auto across = simd_cross(free ? least : facing, along);
        const auto length = simd_length(across);
        const auto first = length > 0.0F ? across / length : simd_float3{};
        return {.first = first, .second = free ? simd_cross(along, first) : simd_float3{}};
    }
};

struct Bends {
    field_branch_bends held;
    std::uint32_t field;

    explicit Bends(const field_branch_bends& bends)
        : held{bends}, field{mixed_word(mixed_word(mixed_word(std::bit_cast<std::uint32_t>(bends.seed.seed)) ^ bends.seed.draw) ^ bends.seed.stream)} {}

    auto pieces() const -> std::uint32_t { return 1U << std::min(held.depth, 12U); }

    auto draw(std::uint32_t row, std::uint32_t node, std::uint32_t side) const -> float {
        const auto root = mixed_word(mixed_word(mixed_word(field ^ row) ^ node) ^ side);
        const auto knot = std::floor(held.drift);
        const auto share = held.drift - knot;
        const auto drawn = [&](float place) { return std::ldexp(static_cast<float>(mixed_word(root ^ static_cast<std::uint32_t>(static_cast<std::int32_t>(place))) >> 8U), -23) - 1.0F; };
        return std::lerp(drawn(knot), drawn(knot + 1.0F), share * share * (3.0F - (2.0F * share)));
    }

    auto sway(std::uint32_t row, std::uint32_t node, std::uint32_t side) const -> float {
        const auto halvings = std::views::indices(static_cast<std::uint32_t>(std::countr_zero(pieces())));
        return std::ranges::fold_left(halvings, 0.0F, [&](float held_so_far, std::uint32_t halving) {
            const auto half = pieces() >> (halving + 1U);
            const auto middle = (node / (2U * half) * (2U * half)) + half;
            const auto near = 1.0F - (std::abs(static_cast<float>(node) - static_cast<float>(middle)) / static_cast<float>(half));
            return near > 0.0F ? held_so_far + (near * held.displacement * std::pow(held.roughness, static_cast<float>(halving)) * draw(row, middle, side)) : held_so_far;
        });
    }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

template <typename Item>
auto records(Item* _Nullable first [[clang::lifetimebound]], std::size_t count) noexcept -> std::span<Item> {
#pragma clang unsafe_buffer_usage begin
    return {first, first != nullptr ? count : 0UZ};
#pragma clang unsafe_buffer_usage end
}

auto placed(packed_float3 position) -> simd_float3 { return simd_make_float3(position.x, position.y, position.z); }

auto packed(simd_float3 position) -> packed_float3 { return {position.x, position.y, position.z}; }

}

// --- [OPERATIONS] ----------------------------------------------------------------------

std::size_t field_branches_bend(const field_branch_station* _Nullable const stations,
    const std::size_t count,
    const field_branch_bends* _Nonnull const bends,
    field_branch_station* _Nullable const bent,
    const std::size_t capacity) noexcept {
    const auto given = records(stations, count);
    const Bends shape{*bends};
    const auto added = [&](const field_branch_station& station) { return station.parent > 0U ? std::size_t{shape.pieces()} : 1UZ; };
    std::vector<std::size_t> last(given.size());
    std::transform_inclusive_scan(given.begin(), given.end(), last.begin(), std::plus{}, added);
    const auto total = last.empty() ? 0UZ : last.back();
    const auto rows = records(bent, total <= capacity ? total : 0UZ);
    const auto facing = placed(bends->facing);

    const auto run = [&](std::size_t row) {
        const auto& to = given[row];
        const auto end = placed(to.position);
        const auto before = to.parent > 0U ? last[to.parent - 1U] : 0UZ;
        const auto start = to.parent > 0U ? placed(rows[before - 1U].position) : end;
        const auto way = end - start;
        const auto length = simd_length(way);
        const auto sides = Sides::of(length > 0.0F ? way / length : simd_float3{}, facing);
        const auto first = last[row] - added(to);
        const auto from = to.parent > 0U ? rows[before - 1U] : to;
        std::ranges::for_each(std::views::indices(added(to)), [&](std::size_t piece) {
            const auto node = static_cast<std::uint32_t>(piece + 1U);
            const auto share = static_cast<float>(node) / static_cast<float>(added(to));
            const auto ended = node == added(to);
            const auto number = static_cast<std::uint32_t>(row);
            const auto moved = length * ((shape.sway(number, node, 0U) * sides.first) + (shape.sway(number, node, 1U) * sides.second));
            const auto position = ended ? end : start + (share * way) + moved;
            const auto& behind = piece == 0U ? from : rows[first + piece - 1U];
            rows[first + piece] = {
                .position = packed(position),
                .radius = std::lerp(from.radius, to.radius, share),
                .distance = to.parent > 0U ? behind.distance + simd_length(position - placed(behind.position)) : to.distance,
                .arrival = std::lerp(from.arrival, to.arrival, share),
                .parent = static_cast<std::uint32_t>(piece > 0U ? first + piece : before),
                .order = to.order
            };
        });
    };
    std::ranges::for_each(std::views::indices(rows.empty() ? 0UZ : given.size()), run);
    return total;
}
