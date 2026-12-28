#include <benchmark/state.h>

#include <algorithm>
#include <array>
#include <cstdint>
#include <functional>
#include <ranges>
#include <span>
#include <string>
#include <utility>

#include "metal/runner.hpp"
#include "workloads.hpp"

extern "C" {
#include "graphics/imaging/patterns/density.h"
#include "graphics/shading/fields/noise.h"
}

namespace bench::imaging {

namespace {

// --- [VALUES] --------------------------------------------------------------------------

constexpr std::array<std::int64_t, 2> octave_counts{1, 4};

// --- [BENCHMARKS] ----------------------------------------------------------------------

auto noise_of(metal_noise_basis_code basis, std::int64_t octaves) -> field_noise {
    return {
        .wavelength = {.x = 0.09F, .y = 0.09F, .z = 0.0F},
        .seed = 7U,
        .basis = basis,
        .octaves = {.detail = static_cast<float>(octaves), .roughness = 0.5F, .lacunarity = 2.0F},
        .perlin = {.fractal = metal_fractal_code_fbm, .offset = 0.5F, .gain = 2.0F},
        .voronoi = {.feature = metal_voronoi_feature_code_f1, .exponent = 0.5F, .randomness = 1.0F, .smoothness = 0.25F},
        .gabor = {.frequency = 0.5F, .anisotropy = 0.5F, .orientation = 0.25F},
        .impulses = 8U
    };
}

auto matter(const benchmark::State& state, const imaging_noise_density& formed) -> Work {
    constexpr auto tones = 32U;
    const auto [width, height] = extent_of(state);
    return {
        .plan =
            {imaging_density_plan,
                imaging_density{
                    .picture =
                        {.paint = {.extinction = {.x = 1.4F, .y = 1.4F, .z = 1.4F}, .absorbed = 1.0F},
                            .cover = 1.0F,
                            .matter = formed,
                            .frame = {.rows = {{2.0F / static_cast<float>(width), 0.0F}, {0.0F, 2.0F / static_cast<float>(height)}, {-1.0F, -1.0F}}}}
                }},
        .given =
            {{.role = imaging_density_role_colors,
                .content =
                    [](std::uint32_t x, std::uint32_t) static {
                        const auto tone = static_cast<_Float16>(static_cast<float>(x) / static_cast<float>(tones - 1U));
                        return Texel{{tone, tone, _Float16{1}, tone}};
                    },
                .size = Extent{.width = tones, .height = 1U}}},
        .wanted = imaging_density_role_shown,
        .expected = varied
    };
}

auto clouded(const benchmark::State& state, metal_noise_basis_code basis) -> Work { return matter(state, {.noise = noise_of(basis, state.range(2)), .contrast = 1.0F}); }

auto wound(const benchmark::State& state) -> Work {
    return matter(state,
        {.noise = noise_of(metal_noise_basis_code_perlin, 4),
            .bend = noise_of(metal_noise_basis_code_perlin, 4),
            .bend_reach = 0.25F,
            .vortex_radius = 0.9F,
            .vortex_twist = 1.2F,
            .vortex_tunnel = 0.4F,
            .vortex_turns = 0.2F,
            .vortex_arms = 3U,
            .envelope = {.x = 1.0F, .y = 1.0F, .z = 0.0F},
            .contrast = 1.0F});
}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

auto register_patterns() -> void {
    const auto frame = std::span{frames}.first(1U);
    const auto add = [frame](const std::string& basis, metal_noise_basis_code code, std::span<const std::int64_t> octaves) {
        register_plan("imaging/patterns/density/" + basis, std::bind_back(clouded, code), frame, Parameter{.name = "octaves", .values = octaves});
    };
    add("perlin", metal_noise_basis_code_perlin, octave_counts);
    add("voronoi", metal_noise_basis_code_voronoi, octave_counts);
    add("gabor", metal_noise_basis_code_gabor, std::span{octave_counts}.first(1U));
    register_plan("imaging/patterns/density/vortex", wound, frame);
}

}
