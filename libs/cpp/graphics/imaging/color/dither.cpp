#include "dither.h"

#include <algorithm>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <ranges>
#include <vector>

#include "dither.hpp"
#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hpp"

namespace graphics::imaging {

namespace {

using scheduling::as_role;
using scheduling::every;
using scheduling::Handle;
using scheduling::includes;
using scheduling::Plan;
using scheduling::plane;
using scheduling::Reach;
using scheduling::Record;
using scheduling::Resource;
using scheduling::sized;
using scheduling::supplies;
using scheduling::within;
using scheduling::within_limits;

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [REFUSALS]

auto carried(const imaging_dither& dither, const scheduling_request& request) -> std::expected<void, scheduling_refusal> {
    const auto& threshold = dither.rounding.dither;
    const auto spreads = [&] { return within_limits(dither, dither.errors).and_then([&] { return within("errors.offset", dither.errors.offset, 0.0, dither.errors.columns - 1U); }); };
    const auto screened = [&] {
        const bool reads = threshold.source == threshold_code_screen || threshold.source == threshold_code_picture;
        const double least = threshold.source == threshold_code_masks && !includes(request.held, imaging_dither_role_thresholds) ? 1.0 : 0.0;
        return every(supplies(request, imaging_dither_role_thresholds, "thresholds", reads), within("mask.frames", dither.mask.frames, least, noise_mask_limit_texels)).and_then([&] {
            const auto texels = std::uint64_t{dither.mask_side} * dither.mask_side * dither.mask.frames;
            return within("mask_side", texels, least, noise_mask_limit_texels);
        });
    };
    return sized(request).and_then([&] { return supplies(request, imaging_dither_role_scene, "scene"); }).and_then([&] { return dither.errors.columns > 0U ? spreads() : screened(); });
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
        .and_then([&] { return within_limits(mask, mask.spread, mask.persistence); })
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

auto dithered(Plan& plan, const imaging_dither& dither, Resource scene, Resource palette, const scheduling_resource& picture) -> void {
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
        {.resources = {scene, palette}, .records = {Record{rounding}}, .handles = handles, .reach = {Reach{}, Reach{}}});
}

auto planned(const imaging_dither& dither, const scheduling_request& request) -> std::expected<Plan, scheduling_refusal> {
    return carried(dither, request).transform([&] {
        Plan plan{request, imaging_dither_role_picture};
        const auto content = plan.picture(scheduling_format_any);
        const auto scene = plan.supplied(imaging_dither_role_scene, content);
        const auto palette = plan.supplied(imaging_dither_role_palette, plane(scheduling_format_any, 0U, 0U));
        const auto picture = as_role(imaging_dither_role_picture, content);
        dither.errors.columns > 0U ? diffuse(plan, dither, {.scene = scene, .palette = palette}, plan.result(picture.role, picture), content) : dithered(plan, dither, scene, palette, picture);
        return plan;
    });
}

}

// --- [INTERFACE]

extern "C" auto imaging_dither_plan(const imaging_dither* dither, const scheduling_request* request, void* storage, std::size_t size, scheduling_refusal* refusal) noexcept -> std::size_t {
    return scheduling::stated([&] { return planned(*dither, *request); }, storage, size, refusal);
}

extern "C" auto imaging_noise_mask_plan(const imaging_noise_mask* mask, const scheduling_request* request, void* storage, std::size_t size, scheduling_refusal* refusal) noexcept -> std::size_t {
    return scheduling::stated([&] { return planned(*mask, *request); }, storage, size, refusal);
}

}
