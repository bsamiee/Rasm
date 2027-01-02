#include "flares.h"

#include <algorithm>
#include <cmath>
#include <cstdint>
#include <expected>
#include <functional>
#include <ranges>
#include <span>
#include <utility>

#include "data/outcomes/borrowed.hxx"
#include "graphics/imaging/filters/downsampling.h"
#include "graphics/imaging/filters/downsampling.hxx"
#include "graphics/scheduling/limits.hxx"
#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hxx"

#include "glare.h"
#include "lens.h"
#include "lens.hxx"

namespace graphics::imaging {

namespace {

using data::outcomes::borrowed;
using scheduling::as_role;
using scheduling::constant;
using scheduling::each_row;
using scheduling::entry_within_limits;
using scheduling::every;
using scheduling::inside_whole;
using scheduling::listed;
using scheduling::Plan;
using scheduling::plane;
using scheduling::Reach;
using scheduling::Record;
using scheduling::Resource;
using scheduling::standing_whole;
using scheduling::whole_of;
using scheduling::within;
using scheduling::within_limits;

// --- [VALUES] --------------------------------------------------------------------------

constexpr auto widest_lamp = 16.0;

// --- [TYPES] ---------------------------------------------------------------------------

struct Seen {
    scheduling_resource picture{};
    Resource source{};
    Resource depth{};
    Record part;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto casts(const imaging_shafts& shafts) -> bool { return std::max({shafts.light.x, shafts.light.y, shafts.light.z, shafts.shade}) > 0.0F; }

auto focal_length(const imaging_lens_prescription& glass, float stated) -> float {
    struct Ray {
        double height;
        double slope;
        double index;
    };

    const auto ray = std::ranges::fold_left(std::span{glass.faces}.first(glass.count), Ray{.height = 1.0, .slope = 0.0, .index = 1.0}, [](const Ray& held, const imaging_lens_face& face) static {
        const auto slope = held.slope - held.height * (double{face.index} - held.index) * double{face.curvature};
        return Ray{.height = held.height + double{face.thickness} * slope / double{face.index}, .slope = slope, .index = double{face.index}};
    });
    const auto power = std::abs(ray.slope);
    return power >= 1.0 / scheduling::greatest_finite && power <= 1.0 / scheduling::least_normal ? static_cast<float>(-1.0 / ray.slope) : stated;
}

// --- [REFUSALS]

auto accepted(const imaging_flare_scene& scene, const scheduling_request& request) -> std::expected<void, scheduling_refusal> {
    const auto element = [](const imaging_flare_element& stated, std::uint32_t row) static {
        return every(entry_within_limits<&imaging_flare_scene::elements>(stated, row, stated.copies, stated.spacing),
            within("elements.shape", std::to_underlying(stated.shape), 0U, imaging_flare_shape_opening, row),
            within("elements.color_count", stated.color_count, 0.0, imaging_flare_color_limit, row));
    };
    const auto traced = [&] {
        const auto& focus = scene.flare.lens.focus;
        return every(within("glass.count", scene.glass.count, 2.0, imaging_lens_face_limit), within_limits(scene, focus.focal_length, focus.f_number, focus.sensor_height));
    };
    const auto shaded = [&] { return every(within_limits(scene, scene.shafts.samples, scene.shafts.falloff), within("shafts.lamp.radius", scene.shafts.lamp.radius, 0.0, widest_lamp)); };
    const bool samples = scene.ghosts.count > 0U || casts(scene.shafts);
    return every(scheduling::sized(request),
        scheduling::supplies(request, imaging_flare_role_scene, "scene", samples && !scheduling::includes(request.held, imaging_flare_role_source)),
        within("lamps.count", scene.lamps.count, samples ? 0.0 : 1.0, imaging_lamp_limit),
        within("elements.count", scene.elements.count, 0.0, imaging_flare_element_limit),
        within("halvings", scene.halvings, 0.0, imaging_glare_halving_limit),
        inside_whole(scene, request),
        within_limits(scene, scene.ghosts.count, scene.size))
        .and_then([&] {
            return each_row(borrowed(scene.lamps), [](const imaging_lamp& lamp, std::uint32_t row) static { return entry_within_limits<&imaging_flare_scene::lamps>(lamp, row, lamp.radius); });
        })
        .and_then([&] { return each_row(borrowed(scene.elements), element); })
        .and_then([&] { return scene.glass.count > 0U ? traced() : std::expected<void, scheduling_refusal>{}; })
        .and_then([&] { return casts(scene.shafts) ? shaded() : std::expected<void, scheduling_refusal>{}; });
}

// --- [PARTS]

auto reflections_of(Plan& plan, const imaging_lens_prescription& glass, bool cylindrical) -> Resource {
    const auto rows = glass.count * (glass.count - 1U) / 2U;
    const auto axes = cylindrical ? 2U : 1U;
    const auto table = plane(scheduling_format_rgba32_float, axes * imaging_reflection_columns, rows);
    return plan.prepared(imaging_flare_role_reflections, table, [&](Plan& made) {
        return made.run({.function = "imaging_lens_reflections", .grid = {axes, rows, 1U}},
            as_role(imaging_flare_role_reflections, table),
            {.records = {Record{glass}}, .constants = {constant(imaging_flare_constant_cylindrical, cylindrical)}});
    });
}

auto selected(Plan& plan, const imaging_flare_scene& scene, Resource picture, const scheduling_resource& given, const scheduling_resource& copy) -> Resource {
    const auto chosen = [&] {
        const Record selection{imaging_glare{.threshold = scene.threshold, .knee = scene.knee, .opacity = 1.0F}};
        return plan.run(
            {.function = "imaging_glare_source"}, copy, {.resources = {picture, plan.supplied(imaging_flare_role_coverage, given), Resource::none}, .records = {selection}, .reach = {Reach{}}});
    };
    return plan.holds(imaging_flare_role_source) || picture == Resource::none ? plan.supplied(imaging_flare_role_source, given) : chosen();
}

auto shaded(Plan& plan, const imaging_shafts& shafts, const Seen& seen, Resource before, const scheduling_resource& output) -> Resource {
    const auto behind = seen.depth != Resource::none
                            ? plan.run({.function = "imaging_shafts_select"}, seen.picture, {.resources = {seen.source, seen.depth}, .records = {Record{shafts}}, .reach = {Reach{}}})
                            : seen.source;
    const auto widest = 0.5F * shafts.lamp.radius * static_cast<float>(std::min(seen.picture.extent[0], seen.picture.extent[1]));
    const auto levels = std::min(1U + static_cast<std::uint32_t>(std::ceil(imaging_downsample_level(widest))), most_levels(seen.picture));
    return plan.run({.function = "imaging_shafts_gather", .weight = static_cast<float>(shafts.samples)},
        output,
        {.resources = {before, levels > 1U ? downsampled(plan, behind, seen.picture, levels) : behind}, .records = {Record{shafts}, seen.part}, .reach = {Reach{}}});
}

// --- [PLANS]

auto planned(const imaging_flare_scene& scene, const scheduling_request& request) -> std::expected<Plan, scheduling_refusal> {
    return accepted(scene, request).transform([&] {
        Plan plan{request, imaging_flare_role_light};
        const auto light = plan.picture(scheduling_format_rgba16_float);
        const auto whole = whole_of(scene, request);
        const auto copy = standing_whole(plane(light.format, std::max(whole.x >> scene.halvings, 1U), std::max(whole.y >> scene.halvings, 1U)));
        auto given = copy;
        given.format = scheduling_format_any;
        const auto picture = plan.supplied(imaging_flare_role_scene, given);
        const auto lamps = borrowed(scene.lamps);
        const auto cast = casts(scene.shafts) ? std::max(scene.lamps.count, 1U) : 0U;
        const bool imaged = scene.ghosts.count > 0U;
        const bool sampled = cast > 0U || imaged;
        const Seen seen{
            .picture = copy,
            .source = sampled ? selected(plan, scene, picture, given, copy) : Resource::none,
            .depth = plan.supplied(imaging_flare_role_depth, given),
            .part = Record{imaging_flare_part{.origin = {static_cast<float>(scene.origin.x), static_cast<float>(scene.origin.y)}, .whole = {static_cast<float>(whole.x), static_cast<float>(whole.y)}}}
        };
        const auto drawn = borrowed(scene.elements);
        auto flare = scene.flare;
        flare.elements = static_cast<std::uint32_t>(drawn.size());
        flare.lens.focus.focal_length = focal_length(scene.glass, flare.lens.focus.focal_length);
        flare.lens = imaging_lens_stopped(flare.lens, whole.x, whole.y);
        const bool shaped = !drawn.empty() || scene.glass.count > 0U;
        const auto lit = shaped || !sampled ? scene.lamps.count : 0U;
        const auto strip = as_role(imaging_flare_role_lamps, plane(scheduling_format_rgba32_float, std::max(scene.lamps.count, 1U), 1U));
        const Record lens_flare{flare};
        const Record rows{lamps};
        const auto scaled = [size = scene.size](const imaging_flare_element& element) { return imaging_flare_element_scaled(element, size); };
        const auto elements = listed(drawn | std::views::transform(scaled), imaging_flare_element{});
        const auto measured = plan.holds(imaging_flare_role_lamps) || lit == 0U || (picture == Resource::none && seen.depth == Resource::none)
                                  ? plan.supplied(imaging_flare_role_lamps, strip)
                                  : plan.run({.function = "imaging_lamp_measure"}, strip, {.resources = {picture, seen.depth}, .records = {rows, seen.part}, .reach = {Reach{}}});
        const bool cylindrical = std::ranges::any_of(std::span{scene.glass.faces}.first(scene.glass.count), [](const imaging_lens_face& face) static { return face.cylinder != 0.0F; });
        const auto reflections = scene.glass.count > 0U ? reflections_of(plan, scene.glass, cylindrical) : Resource::none;
        const auto opening = shaped ? prepared_opening(plan, flare.lens, imaging_flare_role_aperture, imaging_flare_role_opening) : Resource::none;
        const auto weight = std::ranges::fold_left(drawn | std::views::transform(&imaging_flare_element::copies), 1U + scene.glass.count, std::plus{});
        const auto shapes = std::ranges::fold_left(drawn, 0U, [](std::uint32_t mask, const imaging_flare_element& element) static { return mask | 1U << std::to_underlying(element.shape); });
        const auto flared = [&](Resource before, std::uint32_t lamp) {
            return plan.run({.function = "imaging_flare_draw", .weight = static_cast<float>(weight)},
                light,
                {.resources = {before, measured, reflections, opening},
                    .records = {lens_flare, rows, Record{lamp}, elements, seen.part},
                    .constants =
                        {constant(imaging_flare_constant_cylindrical, cylindrical),
                            constant(imaging_flare_constant_reflections, reflections != Resource::none && flare.reflected > 0.0F),
                            constant(imaging_flare_constant_shapes, shapes)},
                    .reach = {Reach{}}});
        };
        const auto barred = [&](Resource before, std::uint32_t lamp) {
            auto shafts = scene.shafts;
            shafts.lamp = lamp < lamps.size() ? lamps[lamp] : scene.shafts.lamp;
            return shaded(plan, shafts, seen, before, light);
        };
        const auto reflected = std::ranges::fold_left(std::views::indices(lit), plan.supplied(imaging_flare_role_before), flared);
        const auto shafts = std::ranges::fold_left(std::views::indices(cast), reflected, barred);
        const auto mirrored = [&] {
            return plan.run({.function = "imaging_ghost_draw", .weight = static_cast<float>(scene.ghosts.count)},
                light,
                {.resources = {shafts, downsampled(plan, seen.source, copy, most_levels(copy))}, .records = {Record{scene.ghosts}, seen.part}, .reach = {Reach{}}});
        };
        plan.deliver(imaging_flare_role_light, imaged ? mirrored() : shafts);
        return plan;
    });
}

}

// --- [INTERFACE]

SCHEDULING_PLAN(imaging_flare, imaging_flare_scene, scene)

}
