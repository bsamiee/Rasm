#include "restoration.h"

#include <algorithm>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <limits>
#include <ranges>
#include <vector>

#include "downsampling.hpp"
#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hpp"
#include "morphology.hpp"

namespace graphics::imaging {

namespace {

using scheduling::as_role;
using scheduling::Plan;
using scheduling::plane;
using scheduling::Record;
using scheduling::Resource;
using scheduling::within;

// --- [VALUES] --------------------------------------------------------------------------

constexpr auto greatest = double{std::numeric_limits<float>::max()};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [NOISE]

auto over_cells(const char* function) -> scheduling_pass { return {.function = function, .grid = {1U, 1U, 1U}, .unit = scheduling_unit_groups, .group = {32U, 32U, 1U}}; }

auto quieted(Plan& plan, const imaging_noise& settings, Resource noisy, const scheduling_resource& content) -> Resource {
    const auto levels = halvings(content) | std::views::take(settings.levels) | std::ranges::to<std::vector>();
    const auto halved = [&](Resource finer, const scheduling_resource& level) { return plan.run({.function = "imaging_noise_halved"}, level, {.resources = {finer}}); };
    std::vector noisier{noisy};
    std::ranges::for_each(levels | std::views::drop(1), [&](const scheduling_resource& level) { noisier.push_back(halved(noisier.back(), level)); });
    const auto smoothed = [&](Resource seen, const scheduling_resource& level) {
        const auto deviations = plan.run(over_cells("imaging_noise_deviations"), plane(scheduling_format_rgba32_float, 2U, 1U), {.resources = {seen}, .records = {Record{settings.measurement}}});
        return plan.run({.function = "imaging_noise_filtered", .weight = 49.0F}, level, {.resources = {seen, deviations}, .records = {Record{settings.reduction}}});
    };
    const auto filtered = std::views::zip_transform(smoothed, noisier, levels) | std::ranges::to<std::vector>();
    return std::ranges::fold_left(std::views::iota(1UZ, levels.size()) | std::views::reverse, filtered.back(), [&](Resource quieter, std::size_t coarse) {
        const auto finer = filtered[coarse - 1U];
        return plan.run({.function = "imaging_noise_merged"}, levels[coarse - 1U], {.resources = {finer, quieter, halved(finer, levels[coarse])}});
    });
}

auto planned(const imaging_noise& settings, const scheduling_request& request) -> std::expected<Plan, scheduling_refusal> {
    const auto& [reduction, measurement, levels] = settings;
    const bool measured = reduction.measured != 0U;
    return within("reduction.luminance", double{reduction.luminance}, 0.0, greatest)
        .and_then([&] { return within("reduction.chroma", double{reduction.chroma}, 0.0, greatest); })
        .and_then([&] { return within("reduction.noise.shot", measured ? 1.0 : double{reduction.noise.shot}, double{std::numeric_limits<float>::min()}, greatest); })
        .and_then([&] { return within("measurement.share", double{measurement.share}, 0.0, 1.0); })
        .and_then([&] { return within("levels", levels, 1.0, 12.0); })
        .transform([&] {
            Plan plan{request, imaging_noise_role_quiet};
            const auto any = plane(scheduling_format_any, request.width, request.height);
            const auto light = plane(scheduling_format_rgba32_float, request.width, request.height);
            const auto picture = plan.required(imaging_noise_role_picture, any);
            const Record record{reduction};
            const auto profile = measured ? plan.run(over_cells("imaging_noise_measurement"),
                                                as_role(imaging_noise_role_profile, plane(scheduling_format_rgba32_float, 1U, 1U)),
                                                {.resources = {picture}, .records = {Record{measurement}}})
                                          : Resource::none;
            const auto noisy = plan.run({.function = "imaging_noise_stabilized"}, light, {.resources = {picture, profile}, .records = {record}});
            plan.output({.function = "imaging_noise_restored"}, as_role(imaging_noise_role_quiet, any), {.resources = {quieted(plan, settings, noisy, light), profile, picture}, .records = {record}});
            return plan;
        });
}

// --- [DEFECTS]

auto planned(const imaging_defects& settings, const scheduling_request& request) -> std::expected<Plan, scheduling_refusal> {
    const auto& search = settings.search;
    return within("search.threshold", double{search.threshold}, 0.0, greatest)
        .and_then([&] { return within("search.softness", double{search.softness}, 0.0, greatest); })
        .and_then([&] { return within("search.reach", double{search.reach}, 0.0, greatest); })
        .and_then([&] { return within("search.isolation", double{search.isolation}, 0.0, greatest); })
        .and_then([&] { return within("search.dark", double{search.dark}, 0.0, 1.0); })
        .and_then([&] { return within("search.bright", double{search.bright}, 0.0, 1.0); })
        .and_then([&] { return within("spots", double{settings.spots}, 0.0, 16384.0); })
        .and_then([&] { return within("growth", double{settings.growth}, 0.0, 16384.0); })
        .transform([&] {
            Plan plan{request, imaging_defects_role_marks};
            const auto any = plane(scheduling_format_any, request.width, request.height);
            const auto light = plane(scheduling_format_rgba32_float, request.width, request.height);
            const auto marks = plane(scheduling_format_rgba16_float, request.width, request.height);
            const auto picture = plan.required(imaging_defects_role_picture, any);
            const auto unspotted = [&] {
                return std::ranges::fold_left(std::vector{settings.spots, -2.0F * settings.spots, settings.spots}, picture, [&](Resource held, float radius) {
                    return extremum_within(plan, held, light, {.across = radius, .down = radius});
                });
            };
            const bool framed = plan.holds(imaging_defects_role_before) && plan.holds(imaging_defects_role_after);
            const auto before = framed ? plan.required(imaging_defects_role_before, any) : unspotted();
            const auto after = framed ? plan.required(imaging_defects_role_after, any) : before;
            const auto found = plan.run({.function = "imaging_defects_found", .weight = 96.0F},
                settings.growth > 0.0F ? marks : as_role(imaging_defects_role_marks, marks),
                {.resources = {picture, before, after}, .records = {Record{search}}});
            extremum_within(plan, found, marks, {.across = settings.growth, .down = settings.growth}, as_role(imaging_defects_role_marks, marks));
            return plan;
        });
}

}

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

extern "C" auto imaging_noise_plan(const imaging_noise* noise, const scheduling_request* request, void* storage, std::size_t size, scheduling_refusal* refusal) noexcept -> std::size_t {
    return graphics::scheduling::stated([&] { return graphics::imaging::planned(*noise, *request); }, storage, size, refusal);
}

extern "C" auto imaging_defects_plan(const imaging_defects* defects, const scheduling_request* request, void* storage, std::size_t size, scheduling_refusal* refusal) noexcept -> std::size_t {
    return graphics::scheduling::stated([&] { return graphics::imaging::planned(*defects, *request); }, storage, size, refusal);
}
