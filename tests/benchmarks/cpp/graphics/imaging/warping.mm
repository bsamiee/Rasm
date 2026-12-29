#include <benchmark/state.h>

#include <algorithm>
#include <array>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <ranges>
#include <span>
#include <vector>

#include "graphics/imaging/color/measures.h"
#include "graphics/imaging/warping/pixel_sort.h"
#include "graphics/imaging/warping/strokes.h"
#include "metal/runner.hxx"
#include "workloads.hxx"

namespace bench::imaging {

namespace {

// --- [VALUES] --------------------------------------------------------------------------

constexpr std::array<std::int64_t, 3> stroke_counts{1, 64, 8192};
constexpr std::array scans{frames.front(), Extent{.width = 16'384U, .height = 16'384U}};

// --- [BENCHMARKS] ----------------------------------------------------------------------

auto brushed(const benchmark::State& state) -> Work {
    const auto [width, height] = extent_of(state);
    const auto count = static_cast<std::uint32_t>(state.range(2));
    const auto laid = [count](std::uint32_t stroke) {
        const float along = (static_cast<float>(stroke) + 0.5F) / static_cast<float>(count);
        const float angle = 2.3999632F * static_cast<float>(stroke);
        return imaging_warp_stroke{
            .center = {0.5F + (0.45F * std::sqrt(along) * std::cos(angle)), 0.5F + (0.45F * std::sqrt(along) * std::sin(angle))}, .travel = {0.01F, -0.01F}, .radius = 0.05F, .falloff = 2.0F
        };
    };
    return {
        .plan =
            {imaging_warp_strokes_plan,
                std::views::indices(count) | std::views::transform(laid) | std::ranges::to<std::vector>(),
                [width, height](const std::vector<imaging_warp_stroke>& strokes) {
                    return imaging_warp_brushing{.work = {.width = width, .height = height, .count = static_cast<std::uint32_t>(strokes.size()), .kept = 1.0F}, .strokes = strokes.data()};
                }},
        .given = {},
        .wanted = imaging_warp_strokes_role_offsets,
        .expected = [](std::span<const Texel> texels) static {
            return float{texels.front().lanes[0]} == 0.0F && std::ranges::any_of(texels, [](const Texel& texel) static { return std::abs(float{texel.lanes[0]}) > 0.001F; });
        }
    };
}

auto sorted(const benchmark::State&) -> Work {
    static constexpr auto grains = 101U;
    static constexpr auto steps = 128.0F;
    const auto grain = [](std::uint32_t x, std::uint32_t y) static { return gray(static_cast<float>((37U * x + 53U * y) % grains) / steps); };
    return {
        .plan = {imaging_sort_plan, imaging_sort{.spans = {.measure = imaging_measure_light, .light = {.rgb = {.x = 0.25F, .y = 0.5F, .z = 0.25F}}, .low = 0.0F, .high = 1.0F, .share = 1.0F}}},
        .given = {{.role = imaging_sort_role_scene, .content = grain}},
        .wanted = imaging_sort_role_picture,
        .expected = [](std::span<const Texel> texels) static {
            std::array<std::size_t, grains> held{};
            std::ranges::for_each(texels, [&](const Texel& texel) { ++held[static_cast<std::size_t>(std::clamp(float{texel.lanes[0]} * steps, 0.0F, static_cast<float>(grains - 1U)))]; });
            const auto [least, most] = std::ranges::minmax(held);
            return most - least <= texels.size() / 1000U && std::ranges::is_sorted(texels.first(1024U), {}, [](const Texel& texel) static { return texel.lanes[0]; });
        }
    };
}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

auto register_warping() -> void {
    register_plan("imaging/warping/strokes", brushed, frame, Parameter{.name = "strokes", .values = stroke_counts});
    register_plan("imaging/warping/sort", sorted, scans);
}

}
