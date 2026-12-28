#include "measurement.h"

#include <algorithm>
#include <array>
#include <bit>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <iterator>
#include <limits>
#include <numbers>
#include <ranges>
#include <span>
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
#include "heights.h"
#include "outlines.h"
#include "regions.h"
#include "sky_view.h"

using graphics::imaging::Nearest_sites;
using graphics::scheduling::as_role;
using graphics::scheduling::buffer;
using graphics::scheduling::every;
using graphics::scheduling::greatest_finite;
using graphics::scheduling::halved;
using graphics::scheduling::least_normal;
using graphics::scheduling::Plan;
using graphics::scheduling::plane;
using graphics::scheduling::Reads;
using graphics::scheduling::Record;
using graphics::scheduling::Resource;
using graphics::scheduling::stated;
using graphics::scheduling::within;

namespace {

// --- [TYPES] ---------------------------------------------------------------------------

struct Mip_chain {
    Resource image;
    Resource source;
    std::uint32_t written;
    std::uint32_t read;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [ARGUMENTS]

auto texture(std::uint32_t slot, Resource resource, scheduling_access access = scheduling_access_read, std::uint32_t level = 0U) -> scheduling_argument {
    return {.kind = scheduling_argument_kind_texture, .slot = slot, .resource = std::to_underlying(resource), .access = access, .level = level};
}

auto storage(std::uint32_t slot, Resource resource, scheduling_access access = scheduling_access_read, std::uint64_t offset = 0U) -> scheduling_argument {
    return {.kind = scheduling_argument_kind_buffer, .slot = slot, .resource = std::to_underlying(resource), .access = access, .offset = offset};
}

// --- [REFUSALS]

auto accepted(const Relief_domain& domain, const scheduling_request& request) -> std::expected<void, scheduling_refusal> {
    return every(within("width", request.width, 1.0, relief_side),
        within("height", request.height, 1.0, relief_side),
        within("domain.texel_size.x", double{domain.texel_size.x}, least_normal, greatest_finite),
        within("domain.texel_size.y", double{domain.texel_size.y}, least_normal, greatest_finite));
}

auto accepted(const imaging_relief& asked, const scheduling_request& request) -> std::expected<void, scheduling_refusal> {
    const auto& part = asked.part;
    const bool carries = request.wanted >> std::uint32_t{imaging_relief_role_carried} != 0U;
    return accepted(asked.domain, request).and_then([&] {
        return every(within("relaxation.passes", asked.relaxation.passes, 0.0, relief_steps),
            within("channel", asked.channel, 0.0, 3.0),
            within("part.x", part.x, 0.0, request.width - 1.0),
            within("part.y", part.y, 0.0, request.height - 1.0),
            within("part.width", part.width, 0.0, request.width - part.x),
            within("part.height", part.height, 0.0, request.height - part.y),
            within("sky_view.slices", asked.sky_view.slices, 0.0, relief_slices),
            within("sky_view.steps", asked.sky_view.steps, 0.0, relief_steps),
            within("transport.steps", asked.transport.steps, carries ? 1.0 : 0.0, relief_steps));
    });
}

// --- [HEIGHTS]

auto integrated(Plan& plan, const imaging_relief& asked, const scheduling_request& request) -> Resource {
    struct Level {
        scheduling_resource image;
        Resource rises;
    };

    const auto whole = plan.picture(scheduling_format_rg32_float);
    const auto normals = plan.supplied(imaging_relief_role_normals);
    const auto risen = [&](const scheduling_resource& image, Resource stated_normals, Resource finer) {
        return Level{.image = image, .rises = plan.run({.function = "relief_rises"}, image, {.resources = {stated_normals, finer}, .records = {Record{}, Record{asked.domain}}})};
    };
    std::vector levels{risen(whole, normals, Resource::none)};
    std::ranges::for_each(std::views::indices(std::bit_width(std::max(request.width, request.height) - 1U)), [&](int) {
        const auto finer = levels.back();
        levels.push_back(risen(halved(finer.image), Resource::none, finer.rises));
    });
    const auto passes = asked.relaxation.passes;
    const auto settled = [&](scheduling_resource image, bool last) {
        image.format = scheduling_format_r32_float;
        return last ? as_role(imaging_relief_role_heights, image) : image;
    };
    const auto solved = std::ranges::fold_left(std::views::indices(levels.size()) | std::views::reverse, Resource::none, [&](Resource coarse, std::size_t index) {
        return plan.run({.function = "relief_heights"}, settled(levels[index].image, index == 0U && passes == 0U), {.resources = {levels[index].rises, coarse}});
    });
    return std::ranges::fold_left(std::views::indices(passes), solved, [&](Resource held, std::uint32_t pass) {
        return plan.run(
            {.function = "relief_relaxation"}, settled(whole, pass + 1U == passes), {.resources = {levels.front().rises, held}, .records = {Record{asked.relaxation}, Record{asked.domain}}});
    });
}

// --- [LEVELS]

auto leveled(scheduling_format format, const scheduling_request& request) -> scheduling_resource {
    auto content = plane(format, request.width, request.height);
    content.levels = static_cast<std::uint32_t>(std::bit_width(std::max(request.width, request.height)));
    return content;
}

auto over_level(const char* function, std::uint32_t level, const scheduling_request& request) -> scheduling_pass {
    return {.function = function, .grid = {std::max(request.width >> level, 1U), std::max(request.height >> level, 1U), 1U}, .cut = scheduling_axis_flags_all};
}

auto reduce(Plan& plan, const char* function, const scheduling_request& request, std::span<const Mip_chain> chains, const Record& settings, const Relief_domain& domain) -> void {
    std::ranges::for_each(std::views::indices(leveled(scheduling_format_any, request).levels), [&](std::uint32_t level) {
        const bool first = level == 0U;
        std::vector<scheduling_argument> arguments{};
        std::ranges::for_each(chains, [&](const Mip_chain& chain) {
            arguments.push_back(texture(chain.written, chain.image, first ? scheduling_access_written : scheduling_access_updated, level + 1U));
            arguments.push_back(texture(chain.read, first ? chain.source : chain.image, scheduling_access_read, level));
        });
        plan.add(over_level(function, level, request), std::move(arguments), {.records = {settings, Record{domain}}});
    });
}

auto reduced_heights(Plan& plan, Resource heights, const imaging_relief& asked, const scheduling_request& request) -> Resource {
    const auto levels = plan.result(imaging_relief_role_levels, leveled(scheduling_format_r32_float, request));
    const auto filled = plan.scratch(leveled(scheduling_format_r16_unorm, request));
    reduce(plan,
        "relief_statistics",
        request,
        std::array{Mip_chain{.image = levels, .source = heights, .written = 0U, .read = 1U}, Mip_chain{.image = filled, .source = Resource::none, .written = 2U, .read = 3U}},
        Record{Relief_level{}},
        asked.domain);
    std::ranges::for_each(std::views::iota(1U, leveled(scheduling_format_any, request).levels) | std::views::reverse, [&](std::uint32_t level) {
        plan.add(over_level("imaging_height_fill", level - 1U, request),
            {texture(0U, levels, scheduling_access_updated, level), texture(1U, levels, scheduling_access_read, level + 1U)},
            {.records = {Record{}, Record{asked.domain}}});
    });
    return levels;
}

auto reduce_normals(Plan& plan, Resource normals, const imaging_relief& asked, const scheduling_request& request) -> void {
    const auto levels = plan.result(imaging_relief_role_normal_levels, leveled(scheduling_format_rgba16_float, request));
    const auto spreads = plan.wants(imaging_relief_role_spread_levels) ? plan.result(imaging_relief_role_spread_levels, leveled(scheduling_format_rgba32_float, request)) : Resource::none;
    reduce(plan,
        "height_normals",
        request,
        std::array{Mip_chain{.image = levels, .source = normals, .written = 0U, .read = 3U}, Mip_chain{.image = spreads, .source = Resource::none, .written = 2U, .read = 4U}},
        Record{},
        asked.domain);
}

// --- [RELIEF]

auto horizon_reads(const imaging_relief& asked) -> double {
    const auto& [radius, slices, steps] = asked.sky_view;
    const auto samples = steps > 0U ? std::max(steps, 2U) : std::uint32_t{relief_directions};
    const auto reach = std::min(double{relief_side}, double{radius} / double{std::min(asked.domain.texel_size.x, asked.domain.texel_size.y)});
    const auto spacing = std::log2(std::max(reach, 1.0)) / (samples - 1U);
    const auto refined = std::min<double>(std::numeric_limits<float>::digits, std::ceil(std::log2(std::max(reach * spacing * std::numbers::ln2, 1.0))));
    const auto along = reach < 1.0 ? 0.0 : samples + 2.0 * refined;
    return (slices > 0U ? slices : std::uint32_t{relief_directions}) * (1.0 + 2.0 * along);
}

auto measured(const imaging_relief& asked, const scheduling_request& request) -> Plan {
    Plan plan{request, imaging_relief_role_sky};
    const auto& part = asked.part;
    const std::array across{part.width > 0U ? part.width : request.width - part.x, part.height > 0U ? part.height : request.height - part.y};
    const bool entire = across == std::array{request.width, request.height};
    const auto over = [&](const char* function, bool whole = false, double weight = 1.0) {
        return scheduling_pass{
            .function = function,
            .grid = {whole ? request.width : across[0], whole ? request.height : across[1], 1U},
            .origin = {whole ? 0U : part.x, whole ? 0U : part.y, 0U},
            .cut = scheduling_axis_flags_all,
            .weight = static_cast<float>(weight)
        };
    };
    const auto writes = [&](bool whole = false) { return whole || entire ? scheduling_access_written : scheduling_access_updated; };

    // --- [HEIGHTS]

    const auto given = plan.supplied(imaging_relief_role_levels, leveled(scheduling_format_any, request));
    const auto pictured = [&] {
        const auto held = plan.required(imaging_relief_role_heights, plan.picture(scheduling_format_any));
        return asked.channel == 0U ? held
                                   : plan.run({.function = "relief_statistics"},
                                         plan.picture(scheduling_format_r32_float),
                                         {.resources = {held, Resource::none, Resource::none}, .records = {Record{Relief_level{.channel = asked.channel}}}});
    };
    const auto heights = plan.holds(imaging_relief_role_heights)   ? pictured()
                         : given != Resource::none                 ? given
                         : plan.holds(imaging_relief_role_normals) ? integrated(plan, asked, request)
                                                                   : pictured();
    const auto levels = given != Resource::none ? given : reduced_heights(plan, heights, asked, request);

    // --- [NORMALS]

    const bool reduces = plan.wants(imaging_relief_role_normal_levels) || plan.wants(imaging_relief_role_spread_levels);
    const auto shaded = [&] {
        const auto target = plan.result(imaging_relief_role_normals, plan.picture(scheduling_format_rgba16_float));
        const auto beside = [&](imaging_relief_role role) { return plan.required(role, plan.picture(scheduling_format_any)); };
        const auto flat = [&] { return Reads{.resources = {heights, Resource::none, Resource::none, Resource::none}, .records = {Record{}, Record{asked.domain}}}; };
        const auto meshed = [&] {
            return Reads{
                .resources = {
                    heights, beside(imaging_relief_role_mesh_positions), beside(imaging_relief_role_mesh_charts), beside(imaging_relief_role_mesh_normals), beside(imaging_relief_role_mesh_tangents)
                }
            };
        };
        const bool lies_on_mesh = plan.holds(imaging_relief_role_mesh_positions);
        plan.update(over(lies_on_mesh ? "height_normals_projected" : "height_normals", reduces), target, lies_on_mesh ? meshed() : flat(), writes(reduces));
        return target;
    };
    reduce_normals(plan, plan.holds(imaging_relief_role_normals) ? plan.supplied(imaging_relief_role_normals) : shaded(), asked, request);

    // --- [MEASURES]

    const auto planes = std::views::indices(std::uint32_t{relief_planes});
    const auto wanted = [&](std::uint32_t index) { return plan.wants(imaging_relief_role_carried + index); };
    const bool carries = std::ranges::any_of(planes, wanted);
    const auto way = plan.picture(scheduling_format_rg16_float);
    const auto downhill = plan.result(imaging_relief_role_flow, way);
    const auto measure = [&](const scheduling_pass& pass, Resource target, const auto& settings, bool whole = false) {
        plan.update(pass, target, {.resources = {levels}, .records = {Record{settings}, Record{asked.domain}}}, writes(whole));
    };
    measure(over("relief_sky_view", false, horizon_reads(asked)), plan.result(imaging_relief_role_sky, plan.picture(scheduling_format_rgba16_float)), asked.sky_view);
    measure(over("relief_curvature"), plan.result(imaging_relief_role_curvature, plan.picture(scheduling_format_rgba32_float)), asked.curvature);
    measure(over("relief_downslope", carries), downhill, asked.downslope, carries);

    // --- [TRANSPORT]

    std::vector<scheduling_argument> arguments{};
    std::ranges::transform(planes, std::back_inserter(arguments), [&](std::uint32_t index) {
        return texture(index, wanted(index) ? plan.result(imaging_relief_role_carried + index, plan.picture(scheduling_format_any)) : Resource::none, writes());
    });
    std::ranges::transform(planes, std::back_inserter(arguments), [&](std::uint32_t index) {
        return texture(relief_planes + index, wanted(index) || index == 0U ? plan.required(imaging_relief_role_planes + index, plan.picture(scheduling_format_any)) : Resource::none);
    });
    arguments.push_back(texture(2U * relief_planes, plan.holds(imaging_relief_role_flow) ? plan.supplied(imaging_relief_role_flow, way) : downhill));
    arguments.push_back(texture(2U * relief_planes + 1U, plan.supplied(imaging_relief_role_controls)));
    plan.add(over("relief_transport", false, asked.transport.steps), std::move(arguments), {.records = {Record{asked.transport}, Record{asked.domain}}});
    return plan;
}

// --- [CHARTS]

auto nearest_covered(Plan& plan, Resource coverage, const scheduling_request& request) -> Resource {
    constexpr imaging_distance_transform covered{.first = 1U << 3U, .across = metal_wrap_mode_code_clamp, .down = metal_wrap_mode_code_clamp, .texel_size = {1.0F, 1.0F}};
    return coverage != Resource::none ? Nearest_sites::of(plan, covered, coverage, request.width, request.height).storage : Resource::none;
}

// --- [REGIONS]

auto searched(const imaging_region_search& asked, const scheduling_request& request) -> Plan {
    constexpr auto texels_a_region = 16U;
    constexpr auto straight_lines = 2U;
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
    const auto values = plan.required(imaging_region_role_values, image(scheduling_format_any));
    const auto elements = plan.supplied(imaging_region_role_elements);
    const auto coverage = plan.supplied(imaging_region_role_coverage);
    const auto labels = plan.result(imaging_region_role_labels, linked);
    const auto counts = plan.result(imaging_region_role_counts, graphics::scheduling::counts(height));
    const auto pieces = plan.result(imaging_region_role_pieces, pieced);
    const auto links = plan.scratch(buffer(std::uint64_t{sides} * lines * sizeof(Region_link)));
    const auto regions = plan.result(imaging_region_role_regions, shaped);
    const Reads search{.records = {Record{rule}, Record{asked.domain}}};

    // --- [LABELS]

    plan.add(pass("region_runs", height, 1U, width),
        {texture(0U, values), texture(1U, elements), texture(2U, labels, scheduling_access_written), texture(3U, coverage), storage(2U, counts, scheduling_access_written)},
        search);
    plan.add(pass("region_joins", width, height), {texture(0U, values), texture(1U, elements), texture(2U, labels, scheduling_access_updated), texture(3U, coverage)}, search);
    plan.add(pass("region_roots", width, height), {texture(2U, labels, scheduling_access_updated), storage(2U, counts, scheduling_access_updated)}, search);
    const auto above = graphics::scheduling::summed(plan, counts, height);
    const auto found = storage(2U, above, scheduling_access_read, std::uint64_t{height} * sizeof(std::uint32_t));
    plan.add(pass("region_numbers", height, 1U, width),
        {texture(2U, labels, scheduling_access_updated), storage(2U, above), storage(3U, pieces, scheduling_access_written), storage(5U, regions, scheduling_access_written)},
        search);

    // --- [SEAMS]

    plan.add(pass("region_seams", sides, lines),
        {texture(0U, values), texture(1U, elements), texture(2U, labels), texture(3U, coverage), storage(3U, pieces, scheduling_access_updated), storage(4U, links, scheduling_access_written)},
        search);
    plan.add(pass("region_places", rule.capacity), {found, storage(3U, pieces, scheduling_access_updated), storage(4U, links), storage(5U, regions, scheduling_access_updated)}, search);

    // --- [MEASURES]

    plan.add(pass("region_measures", height, 1U, width), {texture(2U, labels), storage(3U, pieces, scheduling_access_updated)}, search);
    plan.add(pass("region_shapes", rule.capacity), {found, storage(3U, pieces), storage(5U, regions, scheduling_access_updated)}, search);

    // --- [TEXELS]

    const auto measured_regions = held(imaging_region_role_regions, shaped, regions);
    const auto followed = held(imaging_region_role_labels, linked, labels);
    const auto placed = held(imaging_region_role_pieces, pieced, pieces);
    const auto nearest = nearest_covered(plan, coverage, request);
    const auto numbered = plan.result(imaging_region_role_numbers, image(scheduling_format_rgba32_uint));
    const auto name = [&](Resource target, Resource shapes) {
        plan.add(pass("imaging_region_texels", width, height), {texture(0U, target, scheduling_access_written), texture(2U, followed), storage(3U, placed), storage(5U, shapes), storage(6U, nearest)});
    };
    name(numbered, measured_regions);
    name(plan.result(imaging_region_role_entries, image(scheduling_format_r32_uint)), Resource::none);
    const auto framed = [&](imaging_region_role role) { return plan.wants(role) ? as_role(role, image(scheduling_format_rgba32_float)) : scheduling_resource{}; };
    plan.output(pass("region_frames", width, height),
        std::array{framed(imaging_region_role_places), framed(imaging_region_role_cuts), framed(imaging_region_role_lifts)},
        {.resources = {held(imaging_region_role_numbers, image(scheduling_format_any), numbered), measured_regions}, .records = {Record{asked.stock}, Record{asked.domain}}});
    return plan;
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
    const auto nearest = storage(5U, nearest_covered(plan, plan.supplied(imaging_outline_role_coverage), request));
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

auto accepted(const imaging_outline& asked, const scheduling_request& request) -> std::expected<void, scheduling_refusal> {
    const auto limit = [](metal_wrap_mode_code wrap) static { return wrap == metal_wrap_mode_code_periodic ? double{relief_side / 2U} : double{std::numeric_limits<std::int16_t>::max()}; };
    return accepted(asked.domain, request)
        .and_then([&] { return within("width", request.width, 1.0, limit(asked.domain.across)); })
        .and_then([&] { return within("height", request.height, 1.0, limit(asked.domain.down)); })
        .and_then([&] { return every(within("boundary.level", double{asked.boundary.level}, least_normal, 1.0), within("boundary.channel", asked.boundary.channel, 0.0, 3.0)); });
}

}

// --- [EXPORTS] -------------------------------------------------------------------------

extern "C" auto imaging_relief_plan(const imaging_relief* relief, const scheduling_request* request, void* _Nullable storage, std::size_t size, scheduling_refusal* _Nullable refusal) noexcept
    -> std::size_t {
    return stated([&] { return accepted(*relief, *request).transform([&] { return measured(*relief, *request); }); }, storage, size, refusal);
}

extern "C" auto imaging_regions_plan(const imaging_region_search* search, const scheduling_request* request, void* _Nullable storage, std::size_t size, scheduling_refusal* _Nullable refusal) noexcept
    -> std::size_t {
    return stated(
        [&] { return accepted(search->domain, *request).and_then([&] { return within("rule.channel", search->rule.channel, 0.0, 3.0); }).transform([&] { return searched(*search, *request); }); },
        storage,
        size,
        refusal);
}

extern "C" auto imaging_outline_plan(const imaging_outline* outline, const scheduling_request* request, void* _Nullable storage, std::size_t size, scheduling_refusal* _Nullable refusal) noexcept
    -> std::size_t {
    return stated([&] { return accepted(*outline, *request).transform([&] { return drawn(*outline, *request); }); }, storage, size, refusal);
}
