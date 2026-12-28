#include "deconvolution.h"

#include <algorithm>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <limits>
#include <ranges>

#include "convolution.h"
#include "convolution.hpp"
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

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [REFUSALS]

auto carried(const imaging_deconvolution& settings, const scheduling_request& request) -> std::expected<void, scheduling_refusal> {
    constexpr auto longest_side = 16384.0;
    constexpr auto unbounded = std::numeric_limits<double>::infinity();
    const auto& filter = settings.filter;
    return within("width", request.width, 1.0, longest_side)
        .and_then([&] { return within("height", request.height, 1.0, longest_side); })
        .and_then([&] { return within("filter.width", filter.width, 1.0, imaging_deconvolution_most_taps); })
        .and_then([&] { return within("filter.height", filter.height, 1.0, imaging_deconvolution_most_taps); })
        .and_then([&] { return within("filter.noise", double{filter.noise}, 1e-6, 1.0); })
        .and_then([&] { return within("filter.smoothness", double{filter.smoothness}, 0.0, unbounded); })
        .and_then([&] { return within("overshoot", double{settings.overshoot}, 0.0, double{std::numeric_limits<float>::max()}); })
        .and_then([&] { return within("clipping", double{settings.clipping}, double{std::numeric_limits<float>::min()}, unbounded); })
        .and_then([&] { return within("rounds", settings.rounds, 1.0, imaging_deconvolution_most_rounds); });
}

// --- [FILTER]

auto laid(const imaging_deconvolution& settings, std::uint32_t width, std::uint32_t height) -> imaging_convolution {
    return {.width = width, .height = height, .across = settings.across, .down = settings.down, .threshold = 0.0F, .share = 1.0F, .lanes = convolution_lanes_light};
}

auto stated_spread(Plan& plan, const imaging_restoring_filter& filter) -> Resource {
    return plan.required(imaging_deconvolution_role_spread, plane(scheduling_format_any, filter.width, filter.height));
}

auto restoring_filter(Plan& plan, const imaging_deconvolution& settings, const imaging_convolution& restoring, const scheduling_request& request) -> Resource {
    const auto content = spread_spectrum(restoring, request);
    return plan.prepared(imaging_deconvolution_role_filter, content, [&](Plan& made) {
        constexpr std::uint32_t samples{convolution_line_samples};
        const scheduling_constant side{.index = convolution_constant_side, .value = samples, .type = scheduling_constant_type_uint};
        const auto widest = laid(settings, samples / 2U + 1U, samples / 2U + 1U);
        const Record record{settings.filter};
        const auto waves = made.scratch(spread_spectrum(widest, request));
        transform_spread(made, widest, request, stated_spread(made, settings.filter), waves);
        made.update(
            {.function = "imaging_deconvolution_gain", .constants = &side, .constant_count = 1U, .grid = {samples, 2U * samples, 1U}, .cut = scheduling_axis_flags_all}, waves, {.records = {record}});
        transform_lines(made, widest, request, waves, -1.0F);
        const auto taps = made.run({.function = "imaging_deconvolution_taps",
                                       .constants = &side,
                                       .constant_count = 1U,
                                       .grid = {1U, restoring.height, 1U},
                                       .unit = scheduling_unit_groups,
                                       .group = {samples / std::uint32_t{convolution_lane_samples}, 1U, 1U},
                                       .cut = scheduling_axis_flags_all},
            plane(scheduling_format_rgba32_float, restoring.width, restoring.height),
            {.resources = {waves}, .records = {record}});
        const auto spectrum = made.result(imaging_deconvolution_role_filter, content);
        transform_spread(made, restoring, request, taps, spectrum);
        return spectrum;
    });
}

auto spreading_filter(Plan& plan, const imaging_deconvolution& settings, const imaging_convolution& spreading, const scheduling_request& request) -> Resource {
    const auto content = spread_spectrum(spreading, request);
    return plan.prepared(imaging_deconvolution_role_spectrum, content, [&](Plan& made) {
        const auto spectrum = made.result(imaging_deconvolution_role_spectrum, content);
        transform_spread(made, spreading, request, stated_spread(made, settings.filter), spectrum);
        return spectrum;
    });
}

// --- [PICTURE]

auto planned(const imaging_deconvolution& settings, const scheduling_request& request) -> std::expected<Plan, scheduling_refusal> {
    return carried(settings, request).transform([&] {
        constexpr auto widths_that_decide = 6U;
        const auto& filter = settings.filter;
        const auto radius = std::min(widths_that_decide * std::max(filter.width, filter.height), std::uint32_t{imaging_deconvolution_most_taps});
        const auto restoring = laid(settings, 2U * radius + 1U, 2U * radius + 1U);
        const auto spreading = laid(settings, filter.width, filter.height);
        const Record record{settings};
        Plan plan{request, imaging_deconvolution_role_restored};
        const auto any = plane(scheduling_format_any, request.width, request.height);
        const auto light = plane(scheduling_format_rgba32_float, request.width, request.height);
        const auto picture = plan.required(imaging_deconvolution_role_picture, any);
        const auto spectrum = restoring_filter(plan, settings, restoring, request);
        const Window reach{.across = static_cast<float>(filter.width / 2U), .down = static_cast<float>(filter.height / 2U)};
        const auto least = extremum_within(plan, picture, light, {.across = -reach.across, .down = -reach.down});
        const auto greatest = extremum_within(plan, picture, light, reach);
        const auto restored = [&](Resource given, const scheduling_resource& output) {
            const auto free = plan.scratch(light);
            spread_in_tiles(plan, restoring, request, given, spectrum, free);
            return plan.run({.function = "imaging_deconvolution_bounded"}, output, {.resources = {picture, free, least, greatest}, .records = {record}});
        };
        const auto unclipped = [&] {
            const auto blur = spreading_filter(plan, settings, spreading, request);
            return std::ranges::fold_left(std::views::iota(1U, settings.rounds), picture, [&](Resource given, std::uint32_t) {
                const auto spread = plan.scratch(light);
                spread_in_tiles(plan, spreading, request, restored(given, light), blur, spread);
                return plan.run({.function = "imaging_deconvolution_unclipped"}, light, {.resources = {picture, spread}, .records = {record}});
            });
        };
        restored(settings.rounds > 1U && std::isfinite(settings.clipping) ? unclipped() : picture, as_role(imaging_deconvolution_role_restored, any));
        return plan;
    });
}

}

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

extern "C" auto imaging_deconvolution_plan(const imaging_deconvolution* deconvolution, const scheduling_request* request, void* storage, std::size_t size, scheduling_refusal* refusal) noexcept
    -> std::size_t {
    return graphics::scheduling::stated([&] { return graphics::imaging::planned(*deconvolution, *request); }, storage, size, refusal);
}
