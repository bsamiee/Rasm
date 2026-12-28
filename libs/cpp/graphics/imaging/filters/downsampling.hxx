#pragma once

#ifdef __METAL_VERSION__
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/primitives.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

template <uint Side, typename Sample>
[[gnu::always_inline]] static inline auto spread_sum(const int2 first, const Sample sample) -> float4 {
    return fold(Steps<Side * Side>(), float4(0.0F), [&](const uint index, const float4 held) { return held + sample(first + int2(uint2(index % Side, index / Side))); });
}

template <typename Sample>
[[gnu::always_inline]] static inline auto spread_from(const float2 center, const Sample sample) -> float4 {
    const float2 at = center - 0.5F;
    const float2 share = metal::fract(at);
    const float4 sum = spread_sum<2U>(int2(0), [&](const int2 corner) {
        const float2 weight = metal::select(1.0F - share, share, corner != 0);
        return weight.x * weight.y * sample(int2(metal::floor(at)) + corner);
    });
    return float4(safe_div(sum.xyz, float3(sum.w)), sum.w);
}

#else
#include <algorithm>
#include <bit>
#include <cmath>
#include <cstdint>
#include <ranges>
#include <vector>

#include "downsampling.h"
#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hxx"

#pragma clang assume_nonnull begin

namespace graphics::imaging {

// --- [TYPES] ---------------------------------------------------------------------------

struct Spread {
    scheduling::Resource known;
    scheduling::Resource joined{known};
};

// --- [OPERATIONS] ----------------------------------------------------------------------

constexpr auto level_of(scheduling_resource content, std::uint32_t level) -> scheduling_resource {
    content.extent[0] = std::max(content.extent[0] >> level, 1U);
    content.extent[1] = std::max(content.extent[1] >> level, 1U);
    content.levels = 1U;
    content.step = scheduling::step_at(content, level);
    return content;
}

constexpr auto most_levels(const scheduling_resource& content) -> std::uint32_t { return static_cast<std::uint32_t>(std::bit_width(std::max(content.extent[0], content.extent[1]))); }

inline auto halvings(const scheduling_resource& picture) -> std::vector<scheduling_resource> {
    const auto count = static_cast<std::uint32_t>(std::bit_width(std::max(picture.extent[0], picture.extent[1]) - 1U)) + 1U;
    return std::views::indices(count) | std::views::transform([&](std::uint32_t times) { return scheduling::halved(picture, times); }) | std::ranges::to<std::vector>();
}

inline auto spread_levels(scheduling::Resource first, std::uint32_t count, std::uint32_t joins, const auto& gather, const auto& join) -> std::vector<Spread> {
    std::vector<Spread> levels(count, Spread{.known = first});
    std::ranges::for_each(std::views::iota(1U, count), [&](std::uint32_t level) { levels[level] = {.known = gather(level, levels[level - 1U].known)}; });
    std::ranges::for_each(std::views::indices(joins) | std::views::reverse,
        [&](std::uint32_t level) { levels[level].joined = join(level, levels[level].known, level + 1U < count ? levels[level + 1U].joined : scheduling::Resource::none); });
    return levels;
}

inline auto spread_light(scheduling::Plan& plan, scheduling::Resource first, const scheduling_resource& content, float widest = 0.0F) -> std::vector<Spread> {
    const auto levels = halvings(content);
    const auto available = static_cast<std::uint32_t>(levels.size());
    const auto to_middle = static_cast<std::uint32_t>(std::bit_width(static_cast<std::uint32_t>(std::ceil(0.5F * widest)) + 1U));
    const auto count = widest > 0.0F ? std::min(available, to_middle) : available;
    const auto gather = [&](std::uint32_t level, scheduling::Resource finer) {
        return plan.run({.function = "imaging_spread_reduced"}, levels[level], {.resources = {finer}, .reach = {scheduling::around(2U)}});
    };
    return spread_levels(first, count, count - 1U, gather, [&](std::uint32_t level, scheduling::Resource fine, scheduling::Resource coarse) {
        return plan.run({.function = "imaging_spread_joined"}, levels[level], {.resources = {fine, coarse}, .reach = {scheduling::around(1U), scheduling::around(1U)}});
    });
}

inline auto downsampled(
    scheduling::Plan& plan, scheduling::Resource picture, scheduling_resource content, std::uint32_t levels, std::uint32_t restrained = 0U, float restraint = 1.0F, std::uint32_t repeats = 0U)
    -> scheduling::Resource {
    constexpr std::uint16_t farthest_tap = 3U;
    content.levels = std::clamp(levels, 1U, most_levels(content));
    const auto held = plan.scratch(content);
    std::ranges::for_each(std::views::indices(content.levels), [&](std::uint32_t level) {
        const auto extent = level_of(content, level);
        auto source = scheduling::texture(1U, level == 0U ? picture : held, scheduling_access_read, level);
        std::ranges::fill(source.reach, std::uint16_t{farthest_tap + 1U});
        plan.add({.function = "imaging_downsample", .grid = {extent.extent[0], extent.extent[1], 1U}, .cut = scheduling_axis_flags_all},
            {scheduling::texture(0U, held, scheduling_access_written, level + 1U), source},
            {.records = {scheduling::Record{imaging_downsample{.restraint = level < restrained ? restraint : 0.0F, .repeats = repeats}}}});
    });
    return held;
}

}

#pragma clang assume_nonnull end
#endif
