#include <benchmark/benchmark_api.h>
#include <benchmark/state.h>

#include <array>
#include <bit>
#include <chrono>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <filesystem>
#include <functional>
#include <memory>
#include <optional>
#include <ranges>
#include <span>
#include <string>
#include <string_view>
#include <tuple>
#include <utility>
#include <variant>
#include <vector>

#include "bench/deterministic_lcg.hpp"
#include "bench/oracle.hpp"
#include "bench/runner.hpp"
#include "metal/compute.hpp"
#include "metal/gpu_case.hpp"
#include "metal/pipeline_metrics.hpp"

extern "C" {
#include "graphics/shading/fields.h"
#include "graphics/shading/primitives.h"
}

namespace rasm::bench::shading_bench {

namespace {

using test::metal::Compute_error;
using test::metal::Compute_harness;
using test::metal::Dispatch;
using test::metal::Pipeline_inspector;

// --- [TYPES] ---------------------------------------------------------------------------

enum class Shading_kind : std::uint8_t {
    aperture,
    blend,
    color,
    distortion,
    fields,
    filter,
    finishing,
    hash,
    noise,
    optics,
    perceptual,
    projections,
    sampling,
};

// --- [MODELS] --------------------------------------------------------------------------

struct Extent {
    std::uint32_t width;
    std::uint32_t height;

    constexpr auto pixels() const noexcept -> std::size_t { return std::size_t{width} * height; }
};

struct Shading_parameters {
    std::uint32_t param;
    std::uint32_t frame;
    float scale;
    float time;
};

struct Bench_context {
    Compute_harness harness;
    Pipeline_inspector inspector;
    std::function<std::chrono::steady_clock::time_point()> clock;
};

struct Shading_row {
    std::string_view name;
    std::string_view entry;
    std::string_view param_name;
    std::span<const std::int64_t> param_values;
    Shading_kind kind;
};

// --- [CONSTANTS] -----------------------------------------------------------------------

constexpr std::uint32_t shading_seed = 0x5AD1'2026U;
constexpr std::size_t texel_bytes = 4U * sizeof(float);
constexpr MTLTextureUsage sampled_usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite;

constexpr std::array<std::array<std::int64_t, 2>, 3> resolutions{
    std::array<std::int64_t, 2>{512, 512},
    std::array<std::int64_t, 2>{1920, 1080},
    std::array<std::int64_t, 2>{3840, 2160},
};

constexpr std::array<std::int64_t, 2> blade_counts{5, 8};
constexpr std::array<std::int64_t, 2> blend_offsets{0, 14};
constexpr std::array<std::int64_t, 1> single_variant{1};
constexpr std::array<std::int64_t, 2> field_ops{3, 7};
constexpr std::array<std::int64_t, 2> filter_taps{8, 16};
constexpr std::array<std::int64_t, 2> aa_searches{4, 12};
constexpr std::array<std::int64_t, 2> noise_octaves{1, 4};
constexpr std::array<std::int64_t, 2> optics_materials{0, 3};
constexpr std::array<std::int64_t, 2> projection_kinds{0, 8};
constexpr std::array<std::int64_t, 2> sampling_kinds{1, 3};

constexpr std::array<Shading_row, 13> shading_rows{
    Shading_row{.name = "shading/aperture", .entry = "shading_aperture", .param_name = "blades", .param_values = blade_counts, .kind = Shading_kind::aperture},
    Shading_row{.name = "shading/blend", .entry = "shading_blend", .param_name = "mode_offset", .param_values = blend_offsets, .kind = Shading_kind::blend},
    Shading_row{.name = "shading/color", .entry = "shading_color", .param_name = "variant", .param_values = single_variant, .kind = Shading_kind::color},
    Shading_row{.name = "shading/distortion", .entry = "shading_distortion", .param_name = "variant", .param_values = single_variant, .kind = Shading_kind::distortion},
    Shading_row{.name = "shading/fields", .entry = "shading_fields", .param_name = "ops", .param_values = field_ops, .kind = Shading_kind::fields},
    Shading_row{.name = "shading/filter", .entry = "shading_filter", .param_name = "taps", .param_values = filter_taps, .kind = Shading_kind::filter},
    Shading_row{.name = "shading/finishing", .entry = "shading_finishing", .param_name = "search", .param_values = aa_searches, .kind = Shading_kind::finishing},
    Shading_row{.name = "shading/hash", .entry = "shading_hash", .param_name = "variant", .param_values = single_variant, .kind = Shading_kind::hash},
    Shading_row{.name = "shading/noise", .entry = "shading_noise", .param_name = "octaves", .param_values = noise_octaves, .kind = Shading_kind::noise},
    Shading_row{.name = "shading/optics", .entry = "shading_optics", .param_name = "material", .param_values = optics_materials, .kind = Shading_kind::optics},
    Shading_row{.name = "shading/perceptual", .entry = "shading_perceptual", .param_name = "variant", .param_values = single_variant, .kind = Shading_kind::perceptual},
    Shading_row{.name = "shading/projections", .entry = "shading_projections", .param_name = "projection", .param_values = projection_kinds, .kind = Shading_kind::projections},
    Shading_row{.name = "shading/sampling", .entry = "shading_sampling", .param_name = "filter", .param_values = sampling_kinds, .kind = Shading_kind::sampling},
};

// --- [OPERATIONS] ----------------------------------------------------------------------

template <typename... Values>
auto joined(std::expected<Values, Compute_error>... parts) -> std::expected<std::tuple<Values...>, Compute_error> {
    const std::array refused{(parts ? std::optional<Compute_error>{} : std::optional{parts.error()})...};
    const auto first = std::ranges::find_if(refused, [](const std::optional<Compute_error>& held) { return held.has_value(); });
    return first == refused.end() ? std::expected<std::tuple<Values...>, Compute_error>{std::tuple{*std::move(parts)...}} : std::unexpected{**first};
}

auto image_of(const Compute_harness& harness, Extent extent, std::uint32_t frame) -> std::expected<id<MTLTexture>, Compute_error> {
    Deterministic_lcg lcg{shading_seed ^ (frame * 0x9E37'79B9U) ^ extent.width};
    const auto texels = std::views::indices(extent.pixels()) | std::views::transform([&](std::size_t) {
        return std::array{static_cast<float>(0.05 + 0.9 * lcg.next_unit()), static_cast<float>(0.05 + 0.9 * lcg.next_unit()), static_cast<float>(0.05 + 0.9 * lcg.next_unit()), 1.0F};
    }) | std::ranges::to<std::vector>();
    return harness.texture(MTLSizeMake(extent.width, extent.height, 1), MTLPixelFormatRGBA32Float, sampled_usage, std::as_bytes(std::span{texels}));
}

auto rule_of(const Compute_harness& harness) -> std::expected<id<MTLTexture>, Compute_error> {
    constexpr std::array<std::array<float, 4>, 4> nodes{
        std::array{-0.86113631F, 0.34785485F, 0.0F, 0.0F},
        std::array{-0.33998104F, 0.65214515F, 0.0F, 0.0F},
        std::array{0.33998104F, 0.65214515F, 0.0F, 0.0F},
        std::array{0.86113631F, 0.34785485F, 0.0F, 0.0F},
    };
    return harness.texture(MTLSizeMake(4U, 1U, 1U), MTLPixelFormatRGBA32Float, sampled_usage, std::as_bytes(std::span{nodes}));
}

auto field_program_bytes(std::uint32_t count) -> std::vector<std::byte> {
    constexpr std::size_t stride = sizeof(rasm_metal_step_header) + ((sizeof(rasm_metal_field_instruction_parameters) + 15U) & ~std::size_t{15U});
    const auto make_rec = [](const rasm_metal_field_instruction_parameters& instr) {
        const rasm_metal_step_header hdr{.stride = static_cast<std::uint32_t>(stride), .reserved = {0U, 0U, 0U}};
        std::vector<std::byte> out(stride, std::byte{0});
        std::ranges::copy(std::bit_cast<std::array<std::byte, sizeof(hdr)>>(hdr), out.begin());
        std::ranges::copy(std::bit_cast<std::array<std::byte, sizeof(instr)>>(instr), out.begin() + static_cast<std::ptrdiff_t>(sizeof(hdr)));
        return out;
    };
    const rasm_metal_field_instruction_parameters ellipse{
        .code = rasm_metal_distance_field_code_ellipse,
        .frame = {.rows = {{1.0F, 0.0F}, {0.0F, 1.0F}, {-256.0F, -256.0F}}},
        .first = {160.0F, 110.0F, 2.0F, 0.0F},
        .second = {0.0F, 0.0F, 0.0F, 0.0F},
    };
    const rasm_metal_field_instruction_parameters unite{
        .code = rasm_metal_distance_field_code_union,
        .frame = {.rows = {{1.0F, 0.0F}, {0.0F, 1.0F}, {0.0F, 0.0F}}},
        .first = {16.0F, 0.0F, 0.0F, 0.0F},
        .second = {0.0F, 0.0F, 0.0F, 0.0F},
    };
    return std::views::indices(count)
           | std::views::transform([&](std::uint32_t idx) { return make_rec(idx == 0U || (idx % 2U == 1U) ? ellipse : unite); })
           | std::views::join
           | std::ranges::to<std::vector>();
}

auto open_context(std::function<std::chrono::steady_clock::time_point()> now_fn) -> std::expected<std::shared_ptr<Bench_context>, std::string> {
    const std::filesystem::path metallib{RASM_SHADING_METALLIB};
    return Compute_harness::open(metallib).transform_error(described).transform([clock = std::move(now_fn)](Compute_harness harness) mutable {
        auto inspector = Pipeline_inspector::open(harness);
        return std::make_shared<Bench_context>(Bench_context{.harness = std::move(harness), .inspector = std::move(inspector), .clock = std::move(clock)});
    });
}

// --- [WORKLOADS] -----------------------------------------------------------------------

[[gnu::aligned(128)]] auto shading_case(benchmark::State& state, const std::expected<std::shared_ptr<Bench_context>, std::string>& context, Shading_row row) -> void {
    const Extent extent{.width = static_cast<std::uint32_t>(state.range(0)), .height = static_cast<std::uint32_t>(state.range(1))};
    const auto param = static_cast<std::uint32_t>(state.range(2));
    const Shading_parameters pa{.param = param, .frame = 0U, .scale = 1.0F, .time = 1.0F};
    const Shading_parameters pb{.param = param, .frame = 1U, .scale = 1.0F, .time = 2.0F};
    const auto measured = context.and_then([&](const std::shared_ptr<Bench_context>& ctx) {
        return joined(ctx->harness.buffer(std::as_bytes(std::span{&pa, 1U})),
            ctx->harness.buffer(std::as_bytes(std::span{&pb, 1U})),
            ctx->harness.buffer(field_program_bytes(row.kind == Shading_kind::fields ? param : 3U)),
            rule_of(ctx->harness),
            ctx->harness.texture(MTLSizeMake(extent.width, extent.height, 1), MTLPixelFormatRGBA32Float, sampled_usage),
            image_of(ctx->harness, extent, 0U),
            image_of(ctx->harness, extent, 1U),
            image_of(ctx->harness, extent, 2U))
            .transform_error(described)
            .and_then([&](const auto& held) {
                const auto& [buf_a, buf_b, prog_buf, rule, output, tex_a, tex_b, tex_c] = held;
                const auto frame = [&](id<MTLBuffer> params, id<MTLTexture> primary) -> std::vector<std::variant<Dispatch, test::metal::Fill, test::metal::Copy, test::metal::Render_pass>> {
                    const std::vector<test::metal::Buffer_binding> buffers = row.kind == Shading_kind::fields
                                                                                 ? std::vector<test::metal::Buffer_binding>{{.index = 0, .buffer = prog_buf}, {.index = 1, .buffer = params}}
                                                                                 : std::vector<test::metal::Buffer_binding>{{.index = 0, .buffer = params}};
                    const std::vector<test::metal::Texture_binding> textures =
                        row.kind == Shading_kind::aperture ? std::vector<test::metal::Texture_binding>{{.index = 0, .texture = output}, {.index = 1, .texture = rule}}
                        : row.kind == Shading_kind::blend || row.kind == Shading_kind::perceptual
                            ? std::vector<test::metal::Texture_binding>{{.index = 0, .texture = output}, {.index = 1, .texture = primary}, {.index = 2, .texture = tex_c}}
                        : row.kind == Shading_kind::sampling
                            ? std::vector<test::metal::Texture_binding>{{.index = 0, .texture = output}, {.index = 1, .texture = primary}, {.index = 2, .texture = rule}}
                        : row.kind == Shading_kind::color || row.kind == Shading_kind::filter || row.kind == Shading_kind::finishing || row.kind == Shading_kind::optics
                            ? std::vector<test::metal::Texture_binding>{{.index = 0, .texture = output}, {.index = 1, .texture = primary}}
                            : std::vector<test::metal::Texture_binding>{{.index = 0, .texture = output}};
                    return {Dispatch{.entry = std::string{row.entry}, .grid = MTLSizeMake(extent.width, extent.height, 1U), .buffers = buffers, .textures = textures}};
                };
                const Gpu_case_options options{
                    .inspector = std::ref(ctx->inspector),
                    .pixels = extent.pixels(),
                    .bytes = extent.pixels() * texel_bytes * 2U,
                    .complexity = extent.pixels() * std::max(1U, param),
                };
                const std::array frames{frame(buf_a, tex_a), frame(buf_b, tex_b)};
                return Gpu_case::open_graph(ctx->harness, frames, output, ctx->clock, options).transform([&](Gpu_case gpu) { gpu.measure(state); });
            });
    });
    verify_oracle(state, measured.has_value(), measured.error_or(""));
}

auto register_shading_benchmarks() -> void {
    const auto context = open_context(std::ref(std::chrono::steady_clock::now));
    std::ranges::for_each(shading_rows, [&](const Shading_row& row) {
        auto& registered = *benchmark::RegisterBenchmark(std::string{row.name}, shading_case, context, row);
        registered.ArgNames({"width", "height", std::string{row.param_name}})->UseManualTime()->Unit(benchmark::kNanosecond)->Complexity(benchmark::oAuto);
        std::ranges::for_each(
            resolutions, [&](const std::array<std::int64_t, 2>& size) { std::ranges::for_each(row.param_values, [&](std::int64_t val) { registered.Args({size[0], size[1], val}); }); });
    });
}

}

}

auto rasm::bench::register_benchmarks() -> void {
    record_gpu_context();
    shading_bench::register_shading_benchmarks();
}
