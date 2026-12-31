#include "indirect_light.h"

#include <algorithm>
#include <cmath>
#include <cstdint>
#include <expected>
#include <ranges>

#include "graphics/imaging/analysis/pyramids.h"
#include "graphics/imaging/analysis/pyramids.hxx"
#include "graphics/imaging/filters/downsampling.hxx"
#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hxx"
#include "graphics/shading/kernel.h"

namespace graphics::effects {

namespace {

using scheduling::around;
using scheduling::as_role;
using scheduling::Plan;
using scheduling::plane;
using scheduling::Reach;
using scheduling::Record;
using scheduling::Resource;
using scheduling::standing_whole;
using scheduling::texels;
using scheduling::within;
using scheduling::within_limits;

// --- [VALUES] --------------------------------------------------------------------------

constexpr auto tile_halvings = std::uint32_t{effect_indirect_light_tile_halvings};
constexpr auto worth_skipping = 4.0F;

// --- [TYPES] ---------------------------------------------------------------------------

struct Cascade {
    scheduling_request request;
    std::uint32_t levels;
    std::uint32_t spacing;
    float interval;
    float falloff;

    auto rays(std::uint32_t level) const -> scheduling_resource {
        const auto step = spacing << level;
        const auto extent = [&](std::uint32_t length) { return (2U << level) * ((length + step - 1U) / step); };
        return standing_whole(plane(scheduling_format_rgba16_float, extent(request.width), extent(request.height)));
    }

    auto reached(std::uint32_t level) const -> float { return interval * (std::exp2(2.0F * static_cast<float>(level)) - 1.0F) / 3.0F; }

    auto piece(std::uint32_t level) const -> effect_indirect_light_level {
        return {.spacing = static_cast<float>(spacing << level), .start = reached(level), .end = reached(level + 1U), .falloff = falloff, .side = 2U << level};
    }

    auto longest() const -> float { return reached(levels) - reached(levels - 1U); }

    auto farthest() const -> Reach { return around(texels(reached(levels) + (2.0F * static_cast<float>(spacing << levels)))); }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto cascade(const effect_indirect_light& light, const scheduling_request& request) -> std::expected<Cascade, scheduling_refusal> {
    const auto spacing = std::max(light.spacing, 1U);
    const auto reach = std::max(std::min(light.reach, std::hypot(static_cast<float>(request.width), static_cast<float>(request.height))), 1.0F);
    const auto first = light.interval > 0.0F ? light.interval : static_cast<float>(spacing);
    const auto needed = std::ceil(0.5F * std::log2((3.0F * reach / first) + 1.0F));
    const auto most = light.levels > 0U ? light.levels : std::uint32_t{effect_indirect_light_level_limit};
    const auto levels = static_cast<std::uint32_t>(std::clamp(needed, 1.0F, static_cast<float>(most)));
    const auto fitted = 3.0F * reach / (std::exp2(2.0F * static_cast<float>(levels)) - 1.0F);
    const auto least = std::ceil(2.0 * std::max(request.width, request.height) / static_cast<double>(shading_grid_longest_side));
    return within("spacing", spacing, least, 64U).transform([&] {
        return Cascade{.request = request, .levels = levels, .spacing = spacing, .interval = light.interval > 0.0F ? std::min(light.interval, fitted) : fitted, .falloff = light.falloff};
    });
}

auto occupancy(Plan& plan, const Cascade& cascade, Resource matter) -> Resource {
    const auto content = plane(scheduling_format_rgba16_float, cascade.request.width, cascade.request.height);
    auto tiles = standing_whole(imaging::level_of(content, tile_halvings));
    tiles.levels = std::min(imaging::most_levels(tiles), imaging_pyramid_tile_levels - tile_halvings + 1U);
    const auto greatest = plan.scratch(tiles);
    const auto written = std::views::indices(tiles.levels)
                         | std::views::stride(tile_halvings)
                         | std::views::transform([greatest](std::uint32_t mip) { return imaging::Pyramid_level{.halvings = mip + tile_halvings, .target = greatest, .mip = mip}; });
    imaging::fill_levels(plan, matter, content, written, {.reduction = imaging_pyramid_reduction_greatest, .reading = imaging_pyramid_reading_picture, .restraint = 0.0F});
    return greatest;
}

auto gathered(Plan& plan, const Cascade& cascade, Resource matter) -> Resource {
    const auto tiles = cascade.longest() >= worth_skipping ? occupancy(plan, cascade, matter) : Resource::none;
    const auto reach = cascade.farthest();
    return std::ranges::fold_left(std::views::indices(cascade.levels) | std::views::reverse, Resource::none, [&](Resource farther, std::uint32_t level) {
        const auto piece = cascade.piece(level);
        const auto length = piece.end - piece.start;
        return plan.run({.function = "effect_indirect_light_rays", .weight = std::max(length, 1.0F), .block = cascade.spacing << level},
            cascade.rays(level),
            {.resources = {matter, length >= worth_skipping ? tiles : Resource::none, farther}, .records = {Record{piece}}, .reach = {reach}});
    });
}

auto planned(const effect_indirect_light& light, const scheduling_request& request) -> std::expected<Plan, scheduling_refusal> {
    const auto levels = [&] { return cascade(light, request); };
    return within_limits(light, light.reach, light.falloff, light.interval, light.levels).and_then(levels).transform([&](const Cascade& held) {
        Plan plan{request, effect_indirect_light_role_picture};
        const auto settings = Record{light};
        const auto scene = plan.supplied(effect_indirect_light_role_scene);
        const auto walls = plan.supplied(effect_indirect_light_role_walls);
        const auto matter = plan.run({.function = "effect_indirect_light_matter"},
            as_role(effect_indirect_light_role_matter, plan.picture(scheduling_format_rgba16_float)),
            {.resources = {scene, plan.supplied(effect_indirect_light_role_sources), walls}, .records = {settings}, .reach = {Reach{}}});
        const auto arriving = plan.run({.function = "effect_indirect_light_gather"},
            as_role(effect_indirect_light_role_light, plan.picture(scheduling_format_rgba16_float)),
            {.resources = {matter, gathered(plan, held, matter), plan.supplied(effect_indirect_light_role_normals)},
                .records = {settings},
                .reach = {around(static_cast<std::uint16_t>(2U * held.spacing))}});
        plan.output({.function = "effect_indirect_light_join"},
            as_role(effect_indirect_light_role_picture, plan.picture()),
            {.resources = {scene, arriving, walls}, .records = {settings}, .reach = {Reach{}}});
        return plan;
    });
}

}

SCHEDULING_PLAN(effect_indirect_light, effect_indirect_light, light)

}
