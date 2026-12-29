#include "restoration.h"

#include <algorithm>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <limits>
#include <ranges>
#include <span>
#include <vector>

#include "downsampling.hxx"
#include "graphics/imaging/analysis/pyramids.h"
#include "graphics/imaging/analysis/pyramids.hxx"
#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hxx"
#include "morphology.hxx"
#include "restoration.hxx"

namespace graphics::imaging {

namespace {

using scheduling::any_size;
using scheduling::around;
using scheduling::as_role;
using scheduling::every;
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

auto over_cells(std::span<const char> function) -> scheduling_pass { return {.function = function.data(), .grid = {1U, 1U, 1U}, .unit = scheduling_unit_groups, .group = {32U, 32U, 1U}}; }

auto quieted(Plan& plan, const imaging_noise_reduction& reduction, const Noise_seen& seen, Resource strength) -> Resource {
    constexpr Reach beside{.across = 1U, .down = 1U};
    constexpr Reach patches{.across = 3U, .down = 3U};
    const auto& levels = seen.contents;
    const auto smoothed = [&](std::uint32_t grain, Resource noisy, const scheduling_resource& level) {
        return plan.run({.function = "imaging_noise_filtered", .weight = 49.0F},
            level,
            {.resources = {noisy, seen.profile, strength}, .records = {Record{reduction}, Record{grain}}, .reach = {patches, Reach{}, beside}});
    };
    const auto filtered = std::views::zip_transform(smoothed, std::views::iota(0U), seen.levels, levels) | std::ranges::to<std::vector>();
    return std::ranges::fold_left(std::views::iota(1UZ, levels.size()) | std::views::reverse, filtered.back(), [&](Resource quieter, std::size_t coarse) {
        const auto finer = filtered[coarse - 1U];
        return plan.run({.function = "imaging_noise_merged"},
            levels[coarse - 1U],
            {.resources = {finer, quieter, reduced(plan, finer, levels[coarse - 1U], 1U, {.reduction = imaging_pyramid_reduction_mean})}, .reach = {Reach{}, beside, beside}});
    });
}

auto planned(const imaging_noise& settings, const scheduling_request& request) -> std::expected<Plan, scheduling_refusal> {
    const auto& [reduction, measurement, levels] = settings;
    const bool unknown = reduction.measured != 0U;
    return every(
        within_limits(settings, reduction.luminance, reduction.chroma, measurement, levels), unknown ? std::expected<void, scheduling_refusal>{} : within_limits(settings, reduction.noise.shot))
        .transform([&] {
            Plan plan{request, imaging_noise_role_quiet};
            const auto any = plan.picture(scheduling_format_any);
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
    return within_limits(settings).transform([&] {
        Plan plan{request, imaging_defects_role_marks};
        const auto any = plan.picture(scheduling_format_any);
        const auto light = plan.picture(scheduling_format_rgba32_float);
        const auto marks = plan.picture(scheduling_format_rgba16_float);
        const auto picture = plan.required(imaging_defects_role_picture, any);
        const auto unspotted = [&] {
            return std::ranges::fold_left(std::vector{settings.spots, -2.0F * settings.spots, settings.spots}, picture, [&](Resource held, float radius) {
                return extremum_within(plan, held, light, {.across = radius, .down = radius});
            });
        };
        const bool framed = plan.holds(imaging_defects_role_before) && plan.holds(imaging_defects_role_after);
        const bool moving = plan.holds(imaging_defects_role_before_motion) || plan.holds(imaging_defects_role_after_motion);
        const auto still = !framed || moving ? unspotted() : Resource::none;
        const auto beside = [&](imaging_defects_role frame, imaging_defects_role motion) {
            constexpr auto farthest = std::numeric_limits<std::uint16_t>::max();
            const auto shown = plan.required(frame, any);
            const auto way = plan.supplied(motion, plane(scheduling_format_any, 0U, 0U));
            const std::vector reach{Reach{.across = farthest, .down = farthest}, Reach{.across = 1U, .down = 1U}, Reach{}};
            return way == Resource::none ? shown : plan.run({.function = "imaging_defects_moved"}, light, {.resources = {shown, way, still}, .reach = reach});
        };
        const auto before = framed ? beside(imaging_defects_role_before, imaging_defects_role_before_motion) : still;
        const auto after = framed ? beside(imaging_defects_role_after, imaging_defects_role_after_motion) : still;
        const auto kept = plan.supplied(imaging_defects_role_kept, plane(scheduling_format_any, 0U, 0U));
        const auto texture = around(texels(search.reach));
        const bool grows = settings.growth > 0.0F;
        const bool spares = grows && kept != Resource::none;
        const auto finished = as_role(imaging_defects_role_marks, marks);
        const auto found = plan.run({.function = "imaging_defects_found", .weight = 96.0F},
            grows ? marks : finished,
            {.resources = {picture, before, after, kept}, .records = {Record{search}}, .reach = {texture, texture, texture, around(1U)}});
        const auto grown = extremum_within(plan, found, marks, {.across = settings.growth, .down = settings.growth}, spares ? marks : finished);
        plan.deliver(imaging_defects_role_marks, spares ? plan.run({.function = "imaging_defects_kept"}, finished, {.resources = {grown, kept}, .reach = {Reach{}, around(1U)}}) : grown);
        return plan;
    });
}

// --- [ALIASING]

auto planned(const imaging_antialias& edges, const scheduling_request& request) -> std::expected<Plan, scheduling_refusal> {
    return within_limits(edges).transform([&] {
        Plan plan{request, imaging_antialiasing_role_smooth};
        const auto picture = plan.supplied(imaging_antialiasing_role_picture);
        const auto kept = plan.supplied(imaging_antialiasing_role_kept, plane(scheduling_format_any, 0U, 0U));
        const Record record{edges};
        constexpr Reach beside{.across = 1U, .down = 1U};
        const auto walked = static_cast<std::uint16_t>(std::max(edges.search, 1U) + 1U);
        const auto signal = plan.run(
            {.function = "imaging_antialias_signal", .cut = scheduling_axis_flags_all}, plan.picture(scheduling_format_rg16_float), {.resources = {picture}, .records = {record}, .reach = {Reach{}}});
        plan.output({.function = "imaging_antialias_picture", .cut = scheduling_axis_flags_all},
            as_role(imaging_antialiasing_role_smooth, plan.picture(scheduling_format_any)),
            {.resources = {picture, signal, kept}, .records = {record}, .reach = {beside, Reach{.across = walked, .down = walked}, beside}});
        return plan;
    });
}

// --- [NEIGHBORHOODS]

auto restored(const scheduling_request& request, const scheduling_pass& pass, const auto& settings, float reach) -> Plan {
    Plan plan{request, imaging_restoration_role_restored};
    plan.output(pass,
        as_role(imaging_restoration_role_restored, plan.picture(scheduling_format_any)),
        {.resources = {plan.supplied(imaging_restoration_role_picture)}, .records = {Record{settings}}, .reach = {around(texels(reach))}});
    return plan;
}

auto planned(const imaging_debanding& settings, const scheduling_request& request) -> std::expected<Plan, scheduling_refusal> {
    const auto& deband = settings.deband;
    const bool spreads = deband.radius > 0.0F && deband.threshold > 0.0F;
    return every(supplies(request, imaging_restoration_role_picture, "picture"), within_limits(settings, deband)).transform([&] {
        const auto rings = spreads ? std::max(std::ceil(std::log2(deband.radius)), 1.0F) : 0.0F;
        return restored(request, {.function = "imaging_deband_picture", .weight = 1.0F + 4.0F * rings}, settings, spreads ? deband.radius + 1.0F : 0.0F);
    });
}

auto planned(const imaging_fringe_removal& fringes, const scheduling_request& request) -> std::expected<Plan, scheduling_refusal> {
    return every(supplies(request, imaging_restoration_role_picture, "picture"), within_limits(fringes)).transform([&] {
        return restored(request, {.function = "imaging_fringes_removed"}, fringes, fringes.radius + 1.0F);
    });
}

// --- [FLICKER]

auto planned(const imaging_flicker_removal& flicker, const scheduling_request& request) -> std::expected<Plan, scheduling_refusal> {
    return every(supplies(request, imaging_flicker_role_picture, "picture"),
        supplies(request, imaging_flicker_role_levels, "levels"),
        supplies(request, imaging_flicker_role_steady, "steady"),
        within_limits(flicker),
        inside_whole(flicker, request))
        .transform([&] {
            Plan plan{request, imaging_flicker_role_restored};
            const auto any = plan.picture(scheduling_format_any);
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

auto noise_seen(Plan& plan, const imaging_noise& settings, Resource picture, std::uint32_t profile) -> Noise_seen {
    const auto& [reduction, measurement, sizes] = settings;
    const auto content = plan.picture(scheduling_format_rgba32_float);
    const auto count = std::min(sizes, most_levels(content));
    const auto measured = plan.scratch(standing_whole(plane(scheduling_format_rgba32_float, 1U + sizes, 1U)));
    const auto row = plan.delivered(profile, measured);
    std::ranges::for_each(std::views::repeat(Record{measurement}, reduction.measured != 0U ? 1 : 0),
        [&](const Record& asked) { plan.update(over_cells("imaging_noise_measurement"), measured, {.resources = {picture}, .records = {asked}}); });
    const auto noisy = plan.run({.function = "imaging_noise_stabilized"}, content, {.resources = {picture, row}, .records = {Record{reduction}}, .reach = {Reach{}, Reach{}}});
    const auto levels = std::views::indices(count) | std::views::transform([&](std::uint32_t level) { return level_of(content, level); }) | std::ranges::to<std::vector>();
    const auto coarser = std::views::iota(1U, count)
                         | std::views::transform([&](std::uint32_t halvings) { return Pyramid_level{.halvings = halvings, .target = plan.scratch(levels[halvings]), .mip = 0U}; })
                         | std::ranges::to<std::vector>();
    fill_levels(plan, noisy, content, coarser, {.reduction = imaging_pyramid_reduction_mean});
    std::vector noisier{noisy};
    noisier.append_range(coarser | std::views::transform(&Pyramid_level::target));
    std::ranges::for_each(std::views::zip(std::views::iota(0U), noisier), [&](const auto& level) {
        const auto& [grain, seen] = level;
        plan.update(over_cells("imaging_noise_deviations"), measured, {.resources = {seen}, .records = {Record{measurement}, Record{grain}}});
    });
    return {.contents = levels, .levels = noisier, .profile = row};
}

// --- [INTERFACE]

extern "C" auto imaging_noise_plan(const imaging_noise* noise, const scheduling_request* request, void* storage, std::size_t size, scheduling_refusal* refusal) noexcept -> std::size_t {
    return scheduling::stated([&] { return planned(*noise, *request); }, storage, size, refusal);
}

extern "C" auto imaging_defects_plan(const imaging_defects* defects, const scheduling_request* request, void* storage, std::size_t size, scheduling_refusal* refusal) noexcept -> std::size_t {
    return scheduling::stated([&] { return planned(*defects, *request); }, storage, size, refusal);
}

extern "C" auto imaging_antialiasing_plan(const imaging_antialias* edges, const scheduling_request* request, void* storage, std::size_t size, scheduling_refusal* refusal) noexcept -> std::size_t {
    return scheduling::stated([&] { return planned(*edges, *request); }, storage, size, refusal);
}

extern "C" auto imaging_debanding_plan(const imaging_debanding* debanding, const scheduling_request* request, void* storage, std::size_t size, scheduling_refusal* refusal) noexcept -> std::size_t {
    return scheduling::stated([&] { return planned(*debanding, *request); }, storage, size, refusal);
}

extern "C" auto imaging_fringe_removal_plan(const imaging_fringe_removal* fringes, const scheduling_request* request, void* storage, std::size_t size, scheduling_refusal* refusal) noexcept
    -> std::size_t {
    return scheduling::stated([&] { return planned(*fringes, *request); }, storage, size, refusal);
}

extern "C" auto imaging_flicker_plan(const imaging_flicker_removal* flicker, const scheduling_request* request, void* storage, std::size_t size, scheduling_refusal* refusal) noexcept -> std::size_t {
    return scheduling::stated([&] { return planned(*flicker, *request); }, storage, size, refusal);
}

}
