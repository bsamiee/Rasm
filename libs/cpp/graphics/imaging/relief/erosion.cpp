#include "erosion.h"

#include <algorithm>
#include <array>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <initializer_list>
#include <limits>
#include <ranges>
#include <vector>

#include "domain.h"
#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hpp"

using graphics::scheduling::Plan;
using graphics::scheduling::plane;
using graphics::scheduling::Record;
using graphics::scheduling::Resource;
using graphics::scheduling::stated;
using graphics::scheduling::within;

namespace {

// --- [TYPES] ---------------------------------------------------------------------------

struct Ground {
    Resource state{};
    Resource soil{};
    Resource crust{};
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [REFUSALS]

auto accepted(const imaging_erosion& asked, const scheduling_request& request) -> std::expected<void, scheduling_refusal> {
    constexpr auto least = static_cast<double>(std::numeric_limits<float>::min());
    constexpr auto most = static_cast<double>(std::numeric_limits<float>::max());
    const auto& [domain, process] = asked;
    return within("width", request.width, 1.0, relief_side)
        .and_then([&] { return within("height", request.height, 1.0, relief_side); })
        .and_then([&] { return within("domain.texel_size.x", double{domain.texel_size.x}, least, most); })
        .and_then([&] { return within("domain.texel_size.y", double{domain.texel_size.y}, least, most); })
        .and_then([&] { return within("process.storm.storms", double{process.storm.storms}, 0.0, most); })
        .and_then([&] { return within("process.ground.travel", double{process.ground.travel}, least, most); });
}

// --- [LEVELS]

auto mean_texel(const Relief_domain& domain) -> float { return std::sqrt(domain.texel_size.x * domain.texel_size.y); }

auto steps_over(const imaging_erosion_ground& ground, float texel) -> std::uint32_t {
    return static_cast<std::uint32_t>(std::clamp(std::ceil(ground.travel / texel), 1.0F, static_cast<float>(relief_side)));
}

auto levels_over(const imaging_erosion& asked, std::uint32_t width, std::uint32_t height) -> imaging_erosion_levels {
    constexpr auto smallest_side = 8.0F;
    constexpr auto fewest_steps = 16.0F;
    const auto& [storm, ground] = asked.process;
    const auto texel = mean_texel(asked.domain);
    const auto halvings = [](float ratio, std::uint32_t least, std::uint32_t most) static { return std::clamp(ratio >= 2.0F ? static_cast<std::uint32_t>(std::ilogb(ratio)) : 0U, least, most); };
    const auto deepest = halvings(static_cast<float>(std::min(width, height)) / smallest_side, 0U, std::numeric_limits<std::uint32_t>::digits);
    const auto finest = halvings(ground.scale / texel, 0U, deepest);
    const auto coarsest = halvings(ground.travel / (fewest_steps * texel), finest, deepest);
    const auto travelled = std::ranges::fold_left(std::views::iota(finest, coarsest + 1U), 0.0F, [&](float sum, std::uint32_t level) {
        const auto size = std::ldexp(texel, static_cast<int>(level));
        return sum + static_cast<float>(steps_over(ground, size)) * size;
    });
    return {.finest = finest, .coarsest = coarsest, .dose = storm.storms / travelled};
}

// --- [PASSES]

auto eroded(const imaging_erosion& asked, const scheduling_request& request) -> Plan {
    Plan plan{request, imaging_erosion_role_ground};
    const auto [finest, coarsest, dose] = levels_over(asked, request.width, request.height);
    const auto across = [&](std::uint32_t level) { return std::max(request.width >> level, 1U); };
    const auto down = [&](std::uint32_t level) { return std::max(request.height >> level, 1U); };
    const auto image = [&](scheduling_format format, std::uint32_t level) { return plane(format, across(level), down(level)); };
    const auto over = [&](std::uint32_t level) {
        const auto& texel = asked.domain.texel_size;
        return Relief_domain{
            .texel_size = {texel.x * static_cast<float>(request.width) / static_cast<float>(across(level)), texel.y * static_cast<float>(request.height) / static_cast<float>(down(level))},
            .across = asked.domain.across,
            .down = asked.domain.down
        };
    };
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
    const auto bed = given(imaging_erosion_role_bed);
    const auto sources = given(imaging_erosion_role_sources);
    const auto sky = given(imaging_erosion_role_sky);
    const auto loose = given(imaging_erosion_role_loose);
    const auto grains = given(imaging_erosion_role_grains);
    const auto damp = given(imaging_erosion_role_damp);
    const bool soils = plan.wants(imaging_erosion_role_soil);
    const bool crusts = plan.wants(imaging_erosion_role_crust);

    // --- [ARRIVAL]

    const auto fallen = [&](Resource finer, std::uint32_t level) {
        const auto arrival = plan.scratch(image(scheduling_format_rgba16_float, level));
        pass("imaging_erosion_arrival", level, {arrival}, {heights, sky, finer});
        return arrival;
    };
    std::vector<Resource> arrivals{};
    std::ranges::for_each(std::views::indices(coarsest + 1U), [&](std::uint32_t level) { arrivals.push_back(fallen(level > 0U ? arrivals.back() : Resource::none, level)); });

    // --- [STORM]

    const auto laid = [&](std::uint32_t level) {
        return Ground{.state = plan.scratch(image(scheduling_format_rgba32_float, level)), .soil = plan.scratch(image(scheduling_format_rgba16_float, level)), .crust = when(crusts, [&] {
                          return plan.scratch(image(scheduling_format_rgba32_float, level));
                      })};
    };
    const auto soil = when(soils, [&] { return plan.result(imaging_erosion_role_soil, image(scheduling_format_rgba16_float, finest)); });
    const auto runoff = plan.result(imaging_erosion_role_runoff, image(scheduling_format_rg16_float, finest));
    const auto begun = [&](const Ground& target, const Ground& coarse, std::uint32_t level) {
        pass("imaging_erosion_begin", level, {target.state, target.soil, target.crust}, {heights, coarse.state, loose, coarse.soil, grains, damp, coarse.crust});
        return target;
    };
    const auto stormed = [&](const Ground& coarse, std::uint32_t level) {
        const std::array grounds{laid(level), laid(level)};
        const auto shares = plan.scratch(image(scheduling_format_rgba16_float, level));
        const auto steps = steps_over(asked.process.ground, mean_texel(over(level)));
        return std::ranges::fold_left(std::views::indices(steps), begun(grounds[0], coarse, level), [&](const Ground& held, std::uint32_t step) {
            const bool last = level == finest && step + 1U == steps;
            auto next = grounds[(step + 1U) % 2U];
            next.soil = last && soils ? soil : next.soil;
            pass("imaging_erosion_shares", level, {shares}, {held.state, arrivals[level]});
            pass("imaging_erosion_step",
                level,
                {next.state, next.soil, next.crust, last ? runoff : Resource::none},
                {held.state, shares, arrivals[level], hardness, pores, supply, held.soil, bed, held.crust, sources});
            return next;
        });
    };
    const auto ended = std::ranges::fold_left(std::views::iota(finest, coarsest + 1U) | std::views::reverse, Ground{}, stormed);

    // --- [REST]

    const auto whole = plan.result(imaging_erosion_role_ground, image(scheduling_format_rgba32_float, 0U));
    const auto rested = finest > 0U ? plan.scratch(image(scheduling_format_rgba32_float, finest)) : whole;
    pass("imaging_erosion_settled", finest, {rested, when(crusts, [&] { return plan.result(imaging_erosion_role_crust, image(scheduling_format_rg32_float, finest)); })}, {ended.state, ended.crust});
    std::ranges::for_each(std::views::indices(std::min(finest, 1U)), [&](std::uint32_t level) { begun({.state = whole}, {.state = rested}, level); });
    return plan;
}

}

// --- [EXPORTS] -------------------------------------------------------------------------

imaging_erosion_levels imaging_erosion_levels_of(const imaging_erosion* const erosion, const std::uint32_t width, const std::uint32_t height) noexcept { return levels_over(*erosion, width, height); }

size_t imaging_erosion_plan(
    const imaging_erosion* const erosion, const scheduling_request* const request, void* _Nullable const storage, const size_t size, scheduling_refusal* _Nullable const refusal) noexcept {
    return stated([&] { return accepted(*erosion, *request).transform([&] { return eroded(*erosion, *request); }); }, storage, size, refusal);
}
