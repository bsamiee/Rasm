#include "dither.h"

#include <algorithm>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <ranges>
#include <vector>

#include "data/outcomes/borrowed.hpp"
#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hpp"

namespace graphics::imaging {

namespace {

using data::outcomes::borrowed;
using scheduling::as_role;
using scheduling::every;
using scheduling::greatest_finite;
using scheduling::Handle;
using scheduling::includes;
using scheduling::least_normal;
using scheduling::memory;
using scheduling::Plan;
using scheduling::plane;
using scheduling::Reach;
using scheduling::Record;
using scheduling::Resource;
using scheduling::sized;
using scheduling::supplies;
using scheduling::within;

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [REFUSALS]

auto carried(const imaging_dither& dither, const scheduling_request& request) -> std::expected<void, scheduling_refusal> {
    const auto& threshold = dither.rounding.dither;
    const auto spreads = [&] {
        return within("columns", dither.columns, 1.0, dither_tile_reach)
            .and_then([&] { return within("weight_count", dither.weight_count, dither.columns, std::min<std::uint32_t>(dither.columns * dither_tile_rows, palette_limit_weights)); })
            .and_then([&] { return within("rounding.dither.offset", threshold.offset, 0.0, dither.columns - 1U); });
    };
    const auto screened = [&] {
        const bool reads = threshold.source == threshold_code_screen || threshold.source == threshold_code_picture;
        const double least = threshold.source == threshold_code_masks && !includes(request.held, imaging_dither_role_thresholds) ? 1.0 : 0.0;
        return every(supplies(request, imaging_dither_role_thresholds, "thresholds", reads), within("mask.frames", dither.mask.frames, least, noise_mask_limit_texels)).and_then([&] {
            const auto texels = std::uint64_t{dither.mask_side} * dither.mask_side * dither.mask.frames;
            return within("mask_side", texels, least, noise_mask_limit_texels);
        });
    };
    return sized(request).and_then([&] { return supplies(request, imaging_dither_role_scene, "scene"); }).and_then([&] { return dither.weight_count > 0U ? spreads() : screened(); });
}

// --- [MASKS]

auto ranked_noise(Plan& plan, const imaging_noise_mask& mask, const scheduling_resource& ranks) -> Resource {
    const auto texels = ranks.extent[0] * ranks.extent[1];
    const auto steps = std::clamp<std::uint32_t>(noise_mask_limit_visits / texels - 1U, 1U, noise_mask_limit_steps);
    const auto order = ranks.source == scheduling_source_caller ? plan.result(ranks.role, ranks) : plan.scratch(ranks);
    std::ranges::for_each(std::views::indices(texels) | std::views::stride(steps), [&](std::uint32_t first) {
        plan.update({.function = "imaging_noise_mask_ranks", .grid = {1U, 1U, 1U}, .unit = scheduling_unit_groups, .group = {noise_mask_limit_threads, 1U, 1U}},
            order,
            {.records = {Record{imaging_noise_mask_pass{.mask = mask, .first = first, .steps = std::min(steps, texels - first)}}}});
    });
    return order;
}

auto noise_values(Plan& plan, const imaging_noise_mask& mask, Resource ranks, const scheduling_resource& values) -> Resource {
    return plan.run({.function = "imaging_noise_mask_values"}, values, {.resources = {ranks}, .records = {Record{imaging_noise_mask_pass{.mask = mask, .first = 0U, .steps = 0U}}}});
}

auto planned(const imaging_noise_mask& mask, const scheduling_request& request) -> std::expected<Plan, scheduling_refusal> {
    return every(within("width", request.width, 1.0, noise_mask_limit_texels),
        within("height", request.height, 1.0, noise_mask_limit_texels / request.width),
        within("frames", mask.frames, 1.0, request.height))
        .and_then([&] { return within("height", request.height, request.height / mask.frames * mask.frames, request.height / mask.frames * mask.frames); })
        .and_then([&] { return every(within("spread", mask.spread, least_normal, greatest_finite), within("persistence", mask.persistence, least_normal, greatest_finite)); })
        .transform([&] {
            Plan plan{request, imaging_noise_mask_role_mask};
            const auto content = plan.picture(scheduling_format_rgba32_float);
            const auto ranks = as_role(imaging_noise_mask_role_ranks, content);
            const auto order = plan.holds(imaging_noise_mask_role_ranks) ? plan.supplied(imaging_noise_mask_role_ranks, content) : ranked_noise(plan, mask, ranks);
            noise_values(plan, mask, order, as_role(imaging_noise_mask_role_mask, content));
            return plan;
        });
}

// --- [ROUNDING]

auto diffused(Plan& plan, const imaging_dither& dither, const std::vector<Resource>& reads, const scheduling_resource& picture) -> void {
    const auto rows = static_cast<std::uint32_t>(dither.weight_count) / dither.columns;
    imaging_diffusion record{.rounding = dither.rounding, .columns = dither.columns, .rows = rows, .weights = {}};
    std::ranges::copy(borrowed(dither.weights, dither.weight_count), std::ranges::begin(record.weights));
    const auto written = plan.result(picture.role, picture);
    std::vector<scheduling_argument> arguments{plan.bound({}, written, scheduling_access_written)};
    std::ranges::for_each(reads, [&](Resource read) {
        auto argument = plan.bound(arguments, read, scheduling_access_read);
        argument.reach[0] = dither_tile_span + 1U;
        argument.reach[1] = dither_tile_rows + 1U;
        arguments.push_back(argument);
    });
    arguments.push_back(memory(0U, std::uint64_t{rows} * dither_tile_span * sizeof(packed_float3)));
    plan.add({.function = "imaging_diffused",
                 .grid = {(picture.extent[0] + dither_tile_width - 1U) / dither_tile_width, (picture.extent[1] + dither_tile_height - 1U) / dither_tile_height, 1U},
                 .unit = scheduling_unit_groups,
                 .group = {dither_tile_rows, 1U, 1U},
                 .cut = scheduling_axis_flags_all,
                 .weight = static_cast<float>(dither.weight_count),
                 .block = dither_tile_width},
        std::move(arguments),
        {.records = {Record{record}}});
}

auto dithered(Plan& plan, const imaging_dither& dither, const std::vector<Resource>& reads, const scheduling_resource& picture) -> void {
    auto rounding = dither.rounding;
    const bool masks = rounding.dither.source == threshold_code_masks;
    const auto content = plane(scheduling_format_rgba32_float, dither.mask_side, dither.mask_side * dither.mask.frames);
    const auto made = [&](Plan& apart) {
        auto mask = dither.mask;
        mask.domain = noise_mask_domain_code_uniform;
        return noise_values(apart, mask, ranked_noise(apart, mask, content), as_role(imaging_dither_role_thresholds, content));
    };
    const auto thresholds = masks ? plan.prepared(imaging_dither_role_thresholds, content, made) : plan.supplied(imaging_dither_role_thresholds, plane(scheduling_format_any, 0U, 0U));
    rounding.dither.frames = masks && !plan.holds(imaging_dither_role_thresholds) ? dither.mask.frames : rounding.dither.frames;
    const auto handles = std::views::single(Handle{.record = 0U, .offset = offsetof(Quantized, dither) + offsetof(Dither_parameters, thresholds), .texture = thresholds})
                         | std::views::filter([](const Handle& handle) static { return handle.texture != Resource::none; })
                         | std::ranges::to<std::vector>();
    plan.output({.function = "imaging_dithered", .weight = 1.0F + static_cast<float>(rounding.mixture)},
        picture,
        {.resources = reads, .records = {Record{rounding}}, .handles = handles, .reach = {Reach{}, Reach{}}});
}

auto planned(const imaging_dither& dither, const scheduling_request& request) -> std::expected<Plan, scheduling_refusal> {
    return carried(dither, request).transform([&] {
        Plan plan{request, imaging_dither_role_picture};
        const auto content = plan.picture(scheduling_format_any);
        const std::vector reads{plan.supplied(imaging_dither_role_scene, content), plan.supplied(imaging_dither_role_palette, plane(scheduling_format_any, 0U, 0U))};
        const auto picture = as_role(imaging_dither_role_picture, content);
        dither.weight_count > 0U ? diffused(plan, dither, reads, picture) : dithered(plan, dither, reads, picture);
        return plan;
    });
}

}

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

extern "C" auto imaging_dither_plan(const imaging_dither* dither, const scheduling_request* request, void* storage, std::size_t size, scheduling_refusal* refusal) noexcept -> std::size_t {
    return graphics::scheduling::stated([&] { return graphics::imaging::planned(*dither, *request); }, storage, size, refusal);
}

extern "C" auto imaging_noise_mask_plan(const imaging_noise_mask* mask, const scheduling_request* request, void* storage, std::size_t size, scheduling_refusal* refusal) noexcept -> std::size_t {
    return graphics::scheduling::stated([&] { return graphics::imaging::planned(*mask, *request); }, storage, size, refusal);
}
