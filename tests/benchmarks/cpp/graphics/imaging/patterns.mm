#include <cstdint>
#include <functional>

#include "graphics/imaging/patterns/density.h"
#include "graphics/shading/fields/noise.h"
#include "metal/runner.hxx"

#include "workloads.hxx"

namespace bench::imaging {

namespace {

// --- [FIXTURES] ------------------------------------------------------------------------

auto noise_of(shading_noise_basis basis, std::int64_t octaves) -> field_noise {
    return {
        .wavelength = {.x = 0.09F, .y = 0.09F, .z = 0.0F},
        .seed = 7U,
        .basis = basis,
        .octaves = {.detail = static_cast<float>(octaves), .roughness = 0.5F, .lacunarity = 2.0F},
        .perlin = {.fractal = shading_fractal_fbm, .offset = 0.5F, .gain = 2.0F},
        .voronoi = {.feature = shading_voronoi_feature_f1, .exponent = 0.5F, .randomness = 1.0F, .smoothness = 0.25F},
        .gabor = {.frequency = 0.5F, .anisotropy = 0.5F, .orientation = 0.25F},
        .impulses = 8U
    };
}

auto matter(Extent extent, const imaging_noise_density& formed) -> Work {
    constexpr auto tones = 32U;
    const auto [width, height] = extent;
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
                .size = Extent{.width = tones, .height = 1U},
                .content =
                    [](std::uint32_t x, std::uint32_t) static {
                        const auto tone = static_cast<_Float16>(static_cast<float>(x) / static_cast<float>(tones - 1U));
                        return Texel{{tone, tone, _Float16{1}, tone}};
                    }}},
        .wanted = imaging_density_role_shown,
        .expected = varied
    };
}

// --- [BENCHMARKS] ----------------------------------------------------------------------

auto clouded(Extent extent, std::int64_t octaves, shading_noise_basis basis) -> Work { return matter(extent, {.noise = noise_of(basis, octaves), .contrast = 1.0F}); }

auto wound(Extent extent) -> Work {
    const auto noise = noise_of(shading_noise_basis_perlin, 4);
    return matter(extent,
        {.noise = noise,
            .bend = noise,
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
    const Parameter octaves{.name = "octaves", .values = {1, 4}};
    register_plan("imaging/patterns/density/perlin", std::bind_back(clouded, shading_noise_basis_perlin), frame, octaves);
    register_plan("imaging/patterns/density/voronoi", std::bind_back(clouded, shading_noise_basis_voronoi), frame, octaves);
    register_plan("imaging/patterns/density/gabor", std::bind_back(clouded, shading_noise_basis_gabor), frame, Parameter{.name = octaves.name, .values = {octaves.values.front()}});
    register_plan("imaging/patterns/density/vortex", wound, frame);
}

}
