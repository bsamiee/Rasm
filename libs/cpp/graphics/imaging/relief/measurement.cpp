#include "measurement.h"

#include <algorithm>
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

#include "conversion.h"
#include "domain.h"
#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hpp"
#include "regions.h"
#include "sky_view.h"

using graphics::scheduling::buffer;
using graphics::scheduling::Plan;
using graphics::scheduling::plane;
using graphics::scheduling::Reads;
using graphics::scheduling::Record;
using graphics::scheduling::Resource;
using graphics::scheduling::stated;
using graphics::scheduling::within;

namespace {

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [ARGUMENTS]

auto texture(std::uint32_t slot, Resource resource, scheduling_access access = scheduling_access_read, std::uint32_t level = 0U) -> scheduling_argument {
    return {.kind = scheduling_argument_kind_texture, .slot = slot, .resource = std::to_underlying(resource), .access = access, .level = level};
}

auto storage(std::uint32_t slot, Resource resource, scheduling_access access = scheduling_access_read) -> scheduling_argument {
    return {.kind = scheduling_argument_kind_buffer, .slot = slot, .resource = std::to_underlying(resource), .access = access};
}

// --- [REFUSALS]

auto accepted(const Relief_domain& domain, const scheduling_request& request) -> std::expected<void, scheduling_refusal> {
    constexpr double least = std::numeric_limits<float>::min();
    constexpr double most = std::numeric_limits<float>::max();
    return within("width", request.width, 1.0, relief_side)
        .and_then([&] { return within("height", request.height, 1.0, relief_side); })
        .and_then([&] { return within("domain.texel_size.x", double{domain.texel_size.x}, least, most); })
        .and_then([&] { return within("domain.texel_size.y", double{domain.texel_size.y}, least, most); });
}

auto accepted(const Relief_measurement& asked, const scheduling_request& request) -> std::expected<void, scheduling_refusal> {
    const auto& part = asked.part;
    const bool carries = request.wanted >> std::uint32_t{relief_role_carried} != 0U;
    return accepted(asked.domain, request)
        .and_then([&] { return within("channel", asked.channel, 0.0, 3.0); })
        .and_then([&] { return within("part.x", part.x, 0.0, request.width - 1.0); })
        .and_then([&] { return within("part.y", part.y, 0.0, request.height - 1.0); })
        .and_then([&] { return within("part.width", part.width, 0.0, request.width - part.x); })
        .and_then([&] { return within("part.height", part.height, 0.0, request.height - part.y); })
        .and_then([&] { return within("sky_view.slices", asked.sky_view.slices, 0.0, relief_slices); })
        .and_then([&] { return within("sky_view.steps", asked.sky_view.steps, 0.0, relief_steps); })
        .and_then([&] { return within("transport.steps", asked.transport.steps, carries ? 1.0 : 0.0, relief_steps); });
}

// --- [RELIEF]

auto leveled(Plan& plan, const Relief_measurement& asked, const scheduling_request& request) -> Resource {
    auto content = plane(scheduling_format_r32_float, request.width, request.height);
    content.levels = static_cast<std::uint32_t>(std::bit_width(std::max(request.width, request.height)));
    const auto reduced = [&] {
        const auto heights = plan.supplied(relief_role_heights, plane(scheduling_format_any, request.width, request.height));
        const auto held = plan.result(relief_role_levels, content);
        std::ranges::for_each(std::views::indices(content.levels), [&](std::uint32_t level) {
            const bool first = level == 0U;
            plan.add({.function = "relief_statistics", .grid = {std::max(request.width >> level, 1U), std::max(request.height >> level, 1U), 1U}, .cut = scheduling_axis_flags_all},
                {texture(0U, held, first ? scheduling_access_written : scheduling_access_updated, level + 1U),
                    texture(1U, first ? heights : held, scheduling_access_read, level),
                    texture(2U, Resource::none),
                    texture(3U, Resource::none)},
                {.records = {Record{Relief_level{.channel = first ? asked.channel : 0U}}}});
        });
        return held;
    };
    return plan.holds(relief_role_levels) ? plan.supplied(relief_role_levels, content) : reduced();
}

auto horizon_reads(const Relief_measurement& asked) -> double {
    const auto& [radius, slices, steps] = asked.sky_view;
    const auto samples = steps > 0U ? std::max(steps, 2U) : std::uint32_t{relief_directions};
    const auto reach = std::min(double{relief_side}, double{radius} / double{std::min(asked.domain.texel_size.x, asked.domain.texel_size.y)});
    const auto spacing = std::log2(std::max(reach, 1.0)) / (samples - 1U);
    const auto refined = std::min<double>(std::numeric_limits<float>::digits, std::ceil(std::log2(std::max(reach * spacing * std::numbers::ln2, 1.0))));
    const auto along = reach < 1.0 ? 0.0 : samples + 2.0 * refined;
    return (slices > 0U ? slices : std::uint32_t{relief_directions}) * (1.0 + 2.0 * along);
}

auto measured(const Relief_measurement& asked, const scheduling_request& request) -> Plan {
    Plan plan{request, relief_role_sky};
    const auto& part = asked.part;
    const auto image = [&](scheduling_format format) { return plane(format, request.width, request.height); };
    const auto whole = [&](const char* function) { return scheduling_pass{.function = function, .grid = {request.width, request.height, 1U}, .cut = scheduling_axis_flags_all}; };
    const auto over = [&](const char* function, double weight) {
        return scheduling_pass{
            .function = function,
            .grid = {part.width > 0U ? part.width : request.width - part.x, part.height > 0U ? part.height : request.height - part.y, 1U},
            .origin = {part.x, part.y, 0U},
            .cut = scheduling_axis_flags_all,
            .weight = static_cast<float>(weight)
        };
    };
    const auto measure = [&](const scheduling_pass& pass, Resource target, const auto& settings, Resource levels) {
        plan.update(pass, target, {.resources = {levels}, .records = {Record{settings}, Record{asked.domain}}}, scheduling_access_written);
    };
    const auto planes = std::views::indices(std::uint32_t{relief_planes});
    const auto wanted = [&](std::uint32_t index) { return plan.wants(relief_role_carried + index); };
    const bool carries = std::ranges::any_of(planes, wanted);

    // --- [MEASURES]

    const auto levels = leveled(plan, asked, request);
    const auto way = image(scheduling_format_rg16_float);
    const auto flow = plan.result(relief_role_flow, way);
    measure(over("relief_sky_view", horizon_reads(asked)), plan.result(relief_role_sky, image(scheduling_format_rgba16_float)), asked.sky_view, levels);
    measure(over("relief_curvature", 1.0), plan.result(relief_role_curvature, image(scheduling_format_rgba32_float)), asked.curvature, levels);
    measure(carries ? whole("relief_downslope") : over("relief_downslope", 1.0), flow, asked.downslope, levels);

    // --- [TRANSPORT]

    std::vector<scheduling_argument> arguments{};
    std::ranges::transform(planes, std::back_inserter(arguments), [&](std::uint32_t index) {
        return texture(index, wanted(index) ? plan.result(relief_role_carried + index, image(scheduling_format_any)) : Resource::none, scheduling_access_written);
    });
    std::ranges::transform(
        planes, std::back_inserter(arguments), [&](std::uint32_t index) { return texture(relief_planes + index, plan.supplied(relief_role_planes + index, image(scheduling_format_any))); });
    arguments.push_back(texture(2U * relief_planes, plan.holds(relief_role_flow) ? plan.supplied(relief_role_flow, way) : flow));
    arguments.push_back(texture(2U * relief_planes + 1U, plan.supplied(relief_role_controls, image(scheduling_format_any))));
    plan.add(over("relief_transport", asked.transport.steps), std::move(arguments), {.records = {Record{asked.transport}, Record{asked.domain}}});
    return plan;
}

// --- [REGIONS]

auto searched(const Region_search& asked, const scheduling_request& request) -> Plan {
    constexpr auto texels_a_region = 16U;
    constexpr auto straight_lines = 2U;
    Plan plan{request, region_role_numbers};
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
    const auto supplied = [&](region_role role) { return plan.supplied(role, image(scheduling_format_any)); };
    const auto held = [&](region_role role, const scheduling_resource& content, Resource made) { return plan.holds(role) ? plan.supplied(role, content) : made; };

    const auto linked = image(scheduling_format_r32_uint);
    const auto pieced = buffer(rule.capacity * sizeof(Region_piece));
    const auto shaped = buffer(rule.capacity * sizeof(Region));
    const auto values = supplied(region_role_values);
    const auto elements = supplied(region_role_elements);
    const auto labels = plan.result(region_role_labels, linked);
    const auto counts = plan.result(region_role_counts, buffer((height + 1U) * sizeof(std::uint32_t)));
    const auto pieces = plan.result(region_role_pieces, pieced);
    const auto links = plan.scratch(buffer(std::uint64_t{sides} * lines * sizeof(Region_link)));
    const auto regions = plan.result(region_role_regions, shaped);
    const Reads search{.records = {Record{rule}, Record{asked.domain}}};

    // --- [LABELS]

    plan.add(
        pass("region_runs", height, 1U, width), {texture(0U, values), texture(1U, elements), texture(2U, labels, scheduling_access_written), storage(2U, counts, scheduling_access_written)}, search);
    plan.add(pass("region_joins", width, height), {texture(0U, values), texture(1U, elements), texture(2U, labels, scheduling_access_updated)}, search);
    plan.add(pass("region_roots", width, height), {texture(2U, labels, scheduling_access_updated), storage(2U, counts, scheduling_access_updated)}, search);
    plan.add(pass("region_offsets", 1U, 1U, height), {texture(2U, labels), storage(2U, counts, scheduling_access_updated)}, search);
    plan.add(pass("region_numbers", height, 1U, width),
        {texture(2U, labels, scheduling_access_updated), storage(2U, counts), storage(3U, pieces, scheduling_access_written), storage(5U, regions, scheduling_access_written)},
        search);

    // --- [SEAMS]

    plan.add(pass("region_seams", sides, lines),
        {texture(0U, values), texture(1U, elements), texture(2U, labels), storage(3U, pieces, scheduling_access_updated), storage(4U, links, scheduling_access_written)},
        search);
    plan.add(pass("region_places", rule.capacity), {storage(2U, counts), storage(3U, pieces, scheduling_access_updated), storage(4U, links), storage(5U, regions, scheduling_access_updated)}, search);

    // --- [MEASURES]

    plan.add(pass("region_measures", height, 1U, width), {texture(2U, labels), storage(3U, pieces, scheduling_access_updated)}, search);
    plan.add(pass("region_shapes", rule.capacity), {storage(2U, counts), storage(3U, pieces), storage(5U, regions, scheduling_access_updated)}, search);

    // --- [FRAMES]

    const auto framed = [&](std::uint32_t slot, region_role role) {
        return texture(slot, plan.wants(role) ? plan.result(role, image(scheduling_format_rgba32_float)) : Resource::none, scheduling_access_written);
    };
    plan.add(pass("region_frames", width, height),
        {texture(0U, plan.result(region_role_numbers, image(scheduling_format_rg32_uint)), scheduling_access_written),
            framed(1U, region_role_places),
            texture(2U, held(region_role_labels, linked, labels)),
            framed(3U, region_role_cuts),
            framed(4U, region_role_lifts),
            storage(3U, held(region_role_pieces, pieced, pieces)),
            storage(5U, held(region_role_regions, shaped, regions))},
        {.records = {Record{asked.stock}, Record{asked.domain}}});
    return plan;
}

}

// --- [EXPORTS] -------------------------------------------------------------------------

size_t imaging_relief_plan(
    const Relief_measurement* const measurement, const scheduling_request* const request, void* _Nullable const storage, const size_t size, scheduling_refusal* _Nullable const refusal) {
    return stated([&] { return accepted(*measurement, *request).transform([&] { return measured(*measurement, *request); }); }, storage, size, refusal);
}

size_t imaging_regions_plan(const Region_search* const search, const scheduling_request* const request, void* _Nullable const storage, const size_t size, scheduling_refusal* _Nullable const refusal) {
    return stated(
        [&] { return accepted(search->domain, *request).and_then([&] { return within("rule.channel", search->rule.channel, 0.0, 3.0); }).transform([&] { return searched(*search, *request); }); },
        storage,
        size,
        refusal);
}
