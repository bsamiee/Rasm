#import <Metal/Metal.h>
#include <benchmark/benchmark_api.h>
#include <benchmark/state.h>

#include <algorithm>
#include <array>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <memory>
#include <ranges>
#include <string>
#include <vector>

#include "metal/compute.hpp"
#include "metal/runner.hpp"
#include "surfaces.hpp"

extern "C" {
#include "graphics/imaging/camera/flares.h"
#include "graphics/imaging/camera/glare.h"
#include "graphics/imaging/camera/lens.h"
#include "graphics/imaging/camera/sensors.h"
#include "graphics/imaging/filters/downsampling.h"
}

namespace bench::imaging {

namespace {

using test::metal::Compute_error;
using test::metal::Compute_harness;
using test::metal::Step;

// --- [VALUES] --------------------------------------------------------------------------

constexpr std::array<std::int64_t, 2> glare_halvings{4, 8};
constexpr std::array<std::int64_t, 2> flare_copies{4, 32};
constexpr std::array<std::int64_t, 3> sensor_filters{imaging_sensor_filter_bayer, imaging_sensor_filter_x_trans, imaging_sensor_filter_layered};

// --- [FIXTURES] ------------------------------------------------------------------------

auto lamp_of(Extent extent) -> imaging_lamp {
    return {
        .anchor =
            {.camera = {.view_to_world = {.rows = {{1.0F, 0.0F, 0.0F, 0.0F}, {0.0F, 1.0F, 0.0F, 0.0F}, {0.0F, 0.0F, 1.0F, 0.0F}, {0.0F, 0.0F, 0.0F, 1.0F}}}, .lens = default_projection(extent)},
                .target = {1.2F, 0.4F, -5.0F, 1.0F},
                .position = {},
                .projected = 1U},
        .light = {40.0F, 36.0F, 30.0F},
        .radius = 0.01F,
        .measured = 0.0F
    };
}

auto flare_of(Extent extent, std::uint32_t elements) -> imaging_flare {
    return {
        .lens =
            {.projection = default_projection(extent),
                .focus = lens_focus_double_gauss,
                .pupil = {.iris = {.blades = 7, .rotation = 0.2F, .roundness = 0.3F, .obstruction = 0.0F, .squeeze = 1.0F, .circumradius = 1.0F}, .axial_color = 0.08F, .barrel = 0.35F},
                .exposure = {}},
        .dust = imaging_flare_dust,
        .reflected = 1.0F,
        .elements = elements
    };
}

// --- [BENCHMARKS] ----------------------------------------------------------------------

auto glare_workload(const Compute_harness& harness, const benchmark::State& state) -> std::expected<Gpu_workload, Compute_error> {
    const Extent extent = extent_of(state);
    const auto levels = static_cast<std::size_t>(state.range(2));
    const auto sizes = std::views::indices(levels) | std::views::transform([extent](std::size_t level) { return reduced(extent, level + 1U); }) | std::ranges::to<std::vector>();
    const auto size = [&](std::size_t level) { return level == 0U ? extent : sizes[level - 1U]; };
    const auto planes = [&](std::size_t first, std::size_t count) {
        return test::metal::collected(std::views::indices(count) | std::views::transform([&, first](std::size_t level) { return plane_of(harness, size(first + level), MTLPixelFormatRGBA16Float); }));
    };
    const packed_float3 share{.x = 0.12F, .y = 0.1F, .z = 0.08F};
    const packed_float3 reach{.x = 0.5F, .y = 0.5F, .z = 0.5F};
    const imaging_glare glare{
        .spread = imaging_glare_halo(share, reach, 0.001F, 0.25F, static_cast<float>(extent.height)),
        .air = {.extinction = {}, .distance = 1.0F, .asymmetry = 0.9F, .scale = 1.0F},
        .threshold = 0.0F,
        .knee = 0.0F,
        .tint = {.x = 1.0F, .y = 1.0F, .z = 1.0F},
        .dirt = 0.0F,
        .opacity = 0.0F,
        .occlusion = 0.0F,
        .restraint = 0U,
        .source = shading_color_encoding{},
        .destination = shading_color_encoding{}
    };
    const auto steps = test::metal::collected(std::views::indices(levels) | std::views::transform([&](std::size_t level) {
        return harness.upload(std::views::single(imaging_glare_level{.texel = std::exp2(static_cast<float>(level)), .widest = level + 1U == levels ? 1U : 0U}));
    }));
    return lift(
        [&](id<MTLBuffer> record,
            id<MTLBuffer> halving,
            const std::vector<id<MTLBuffer>>& level,
            const std::vector<id<MTLTexture>>& smaller,
            const std::vector<id<MTLTexture>>& sums,
            id<MTLTexture> source,
            id<MTLTexture> output) {
            const auto frame = [&](id<MTLTexture> picture) {
                const auto finer = [&](std::size_t at) { return at == 0U ? source : smaller[at - 1U]; };
                const auto halved = std::views::indices(levels)
                                    | std::views::transform([&](std::size_t at) -> Step { return kernel({.entry = "imaging_downsample"}, size(at + 1U), smaller[at], {finer(at)}, {halving}); });
                const auto gathered = std::views::indices(levels) | std::views::reverse | std::views::transform([&](std::size_t at) -> Step {
                    return kernel({.entry = "imaging_glare_gather"}, size(at), sums[at], {finer(at), at + 1U == levels ? smaller[at] : sums[at + 1U]}, {record, level[at]});
                });
                return std::views::concat(std::views::single(Step{kernel({.entry = "imaging_glare_source"}, extent, source, {picture}, {record})}),
                           halved,
                           gathered,
                           std::views::single(Step{kernel({.entry = "imaging_glare_join"}, extent, output, {picture, sums.front(), source}, {record})}))
                       | std::ranges::to<std::vector>();
            };
            return sampled_workload(harness, extent, output, {.alpha = metal_pixel_alpha_premultiplied}, frame);
        },
        harness.upload(std::views::single(glare)),
        harness.upload(std::views::single(Imaging_downsample{.restraint = 0.0F})),
        steps,
        planes(1U, levels),
        planes(0U, levels),
        plane_of(harness, extent, MTLPixelFormatRGBA16Float),
        plane_of(harness, extent, MTLPixelFormatRGBA32Float));
}

auto flare_workload(const Compute_harness& harness, const benchmark::State& state) -> std::expected<Gpu_workload, Compute_error> {
    const Extent extent = extent_of(state);
    auto elements = std::to_array(imaging_flare_classic);
    elements.back().copies = static_cast<std::uint32_t>(state.range(2));
    return lift(
        [&](id<MTLBuffer> flare, id<MTLBuffer> lamp, id<MTLBuffer> place, id<MTLBuffer> placed, id<MTLBuffer> colors, id<MTLTexture> depth, id<MTLTexture> shown, id<MTLTexture> output) {
            const auto frame = [&](id<MTLTexture> scene) -> std::vector<Step> {
                return {
                    kernel({.entry = "imaging_lamp_measure"}, {.width = 1U, .height = 1U}, shown, {scene, depth}, {lamp}),
                    kernel({.entry = "imaging_flare_draw"}, extent, output, {shown}, {flare, lamp, place, placed, colors})
                };
            };
            return sampled_workload(harness, extent, output, {.alpha = metal_pixel_alpha_premultiplied}, frame);
        },
        harness.upload(std::views::single(flare_of(extent, static_cast<std::uint32_t>(elements.size())))),
        harness.upload(std::views::single(lamp_of(extent))),
        harness.upload(std::views::single(0U)),
        harness.upload(elements),
        harness.upload(std::to_array(imaging_flare_classic_colors)),
        image_of(harness, extent, 0U, Content::depth),
        plane_of(harness, {.width = 1U, .height = 1U}, MTLPixelFormatRGBA32Float),
        plane_of(harness, extent, MTLPixelFormatRGBA32Float));
}

auto reflections_workload(const Compute_harness& harness, const benchmark::State& state) -> std::expected<Gpu_workload, Compute_error> {
    const Extent extent = extent_of(state);
    const auto rows = lens_double_gauss.count * (lens_double_gauss.count - 1U) / 2U;
    return lift(
        [&](id<MTLBuffer> flare,
            id<MTLBuffer> lamp,
            id<MTLBuffer> place,
            id<MTLBuffer> placed,
            id<MTLBuffer> colors,
            id<MTLBuffer> glass,
            id<MTLTexture> depth,
            id<MTLTexture> shown,
            id<MTLTexture> table,
            id<MTLTexture> output) {
            const auto frame = [&](id<MTLTexture> scene) -> std::vector<Step> {
                return {
                    kernel({.entry = "imaging_lens_reflections"}, {.width = 1U, .height = rows}, table, {}, {glass}),
                    kernel({.entry = "imaging_lamp_measure"}, {.width = 1U, .height = 1U}, shown, {scene, depth}, {lamp}),
                    kernel({.entry = "imaging_flare_draw"}, extent, output, {shown, table}, {flare, lamp, place, placed, colors})
                };
            };
            return sampled_workload(harness, extent, output, {.alpha = metal_pixel_alpha_premultiplied}, frame);
        },
        harness.upload(std::views::single(flare_of(extent, 0U))),
        harness.upload(std::views::single(lamp_of(extent))),
        harness.upload(std::views::single(0U)),
        harness.upload(std::to_array(imaging_flare_classic)),
        harness.upload(std::to_array(imaging_flare_classic_colors)),
        harness.upload(std::views::single(lens_double_gauss)),
        image_of(harness, extent, 0U, Content::depth),
        plane_of(harness, {.width = 1U, .height = 1U}, MTLPixelFormatRGBA32Float),
        plane_of(harness, {.width = imaging_reflection_columns, .height = rows}, MTLPixelFormatRGBA32Float),
        plane_of(harness, extent, MTLPixelFormatRGBA32Float));
}

auto shafts_workload(const Compute_harness& harness, const benchmark::State& state) -> std::expected<Gpu_workload, Compute_error> {
    const Extent extent = extent_of(state);
    const imaging_shafts shafts{.lamp = lamp_of(extent), .reach = 0.65F, .density = 1.0F, .falloff = 1.0F, .jitter = 0.5F, .samples = 32U, .shade = 0.2F, .seed = default_seed(0U)};
    return lift(
        [&](id<MTLBuffer> record, id<MTLTexture> depth, id<MTLTexture> behind, id<MTLTexture> output) {
            const auto frame = [&](id<MTLTexture> light) -> std::vector<Step> {
                return {kernel({.entry = "imaging_shafts_select"}, extent, behind, {light, depth}, {record}), kernel({.entry = "imaging_shafts_gather"}, extent, output, {behind}, {record})};
            };
            return sampled_workload(harness, extent, output, {.alpha = metal_pixel_alpha_premultiplied}, frame);
        },
        harness.upload(std::views::single(shafts)),
        image_of(harness, extent, 0U, Content::depth),
        plane_of(harness, extent, MTLPixelFormatRGBA16Float),
        plane_of(harness, extent, MTLPixelFormatRGBA32Float));
}

auto sensor_workload(const Compute_harness& harness, const benchmark::State& state) -> std::expected<Gpu_workload, Compute_error> {
    const Extent extent = extent_of(state);
    auto sensor = imaging_sensor_full_frame;
    sensor.filter = static_cast<imaging_sensor_filter>(state.range(2));
    const auto held = sensor.filter == imaging_sensor_filter_layered ? MTLPixelFormatRGBA32Float : MTLPixelFormatR32Float;
    const imaging_sensor_capture capture{
        .sensor = sensor,
        .flicker = {.depth = {.x = 0.6F, .y = 0.5F, .z = 0.8F}, .frequency = 100.0F, .duty = 0.0F, .start = 0.0F},
        .development = imaging_sensor_development_camera,
        .exposure = {.shutter = {.seconds = 0.004F, .opening = 0.0F, .closing = 0.0F, .phase = 0.0F, .readout = {}}, .sensitivity = 6400.0F, .transmission = 1.0F},
        .height = 0.024F,
        .bias = 0.0F,
        .temperature = 303.0F,
        .rows = static_cast<std::uint32_t>(extent.height),
        .seed = default_seed(0U),
        .origin = {},
        .working = rec709_gamut
    };
    return lift(
        [&](id<MTLBuffer> record, id<MTLTexture> raw, id<MTLTexture> output) {
            const auto frame = [&](id<MTLTexture> scene) -> std::vector<Step> {
                return {kernel({.entry = "imaging_sensor_expose"}, extent, raw, {scene}, {record}), kernel({.entry = "imaging_sensor_develop"}, extent, output, {raw, scene}, {record})};
            };
            return sampled_workload(harness, extent, output, {.alpha = metal_pixel_alpha_premultiplied}, frame);
        },
        harness.upload(std::views::single(capture)),
        plane_of(harness, extent, held),
        plane_of(harness, extent, MTLPixelFormatRGBA32Float));
}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

auto register_camera(const std::expected<std::shared_ptr<Bench_context>, std::string>& context) -> void {
    register_workload(context, "imaging/camera/glare", glare_workload, Parameter{.name = "halvings", .values = glare_halvings});
    register_workload(context, "imaging/camera/flare", flare_workload, Parameter{.name = "copies", .values = flare_copies});
    register_workload(context, "imaging/camera/reflections", reflections_workload);
    register_workload(context, "imaging/camera/shafts", shafts_workload);
    register_workload(context, "imaging/camera/sensor", sensor_workload, Parameter{.name = "filter", .values = sensor_filters});
}

}
