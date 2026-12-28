#import <Metal/Metal.h>
#include <benchmark/state.h>

#include <algorithm>
#include <array>
#include <bit>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <functional>
#include <memory>
#include <ranges>
#include <span>
#include <string>
#include <utility>
#include <vector>

#include "graphics/scheduling/plan.hpp"
#include "metal/compute.hpp"
#include "metal/runner.hpp"
#include "plans.hpp"
#include "surfaces.hpp"

extern "C" {
#include "graphics/imaging/analysis/measurement.h"
#include "graphics/imaging/analysis/optical_flow.h"
#include "graphics/imaging/analysis/stripes.h"
#include "graphics/imaging/analysis/structure_tensor.h"
}

namespace bench::imaging {

// --- [BENCHMARKS] ----------------------------------------------------------------------

namespace {

auto tallied(const test::metal::Compute_harness& harness, const benchmark::State& state, Content content, imaging_scope scope) -> std::expected<Gpu_workload, test::metal::Compute_error> {
    const auto extent = extent_of(state);
    const Extent plot{.width = scope.columns, .height = scope.rows};
    return lift(
        [&](id<MTLBuffer> settings, id<MTLBuffer> bins, id<MTLTexture> counts) {
            return sampled_workload(harness, extent, counts, {.alpha = scope.pixels.alpha, .content = content}, [&](id<MTLTexture> source) {
                return std::vector<test::metal::Step>{
                    test::metal::Fill{.buffer = bins},
                    test::metal::Dispatch{.entry = "imaging_scope_tally", .grid = extent.size(), .buffers = {{.buffer = settings}, {.index = 2, .buffer = bins}}, .textures = {{.texture = source}}},
                    kernel({.entry = "imaging_scope_tallies", .buffers = {{.buffer = settings}, {.index = 2, .buffer = bins}}}, plot, counts)
                };
            });
        },
        harness.upload(std::views::single(scope)),
        harness.buffer(imaging_scope_bytes(&scope)),
        plane_of(harness, plot, MTLPixelFormatRGBA32Float));
}

auto measured(const test::metal::Compute_harness& harness, const benchmark::State& state) -> std::expected<Gpu_workload, test::metal::Compute_error> {
    constexpr Extent table{.width = measured_columns, .height = 1U};
    const auto extent = extent_of(state);
    const Imaging_measured parameters{
        .measures = {.x = imaging_measure_red, .y = imaging_measure_green, .z = imaging_measure_blue, .w = imaging_measure_light},
        .alpha = metal_pixel_alpha_premultiplied,
        .light = {.rgb = rec709_luminance},
        .region = {.left = 0, .top = 0, .right = static_cast<std::int32_t>(extent.width), .bottom = static_cast<std::int32_t>(extent.height)},
        .center = {},
        .coverage = 1U
    };
    const auto groups = MTLSizeMake(measured_tiles(extent.width), measured_tiles(extent.height), 1U);
    return lift(
        [&](id<MTLBuffer> settings, id<MTLBuffer> scratch, id<MTLTexture> output) {
            return sampled_workload(harness, extent, output, {.alpha = metal_pixel_alpha_premultiplied}, [&](id<MTLTexture> source) {
                return std::vector<test::metal::Step>{
                    test::metal::Fill{.buffer = scratch},
                    kernel({.entry = "imaging_measured",
                               .buffers = {{.buffer = settings}, {.index = 2, .buffer = scratch}},
                               .threadgroup = MTLSizeMake(measured_group_side, measured_group_side, 1U),
                               .threadgroups = groups},
                        table,
                        output,
                        {source})
                };
            });
        },
        harness.upload(std::views::single(parameters)),
        harness.buffer(measured_scratch_bytes(extent.width, extent.height)),
        plane_of(harness, table, MTLPixelFormatRGBA32Float));
}

auto texture_digest(const test::metal::Compute_harness& harness, const benchmark::State& state) -> std::expected<Gpu_workload, test::metal::Compute_error> {
    const auto extent = extent_of(state);
    return harness.buffer(sizeof(std::array<std::uint32_t, 4>)).and_then([&](id<MTLBuffer> sums) {
        return sampled_workload(harness, extent, sums, {}, [&](id<MTLTexture> source) {
            return std::vector<test::metal::Step>{
                test::metal::Fill{.buffer = sums}, test::metal::Dispatch{.entry = "imaging_digest", .grid = extent.size(), .buffers = {{.buffer = sums}}, .textures = {{.texture = source}}}
            };
        });
    });
}

auto palette_labels(const test::metal::Compute_harness& harness, const benchmark::State& state) -> std::expected<Gpu_workload, test::metal::Compute_error> {
    const auto clusters = static_cast<std::uint32_t>(state.range(2));
    const imaging_palette palette{.count = clusters, .turns = 1U, .samples = 0U, .perceived = 0U, .gamut = rec709_gamut};
    return harness.upload(std::views::single(palette)).and_then([&](id<MTLBuffer> settings) {
        return ramp_of(harness, clusters, 0U).and_then([&](id<MTLTexture> means) {
            return filter_of(harness, extent_of(state), {.entry = "imaging_palette_labels", .buffers = {{.index = 0, .buffer = settings}}, .textures = {{.index = 2, .texture = means}}});
        });
    });
}

auto tile_tones(const test::metal::Compute_harness& harness, const benchmark::State& state, float low, float high) -> std::expected<Gpu_workload, test::metal::Compute_error> {
    constexpr Extent tiles{.width = 16U, .height = 16U};
    const auto extent = extent_of(state);
    const auto pixels = (1U + ((extent.width - 1U) / tiles.width)) * (1U + ((extent.height - 1U) / tiles.height));
    const auto threads = MTLSizeMake(std::min<std::uint32_t>(pixels, imaging_tile_threads), 1U, 1U);
    const Imaging_measured counted{
        .ranged = imaging_measure_light,
        .alpha = metal_pixel_alpha_premultiplied,
        .light = {.rgb = rec709_luminance},
        .region = {.left = 0, .top = 0, .right = static_cast<std::int32_t>(extent.width), .bottom = static_cast<std::int32_t>(extent.height)}
    };
    const imaging_tiles parameters{.columns = tiles.width, .rows = tiles.height, .low = low, .high = high};
    return lift(
        [&](id<MTLBuffer> settings, id<MTLBuffer> grid, id<MTLTexture> output) {
            return sampled_workload(harness, extent, output, {.alpha = metal_pixel_alpha_premultiplied}, [&](id<MTLTexture> source) {
                return kernel(
                    {.entry = "imaging_tile_tones", .buffers = {{.buffer = settings}, {.index = 1, .buffer = grid}}, .threadgroup = threads, .threadgroups = tiles.size()}, tiles, output, {source});
            });
        },
        harness.upload(std::views::single(counted)),
        harness.upload(std::views::single(parameters)),
        plane_of(harness, tiles, MTLPixelFormatRGBA32Float));
}

auto folds(std::uint32_t x, std::uint32_t y) -> Texel {
    const auto light = 0.5F + 0.2F * std::sin(0.11F * static_cast<float>(x) + 2.0F * std::sin(0.013F * static_cast<float>(y)));
    return texel_of(light, light, light);
}

auto finite(std::span<const Texel> texels) -> bool {
    return std::ranges::all_of(texels, [](const Texel& texel) static { return std::ranges::all_of(texel.lanes, [](_Float16 lane) static { return std::isfinite(float{lane}); }); });
}

auto formed(const benchmark::State&) -> Work {
    return {
        .planner = graphics::scheduling::planner_of<imaging_structure_plan>,
        .record = std::make_shared<const imaging_structure>(imaging_structure{.deviation = 2.0F, .faint = 0.01F}),
        .picture = imaging_structure_role_form,
        .given = {{.role = imaging_structure_role_picture, .texel = folds}},
        .holds = finite
    };
}

auto between(std::uint32_t halvings) {
    return [halvings](const benchmark::State&) -> Work {
        auto flow = imaging_flow_footage;
        flow.halvings = halvings;
        return {
            .planner = graphics::scheduling::planner_of<imaging_frame_between_plan>,
            .record = std::make_shared<const Imaging_frame_between>(Imaging_frame_between{.flow = flow, .forward = {}, .backward = {}, .interval = 1.0F / 24.0F, .moment = 0.4F}),
            .picture = imaging_flow_role_picture,
            .given = {{.role = imaging_flow_role_first, .texel = folds}, {.role = imaging_flow_role_second, .texel = [](std::uint32_t x, std::uint32_t y) static { return folds(x + 9U, y); }}},
            .holds = finite
        };
    };
}

auto followed(bool parted) {
    return [parted](const benchmark::State& state) -> Work {
        constexpr auto border = 64U;
        const auto side = [](std::uint32_t x) static { return x / border % 2U; };
        const auto width = extent_of(state).width;
        std::vector<Given> given{{.role = imaging_stripes_role_form, .texel = [](std::uint32_t x, std::uint32_t y) static {
                                      const auto angle = 1.2F * std::sin(0.03F * static_cast<float>(x)) + 0.8F * std::sin(0.021F * static_cast<float>(y));
                                      return texel_of(std::sin(angle) * std::sin(angle), -std::sin(angle) * std::cos(angle), std::cos(angle) * std::cos(angle));
                                  }}};
        given.resize(parted ? 2U : 1U, {.role = imaging_stripes_role_outlines, .texel = [=](std::uint32_t x, std::uint32_t) {
                                            const bool leaves = side(x) != side(std::min(x + 1U, width - 1U)) || (x > 0U && side(x) != side(x - 1U));
                                            return texel_of(leaves && side(x) == 1U ? 1.0F : 0.0F, leaves && side(x) == 0U ? 1.0F : 0.0F, 0.0F);
                                        }});
        return {
            .planner = graphics::scheduling::planner_of<imaging_stripes_plan>,
            .record = std::make_shared<const imaging_stripe_field>(imaging_stripe_field{
                .rows =
                    {.spacing = 4.0F,
                        .pitch = 1.0F,
                        .stagger = 0.5F,
                        .angle = 0.0F,
                        .hand = 0.4F,
                        .following = 1.0F,
                        .crowding = {0.0F, 0.0F},
                        .middle = 0.5F,
                        .reach = 4.0F,
                        .tone = {0.0F, 0.0F, 0.0F, 0.0F},
                        .ground = 0.5F,
                        .slack = 0.0F,
                        .interval = 0.0F,
                        .level = 0U},
                .motion = {}
            }),
            .picture = imaging_stripes_role_stripes,
            .given = std::move(given),
            .holds = finite
        };
    };
}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

auto register_analysis(const std::expected<std::shared_ptr<Bench_context>, std::string>& context) -> void {
    static constexpr std::array<std::int64_t, 2> cluster_counts{8, 32};
    static constexpr Imaging_measured colors{
        .measures = {.x = imaging_measure_red, .y = imaging_measure_green, .z = imaging_measure_blue, .w = imaging_measure_light},
        .alpha = metal_pixel_alpha_straight,
        .light = {.rgb = rec709_luminance}
    };
    static constexpr imaging_scope histogram{
        .kind = imaging_scope_kind_histogram,
        .columns = 256U,
        .rows = 1U,
        .planes = 4U,
        .levels = {.stops = 1U, .start = 1.0F, .bins = 32.0F, .toe = 1.0F},
        .to_plane = {},
        .seed = 0U,
        .pixels = colors
    };
    static constexpr imaging_scope waveform{
        .kind = imaging_scope_kind_waveform,
        .columns = 512U,
        .rows = 256U,
        .planes = 4U,
        .levels = {.stops = 0U, .start = 0.0F, .bins = 256.0F, .toe = 0.0F},
        .to_plane = {},
        .seed = 0U,
        .pixels = colors
    };
    register_workload(context, "imaging/analysis/histogram/natural", std::bind_back(tallied, Content::natural, histogram));
    register_workload(context, "imaging/analysis/histogram/flat", std::bind_back(tallied, Content::flat, histogram));
    register_workload(context, "imaging/analysis/waveform/natural", std::bind_back(tallied, Content::natural, waveform));
    register_workload(context, "imaging/analysis/waveform/flat", std::bind_back(tallied, Content::flat, waveform));
    register_workload(context, "imaging/analysis/measured", measured);
    register_workload(context, "imaging/analysis/texture_digest", texture_digest);
    register_workload(context, "imaging/analysis/palette_labels", palette_labels, Parameter{.name = "clusters", .values = cluster_counts});
    register_workload(context, "imaging/analysis/tile_tones/exact", std::bind_back(tile_tones, 0.0F, 1.0F));
    register_workload(context, "imaging/analysis/tile_tones/quantile", std::bind_back(tile_tones, 0.05F, 0.95F));
    sized(register_plan("imaging/analysis/structure", formed), resolutions);
    sized(register_plan("imaging/analysis/frame_between", between(0U)), resolutions);
    sized(register_plan("imaging/analysis/frame_between/half", between(1U)), resolutions);
    sized(register_plan("imaging/analysis/stripes", followed(false)), resolutions);
    sized(register_plan("imaging/analysis/stripes/parted", followed(true)), resolutions);
}

}
