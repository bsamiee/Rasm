#pragma once

#if !__has_feature(objc_arc)
#error "Imaging benchmarks compile with -fobjc-arc"
#endif

#import <Metal/Metal.h>
#include <benchmark/benchmark_api.h>
#include <benchmark/state.h>

#include <array>
#include <bit>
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
#include <type_traits>
#include <utility>
#include <variant>
#include <vector>

#include "metal/compute.hpp"
#include "metal/runner.hpp"

extern "C" {
#include "graphics/imaging/analysis/sorting.h"
#include "graphics/imaging/color/grading.h"
#include "graphics/shading/color.h"
#include "graphics/shading/distortion.h"
#include "graphics/shading/fields.h"
#include "graphics/shading/hash.h"
#include "graphics/shading/noise.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/projections.h"
#include "graphics/shading/sampling.h"
#include "graphics/shading/varying.h"
}

namespace bench::imaging {

// --- [VALUES] --------------------------------------------------------------------------

inline constexpr std::uint32_t imaging_seed = 0x1A6E'2026U;
inline constexpr MTLTextureUsage sampled_usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite;
inline constexpr MTLTextureUsage render_usage = MTLTextureUsageShaderRead | MTLTextureUsageRenderTarget;
inline constexpr std::size_t texel_bytes = sizeof(std::array<float, 4>);
inline constexpr std::size_t half_texel_bytes = sizeof(std::array<_Float16, 4>);
inline constexpr packed_float3 rec709_luminance{.x = 0.2126F, .y = 0.7152F, .z = 0.0722F};

inline constexpr std::array full_hd_only{Extent{.width = 1920U, .height = 1080U}};
inline constexpr std::array resolutions{Extent{.width = 512U, .height = 512U}, full_hd_only.front(), Extent{.width = 3840U, .height = 2160U}};

// --- [TYPES] ---------------------------------------------------------------------------

enum class Content : std::uint8_t { natural, flat, depth, normals, identities };

enum class Sample_storage : std::uint8_t { float32, float16 };

struct Field_program {
    metal_field_program_parameters layout;
    std::vector<std::byte> steps;
};

struct Program_step {
    std::string function;
    std::vector<std::byte> record;
    std::vector<id<MTLAllocation>> reads{};
};

struct Filter_spec {
    std::size_t reads{1U};
    std::size_t iterations{1U};
    metal_pixel_alpha alpha{metal_pixel_alpha_straight};
    Content content{Content::natural};
    Sample_storage storage{Sample_storage::float32};
};

// --- [FIXTURES] ------------------------------------------------------------------------

// --- [TEXTURES]

auto image_of(const test::metal::Compute_harness& harness,
    Extent extent,
    std::uint32_t frame,
    Content content = Content::natural,
    metal_pixel_alpha alpha = metal_pixel_alpha_straight,
    Sample_storage storage = Sample_storage::float32) -> std::expected<id<MTLTexture>, test::metal::Compute_error>;

auto r32_plane_of(const test::metal::Compute_harness& harness, Extent extent, std::uint32_t frame, float scale = 1.0F) -> std::expected<id<MTLTexture>, test::metal::Compute_error>;

auto plane_of(const test::metal::Compute_harness& harness, Extent extent, MTLPixelFormat format, MTLTextureUsage usage = sampled_usage) -> std::expected<id<MTLTexture>, test::metal::Compute_error>;

auto ramp_of(const test::metal::Compute_harness& harness, std::uint32_t count, std::uint32_t frame) -> std::expected<id<MTLTexture>, test::metal::Compute_error>;

auto texels_of(const test::metal::Compute_harness& harness, MTLSize size, std::span<const std::array<float, 4>> values) -> std::expected<id<MTLTexture>, test::metal::Compute_error>;

auto texel_of(const test::metal::Compute_harness& harness, std::array<float, 4> value) -> std::expected<id<MTLTexture>, test::metal::Compute_error>;

auto table_handle(id<MTLTexture> _Nonnull texture) noexcept -> metal_table_texture;

// --- [RECORDS]

auto record_bytes(std::span<const std::byte> body = {}, std::span<const std::byte> trailing = {}) -> std::vector<std::byte>;

template <typename Payload>
    requires std::is_trivially_copyable_v<Payload>
auto record_bytes(const Payload& payload, std::span<const std::byte> trailing = {}) -> std::vector<std::byte> {
    return record_bytes(std::as_bytes(std::span{&payload, 1U}), trailing);
}

inline auto concat_records(std::span<const std::vector<std::byte>> records) -> std::vector<std::byte> { return records | std::views::join | std::ranges::to<std::vector>(); }

inline auto step(std::string function, std::vector<id<MTLAllocation>> reads = {}) -> Program_step { return {.function = std::move(function), .record = record_bytes(), .reads = std::move(reads)}; }

template <typename Payload>
    requires std::is_trivially_copyable_v<Payload>
auto step(std::string function, const Payload& payload, std::vector<id<MTLAllocation>> reads = {}) -> Program_step {
    return {.function = std::move(function), .record = record_bytes(payload), .reads = std::move(reads)};
}

auto field_program_of(std::uint32_t shapes) -> Field_program;

// --- [PARAMETERS]

constexpr auto reduced(Extent extent, std::size_t level) noexcept -> Extent {
    const auto dimension = [level](std::uint32_t length) { return length == 0U ? 0U : std::cmp_less_equal(std::bit_width(length - 1U), level) ? 1U : 1U + ((length - 1U) >> level); };
    return {.width = dimension(extent.width), .height = dimension(extent.height)};
}

constexpr auto uniform_varying(float value) noexcept -> metal_varying_parameters { return {.coverage = {}, .value = value, .least = 0.0F}; }

constexpr auto identity_frame() noexcept -> metal_packed_float3x2 { return {.rows = {{1.0F, 0.0F}, {0.0F, 1.0F}, {0.0F, 0.0F}}}; }

constexpr auto default_seed(std::uint32_t frame) noexcept -> metal_seed_parameters {
    return {.seed = static_cast<std::int32_t>(imaging_seed ^ (frame * 0x9E37U)), .period = 1024U, .stream = frame + 1U};
}

constexpr auto default_projection(Extent extent, metal_projection_code kind = metal_projection_code_rectilinear, std::optional<metal_lens_distortion_parameters> distortion = {}) noexcept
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

auto sort_network_of(std::uint32_t width) -> std::vector<Row_sort_stage>;

// --- [WORKLOADS]

template <typename Input, std::size_t Frames>
auto workload_of(
    Extent extent, std::variant<id<MTLBuffer>, id<MTLTexture>> output, std::size_t bytes, std::size_t iterations, const std::array<Input, Frames>& inputs, std::invocable<const Input&> auto frame)
    -> Gpu_workload {
    constexpr test::metal::Overloaded batch{[](test::metal::Step step) static { return std::vector{std::move(step)}; }, [](std::vector<test::metal::Step> steps) static { return steps; }};
    return {
        .frames = inputs | std::views::transform([&](const Input& input) { return batch(std::invoke(frame, input)); }) | std::ranges::to<std::vector>(),
        .output = std::move(output),
        .pixels = extent.pixels(),
        .bytes = bytes,
        .complexity = extent.pixels() * iterations
    };
}

auto sampled_workload(const test::metal::Compute_harness& harness,
    Extent extent,
    std::variant<id<MTLBuffer>, id<MTLTexture>> output,
    std::size_t additional_bytes,
    Filter_spec spec,
    std::invocable<id<MTLTexture>> auto frame) -> std::expected<Gpu_workload, test::metal::Compute_error> {
    const auto make = [&](std::uint32_t index) { return image_of(harness, extent, index, spec.content, spec.alpha, spec.storage); };
    const auto source_bytes = spec.storage == Sample_storage::float32 ? texel_bytes : half_texel_bytes;
    return make(0U).and_then([&](id<MTLTexture> first) {
        return make(1U).transform([&](id<MTLTexture> second) {
            return workload_of(extent, std::move(output), extent.pixels() * source_bytes * spec.reads + additional_bytes, spec.iterations, std::array{first, second}, std::move(frame));
        });
    });
}

auto kernel(test::metal::Dispatch shape, Extent grid, id<MTLTexture> _Nonnull into, std::initializer_list<id<MTLTexture>> reading = {}, std::initializer_list<id<MTLBuffer>> buffers = {})
    -> test::metal::Dispatch;

auto generator_of(const test::metal::Compute_harness& harness,
    Extent extent,
    test::metal::Dispatch shape,
    std::expected<id<MTLBuffer>, test::metal::Compute_error> first,
    std::expected<id<MTLBuffer>, test::metal::Compute_error> second,
    std::size_t passes = 1U) -> std::expected<Gpu_workload, test::metal::Compute_error>;

auto filter_of(const test::metal::Compute_harness& harness, Extent extent, test::metal::Dispatch shape, Filter_spec spec = {}) -> std::expected<Gpu_workload, test::metal::Compute_error>;

auto stitched_of(const test::metal::Compute_harness& harness, Extent extent, std::span<const Program_step> steps, Filter_spec spec = {}) -> std::expected<Gpu_workload, test::metal::Compute_error>;

auto row_sort_passes(Extent sorted, id<MTLBuffer> _Nonnull network, std::size_t stages, id<MTLTexture> _Nonnull keys, std::array<id<MTLTexture>, 2> pair) -> std::vector<test::metal::Dispatch>;

// --- [BENCHMARKS] ----------------------------------------------------------------------

template <typename Build>
[[gnu::aligned(128)]] auto workload_case(benchmark::State& state, const std::expected<std::shared_ptr<Bench_context>, std::string>& context, const Build& build) -> void {
    @autoreleasepool {
        run_workload(state, context, [&](const test::metal::Compute_harness& harness) { return std::invoke(build, harness, std::as_const(state)); });
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

template <typename Build, std::same_as<Parameter>... Axes>
auto register_workload(const std::expected<std::shared_ptr<Bench_context>, std::string>& context, std::string_view name, Build build, const Axes&... axes) -> void {
    sized(*benchmark::RegisterBenchmark(std::string{name}, workload_case<Build>, context, std::move(build)), resolutions, axes...);
}

auto register_optics(const std::expected<std::shared_ptr<Bench_context>, std::string>& context) -> void;

auto register_procedural(const std::expected<std::shared_ptr<Bench_context>, std::string>& context) -> void;

auto register_finish(const std::expected<std::shared_ptr<Bench_context>, std::string>& context) -> void;

auto register_analysis(const std::expected<std::shared_ptr<Bench_context>, std::string>& context) -> void;

auto register_color(const std::expected<std::shared_ptr<Bench_context>, std::string>& context) -> void;

auto register_present(const std::expected<std::shared_ptr<Bench_context>, std::string>& context) -> void;

}
