#include <benchmark/state.h>

#include <algorithm>
#include <array>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <memory>
#include <ranges>
#include <span>
#include <utility>
#include <vector>

#include "metal/runner.hpp"
#include "workloads.hpp"

extern "C" {
#include "graphics/imaging/analysis/measurement.h"
#include "graphics/imaging/analysis/motion.h"
#include "graphics/imaging/analysis/presets.h"
#include "graphics/imaging/analysis/stripes.h"
#include "graphics/imaging/analysis/structure_tensor.h"
}

namespace bench::imaging {

namespace {

// --- [VALUES] --------------------------------------------------------------------------

constexpr std::array<std::int64_t, 2> halvings{0, 1};
constexpr std::array<std::int64_t, 2> partings{0, 1};

// --- [FIXTURES] ------------------------------------------------------------------------

auto folds(std::uint32_t x, std::uint32_t y) -> Texel {
    const auto light = 0.5F + 0.2F * std::sin(0.11F * static_cast<float>(x) + 2.0F * std::sin(0.013F * static_cast<float>(y)));
    return Texel::of(light, light, light);
}

auto varied(std::span<const Texel> texels) -> bool {
    return std::ranges::all_of(texels, [](const Texel& texel) static { return std::ranges::all_of(texel.lanes, [](_Float16 lane) static { return std::isfinite(float{lane}); }); })
           && std::ranges::any_of(texels, [first = texels.front().lanes](const Texel& texel) { return texel.lanes != first; });
}

// --- [BENCHMARKS] ----------------------------------------------------------------------

auto waveform(const benchmark::State& state) -> Work {
    struct Reading {
        Imaging_measured pixels;
        imaging_scope_view view;
        imaging_measurement measurement;
    };

    constexpr auto columns = 512U;
    constexpr auto levels = 256U;
    constexpr auto planes = 4U;
    constexpr auto level = 64U;
    constexpr auto paint = (static_cast<float>(level) + 0.25F) / static_cast<float>(levels);
    const auto [width, height] = extent_of(state);
    const auto reading = std::make_shared<Reading>(Reading{
        .pixels = {
            .measures = {.x = imaging_measure_red, .y = imaging_measure_green, .z = imaging_measure_blue, .w = imaging_measure_light},
            .alpha = metal_pixel_alpha_straight,
            .light = {.rgb = {.x = 0.25F, .y = 0.5F, .z = 0.25F}},
            .region = {.left = 0, .top = 0, .right = static_cast<std::int32_t>(width), .bottom = static_cast<std::int32_t>(height)}
        }
    });
    reading->view.drawing.scope = {
        .kind = imaging_scope_kind_waveform,
        .columns = columns,
        .rows = levels,
        .planes = planes,
        .levels = {.stops = 0U, .start = 0.0F, .bins = static_cast<float>(levels), .toe = 0.0F},
        .pixels = reading->pixels
    };
    reading->measurement = {.rows = &reading->pixels, .row_count = 1U, .scope = &reading->view};
    const auto counted = [=](std::uint32_t bin) { return bin / columns % levels == level ? width / columns * height : 0U; };
    return {
        .plan = {imaging_measurement_plan, std::shared_ptr<const imaging_measurement>{reading, &reading->measurement}},
        .given = {{.role = imaging_measurement_role_picture, .content = evenly(Texel::of(paint, paint, paint))}},
        .wanted = imaging_measurement_role_tallies,
        .expected = std::views::indices(columns * levels * planes) | std::views::transform(counted) | std::ranges::to<std::vector>()
    };
}

auto formed(const benchmark::State&) -> Work {
    return {
        .plan = {imaging_structure_plan, imaging_structure{.deviation = 2.0F, .faint = 0.01F}},
        .given = {{.role = imaging_structure_role_picture, .content = folds}},
        .wanted = imaging_structure_role_form,
        .expected = varied
    };
}

auto between(const benchmark::State& state) -> Work {
    auto flow = imaging_flow_footage;
    flow.halvings = static_cast<std::uint32_t>(state.range(2));
    return {
        .plan = {imaging_frame_between_plan, Imaging_frame_between{.flow = flow, .forward = {}, .backward = {}, .interval = 1.0F / 24.0F, .moment = 0.4F}},
        .given = {{.role = imaging_flow_role_first, .content = folds}, {.role = imaging_flow_role_second, .content = [](std::uint32_t x, std::uint32_t y) static { return folds(x + 9U, y); }}},
        .wanted = imaging_flow_role_picture,
        .expected = varied
    };
}

auto followed(const benchmark::State& state) -> Work {
    constexpr auto border = 64U;
    const auto side = [](std::uint32_t x) static { return x / border % 2U; };
    const auto form = [](std::uint32_t x, std::uint32_t y) static {
        const auto angle = 1.2F * std::sin(0.03F * static_cast<float>(x)) + 0.8F * std::sin(0.021F * static_cast<float>(y));
        return Texel::of(std::sin(angle) * std::sin(angle), -std::sin(angle) * std::cos(angle), std::cos(angle) * std::cos(angle));
    };
    const auto outlines = [side, width = extent_of(state).width](std::uint32_t x, std::uint32_t) {
        const bool leaves = side(x) != side(std::min(x + 1U, width - 1U)) || (x > 0U && side(x) != side(x - 1U));
        return Texel::of(leaves && side(x) == 1U ? 1.0F : 0.0F, leaves && side(x) == 0U ? 1.0F : 0.0F, 0.0F);
    };
    std::vector<Given> given{{.role = std::uint32_t{imaging_stripes_role_guides} + imaging_guide_form, .content = form}};
    given.resize(1UZ + static_cast<std::size_t>(state.range(2)), {.role = std::uint32_t{imaging_stripes_role_guides} + imaging_guide_outlines, .content = outlines});
    return {
        .plan = {imaging_stripes_plan, Stripes{.spacing = 4.0F, .pitch = 1.0F, .stagger = 0.5F, .middle = 0.5F, .reach = 4.0F, .ground = 0.5F, .course = {.hand = 0.4F, .following = 1.0F}}},
        .given = std::move(given),
        .wanted = imaging_stripes_role_stripes,
        .expected = varied
    };
}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

auto register_analysis() -> void {
    const auto frame = std::span{frames}.first(1U);
    register_plan("imaging/analysis/waveform", waveform, std::span{frames}.last(1U));
    register_plan("imaging/analysis/structure", formed, frame);
    register_plan("imaging/analysis/frame_between", between, frame, Parameter{.name = "halvings", .values = halvings});
    register_plan("imaging/analysis/stripes", followed, frame, Parameter{.name = "parted", .values = partings});
}

}
