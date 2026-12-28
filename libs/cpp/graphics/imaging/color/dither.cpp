#include "dither.h"

#include <algorithm>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <ranges>
#include <vector>

#include "blue_noise.h"
#include "blue_noise.hpp"
#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hpp"

namespace graphics::imaging {

namespace {

using scheduling::as_role;
using scheduling::Handle;
using scheduling::listed;
using scheduling::Plan;
using scheduling::plane;
using scheduling::Reach;
using scheduling::Record;
using scheduling::Resource;
using scheduling::within;

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [REFUSALS]

auto carried(const imaging_dither& dither, const scheduling_request& request) -> std::expected<void, scheduling_refusal> {
    constexpr double longest_side = 16384.0;
    const auto& threshold = dither.rounding.dither;
    const auto holds = [&](std::uint32_t role) { return (request.held >> role & 1U) != 0U; };
    const auto spreads = [&] {
        return within("columns", dither.columns, 1.0, dither_tile_reach)
            .and_then([&] { return within("weight_count", dither.weight_count, dither.columns, std::min<std::uint32_t>(dither.columns * dither_tile_rows, palette_limit_weights)); })
            .and_then([&] { return within("rounding.dither.offset", threshold.offset, 0.0, dither.columns - 1U); });
    };
    const auto screened = [&] {
        const bool reads = threshold.source == threshold_code_screen || threshold.source == threshold_code_picture;
        return within("thresholds", holds(imaging_dither_role_thresholds) ? 1.0 : 0.0, reads ? 1.0 : 0.0, 1.0)
            .and_then([&] { return within("mask.frames", dither.mask.frames, 1.0, noise_mask_limit_texels); })
            .and_then([&] {
                const auto texels = std::uint64_t{dither.mask_side} * dither.mask_side * dither.mask.frames;
                return within("mask_side", texels, threshold.source == threshold_code_masks ? 1.0 : 0.0, noise_mask_limit_texels);
            });
    };
    return within("width", request.width, 1.0, longest_side)
        .and_then([&] { return within("height", request.height, 1.0, longest_side); })
        .and_then([&] { return within("scene", holds(imaging_dither_role_scene) ? 1.0 : 0.0, 1.0, 1.0); })
        .and_then([&] { return dither.weight_count > 0U ? spreads() : screened(); });
}

// --- [PASSES]

auto diffused(Plan& plan, const imaging_dither& dither, const std::vector<Resource>& reads, const scheduling_resource& picture) -> void {
    const auto rows = static_cast<std::uint32_t>(dither.weight_count) / dither.columns;
    imaging_diffusion record{.rounding = dither.rounding, .columns = dither.columns, .rows = rows, .weights = {}};
    std::ranges::copy(listed(dither.weights, dither.weight_count), std::ranges::begin(record.weights));
    const auto written = plan.result(picture.role, picture);
    std::vector<scheduling_argument> arguments{plan.bound({}, written, scheduling_access_written)};
    std::ranges::for_each(reads, [&](Resource read) {
        auto argument = plan.bound(arguments, read, scheduling_access_read);
        argument.reach[0] = dither_tile_span + 1U;
        argument.reach[1] = dither_tile_rows + 1U;
        arguments.push_back(argument);
    });
    const auto carry = (std::uint64_t{rows} * dither_tile_span * sizeof(packed_float3) + 15U) / 16U * 16U;
    arguments.push_back({.kind = scheduling_argument_kind_memory, .slot = 0U, .size = carry});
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
        const auto content = plane(scheduling_format_any, request.width, request.height);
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
