#include <benchmark/state.h>
#include <simd/simd.h>

#include <algorithm>
#include <array>
#include <cstddef>
#include <cstdint>
#include <functional>
#include <numbers>
#include <ranges>
#include <span>
#include <vector>

#include "bench/runner.hxx"
#include "graphics/effects/layers/drawing.h"
#include "graphics/effects/layers/forms.h"
#include "graphics/effects/layers/regions.h"
#include "graphics/effects/presets.h"
#include "graphics/shading/light/sources.h"
#include "graphics/shading/surfaces/properties.h"
#include "graphics/shading/textures.h"
#include "metal/runner.hxx"

namespace bench {

namespace {

// --- [BENCHMARKS] ----------------------------------------------------------------------

auto panels(const benchmark::State& state, float roughness, float rib) -> Work {
    struct Page {
        std::vector<effect_layer_region> regions;
        std::array<shading_light, 2> lamps;
    };

    constexpr float pixel = 0.5F;
    const auto extent = extent_of(state);
    const auto across = static_cast<std::uint32_t>(state.range(2));
    const auto size = simd_float(simd_uint2{extent.width, extent.height}) * pixel;
    const simd_float2 cell = size / static_cast<float>(across);
    const auto panel = [across, cell](std::uint32_t at) {
        constexpr auto inset = 0.05F;
        const auto origin = simd_float(simd_uint2{at % across, at / across}) + inset;
        return effect_layer_region{.rectangle = simd_make_float4(origin * cell, (1.0F - 2.0F * inset) * cell), .radii = {24, 24, 24, 24}, .smoothness = 1};
    };
    const auto lamp = [size](float place, float level) {
        return shading_light{
            .shape = shading_light_shape_sphere, .center = {.x = place * size.x, .y = -0.4F * size.y, .z = 300}, .across = {.x = 60}, .up = {.y = 60}, .radiance = {.x = level, .y = level, .z = level}
        };
    };
    const auto text = [height = extent.height](std::uint32_t x, std::uint32_t y) {
        const auto ink = (x / 9U + y / 23U) % 3U == 0U ? 0.08F : 0.9F;
        return Texel::of(ink, static_cast<float>(y) / static_cast<float>(height), ink);
    };
    return {
        .plan =
            {effect_layer_plan,
                Page{.regions = std::views::indices(across * across) | std::views::transform(panel) | std::ranges::to<std::vector>(), .lamps = {lamp(0.3F, 12), lamp(0.8F, 4)}},
                [roughness, rib](const Page& held) {
                    auto material = shading_surface_properties_dielectric;
                    material.roughness = 0.05F;
                    material.transmission = {0.9F, 0.97F, 0.94F, 1};
                    material.transmission_depth = 24;
                    const auto pressing = [rib](float turn) -> effect_layer_face { return {.pressing = {.pitch = {16, 0}, .turn = turn, .depth = rib, .crossing = 1}}; };
                    return effect_layer_drawing{
                        .layer =
                            {.body =
                                    {.material = material,
                                        .backing = {.thickness = 10, .distance = 24, .roughness = roughness, .saturation = 1, .brightness = 1, .opacity = 1},
                                        .light = {.room = shading_light_studio_photographic, .white = 100, .lamps = static_cast<std::uint32_t>(held.lamps.size())},
                                        .outline =
                                            {.source = effect_layer_outline_source_regions,
                                                .bezel = {14, 0.5F},
                                                .rise = 8,
                                                .section = effect_layer_section_smooth,
                                                .center = {0.5F, 0.5F},
                                                .stretch = {1, 1}},
                                        .front = pressing(0),
                                        .back = pressing(std::numbers::pi_v<float> / 2),
                                        .regions = static_cast<std::uint32_t>(held.regions.size())},
                                .regions = held.regions.data(),
                                .lamps = held.lamps.data()},
                        .pixel = pixel,
                        .reads = 24,
                        .across = shading_texture_wrap_clamp,
                        .down = shading_texture_wrap_clamp
                    };
                }},
        .given = {{.role = effect_layer_role_layer, .content = text}},
        .wanted = effect_layer_role_picture,
        .expected = [text, width = extent.width](std::span<const Texel> texels) {
            const auto kept = [&](std::size_t at) { return texels[at].lanes == text(static_cast<std::uint32_t>(at % width), static_cast<std::uint32_t>(at / width)).lanes; };
            return kept(0U) && std::ranges::any_of(std::views::indices(texels.size()), std::not_fn(kept));
        }
    };
}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

auto register_benchmarks() -> void {
    record_gpu_context();
    constexpr std::array<Extent, 1> page{Extent{.width = 3840U, .height = 2160U}};
    constexpr std::array<std::int64_t, 2> grids{1, 4};
    const Parameter across{.name = "across", .values = grids};
    register_plan("effects/layer/clear", std::bind_back(panels, 0.0F, 0.0F), page, across);
    register_plan("effects/layer/frosted", std::bind_back(panels, 0.5F, 0.0F), page, across);
    register_plan("effects/layer/block", std::bind_back(panels, 0.0F, 2.0F), page, across);
}

}
