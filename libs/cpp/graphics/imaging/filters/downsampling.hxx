#pragma once

#ifdef __METAL_VERSION__
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/primitives.h"
#else
#include <algorithm>
#include <bit>
#include <cmath>
#include <cstdint>
#include <ranges>

#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hxx"
#include "graphics/shading/textures.h"

#include "downsampling.h"
#endif

#ifndef __METAL_VERSION__

#pragma clang assume_nonnull begin

namespace graphics::imaging {

// --- [OPERATIONS] ----------------------------------------------------------------------

constexpr auto level_of(scheduling_resource content, std::uint32_t level) -> scheduling_resource {
    content.extent[0] = std::max(content.extent[0] >> level, 1U);
    content.extent[1] = std::max(content.extent[1] >> level, 1U);
    content.levels = 1U;
    content.step = scheduling::step_at(content, level);
    return content;
}

constexpr auto most_levels(const scheduling_resource& content) -> std::uint32_t { return static_cast<std::uint32_t>(std::bit_width(std::max(content.extent[0], content.extent[1]))); }

inline auto halvings(const scheduling_resource& picture, float widest = 0.0F) {
    const auto available = static_cast<std::uint32_t>(std::bit_width(std::max(picture.extent[0], picture.extent[1]) - 1U)) + 1U;
    const auto to_middle = static_cast<std::uint32_t>(std::bit_width(static_cast<std::uint32_t>(std::ceil(0.5F * widest)) + 1U));
    return std::views::indices(widest > 0.0F ? std::min(available, to_middle) : available) | std::views::transform([picture](std::uint32_t times) { return scheduling::halved(picture, times); });
}

template <typename Level, typename Result = scheduling::Resource>
inline auto spread_levels(const Level& first, std::uint32_t count, const auto& gather, const auto& join, Result end = {}) -> Result {
    const auto spread = [&](this const auto& self, std::uint32_t level, const Level& fine) -> Result {
        const auto next = level + 1U;
        return join(level, fine, next < count ? self(next, gather(next, fine)) : end);
    };
    return spread(0U, first);
}

inline auto spread_light(scheduling::Plan& plan, scheduling::Resource first, const auto& levels, const auto& refine) -> scheduling::Resource {
    const auto gather = [&](std::uint32_t level, scheduling::Resource finer) {
        return plan.run({.function = "imaging_spread_reduced"}, levels[level], {.resources = {finer}, .reach = {scheduling::around(2U)}});
    };

    struct Joined {
        scheduling::Resource light;
        scheduling::Resource result;
    };

    const auto join = [&](std::uint32_t level, scheduling::Resource fine, Joined coarse) {
        const auto light = coarse.light == scheduling::Resource::none
                               ? fine
                               : plan.run({.function = "imaging_spread_joined"}, levels[level], {.resources = {fine, coarse.light}, .reach = {scheduling::around(1U), scheduling::around(1U)}});
        return Joined{.light = light, .result = refine(level, fine, light, coarse.result)};
    };
    return spread_levels(first, static_cast<std::uint32_t>(levels.size()), gather, join, Joined{}).result;
}

inline auto spread_light(scheduling::Plan& plan, scheduling::Resource first, const scheduling_resource& content, float widest = 0.0F) -> scheduling::Resource {
    return spread_light(plan, first, halvings(content, widest), [](std::uint32_t, scheduling::Resource, scheduling::Resource light, scheduling::Resource) static { return light; });
}

inline auto downsampled(scheduling::Plan& plan,
    scheduling::Resource picture,
    scheduling_resource content,
    std::uint32_t levels,
    imaging_downsample sampling = {.restraint = 1.0F, .across = shading_texture_wrap_mirror, .down = shading_texture_wrap_mirror},
    std::uint32_t restrained = 0U) -> scheduling::Resource {
    constexpr std::uint16_t farthest_tap = 3U;
    content.levels = std::clamp(levels, 1U, most_levels(content));
    const auto held = plan.scratch(content);
    std::ranges::for_each(std::views::indices(content.levels), [&](std::uint32_t level) {
        const auto extent = level_of(content, level);
        auto source = scheduling::texture(1U, level == 0U ? picture : held, scheduling_access_read, level);
        const auto reach = [](shading_texture_wrap wrap) static { return wrap == shading_texture_wrap_periodic ? std::uint16_t{} : std::uint16_t{farthest_tap + 1U}; };
        source.reach[0] = reach(sampling.across);
        source.reach[1] = reach(sampling.down);
        auto settings = sampling;
        settings.restraint = level < restrained ? sampling.restraint : 0.0F;
        plan.add(scheduling::Plan::spread_over({.function = "imaging_downsample"}, extent),
            {scheduling::texture(0U, held, scheduling_access_written, level + 1U), source},
            {.records = {scheduling::Record{settings}}});
    });
    return held;
}

}

#pragma clang assume_nonnull end

#else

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

#endif
