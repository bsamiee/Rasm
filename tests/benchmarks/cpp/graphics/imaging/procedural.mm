#import <Metal/Metal.h>
#include <benchmark/benchmark_api.h>
#include <benchmark/state.h>

#include <algorithm>
#include <array>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <format>
#include <memory>
#include <numbers>
#include <ranges>
#include <span>
#include <string>
#include <string_view>
#include <vector>

#include "graphics/shading/parameter.h"
#include "metal/compute.hpp"
#include "metal/runner.hpp"
#include "surfaces.hpp"

extern "C" {
#include "graphics/imaging/analysis/measurement.h"
#include "graphics/imaging/patterns/density.h"
#include "graphics/imaging/patterns/ramps.h"
#include "graphics/imaging/patterns/shapes.h"
#include "graphics/shading/fields/noise.h"
#include "graphics/shading/fields/shapes.h"
#include "graphics/shading/primitives.h"
}

namespace bench::imaging {

namespace {

using test::metal::Compute_error;
using test::metal::Compute_harness;
using test::metal::Step;

// --- [VALUES] --------------------------------------------------------------------------

constexpr std::array<std::int64_t, 2> octave_counts{1, 4};
constexpr std::array<std::int64_t, 2> program_shapes{4, 16};
constexpr Extent ramp_bin_extent{.width = 64U, .height = 64U};
constexpr Extent ramp_block_extent{.width = 8U, .height = 8U};

// --- [TYPES] ---------------------------------------------------------------------------

struct Noise_row {
    std::string_view name;
    metal_noise_basis_code basis;
    bool octaves;
};

// --- [BENCHMARKS] ----------------------------------------------------------------------

auto focus_workload(const Compute_harness& harness, const benchmark::State& state) -> std::expected<Gpu_workload, Compute_error> {
    const Extent extent = extent_of(state);
    const Field_program program = field_program_of(static_cast<std::uint32_t>(state.range(2)));
    const auto record = [&program](float feather, float cap) { return record_bytes(metal_focus_parameters{.program = program.layout, .feather = feather, .power = 2, .cap = cap}, program.steps); };
    const std::array records{record(64.0F, 32.0F), record(96.0F, 40.0F)};
    const auto upload = [&harness](std::span<const std::byte> bytes) { return harness.upload(bytes.subspan(sizeof(metal_step_header))); };
    return generator_of(harness, extent, {.entry = "focus"}, upload(records[0]), upload(records[1]));
}

auto noise_workload(const Compute_harness& harness, const benchmark::State& state, const Noise_row& row) -> std::expected<Gpu_workload, Compute_error> {
    const Extent extent = extent_of(state);
    const auto octaves = row.octaves ? static_cast<std::size_t>(state.range(2)) : 1U;
    const auto source = [&] {
        auto settings = default_noise(row.basis);
        settings.octaves.detail = static_cast<float>(octaves);
        return settings;
    }();
    const auto settings = [&](std::uint32_t frame) {
        return metal_noise_parameters{
            .source = source,
            .frame = {.rows = {{1.0F / 128.0F, 0.0F}, {0.0F, 1.0F / 128.0F}, {0.75F * static_cast<float>(frame), -0.5F * static_cast<float>(frame)}}},
            .seed = default_seed(frame),
            .fourth_coordinate = 0.0F
        };
    };
    return generator_of(harness, extent, {.entry = "noise"}, harness.upload(std::views::single(settings(0U))), harness.upload(std::views::single(settings(1U))));
}

auto ramp_gradient_workload(const Compute_harness& harness, const benchmark::State& state) -> std::expected<Gpu_workload, Compute_error> {
    const Extent extent = extent_of(state);
    const Ramp_gradient gradient{
        .frame = {.rows = {{1.0F / static_cast<float>(extent.width), 0.0F}, {0.0F, 1.0F / static_cast<float>(extent.height)}, {-0.5F, -0.5F}}},
        .extent = {1.0F, 1.0F},
        .kind = gradient_kind_code_radial
    };
    return lift(
        [&](auto opening, auto closing, auto exclusive, auto inclusive, auto record, auto colors, auto bins, auto within, auto totals, auto groups, auto output) {
            const auto scan = [](id<MTLTexture> source, id<MTLTexture> target, id<MTLBuffer> inclusion, Extent span) {
                return kernel({.entry = "imaging_running_sum", .simd_rows = true}, Extent{.width = 1U, .height = span.height}, target, {source}, {inclusion});
            };
            const auto frame = [&](id<MTLBuffer> binning) -> std::vector<Step> {
                return {
                    kernel({.entry = "ramp_bins"}, ramp_bin_extent, bins, {colors}, {binning}),
                    scan(bins, within, exclusive, ramp_bin_extent),
                    kernel({.entry = "ramp_totals"}, ramp_block_extent, totals, {bins, within}),
                    scan(totals, groups, inclusive, ramp_block_extent),
                    kernel({.entry = "ramp_gradient"}, extent, output, {bins, within, totals, groups}, {record})
                };
            };
            return workload_of(output, std::array{opening, closing}, frame);
        },
        harness.upload(std::views::single(Ramp_bins{.profile = metal_wave_profile_code_saw, .offset = 0.0F, .duty = 0.5F})),
        harness.upload(std::views::single(Ramp_bins{.profile = metal_wave_profile_code_saw, .offset = 0.25F, .duty = 0.5F})),
        harness.upload(std::views::single(imaging_running_sum{.upright = 0U, .exclusive = 1U, .whole = 0U})),
        harness.upload(std::views::single(imaging_running_sum{.upright = 0U, .exclusive = 0U, .whole = 0U})),
        harness.upload(std::views::single(gradient)),
        ramp_of(harness, 32U, 0U),
        plane_of(harness, ramp_bin_extent, MTLPixelFormatRGBA32Float),
        plane_of(harness, ramp_bin_extent, MTLPixelFormatRGBA32Float),
        plane_of(harness, ramp_block_extent, MTLPixelFormatRGBA32Float),
        plane_of(harness, ramp_block_extent, MTLPixelFormatRGBA32Float),
        plane_of(harness, extent, MTLPixelFormatRGBA32Float));
}

auto bolt_workload(const Compute_harness& harness, const benchmark::State& state) -> std::expected<Gpu_workload, Compute_error> {
    const Extent extent = extent_of(state);
    constexpr Extent paths_extent{.width = (1U << bolt_limit_levels) + 1U, .height = 8U};
    const metal_packed_float3x2 centered_frame{.rows = {{2.0F / static_cast<float>(extent.width), 0.0F}, {0.0F, 2.0F / static_cast<float>(extent.height)}, {-1.0F, -1.0F}}};
    constexpr float reach = 0.35F;
    const auto path = [](float clock) {
        return Bolt_path{
            .length = 0.8F,
            .thickness = 0.015F,
            .displacement = 0.25F,
            .reach = reach,
            .spread = 0.65F,
            .taper = 0.7F,
            .clock = clock,
            .depth = 2,
            .seed = default_seed(0U),
            .roughness = 0.0F,
            .chance = 1.0F
        };
    };
    const Shape_layer paint{
        .frame = centered_frame,
        .gate = default_noise(),
        .seed = default_seed(0U),
        .band = 0.01F,
        .outline_offset = 0.004F,
        .outline_width = 0.012F,
        .roughness = 0.008F,
        .inverted = 0U,
        .roughness_frequency = 1.0F
    };
    return lift(
        [&](auto opening, auto closing, auto field, auto shape, auto colors, auto paths, auto distances, auto output) {
            const auto frame = [&](id<MTLBuffer> walk) -> std::vector<Step> {
                return {
                    kernel({.entry = "bolt_path"}, paths_extent, paths, {}, {walk}),
                    kernel({.entry = "bolt_field"}, extent, distances, {paths}, {field}),
                    kernel({.entry = "shape_layer"}, extent, output, {distances, colors}, {shape})
                };
            };
            return workload_of(output, std::array{opening, closing}, frame);
        },
        harness.upload(std::views::single(path(0.5F))),
        harness.upload(std::views::single(path(1.5F))),
        harness.upload(std::views::single(Bolt_field{.frame = centered_frame, .reach = reach, .gain = 1.0F})),
        harness.upload(std::views::single(paint)),
        ramp_of(harness, 2U, 0U),
        plane_of(harness, paths_extent, MTLPixelFormatRGBA32Float),
        plane_of(harness, extent, MTLPixelFormatRGBA32Float),
        plane_of(harness, extent, MTLPixelFormatRGBA32Float));
}

auto density_workload(const Compute_harness& harness, const benchmark::State& state) -> std::expected<Gpu_workload, Compute_error> {
    const Extent extent = extent_of(state);
    return ramp_of(harness, 32U, 0U).and_then([&](id<MTLTexture> colors) {
        const auto layer = [&](std::uint32_t frame) {
            return imaging_density_picture{
                .paint = {.colors = table_handle(colors), .extinction = {.x = 1.4F, .y = 1.4F, .z = 1.4F}, .absorbed = 1.0F},
                .cover = {.coverage = {}, .value = 1.0F, .least = 1.0F},
                .matter =
                    {.noise = default_noise(),
                        .bend = default_noise(),
                        .seed = default_seed(frame),
                        .bend_reach = 0.25F,
                        .vortex_radius = 0.9F,
                        .vortex_twist = 1.2F,
                        .vortex_tunnel = 0.4F,
                        .vortex_turns = 0.2F + (0.5F * static_cast<float>(frame)),
                        .vortex_arms = 3U,
                        .envelope = {.x = 1.0F, .y = 1.0F, .z = 0.0F},
                        .contrast = 1.0F},
                .frame = {.rows = {{2.0F / static_cast<float>(extent.width), 0.0F}, {0.0F, 2.0F / static_cast<float>(extent.height)}, {-1.0F, -1.0F}}},
                .within = identity_frame()
            };
        };
        return generator_of(
            harness, extent, {.entry = "imaging_density", .indirect_resources = {colors}}, harness.upload(std::views::single(layer(0U))), harness.upload(std::views::single(layer(1U))));
    });
}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

auto register_procedural(const std::expected<std::shared_ptr<Bench_context>, std::string>& context) -> void {
    constexpr std::array noise_rows{
        Noise_row{.name = "perlin", .basis = metal_noise_basis_code_perlin, .octaves = true},
        Noise_row{.name = "voronoi", .basis = metal_noise_basis_code_voronoi, .octaves = true},
        Noise_row{.name = "gabor", .basis = metal_noise_basis_code_gabor, .octaves = false}
    };
    register_workload(context, "imaging/procedural/focus", focus_workload, Parameter{.name = "shapes", .values = program_shapes});
    std::ranges::for_each(noise_rows, [&](const Noise_row& row) {
        const auto name = std::format("imaging/procedural/noise/{}", row.name);
        const auto build = std::bind_back(noise_workload, row);
        row.octaves ? register_workload(context, name, build, Parameter{.name = "octaves", .values = octave_counts}) : register_workload(context, name, build);
    });
    register_workload(context, "imaging/procedural/ramp_gradient", ramp_gradient_workload);
    register_workload(context, "imaging/procedural/bolt", bolt_workload);
    register_workload(context, "imaging/patterns/density", density_workload);
}

}
