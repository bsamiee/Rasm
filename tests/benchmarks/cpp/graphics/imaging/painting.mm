#include <benchmark/state.h>

#include <array>
#include <cmath>
#include <cstdint>
#include <functional>
#include <span>
#include <utility>
#include <vector>

#include "metal/runner.hpp"
#include "workloads.hpp"

extern "C" {
#include "graphics/imaging/color/dither.h"
#include "graphics/imaging/painting/glyphs.h"
#include "graphics/imaging/painting/kuwahara.h"
#include "graphics/imaging/painting/mosaics.h"
#include "graphics/imaging/painting/presets.h"
}

namespace bench::imaging {

namespace {

// --- [VALUES] --------------------------------------------------------------------------

constexpr std::array<std::int64_t, 3> palette_sizes{0, 16, 64};

// --- [BENCHMARKS] ----------------------------------------------------------------------

auto laid(const benchmark::State& state, const imaging_mosaic& mosaic) -> Work {
    return {
        .plan = {imaging_mosaic_plan, mosaic}, .given = {{.role = imaging_mosaic_role_picture, .content = shaded}}, .wanted = imaging_mosaic_role_shown, .expected = redrawn(extent_of(state).width)
    };
}

auto typeset(const benchmark::State& state) -> Work {
    constexpr auto side = 16U;
    auto page = imaging_glyph_page_typeset;
    page.luminance = {.x = 0.2126F, .y = 0.7152F, .z = 0.0722F};
    page.side = side;
    page.count = 6000U;
    const auto characters = [](std::uint32_t x, std::uint32_t y) static {
        const auto held = ((x * (y / side + 3U)) ^ (y * (x / side + 5U))) % side;
        return Texel{{0, 0, 0, held < (x / side + y / side) % side ? _Float16{1} : _Float16{0}}};
    };
    return {
        .plan = {imaging_glyph_plan, page},
        .given = {{.role = imaging_glyph_role_picture, .content = shaded}, {.role = imaging_glyph_role_sheet, .content = characters}},
        .wanted = imaging_glyph_role_shown,
        .expected = redrawn(extent_of(state).width)
    };
}

auto brushed(const benchmark::State& state, float radius) -> Work {
    auto brush = imaging_kuwahara_anisotropic;
    brush.radius = radius;
    return {
        .plan = {imaging_kuwahara_plan, brush},
        .given = {{.role = imaging_kuwahara_role_picture, .content = shaded}},
        .wanted = imaging_kuwahara_role_finished,
        .expected = redrawn(extent_of(state).width)
    };
}

auto rounded(const benchmark::State& state, bool diffuses) -> Work {
    static constexpr std::array floyd_steinberg{0.0F, 0.0F, 7.0F / 16.0F, 3.0F / 16.0F, 5.0F / 16.0F, 1.0F / 16.0F};
    constexpr auto level = 0.3125F;
    const auto colors = static_cast<std::uint32_t>(state.range(2));
    std::vector<Given> given{{.role = imaging_dither_role_scene, .content = evenly(Texel::of(level, level, level))}};
    given.insert(given.end(),
        colors > 0U ? 1U : 0U,
        {.role = imaging_dither_role_palette,
            .content =
                [colors](std::uint32_t x, std::uint32_t) {
                    const auto light = static_cast<float>(x) / static_cast<float>(colors - 1U);
                    return Texel::of(light, light, light);
                },
            .size = Extent{.width = colors, .height = 1U}});
    return {
        .plan =
            {imaging_dither_plan,
                imaging_dither{
                    .rounding =
                        {.max_code = 15.0F, .amount = 1.0F, .dither = {.offset = 1, .frames = 1U, .doublings = 3U, .source = diffuses ? threshold_code_white : threshold_code_dispersed, .cell = 1.0F}},
                    .weights = floyd_steinberg.data(),
                    .weight_count = diffuses ? floyd_steinberg.size() : 0UZ,
                    .columns = 3U
                }},
        .given = std::move(given),
        .wanted = imaging_dither_role_picture,
        .expected = [](std::span<const Texel> texels) static { return varied(texels) && std::abs(mean_of(texels) - double{level}) < 0.04; }
    };
}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

auto register_painting() -> void {
    const auto frame = std::span{frames}.first(1U);
    const Parameter colors{.name = "colors", .values = palette_sizes};
    register_plan("imaging/painting/mosaic", std::bind_back(laid, imaging_mosaic_palladianum), frame);
    register_plan("imaging/painting/tesserae", std::bind_back(laid, imaging_mosaic_vermiculatum), frame);
    register_plan("imaging/painting/glyphs", typeset, frame);
    register_plan("imaging/painting/brush/fine", std::bind_back(brushed, 0.004F), frame);
    register_plan("imaging/painting/brush/broad", std::bind_back(brushed, 0.013F), frame);
    register_plan("imaging/painting/dither/diffused", std::bind_back(rounded, true), frame, colors);
    register_plan("imaging/painting/dither/dispersed", std::bind_back(rounded, false), frame, colors);
}

}
