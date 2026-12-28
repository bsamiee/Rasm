#include <benchmark/state.h>
#include <simd/vector_types.h>

#include <algorithm>
#include <array>
#include <cstddef>
#include <cstdint>
#include <functional>
#include <memory>
#include <numbers>
#include <ranges>
#include <span>
#include <string>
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

// --- [TYPES] ---------------------------------------------------------------------------

struct Look {
    std::string name;
    float rough;
    float rib;
};

struct Page {
    std::vector<effect_layer_region> panels;
    std::array<shading_light, 2> lamps;
    effect_layer_drawing drawing;
};

// --- [FIXTURES] ------------------------------------------------------------------------

auto page_of(Extent extent, std::uint32_t across, const Look& look) -> std::shared_ptr<const Page> {
    constexpr float pixel = 0.5F;
    const simd_float2 size{static_cast<float>(extent.width) * pixel, static_cast<float>(extent.height) * pixel};
    const simd_float2 cell = size / static_cast<float>(across);
    const auto panel = [&](std::uint32_t at) {
        const auto row = at / across;
        effect_layer_region region{};
        region.rectangle = {(static_cast<float>(at % across) + 0.05F) * cell.x, (static_cast<float>(row) + 0.05F) * cell.y, 0.9F * cell.x, 0.9F * cell.y};
        region.radii = {24, 24, 24, 24};
        region.smoothness = 1;
        return region;
    };
    const auto lamp = [&](float place, float level) {
        shading_light held{};
        held.shape = shading_light_shape_sphere;
        held.center = {.x = place * size.x, .y = -0.4F * size.y, .z = 300};
        held.across = {.x = 60, .y = 0, .z = 0};
        held.up = {.x = 0, .y = 60, .z = 0};
        held.radiance = {.x = level, .y = level, .z = level};
        return held;
    };
    auto page = std::make_shared<Page>(
        Page{.panels = std::views::indices(across * across) | std::views::transform(panel) | std::ranges::to<std::vector>(), .lamps = {lamp(0.3F, 12), lamp(0.8F, 4)}, .drawing = {}});
    page->drawing.pixel = pixel;
    page->drawing.reads = 24;
    page->drawing.across = shading_texture_wrap_clamp;
    page->drawing.down = shading_texture_wrap_clamp;
    page->drawing.layer.regions = page->panels.data();
    page->drawing.layer.lamps = page->lamps.data();
    auto& body = page->drawing.layer.body;
    body.material = shading_surface_properties_dielectric;
    body.material.roughness = 0.05F;
    body.material.transmission = {0.9F, 0.97F, 0.94F, 1};
    body.material.transmission_depth = 24;
    body.backing = {.thickness = 10, .distance = 24, .roughness = look.rough, .saturation = 1, .brightness = 1, .opacity = 1, .legibility = 0, .contrast = {}};
    body.light.room = shading_light_studio_photographic;
    body.light.white = 100;
    body.light.lamps = static_cast<std::uint32_t>(page->lamps.size());
    body.outline.source = effect_layer_outline_source_regions;
    body.outline.bezel = {14, 0.5F};
    body.outline.rise = 8;
    body.outline.section = effect_layer_section_smooth;
    body.outline.center = {0.5F, 0.5F};
    body.outline.stretch = {1, 1};
    body.front.pressing = {.corners = {}, .pitch = {16, 0}, .origin = {}, .turn = 0, .depth = look.rib, .fillet = 0, .crossing = 1, .alternation = 0, .skew = 0, .path = 0};
    body.back.pressing = body.front.pressing;
    body.back.pressing.turn = std::numbers::pi_v<float> / 2;
    body.regions = static_cast<std::uint32_t>(page->panels.size());
    return page;
}

// --- [BENCHMARKS] ----------------------------------------------------------------------

auto panels(const benchmark::State& state, const Look& look) -> Work {
    const auto extent = extent_of(state);
    const auto page = page_of(extent, static_cast<std::uint32_t>(state.range(2)), look);
    const auto text = [height = extent.height](std::uint32_t x, std::uint32_t y) {
        const auto ink = (x / 9U + y / 23U) % 3U == 0U ? 0.08F : 0.9F;
        return Texel::of(ink, static_cast<float>(y) / static_cast<float>(height), ink);
    };
    return {
        .plan = {effect_layer_plan, std::shared_ptr<const effect_layer_drawing>{page, &page->drawing}},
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
    const std::array looks{Look{.name = "clear", .rough = 0, .rib = 0}, Look{.name = "frosted", .rough = 0.5F, .rib = 0}, Look{.name = "block", .rough = 0, .rib = 2}};
    std::ranges::for_each(looks, [&](const Look& look) { register_plan("effects/layer/" + look.name, std::bind_back(panels, look), page, Parameter{.name = "across", .values = grids}); });
}

}
