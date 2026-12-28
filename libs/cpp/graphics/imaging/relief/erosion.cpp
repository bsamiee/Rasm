#include "erosion.h"

#include <algorithm>
#include <array>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <functional>
#include <initializer_list>
#include <limits>
#include <ranges>

#include "domain.h"
#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hpp"
#include "outlines.h"

using graphics::scheduling::buffer;
using graphics::scheduling::every;
using graphics::scheduling::greatest_finite;
using graphics::scheduling::least_normal;
using graphics::scheduling::Plan;
using graphics::scheduling::plane;
using graphics::scheduling::Record;
using graphics::scheduling::Resource;
using graphics::scheduling::sized;
using graphics::scheduling::stated;
using graphics::scheduling::within;

namespace {

// --- [TYPES] ---------------------------------------------------------------------------

struct Ground {
    Resource state{};
    Resource soil{};
    Resource crust{};
    Resource airborne{};
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [REFUSALS]

auto accepted(const imaging_erosion& asked, const scheduling_request& request) -> std::expected<void, scheduling_refusal> {
    const auto& [domain, process, continuations] = asked;
    return every(sized(request, relief_side),
        within("domain.texel_size.x", double{domain.texel_size.x}, least_normal, greatest_finite),
        within("domain.texel_size.y", double{domain.texel_size.y}, least_normal, greatest_finite),
        within("process.storm.storms", double{process.storm.storms}, 0.0, greatest_finite),
        within("process.ground.travel", double{process.ground.travel}, least_normal, greatest_finite));
}

// --- [PASSES]

auto eroded(const imaging_erosion& asked, const scheduling_request& request) -> Plan {
    constexpr auto smallest_side = 8.0F;
    constexpr auto fewest_steps = 16.0F;
    Plan plan{request, imaging_erosion_role_ground};
    const auto& [storm, bed] = asked.process;
    const auto across = [&](std::uint32_t level) { return std::max(request.width >> level, 1U); };
    const auto down = [&](std::uint32_t level) { return std::max(request.height >> level, 1U); };
    const auto image = [&](scheduling_format format, std::uint32_t level) { return plane(format, across(level), down(level)); };

    // --- [LEVELS]

    const auto over = [&](std::uint32_t level) {
        const auto& texel = asked.domain.texel_size;
        return Relief_domain{
            .texel_size = {texel.x * static_cast<float>(request.width) / static_cast<float>(across(level)), texel.y * static_cast<float>(request.height) / static_cast<float>(down(level))},
            .across = asked.domain.across,
            .down = asked.domain.down
        };
    };
    const auto length = [&](std::uint32_t level) { return std::sqrt(over(level).texel_size.x * over(level).texel_size.y); };
    const auto steps = [&](std::uint32_t level) { return static_cast<std::uint32_t>(std::clamp(std::ceil(bed.travel / length(level)), 1.0F, static_cast<float>(relief_side))); };
    const auto halvings = [](float ratio, std::uint32_t least, std::uint32_t most) static { return std::clamp(ratio >= 2.0F ? static_cast<std::uint32_t>(std::ilogb(ratio)) : 0U, least, most); };
    const auto deepest = halvings(static_cast<float>(std::min(request.width, request.height)) / smallest_side, 0U, std::numeric_limits<std::uint32_t>::digits);
    const auto finest = halvings(bed.scale / length(0U), 0U, deepest);
    const auto coarsest = halvings(bed.travel / (fewest_steps * length(0U)), finest, deepest);
    const auto levels = std::views::iota(finest, coarsest + 1U);
    const auto run = [&](std::uint32_t level) { return static_cast<float>(steps(level)) * length(level); };
    const std::array dose{storm.storms / std::ranges::fold_left(levels | std::views::transform(run), 0.0F, std::plus{}), storm.storms / run(finest)};

    // --- [INPUTS]

    const auto pass = [&](const char* function, std::uint32_t level, std::initializer_list<Resource> written, std::initializer_list<Resource> read) {
        plan.update({.function = function, .grid = {across(level), down(level), 1U}, .cut = scheduling_axis_flags_all},
            written,
            {.resources = read, .records = {Record{asked.process}, Record{over(level)}, Record{dose}}},
            scheduling_access_written);
    };
    const auto given = [&](imaging_erosion_role role) { return plan.supplied(role, image(scheduling_format_any, 0U)); };
    const auto when = [](bool holds, auto make) { return holds ? make() : Resource::none; };
    const auto heights = given(imaging_erosion_role_levels);
    const auto hardness = given(imaging_erosion_role_hardness);
    const auto pores = given(imaging_erosion_role_pores);
    const auto supply = given(imaging_erosion_role_supply);
    const auto colors = given(imaging_erosion_role_bed);
    const auto sources = given(imaging_erosion_role_sources);
    const auto sky = given(imaging_erosion_role_sky);
    const auto loose = given(imaging_erosion_role_loose);
    const auto grains = given(imaging_erosion_role_grains);
    const auto damp = given(imaging_erosion_role_damp);
    const auto facing = given(imaging_erosion_role_facing);
    const auto charts = given(imaging_erosion_role_charts);
    const auto rows = when(asked.continuations > 0U, [&] { return plan.required(imaging_erosion_role_continuations, buffer(std::uint64_t{asked.continuations} * sizeof(imaging_continuation))); });
    const bool soils = plan.wants(imaging_erosion_role_soil);
    const bool crusts = plan.wants(imaging_erosion_role_crust) || plan.holds(imaging_erosion_role_sources);
    const bool windy = storm.push.x != 0.0F || storm.push.y != 0.0F;

    // --- [CHARTS]

    const auto linked = [&](std::uint32_t level) {
        const auto found = plan.scratch(buffer(std::uint64_t{2U * sizeof(std::uint32_t)} * across(level) * down(level), true));
        std::ranges::for_each(std::views::indices(std::min(asked.continuations, 1U)), [&](std::uint32_t) {
            plan.update({.function = "imaging_erosion_continued", .grid = {asked.continuations, 1U, 1U}, .cut = scheduling_axis_flags_all},
                found,
                {.resources = {rows}, .records = {Record{std::array{request.width, request.height, across(level), down(level)}}}});
        });
        const auto links = plan.scratch(image(scheduling_format_rgba32_uint, level));
        pass("imaging_erosion_links", level, {links}, {charts, found});
        return links;
    };

    // --- [STORM]

    const auto soil = when(soils, [&] { return plan.result(imaging_erosion_role_soil, image(scheduling_format_rgba16_float, finest)); });
    const auto runoff = plan.result(imaging_erosion_role_runoff, image(scheduling_format_rg16_float, finest));
    const auto begun = [&](const Ground& target, const Ground& coarse, Resource links, std::uint32_t level) {
        pass("imaging_erosion_begin", level, {target.state, target.soil, target.crust}, {heights, coarse.state, loose, coarse.soil, grains, damp, links});
        return Ground{.state = target.state, .soil = target.soil, .crust = target.crust, .airborne = coarse.airborne};
    };
    const auto stormed = [&](const Ground& coarse, std::uint32_t level) {
        const auto pair = [&](bool holds, scheduling_format format) {
            const auto made = [&] { return when(holds, [&] { return plan.scratch(image(format, level)); }); };
            return std::array{made(), made()};
        };
        const auto states = pair(true, scheduling_format_rgba32_float);
        const auto matters = pair(soils, scheduling_format_rgba16_float);
        const auto salts = pair(crusts && level == finest, scheduling_format_rgba32_float);
        const auto airs = pair(windy, scheduling_format_r32_float);
        const auto shares = plan.scratch(image(scheduling_format_rgba16_float, level));
        const auto arrival = plan.scratch(image(scheduling_format_rgba16_float, level));
        const auto stance = plan.scratch(image(scheduling_format_rgba16_float, level));
        const auto links = when(plan.holds(imaging_erosion_role_charts), [&] { return linked(level); });
        pass("imaging_erosion_arrival", level, {arrival, stance}, {heights, sky, supply, facing, links});
        const auto other = [](const std::array<Resource, 2U>& planes, Resource held) static { return planes[held == planes[0] ? 1U : 0U]; };
        const auto blown = [&](const Ground& held) {
            const Ground next{.state = other(states, held.state), .soil = held.soil, .crust = held.crust, .airborne = other(airs, held.airborne)};
            pass("imaging_erosion_saltation", level, {next.state, next.airborne}, {held.state, held.airborne, arrival, links});
            return next;
        };
        const Ground start{.state = states[0], .soil = matters[0], .crust = salts[0]};
        return std::ranges::fold_left(std::views::indices(steps(level)), begun(start, coarse, links, level), [&](const Ground& before, std::uint32_t step) {
            const bool last = level == finest && step + 1U == steps(level);
            const auto held = windy ? blown(before) : before;
            const Ground next{.state = other(states, held.state), .soil = last ? soil : other(matters, held.soil), .crust = other(salts, held.crust), .airborne = held.airborne};
            pass("imaging_erosion_shares", level, {shares}, {held.state, stance, links});
            pass("imaging_erosion_step",
                level,
                {next.state, next.soil, next.crust, last ? runoff : Resource::none},
                {held.state, shares, arrival, hardness, pores, held.soil, colors, held.crust, sources, stance, links});
            return next;
        });
    };
    const auto ended = std::ranges::fold_left(levels | std::views::reverse, Ground{}, stormed);

    // --- [REST]

    const auto whole = plan.result(imaging_erosion_role_ground, image(scheduling_format_rgba32_float, 0U));
    const auto rested = finest > 0U ? plan.scratch(image(scheduling_format_rgba32_float, finest)) : whole;
    pass("imaging_erosion_settled",
        finest,
        {rested, when(plan.wants(imaging_erosion_role_crust), [&] { return plan.result(imaging_erosion_role_crust, image(scheduling_format_rg32_float, finest)); })},
        {ended.state, ended.crust});
    std::ranges::for_each(std::views::indices(std::min(finest, 1U)), [&](std::uint32_t level) { begun({.state = whole}, {.state = rested}, Resource::none, level); });
    return plan;
}

}

// --- [EXPORTS] -------------------------------------------------------------------------

size_t imaging_erosion_plan(
    const imaging_erosion* const erosion, const scheduling_request* const request, void* _Nullable const storage, const size_t size, scheduling_refusal* _Nullable const refusal) noexcept {
    return stated([&] { return accepted(*erosion, *request).transform([&] { return eroded(*erosion, *request); }); }, storage, size, refusal);
}
