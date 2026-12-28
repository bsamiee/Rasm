#include "heights.h"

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
#include <utility>
#include <vector>

#include "domain.h"
#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hpp"
#include "graphics/shading/primitives.h"
#include "sky_view.h"

using graphics::scheduling::as_role;
using graphics::scheduling::every;
using graphics::scheduling::greatest_finite;
using graphics::scheduling::halved;
using graphics::scheduling::least_normal;
using graphics::scheduling::Plan;
using graphics::scheduling::plane;
using graphics::scheduling::Reads;
using graphics::scheduling::Record;
using graphics::scheduling::Resource;
using graphics::scheduling::sized;
using graphics::scheduling::stated;
using graphics::scheduling::texture;
using graphics::scheduling::within;
using graphics::scheduling::within_limits;

namespace {

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [REFUSALS]

auto accepted(const imaging_relief& asked, const scheduling_request& request) -> std::expected<void, scheduling_refusal> {
    const auto& part = asked.part;
    const bool carries = request.wanted >> std::uint32_t{imaging_relief_role_carried} != 0U;
    return sized(request, relief_side).and_then([&] {
        return every(within("domain.texel_size.x", double{asked.domain.texel_size.x}, least_normal, greatest_finite),
            within("domain.texel_size.y", double{asked.domain.texel_size.y}, least_normal, greatest_finite),
            within_limits(asked, asked.relaxation.passes, asked.channel, asked.sky_view.slices, asked.sky_view.steps),
            within("part.x", part.x, 0.0, request.width - 1.0),
            within("part.y", part.y, 0.0, request.height - 1.0),
            within("part.width", part.width, 0.0, request.width - part.x),
            within("part.height", part.height, 0.0, request.height - part.y),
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

auto leveled(scheduling_resource content) -> scheduling_resource {
    content.levels = static_cast<std::uint32_t>(std::bit_width(std::max(content.extent[0], content.extent[1])));
    return content;
}

auto over_level(const char* function, std::uint32_t level, const scheduling_request& request) -> scheduling_pass {
    return {.function = function, .grid = {std::max(request.width >> level, 1U), std::max(request.height >> level, 1U), 1U}, .cut = scheduling_axis_flags_all};
}

constexpr auto writes_after(std::uint32_t first, std::uint32_t level) -> scheduling_access { return level == first ? scheduling_access_written : scheduling_access_updated; }

auto reduce_heights(Plan& plan, Resource heights, Resource levels, const imaging_relief& asked, const scheduling_request& request) -> void {
    const auto count = leveled(plan.picture(scheduling_format_any)).levels;
    const auto shares = asked.complete != 0U ? Resource::none : plan.scratch(leveled(plane(scheduling_format_r16_unorm, std::max(request.width / 2U, 1U), std::max(request.height / 2U, 1U))));
    std::ranges::for_each(std::views::iota(heights == levels ? 1U : 0U, count), [&](std::uint32_t level) {
        plan.add(over_level("relief_level", level, request),
            {texture(0U, levels, writes_after(0U, level), level + 1U),
                texture(1U, level == 0U ? heights : levels, scheduling_access_read, level),
                texture(2U, level > 0U ? shares : Resource::none, writes_after(1U, level), level),
                texture(3U, level > 1U ? shares : Resource::none, scheduling_access_read, level - 1U)},
            {.records = {Record{0U}}});
    });
    std::ranges::for_each(std::views::iota(1U, asked.complete != 0U ? 1U : count) | std::views::reverse, [&](std::uint32_t level) {
        plan.add(over_level("imaging_height_fill", level - 1U, request),
            {texture(0U, levels, scheduling_access_updated, level), texture(1U, levels, scheduling_access_read, level + 1U)},
            {.records = {Record{}, Record{asked.domain}}});
    });
}

auto reduce_normals(Plan& plan, Resource normals, const imaging_relief& asked, const scheduling_request& request) -> void {
    const auto levels = plan.result(imaging_relief_role_normal_levels, leveled(plan.picture(scheduling_format_rgba16_float)));
    const auto spreads = plan.wants(imaging_relief_role_spread_levels) ? plan.result(imaging_relief_role_spread_levels, leveled(plan.picture(scheduling_format_rgba32_float))) : Resource::none;
    std::ranges::for_each(std::views::indices(leveled(plan.picture(scheduling_format_any)).levels), [&](std::uint32_t level) {
        const auto access = writes_after(0U, level);
        plan.add(over_level("height_normals", level, request),
            {texture(0U, levels, access, level + 1U),
                texture(2U, spreads, access, level + 1U),
                texture(3U, level == 0U ? normals : levels, scheduling_access_read, level),
                texture(4U, level == 0U ? Resource::none : spreads, scheduling_access_read, level)},
            {.records = {Record{}, Record{asked.domain}}});
    });
}

// --- [MEASURES]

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

    const auto pyramid = leveled(plan.picture(scheduling_format_r32_float));
    const bool leads = plan.holds(imaging_relief_role_levels);
    const auto levels = leads ? plan.required(imaging_relief_role_levels, leveled(plan.picture(scheduling_format_any))) : plan.result(imaging_relief_role_levels, pyramid);
    const auto pictured = [&] {
        const auto held = plan.required(imaging_relief_role_heights, plan.picture(scheduling_format_any));
        return asked.channel == 0U ? held : plan.run({.function = "relief_level"}, plan.picture(scheduling_format_r32_float), {.resources = {held, Resource::none, Resource::none}, .records = {Record{asked.channel}}});
    };
    const auto heights = plan.holds(imaging_relief_role_heights)           ? pictured()
                         : leads                                           ? levels
                         : plan.holds(imaging_relief_role_normals)         ? integrated(plan, asked, request)
                         : plan.wants(imaging_relief_role_levels)          ? levels
                                                                           : pictured();
    std::ranges::for_each(std::views::indices(leads ? 0 : 1), [&](int) { reduce_heights(plan, heights, levels, asked, request); });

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

}

// --- [EXPORTS] -------------------------------------------------------------------------

extern "C" auto imaging_relief_plan(const imaging_relief* relief, const scheduling_request* request, void* _Nullable storage, std::size_t size, scheduling_refusal* _Nullable refusal) noexcept
    -> std::size_t {
    return stated([&] { return accepted(*relief, *request).transform([&] { return measured(*relief, *request); }); }, storage, size, refusal);
}
