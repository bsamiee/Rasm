#include <array>
#include <compare>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <initializer_list>
#include <limits>
#include <vector>

#include "graphics/imaging/analysis/pyramids.h"
#include "graphics/imaging/analysis/pyramids.hpp"
#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hpp"
#include "graphics/shading/light/sources.h"
#include "marks.h"
#include "measures.h"
#include "model.h"
#include "plans.h"
#include "tones.h"
#include "view.h"
#include "visibility.h"

namespace graphics::viewport {

namespace {

using scheduling::as_role;
using scheduling::listed;
using scheduling::Plan;
using scheduling::Record;
using scheduling::Resource;
using scheduling::within;

constexpr auto endless = std::numeric_limits<double>::infinity();

// --- [OPERATIONS] ----------------------------------------------------------------------

auto picture(const scheduling_request& request, scheduling_format format = scheduling_format_any) -> scheduling_resource { return scheduling::plane(format, request.width, request.height); }

auto surface_of(Plan& plan, const scheduling_request& request) -> std::vector<Resource> {
    const auto supplied = [&](viewport_surface_role role, scheduling_format format) { return plan.supplied(role, picture(request, format)); };
    return {
        plan.holds(viewport_surface_role_depths) ? supplied(viewport_surface_role_positions, scheduling_format_any) : plan.required(viewport_surface_role_positions, picture(request)),
        supplied(viewport_surface_role_normals, scheduling_format_any),
        supplied(viewport_surface_role_identities, scheduling_format_rg32_uint),
        supplied(viewport_surface_role_depths, scheduling_format_any)
    };
}

auto beside(std::vector<Resource> surface, std::initializer_list<Resource> pictures) -> std::vector<Resource> {
    surface.append_range(pictures);
    return surface;
}

// --- [ANALYSIS]

auto planned(const viewport_measuring& measuring, const scheduling_request& request) -> std::expected<Plan, scheduling_refusal> {
    constexpr auto around = 9.0F;
    const auto& measure = measuring.measure;
    const auto lamps = listed(measuring.lamps, measure.lamps);
    return within("measure.reading", measure.reading, viewport_reading_angle, viewport_reading_light)
        .and_then([&] { return within("measure.tolerance", measure.tolerance, 0.0, endless); })
        .and_then([&] { return within("measure.reach", measure.reach, 0.0, endless); })
        .and_then([&] { return within("measure.ambient", measure.ambient, 0.0, endless); })
        .and_then([&] { return within("measure.aspect", measure.aspect, 0.0, 1.0); })
        .and_then([&] { return within("measure.lamps", measure.lamps, 0.0, measuring.lamps != nullptr ? double{metal_most_lamps} : 0.0); })
        .transform([&] {
            const auto lit = measure.reading == viewport_reading_light;
            Plan plan{request, viewport_measure_role_picture};
            plan.output({.function = "viewport_measured", .weight = measure.reading == viewport_reading_curvature ? around : 1.0F + (lit ? static_cast<float>(measure.lamps) : 0.0F)},
                as_role(viewport_measure_role_picture, picture(request)),
                {.resources = beside(surface_of(plan, request), {plan.supplied(viewport_measure_role_scene, picture(request))}),
                    .records = {Record{measure}, lamps.empty() ? Record{metal_light{}} : Record{lamps}}});
            return plan;
        });
}

auto planned(const viewport_normal_fit& fit, const scheduling_request& request) -> std::expected<Plan, scheduling_refusal> {
    return within("reach", fit.reach, 0.0, endless).and_then([&] { return within("samples", fit.samples, 1.0, viewport_normal_most_samples); }).transform([&] {
        Plan plan{request, viewport_normal_role_picture};
        plan.output({.function = "viewport_normals_fitted", .weight = 1.0F + static_cast<float>(fit.samples)},
            as_role(viewport_normal_role_picture, picture(request)),
            {.resources = surface_of(plan, request), .records = {Record{fit}}});
        return plan;
    });
}

// --- [TONES]

auto planned(const viewport_toning& toning, const scheduling_request& request) -> std::expected<Plan, scheduling_refusal> {
    const auto& table = toning.table;
    return within("table.across.tone", table.across.tone, viewport_tone_right, viewport_tone_measure)
        .and_then([&] { return within("table.down.tone", table.down.tone, viewport_tone_right, viewport_tone_measure); })
        .and_then([&] { return within("table.material", table.material, 0.0, 1.0); })
        .and_then([&] { return within("table.highlight", table.highlight, 0.0, endless); })
        .and_then([&] { return within("table.shininess", table.shininess, 1.0, endless); })
        .and_then([&] { return within("table.colors", table.colors, 0.0, toning.colors != nullptr ? 0xFFFFFFF : 0.0); })
        .transform([&] {
            const auto colors = listed(static_cast<const float*>(static_cast<const void*>(toning.colors)), 4UZ * table.colors);
            Plan plan{request, viewport_tone_role_picture};
            plan.output({.function = "viewport_toned"},
                as_role(viewport_tone_role_picture, picture(request)),
                {.resources = beside(surface_of(plan, request),
                     {plan.supplied(viewport_tone_role_table, scheduling::any_size(picture(request))),
                         plan.supplied(viewport_tone_role_color, picture(request)),
                         plan.supplied(viewport_tone_role_measure, picture(request))}),
                    .records = {Record{table}, colors.empty() ? Record{std::array{1.0F, 1.0F, 1.0F, 1.0F}} : Record{colors}}});
            return plan;
        });
}

auto planned(const viewport_relief& relief, const scheduling_request& request) -> std::expected<Plan, scheduling_refusal> {
    constexpr auto around = 8.0F;
    const auto rings = std::is_eq(relief.near_radius <=> relief.far_radius) || relief.far_share <= 0.0F || relief.far_share >= 1.0F ? 1.0F : 2.0F;
    return within("pixel", relief.pixel, 0x1p-10, 1024.0)
        .and_then([&] { return within("ridge", relief.ridge, 0.0, endless); })
        .and_then([&] { return within("valley", relief.valley, 0.0, endless); })
        .and_then([&] { return within("edge", relief.edge, 0.0, endless); })
        .and_then([&] { return within("reach", relief.reach, 0.0, endless); })
        .and_then([&] { return within("near_radius", relief.near_radius, 0.0, endless); })
        .and_then([&] { return within("far_radius", relief.far_radius, 0.0, endless); })
        .and_then([&] { return within("far_share", relief.far_share, 0.0, 1.0); })
        .transform([&] {
            Plan plan{request, viewport_relief_role_picture};
            plan.output({.function = "viewport_relieved", .weight = 1.0F + (around * rings)},
                as_role(viewport_relief_role_picture, picture(request)),
                {.resources = beside(surface_of(plan, request), {plan.required(viewport_relief_role_color, picture(request))}), .records = {Record{relief}}});
            return plan;
        });
}

// --- [MARKS]

auto planned(const viewport_marking& marking, const scheduling_request& request) -> std::expected<Plan, scheduling_refusal> {
    constexpr auto least = std::numeric_limits<float>::min();
    const auto& marks = marking.marks;
    const auto cuts = listed(marking.cuts, marking.cut_count);
    return within("marks.count", marks.count, 1.0, viewport_most_marks)
        .and_then([&] { return within("marks.pixel", marks.pixel, 0x1p-10, 1024.0); })
        .and_then([&] { return within("marks.unit", marks.unit, least, endless); })
        .and_then([&] { return within("marks.least", marks.least, 0.0, endless); })
        .and_then([&] { return within("marks.growth", marks.growth, 2.0, endless); })
        .and_then([&] { return within("marks.steps", marks.steps, 0.0, endless); })
        .and_then([&] { return within("marks.aspect", marks.aspect, 0.0, 1.0); })
        .and_then([&] { return within("marks.gamma", marks.gamma, least, endless); })
        .and_then([&] { return within("marks.outline_width", marks.outline_width, 0.0, endless); })
        .and_then([&] { return within("cut_count", cuts.size(), marks.paper == viewport_paper_cut ? 1.0 : 0.0, viewport_section_most_planes); })
        .transform([&] {
            Plan plan{request, viewport_mark_role_picture};
            plan.output({.function = "viewport_marked", .weight = 1.0F + static_cast<float>(marks.count)},
                as_role(viewport_mark_role_picture, picture(request)),
                {.resources = beside(surface_of(plan, request), {plan.supplied(viewport_mark_role_tone, picture(request))}),
                    .records = {Record{marks}, Record{listed(marking.rows, marks.count)}, cuts.empty() ? Record{marks.frame} : Record{cuts}}});
            return plan;
        });
}

// --- [VISIBILITY]

auto planned(const viewport_occlusion& occlusion, const scheduling_request& request) -> std::expected<Plan, scheduling_refusal> {
    Plan plan{request, viewport_occlusion_role_picture};
    const auto surface = surface_of(plan, request);
    const Record settings{occlusion};
    const auto asked = [&](viewport_occlusion_role role) { return plan.wants(role) ? as_role(role, picture(request, scheduling_format_rgba16_float)) : scheduling_resource{}; };
    const std::array written{as_role(viewport_occlusion_role_shares, picture(request, scheduling_format_rgba16_float)), asked(viewport_occlusion_role_open), asked(viewport_occlusion_role_bounced)};
    const auto searched = plan.run({.function = "viewport_occluded", .weight = static_cast<float>(occlusion.occlusion.slices) * static_cast<float>(occlusion.occlusion.steps)},
        written,
        {.resources = beside(surface, {plan.wants(viewport_occlusion_role_bounced) ? plan.supplied(viewport_occlusion_role_light, picture(request)) : Resource::none}), .records = {settings}})[0];
    const auto shares = plan.holds(viewport_occlusion_role_shares) ? plan.supplied(viewport_occlusion_role_shares, picture(request)) : searched;
    plan.output({.function = "viewport_occlusion_filtered"},
        as_role(viewport_occlusion_role_picture, picture(request)),
        {.resources = beside(surface, {shares, plan.supplied(viewport_occlusion_role_scene, picture(request))}), .records = {settings}});
    return plan;
}

auto planned(const viewport_shadow& shadow, const scheduling_request& request) -> std::expected<Plan, scheduling_refusal> {
    Plan plan{request, viewport_shadow_role_picture};
    plan.output({.function = "viewport_shadowed", .weight = static_cast<float>(shadow.samples) * static_cast<float>(shadow.contact.steps)},
        as_role(viewport_shadow_role_picture, picture(request)),
        {.resources = beside(surface_of(plan, request), {plan.supplied(viewport_shadow_role_scene, picture(request))}), .records = {Record{shadow}}});
    return plan;
}

auto planned(const viewport_reflection& reflection, const scheduling_request& request) -> std::expected<Plan, scheduling_refusal> {
    Plan plan{request, viewport_reflection_role_picture};
    const auto surface = surface_of(plan, request);
    const auto meters = picture(request, scheduling_format_r32_float);
    const auto distances = plan.run({.function = "viewport_distances"}, meters, {.resources = surface, .records = {Record{reflection.camera}}});
    const auto nearest = imaging::leveled(plan, distances, meters, pyramid_level_slots, {.reduction = pyramid_reduction_least});
    const auto blurred = imaging::leveled(plan,
        plan.required(viewport_reflection_role_scene, picture(request)),
        picture(request, scheduling_format_rgba16_float),
        reflection.roughness > 0.0F ? std::uint32_t{pyramid_level_slots} : 1U,
        {.reduction = pyramid_reduction_mean});
    plan.output({.function = "viewport_reflected", .weight = reflection.steps},
        as_role(viewport_reflection_role_picture, picture(request)),
        {.resources = beside(surface, {nearest, blurred}), .records = {Record{reflection}}});
    return plan;
}

}

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

extern "C" auto viewport_measure_plan(const viewport_measuring* measuring, const scheduling_request* request, void* storage, std::size_t size, scheduling_refusal* refusal) noexcept -> std::size_t {
    return graphics::scheduling::stated([&] { return graphics::viewport::planned(*measuring, *request); }, storage, size, refusal);
}

extern "C" auto viewport_normal_plan(const viewport_normal_fit* fit, const scheduling_request* request, void* storage, std::size_t size, scheduling_refusal* refusal) noexcept -> std::size_t {
    return graphics::scheduling::stated([&] { return graphics::viewport::planned(*fit, *request); }, storage, size, refusal);
}

extern "C" auto viewport_tone_plan(const viewport_toning* toning, const scheduling_request* request, void* storage, std::size_t size, scheduling_refusal* refusal) noexcept -> std::size_t {
    return graphics::scheduling::stated([&] { return graphics::viewport::planned(*toning, *request); }, storage, size, refusal);
}

extern "C" auto viewport_relief_plan(const viewport_relief* relief, const scheduling_request* request, void* storage, std::size_t size, scheduling_refusal* refusal) noexcept -> std::size_t {
    return graphics::scheduling::stated([&] { return graphics::viewport::planned(*relief, *request); }, storage, size, refusal);
}

extern "C" auto viewport_mark_plan(const viewport_marking* marking, const scheduling_request* request, void* storage, std::size_t size, scheduling_refusal* refusal) noexcept -> std::size_t {
    return graphics::scheduling::stated([&] { return graphics::viewport::planned(*marking, *request); }, storage, size, refusal);
}

extern "C" auto viewport_occlusion_plan(const viewport_occlusion* occlusion, const scheduling_request* request, void* storage, std::size_t size, scheduling_refusal* refusal) noexcept -> std::size_t {
    return graphics::scheduling::stated([&] { return graphics::viewport::planned(*occlusion, *request); }, storage, size, refusal);
}

extern "C" auto viewport_shadow_plan(const viewport_shadow* shadow, const scheduling_request* request, void* storage, std::size_t size, scheduling_refusal* refusal) noexcept -> std::size_t {
    return graphics::scheduling::stated([&] { return graphics::viewport::planned(*shadow, *request); }, storage, size, refusal);
}

extern "C" auto viewport_reflection_plan(const viewport_reflection* reflection, const scheduling_request* request, void* storage, std::size_t size, scheduling_refusal* refusal) noexcept
    -> std::size_t {
    return graphics::scheduling::stated([&] { return graphics::viewport::planned(*reflection, *request); }, storage, size, refusal);
}
