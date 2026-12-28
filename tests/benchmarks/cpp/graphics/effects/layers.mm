#import <Metal/Metal.h>
#include <benchmark/benchmark_api.h>
#include <benchmark/counter.h>
#include <benchmark/state.h>
#include <benchmark/types.h>
#include <simd/vector_types.h>

#include <algorithm>
#include <array>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <memory>
#include <numbers>
#include <ranges>
#include <span>
#include <string>
#include <utility>
#include <vector>

#include "bench/metric.hpp"
#include "bench/results.hpp"
#include "bench/runner.hpp"
#include "graphics/effects/layers/drawing.h"
#include "graphics/effects/layers/forms.h"
#include "graphics/effects/layers/regions.h"
#include "graphics/scheduling/operations.hpp"
#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/queue.hpp"
#include "graphics/scheduling/status.h"
#include "graphics/shading/fields/section.h"
#include "graphics/shading/light/sources.h"
#include "graphics/shading/surfaces/properties.h"
#include "metal/compute.hpp"
#include "metal/runner.hpp"

namespace bench {

namespace {

using graphics::scheduling::Bound;
using graphics::scheduling::Executor;
using graphics::scheduling::Failure;
using graphics::scheduling::Operation;
using graphics::scheduling::Queue;

// --- [TYPES] ---------------------------------------------------------------------------

struct Look {
    std::string name;
    float rough;
    float rib;
};

struct Page {
    Extent extent;
    std::vector<effect_layer_region> panels;
    std::array<metal_light, 2> lamps;
};

// --- [FIXTURES] ------------------------------------------------------------------------

constexpr float pixel = 0.5F;

auto page_of(Extent extent, std::uint32_t across) -> Page {
    const simd_float2 cell{static_cast<float>(extent.width) * pixel / static_cast<float>(across), static_cast<float>(extent.height) * pixel / static_cast<float>(across)};
    const auto panel = [&](std::uint32_t at) -> effect_layer_region {
        return {
            .rectangle = {(static_cast<float>(at % across) + 0.05F) * cell.x, (static_cast<float>(at / across) + 0.05F) * cell.y, 0.9F * cell.x, 0.9F * cell.y},
            .radii = {24, 24, 24, 24},
            .part = {},
            .arc = {},
            .hole = 0,
            .rounding = 0,
            .smoothness = 1,
            .range = 0,
            .growth = 0,
            .tracing = effect_layer_tracing_none,
            .first_side = 0,
            .sides = 0,
            .reserved = {}
        };
    };
    const auto lamp = [&](float place, float level) {
        metal_light held{};
        held.shape = metal_light_shape_sphere;
        held.center = {place * cell.x * static_cast<float>(across), -0.4F * cell.y * static_cast<float>(across), 300};
        held.across = {60, 0, 0};
        held.up = {0, 60, 0};
        held.radiance = {level, level, level};
        return held;
    };
    return {.extent = extent, .panels = std::views::indices(across * across) | std::views::transform(panel) | std::ranges::to<std::vector>(), .lamps = {lamp(0.3F, 12), lamp(0.8F, 4)}};
}

auto glazed(const Page& page [[clang::lifetimebound]], const Look& look) -> effect_layer_drawing {
    effect_layer_drawing drawing{};
    drawing.pixel = pixel;
    drawing.reads = 24;
    drawing.layer.regions = page.panels.data();
    drawing.layer.lamps = page.lamps.data();
    auto& body = drawing.layer.body;
    body.material = metal_surface_properties_dielectric;
    body.material.roughness = 0.05F;
    body.material.transmission = {0.9F, 0.97F, 0.94F, 1};
    body.material.transmission_depth = 24;
    body.backing = {.thickness = 10, .distance = 24, .roughness = look.rough, .saturation = 1, .brightness = 1, .opacity = 1, .legibility = 0, .contrast = {}};
    body.light.room = metal_studio_photographic;
    body.light.white = 100;
    body.light.lamps = static_cast<std::uint32_t>(page.lamps.size());
    body.outline.source = effect_layer_outline_source_regions;
    body.outline.bezel = {14, 0.5F};
    body.outline.rise = 8;
    body.outline.section = effect_layer_section_smooth;
    body.outline.center = {0.5F, 0.5F};
    body.outline.stretch = {1, 1};
    body.front.pressing = {.corners = {}, .pitch = {16, 0}, .origin = {}, .turn = 0, .depth = look.rib, .fillet = 0, .crossing = 1, .alternation = 0, .skew = 0, .path = 0};
    body.back.pressing = body.front.pressing;
    body.back.pressing.turn = std::numbers::pi_v<float> / 2;
    body.regions = static_cast<std::uint32_t>(page.panels.size());
    return drawing;
}

auto picture(id<MTLDevice> _Nonnull device, Extent extent) -> id<MTLTexture> _Nullable {
    MTLTextureDescriptor* const descriptor = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA16Float width:extent.width height:extent.height mipmapped:NO];
    descriptor.storageMode = MTLStorageModeShared;
    descriptor.usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite;
    return [device newTextureWithDescriptor:descriptor];
}

auto page_picture(id<MTLDevice> _Nonnull device, Extent extent) -> id<MTLTexture> _Nullable {
    const auto texel = [&](std::uint32_t at) -> std::array<_Float16, 4> {
        const auto ink = static_cast<_Float16>(((at % extent.width) / 9U + (at / extent.width) / 23U) % 3U == 0U ? 0.08F : 0.9F);
        return {ink, static_cast<_Float16>(static_cast<float>(at / extent.width) / static_cast<float>(extent.height)), ink, 1};
    };
    const auto texels = std::views::indices(static_cast<std::uint32_t>(extent.pixels())) | std::views::transform(texel) | std::ranges::to<std::vector>();
    const id<MTLTexture> made = picture(device, extent);
    [made replaceRegion:MTLRegionMake2D(0U, 0U, extent.width, extent.height) mipmapLevel:0U withBytes:texels.data() bytesPerRow:extent.width * sizeof(texels.front())];
    return made;
}

auto read(id<MTLTexture> _Nonnull drawn, Extent extent) -> std::vector<std::array<_Float16, 4>> {
    std::vector<std::array<_Float16, 4>> texels(extent.pixels());
    [drawn getBytes:texels.data() bytesPerRow:extent.width * sizeof(texels.front()) fromRegion:MTLRegionMake2D(0U, 0U, extent.width, extent.height) mipmapLevel:0U];
    return texels;
}

// --- [BENCHMARKS] ----------------------------------------------------------------------

auto opened(id<MTLDevice> _Nonnull device) -> std::expected<std::shared_ptr<Queue>, Failure> {
    const auto path = test::metal::companion_library().string();
    const scheduling_shaders shaders{.path = path.c_str(), .bytes = nullptr, .size = 0U};
    return Queue::open([device newMTL4CommandQueue], { .shaders = std::span{&shaders, 1U} });
}

auto panels(benchmark::State& state, const Look& look) -> void {
    @autoreleasepool {
        const auto page = page_of(extent_of(state), static_cast<std::uint32_t>(state.range(2)));
        const auto drawing = glazed(page, look);
        const auto measured = test::metal::default_device().transform_error(described).and_then([&](id<MTLDevice> device) {
            return opened(device).transform_error(&Failure::message).and_then([&](const std::shared_ptr<Queue>& queue) {
                const Executor executor{queue};
                const id<MTLTexture> layer = page_picture(device, page.extent);
                const id<MTLTexture> drawn = picture(device, page.extent);
                std::vector<Bound> bound(effect_layer_role_picture + 1U);
                bound[effect_layer_role_layer].resource = layer;
                bound[effect_layer_role_picture].resource = drawn;
                const Operation operation{
                    .planner = reinterpret_cast<scheduling_planner>(effect_layer_plan),
                    .record = &drawing,
                    .request = {.width = page.extent.width, .height = page.extent.height, .held = 1ULL << effect_layer_role_layer, .wanted = 1ULL << effect_layer_role_picture},
                    .resources = bound
                };
                auto submit = [&] {
                    const double before = queue->usage().seconds;
                    return executor.run(std::span{&operation, 1U}).transform_error(&Failure::message).transform([&, before] { return queue->usage().seconds - before; });
                };
                return settle(submit).and_then([&](double) { return measure_gpu(state, 1, submit); }).transform([&] {
                    state.counters["gpu_peak_bytes"] = benchmark::Counter{static_cast<double>(queue->usage().peak)};
                    const auto seen = read(drawn, page.extent);
                    record_digest(state, digest(seen));
                    const auto given = read(layer, page.extent);
                    return seen.front() == given.front() && seen != given;
                });
            });
        });
        verify(state, measured.value_or(false), measured.error_or("Panels left the page as it was, or changed it between them"));
    }
}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

auto register_benchmarks() -> void {
    record_gpu_context();
    describe("effects", {{"gpu_peak_bytes", {.budget = Budget::ceiling, .unit = Unit::bytes}}});
    constexpr std::array<Extent, 1> page{Extent{.width = 3840U, .height = 2160U}};
    constexpr std::array<std::int64_t, 2> grids{1, 4};
    const std::array looks{Look{.name = "clear", .rough = 0, .rib = 0}, Look{.name = "frosted", .rough = 0.5F, .rib = 0}, Look{.name = "block", .rough = 0, .rib = 2}};
    std::ranges::for_each(looks, [&](const Look& look) { sized(*benchmark::RegisterBenchmark("effects/layer/" + look.name, panels, look), page, Parameter{.name = "across", .values = grids}); });
}

}
