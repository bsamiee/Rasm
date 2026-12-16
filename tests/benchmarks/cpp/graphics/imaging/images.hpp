#pragma once

#if !__has_feature(objc_arc)
#error "Imaging benchmarks compile with -fobjc-arc"
#endif

#include <benchmark/benchmark_api.h>
#include <benchmark/state.h>
#include <benchmark/statistics.h>

#include <algorithm>
#include <array>
#include <bit>
#include <chrono>
#include <concepts>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <functional>
#include <initializer_list>
#include <memory>
#include <optional>
#include <ranges>
#include <span>
#include <string>
#include <string_view>
#include <tuple>
#include <type_traits>
#include <utility>
#include <variant>
#include <vector>

#include "bench/oracle.hpp"
#include "metal/compute.hpp"
#include "metal/gpu_case.hpp"
#include "metal/pipeline_metrics.hpp"
#include "metal/workload.hpp"

extern "C" {
#include "graphics/imaging/analysis/sorting.h"
#include "graphics/imaging/color/grading.h"
#include "graphics/imaging/optics/convolution.h"
#include "graphics/shading/fields.h"
#include "graphics/shading/noise.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/projections.h"
#include "graphics/shading/sampling.h"
}

namespace bench::imaging {

// --- [TYPES] ---------------------------------------------------------------------------

enum class Content : std::uint8_t { natural, flat, depth, normals, identities, luma_ramp };

// --- [CONSTANTS] -----------------------------------------------------------------------

inline constexpr std::uint32_t imaging_seed = 0x1A6E'2026U;
inline constexpr MTLTextureUsage sampled_usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite;
inline constexpr MTLTextureUsage render_usage = MTLTextureUsageShaderRead | MTLTextureUsageRenderTarget;
inline constexpr MTLSize tile_group{.width = 32U, .height = 8U, .depth = 1U};
inline constexpr std::size_t texel_bytes = 4U * sizeof(float);
inline constexpr std::size_t half_texel_bytes = 4U * sizeof(_Float16);
inline constexpr packed_float3 rec709_luminance{.x = 0.2126F, .y = 0.7152F, .z = 0.0722F};
inline constexpr std::array<std::int64_t, 2> full_hd{1920, 1080};

// --- [MODELS] --------------------------------------------------------------------------

struct Field_program {
    metal_field_program_parameters layout;
    std::vector<std::byte> steps;
};

struct Program_step {
    std::string function;
    std::vector<std::byte> record;
    std::vector<id<MTLAllocation>> reads{};
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto image_of(const test::metal::Compute_harness& harness, Extent extent, std::uint32_t frame, Content content = Content::natural) -> std::expected<id<MTLTexture>, test::metal::Compute_error>;

auto r32_plane_of(const test::metal::Compute_harness& harness, Extent extent, std::uint32_t frame, float scale = 1.0F) -> std::expected<id<MTLTexture>, test::metal::Compute_error>;

auto plane_of(const test::metal::Compute_harness& harness, Extent extent, MTLPixelFormat format, MTLTextureUsage usage = sampled_usage) -> std::expected<id<MTLTexture>, test::metal::Compute_error>;

auto ramp_of(const test::metal::Compute_harness& harness, std::uint32_t count, std::uint32_t frame) -> std::expected<id<MTLTexture>, test::metal::Compute_error>;

auto texels_of(const test::metal::Compute_harness& harness, MTLSize size, std::span<const std::array<float, 4>> values) -> std::expected<id<MTLTexture>, test::metal::Compute_error>;

auto texel_of(const test::metal::Compute_harness& harness, std::array<float, 4> value) -> std::expected<id<MTLTexture>, test::metal::Compute_error>;

auto quadrature_rule_of(const test::metal::Compute_harness& harness) -> std::expected<id<MTLTexture>, test::metal::Compute_error>;

auto kernel(test::metal::Dispatch shape, Extent grid, id<MTLTexture> into, std::initializer_list<id<MTLTexture>> reading = {}, std::initializer_list<id<MTLBuffer>> buffers = {}) -> test::metal::Dispatch;

auto generator_of(const test::metal::Compute_harness& harness,
    Extent extent,
    test::metal::Dispatch shape,
    std::expected<id<MTLBuffer>, test::metal::Compute_error> first,
    std::expected<id<MTLBuffer>, test::metal::Compute_error> second,
    std::size_t passes = 1U) -> std::expected<Gpu_workload, test::metal::Compute_error>;

auto filter_of(const test::metal::Compute_harness& harness, Extent extent, test::metal::Dispatch shape, Content content = Content::natural) -> std::expected<Gpu_workload, test::metal::Compute_error>;

auto stitched_of(const test::metal::Compute_harness& harness, Extent extent, std::span<const Program_step> steps, Content content = Content::natural)
    -> std::expected<Gpu_workload, test::metal::Compute_error>;

auto filter_case(benchmark::State& state, const std::expected<std::shared_ptr<Bench_context>, std::string>& context, std::string entry, Content content) -> void;

auto table_handle(id<MTLTexture> _Nonnull texture) noexcept -> metal_table_texture;

inline auto empty_record_bytes(std::span<const std::byte> trailing = {}) -> std::vector<std::byte> {
    const auto header = std::bit_cast<std::array<std::byte, sizeof(metal_step_header)>>(
        metal_step_header{.stride = static_cast<std::uint32_t>(sizeof(metal_step_header) + trailing.size()), .reserved = {0U, 0U, 0U}});
    return std::array<std::span<const std::byte>, 2>{header, trailing} | std::views::join | std::ranges::to<std::vector>();
}

template <typename Payload>
    requires std::is_trivially_copyable_v<Payload>
auto record_bytes(const Payload& payload, std::span<const std::byte> trailing = {}) -> std::vector<std::byte> {
    constexpr std::array<std::byte, (sizeof(metal_step_header) - (sizeof(Payload) % sizeof(metal_step_header))) % sizeof(metal_step_header)> padding{};
    const auto body = std::bit_cast<std::array<std::byte, sizeof(Payload)>>(payload);
    return empty_record_bytes(std::array<std::span<const std::byte>, 3>{body, padding, trailing} | std::views::join | std::ranges::to<std::vector>());
}

inline auto concat_records(std::span<const std::vector<std::byte>> records) -> std::vector<std::byte> { return records | std::views::join | std::ranges::to<std::vector>(); }

inline auto step(std::string function, std::vector<id<MTLAllocation>> reads = {}) -> Program_step {
    return {.function = std::move(function), .record = empty_record_bytes(), .reads = std::move(reads)};
}

template <typename Payload>
    requires std::is_trivially_copyable_v<Payload>
auto step(std::string function, const Payload& payload, std::vector<id<MTLAllocation>> reads = {}) -> Program_step {
    return {.function = std::move(function), .record = record_bytes(payload), .reads = std::move(reads)};
}

constexpr auto reduced(Extent extent, std::size_t level) noexcept -> Extent {
    const auto dimension = [level](std::uint32_t length) { return static_cast<std::size_t>(std::bit_width(length - 1U)) <= level ? 1U : 1U + ((length - 1U) >> level); };
    return {.width = dimension(extent.width), .height = dimension(extent.height)};
}

constexpr auto identity_frame() noexcept -> metal_packed_float3x2 { return {.rows = {{1.0F, 0.0F}, {0.0F, 1.0F}, {0.0F, 0.0F}}}; }

constexpr auto identity_mat4() noexcept -> metal_packed_float4x4 { return {.rows = {{1.0F, 0.0F, 0.0F, 0.0F}, {0.0F, 1.0F, 0.0F, 0.0F}, {0.0F, 0.0F, 1.0F, 0.0F}, {0.0F, 0.0F, 0.0F, 1.0F}}}; }

constexpr auto default_seed(std::uint32_t frame) noexcept -> metal_seed_parameters {
    return {.seed = static_cast<std::int32_t>(imaging_seed ^ (frame * 0x9E37U)), .period = 1024U, .stream = frame + 1U};
}

constexpr auto default_projection(
    Extent extent, metal_projection_code kind = metal_projection_code_rectilinear, std::optional<metal_lens_distortion_parameters> distortion = {}) noexcept
    -> metal_projection_parameters {
    return metal_projection_parameters{
        .kind = kind,
        .upright = 1U,
        .width = extent.width,
        .height = extent.height,
        .across = metal_wrap_mode_code_clamp,
        .down = metal_wrap_mode_code_clamp,
        .center = {0.0F, 0.0F},
        .size = {2.0F, 2.0F},
        .has_distortion = distortion.has_value() ? 1U : 0U,
        .distortion = distortion.value_or(metal_lens_distortion_parameters{.k1 = -0.08F, .k2 = 0.02F, .p1 = 0.0F, .p2 = 0.0F, .k3 = 0.0F, .fold = 2.0F}),
        .sweep = 2.2F,
        .focal_ratio = 0.5F,
        .panini = {1.2F, 0.0F},
        .alpha = 0.5F
    };
}

constexpr auto default_camera(Extent extent) noexcept -> metal_camera_parameters { return {.view_to_world = identity_mat4(), .lens = default_projection(extent)}; }

constexpr auto default_noise(metal_noise_basis_code basis = metal_noise_basis_code_perlin) noexcept -> metal_noise_source_parameters {
    return metal_noise_source_parameters{
        .scale_x = 6.0F,
        .scale_y = 6.0F,
        .drift_x = 0.1F,
        .drift_y = 0.2F,
        .evolution = 0.35F,
        .octaves = {.detail = 4.0F, .roughness = 0.5F, .lacunarity = 2.0F},
        .distortion = 0.15F,
        .dimensions = 2,
        .basis = basis,
        .perlin = {.fractal = metal_fractal_code_fbm, .offset = 0.5F, .gain = 2.0F},
        .voronoi = {.feature = metal_voronoi_feature_code_f1, .exponent = 0.5F, .randomness = 1.0F, .smoothness = 0.25F},
        .gabor = {.frequency = 0.5F, .anisotropy = 0.5F, .orientation = 0.25F},
        .magic = {.depth = 2U},
        .wave = {.type = metal_wave_type_code_bands, .profile = metal_wave_profile_code_sine, .phase = 0.5F, .detail_scale = 2.0F}
    };
}

constexpr auto default_style() noexcept -> Grading_style_parameters {
    return Grading_style_parameters{
        .saturation_scale = 1.0F,
        .style = grading_style_code_video,
        .encoding = {
            .log2_slope = {.x = 1.0F, .y = 1.0F, .z = 1.0F},
            .log_side_offset = {.x = 0.0F, .y = 0.0F, .z = 0.0F},
            .lin_side_slope = {.x = 1.0F, .y = 1.0F, .z = 1.0F},
            .lin_side_offset = {.x = 0.0F, .y = 0.0F, .z = 0.0F},
            .has_camera = 0U,
            .lin_side_break = {.x = 0.0F, .y = 0.0F, .z = 0.0F},
            .linear_slope = {.x = 1.0F, .y = 1.0F, .z = 1.0F}
        }
    };
}

constexpr auto centered(std::uint32_t width, std::uint32_t height) noexcept -> Convolution {
    return Convolution{
        .width = width,
        .height = height,
        .origin_x = -static_cast<std::int32_t>(width / 2U),
        .origin_y = -static_cast<std::int32_t>(height / 2U),
        .across = metal_wrap_mode_code_clamp,
        .down = metal_wrap_mode_code_clamp
    };
}

auto sort_group_of(std::uint32_t width) -> MTLSize;

auto sort_network_of(std::uint32_t width) -> std::vector<Row_sort_stage>;

auto row_sort_passes(Extent sorted, id<MTLBuffer> _Nonnull network, std::size_t stages, id<MTLTexture> _Nonnull keys, std::array<id<MTLTexture>, 2> pair) -> std::vector<test::metal::Dispatch>;

auto field_program_of(std::uint32_t shapes) -> Field_program;

}
