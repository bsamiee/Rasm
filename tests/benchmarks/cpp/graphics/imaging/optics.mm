#import <Metal/Metal.h>
#include <benchmark/benchmark_api.h>
#include <benchmark/state.h>

#include <algorithm>
#include <array>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <functional>
#include <memory>
#include <ranges>
#include <span>
#include <string>
#include <string_view>
#include <tuple>
#include <utility>
#include <vector>

#include "data/outcomes/traversal.hpp"
#include "metal/compute.hpp"
#include "metal/runner.hpp"
#include "surfaces.hpp"

extern "C" {
#include "graphics/imaging/camera/bloom.h"
#include "graphics/imaging/camera/vignetting.h"
#include "graphics/imaging/filters/local_tone.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/textures.h"
}

namespace bench::imaging {

namespace {

using test::metal::Commit_mode;
using test::metal::Compute_error;
using test::metal::Compute_harness;
using test::metal::Dispatch;
using test::metal::Step;

// --- [VALUES] --------------------------------------------------------------------------

constexpr std::array<std::int64_t, 2> bloom_levels{4, 8};
constexpr std::array<std::int64_t, 1> timing_bloom_levels{8};

// --- [BENCHMARKS] ----------------------------------------------------------------------

auto bloom_workload(const Compute_harness& harness, const benchmark::State& state, Commit_mode mode) -> std::expected<Gpu_workload, Compute_error> {
    const Extent extent = extent_of(state);
    const auto levels = static_cast<std::size_t>(state.range(2));
    const auto extents = std::views::indices(levels) | std::views::transform([extent](std::size_t level) { return reduced(extent, level + 1U); }) | std::ranges::to<std::vector>();
    const auto size = [&](std::size_t at) { return at == 0U ? extent : extents[at - 1U]; };
    const auto planes = [&](std::span<const Extent> sizes) {
        return data::outcomes::traverse(sizes | std::views::transform([&harness](Extent level) { return plane_of(harness, level, MTLPixelFormatRGBA16Float); }));
    };
    const auto merges = data::outcomes::traverse(std::views::indices(levels) | std::views::transform([&](std::size_t at) {
        const float decay = std::exp2(-0.25F);
        const float halo = decay * (1.0F - std::pow(decay, static_cast<float>(levels - at))) / (1.0F - decay);
        return harness.upload(std::views::single(Bloom_merge{.weight = halo / (1.0F + halo), .tint = {.x = 1.0F, .y = 1.0F, .z = 1.0F}}));
    }));
    return lift(
        [&](id<MTLBuffer> weighted,
            id<MTLBuffer> plain,
            const std::vector<id<MTLBuffer>>& merged,
            const std::vector<id<MTLTexture>>& pyramid,
            const std::vector<id<MTLTexture>>& blends,
            id<MTLTexture> target,
            id<MTLTexture> first,
            id<MTLTexture> second) {
            const auto frame = [&](id<MTLTexture> source) {
                const auto finer = [&](std::size_t at) { return at == 0U ? source : pyramid[at - 1U]; };
                const auto blended = [&](std::size_t at) { return at == 0U ? target : at == levels ? pyramid[levels - 1U] : blends[at - 1U]; };
                const auto downsample = std::views::indices(levels) | std::views::transform([&](std::size_t at) -> Step {
                    return kernel({.entry = "bloom_downsample", .pass_label = "bloom_downsample"}, extents[at], pyramid[at], {finer(at)}, {at == 0U ? weighted : plain});
                });
                const auto merge = std::views::indices(levels) | std::views::reverse | std::views::transform([&](std::size_t at) -> Step {
                    return kernel({.entry = "bloom_merge", .pass_label = "bloom_merge"}, size(at), blended(at), {finer(at), blended(at + 1U)}, {merged[at]});
                });
                return std::views::concat(downsample, merge) | std::ranges::to<std::vector>();
            };
            return Gpu_workload{.frames = {frame(first), frame(second)}, .output = target, .mode = mode};
        },
        harness.upload(std::views::single(Bloom_downsample{.weighted = 1U})),
        harness.upload(std::views::single(Bloom_downsample{.weighted = 0U})),
        merges,
        planes(extents),
        planes(std::span{extents}.first(levels - 1U)),
        plane_of(harness, extent, MTLPixelFormatRGBA32Float),
        image_of(harness, extent, 0U),
        image_of(harness, extent, 1U));
}

auto local_tone_workload(const Compute_harness& harness, const benchmark::State& state) -> std::expected<Gpu_workload, Compute_error> {
    const Extent extent = extent_of(state);
    constexpr std::uint32_t references = 16U;
    constexpr std::uint32_t base = 8U;
    constexpr NSUInteger slices = (references / 4U) + 1U;
    const auto levels = std::views::iota(2U, base + 1U) | std::views::transform([&](std::uint32_t level) { return reduced(extent, level); }) | std::ranges::to<std::vector>();
    const std::vector<float> gains(base, 0.4F);
    const Local_tone_pass pass{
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
                .brightest = 6.0F,
                .equalization = {},
                .haze = {}},
        .references = references,
        .levels = base,
        .base = base,
        .veil = 0U
    };
    const auto stored = [&](const Extent& size) { return harness.texture(size.size(), MTLPixelFormatRGBA16Float, sampled_usage | MTLTextureUsageShaderWrite, {}, {.slices = slices}); };
    return lift(
        [&](id<MTLBuffer> record, id<MTLBuffer> halvings, id<MTLBuffer> bands, std::vector<id<MTLTexture>> fields, id<MTLTexture> output, id<MTLTexture> first, id<MTLTexture> second) {
            const auto frame = [&](id<MTLTexture> source) {
                auto steps = std::vector<Step>{kernel(
                    {.entry = "imaging_tone_averages", .buffers = {{.index = 1, .buffer = halvings}}, .textures = {{.index = 2, .texture = source}}}, levels[0], fields[0], {}, {record})};
                steps.append_range(std::views::iota(1UZ, levels.size()) | std::views::transform([&](std::size_t at) {
                    auto reduction = kernel({.entry = "imaging_tone_reduced"}, levels[at], fields[at], {fields[at - 1]});
                    reduction.grid.depth = slices;
                    return reduction;
                }));
                test::metal::Dispatch toned{.entry = "imaging_tone_by_area", .buffers = {{.index = 1, .buffer = bands}}};
                toned.textures.append_range(std::views::zip_transform(
                    [](std::size_t level, id<MTLTexture> texture) { return test::metal::Texture_binding{.index = 7U + level, .texture = texture}; }, std::views::indices(fields.size()), fields));
                steps.emplace_back(kernel(std::move(toned), extent, output, {source}, {record}));
                return steps;
            };
            return Gpu_workload{.frames = {frame(first), frame(second)}, .output = output};
        },
        harness.upload(std::views::single(pass)),
        harness.upload(std::views::single(2U)),
        harness.upload(gains),
        data::outcomes::traverse(levels | std::views::transform(stored)),
        plane_of(harness, extent, MTLPixelFormatRGBA32Float),
        image_of(harness, extent, 0U),
        image_of(harness, extent, 1U));
}

auto lens_program_workload(const Compute_harness& harness, const benchmark::State& state) -> std::expected<Gpu_workload, Compute_error> {
    const Extent extent = extent_of(state);
    const Field_program coverage = field_program_of(3U);
    return lift(
        [&](id<MTLTexture> shade) {
            return stitched_of(harness,
                extent,
                std::array{
                    step("unpremultiply"),
                    step("lens_vignette",
                        Lens_vignette{
                            .color = table_handle(shade),
                            .lens = {.projection = default_projection(extent), .focus = {}, .pupil = {}, .exposure = {}},
                            .opacity = 0.35F,
                            .strength = 1.0F,
                            .highlights = 0.0F
                        },
                        {shade}),
                    Program_step{
                        .function = "shape_vignette",
                        .record = record_bytes(
                            Shape_vignette{.color = table_handle(shade), .program = coverage.layout, .opacity = 0.3F, .falloff = 12.0F, .highlights = 0.0F, .reserved = 0U}, coverage.steps),
                        .reads = {shade}
                    },
                    step("premultiply")
                },
                {.alpha = metal_pixel_alpha_premultiplied});
        },
        texel_of(harness, {0.02F, 0.02F, 0.03F, 1.0F}));
}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

auto register_optics(const std::expected<std::shared_ptr<Bench_context>, std::string>& context) -> void {
    const auto full_hd = [&](std::string_view name, auto build, Parameter parameter) {
        sized(*benchmark::RegisterBenchmark(std::string{name}, [context, build](benchmark::State& state) { workload_case(state, context, build); }), full_hd_only, parameter);
    };
    register_workload(context, "imaging/optics/bloom", std::bind_back(bloom_workload, Commit_mode::unmeasured), Parameter{.name = "levels", .values = bloom_levels});
    full_hd("imaging/optics/bloom/pass_timing", std::bind_back(bloom_workload, Commit_mode::pass_timestamps), {.name = "levels", .values = timing_bloom_levels});
    register_workload(context, "imaging/optics/local_tone", local_tone_workload);
    register_workload(context, "imaging/optics/lens_program", lens_program_workload);
}

}
