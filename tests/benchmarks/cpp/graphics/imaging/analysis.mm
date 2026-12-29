#include <benchmark/state.h>

#include <algorithm>
#include <array>
#include <cmath>
#include <cstdint>
#include <functional>
#include <ranges>
#include <span>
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

constexpr std::array<std::int64_t, 2> palettes{8, 32};
constexpr std::array<std::int64_t, 2> margins{0, 5};
constexpr imaging_measured measured_pixels{
    .measures = {.x = imaging_measure_red, .y = imaging_measure_green, .z = imaging_measure_blue, .w = imaging_measure_light},
    .ranged = imaging_measure_light,
    .alpha = shading_color_alpha_straight,
    .light = {.rgb = {.x = 0.25F, .y = 0.5F, .z = 0.25F}}
};

// --- [FIXTURES] ------------------------------------------------------------------------

auto folds(std::uint32_t x, std::uint32_t y) -> Texel { return gray(0.5F + 0.2F * std::sin(0.11F * static_cast<float>(x) + 2.0F * std::sin(0.013F * static_cast<float>(y)))); }

// --- [BENCHMARKS] ----------------------------------------------------------------------

auto counted(const benchmark::State& state, imaging_scope_kind kind) -> Work {
    constexpr auto levels = 256U;
    constexpr auto planes = 4U;
    constexpr auto middle = 64U;
    const auto [width, height] = extent_of(state);
    const bool ramped = state.range(2) != 0;
    const auto bins = kind == imaging_scope_kind_histogram ? Extent{.width = levels, .height = 1U} : Extent{.width = 512U, .height = levels};
    const auto columns = bins.width * bins.height / levels;
    const auto content = [=](std::uint32_t, std::uint32_t y) { return gray((static_cast<float>(ramped ? y * levels / height : middle) + 0.25F) / static_cast<float>(levels)); };
    const auto first_row = [=](std::uint32_t level) { return (level * height + levels - 1U) / levels; };
    const auto pixels = [=](std::uint32_t bin) {
        const auto level = bin / columns % levels;
        return width / columns * (ramped ? first_row(level + 1U) - first_row(level) : level == middle ? height : 0U);
    };
    const imaging_scope scope{.kind = kind, .columns = bins.width, .rows = bins.height, .planes = planes, .levels = {.bins = static_cast<float>(levels)}, .pixels = measured_pixels};
    return {
        .plan =
            {imaging_measurement_plan,
                imaging_scope_view{.drawing = {.scope = scope}},
                [](const imaging_scope_view& view) static { return imaging_measurement{.rows = &measured_pixels, .row_count = 1U, .scopes = &view, .scope_count = 1U}; }},
        .given = {{.role = imaging_measurement_role_picture, .content = content}},
        .wanted = imaging_measurement_role_tallies,
        .expected = std::views::indices(columns * levels * planes) | std::views::transform(pixels) | std::ranges::to<std::vector>()
    };
}

auto measured(const benchmark::State&) -> Work {
    return {
        .plan = {imaging_measurement_plan, imaging_measurement{.rows = &measured_pixels, .row_count = 1U}},
        .given = {{.role = imaging_measurement_role_picture, .content = [](std::uint32_t x, std::uint32_t) static { return Texel::of(x % 2U == 0U ? 0.25F : 0.75F, 0.25F, 0.5F); }}},
        .wanted = imaging_measurement_role_readings,
        .expected =
            [](std::span<const Texel> texels) static {
                const auto near = [texels](imaging_measured_column column, float stated) { return std::abs(float{texels[column].lanes[0]} - stated) < 1.0e-3F; };
                return near(imaging_measured_column_mean, 0.5F) && near(imaging_measured_column_deviation, 0.25F) && near(imaging_measured_column_least, 0.25F)
                       && near(imaging_measured_column_greatest, 0.75F);
            },
        .size = Extent{.width = imaging_measured_columns, .height = 1U}
    };
}

auto clustered(const benchmark::State& state) -> Work {
    const auto width = extent_of(state).width;
    const auto count = static_cast<std::uint32_t>(state.range(2));
    return {
        .plan =
            {imaging_measurement_plan,
                imaging_palette{.count = count, .turns = 16U, .gamut = shading_color_gamut_rec709},
                [](const imaging_palette& palette) static { return imaging_measurement{.rows = &measured_pixels, .row_count = 1U, .palette = &palette}; }},
        .given =
            {{.role = imaging_measurement_role_picture,
                .content =
                    [count, width](std::uint32_t x, std::uint32_t) {
                        const auto band = x * count / width;
                        return gray((static_cast<float>(band) + 0.5F) / static_cast<float>(count));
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
    return {
        .plan =
            {imaging_measurement_plan,
                imaging_tiles{.columns = tiles.width, .rows = tiles.height, .low = margin, .high = 1.0F - margin},
                [](const imaging_tiles& held) static { return imaging_measurement{.rows = &measured_pixels, .row_count = 1U, .tiles = &held}; }},
        .given = {{.role = imaging_measurement_role_picture, .content = evenly(level)}},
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
        .plan = {imaging_frame_between_plan, imaging_frame_between{.flow = flow, .interval = 1.0F / 24.0F, .moment = 0.4F}},
        .given = {{.role = imaging_flow_role_first, .content = folds}, {.role = imaging_flow_role_second, .content = [](std::uint32_t x, std::uint32_t y) static { return folds(x + 9U, y); }}},
        .wanted = imaging_flow_role_picture,
        .expected = varied
    };
}

auto followed(const benchmark::State& state) -> Work {
    constexpr auto border = 64U;
    const auto form = [](std::uint32_t x, std::uint32_t y) static {
        const auto angle = 1.2F * std::sin(0.03F * static_cast<float>(x)) + 0.8F * std::sin(0.021F * static_cast<float>(y));
        const auto sine = std::sin(angle);
        const auto cosine = std::cos(angle);
        return Texel::of(sine * sine, -sine * cosine, cosine * cosine);
    };
    const auto outlines = [width = extent_of(state).width](std::uint32_t x, std::uint32_t) {
        const bool edge = (x > 0U && x % border == 0U) || (x + 1U < width && (x + 1U) % border == 0U);
        const bool odd = x / border % 2U != 0U;
        return Texel::of(edge && odd ? 1.0F : 0.0F, edge && !odd ? 1.0F : 0.0F, 0.0F);
    };
    const Given guided{.role = std::uint32_t{imaging_stripes_role_guides} + imaging_guide_form, .content = form};
    const Given parted{.role = std::uint32_t{imaging_stripes_role_guides} + imaging_guide_outlines, .content = outlines};
    return {
        .plan = {imaging_stripes_plan, imaging_stripes{.spacing = 4.0F, .pitch = 1.0F, .stagger = 0.5F, .middle = 0.5F, .reach = 4.0F, .ground = 0.5F, .course = {.hand = 0.4F, .following = 1.0F}}},
        .given = state.range(2) != 0 ? std::vector{guided, parted} : std::vector{guided},
        .wanted = imaging_stripes_role_stripes,
        .expected = varied
    };
}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

auto register_analysis() -> void {
    constexpr std::array<std::int64_t, 2> binary{0, 1};
    const Parameter ramped{.name = "ramped", .values = binary};
    register_plan("imaging/analysis/histogram", std::bind_back(counted, imaging_scope_kind_histogram), delivery, ramped);
    register_plan("imaging/analysis/waveform", std::bind_back(counted, imaging_scope_kind_waveform), delivery, ramped);
    register_plan("imaging/analysis/readings", measured, delivery);
    register_plan("imaging/analysis/palette", clustered, frame, Parameter{.name = "colors", .values = palettes});
    register_plan("imaging/analysis/tile_tones", tiled, frame, Parameter{.name = "margin", .values = margins});
    register_plan("imaging/analysis/structure", formed, frame);
    register_plan("imaging/analysis/frame_between", between, frame, Parameter{.name = "halvings", .values = binary});
    register_plan("imaging/analysis/stripes", followed, frame, Parameter{.name = "parted", .values = binary});
}

}
