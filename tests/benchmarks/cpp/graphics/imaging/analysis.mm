#include <benchmark/state.h>

#include <algorithm>
#include <array>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <functional>
#include <memory>
#include <ranges>
#include <span>
#include <utility>
#include <vector>

#include "graphics/imaging/analysis/measurement.h"
#include "graphics/imaging/analysis/motion.h"
#include "graphics/imaging/analysis/stripes.h"
#include "graphics/imaging/analysis/structure_tensor.h"
#include "graphics/imaging/color/measures.h"
#include "graphics/imaging/presets.h"
#include "graphics/shading/color/spaces.h"
#include "metal/runner.hxx"
#include "workloads.hxx"

namespace bench::imaging {

namespace {

// --- [VALUES] --------------------------------------------------------------------------

constexpr std::array<std::int64_t, 2> halvings{0, 1};
constexpr std::array<std::int64_t, 2> partings{0, 1};
constexpr std::array<std::int64_t, 2> contents{0, 1};
constexpr std::array<std::int64_t, 2> palettes{8, 32};
constexpr std::array<std::int64_t, 2> margins{0, 5};
constexpr imaging_light_weights even_light{.rgb = {.x = 0.25F, .y = 0.5F, .z = 0.25F}};

// --- [FIXTURES] ------------------------------------------------------------------------

auto folds(std::uint32_t x, std::uint32_t y) -> Texel {
    const auto light = 0.5F + 0.2F * std::sin(0.11F * static_cast<float>(x) + 2.0F * std::sin(0.013F * static_cast<float>(y)));
    return Texel::of(light, light, light);
}

struct Reading {
    imaging_measured pixels;
    imaging_scope_view view;
    imaging_palette palette;
    imaging_tiles tiles;
    imaging_measurement asked;

    static auto of() -> std::shared_ptr<Reading> {
        const auto made = std::make_shared<Reading>(Reading{
            .pixels = {
                .measures = {.x = imaging_measure_red, .y = imaging_measure_green, .z = imaging_measure_blue, .w = imaging_measure_light},
                .ranged = imaging_measure_light,
                .alpha = shading_color_alpha_straight,
                .light = even_light
            }
        });
        made->asked = {.rows = &made->pixels, .row_count = 1U};
        return made;
    }
};

auto measurement(const std::shared_ptr<Reading>& reading) -> std::shared_ptr<const imaging_measurement> { return {reading, &reading->asked}; }

// --- [BENCHMARKS] ----------------------------------------------------------------------

auto counted(const benchmark::State& state, imaging_scope_kind kind) -> Work {
    constexpr auto levels = 256U;
    constexpr auto planes = 4U;
    constexpr auto middle = 64U;
    const auto extent = extent_of(state);
    const auto [width, height] = extent;
    const bool ramped = state.range(2) != 0;
    const auto columns = kind == imaging_scope_kind_histogram ? 1U : 512U;
    const auto reading = Reading::of();
    reading->view.drawing.scope = {
        .kind = kind,
        .columns = kind == imaging_scope_kind_histogram ? levels : columns,
        .rows = kind == imaging_scope_kind_histogram ? 1U : levels,
        .planes = planes,
        .levels = {.stops = 0U, .start = 0.0F, .bins = static_cast<float>(levels), .toe = 0.0F},
        .pixels = reading->pixels
    };
    reading->asked.scopes = &reading->view;
    reading->asked.scope_count = 1U;
    const auto content = [=](std::uint32_t, std::uint32_t y) {
        const auto light = (static_cast<float>(ramped ? y * levels / height : middle) + 0.25F) / static_cast<float>(levels);
        return Texel::of(light, light, light);
    };
    const auto first_row = [=](std::uint32_t level) { return (level * height + levels - 1U) / levels; };
    const auto pixels = [=](std::uint32_t bin) {
        const auto level = bin / columns % levels;
        return width / columns * (ramped ? first_row(level + 1U) - first_row(level) : level == middle ? height : 0U);
    };
    return {
        .plan = {imaging_measurement_plan, measurement(reading)},
        .given = {{.role = imaging_measurement_role_picture, .content = content}},
        .wanted = imaging_measurement_role_tallies,
        .expected = std::views::indices(columns * levels * planes) | std::views::transform(pixels) | std::ranges::to<std::vector>()
    };
}

auto measured(const benchmark::State&) -> Work {
    return {
        .plan = {imaging_measurement_plan, measurement(Reading::of())},
        .given = {{.role = imaging_measurement_role_picture, .content = [](std::uint32_t x, std::uint32_t) static { return Texel::of(x % 2U == 0U ? 0.25F : 0.75F, 0.25F, 0.5F); }}},
        .wanted = imaging_measurement_role_readings,
        .expected =
            [](std::span<const Texel> texels) static {
                const auto near = [](_Float16 found, float stated) static { return std::abs(float{found} - stated) < 1.0e-3F; };
                return near(texels[imaging_measured_column_mean].lanes[0], 0.5F) && near(texels[imaging_measured_column_deviation].lanes[0], 0.25F)
                       && near(texels[imaging_measured_column_least].lanes[0], 0.25F) && near(texels[imaging_measured_column_greatest].lanes[0], 0.75F);
            },
        .size = Extent{.width = imaging_measured_columns, .height = 1U}
    };
}

auto clustered(const benchmark::State& state) -> Work {
    const auto extent = extent_of(state);
    const auto count = static_cast<std::uint32_t>(state.range(2));
    const auto reading = Reading::of();
    reading->palette = {.count = count, .turns = 16U, .perceived = 0U, .gamut = shading_color_gamut_rec709};
    reading->asked.palette = &reading->palette;
    return {
        .plan = {imaging_measurement_plan, measurement(reading)},
        .given =
            {{.role = imaging_measurement_role_picture,
                .content =
                    [count, width = extent.width](std::uint32_t x, std::uint32_t) {
                        const auto band = x * count / width;
                        const auto light = (static_cast<float>(band) + 0.5F) / static_cast<float>(count);
                        return Texel::of(light, light, light);
                    }}},
        .wanted = imaging_measurement_role_palette,
        .expected =
            [count](std::span<const Texel> texels) {
                return std::ranges::all_of(texels.first(count), [count](const Texel& color) { return std::abs(float{color.lanes[3]} * static_cast<float>(count) - 1.0F) < 0.02F; });
            },
        .size = Extent{.width = count, .height = 2U}
    };
}

auto tiled(const benchmark::State& state) -> Work {
    constexpr auto level = 0.5F;
    constexpr Extent tiles{.width = 16U, .height = 16U};
    const auto margin = 0.01F * static_cast<float>(state.range(2));
    const auto reading = Reading::of();
    reading->tiles = {.columns = tiles.width, .rows = tiles.height, .low = margin, .high = 1.0F - margin};
    reading->asked.tiles = &reading->tiles;
    return {
        .plan = {imaging_measurement_plan, measurement(reading)},
        .given = {{.role = imaging_measurement_role_picture, .content = evenly(Texel::of(level, level, level))}},
        .wanted = imaging_measurement_role_tones,
        .expected =
            [](std::span<const Texel> texels) static {
                return std::ranges::all_of(texels, [](const Texel& tone) static {
                    return std::abs(float{tone.lanes[0]} - level) < 0.03F && std::abs(float{tone.lanes[1]} - level) < 0.03F && std::equal_to{}(tone.lanes[3], _Float16{1});
                });
            },
        .size = tiles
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
        .plan = {imaging_frame_between_plan, imaging_frame_between{.flow = flow, .forward = {}, .backward = {}, .interval = 1.0F / 24.0F, .moment = 0.4F}},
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
        .plan = {imaging_stripes_plan, imaging_stripes{.spacing = 4.0F, .pitch = 1.0F, .stagger = 0.5F, .middle = 0.5F, .reach = 4.0F, .ground = 0.5F, .course = {.hand = 0.4F, .following = 1.0F}}},
        .given = std::move(given),
        .wanted = imaging_stripes_role_stripes,
        .expected = varied
    };
}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

auto register_analysis() -> void {
    const auto frame = std::span{frames}.first(1U);
    const auto delivery = std::span{frames}.last(1U);
    const Parameter ramped{.name = "ramped", .values = contents};
    register_plan("imaging/analysis/histogram", std::bind_back(counted, imaging_scope_kind_histogram), delivery, ramped);
    register_plan("imaging/analysis/waveform", std::bind_back(counted, imaging_scope_kind_waveform), delivery, ramped);
    register_plan("imaging/analysis/readings", measured, delivery);
    register_plan("imaging/analysis/palette", clustered, frame, Parameter{.name = "colors", .values = palettes});
    register_plan("imaging/analysis/tile_tones", tiled, frame, Parameter{.name = "margin", .values = margins});
    register_plan("imaging/analysis/structure", formed, frame);
    register_plan("imaging/analysis/frame_between", between, frame, Parameter{.name = "halvings", .values = halvings});
    register_plan("imaging/analysis/stripes", followed, frame, Parameter{.name = "parted", .values = partings});
}

}
