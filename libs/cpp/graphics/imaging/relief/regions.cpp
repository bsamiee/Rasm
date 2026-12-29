#include "regions.h"

#include <algorithm>
#include <array>
#include <concepts>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <functional>
#include <initializer_list>
#include <iterator>
#include <limits>
#include <ranges>
#include <utility>
#include <vector>

#include "domain.h"
#include "graphics/imaging/filters/distance_transform.h"
#include "graphics/imaging/filters/distance_transform.hxx"
#include "graphics/scheduling/ordering.hxx"
#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hxx"
#include "graphics/shading/textures.h"

using graphics::imaging::Chart_roles;
using graphics::imaging::charted;
using graphics::imaging::Nearest_sites;
using graphics::scheduling::as_role;
using graphics::scheduling::buffer;
using graphics::scheduling::constant;
using graphics::scheduling::every;
using graphics::scheduling::includes;
using graphics::scheduling::least_normal;
using graphics::scheduling::Plan;
using graphics::scheduling::Reads;
using graphics::scheduling::Record;
using graphics::scheduling::Resource;
using graphics::scheduling::sized;
using graphics::scheduling::stated;
using graphics::scheduling::storage;
using graphics::scheduling::supplies;
using graphics::scheduling::texture;
using graphics::scheduling::within;
using graphics::scheduling::within_limits;

namespace {

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [REFUSALS]

auto accepted(const imaging_region_search& asked, const scheduling_request& request) -> std::expected<void, scheduling_refusal> {
    constexpr auto longest = double{std::numeric_limits<std::int16_t>::max()};
    const bool measures = includes(request.wanted, imaging_region_role_distances);
    return every(sized(request, measures ? longest : double{imaging_relief_side}),
        within_limits(asked),
        measures ? within("rule.low", asked.rule.low, least_normal, 1.0) : std::expected<void, scheduling_refusal>{},
        supplies(request, imaging_region_role_positions, "positions", asked.continuations > 0U));
}

// --- [PASSES]

auto over(scheduling_pass pass, std::uint32_t across, std::uint32_t down = 1U, std::uint32_t weight = 1U) -> scheduling_pass {
    std::ranges::copy(std::array{across, down, 1U}, std::begin(pass.grid));
    pass.cut = scheduling_axis_flags_all;
    pass.weight = static_cast<float>(weight);
    return pass;
}

auto each_when(bool holds, std::invocable auto work) -> void {
    std::ranges::for_each(std::views::indices(holds ? 1U : 0U), [&](std::uint32_t) { std::invoke(work); });
}

// --- [REGIONS]

auto searched(const imaging_region_search& asked, const scheduling_request& request) -> Plan {
    constexpr auto texels_a_region = 16U;
    constexpr auto straight_lines = 2U;
    constexpr auto around = 9U;
    Plan plan{request, imaging_region_role_numbers};
    const auto [width, height] = std::array{request.width, request.height};
    const auto texels = width * height;
    auto rule = asked.rule;
    rule.capacity = std::min(texels + 1U, rule.capacity > 0U ? rule.capacity : texels / texels_a_region + 2U);
    const auto sides = std::max(width, height);
    const auto lines = rule.diagonal != 0U ? std::uint32_t{imaging_region_seam_lines} : straight_lines;
    const bool repeats = asked.domain.across == shading_texture_wrap_periodic || asked.domain.down == shading_texture_wrap_periodic;
    const auto held = [&](imaging_region_role role, const scheduling_resource& content, Resource made) { return plan.holds(role) ? plan.required(role, content) : made; };
    const auto scratch = [&](bool holds, std::uint64_t words, bool zeroed = false) { return holds ? plan.scratch(buffer(words * sizeof(std::uint32_t), zeroed)) : Resource::none; };

    const auto shaped = buffer(rule.capacity * sizeof(imaging_region));
    const auto picture = plan.required(imaging_region_role_values, plan.picture(scheduling_format_any));
    const auto values = texture(0U, picture);
    const auto elements = texture(1U, plan.supplied(imaging_region_role_elements));
    const auto labels = plan.scratch(plan.picture(scheduling_format_r32_uint));
    const auto counts = plan.result(imaging_region_role_counts, graphics::scheduling::counts(height));
    const auto regions = plan.result(imaging_region_role_regions, shaped);
    const Chart_roles roles{
        .coverage = imaging_region_role_coverage, .numbers = imaging_region_role_charts, .positions = imaging_region_role_positions, .continuations = imaging_region_role_continuations
    };
    const auto lies = charted(plan, roles, asked.continuations, request);
    const auto charts = texture(4U, lies.numbers);
    const auto positions = texture(5U, lies.positions);
    const bool meshed = lies.positions != Resource::none;
    const auto pieces = scratch(true, std::uint64_t{rule.capacity} * imaging_region_piece_words);
    const auto links = scratch(repeats, std::uint64_t{sides} * lines * imaging_region_link_words);
    const auto middles = scratch(meshed, std::uint64_t{rule.capacity} * imaging_region_middle_sums * 2U, true);
    const auto spreads = scratch(true, std::uint64_t{rule.capacity} * imaging_region_spread_sums * 2U, true);
    const Reads search{.records = {Record{rule}, Record{asked.domain}}};
    const auto ruled = [&](const scheduling_pass& pass, scheduling_access access, std::initializer_list<scheduling_argument> others) {
        std::vector arguments{values, elements, texture(2U, labels, access), texture(3U, lies.coverage), charts};
        arguments.append_range(others);
        plan.add(pass, std::move(arguments), search);
    };

    // --- [LABELS]

    ruled(over({.function = "region_runs"}, height, 1U, width), scheduling_access_written, {storage(2U, counts, scheduling_access_written)});
    ruled(over({.function = "region_joins"}, width, height), scheduling_access_updated, {});
    each_when(asked.continuations > 0U,
        [&] { ruled(over({.function = "region_continuations"}, asked.continuations, around), scheduling_access_updated, {storage(2U, lies.sites), storage(3U, lies.rows)}); });
    plan.add(over({.function = "region_roots"}, width, height), {texture(2U, labels, scheduling_access_updated), storage(2U, counts, scheduling_access_updated)}, search);
    const auto above = graphics::scheduling::summed(plan, counts, height);
    plan.add(over({.function = "region_numbers"}, height, 1U, width),
        {texture(2U, labels, scheduling_access_updated), storage(2U, above), storage(3U, pieces, scheduling_access_written), storage(5U, regions, scheduling_access_written)},
        search);

    // --- [SEAMS]

    const auto on_mesh = constant(imaging_region_constant_meshed, meshed);
    const auto joined = repeats ? scheduling_access_updated : scheduling_access_read;
    each_when(repeats, [&] {
        ruled(over({.function = "region_seams"}, sides, lines), scheduling_access_read, {positions, storage(3U, pieces, scheduling_access_updated), storage(4U, links, scheduling_access_written)});
    });
    each_when(repeats || meshed, [&] {
        plan.add(over({.function = "region_places"}, height, 1U, width),
            {texture(2U, labels), charts, positions, storage(3U, pieces, joined), storage(4U, links), storage(5U, regions, joined), storage(6U, middles, scheduling_access_updated)},
            {.records = search.records, .constants = {on_mesh, constant(imaging_region_constant_repeats, repeats)}});
    });

    // --- [MEASURES]

    const Reads measure{.records = search.records, .constants = {on_mesh}};
    plan.add(over({.function = "region_measures"}, height, 1U, width),
        {texture(2U, labels), charts, positions, storage(3U, pieces), storage(6U, middles), storage(7U, spreads, scheduling_access_updated)},
        measure);
    plan.add(over({.function = "region_shapes"}, rule.capacity),
        {texture(2U, labels),
            positions,
            storage(2U, above, scheduling_access_read, std::uint64_t{height} * sizeof(std::uint32_t)),
            storage(3U, pieces),
            storage(5U, regions, scheduling_access_updated),
            storage(6U, middles),
            storage(7U, spreads)},
        measure);

    // --- [TEXELS]

    const auto measured = held(imaging_region_role_regions, shaped, regions);
    const auto numbered = plan.result(imaging_region_role_numbers, plan.picture(scheduling_format_rgba32_uint));
    const auto name = [&](Resource target, Resource shapes) {
        plan.add(over({.function = "imaging_region_texels"}, width, height),
            {texture(0U, target, scheduling_access_written), texture(2U, labels), storage(3U, pieces), storage(5U, shapes), storage(6U, lies.sites)},
            {.constants = {constant(imaging_region_constant_measured, shapes != Resource::none), constant(imaging_region_constant_sites, lies.sites != Resource::none)}});
    };
    name(numbered, measured);
    name(plan.result(imaging_region_role_entries, plan.picture(scheduling_format_r32_uint)), Resource::none);
    const auto framed = [&](std::uint32_t slot, imaging_region_role role, scheduling_format format = scheduling_format_rgba32_float) {
        return texture(slot, plan.wants(role) ? plan.result(role, plan.picture(format)) : Resource::none, scheduling_access_written);
    };
    const bool measures = plan.wants(imaging_region_role_places) || plan.wants(imaging_region_role_cuts) || plan.wants(imaging_region_role_lifts);
    plan.add(over({.function = "region_frames"}, width, height),
        {framed(0U, imaging_region_role_places),
            framed(1U, imaging_region_role_cuts),
            framed(2U, imaging_region_role_lifts),
            framed(3U, imaging_region_role_indices, scheduling_format_r32_float),
            texture(4U, held(imaging_region_role_numbers, plan.picture(scheduling_format_any), numbered)),
            texture(5U, lies.numbers),
            texture(6U, lies.positions),
            storage(0U, measures ? measured : Resource::none)},
        {.records = {Record{asked.domain}, Record{asked.stock}}, .constants = {constant(imaging_region_constant_measured, measures)}});

    // --- [DISTANCES]

    const imaging_distance_transform edges{
        .threshold = rule.low,
        .first = 1U << rule.channel,
        .second = 1U << rule.channel,
        .complement = 1U,
        .across = asked.domain.across,
        .down = asked.domain.down,
        .texel_size = asked.domain.texel_size,
        .antialiased = 1U,
        .continuations = asked.continuations
    };
    each_when(plan.wants(imaging_region_role_distances), [&] {
        const auto distances = as_role(imaging_region_role_distances, plan.picture(scheduling_format_rgba32_float));
        plan.deliver(imaging_region_role_distances, Nearest_sites::of(plan, edges, picture, width, height, lies).field(plan, distances));
    });
    return plan;
}

}

// --- [INTERFACE]

extern "C" auto imaging_regions_plan(const imaging_region_search* search, const scheduling_request* request, void* _Nullable storage, std::size_t size, scheduling_refusal* _Nullable refusal) noexcept
    -> std::size_t {
    return stated([&] { return accepted(*search, *request).transform([&] { return searched(*search, *request); }); }, storage, size, refusal);
}
