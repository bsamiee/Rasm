#include "restoration.h"

#include <algorithm>
#include <array>
#include <cmath>
#include <cstdint>
#include <expected>
#include <optional>
#include <ranges>
#include <span>
#include <utility>
#include <vector>

#include "graphics/imaging/analysis/pyramids.h"
#include "graphics/imaging/analysis/pyramids.hxx"
#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hxx"

#include "downsampling.hxx"
#include "morphology.hxx"
#include "restoration.hxx"

namespace graphics::imaging {

namespace {

using scheduling::any_size;
using scheduling::around;
using scheduling::as_role;
using scheduling::every;
using scheduling::everywhere;
using scheduling::inside_whole;
using scheduling::Plan;
using scheduling::plane;
using scheduling::Reach;
using scheduling::Record;
using scheduling::Resource;
using scheduling::standing_whole;
using scheduling::supplies;
using scheduling::texels;
using scheduling::within_limits;

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [NOISE]

auto over_cells(std::span<const char> function) -> scheduling_pass {
    return {.function = function.data(), .grid = {1U, 1U, 1U}, .unit = scheduling_unit_groups, .group = {imaging_noise_side, imaging_noise_side, 1U}};
}

auto quieted(Plan& plan, const imaging_noise_reduction& reduction, const Noise_seen& seen, Resource strength) -> Resource {
    const auto content = plan.picture(scheduling_format_rgba32_float);
    const auto smoothed = [&](std::uint32_t grain) {
        return plan.run({.function = "imaging_noise_filtered", .weight = 49.0F},
            level_of(content, grain),
            {.resources = {seen.levels[grain], seen.profile, strength}, .records = {Record{reduction}, Record{grain}}, .reach = {around(3U), Reach{}, around(1U)}});
    };
    const auto last = static_cast<std::uint32_t>(seen.levels.size()) - 1U;
    return std::ranges::fold_left(std::views::indices(last) | std::views::reverse, smoothed(last), [&](Resource quieter, std::uint32_t grain) {
        const auto finer = smoothed(grain);
        const auto level = level_of(content, grain);
        return plan.run({.function = "imaging_noise_merged"},
            level,
            {.resources = {finer, quieter, reduced(plan, finer, level, 1U, {.reduction = imaging_pyramid_reduction_mean})}, .reach = {Reach{}, around(1U), around(1U)}});
    });
}

auto planned(const imaging_noise& settings, const scheduling_request& request) -> std::expected<Plan, scheduling_refusal> {
    const auto& [reduction, measurement, levels] = settings;
    const bool unknown = reduction.measured != 0U;
    return every(scheduling::sized(request),
        supplies(request, imaging_noise_role_picture, "picture"),
        within_limits(settings, reduction.luminance, reduction.chroma, measurement, levels),
        unknown ? std::expected<void, scheduling_refusal>{} : within_limits(settings, reduction.noise))
        .transform([&] {
            Plan plan{request, imaging_noise_role_quiet};
            const auto any = plan.picture();
            const auto picture = plan.required(imaging_noise_role_picture, any);
            const auto strength = plan.supplied(imaging_noise_role_strength, plane(scheduling_format_any, 0U, 0U));
            const auto seen = noise_seen(plan, settings, picture, imaging_noise_role_profile);
            plan.output({.function = "imaging_noise_restored"},
                as_role(imaging_noise_role_quiet, any),
                {.resources = {quieted(plan, reduction, seen, strength), seen.profile, picture, strength}, .records = {Record{reduction}}, .reach = {Reach{}, Reach{}, Reach{}, around(1U)}});
            return plan;
        });
}

// --- [DEFECTS]

auto planned(const imaging_defects& settings, const scheduling_request& request) -> std::expected<Plan, scheduling_refusal> {
    const auto& search = settings.search;
    return every(scheduling::sized(request), supplies(request, imaging_defects_role_picture, "picture"), within_limits(settings)).transform([&] {
        Plan plan{request, imaging_defects_role_marks};
        const auto any = plan.picture();
        const auto light = plan.picture(scheduling_format_rgba32_float);
        const auto marks = plan.picture(scheduling_format_rgba16_float);
        const auto picture = plan.required(imaging_defects_role_picture, any);
        const auto unspotted = [&] {
            return std::ranges::fold_left(std::array{settings.spots, -2.0F * settings.spots, settings.spots}, picture, [&](Resource held, float radius) {
                return extremum_within(plan, held, light, {.across = radius, .down = radius});
            });
        };
        const bool framed = plan.holds(imaging_defects_role_before) && plan.holds(imaging_defects_role_after);
        const bool moving = plan.holds(imaging_defects_role_before_motion) || plan.holds(imaging_defects_role_after_motion);
        const auto still = !framed || moving ? unspotted() : Resource::none;
        const auto beside = [&](imaging_defects_role frame, imaging_defects_role motion) {
            const auto shown = plan.required(frame, any);
            const auto way = plan.supplied(motion, plane(scheduling_format_any, 0U, 0U));
            return way == Resource::none ? shown : plan.run({.function = "imaging_defects_moved"}, light, {.resources = {shown, way, still}, .reach = {everywhere, around(1U), Reach{}}});
        };
        const auto before = framed ? beside(imaging_defects_role_before, imaging_defects_role_before_motion) : still;
        const auto after = framed ? beside(imaging_defects_role_after, imaging_defects_role_after_motion) : still;
        const auto kept = plan.supplied(imaging_defects_role_kept, plane(scheduling_format_any, 0U, 0U));
        const auto texture = around(texels(search.reach));
        const auto found = plan.run({.function = "imaging_defects_found", .weight = 96.0F},
            marks,
            {.resources = {picture, before, after, kept}, .records = {Record{search}}, .reach = {texture, texture, texture, around(1U)}});
        const auto grown = extremum_within(plan, found, marks, {.across = settings.growth, .down = settings.growth});
        const auto spared = [&] { return plan.run({.function = "imaging_defects_kept"}, marks, {.resources = {grown, kept}, .reach = {Reach{}, around(1U)}}); };
        plan.deliver(imaging_defects_role_marks, grown != found && kept != Resource::none ? spared() : grown);
        return plan;
    });
}

// --- [ALIASING]

auto planned(const imaging_antialias& edges, const scheduling_request& request) -> std::expected<Plan, scheduling_refusal> {
    return every(scheduling::sized(request), supplies(request, imaging_antialiasing_role_picture, "picture"), within_limits(edges)).transform([&] {
        Plan plan{request, imaging_antialiasing_role_smooth};
        const auto picture = plan.supplied(imaging_antialiasing_role_picture);
        const auto kept = plan.supplied(imaging_antialiasing_role_kept, plane(scheduling_format_any, 0U, 0U));
        const Record record{edges};
        const auto walked = static_cast<std::uint16_t>(std::max(edges.search, 1U) + 1U);
        const auto signal = plan.run({.function = "imaging_antialias_signal"}, plan.picture(scheduling_format_rg16_float), {.resources = {picture}, .records = {record}, .reach = {Reach{}}});
        plan.output({.function = "imaging_antialias_picture"},
            as_role(imaging_antialiasing_role_smooth, plan.picture()),
            {.resources = {picture, signal, kept}, .records = {record}, .reach = {around(1U), around(walked), around(1U)}});
        return plan;
    });
}

// --- [NEIGHBORHOODS]

auto restored(const scheduling_request& request, const scheduling_pass& pass, const auto& settings, float reach) -> Plan {
    Plan plan{request, imaging_restoration_role_restored};
    plan.output(pass,
        as_role(imaging_restoration_role_restored, plan.picture()),
        {.resources = {plan.supplied(imaging_restoration_role_picture)}, .records = {Record{settings}}, .reach = {around(texels(reach))}});
    return plan;
}

auto planned(const imaging_debanding& settings, const scheduling_request& request) -> std::expected<Plan, scheduling_refusal> {
    const auto& deband = settings.deband;
    const bool spreads = deband.radius > 0.0F && deband.threshold > 0.0F;
    return every(scheduling::sized(request), supplies(request, imaging_restoration_role_picture, "picture"), within_limits(settings, deband)).transform([&] {
        const auto rings = spreads ? std::max(std::ceil(std::log2(deband.radius)), 1.0F) : 0.0F;
        return restored(request, {.function = "imaging_deband_picture", .weight = 1.0F + 4.0F * rings}, settings, spreads ? deband.radius + 1.0F : 0.0F);
    });
}

auto planned(const imaging_fringe_removal& fringes, const scheduling_request& request) -> std::expected<Plan, scheduling_refusal> {
    return every(scheduling::sized(request), supplies(request, imaging_restoration_role_picture, "picture"), within_limits(fringes)).transform([&] {
        return restored(request, {.function = "imaging_fringes_removed"}, fringes, fringes.radius + 1.0F);
    });
}

// --- [FLICKER]

auto planned(const imaging_flicker_removal& flicker, const scheduling_request& request) -> std::expected<Plan, scheduling_refusal> {
    return every(scheduling::sized(request),
        supplies(request, imaging_flicker_role_picture, "picture"),
        supplies(request, imaging_flicker_role_levels, "levels"),
        supplies(request, imaging_flicker_role_steady, "steady"),
        within_limits(flicker),
        inside_whole(flicker, request))
        .transform([&] {
            Plan plan{request, imaging_flicker_role_restored};
            const auto any = plan.picture();
            const auto areas = standing_whole(any_size(any));
            plan.output({.function = "imaging_flicker_removed"},
                as_role(imaging_flicker_role_restored, any),
                {.resources = {plan.supplied(imaging_flicker_role_picture), plan.supplied(imaging_flicker_role_levels, areas), plan.supplied(imaging_flicker_role_steady, areas)},
                    .records = {Record{flicker}},
                    .reach = {Reach{}, Reach{}, Reach{}}});
            return plan;
        });
}

}

// --- [INTERFACE]

auto noise_seen(Plan& plan, const imaging_noise& settings, Resource picture, std::uint32_t profile) -> Noise_seen {
    const auto& [reduction, measurement, sizes] = settings;
    const auto content = plan.picture(scheduling_format_rgba32_float);
    const auto count = std::min(sizes, most_levels(content));
    const auto sheet = standing_whole(plane(scheduling_format_rgba32_float, 1U + sizes, 1U));
    const bool given = plan.holds(profile);
    const auto row = given                      ? plan.required(profile, sheet)
                     : reduction.measured != 0U ? plan.run(over_cells("imaging_noise_measurement"), as_role(profile, sheet), {.resources = {picture}, .records = {Record{measurement}}})
                                                : plan.result(profile, sheet);
    const auto noisy = plan.run({.function = "imaging_noise_stabilized"}, content, {.resources = {picture, row}, .records = {Record{reduction}}, .reach = {Reach{}, Reach{}}});
    const auto made = [&](std::uint32_t grain) { return grain == 0U ? noisy : plan.scratch(level_of(content, grain)); };
    auto levels = std::views::indices(count) | std::views::transform(made) | std::ranges::to<std::vector>();
    const auto coarser = count > 1U ? std::optional{std::views::iota(1U, count)} : std::nullopt;
    std::ranges::for_each(coarser, [&](const auto& grains) {
        const auto target = [&](std::uint32_t grain) { return Pyramid_level{.halvings = grain, .target = levels[grain], .mip = 0U}; };
        fill_levels(plan, noisy, content, grains | std::views::transform(target), {.reduction = imaging_pyramid_reduction_mean});
    });
    std::ranges::for_each(std::views::indices(given ? 0U : count),
        [&](std::uint32_t grain) { plan.update(over_cells("imaging_noise_deviations"), row, {.resources = {levels[grain]}, .records = {Record{settings}, Record{grain}}}); });
    return {.levels = std::move(levels), .profile = row};
}

SCHEDULING_PLAN(imaging_noise, imaging_noise, noise)
SCHEDULING_PLAN(imaging_defects, imaging_defects, defects)
SCHEDULING_PLAN(imaging_antialiasing, imaging_antialias, edges)
SCHEDULING_PLAN(imaging_debanding, imaging_debanding, debanding)
SCHEDULING_PLAN(imaging_fringe_removal, imaging_fringe_removal, fringes)
SCHEDULING_PLAN(imaging_flicker, imaging_flicker_removal, flicker)

}
