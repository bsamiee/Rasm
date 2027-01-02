#include "heights.h"

#include <algorithm>
#include <array>
#include <cmath>
#include <cstdint>
#include <expected>
#include <limits>
#include <numbers>
#include <optional>
#include <ranges>
#include <utility>
#include <vector>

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

#include "domain.h"
#include "padding.h"
#include "sky_view.h"

namespace graphics::imaging {

namespace {

using scheduling::buffer;
using scheduling::constant;
using scheduling::every;
using scheduling::Plan;
using scheduling::Record;
using scheduling::Resource;
using scheduling::sized;
using scheduling::storage;
using scheduling::texture;
using scheduling::within;
using scheduling::within_limits;

// --- [OPERATIONS] ----------------------------------------------------------------------

constexpr auto edge_of(shading_texture_wrap wrap) -> imaging_poisson_edge { return wrap == shading_texture_wrap_periodic ? imaging_poisson_edge_joined : imaging_poisson_edge_closed; }

auto integrated(Plan& plan, const imaging_relief& asked, const scheduling_request& request, Resource normals, Resource labels) -> Resource {
    constexpr auto opacity = 3U;
    const auto count = asked.continuations > 0U ? std::optional{asked.continuations} : std::nullopt;
    const auto charts = count && labels == Resource::none ? plan.required(imaging_relief_role_mesh_charts, plan.picture()) : labels;
    const auto sites = asked.complete != 0U ? Resource::none : Nearest_sites::of(plan, texels_above(opacity), normals, request.width, request.height).storage;
    const auto covered = constant(imaging_relief_constant_sites, sites != Resource::none);
    const auto slopes = plan.scratch(plan.picture(scheduling_format_rg32_float));
    const auto joints = sites == Resource::none && charts == Resource::none ? Resource::none : plan.scratch(plan.picture(scheduling_format_rg16_float));
    plan.add(Plan::spread_over({.function = "relief_slopes"}, plan.picture()),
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
        const auto links = plan.required(imaging_relief_role_continuations, buffer<imaging_continuation>(rows));
        const auto used = plan.scratch(graphics::scheduling::counts(rows));
        const auto borders = plan.scratch(buffer<std::array<std::uint32_t, imaging_relief_border_words>>(rows));
        plan.add({.function = "imaging_relief_borders", .grid = {rows, 1U, 1U}, .cut = scheduling_axis_flags_x},
            {texture(0U, heights), texture(1U, charts), storage(0U, links), storage(1U, sites), storage(2U, used, scheduling_access_written), storage(3U, borders, scheduling_access_written)},
            {.constants = {covered}});
        const auto sums = graphics::scheduling::summed(plan, used, rows);
        const auto selected = graphics::scheduling::kept(plan, sums, rows);
        const auto total = storage(0U, sums, scheduling_access_read, rows * sizeof(std::uint32_t));
        const auto entries = std::uint64_t{2U} * rows + 1U;
        const auto index = plan.scratch(buffer<std::uint32_t>(entries, true));
        const auto pairs = plan.scratch(buffer<std::uint32_t>(entries, true));
        const auto offsets = plan.scratch(buffer<std::array<std::uint32_t, imaging_relief_chart_words>>(entries, true));
        plan.add({.function = "imaging_relief_offsets", .grid = {1U, 1U, 1U}, .weight = static_cast<float>(rows)},
            {total,
                storage(1U, borders, scheduling_access_updated),
                storage(2U, pairs, scheduling_access_updated),
                storage(3U, index, scheduling_access_updated),
                storage(4U, offsets, scheduling_access_updated),
                storage(5U, selected)});
        plan.add(Plan::spread_over({.function = "imaging_relief_aligned"}, plan.picture()),
            {texture(0U, heights, scheduling_access_updated), texture(1U, charts), total, storage(1U, sites), storage(2U, index), storage(3U, offsets)},
            {.constants = {covered}});
    });
    return heights;
}

auto horizon_reads(const imaging_relief& asked) -> double {
    const auto& [radius, slices, steps] = asked.sky_view;
    const auto samples = imaging_relief_count(steps, 2U);
    const auto reach = std::min(double{imaging_relief_side}, double{radius} / double{std::min(asked.domain.texel_size.x, asked.domain.texel_size.y)});
    const auto spacing = std::log2(std::max(reach, 1.0)) / (samples - 1U);
    const auto refined = std::min<double>(std::numeric_limits<float>::digits, std::ceil(std::log2(std::max(reach * spacing * std::numbers::ln2, 1.0))));
    const auto along = reach < 1.0 ? 0.0 : samples + 2.0 * refined;
    return imaging_relief_count(slices, 1U) * (1.0 + 2.0 * along);
}

auto planned(const imaging_relief& asked, const scheduling_request& request) -> std::expected<Plan, scheduling_refusal> {
    Plan plan{request, imaging_relief_role_sky};
    const auto wanted = [&](std::uint32_t role, bool needed = false) { return !plan.holds(role) && (needed || plan.wants(role)) ? std::optional{role} : std::nullopt; };
    const auto planes = std::views::indices(std::uint32_t{imaging_relief_planes});
    const auto carried = [&](std::uint32_t plane) { return wanted(imaging_relief_role_carried + plane).has_value(); };
    const auto transport = std::ranges::any_of(planes, carried) ? std::optional{asked.transport} : std::nullopt;
    const auto flows = wanted(imaging_relief_role_flow, transport.has_value());
    const auto curves = wanted(imaging_relief_role_curvature);
    const auto sky = wanted(imaging_relief_role_sky);
    const auto spread = wanted(imaging_relief_role_spread_levels);
    const bool reduces = wanted(imaging_relief_role_normal_levels) || spread;
    const auto shades = wanted(imaging_relief_role_normals);
    const auto gathers = wanted(imaging_relief_role_levels, flows || curves || sky);
    const bool integrates = plan.holds(imaging_relief_role_normals) && !plan.holds(imaging_relief_role_levels) && wanted(imaging_relief_role_heights, gathers.has_value());
    const auto region = region_of(asked.region, request.width, request.height);
    const auto accepted = every(sized(request, imaging_relief_side),
        within_limits(asked, asked.domain, asked.channel, asked.sky_view, asked.curvature, asked.downslope),
        scheduling::finite("downslope.drift", asked.downslope.drift),
        scheduling::supplies(request, imaging_relief_role_continuations, "continuations", integrates && asked.continuations > 0U),
        scheduling::supplies(request, imaging_relief_role_mesh_charts, "mesh_charts", integrates && asked.continuations > 0U),
        within("cycles", asked.cycles, 0U, integrates && std::max(request.width, request.height) > shading_grid_longest_side ? 0U : std::uint32_t{imaging_poisson_cycles}),
        within("continuations", asked.continuations, 0U, request.width * request.height),
        within("region.left", region.left, 0.0, region.right - 1.0),
        within("region.top", region.top, 0.0, region.bottom - 1.0),
        within("region.right", region.right, 1.0, request.width),
        within("region.bottom", region.bottom, 1.0, request.height),
        transport ? every(within_limits(asked, asked.transport),
                        scheduling::finite("transport.angle", asked.transport.angle),
                        within("transport.carried", asked.transport.carried, imaging_transport_average, imaging_transport_lowest),
                        scheduling::supplies(request, imaging_relief_role_planes, "planes"))
                  : std::expected<void, scheduling_refusal>{});
    return accepted.transform([&] {
        const auto entire = region_of({}, request.width, request.height);
        const bool partial = region_extent(region) != region_extent(entire);
        const auto update = [&](const char* function, const auto& targets, const scheduling::Reads& reads, bool whole = false, double weight = 1.0) {
            const auto area = whole ? entire : region;
            const auto [width, height] = region_extent(area);
            plan.update({.function = function,
                            .grid = {width, height, 1U},
                            .origin = {static_cast<std::uint32_t>(area.left), static_cast<std::uint32_t>(area.top), 0U},
                            .cut = scheduling_axis_flags_all,
                            .weight = static_cast<float>(weight)},
                targets,
                reads,
                partial && !whole ? scheduling_access_updated : scheduling_access_written);
        };
        const auto any = plan.picture();
        const auto count = most_levels(any);
        const auto mip = [&](const char* function, std::uint32_t level) { return Plan::spread_over({.function = function}, level_of(any, level)); };
        const auto pyramid = [&](scheduling_format format, std::uint32_t first = 0U) {
            auto content = level_of(plan.picture(format), first);
            content.levels = count - first;
            return content;
        };
        const auto written = [](std::uint32_t slot, Resource target, std::uint32_t level) static {
            return texture(slot, target, level == 0U ? scheduling_access_written : scheduling_access_updated, level + 1U);
        };

        // --- [HEIGHTS]

        const auto positions = plan.supplied(imaging_relief_role_mesh_positions);
        const auto charts = plan.supplied(imaging_relief_role_mesh_charts);
        const auto normals = plan.supplied(imaging_relief_role_normals);
        const auto levels = gathers ? plan.result(*gathers, pyramid(scheduling_format_r32_float)) : plan.supplied(imaging_relief_role_levels, pyramid(scheduling_format_any));
        const bool provided = plan.holds(imaging_relief_role_levels) || plan.wants(imaging_relief_role_levels);
        const bool direct = plan.holds(imaging_relief_role_heights) || (normals == Resource::none && !provided && (shades || reduces || gathers));
        const auto source = direct ? plan.required(imaging_relief_role_heights, any) : levels;
        const auto heights = integrates ? integrated(plan, asked, request, normals, charts) : source;
        const auto channel = direct ? asked.channel : 0U;
        const auto first = gathers && heights == levels ? 1U : 0U;
        const auto fills = gathers && asked.complete == 0U ? count - 1U : 0U;
        const auto shares = fills > 1U ? plan.scratch(pyramid(scheduling_format_r32_float, 1U)) : Resource::none;
        std::ranges::for_each(std::views::iota(first, gathers ? count : 0U), [&](std::uint32_t level) {
            const auto previous = level > 0U ? level - 1U : 0U;
            plan.add(mip("relief_level", level),
                {written(0U, levels, level),
                    texture(1U, level == 0U ? heights : levels, scheduling_access_read, level),
                    written(2U, level > 0U && level < fills ? shares : Resource::none, previous),
                    texture(3U, level > 1U ? shares : Resource::none, scheduling_access_read, previous)},
                {.records = {Record{level == 0U ? channel : 0U}}});
        });
        std::ranges::for_each(std::views::indices(fills) | std::views::reverse, [&](std::uint32_t level) {
            plan.add(mip("imaging_height_fill", level),
                {texture(0U, levels, scheduling_access_updated, level + 1U), texture(1U, levels, scheduling_access_read, level + 2U)},
                {.records = {Record{}, Record{asked.domain}}});
        });
        const auto extracted = provided && !integrates ? wanted(imaging_relief_role_heights) : std::nullopt;
        std::ranges::for_each(
            extracted, [&](std::uint32_t role) { update("relief_level", plan.result(role, plan.picture(scheduling_format_r32_float)), {.resources = {levels}, .records = {Record{channel}}}); });

        // --- [NORMALS]

        const auto target = shades.transform([&](std::uint32_t role) { return plan.result(role, plan.picture(scheduling_format_rgba16_float)); });
        const auto directions = reduces ? plan.result(imaging_relief_role_normal_levels, pyramid(scheduling_format_rgba16_float)) : Resource::none;
        const auto spreads = spread ? plan.result(*spread, pyramid(scheduling_format_rgba32_float)) : Resource::none;
        const auto base = normals == Resource::none && reduces && (partial || !target) ? std::optional{directions} : std::nullopt;
        const auto surfaces = std::views::concat(target, base);
        const auto mesh = [&](std::uint32_t role) { return positions == Resource::none || surfaces.empty() ? Resource::none : plan.required(role, any); };
        const auto labels = charts != Resource::none ? charts : mesh(imaging_relief_role_mesh_charts);
        const auto frames = mesh(imaging_relief_role_mesh_normals);
        const auto tangents = mesh(imaging_relief_role_mesh_tangents);
        std::ranges::for_each(surfaces, [&](Resource output) {
            const bool whole = output == directions;
            update("height_normals",
                std::array{output, whole ? spreads : Resource::none},
                {.resources = {heights, Resource::none, Resource::none, positions, labels, frames, tangents}, .records = {Record{channel}, Record{asked.domain}}},
                whole);
        });
        std::ranges::for_each(std::views::iota(base ? 1U : 0U, reduces ? count : 0U), [&](std::uint32_t level) {
            plan.add(mip("height_normals", level),
                {written(0U, directions, level),
                    written(1U, spreads, level),
                    texture(3U, level == 0U ? target.value_or(normals) : directions, scheduling_access_read, level),
                    texture(4U, level == 0U ? Resource::none : spreads, scheduling_access_read, level)},
                {.records = {Record{0U}, Record{asked.domain}}});
        });

        // --- [MEASURES]

        const auto read = [&](const auto& settings) { return scheduling::Reads{.resources = {levels, positions, charts}, .records = {Record{settings}, Record{asked.domain}}}; };
        std::ranges::for_each(
            sky, [&](std::uint32_t role) { update("imaging_relief_sky_view", plan.result(role, plan.picture(scheduling_format_rgba16_float)), read(asked.sky_view), false, horizon_reads(asked)); });
        const auto way = plan.picture(scheduling_format_rg16_float);
        const bool cropped = partial && transport && wanted(imaging_relief_role_flow);
        const auto measured = flows ? plan.result(*flows, way) : plan.supplied(imaging_relief_role_flow, way);
        const auto downhill = cropped ? plan.scratch(way) : measured;
        const auto shape = curves ? plan.result(*curves, plan.picture(scheduling_format_rgba32_float)) : Resource::none;
        const bool together = curves && flows && std::abs(asked.curvature.radius - asked.downslope.radius) <= 0.0F && !(transport && partial);
        const auto separate = std::views::filter([&](std::uint32_t role) { return !together || role == imaging_relief_role_flow; });
        std::ranges::for_each(std::views::concat(curves, flows) | separate, [&](std::uint32_t role) {
            const bool path = role == imaging_relief_role_flow;
            const std::array outputs{!path || together ? shape : Resource::none, path ? downhill : Resource::none};
            update("imaging_relief_shape", outputs, read(path ? asked.downslope : imaging_relief_downslope{.radius = asked.curvature.radius}), path && transport);
        });

        // --- [TRANSPORT]

        std::ranges::for_each(transport, [&](const imaging_relief_transport& settings) {
            const auto targets = planes | std::views::transform([&](std::uint32_t index) { return carried(index) ? plan.result(imaging_relief_role_carried + index, any) : Resource::none; });
            const auto shown = std::array{cropped ? measured : Resource::none};
            const auto sources =
                planes | std::views::transform([&](std::uint32_t index) { return index == 0U || carried(index) ? plan.required(imaging_relief_role_planes + index, any) : Resource::none; });
            const auto path = std::array{downhill, plan.supplied(imaging_relief_role_controls)};
            update("imaging_relief_transport",
                std::views::concat(targets, shown),
                {.resources = std::views::concat(sources, path) | std::ranges::to<std::vector>(), .records = {Record{settings}, Record{asked.domain}}},
                false,
                settings.steps);
        });
        return std::move(plan);
    });
}

}

SCHEDULING_PLAN(imaging_relief, imaging_relief, relief)

}
