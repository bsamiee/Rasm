#pragma once

#include <algorithm>
#include <array>
#include <bit>
#include <cstdint>
#include <expected>
#include <iterator>
#include <ranges>
#include <utility>
#include <vector>

#include "data/parameters/vectors.h"
#include "dither.h"
#include "graphics/imaging/analysis/pyramids.hxx"
#include "graphics/scheduling/limits.hxx"
#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hxx"

#pragma clang assume_nonnull begin

namespace graphics::imaging {

// --- [TYPES] ---------------------------------------------------------------------------

struct Dither_source {
    scheduling::Resource scene{};
    scheduling::Resource palette{};
    std::uint32_t plane{};
    packed_float2 ratio{};
};

// --- [OPERATIONS] ----------------------------------------------------------------------

inline auto passes_on(const imaging_error_diffusion& errors) -> std::expected<void, scheduling_refusal> {
    using scheduling::within;
    return within("errors.columns", errors.columns, 1.0, imaging_dither_palette_limit_weights).and_then([&] { return within("errors.offset", errors.offset, 0.0, errors.columns - 1U); }).and_then([&] {
        return scheduling::each_row(errors.weights | std::views::take(errors.offset + 1U), [](float weight, std::uint32_t row) { return within("errors.weights", weight, 0.0, 0.0, row); });
    });
}

inline auto diffusion_reach(const imaging_error_diffusion& spread) -> std::array<std::uint32_t, 2> {
    constexpr std::uint32_t front = imaging_diffusion_front_rows;
    const auto last = std::ranges::find_last_if(spread.weights, [](float weight) static { return weight > 0.0F; });
    const auto rows = last.empty() ? 1U : 1U + static_cast<std::uint32_t>(std::ranges::size(spread.weights) - last.size()) / spread.columns;
    return {front * (imaging_diffusion_front_run / 2U + spread.columns) + 2U * imaging_diffusion_front_line, front + rows};
}

inline auto diffuse(scheduling::Plan& plan, const imaging_dither& dither, const Dither_source& from, scheduling::Resource picture, const scheduling_resource& content) -> void {
    using scheduling::Resource;
    constexpr std::uint32_t front = imaging_diffusion_front_rows;
    const auto& spread = dither.errors;
    const auto reach = diffusion_reach(spread);
    const auto rows = reach[1] - front;
    const auto sized = [&](scheduling_format format) { return scheduling::plane(format, content.extent[0], content.extent[1]); };
    const auto carried = sized(from.plane != 0U ? scheduling_format_rgba8_unorm : scheduling_format_rgba16_float);
    const auto errors = plan.scratch(carried);
    const auto laid = spread.clustering > 0.0F ? plan.scratch(carried) : Resource::none;
    const auto run = [&](std::uint32_t number, Resource output, Resource standing) {
        std::vector arguments{plan.bound({}, output, scheduling_access_updated)};
        arguments.push_back(plan.bound(arguments, errors, scheduling_access_updated));
        const auto reads = [&](Resource resource, std::uint32_t texel, std::uint32_t plane) {
            auto argument = plan.bound(arguments, resource, scheduling_access_read);
            std::ranges::transform(reach, std::ranges::begin(argument.reach), [&](std::uint32_t pixels) { return static_cast<std::uint16_t>(from.plane == 0U ? pixels / texel + 2U : 0U); });
            argument.plane = plane;
            arguments.push_back(argument);
        };
        reads(from.scene, 1U, from.plane);
        reads(from.palette, 1U, 0U);
        reads(standing, front, 0U);
        arguments.push_back(plan.bound(arguments, laid, scheduling_access_updated));
        std::ranges::for_each(std::views::indices(front + 1U), [&](std::uint32_t distance) {
            const auto [sides, length] = distance % front == 0U ? std::pair{1U, std::uint32_t{imaging_diffusion_front_line}} : std::pair{2U, std::uint32_t{imaging_diffusion_front_run}};
            plan.add({.function = "imaging_diffused",
                         .grid = {content.extent[0] / length + 2U, sides * (content.extent[1] / (2U * front) + 3U), 1U},
                         .cut = scheduling_axis_flags_all,
                         .weight = static_cast<float>(length * spread.columns * rows)},
                arguments,
                {.records =
                        {scheduling::Record{dither},
                            scheduling::Record{imaging_diffusion_pass{.distance = distance, .run = number, .rows = rows, .sides = sides, .length = length, .ratio = from.ratio}}},
                    .constants = {scheduling::constant(imaging_dither_constant_plates, from.plane != 0U)}});
        });
    };
    run(0U, Resource::none, Resource::none);
    run(1U, picture, reduced(plan, errors, sized(scheduling_format_rgba16_float), static_cast<std::uint32_t>(std::countr_zero(front)), {}));
}

}

#pragma clang assume_nonnull end
