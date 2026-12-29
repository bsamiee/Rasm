#include "heights.h"

#include <algorithm>
#include <array>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <iterator>
#include <limits>
#include <numbers>
#include <optional>
#include <ranges>
#include <utility>
#include <vector>

#include "domain.h"
#include "graphics/imaging/analysis/pyramids.hxx"
#include "graphics/imaging/filters/distance_transform.hxx"
#include "graphics/imaging/filters/downsampling.hxx"
#include "graphics/imaging/potentials/gradients.h"
#include "graphics/imaging/potentials/gradients.hxx"
#include "graphics/scheduling/ordering.hxx"
#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hxx"
#include "graphics/shading/kernel.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/textures.h"
#include "padding.h"
#include "sky_view.h"

namespace graphics::imaging {
namespace {

using graphics::scheduling::buffer;
using graphics::scheduling::constant;
using graphics::scheduling::every;
using graphics::scheduling::includes;
using graphics::scheduling::Plan;
using graphics::scheduling::Record;
using graphics::scheduling::Resource;
using graphics::scheduling::sized;
using graphics::scheduling::storage;
using graphics::scheduling::texture;
using graphics::scheduling::within;
using graphics::scheduling::within_limits;

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [REFUSALS]

auto accepted(const imaging_relief& asked, const scheduling_request& request) -> std::expected<void, scheduling_refusal> {
    const auto [left, top, right, bottom] = region_of(asked.region, request.width, request.height);
    const bool carries = request.wanted >> std::uint32_t{imaging_relief_role_carried} != 0U;
    const bool integrates = includes(request.held, imaging_relief_role_normals) && !includes(request.held, imaging_relief_role_heights) && !includes(request.held, imaging_relief_role_levels);
    return every(sized(request, imaging_relief_side),
        within_limits(asked, asked.domain, asked.cycles, asked.channel, asked.sky_view.slices, asked.sky_view.steps),
        within("cycles", asked.cycles, 0U, integrates && std::max(request.width, request.height) > shading_grid_longest_side ? 0U : std::uint32_t{imaging_poisson_cycles}),
        within("continuations", asked.continuations, 0U, request.width * request.height),
        within("region.left", left, 0.0, right - 1.0),
        within("region.top", top, 0.0, bottom - 1.0),
        within("region.right", right, 1.0, request.width),
        within("region.bottom", bottom, 1.0, request.height),
        within("transport.steps", asked.transport.steps, carries ? 1.0 : 0.0, imaging_relief_steps));
}

// --- [HEIGHTS]

constexpr auto edge_of(shading_texture_wrap wrap) -> imaging_poisson_edge { return wrap == shading_texture_wrap_periodic ? imaging_poisson_edge_joined : imaging_poisson_edge_closed; }

auto integrated(Plan& plan, const imaging_relief& asked, const scheduling_request& request) -> Resource {
    constexpr auto opacity = 3U;
    const auto normals = plan.supplied(imaging_relief_role_normals);
    const auto count = asked.continuations > 0U ? std::optional{asked.continuations} : std::nullopt;
    const auto charts = count ? plan.required(imaging_relief_role_mesh_charts, plan.picture(scheduling_format_any)) : plan.supplied(imaging_relief_role_mesh_charts);
    const auto sites = asked.complete != 0U ? Resource::none : Nearest_sites::of(plan, texels_above(opacity), normals, request.width, request.height).storage;
    const auto covered = constant(imaging_relief_constant_sites, sites != Resource::none);
    const auto slopes = plan.scratch(plan.picture(scheduling_format_rg32_float));
    const auto joints = sites == Resource::none && charts == Resource::none ? Resource::none : plan.scratch(plan.picture(scheduling_format_rg16_float));
    plan.add({.function = "relief_slopes", .grid = {request.width, request.height, 1U}, .cut = scheduling_axis_flags_all},
        {texture(0U, slopes, scheduling_access_written), texture(1U, joints, scheduling_access_written), texture(2U, normals), texture(3U, charts), storage(2U, sites)},
        {.records = {Record{}, Record{asked.domain}}, .constants = {covered}});
    const Potential risen{
        .problem = {.pitch = asked.domain.texel_size, .across = edge_of(asked.domain.across), .down = edge_of(asked.domain.down), .channels = 1U, .cycles = asked.cycles},
        .extent = {request.width, request.height},
        .slopes = slopes,
        .joints = joints
    };
    const auto heights = risen.solved(plan, scheduling::as_role(imaging_relief_role_heights, plan.picture(scheduling_format_r32_float)));
    std::ranges::for_each(count, [&](std::uint32_t rows) {
        const auto links = plan.required(imaging_relief_role_continuations, buffer(rows * sizeof(imaging_continuation)));
        const auto used = plan.scratch(graphics::scheduling::counts(rows));
        const auto borders = plan.scratch(buffer(sizeof(std::uint32_t) * rows * imaging_relief_border_words));
        plan.add({.function = "imaging_relief_borders", .grid = {rows, 1U, 1U}, .cut = scheduling_axis_flags_x},
            {texture(0U, heights), texture(1U, charts), storage(0U, links), storage(1U, sites), storage(2U, used, scheduling_access_written), storage(3U, borders, scheduling_access_written)},
            {.constants = {covered}});
        const auto sums = graphics::scheduling::summed(plan, used, rows);
        const auto selected = graphics::scheduling::kept(plan, sums, rows);
        const auto total = storage(0U, sums, scheduling_access_read, rows * sizeof(std::uint32_t));
        const auto entries = std::uint64_t{2U} * rows + 1U;
        const auto index = plan.scratch(buffer(sizeof(std::uint32_t) * entries, true));
        const auto pairs = plan.scratch(buffer(sizeof(std::uint32_t) * entries, true));
        const auto offsets = plan.scratch(buffer(sizeof(std::uint32_t) * entries * imaging_relief_chart_words, true));
        plan.add({.function = "imaging_relief_offsets", .grid = {1U, 1U, 1U}, .weight = static_cast<float>(rows)},
            {total,
                storage(1U, borders, scheduling_access_updated),
                storage(2U, pairs, scheduling_access_updated),
                storage(3U, index, scheduling_access_updated),
                storage(4U, offsets, scheduling_access_updated),
                storage(5U, selected)});
        plan.add({.function = "imaging_relief_aligned", .grid = {request.width, request.height, 1U}, .cut = scheduling_axis_flags_all},
            {texture(0U, heights, scheduling_access_updated), texture(1U, charts), total, storage(1U, sites), storage(2U, index), storage(3U, offsets)},
            {.constants = {covered}});
    });
    return heights;
}

// --- [MEASURES]

auto horizon_reads(const imaging_relief& asked) -> double {
    const auto& [radius, slices, steps] = asked.sky_view;
    const auto samples = steps > 0U ? std::max(steps, 2U) : std::uint32_t{imaging_relief_directions};
    const auto reach = std::min(double{imaging_relief_side}, double{radius} / double{std::min(asked.domain.texel_size.x, asked.domain.texel_size.y)});
    const auto spacing = std::log2(std::max(reach, 1.0)) / (samples - 1U);
    const auto refined = std::min<double>(std::numeric_limits<float>::digits, std::ceil(std::log2(std::max(reach * spacing * std::numbers::ln2, 1.0))));
    const auto along = reach < 1.0 ? 0.0 : samples + 2.0 * refined;
    return (slices > 0U ? slices : std::uint32_t{imaging_relief_directions}) * (1.0 + 2.0 * along);
}

auto measured(const imaging_relief& asked, const scheduling_request& request) -> Plan {
    Plan plan{request, imaging_relief_role_sky};
    const auto region = region_of(asked.region, request.width, request.height);
    const auto across = region_extent(region);
    const bool entire = across == std::array{request.width, request.height};
    const auto over = [&](const char* function, bool whole = false, double weight = 1.0) {
        return scheduling_pass{
            .function = function,
            .grid = {whole ? request.width : across[0], whole ? request.height : across[1], 1U},
            .origin = {whole ? 0U : static_cast<std::uint32_t>(region.left), whole ? 0U : static_cast<std::uint32_t>(region.top), 0U},
            .cut = scheduling_axis_flags_all,
            .weight = static_cast<float>(weight)
        };
    };
    const auto writes = [&](bool whole = false) { return whole || entire ? scheduling_access_written : scheduling_access_updated; };

    // --- [HEIGHTS]

    const auto extent = plan.picture(scheduling_format_any);
    const auto count = most_levels(extent);
    const auto mip = [&](const char* function, std::uint32_t level) {
        const auto size = level_of(extent, level);
        return scheduling_pass{.function = function, .grid = {size.extent[0], size.extent[1], 1U}, .cut = scheduling_axis_flags_all};
    };
    const auto pyramid = [&](scheduling_format format, std::uint32_t first = 0U) {
        auto content = level_of(plan.picture(format), first);
        content.levels = most_levels(content);
        return content;
    };
    const auto written = [](std::uint32_t slot, Resource target, std::uint32_t level) static {
        return texture(slot, target, level == 0U ? scheduling_access_written : scheduling_access_updated, level + 1U);
    };
    const bool leads = plan.holds(imaging_relief_role_levels);
    const auto levels = leads ? plan.required(imaging_relief_role_levels, pyramid(scheduling_format_any)) : plan.result(imaging_relief_role_levels, pyramid(scheduling_format_r32_float));
    const auto pictured = [&] {
        const auto held = plan.required(imaging_relief_role_heights, plan.picture(scheduling_format_any));
        return asked.channel == 0U
                   ? held
                   : plan.run({.function = "relief_level"}, plan.picture(scheduling_format_r32_float), {.resources = {held, Resource::none, Resource::none}, .records = {Record{asked.channel}}});
    };
    const auto heights = plan.holds(imaging_relief_role_heights)   ? pictured()
                         : leads                                   ? levels
                         : plan.holds(imaging_relief_role_normals) ? integrated(plan, asked, request)
                         : plan.wants(imaging_relief_role_levels)  ? levels
                                                                   : pictured();
    const auto gathered = [&] {
        const auto shares = asked.complete != 0U ? Resource::none : plan.scratch(pyramid(scheduling_format_r32_float, 1U));
        const auto gather = [&](std::uint32_t level, Resource finer) {
            plan.add(mip("relief_level", level),
                {written(0U, levels, level),
                    texture(1U, finer, scheduling_access_read, level),
                    written(2U, level > 0U ? shares : Resource::none, level > 0U ? level - 1U : 0U),
                    texture(3U, level > 1U ? shares : Resource::none, scheduling_access_read, level > 1U ? level - 1U : 0U)},
                {.records = {Record{0U}}});
            return levels;
        };
        return spread_levels(heights == levels ? levels : gather(0U, heights),
            count,
            asked.complete != 0U ? 0U : count - 1U,
            gather,
            [&](std::uint32_t level, Resource fine, Resource coarse) {
                plan.add(mip("imaging_height_fill", level),
                    {texture(0U, fine, scheduling_access_updated, level + 1U), texture(1U, coarse, scheduling_access_read, level + 2U)},
                    {.records = {Record{}, Record{asked.domain}}});
                return fine;
            })
            .front()
            .known;
    };
    const auto surface = leads ? levels : gathered();

    // --- [NORMALS]

    const bool reduces = plan.wants(imaging_relief_role_normal_levels) || plan.wants(imaging_relief_role_spread_levels);
    const auto shaded = [&] {
        const bool meshed = plan.holds(imaging_relief_role_mesh_positions);
        const auto target = plan.result(imaging_relief_role_normals, plan.picture(scheduling_format_rgba16_float));
        std::vector read{heights, Resource::none, Resource::none, Resource::none};
        std::ranges::transform(std::views::iota(std::uint32_t{imaging_relief_role_mesh_positions}, std::uint32_t{imaging_relief_role_planes}), std::back_inserter(read), [&](std::uint32_t role) {
            return meshed ? plan.required(role, plan.picture(scheduling_format_any)) : Resource::none;
        });
        plan.update(over("height_normals", reduces), target, {.resources = std::move(read), .records = {Record{}, Record{asked.domain}}}, writes(reduces));
        return target;
    };
    const auto normals = plan.holds(imaging_relief_role_normals) ? plan.supplied(imaging_relief_role_normals) : shaded();
    const auto directions = plan.result(imaging_relief_role_normal_levels, pyramid(scheduling_format_rgba16_float));
    const auto spreads = plan.wants(imaging_relief_role_spread_levels) ? plan.result(imaging_relief_role_spread_levels, pyramid(scheduling_format_rgba32_float)) : Resource::none;
    std::ranges::for_each(std::views::indices(count), [&](std::uint32_t level) {
        plan.add(mip("height_normals", level),
            {written(0U, directions, level),
                written(2U, spreads, level),
                texture(3U, level == 0U ? normals : directions, scheduling_access_read, level),
                texture(4U, level == 0U ? Resource::none : spreads, scheduling_access_read, level)},
            {.records = {Record{}, Record{asked.domain}}});
    });

    // --- [MEASURES]

    const auto planes = std::views::indices(std::uint32_t{imaging_relief_planes});
    const auto wanted = [&](std::uint32_t index) { return plan.wants(imaging_relief_role_carried + index); };
    const bool carries = std::ranges::any_of(planes, wanted);
    const auto way = plan.picture(scheduling_format_rg16_float);
    const auto downhill = plan.result(imaging_relief_role_flow, way);
    const auto positions = plan.supplied(imaging_relief_role_mesh_positions);
    const auto charts = plan.supplied(imaging_relief_role_mesh_charts);
    const auto measure = [&](const scheduling_pass& pass, Resource target, const auto& settings, bool whole = false) {
        plan.update(pass, target, {.resources = {surface, positions, charts}, .records = {Record{settings}, Record{asked.domain}}}, writes(whole));
    };
    measure(over("imaging_relief_sky_view", false, horizon_reads(asked)), plan.result(imaging_relief_role_sky, plan.picture(scheduling_format_rgba16_float)), asked.sky_view);
    measure(over("imaging_relief_curvature"), plan.result(imaging_relief_role_curvature, plan.picture(scheduling_format_rgba32_float)), asked.curvature);
    measure(over("imaging_relief_downslope", carries), downhill, asked.downslope, carries);

    // --- [TRANSPORT]

    std::vector<scheduling_argument> arguments{};
    arguments.reserve(2UZ * (planes.size() + 1UZ));
    std::ranges::transform(planes, std::back_inserter(arguments), [&](std::uint32_t index) {
        return texture(index, wanted(index) ? plan.result(imaging_relief_role_carried + index, plan.picture(scheduling_format_any)) : Resource::none, writes());
    });
    std::ranges::transform(planes, std::back_inserter(arguments), [&](std::uint32_t index) {
        return texture(imaging_relief_planes + index, wanted(index) || index == 0U ? plan.required(imaging_relief_role_planes + index, plan.picture(scheduling_format_any)) : Resource::none);
    });
    arguments.push_back(texture(2U * imaging_relief_planes, plan.holds(imaging_relief_role_flow) ? plan.supplied(imaging_relief_role_flow, way) : downhill));
    arguments.push_back(texture(2U * imaging_relief_planes + 1U, plan.supplied(imaging_relief_role_controls)));
    plan.add(over("imaging_relief_transport", false, asked.transport.steps), std::move(arguments), {.records = {Record{asked.transport}, Record{asked.domain}}});
    return plan;
}

}

// --- [INTERFACE]

extern "C" auto imaging_relief_plan(const imaging_relief* relief, const scheduling_request* request, void* _Nullable storage, std::size_t size, scheduling_refusal* _Nullable refusal) noexcept
    -> std::size_t {
    return scheduling::stated([&] { return accepted(*relief, *request).transform([&] { return measured(*relief, *request); }); }, storage, size, refusal);
}

}
