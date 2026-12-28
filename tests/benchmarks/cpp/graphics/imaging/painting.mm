#include <benchmark/state.h>

#include <algorithm>
#include <array>
#include <cmath>
#include <cstdint>
#include <expected>
#include <memory>
#include <span>
#include <string>
#include <utility>

#include "graphics/scheduling/plan.hpp"
#include "metal/runner.hpp"
#include "plans.hpp"
#include "surfaces.hpp"

extern "C" {
#include "graphics/imaging/painting/glyphs.h"
#include "graphics/imaging/painting/kuwahara.h"
#include "graphics/imaging/painting/mosaics.h"
}

namespace bench::imaging {

namespace {

// --- [FIXTURES] ------------------------------------------------------------------------

constexpr imaging_mosaic_setting lamplit{
    .grout = {.x = 0.3F, .y = 0.28F, .z = 0.25F},
    .covering = 1.0F,
    .joint = 0.001F,
    .crown = -0.3F,
    .bevel = 0.001F,
    .incline = 0.6F,
    .variation = 0.1F,
    .joint_roughness = 0.9F,
    .stone = {.tilt = 0.12F, .roughness = 0.3F},
    .gold = {.facing = 0.7F, .tilt = 0.1F, .roughness = 0.15F},
    .hung = {.x = 0.0F, .y = 0.6F, .z = 1.5F},
    .distance = 1.6F,
    .lamp = {.toward = {.x = -0.6F, .y = -0.6F, .z = 0.6F}, .ambient = 0.4F, .spread = 0.05F}
};

auto shaded(std::uint32_t x, std::uint32_t y) -> Texel {
    const auto wave = [](std::uint32_t at, float period) static { return 0.5F + (0.5F * std::sin(static_cast<float>(at) / period)); };
    return texel_of(wave(x, 97.0F), wave(y, 71.0F), wave(x + y, 131.0F));
}

auto inked(std::span<const Texel> texels) -> bool {
    return std::ranges::all_of(texels, [](const Texel& texel) static { return std::ranges::all_of(texel.lanes, [](_Float16 lane) static { return std::isfinite(float{lane}); }); });
}

auto laid(const imaging_mosaic& work) {
    return [work](const benchmark::State&) -> Work {
        return {
            .planner = graphics::scheduling::planner_of(imaging_mosaic_plan),
            .record = std::make_shared<const imaging_mosaic>(work),
            .picture = imaging_mosaic_role_shown,
            .given = {{.role = imaging_mosaic_role_picture, .texel = shaded}},
            .holds = inked
        };
    };
}

auto brushed(float radius) {
    return [radius](const benchmark::State&) -> Work {
        return {
            .planner = graphics::scheduling::planner_of(imaging_kuwahara_plan),
            .record = std::make_shared<const imaging_kuwahara>(
                imaging_kuwahara{.radius = radius, .least = 0.0F, .sharpness = 8.0F, .eccentricity = 1.0F, .uniformity = 0.002F, .hold = 0.0F, .faintest = 0.0F, .strongest = 0.0F, .labeled = 0U}),
            .picture = imaging_kuwahara_role_finished,
            .given = {{.role = imaging_kuwahara_role_picture, .texel = shaded}},
            .holds = inked
        };
    };
}

auto typeset(std::uint32_t count) {
    return [count](const benchmark::State&) -> Work {
        constexpr std::uint32_t side = 16U;
        return {
            .planner = graphics::scheduling::planner_of(imaging_glyph_plan),
            .record = std::make_shared<const imaging_glyph_page>(imaging_glyph_page{
                .text = {.x = 1.0F, .y = 1.0F, .z = 1.0F},
                .inking = 1.0F,
                .covering = 0.65F,
                .luminance = {.x = 0.2126F, .y = 0.7152F, .z = 0.0722F},
                .coloring = glyph_coloring_code_input,
                .shaping = 1.0F,
                .size = 0.0075F,
                .aspect = 1.0F,
                .side = side,
                .count = count,
                .areas = imaging_glyph_areas
            }),
            .picture = imaging_glyph_role_shown,
            .given =
                {{.role = imaging_glyph_role_picture, .texel = shaded},
                    {.role = imaging_glyph_role_sheet,
                        .texel =
                            [](std::uint32_t x, std::uint32_t y) static {
                                const auto held = ((x * (y / side + 3U)) ^ (y * (x / side + 5U))) % side;
                                return Texel{{0, 0, 0, static_cast<_Float16>(held < (x / side + y / side) % side ? 1 : 0)}};
                            }}},
            .holds = inked
        };
    };
}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

auto register_painting(const std::expected<std::shared_ptr<Bench_context>, std::string>&) -> void {
    constexpr auto size = 0.011F;
    constexpr imaging_mosaic_rows shrinking{.stagger = 0.5F, .following = 1.0F, .finest = 10.0F, .crowding = {1.0F, 1.0F}, .ground = 0.1F};
    const auto add = [](const std::string& name, auto stated) { sized(register_plan(name, std::move(stated)), resolutions); };
    add("imaging/painting/mosaic", laid({.arrangement = imaging_mosaic_arrangement_lattice, .size = size, .proportion = 1.0F, .cuts = {.scatter = 1.0F, .exponent = 2.0F}, .setting = lamplit}));
    add("imaging/painting/tesserae",
        laid(
            {.arrangement = imaging_mosaic_arrangement_rows,
                .size = size,
                .proportion = 1.0F,
                .rows = shrinking,
                .smoothing = 0.004F,
                .contrast = 0.1F,
                .rounds = 2U,
                .fitting = {.settled = 1.0F, .fitted = 0.5F, .slack = 0.15F},
                .setting = lamplit}));
    add("imaging/painting/glyph_page", typeset(6000U));
    add("imaging/painting/kuwahara/fine", brushed(0.004F));
    add("imaging/painting/kuwahara/broad", brushed(0.012F));
}

}
