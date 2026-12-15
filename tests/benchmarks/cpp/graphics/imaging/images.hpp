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

namespace rasm::bench::imaging {

// --- [TYPES] ---------------------------------------------------------------------------

enum class Content : std::uint8_t {
    natural,
    flat,
    depth,
    normals,
    identities,
    luma_ramp,
};

// --- [CONSTANTS] -----------------------------------------------------------------------

inline constexpr std::uint32_t imaging_seed = 0x1A6E'2026U;
inline constexpr MTLTextureUsage sampled_usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite;
inline constexpr MTLTextureUsage render_usage = MTLTextureUsageShaderRead | MTLTextureUsageRenderTarget;
inline constexpr MTLSize tile_group{.width = 32U, .height = 8U, .depth = 1U};
inline constexpr std::size_t texel_bytes = 4U * sizeof(float);
inline constexpr std::size_t half_texel_bytes = 4U * sizeof(_Float16);
inline constexpr packed_float3 rec709_luminance{.x = 0.2126F, .y = 0.7152F, .z = 0.0722F};
inline constexpr std::array<std::int64_t, 2> full_hd{1920, 1080};
inline constexpr std::array resolutions{std::array<std::int64_t, 2>{512, 512}, full_hd, std::array<std::int64_t, 2>{3840, 2160}};

// --- [MODELS] --------------------------------------------------------------------------

struct Extent {
    std::uint32_t width;
    std::uint32_t height;

    constexpr auto pixels() const noexcept -> std::size_t { return std::size_t{width} * height; }

    constexpr auto reduced(std::size_t level) const noexcept -> Extent { return {.width = 1U + ((width - 1U) >> level), .height = 1U + ((height - 1U) >> level)}; }

    auto size() const noexcept -> MTLSize { return MTLSizeMake(width, height, 1); }
};

struct Bench_context {
    test::metal::Compute_harness harness;
    test::metal::Pipeline_inspector inspector;
    std::function<std::chrono::steady_clock::time_point()> clock;
};

struct Field_program {
    rasm_metal_field_program_parameters layout;
    std::vector<std::byte> steps;
};

using Step = std::variant<test::metal::Dispatch, test::metal::Fill, test::metal::Copy, test::metal::Render_pass>;

struct Workload {
    std::vector<std::vector<Step>> frames;
    std::variant<id<MTLBuffer>, id<MTLTexture>> output;
    std::size_t pixels{};
    std::size_t bytes{};
    std::size_t complexity{};
    test::metal::Commit_mode mode{test::metal::Commit_mode::unmeasured};
    bool include_counter_sample{false};
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto open_context(const std::filesystem::path& metallib, std::function<std::chrono::steady_clock::time_point()> now_fn) -> std::expected<std::shared_ptr<Bench_context>, std::string>;

auto extent_of(const benchmark::State& state) -> Extent;

auto image_of(const test::metal::Compute_harness& harness, Extent extent, std::uint32_t frame, Content content = Content::natural) -> std::expected<id<MTLTexture>, test::metal::Compute_error>;

auto r32_plane_of(const test::metal::Compute_harness& harness, Extent extent, std::uint32_t frame, float scale = 1.0F) -> std::expected<id<MTLTexture>, test::metal::Compute_error>;

auto plane_of(const test::metal::Compute_harness& harness, Extent extent, MTLPixelFormat format, MTLTextureUsage usage = sampled_usage) -> std::expected<id<MTLTexture>, test::metal::Compute_error>;

auto ramp_of(const test::metal::Compute_harness& harness, std::uint32_t count, std::uint32_t frame) -> std::expected<id<MTLTexture>, test::metal::Compute_error>;

auto texels_of(const test::metal::Compute_harness& harness, MTLSize size, std::span<const std::array<float, 4>> values) -> std::expected<id<MTLTexture>, test::metal::Compute_error>;

auto texel_of(const test::metal::Compute_harness& harness, std::array<float, 4> value) -> std::expected<id<MTLTexture>, test::metal::Compute_error>;

auto quadrature_rule_of(const test::metal::Compute_harness& harness) -> std::expected<id<MTLTexture>, test::metal::Compute_error>;

auto generator_of(const test::metal::Compute_harness& harness,
    Extent extent,
    test::metal::Dispatch shape,
    std::expected<id<MTLBuffer>, test::metal::Compute_error> first,
    std::expected<id<MTLBuffer>, test::metal::Compute_error> second,
    std::size_t passes = 1U) -> std::expected<Workload, test::metal::Compute_error>;

auto filter_of(const test::metal::Compute_harness& harness, Extent extent, test::metal::Dispatch shape, Content content = Content::natural) -> std::expected<Workload, test::metal::Compute_error>;

auto stitched_of(const test::metal::Compute_harness& harness,
    Extent extent,
    std::vector<std::string> steps,
    std::span<const std::byte> records,
    std::vector<id<MTLAllocation>> indirect = {},
    Content content = Content::natural) -> std::expected<Workload, test::metal::Compute_error>;

auto filter_case(benchmark::State& state, const std::expected<std::shared_ptr<Bench_context>, std::string>& context, std::string entry, Content content) -> void;

auto table_handle(id<MTLTexture> _Nonnull texture) noexcept -> rasm_metal_table_texture;

inline auto empty_record_bytes(std::span<const std::byte> trailing = {}) -> std::vector<std::byte> {
    const auto header = std::bit_cast<std::array<std::byte, sizeof(rasm_metal_step_header)>>(
        rasm_metal_step_header{.stride = static_cast<std::uint32_t>(sizeof(rasm_metal_step_header) + trailing.size()), .reserved = {0U, 0U, 0U}});
    return std::array<std::span<const std::byte>, 2>{header, trailing} | std::views::join | std::ranges::to<std::vector>();
}

template <typename Payload>
    requires std::is_trivially_copyable_v<Payload>
auto record_bytes(const Payload& payload, std::span<const std::byte> trailing = {}) -> std::vector<std::byte> {
    constexpr std::array<std::byte, (sizeof(rasm_metal_step_header) - (sizeof(Payload) % sizeof(rasm_metal_step_header))) % sizeof(rasm_metal_step_header)> padding{};
    const auto body = std::bit_cast<std::array<std::byte, sizeof(Payload)>>(payload);
    return empty_record_bytes(std::array<std::span<const std::byte>, 3>{body, padding, trailing} | std::views::join | std::ranges::to<std::vector>());
}

inline auto concat_records(std::span<const std::vector<std::byte>> records) -> std::vector<std::byte> { return records | std::views::join | std::ranges::to<std::vector>(); }

constexpr auto identity_frame() noexcept -> rasm_metal_packed_float3x2 { return {.rows = {{1.0F, 0.0F}, {0.0F, 1.0F}, {0.0F, 0.0F}}}; }

constexpr auto identity_mat4() noexcept -> rasm_metal_packed_float4x4 { return {.rows = {{1.0F, 0.0F, 0.0F, 0.0F}, {0.0F, 1.0F, 0.0F, 0.0F}, {0.0F, 0.0F, 1.0F, 0.0F}, {0.0F, 0.0F, 0.0F, 1.0F}}}; }

constexpr auto identity_mat3() noexcept -> rasm_metal_packed_float3x3 {
    return {.c0 = {.x = 1.0F, .y = 0.0F, .z = 0.0F}, .c1 = {.x = 0.0F, .y = 1.0F, .z = 0.0F}, .c2 = {.x = 0.0F, .y = 0.0F, .z = 1.0F}};
}

constexpr auto default_seed(std::uint32_t frame) noexcept -> rasm_metal_seed_parameters {
    return {.seed = static_cast<std::int32_t>(imaging_seed ^ (frame * 0x9E37U)), .period = 1024U, .stream = frame + 1U};
}

constexpr auto default_projection(Extent extent, rasm_metal_projection_code kind = rasm_metal_projection_code_rectilinear) noexcept -> rasm_metal_projection_parameters {
    return rasm_metal_projection_parameters{
        .kind = kind,
        .upright = 1U,
        .width = extent.width,
        .height = extent.height,
        .across = rasm_metal_wrap_mode_code_clamp,
        .down = rasm_metal_wrap_mode_code_clamp,
        .center = {0.0F, 0.0F},
        .size = {2.0F, 2.0F},
        .has_distortion = 0U,
        .distortion = {.k1 = -0.08F, .k2 = 0.02F, .p1 = 0.0F, .p2 = 0.0F, .k3 = 0.0F, .fold = 2.0F},
        .sweep = 2.2F,
        .focal_ratio = 0.5F,
        .panini = {1.2F, 0.0F},
        .alpha = 0.5F,
    };
}

constexpr auto default_camera(Extent extent) noexcept -> rasm_metal_camera_parameters { return {.view_to_world = identity_mat4(), .lens = default_projection(extent)}; }

constexpr auto default_noise(rasm_metal_noise_basis_code basis = rasm_metal_noise_basis_code_perlin) noexcept -> rasm_metal_noise_source_parameters {
    return rasm_metal_noise_source_parameters{
        .scale_x = 6.0F,
        .scale_y = 6.0F,
        .drift_x = 0.1F,
        .drift_y = 0.2F,
        .evolution = 0.35F,
        .octaves = {.detail = 4.0F, .roughness = 0.5F, .lacunarity = 2.0F},
        .distortion = 0.15F,
        .dimensions = 2,
        .basis = basis,
        .perlin = {.fractal = rasm_metal_fractal_code_fbm, .offset = 0.5F, .gain = 2.0F},
        .voronoi = {.feature = rasm_metal_voronoi_feature_code_f1, .exponent = 0.5F, .randomness = 1.0F, .smoothness = 0.25F},
        .gabor = {.frequency = 0.5F, .anisotropy = 0.5F, .orientation = 0.25F},
        .magic = {.depth = 2U},
        .wave = {.type = rasm_metal_wave_type_code_bands, .profile = rasm_metal_wave_profile_code_sine, .phase = 0.5F, .detail_scale = 2.0F},
    };
}

constexpr auto default_style() noexcept -> Grading_style_parameters {
    return Grading_style_parameters{
        .saturation_scale = 1.0F,
        .style = grading_style_code_video,
        .encoding =
            {
                .log2_slope = {.x = 1.0F, .y = 1.0F, .z = 1.0F},
                .log_side_offset = {.x = 0.0F, .y = 0.0F, .z = 0.0F},
                .lin_side_slope = {.x = 1.0F, .y = 1.0F, .z = 1.0F},
                .lin_side_offset = {.x = 0.0F, .y = 0.0F, .z = 0.0F},
                .has_camera = 0U,
                .lin_side_break = {.x = 0.0F, .y = 0.0F, .z = 0.0F},
                .linear_slope = {.x = 1.0F, .y = 1.0F, .z = 1.0F},
            },
    };
}

constexpr auto centered(std::uint32_t width, std::uint32_t height) noexcept -> Convolution {
    return Convolution{
        .width = width,
        .height = height,
        .origin_x = -static_cast<std::int32_t>(width / 2U),
        .origin_y = -static_cast<std::int32_t>(height / 2U),
        .across = rasm_metal_wrap_mode_code_clamp,
        .down = rasm_metal_wrap_mode_code_clamp,
    };
}

auto sort_group_of(std::uint32_t width) -> MTLSize;

auto sort_network_of(std::uint32_t width) -> std::vector<Row_sort_stage>;

auto field_program_of(std::uint32_t shapes) -> Field_program;

auto sized(benchmark::Benchmark& registered, std::span<const std::array<std::int64_t, 2>> sizes = resolutions) -> void;

auto sized_with_param(benchmark::Benchmark& registered, std::string_view param_name, std::span<const std::int64_t> values, std::span<const std::array<std::int64_t, 2>> sizes = resolutions) -> void;

template <typename Values>
    requires std::ranges::contiguous_range<const Values> && std::ranges::sized_range<const Values>
auto uploaded(const test::metal::Compute_harness& harness, const Values& values) -> std::expected<id<MTLBuffer>, test::metal::Compute_error> {
    return harness.buffer(std::as_bytes(std::span{values}));
}

template <typename Value>
    requires std::is_trivially_copyable_v<Value>
auto uploaded_value(const test::metal::Compute_harness& harness, const Value& value) -> std::expected<id<MTLBuffer>, test::metal::Compute_error> {
    return harness.buffer(std::as_bytes(std::span{&value, 1U}));
}

template <typename... Values>
auto joined(std::expected<Values, test::metal::Compute_error>... parts) -> std::expected<std::tuple<Values...>, test::metal::Compute_error> {
    const std::array refused{(parts ? std::optional<test::metal::Compute_error>{} : std::optional{parts.error()})...};
    const auto first = std::ranges::find_if(refused, [](const std::optional<test::metal::Compute_error>& held) { return held.has_value(); });
    return first == refused.end() ? std::expected<std::tuple<Values...>, test::metal::Compute_error>{std::tuple{*std::move(parts)...}} : std::unexpected{**first};
}

auto run_workload(benchmark::State& state, const std::expected<std::shared_ptr<Bench_context>, std::string>& context, std::invocable<const test::metal::Compute_harness&> auto build) -> void {
    const auto measured = context.and_then([&](const std::shared_ptr<Bench_context>& ctx) {
        return build(ctx->harness).transform_error(described).and_then([&](Workload workload) {
            const Gpu_case_options options{
                .inspector = std::ref(ctx->inspector),
                .pixels = workload.pixels,
                .bytes = workload.bytes,
                .complexity = workload.complexity,
                .mode = workload.mode,
                .include_counter_sample = workload.include_counter_sample,
            };
            return Gpu_case::open(ctx->harness, workload.frames, workload.output, ctx->clock, options).transform([&](Gpu_case gpu) { gpu.measure(state); });
        });
    });
    verify_oracle(state, measured.has_value(), measured.error_or(""));
}

}
