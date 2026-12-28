#include "regions.h"

#include <algorithm>
#include <array>
#include <concepts>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <functional>
#include <initializer_list>
#include <limits>
#include <ranges>
#include <utility>
#include <vector>

#include "domain.h"
#include "graphics/imaging/filters/distance_transform.h"
#include "graphics/imaging/filters/distance_transform.hpp"
#include "graphics/scheduling/ordering.hpp"
#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hpp"
#include "graphics/shading/primitives.h"
#include "graphics/shading/textures.h"
#include "padding.h"

using graphics::imaging::Nearest_sites;
using graphics::scheduling::buffer;
using graphics::scheduling::every;
using graphics::scheduling::includes;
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

// --- [TYPES] ---------------------------------------------------------------------------

struct Charts {
    Resource coverage;
    Resource numbers;
    Resource positions;
    Resource rows;
    Resource sites;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [REFUSALS]

auto accepted(const imaging_outline& asked, const scheduling_request& request) -> std::expected<void, scheduling_refusal> {
    const auto limit = [](metal_wrap_mode_code wrap) static { return wrap == metal_wrap_mode_code_periodic ? double{relief_side / 2U} : double{std::numeric_limits<std::int16_t>::max()}; };
    const auto covers = includes(request.held, imaging_outline_role_positions) ? imaging_outline_role_positions : imaging_outline_role_coverage;
    return every(within("width", request.width, 1.0, limit(asked.domain.across)),
        within("height", request.height, 1.0, limit(asked.domain.down)),
        within_limits(asked),
        supplies(request, covers, "positions", asked.continuations > 0U));
}

auto accepted(const imaging_region_search& asked, const scheduling_request& request) -> std::expected<void, scheduling_refusal> {
    return every(sized(request, relief_side), within_limits(asked), supplies(request, imaging_region_role_positions, "positions", asked.continuations > 0U));
}

// --- [PASSES]

auto over(const char* function, std::uint32_t across, std::uint32_t down = 1U, std::uint32_t weight = 1U) -> scheduling_pass {
    return {.function = function, .grid = {across, down, 1U}, .cut = scheduling_axis_flags_all, .weight = static_cast<float>(weight)};
}

auto each_when(bool holds, std::invocable auto work) -> void {
    std::ranges::for_each(std::views::indices(holds ? 1U : 0U), [&](std::uint32_t) { std::invoke(work); });
}

auto charted(Plan& plan, const std::array<std::uint32_t, 4U>& roles, std::uint32_t count, const scheduling_request& request) -> Charts {
    constexpr imaging_distance_transform covered{.first = 1U << 3U, .across = metal_wrap_mode_code_clamp, .down = metal_wrap_mode_code_clamp, .texel_size = {1.0F, 1.0F}};
    const auto& [covers, numbers, points, continuations] = roles;
    const auto positions = plan.supplied(points);
    const auto coverage = plan.holds(covers) ? plan.supplied(covers) : positions;
    const auto rows = count > 0U ? plan.required(continuations, buffer(std::uint64_t{count} * sizeof(imaging_continuation))) : Resource::none;
    const auto sites = coverage != Resource::none ? Nearest_sites::of(plan, covered, coverage, request.width, request.height).storage : Resource::none;
    each_when(count > 0U, [&] { plan.update(over("imaging_chart_sites", count), sites, {.resources = {rows}, .records = {Record{std::array{request.width, request.height}}}}); });
    return {.coverage = coverage, .numbers = plan.supplied(numbers), .positions = positions, .rows = rows, .sites = sites};
}

// --- [OUTLINES]

auto drawn(const imaging_outline& asked, const scheduling_request& request) -> Plan {
    constexpr auto sides = 2U;
    Plan plan{request, imaging_outline_role_distance};
    const auto texels = std::uint64_t{request.width} * request.height;
    const auto scratch = [&](std::uint64_t bytes) { return plan.scratch(buffer(texels * bytes)); };
    const auto mask = plan.required(imaging_outline_role_mask, plan.picture(scheduling_format_any));
    const auto offsets = scratch(sides * sizeof(std::int16_t));
    const auto stack = scratch(imaging_distance_laps(asked.domain.down) * sizeof(std::uint32_t));
    const auto edges = scratch(sizeof(std::uint32_t));
    const auto distance = plan.result(imaging_outline_role_distance, plan.picture(scheduling_format_rgba32_float));
    const auto lies = charted(plan, {imaging_outline_role_coverage, imaging_outline_role_charts, imaging_outline_role_positions, imaging_outline_role_continuations}, asked.continuations, request);
    const auto charts = texture(2U, lies.numbers);
    const auto nearest = storage(5U, lies.sites);
    const Reads boundary{.records = {Record{asked.boundary}, Record{asked.domain}}};
    plan.add(over("boundary_edges", request.width, request.height), {texture(0U, mask), charts, storage(4U, edges, scheduling_access_written), nearest}, boundary);
    plan.add(over("boundary_rows", request.height, sides, request.width), {texture(0U, mask), charts, storage(2U, offsets, scheduling_access_written), nearest}, boundary);
    plan.add(over("boundary_distances", request.width, 1U, request.height),
        {texture(1U, distance, scheduling_access_written), charts, texture(3U, lies.positions), storage(2U, offsets), storage(3U, stack, scheduling_access_written), storage(4U, edges), nearest},
        boundary);
    return plan;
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
    const auto lines = rule.diagonal != 0U ? std::uint32_t{region_seam_lines} : straight_lines;
    const bool repeats = asked.domain.across == metal_wrap_mode_code_periodic || asked.domain.down == metal_wrap_mode_code_periodic;
    const auto held = [&](imaging_region_role role, const scheduling_resource& content, Resource made) { return plan.holds(role) ? plan.required(role, content) : made; };
    const auto scratch = [&](bool holds, std::uint64_t words, bool zeroed = false) { return holds ? plan.scratch(buffer(words * sizeof(std::uint32_t), zeroed)) : Resource::none; };

    const auto shaped = buffer(rule.capacity * sizeof(Region));
    const auto values = texture(0U, plan.required(imaging_region_role_values, plan.picture(scheduling_format_any)));
    const auto elements = texture(1U, plan.supplied(imaging_region_role_elements));
    const auto labels = plan.scratch(plan.picture(scheduling_format_r32_uint));
    const auto counts = plan.result(imaging_region_role_counts, graphics::scheduling::counts(height));
    const auto regions = plan.result(imaging_region_role_regions, shaped);
    const auto lies = charted(plan, {imaging_region_role_coverage, imaging_region_role_charts, imaging_region_role_positions, imaging_region_role_continuations}, asked.continuations, request);
    const auto charts = texture(4U, lies.numbers);
    const auto positions = texture(5U, lies.positions);
    const bool meshed = lies.positions != Resource::none;
    const auto pieces = scratch(true, std::uint64_t{rule.capacity} * region_piece_words);
    const auto links = scratch(repeats, std::uint64_t{sides} * lines * region_link_words);
    const auto middles = scratch(meshed, std::uint64_t{rule.capacity} * region_middle_sums * 2U, true);
    const auto spreads = scratch(true, std::uint64_t{rule.capacity} * region_spread_sums * 2U, true);
    const Reads search{.records = {Record{rule}, Record{asked.domain}}};
    const auto ruled = [&](const scheduling_pass& pass, scheduling_access access, std::initializer_list<scheduling_argument> others) {
        std::vector arguments{values, elements, texture(2U, labels, access), texture(3U, lies.coverage), charts};
        arguments.append_range(others);
        plan.add(pass, std::move(arguments), search);
    };

    // --- [LABELS]

    ruled(over("region_runs", height, 1U, width), scheduling_access_written, {storage(2U, counts, scheduling_access_written)});
    ruled(over("region_joins", width, height), scheduling_access_updated, {});
    each_when(asked.continuations > 0U, [&] { ruled(over("region_continuations", asked.continuations, around), scheduling_access_updated, {storage(2U, lies.sites), storage(3U, lies.rows)}); });
    plan.add(over("region_roots", width, height), {texture(2U, labels, scheduling_access_updated), storage(2U, counts, scheduling_access_updated)}, search);
    const auto above = graphics::scheduling::summed(plan, counts, height);
    plan.add(over("region_numbers", height, 1U, width),
        {texture(2U, labels, scheduling_access_updated), storage(2U, above), storage(3U, pieces, scheduling_access_written), storage(5U, regions, scheduling_access_written)},
        search);

    // --- [SEAMS]

    const auto joined = repeats ? scheduling_access_updated : scheduling_access_read;
    each_when(repeats,
        [&] { ruled(over("region_seams", sides, lines), scheduling_access_read, {positions, storage(3U, pieces, scheduling_access_updated), storage(4U, links, scheduling_access_written)}); });
    each_when(repeats || meshed, [&] {
        plan.add(over("region_places", height, 1U, width),
            {texture(2U, labels), charts, positions, storage(3U, pieces, joined), storage(4U, links), storage(5U, regions, joined), storage(6U, middles, scheduling_access_updated)},
            search);
    });

    // --- [MEASURES]

    plan.add(over("region_measures", height, 1U, width), {texture(2U, labels), charts, positions, storage(3U, pieces), storage(6U, middles), storage(7U, spreads, scheduling_access_updated)}, search);
    plan.add(over("region_shapes", rule.capacity),
        {texture(2U, labels),
            positions,
            storage(2U, above, scheduling_access_read, std::uint64_t{height} * sizeof(std::uint32_t)),
            storage(3U, pieces),
            storage(5U, regions, scheduling_access_updated),
            storage(6U, middles),
            storage(7U, spreads)},
        search);

    // --- [TEXELS]

    const auto measured = held(imaging_region_role_regions, shaped, regions);
    const auto numbered = plan.result(imaging_region_role_numbers, plan.picture(scheduling_format_rgba32_uint));
    const auto name = [&](Resource target, Resource shapes) {
        plan.add(
            over("imaging_region_texels", width, height), {texture(0U, target, scheduling_access_written), texture(2U, labels), storage(3U, pieces), storage(5U, shapes), storage(6U, lies.sites)});
    };
    name(numbered, measured);
    name(plan.result(imaging_region_role_entries, plan.picture(scheduling_format_r32_uint)), Resource::none);
    const auto framed = [&](std::uint32_t slot, imaging_region_role role, scheduling_format format = scheduling_format_rgba32_float) {
        return texture(slot, plan.wants(role) ? plan.result(role, plan.picture(format)) : Resource::none, scheduling_access_written);
    };
    const bool measures = plan.wants(imaging_region_role_places) || plan.wants(imaging_region_role_cuts) || plan.wants(imaging_region_role_lifts);
    plan.add(over("region_frames", width, height),
        {framed(0U, imaging_region_role_places),
            framed(1U, imaging_region_role_cuts),
            framed(2U, imaging_region_role_lifts),
            framed(3U, imaging_region_role_indices, scheduling_format_r32_float),
            texture(4U, held(imaging_region_role_numbers, plan.picture(scheduling_format_any), numbered)),
            texture(5U, lies.numbers),
            texture(6U, lies.positions),
            storage(0U, measures ? measured : Resource::none)},
        {.records = {Record{asked.domain}, Record{asked.stock}}});
    return plan;
}

}

// --- [INTERFACE]

extern "C" auto imaging_outline_plan(const imaging_outline* outline, const scheduling_request* request, void* _Nullable room, std::size_t size, scheduling_refusal* _Nullable refusal) noexcept
    -> std::size_t {
    return stated([&] { return accepted(*outline, *request).transform([&] { return drawn(*outline, *request); }); }, room, size, refusal);
}

extern "C" auto imaging_regions_plan(const imaging_region_search* search, const scheduling_request* request, void* _Nullable room, std::size_t size, scheduling_refusal* _Nullable refusal) noexcept
    -> std::size_t {
    return stated([&] { return accepted(*search, *request).transform([&] { return searched(*search, *request); }); }, room, size, refusal);
}
