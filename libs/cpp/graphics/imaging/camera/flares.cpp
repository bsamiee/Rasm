#include "flares.h"

#include <algorithm>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <functional>
#include <ranges>
#include <span>
#include <vector>

#include "data/outcomes/borrowed.hxx"
#include "glare.h"
#include "graphics/imaging/filters/downsampling.h"
#include "graphics/imaging/filters/downsampling.hxx"
#include "graphics/scheduling/limits.hxx"
#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hxx"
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
    scheduling_resource picture;
    Resource source;
    Resource depth;
    imaging_flare_part part;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto rows_of(const auto& rows) { return borrowed(rows.first, rows.count); }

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

auto is_cylindrical(const imaging_lens_prescription& glass) -> bool {
    return std::ranges::any_of(std::span{glass.faces}.first(glass.count), [](const imaging_lens_face& face) static { return face.cylinder != 0.0F; });
}

auto sized_by(imaging_flare_element element, float size) -> imaging_flare_element {
    element.size *= size;
    element.width *= size;
    element.softness *= size;
    element.pitch *= size;
    element.offset = {size * element.offset.x, size * element.offset.y};
    return element;
}

// --- [REFUSALS]

auto accepted(const imaging_flare_scene& scene, const scheduling_request& request) -> std::expected<void, scheduling_refusal> {
    const auto element = [](const imaging_flare_element& stated, std::uint32_t row) static {
        return entry_within_limits<&imaging_flare_scene::elements>(stated, row, stated.copies, stated.spacing).and_then([&] {
            return within("elements.color_count", stated.color_count, 0.0, imaging_flare_color_limit, row);
        });
    };
    const auto traced = [&] {
        const auto& focus = scene.flare.lens.focus;
        return every(within("glass.count", scene.glass.count, 2.0, imaging_lens_face_limit), within_limits(scene, focus.focal_length, focus.f_number, focus.sensor_height));
    };
    const auto shaded = [&] { return every(within_limits(scene, scene.shafts.samples, scene.shafts.falloff), within("shafts.lamp.radius", scene.shafts.lamp.radius, 0.0, widest_lamp)); };
    const std::expected<void, scheduling_refusal> none{};
    return every(within("lamps.count", scene.lamps.count, scene.ghosts.count > 0U || casts(scene.shafts) ? 0.0 : 1.0, imaging_lamp_limit),
        within("elements.count", scene.elements.count, 0.0, imaging_flare_element_limit),
        within("halvings", scene.halvings, 0.0, imaging_glare_halving_limit),
        inside_whole(scene, request),
        within_limits(scene, scene.ghosts.count, scene.size))
        .and_then(
            [&] { return each_row(rows_of(scene.lamps), [](const imaging_lamp& lamp, std::uint32_t row) static { return entry_within_limits<&imaging_flare_scene::lamps>(lamp, row, lamp.radius); }); })
        .and_then([&] { return each_row(rows_of(scene.elements), element); })
        .and_then([&] { return scene.glass.count > 0U ? traced() : none; })
        .and_then([&] { return casts(scene.shafts) ? shaded() : none; });
}

// --- [PARTS]

auto reflections_of(Plan& plan, const imaging_lens_prescription& glass) -> Resource {
    const auto rows = glass.count * (glass.count - 1U) / 2U;
    const bool cylindrical = is_cylindrical(glass);
    const auto axes = cylindrical ? 2U : 1U;
    const auto table = plane(scheduling_format_rgba32_float, axes * imaging_reflection_columns, rows);
    return plan.prepared(imaging_flare_role_reflections, table, [&](Plan& made) {
        return made.run({.function = "imaging_lens_reflections", .grid = {axes, rows, 1U}},
            as_role(imaging_flare_role_reflections, table),
            {.records = {Record{glass}}, .constants = {constant(imaging_flare_constant_cylindrical, cylindrical)}});
    });
}

auto work_of(const imaging_flare_scene& scene) -> float {
    const auto copies = std::ranges::fold_left(rows_of(scene.elements) | std::views::transform(&imaging_flare_element::copies), 0U, std::plus{});
    return static_cast<float>(1U + copies + scene.glass.count);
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
    const auto levels = 1U + static_cast<std::uint32_t>(std::min(std::ceil(imaging_downsample_level(widest)), static_cast<float>(most_levels(seen.picture) - 1U)));
    return plan.run({.function = "imaging_shafts_gather", .weight = static_cast<float>(shafts.samples)},
        output,
        {.resources = {before, levels > 1U ? downsampled(plan, behind, seen.picture, levels) : behind}, .records = {Record{shafts}, Record{seen.part}}, .reach = {Reach{}}});
}

auto planned(const imaging_flare_scene& scene, const scheduling_request& request) -> std::expected<Plan, scheduling_refusal> {
    return accepted(scene, request).transform([&] {
        Plan plan{request, imaging_flare_role_light};
        const auto light = plan.picture(scheduling_format_rgba16_float);
        const auto whole = whole_of(scene, request);
        const auto copy = standing_whole(plane(light.format, std::max(whole.x >> scene.halvings, 1U), std::max(whole.y >> scene.halvings, 1U)));
        const auto given = standing_whole(plane(scheduling_format_any, copy.extent[0], copy.extent[1]));
        const auto picture = plan.supplied(imaging_flare_role_scene, given);
        const auto lamps = rows_of(scene.lamps);
        const auto cast = casts(scene.shafts) ? std::max(scene.lamps.count, 1U) : 0U;
        const auto imaged = scene.ghosts.count > 0U ? 1U : 0U;
        const Seen seen{
            .picture = copy,
            .source = cast + imaged > 0U ? selected(plan, scene, picture, given, copy) : Resource::none,
            .depth = plan.supplied(imaging_flare_role_depth, given),
            .part = {.origin = {static_cast<float>(scene.origin.x), static_cast<float>(scene.origin.y)}, .whole = {static_cast<float>(whole.x), static_cast<float>(whole.y)}}
        };
        const auto drawn =
            rows_of(scene.elements) | std::views::transform([size = scene.size](const imaging_flare_element& element) { return sized_by(element, size); }) | std::ranges::to<std::vector>();
        auto flare = scene.flare;
        flare.elements = static_cast<std::uint32_t>(drawn.size());
        flare.lens.focus.focal_length = focal_length(scene.glass, flare.lens.focus.focal_length);
        flare.lens = imaging_lens_stopped(flare.lens, whole.x, whole.y);
        const auto lit = drawn.empty() && scene.glass.count == 0U && cast + imaged > 0U ? 0U : scene.lamps.count;
        const auto strip = as_role(imaging_flare_role_lamps, plane(scheduling_format_rgba32_float, std::max(scene.lamps.count, 1U), 1U));
        const Record part{seen.part};
        const Record rows{lamps};
        const auto elements = listed(drawn, imaging_flare_element{});
        const auto measured = plan.holds(imaging_flare_role_lamps) || lit == 0U || (picture == Resource::none && seen.depth == Resource::none)
                                  ? plan.supplied(imaging_flare_role_lamps, strip)
                                  : plan.run({.function = "imaging_lamp_measure"}, strip, {.resources = {picture, seen.depth}, .records = {rows, part}, .reach = {Reach{}}});
        const auto reflections = scene.glass.count > 0U ? reflections_of(plan, scene.glass) : Resource::none;
        const auto opening =
            scene.glass.count > 0U || !drawn.empty() ? prepared_opening(plan, flare.lens.pupil.iris, flare.lens.glass, imaging_flare_role_aperture, imaging_flare_role_opening) : Resource::none;
        const auto flared = [&](Resource before, std::uint32_t lamp, const scheduling_resource& output) {
            return plan.run({.function = "imaging_flare_draw", .weight = work_of(scene)},
                output,
                {.resources = {before, measured, reflections, opening},
                    .records = {Record{flare}, rows, Record{lamp}, elements, part},
                    .constants =
                        {constant(imaging_flare_constant_cylindrical, is_cylindrical(scene.glass)),
                            constant(imaging_flare_constant_reflections, reflections != Resource::none && flare.reflected > 0.0F)},
                    .reach = {Reach{}}});
        };
        const auto barred = [&](Resource before, std::uint32_t lamp, const scheduling_resource& output) {
            auto shafts = scene.shafts;
            shafts.lamp = lamp < lamps.size() ? lamps[lamp] : scene.shafts.lamp;
            return shaded(plan, shafts, seen, before, output);
        };
        const auto mirrored = [&](Resource before, const scheduling_resource& output) {
            return plan.run({.function = "imaging_ghost_draw", .weight = static_cast<float>(scene.ghosts.count)},
                output,
                {.resources = {before, downsampled(plan, seen.source, copy, most_levels(copy))}, .records = {Record{scene.ghosts}, part}, .reach = {Reach{}}});
        };
        const auto parts = lit + cast + imaged;
        const auto added = [&](Resource before, std::uint32_t index) {
            const auto output = index + 1U == parts ? as_role(imaging_flare_role_light, light) : light;
            return index < lit ? flared(before, index, output) : index < lit + cast ? barred(before, index - lit, output) : mirrored(before, output);
        };
        plan.deliver(imaging_flare_role_light, added(std::ranges::fold_left(std::views::indices(parts - 1U), plan.supplied(imaging_flare_role_before), added), parts - 1U));
        return plan;
    });
}

}

// --- [INTERFACE]

extern "C" auto imaging_flare_plan(const imaging_flare_scene* scene, const scheduling_request* request, void* storage, std::size_t size, scheduling_refusal* refusal) noexcept -> std::size_t {
    return scheduling::stated([&] { return planned(*scene, *request); }, storage, size, refusal);
}

}
