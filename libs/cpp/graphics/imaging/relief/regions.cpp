#include "regions.h"

#include <algorithm>
#include <array>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <initializer_list>
#include <limits>
#include <optional>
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
using graphics::scheduling::as_role;
using graphics::scheduling::buffer;
using graphics::scheduling::every;
using graphics::scheduling::greatest_finite;
using graphics::scheduling::least_normal;
using graphics::scheduling::Plan;
using graphics::scheduling::plane;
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

struct Followed_charts {
    Resource sites;
    Resource rows;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [REFUSALS]

auto accepted(const Relief_domain& domain, const scheduling_request& request) -> std::expected<void, scheduling_refusal> {
    return every(sized(request, relief_side),
        within("domain.texel_size.x", double{domain.texel_size.x}, least_normal, greatest_finite),
        within("domain.texel_size.y", double{domain.texel_size.y}, least_normal, greatest_finite));
}

auto accepted(const imaging_outline& asked, const scheduling_request& request) -> std::expected<void, scheduling_refusal> {
    const auto limit = [](metal_wrap_mode_code wrap) static { return wrap == metal_wrap_mode_code_periodic ? double{relief_side / 2U} : double{std::numeric_limits<std::int16_t>::max()}; };
    return every(accepted(asked.domain, request),
        within("width", request.width, 1.0, limit(asked.domain.across)),
        within("height", request.height, 1.0, limit(asked.domain.down)),
        within_limits(asked, asked.boundary),
        supplies(request, imaging_outline_role_coverage, "coverage", asked.continuations > 0U));
}

auto accepted(const imaging_region_search& asked, const scheduling_request& request) -> std::expected<void, scheduling_refusal> {
    return every(accepted(asked.domain, request), within_limits(asked, asked.rule.channel), supplies(request, imaging_region_role_positions, "positions", asked.continuations > 0U));
}

// --- [CHARTS]

auto followed(Plan& plan, Resource coverage, std::uint32_t role, std::uint32_t count, const scheduling_request& request) -> Followed_charts {
    constexpr imaging_distance_transform covered{.first = 1U << 3U, .across = metal_wrap_mode_code_clamp, .down = metal_wrap_mode_code_clamp, .texel_size = {1.0F, 1.0F}};
    const auto sites = coverage != Resource::none ? Nearest_sites::of(plan, covered, coverage, request.width, request.height).storage : Resource::none;
    const auto lead = [&](std::uint32_t rows) {
        const auto held = plan.required(role, buffer(std::uint64_t{rows} * sizeof(imaging_continuation)));
        plan.update({.function = "imaging_chart_sites", .grid = {rows, 1U, 1U}, .cut = scheduling_axis_flags_x},
            sites,
            {.resources = {held}, .records = {Record{std::array{request.width, request.height}}}});
        return held;
    };
    return {.sites = sites, .rows = count > 0U ? lead(count) : Resource::none};
}

// --- [OUTLINES]

auto drawn(const imaging_outline& asked, const scheduling_request& request) -> Plan {
    constexpr auto sides = 2U;
    Plan plan{request, imaging_outline_role_distance};
    const auto texels = std::uint64_t{request.width} * request.height;
    const auto laps = asked.domain.down == metal_wrap_mode_code_periodic ? 2U : 1U;
    const auto mask = plan.required(imaging_outline_role_mask, plan.picture(scheduling_format_any));
    const auto offsets = plan.scratch(buffer(texels * sides * sizeof(std::int16_t)));
    const auto stack = plan.scratch(buffer(texels * laps * sizeof(std::uint32_t)));
    const auto edges = plan.scratch(buffer(texels * sizeof(std::uint32_t)));
    const auto distance = plan.result(imaging_outline_role_distance, plan.picture(scheduling_format_rgba32_float));
    const auto charts = texture(2U, plan.supplied(imaging_outline_role_charts));
    const auto nearest = storage(5U, followed(plan, plan.supplied(imaging_outline_role_coverage), imaging_outline_role_continuations, asked.continuations, request).sites);
    const Reads boundary{.records = {Record{asked.boundary}, Record{asked.domain}}};
    plan.add({.function = "boundary_edges", .grid = {request.width, request.height, 1U}, .cut = scheduling_axis_flags_all},
        {texture(0U, mask), charts, storage(4U, edges, scheduling_access_written), nearest},
        boundary);
    plan.add({.function = "boundary_rows", .grid = {request.height, sides, 1U}, .cut = scheduling_axis_flags_all, .weight = static_cast<float>(request.width)},
        {texture(0U, mask), charts, storage(2U, offsets, scheduling_access_written), nearest},
        boundary);
    plan.add({.function = "boundary_distances", .grid = {request.width, 1U, 1U}, .cut = scheduling_axis_flags_all, .weight = static_cast<float>(request.height)},
        {texture(1U, distance, scheduling_access_written), charts, storage(2U, offsets), storage(3U, stack, scheduling_access_written), storage(4U, edges), nearest},
        boundary);
    return plan;
}

// --- [REGIONS]

auto searched(const imaging_region_search& asked, const scheduling_request& request) -> Plan {
    constexpr auto texels_a_region = 16U;
    constexpr auto straight_lines = 2U;
    constexpr auto around = 9U;
    Plan plan{request, imaging_region_role_numbers};
    const auto width = request.width;
    const auto height = request.height;
    const auto texels = width * height;
    auto rule = asked.rule;
    rule.capacity = std::min(texels + 1U, rule.capacity > 0U ? rule.capacity : texels / texels_a_region + 2U);
    const auto sides = std::max(width, height);
    const auto lines = rule.diagonal != 0U ? std::uint32_t{region_seam_lines} : straight_lines;
    const auto image = [&](scheduling_format format) { return plane(format, width, height); };
    const auto pass = [](const char* function, std::uint32_t across, std::uint32_t down = 1U, std::uint32_t weight = 1U) {
        return scheduling_pass{.function = function, .grid = {across, down, 1U}, .cut = scheduling_axis_flags_all, .weight = static_cast<float>(weight)};
    };
    const auto held = [&](imaging_region_role role, const scheduling_resource& content, Resource made) { return plan.holds(role) ? plan.required(role, content) : made; };

    const auto linked = image(scheduling_format_r32_uint);
    const auto pieced = buffer(rule.capacity * sizeof(Region_piece));
    const auto shaped = buffer(rule.capacity * sizeof(Region));
    const auto values = texture(0U, plan.required(imaging_region_role_values, image(scheduling_format_any)));
    const auto elements = texture(1U, plan.supplied(imaging_region_role_elements));
    const auto labels = plan.result(imaging_region_role_labels, linked);
    const auto counts = plan.result(imaging_region_role_counts, graphics::scheduling::counts(height));
    const auto pieces = plan.result(imaging_region_role_pieces, pieced);
    const auto links = plan.scratch(buffer(std::uint64_t{sides} * lines * sizeof(Region_link)));
    const auto regions = plan.result(imaging_region_role_regions, shaped);
    const auto positions = plan.supplied(imaging_region_role_positions);
    const auto coverage = plan.holds(imaging_region_role_coverage) ? plan.supplied(imaging_region_role_coverage) : positions;
    const auto placed_charts = texture(4U, plan.supplied(imaging_region_role_charts));
    const auto placed_points = texture(5U, positions);
    const auto [sites, rows] = followed(plan, coverage, imaging_region_role_continuations, asked.continuations, request);
    const Reads search{.records = {Record{rule}, Record{asked.domain}}};
    const auto ruled = [&](const scheduling_pass& over, scheduling_access access, std::initializer_list<scheduling_argument> others) {
        std::vector arguments{values, elements, texture(2U, labels, access), texture(3U, coverage), placed_charts};
        arguments.append_range(others);
        plan.add(over, std::move(arguments), search);
    };

    // --- [LABELS]

    ruled(pass("region_runs", height, 1U, width), scheduling_access_written, {storage(2U, counts, scheduling_access_written)});
    ruled(pass("region_joins", width, height), scheduling_access_updated, {});
    plan.add(pass("region_roots", width, height), {texture(2U, labels, scheduling_access_updated), storage(2U, counts, scheduling_access_updated)}, search);
    const auto above = graphics::scheduling::summed(plan, counts, height);
    const auto found = storage(2U, above, scheduling_access_read, std::uint64_t{height} * sizeof(std::uint32_t));
    plan.add(pass("region_numbers", height, 1U, width),
        {texture(2U, labels, scheduling_access_updated), storage(2U, above), storage(3U, pieces, scheduling_access_written), storage(5U, regions, scheduling_access_written)},
        search);

    // --- [SEAMS]

    ruled(pass("region_seams", sides, lines), scheduling_access_read, {placed_points, storage(3U, pieces, scheduling_access_updated), storage(4U, links, scheduling_access_written)});
    std::ranges::for_each(rows != Resource::none ? std::optional{asked.continuations} : std::nullopt, [&](std::uint32_t count) {
        ruled(pass("region_continuations", count, around),
            scheduling_access_read,
            {storage(3U, pieces, scheduling_access_updated), storage(4U, links, scheduling_access_updated), storage(5U, sites), storage(6U, rows)});
    });
    plan.add(pass("region_places", rule.capacity), {found, storage(3U, pieces, scheduling_access_updated), storage(4U, links), storage(5U, regions, scheduling_access_updated)}, search);

    // --- [MEASURES]

    plan.add(pass("region_measures", height, 1U, width), {texture(2U, labels), placed_charts, placed_points, storage(3U, pieces, scheduling_access_updated), storage(5U, regions)}, search);
    plan.add(pass("region_shapes", rule.capacity), {placed_points, found, storage(3U, pieces), storage(5U, regions, scheduling_access_updated)}, search);

    // --- [TEXELS]

    const auto measured_regions = held(imaging_region_role_regions, shaped, regions);
    const auto followed_labels = held(imaging_region_role_labels, linked, labels);
    const auto placed = held(imaging_region_role_pieces, pieced, pieces);
    const auto numbered = plan.result(imaging_region_role_numbers, image(scheduling_format_rgba32_uint));
    const auto name = [&](Resource target, Resource shapes) {
        plan.add(pass("imaging_region_texels", width, height),
            {texture(0U, target, scheduling_access_written), texture(2U, followed_labels), storage(3U, placed), storage(5U, shapes), storage(6U, sites)});
    };
    name(numbered, measured_regions);
    name(plan.result(imaging_region_role_entries, image(scheduling_format_r32_uint)), Resource::none);
    const auto framed = [&](imaging_region_role role) { return plan.wants(role) ? as_role(role, image(scheduling_format_rgba32_float)) : scheduling_resource{}; };
    plan.output(pass("region_frames", width, height),
        std::array{framed(imaging_region_role_places), framed(imaging_region_role_cuts), framed(imaging_region_role_lifts)},
        {.resources = {held(imaging_region_role_numbers, image(scheduling_format_any), numbered), plan.supplied(imaging_region_role_charts), positions, measured_regions},
            .records = {Record{asked.stock}, Record{asked.domain}}});
    return plan;
}

}

// --- [EXPORTS] -------------------------------------------------------------------------

extern "C" auto imaging_outline_plan(const imaging_outline* outline, const scheduling_request* request, void* _Nullable room, std::size_t size, scheduling_refusal* _Nullable refusal) noexcept
    -> std::size_t {
    return stated([&] { return accepted(*outline, *request).transform([&] { return drawn(*outline, *request); }); }, room, size, refusal);
}

extern "C" auto imaging_regions_plan(const imaging_region_search* search, const scheduling_request* request, void* _Nullable room, std::size_t size, scheduling_refusal* _Nullable refusal) noexcept
    -> std::size_t {
    return stated([&] { return accepted(*search, *request).transform([&] { return searched(*search, *request); }); }, room, size, refusal);
}
