#include "flares.h"

#include <algorithm>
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

auto light_of(const scheduling_request& request) -> scheduling_resource { return plane(scheduling_format_rgba16_float, request.width, request.height); }

// --- [REFUSALS]

template <std::ranges::range Rows>
auto each_accepted(const Rows& rows, auto accept) -> std::expected<void, scheduling_refusal> {
    return std::ranges::fold_left(std::views::enumerate(rows), std::expected<void, scheduling_refusal>{}, [&](const auto& held, const auto& numbered) {
        const auto& [index, row] = numbered;
        return held.and_then([&] { return std::invoke(accept, row, static_cast<std::uint32_t>(index) + 1U); });
    });
}

auto accepted(const imaging_flare_scene& scene) -> std::expected<void, scheduling_refusal> {
    const auto element = [&](const imaging_flare_element& stated, std::uint32_t row) {
        return within("elements.copies", stated.copies, 1.0, imaging_flare_copy_limit, row).and_then([&] { return within("elements.spacing", stated.spacing, least, unbounded, row); }).and_then([&] {
            return within("elements.colors", static_cast<double>(stated.colors.first) + static_cast<double>(stated.colors.count), 0.0, static_cast<double>(scene.color_count), row);
        });
    };
    const auto traced = [&](const Lens_prescription& glass, std::uint32_t) {
        const auto& focus = scene.flare.lens.focus;
        return within("glass.count", glass.count, 2.0, lens_face_limit)
            .and_then([&] { return within("flare.lens.focus.focal_length", focus.focal_length, least, unbounded); })
            .and_then([&] { return within("flare.lens.focus.f_number", focus.f_number, least, unbounded); })
            .and_then([&] { return within("flare.lens.focus.sensor_height", focus.sensor_height, least, unbounded); });
    };
    return within("lamp_count", static_cast<double>(scene.lamp_count), 1.0, imaging_lamp_limit)
        .and_then([&] { return within("flare.elements", scene.flare.elements, 0.0, scene.elements != nullptr ? static_cast<double>(imaging_flare_element_limit) : 0.0); })
        .and_then([&] {
            return each_accepted(listed(scene.lamps, scene.lamp_count), [](const imaging_lamp& lamp, std::uint32_t row) static { return within("lamps.radius", lamp.radius, 0.0, unbounded, row); });
        })
        .and_then([&] { return each_accepted(elements_of(scene), element); })
        .and_then([&] { return each_accepted(listed(scene.glass, 1UZ), traced); });
}

// --- [FLARES]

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

auto planned(const imaging_flare_scene& scene, const scheduling_request& request) -> std::expected<Plan, scheduling_refusal> {
    return accepted(scene).transform([&] {
        Plan plan{request, imaging_flare_role_light};
        const auto supplied = [&](imaging_flare_role role) { return plan.supplied(role, plane(scheduling_format_any, request.width, request.height)); };
        const auto count = static_cast<std::uint32_t>(scene.lamp_count);
        const Record lamps{listed(scene.lamps, scene.lamp_count)};
        const auto picture = supplied(imaging_flare_role_scene);
        const auto depth = supplied(imaging_flare_role_depth);
        const auto strip = as_role(imaging_flare_role_lamps, plane(scheduling_format_rgba32_float, count, 1U));
        const auto measured =
            picture == Resource::none && depth == Resource::none ? Resource::none : plan.run({.function = "imaging_lamp_measure"}, strip, {.resources = {picture, depth}, .records = {lamps}});
        const auto reflections = scene.glass != nullptr ? reflections_of(plan, *scene.glass) : Resource::none;
        const auto elements = scene.flare.elements > 0U ? Record{elements_of(scene)} : Record{imaging_flare_element{}};
        const auto colors =
            scene.color_count > 0U ? Record{listed(static_cast<const std::byte*>(static_cast<const void*>(scene.colors)), scene.color_count * sizeof(packed_float4))} : Record{packed_float4{}};
        const auto light = light_of(request);
        const auto lit = [&](Resource before, std::uint32_t lamp, const scheduling_resource& output) {
            return plan.run({.function = "imaging_flare_draw", .weight = work_of(scene)},
                output,
                {.resources = {measured, reflections, before}, .records = {Record{scene.flare}, lamps, Record{lamp}, elements, colors}});
        };
        const auto before = std::ranges::fold_left(std::views::indices(count - 1U), supplied(imaging_flare_role_before), [&](Resource held, std::uint32_t lamp) { return lit(held, lamp, light); });
        lit(before, count - 1U, as_role(imaging_flare_role_light, light));
        return plan;
    });
}

// --- [GHOSTS_OF_A_PICTURE]

auto planned(const imaging_ghost_copies& ghosts, const scheduling_request& request) -> std::expected<Plan, scheduling_refusal> {
    return within("count", ghosts.count, 1.0, imaging_ghost_limit).transform([&] {
        Plan plan{request, imaging_ghost_role_light};
        const auto light = light_of(request);
        const auto source = plan.supplied(imaging_ghost_role_source, plane(scheduling_format_any, request.width, request.height));
        plan.run({.function = "imaging_ghost_draw", .weight = static_cast<float>(ghosts.count)},
            as_role(imaging_ghost_role_light, light),
            {.resources = {downsampled(plan, source, light, most_levels(light))}, .records = {Record{ghosts}}});
        return plan;
    });
}

// --- [SHAFTS]

auto planned(const imaging_shafts& shafts, const scheduling_request& request) -> std::expected<Plan, scheduling_refusal> {
    return within("samples", shafts.samples, 1.0, imaging_shafts_sample_limit)
        .and_then([&] { return within("falloff", shafts.falloff, 0.0, unbounded); })
        .and_then([&] { return within("lamp.radius", shafts.lamp.radius, 0.0, widest_lamp); })
        .transform([&] {
            Plan plan{request, imaging_shafts_role_light};
            const auto supplied = [&](imaging_shafts_role role) { return plan.supplied(role, plane(scheduling_format_any, request.width, request.height)); };
            const auto light = light_of(request);
            const auto source = supplied(imaging_shafts_role_source);
            const auto depth = supplied(imaging_shafts_role_depth);
            const auto behind = depth != Resource::none ? plan.run({.function = "imaging_shafts_select"}, light, {.resources = {source, depth}, .records = {Record{shafts}}}) : source;
            const auto widest = double{imaging_shafts_level} * double{shafts.lamp.radius} * std::min(request.width, request.height);
            const auto levels = 1U + static_cast<std::uint32_t>(std::ceil(std::log2(std::max(widest, 1.0))));
            const auto softened = levels > 1U ? downsampled(plan, behind, light, levels) : behind;
            plan.run(
                {.function = "imaging_shafts_gather", .weight = static_cast<float>(shafts.samples)}, as_role(imaging_shafts_role_light, light), {.resources = {softened}, .records = {Record{shafts}}});
            return plan;
        });
}

}

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

extern "C" auto imaging_flare_plan(const imaging_flare_scene* scene, const scheduling_request* request, void* storage, std::size_t size, scheduling_refusal* refusal) noexcept -> std::size_t {
    return graphics::scheduling::stated([&] { return graphics::imaging::planned(*scene, *request); }, storage, size, refusal);
}

extern "C" auto imaging_ghost_plan(const imaging_ghost_copies* ghosts, const scheduling_request* request, void* storage, std::size_t size, scheduling_refusal* refusal) noexcept -> std::size_t {
    return graphics::scheduling::stated([&] { return graphics::imaging::planned(*ghosts, *request); }, storage, size, refusal);
}

extern "C" auto imaging_shafts_plan(const imaging_shafts* shafts, const scheduling_request* request, void* storage, std::size_t size, scheduling_refusal* refusal) noexcept -> std::size_t {
    return graphics::scheduling::stated([&] { return graphics::imaging::planned(*shafts, *request); }, storage, size, refusal);
}
