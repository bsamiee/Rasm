#pragma once

#include <algorithm>
#include <array>
#include <cstdint>
#include <iterator>
#include <optional>
#include <ranges>
#include <utility>
#include <vector>

#include "data/parameters/parameter.h"
#include "distance_transform.h"
#include "graphics/imaging/relief/padding.h"
#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hxx"
#include "graphics/shading/textures.h"

#pragma clang assume_nonnull begin

namespace graphics::imaging {

// --- [TYPES] ---------------------------------------------------------------------------

struct Chart_roles {
    std::uint32_t coverage;
    std::uint32_t numbers;
    std::uint32_t positions;
    std::uint32_t continuations;
};

struct Charts {
    scheduling::Resource coverage{};
    scheduling::Resource numbers{};
    scheduling::Resource positions{};
    scheduling::Resource rows{};
    scheduling::Resource sites{};
};

struct Nearest_sites {
    imaging_distance_transform transform;
    std::uint32_t width;
    std::uint32_t height;
    Charts charts;
    scheduling::Resource mask;
    scheduling::Resource offsets;
    scheduling::Resource storage;
    std::optional<std::uint16_t> within MEANING("Texels past which a site makes no difference, none where any may count");

    static auto of(scheduling::Plan& plan,
        const imaging_distance_transform& transform,
        scheduling::Resource mask,
        std::uint32_t width,
        std::uint32_t height,
        const Charts& charts = {},
        std::optional<std::uint16_t> within = {}) -> Nearest_sites {
        const auto sets = imaging_distance_sets(transform);
        const Nearest_sites made{
            .transform = transform,
            .width = width,
            .height = height,
            .charts = charts,
            .mask = mask,
            .offsets = plan.scratch(scheduling::buffer(std::uint64_t{sets} * width * height * sizeof(std::int16_t))),
            .storage = plan.scratch(room_for_sites(transform, width, height)),
            .within = within
        };
        made.add(plan, {.function = "imaging_distance_rows"}, {height, sets, 1U}, width, {scheduling::texture(0U, mask), scheduling::storage(0U, made.offsets, scheduling_access_written)}, false);
        made.add(plan,
            {.function = "imaging_distance_columns"},
            {width, sets, 1U},
            height,
            {scheduling::texture(0U, mask), scheduling::storage(0U, made.storage, scheduling_access_written), scheduling::storage(3U, made.offsets)},
            true);
        return made;
    }

    auto labels(scheduling::Plan& plan, const scheduling_resource& content) const -> scheduling::Resource {
        return plan.run({.function = "imaging_distance_sites"},
            content,
            {.resources = {storage}, .records = {scheduling::Record{transform}}, .reach = {std::from_range, std::views::repeat(scheduling::Reach{}, within ? 1 : 0)}});
    }

    auto field(scheduling::Plan& plan, const scheduling_resource& content) const -> scheduling::Resource {
        const auto shapes = transform.second == transform.first ? 1U : 2U;
        const bool antialiased = transform.antialiased != 0U;
        const auto edges = antialiased ? plan.scratch(scheduling::buffer(std::uint64_t{shapes} * width * height * sizeof(std::uint32_t))) : scheduling::Resource::none;
        const auto written = plan.result(content);
        std::ranges::for_each(std::views::indices(antialiased ? 1U : 0U), [&](std::uint32_t) {
            add(plan, {.function = "imaging_distance_edges"}, {width, height, shapes}, 1U, {scheduling::texture(0U, mask), scheduling::storage(0U, edges, scheduling_access_written)}, false);
        });
        add(plan,
            {.function = "imaging_distance_field"},
            {width, 2U, 1U},
            height,
            {scheduling::texture(0U, written, scheduling_access_written),
                scheduling::texture(2U, charts.positions),
                scheduling::storage(0U, plan.scratch(room_for_sites(transform, width, height)), scheduling_access_written),
                scheduling::storage(3U, offsets),
                scheduling::storage(4U, edges)},
            true);
        return written;
    }

private:
    static auto room_for_sites(const imaging_distance_transform& transform, std::uint32_t width, std::uint32_t height) -> scheduling_resource {
        return scheduling::buffer(std::uint64_t{imaging_distance_sets(transform)} * imaging_distance_laps(transform.down) * width * height * sizeof(std::uint32_t));
    }

    auto add(scheduling::Plan& plan, scheduling_pass pass, const std::array<std::uint32_t, 3>& grid, std::uint32_t steps, std::vector<scheduling_argument> arguments, bool down) const -> void {
        arguments.append_range(std::array{scheduling::texture(1U, charts.numbers), scheduling::storage(2U, charts.sites)});
        const auto along = static_cast<std::uint16_t>(within.value_or(0U) + 1U);
        const std::array<std::uint16_t, 2> reach{down ? std::uint16_t{1U} : along, down ? along : std::uint16_t{1U}};
        std::ranges::for_each(arguments | std::views::take(within ? arguments.size() : 0UZ), [&](scheduling_argument& argument) { std::ranges::copy(reach, std::begin(argument.reach)); });
        std::ranges::copy(grid, std::begin(pass.grid));
        pass.cut = scheduling_axis_flags_all;
        pass.weight = static_cast<float>(steps);
        plan.add(pass,
            std::move(arguments),
            {.records = {scheduling::Record{transform}},
                .constants = {
                    scheduling::constant(imaging_distance_constant_antialiased, transform.antialiased != 0U),
                    scheduling::constant(imaging_distance_constant_covered, charts.sites != scheduling::Resource::none)
                }});
    }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

constexpr auto texels_above(std::uint32_t channel, float threshold = 0.0F) -> imaging_distance_transform {
    return {.threshold = threshold, .first = 1U << channel, .across = shading_texture_wrap_clamp, .down = shading_texture_wrap_clamp, .texel_size = {1.0F, 1.0F}};
}

inline auto charted(scheduling::Plan& plan, const Chart_roles& roles, std::uint32_t count, const scheduling_request& request) -> Charts {
    constexpr auto opacity = 3U;
    const auto positions = plan.supplied(roles.positions);
    const auto coverage = plan.holds(roles.coverage) ? plan.supplied(roles.coverage) : positions;
    const auto rows = count > 0U ? plan.required(roles.continuations, scheduling::buffer(std::uint64_t{count} * sizeof(imaging_continuation))) : scheduling::Resource::none;
    const auto sites = coverage != scheduling::Resource::none ? Nearest_sites::of(plan, texels_above(opacity), coverage, request.width, request.height).storage : scheduling::Resource::none;
    std::ranges::for_each(std::views::indices(count > 0U ? 1U : 0U), [&](std::uint32_t) {
        plan.update({.function = "imaging_chart_sites", .grid = {count, 1U, 1U}, .cut = scheduling_axis_flags_all},
            sites,
            {.resources = {rows}, .records = {scheduling::Record{std::array{request.width, request.height}}}});
    });
    return {.coverage = coverage, .numbers = plan.supplied(roles.numbers), .positions = positions, .rows = rows, .sites = sites};
}

}

#pragma clang assume_nonnull end
