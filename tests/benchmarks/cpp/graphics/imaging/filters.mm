#include <benchmark/state.h>

#include <cmath>
#include <cstdint>
#include <limits>
#include <span>

#include "metal/runner.hpp"
#include "workloads.hpp"

extern "C" {
#include "graphics/imaging/filters/blur.h"
#include "graphics/imaging/filters/local_tone.h"
#include "graphics/shading/motion.h"
}

namespace bench::imaging {

namespace {

// --- [VALUES] --------------------------------------------------------------------------

constexpr imaging_blur_frame retina{.pixel = 0.5F, .reads = 256U, .primaries = shading_color_primaries_display_p3, .exact = 0U};
constexpr auto paint = Texel::of(0.5F, 0.25F, 1.0F);

// --- [BENCHMARKS] ----------------------------------------------------------------------

auto masked(const benchmark::State& state) -> Work {
    const auto share = [width = extent_of(state).width](std::uint32_t x, std::uint32_t) { return Texel::of(static_cast<float>(x) / static_cast<float>(width), 0.0F, 0.0F); };
    return {
        .plan = {imaging_blur_plan, imaging_blur_work{.blur = {.radius = {200.0F, 200.0F}, .opening = imaging_blur_opening_even, .softness = 0.42F, .edge = imaging_blur_edge_clamp}, .frame = retina}},
        .given = {{.role = imaging_blur_role_scene, .content = evenly(paint)}, {.role = imaging_blur_role_share, .content = share}},
        .wanted = imaging_blur_role_picture,
        .expected = unchanged(paint, 0.01F)
    };
}

auto smeared(const benchmark::State&) -> Work {
    return {
        .plan =
            {imaging_path_blur_plan,
                imaging_path_blur_work{
                    .blur =
                        {.travel = {75.0F, 0.0F},
                            .center = {0.5F, 0.5F},
                            .order = 1.0F,
                            .roundness = 1.0F,
                            .shutter = {.opening = 0.1F, .closing = 0.1F, .phase = -0.5F},
                            .reach = std::numeric_limits<float>::infinity(),
                            .softness = 16.0F,
                            .edge = imaging_blur_edge_clamp},
                    .motion = motion_field_displacement(1.0F),
                    .frame = retina
                }},
        .given = {{.role = imaging_blur_role_scene, .content = evenly(paint)}},
        .wanted = imaging_blur_role_picture,
        .expected = unchanged(paint, 0.01F)
    };
}

auto toned(const benchmark::State&) -> Work {
    static constexpr Detail_gain detail{.width = 0.01F, .gain = 0.4F};
    return {
        .plan =
            {imaging_local_tone_plan,
                Tone_by_area{
                    .tone =
                        {.light = {.rgb = {.x = 0.2126F, .y = 0.7152F, .z = 0.0722F}},
                            .pivot = std::log2(0.18F),
                            .contrast = {1.0F, 1.0F},
                            .lift = {1.5F, -2.0F},
                            .reach = 2.0F,
                            .detail = {1.0F, 1.0F},
                            .edge = 1.0F,
                            .noise = 0.02F,
                            .darkest = -9.0F,
                            .brightest = 6.0F},
                    .gains = &detail,
                    .gain_count = 1U,
                    .area = 0.12F
                }},
        .given = {{.role = local_tone_role_scene, .content = evenly(paint)}},
        .wanted = local_tone_role_picture,
        .expected = [](std::span<const Texel> texels) static { return float{texels.front().lanes[1]} > 0.0F && unchanged(texels.front())(texels); }
    };
}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

auto register_filters() -> void {
    register_plan("imaging/blur/masked", masked, frames);
    register_plan("imaging/path_blur/straight", smeared, frames);
    register_plan("imaging/local_tone", toned, std::span{frames}.last(1U));
}

}
