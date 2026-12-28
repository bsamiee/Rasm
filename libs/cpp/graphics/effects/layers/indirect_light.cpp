#include "indirect_light.h"

#include <algorithm>
#include <bit>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <iterator>
#include <limits>
#include <ranges>
#include <utility>
#include <vector>

#include "graphics/imaging/analysis/pyramids.h"
#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hpp"
#include "graphics/shading/kernel.h"

namespace graphics::effects {

namespace {

using scheduling::as_role;
using scheduling::buffer;
using scheduling::Plan;
using scheduling::plane;
using scheduling::Record;
using scheduling::Resource;
using scheduling::within;

constexpr auto unbounded = std::numeric_limits<double>::max();
constexpr auto tile_halvings = 2U;
constexpr auto worth_skipping = 4.0F;

struct Cascade {
    scheduling_request request;
    std::uint32_t levels;
    std::uint32_t spacing;
    float interval;
    float falloff;

    auto probes(std::uint32_t side, std::uint32_t level) const -> std::uint32_t { return (side + (spacing << level) - 1U) / (spacing << level); }

    auto rays(std::uint32_t level) const -> scheduling_resource {
        const auto side = 2U << level;
        return plane(scheduling_format_rgba16_float, side * probes(request.width, level), side * probes(request.height, level));
    }

    auto reached(std::uint32_t level) const -> float { return interval * (std::exp2(2.0F * static_cast<float>(level)) - 1.0F) / 3.0F; }

    auto piece(std::uint32_t level) const -> effect_indirect_light_level {
        return {.spacing = static_cast<float>(spacing << level), .start = reached(level), .end = reached(level + 1U), .falloff = falloff, .side = 2U << level};
    }

    auto longest() const -> float { return reached(levels) - reached(levels - 1U); }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto cascade(const effect_indirect_light& light, const scheduling_request& request) -> Cascade {
    const auto spacing = std::max(light.spacing, 1U);
    const auto reach = std::max(std::min(light.reach, std::hypot(static_cast<float>(request.width), static_cast<float>(request.height))), 1.0F);
    const auto first = light.interval > 0.0F ? light.interval : static_cast<float>(spacing);
    const auto needed = std::ceil(0.5F * std::log2((3.0F * reach / first) + 1.0F));
    const auto most = light.levels > 0U ? light.levels : std::uint32_t{effect_indirect_light_level_limit};
    const auto levels = std::clamp(static_cast<std::uint32_t>(std::max(needed, 1.0F)), 1U, most);
    const auto fitted = 3.0F * reach / (std::exp2(2.0F * static_cast<float>(levels)) - 1.0F);
    return {.request = request, .levels = levels, .spacing = spacing, .interval = light.interval > 0.0F ? std::min(light.interval, fitted) : fitted, .falloff = light.falloff};
}

auto carried(const effect_indirect_light& light) -> std::expected<void, scheduling_refusal> {
    return within("reach", light.reach, std::numeric_limits<float>::min(), std::numeric_limits<double>::infinity())
        .and_then([&] { return within("falloff", light.falloff, 0.0, unbounded); })
        .and_then([&] { return within("interval", light.interval, 0.0, unbounded); })
        .and_then([&] { return within("levels", light.levels, 0.0, effect_indirect_light_level_limit); });
}

auto carried(const Cascade& cascade) -> std::expected<void, scheduling_refusal> {
    const auto widest = std::ranges::fold_left(std::views::indices(cascade.levels), 0U, [&](std::uint32_t held, std::uint32_t level) {
        const auto rays = cascade.rays(level);
        return std::max({held, rays.extent[0], rays.extent[1]});
    });
    const auto least = std::ceil(static_cast<double>(cascade.spacing) * widest / grid_longest_side);
    return widest <= grid_longest_side ? std::expected<void, scheduling_refusal>{} : within("spacing", cascade.spacing, least, 64.0);
}

auto occupancy(Plan& plan, const Cascade& cascade, Resource matter) -> Resource {
    const auto [width, height] = std::pair{cascade.request.width, cascade.request.height};
    auto tiles = plane(scheduling_format_rgba16_float, pyramid_level_side(width, tile_halvings), pyramid_level_side(height, tile_halvings));
    tiles.levels = std::min(static_cast<std::uint32_t>(std::bit_width(std::max(tiles.extent[0], tiles.extent[1]))), pyramid_tile_levels - tile_halvings + 1U);
    const auto greatest = plan.scratch(tiles);
    const auto totals = plan.scratch(buffer(pyramid_scratch_bytes(width, height), true));
    const auto written = [&](std::uint32_t step) {
        return scheduling_argument{
            .kind = scheduling_argument_kind_texture,
            .slot = (step + 1U) * tile_halvings,
            .resource = std::to_underlying(greatest),
            .access = scheduling_access_written,
            .level = (step * tile_halvings) + 1U
        };
    };
    std::vector<scheduling_argument> arguments{
        {.kind = scheduling_argument_kind_texture, .slot = pyramid_level_slots, .resource = std::to_underlying(matter)},
        {.kind = scheduling_argument_kind_buffer, .slot = 2U, .resource = std::to_underlying(totals), .access = scheduling_access_updated},
        {.kind = scheduling_argument_kind_memory, .slot = 0U, .size = pyramid_tile_bytes()}
    };
    std::ranges::transform(std::views::indices((tiles.levels + tile_halvings - 1U) / tile_halvings), std::back_inserter(arguments), written);
    plan.add({.function = "imaging_pyramid",
                 .grid = {pyramid_level_side(width, pyramid_tile_levels), pyramid_level_side(height, pyramid_tile_levels), 1U},
                 .unit = scheduling_unit_groups,
                 .group = {pyramid_tile_threads, pyramid_tile_threads, 1U}},
        std::move(arguments),
        {.records = {Record{Imaging_pyramid{.reduction = pyramid_reduction_greatest, .reading = pyramid_reading_picture, .restraint = 0.0F}}}});
    return greatest;
}

auto gathered(Plan& plan, const Cascade& cascade, Resource matter, Resource tiles, std::uint32_t level) -> Resource {
    const auto farther = level + 1U < cascade.levels ? gathered(plan, cascade, matter, tiles, level + 1U) : Resource::none;
    const auto piece = cascade.piece(level);
    const auto length = piece.end - piece.start;
    return plan.run({.function = "effect_indirect_light_rays", .weight = std::max(length, 1.0F)},
        cascade.rays(level),
        {.resources = {matter, length >= worth_skipping ? tiles : Resource::none, farther}, .records = {Record{piece}}});
}

auto planned(const effect_indirect_light& light, const scheduling_request& request) -> std::expected<Plan, scheduling_refusal> {
    const auto levels = cascade(light, request);
    return carried(light).and_then([&] { return carried(levels); }).transform([&] {
        Plan plan{request, effect_indirect_light_role_picture};
        const auto picture = [&](scheduling_format format) { return plane(format, request.width, request.height); };
        const auto supplied = [&](effect_indirect_light_role role) { return plan.supplied(role, picture(scheduling_format_any)); };
        const auto settings = Record{light};
        const auto scene = supplied(effect_indirect_light_role_scene);
        const auto walls = supplied(effect_indirect_light_role_walls);
        const auto matter = plan.run({.function = "effect_indirect_light_matter"},
            as_role(effect_indirect_light_role_matter, picture(scheduling_format_rgba16_float)),
            {.resources = {scene, supplied(effect_indirect_light_role_sources), walls}, .records = {settings}});
        const auto tiles = levels.longest() >= worth_skipping ? occupancy(plan, levels, matter) : Resource::none;
        const auto arriving = plan.run({.function = "effect_indirect_light_gather"},
            as_role(effect_indirect_light_role_light, picture(scheduling_format_rgba16_float)),
            {.resources = {matter, gathered(plan, levels, matter, tiles, 0U), supplied(effect_indirect_light_role_normals)}, .records = {settings}});
        plan.run(
            {.function = "effect_indirect_light_join"}, as_role(effect_indirect_light_role_picture, picture(scheduling_format_any)), {.resources = {scene, arriving, walls}, .records = {settings}});
        return plan;
    });
}

}

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

extern "C" auto effect_indirect_light_plan(const effect_indirect_light* light, const scheduling_request* request, void* storage, std::size_t size, scheduling_refusal* refusal) -> std::size_t {
    return graphics::scheduling::stated([&] { return graphics::effects::planned(*light, *request); }, storage, size, refusal);
}
