#include "flares.h"

#include <algorithm>
#include <array>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <functional>
#include <limits>
#include <ranges>
#include <span>
#include <utility>

#include "graphics/imaging/filters/downsampling.h"
#include "graphics/imaging/filters/downsampling.hpp"
#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hpp"
#include "lens.h"

namespace graphics::imaging {

namespace {

using scheduling::as_role;
using scheduling::each_row;
using scheduling::listed;
using scheduling::Plan;
using scheduling::plane;
using scheduling::Record;
using scheduling::Resource;
using scheduling::within;

constexpr auto least = double{std::numeric_limits<float>::min()};
constexpr auto unbounded = std::numeric_limits<double>::max();
constexpr auto widest_lamp = 16.0;

// --- [OPERATIONS] ----------------------------------------------------------------------

auto elements_of(const imaging_flare_scene& scene) -> std::span<const imaging_flare_element> { return listed(scene.elements, scene.flare.elements); }

// --- [REFUSALS]

auto accepted(const imaging_flare_scene& scene) -> std::expected<void, scheduling_refusal> {
    const auto element = [&](const imaging_flare_element& stated, std::uint32_t row) {
        return within("elements.copies", stated.copies, 1.0, imaging_flare_copy_limit, row).and_then([&] { return within("elements.spacing", stated.spacing, least, unbounded, row); }).and_then([&] {
            return within("elements.colors", static_cast<double>(stated.colors.first) + static_cast<double>(stated.colors.count), 0.0, scene.color_count, row);
        });
    };
    const auto traced = [&](const Lens_prescription& glass, std::uint32_t) {
        const auto& focus = scene.flare.lens.focus;
        return within("glass.count", glass.count, 2.0, lens_face_limit)
            .and_then([&] { return within("flare.lens.focus.focal_length", focus.focal_length, least, unbounded); })
            .and_then([&] { return within("flare.lens.focus.f_number", focus.f_number, least, unbounded); })
            .and_then([&] { return within("flare.lens.focus.sensor_height", focus.sensor_height, least, unbounded); });
    };
    const auto shaded = [](const imaging_shafts& shafts, std::uint32_t) static {
        return within("shafts.samples", shafts.samples, 1.0, imaging_shafts_sample_limit).and_then([&] { return within("shafts.falloff", shafts.falloff, 0.0, unbounded); }).and_then([&] {
            return within("shafts.lamp.radius", shafts.lamp.radius, 0.0, widest_lamp);
        });
    };
    return within("lamp_count", scene.lamp_count, scene.ghosts != nullptr || scene.shafts != nullptr ? 0.0 : 1.0, imaging_lamp_limit)
        .and_then([&] { return within("flare.elements", scene.flare.elements, 0.0, scene.elements != nullptr ? static_cast<double>(imaging_flare_element_limit) : 0.0); })
        .and_then([&] {
            return each_row(listed(scene.lamps, scene.lamp_count), [](const imaging_lamp& lamp, std::uint32_t row) static { return within("lamps.radius", lamp.radius, 0.0, unbounded, row); });
        })
        .and_then([&] { return each_row(elements_of(scene), element); })
        .and_then([&] { return each_row(listed(scene.glass, 1UZ), traced); })
        .and_then([&] { return each_row(listed(scene.shafts, 1UZ), shaded); })
        .and_then([&] {
            return each_row(listed(scene.ghosts, 1UZ), [](const imaging_ghost_copies& ghosts, std::uint32_t) static { return within("ghosts.count", ghosts.count, 1.0, imaging_ghost_limit); });
        });
}

// --- [PARTS]

auto reflections_of(Plan& plan, const Lens_prescription& glass) -> Resource {
    const auto rows = glass.count * (glass.count - 1U) / 2U;
    const auto table = plane(scheduling_format_rgba32_float, imaging_reflection_columns, rows);
    return plan.prepared(imaging_flare_role_reflections, table, [&](Plan& made) {
        return made.run({.function = "imaging_lens_reflections", .grid = {1U, rows, 1U}}, as_role(imaging_flare_role_reflections, table), {.records = {Record{glass}}});
    });
}

auto work_of(const imaging_flare_scene& scene) -> float {
    const auto copies = std::ranges::fold_left(elements_of(scene) | std::views::transform(&imaging_flare_element::copies), 0U, std::plus{});
    return static_cast<float>(1U + copies + (scene.glass != nullptr ? scene.glass->count : 0U));
}

auto shaded(Plan& plan, const imaging_shafts& shafts, Resource source, Resource depth, Resource before, const scheduling_resource& output) -> Resource {
    const auto light = plane(output.format, output.extent[0], output.extent[1]);
    const auto behind = depth != Resource::none ? plan.run({.function = "imaging_shafts_select"}, light, {.resources = {source, depth}, .records = {Record{shafts}}}) : source;
    const auto widest = 0.5F * shafts.lamp.radius * static_cast<float>(std::min(light.extent[0], light.extent[1]));
    const auto levels = 1U + static_cast<std::uint32_t>(std::ceil(imaging_downsample_level(widest)));
    return plan.run({.function = "imaging_shafts_gather", .weight = static_cast<float>(shafts.samples)},
        output,
        {.resources = {before, levels > 1U ? downsampled(plan, behind, light, levels) : behind}, .records = {Record{shafts}}});
}

auto planned(const imaging_flare_scene& scene, const scheduling_request& request) -> std::expected<Plan, scheduling_refusal> {
    return accepted(scene).transform([&] {
        Plan plan{request, imaging_flare_role_light};
        const auto light = plane(scheduling_format_rgba16_float, request.width, request.height);
        const auto picture = plane(scheduling_format_any, request.width, request.height);
        const auto source = plan.supplied(imaging_flare_role_source, picture);
        const auto depth = plan.supplied(imaging_flare_role_depth, picture);
        const auto seen = plan.supplied(imaging_flare_role_scene, picture);
        const auto count = static_cast<std::uint32_t>(scene.lamp_count);
        const auto strip = as_role(imaging_flare_role_lamps, plane(scheduling_format_rgba32_float, count, 1U));
        const void* const tints = scene.colors;
        const Record lamps{listed(scene.lamps, scene.lamp_count)};
        const auto elements = scene.flare.elements > 0U ? Record{elements_of(scene)} : Record{imaging_flare_element{}};
        const auto colors = scene.color_count > 0U ? Record{listed(static_cast<const std::byte*>(tints), scene.color_count * sizeof(packed_float4))} : Record{std::array<float, 4>{}};
        const auto measured =
            seen == Resource::none && depth == Resource::none ? Resource::none : plan.run({.function = "imaging_lamp_measure"}, strip, {.resources = {seen, depth}, .records = {lamps}});
        const auto reflections = scene.glass != nullptr ? reflections_of(plan, *scene.glass) : Resource::none;
        const auto lit = [&](Resource before, std::uint32_t lamp, const scheduling_resource& output) {
            return plan.run({.function = "imaging_flare_draw", .weight = work_of(scene)},
                output,
                {.resources = {before, measured, reflections}, .records = {Record{scene.flare}, lamps, Record{lamp}, elements, colors}});
        };
        const auto parts = count + (scene.shafts != nullptr ? 1U : 0U) + (scene.ghosts != nullptr ? 1U : 0U);
        const auto imaged = [&](Resource before, const scheduling_resource& output) {
            return plan.run({.function = "imaging_ghost_draw", .weight = static_cast<float>(scene.ghosts->count)},
                output,
                {.resources = {before, downsampled(plan, source, light, most_levels(light))}, .records = {Record{*scene.ghosts}}});
        };
        const auto added = [&](Resource before, std::uint32_t part) {
            const auto output = part + 1U == parts ? as_role(imaging_flare_role_light, light) : light;
            return part < count ? lit(before, part, output) : part == count && scene.shafts != nullptr ? shaded(plan, *scene.shafts, source, depth, before, output) : imaged(before, output);
        };
        added(std::ranges::fold_left(std::views::indices(parts - 1U), plan.supplied(imaging_flare_role_before, picture), added), parts - 1U);
        return plan;
    });
}

}

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

extern "C" auto imaging_flare_plan(const imaging_flare_scene* scene, const scheduling_request* request, void* storage, std::size_t size, scheduling_refusal* refusal) noexcept -> std::size_t {
    return graphics::scheduling::stated([&] { return graphics::imaging::planned(*scene, *request); }, storage, size, refusal);
}
