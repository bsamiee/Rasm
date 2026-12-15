#include "images.hpp"

#include <algorithm>
#include <cmath>
#include <functional>
#include <numbers>
#include <ranges>
#include <utility>

#include "bench/deterministic_lcg.hpp"

namespace rasm::bench::imaging {

namespace {

// --- [CONSTANTS] -----------------------------------------------------------------------

constexpr double highlight_share = 0.002;

// --- [MODELS] --------------------------------------------------------------------------

struct Texel_at {
    std::size_t column;
    std::size_t row;
    float across;
    float down;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto generated(Extent extent, std::invocable<const Texel_at&> auto texel) -> std::vector<std::array<float, 4>> {
    return std::views::indices(extent.pixels()) | std::views::transform([&](std::size_t at) {
        const std::size_t column = at % extent.width;
        const std::size_t row = at / extent.width;
        return std::invoke(
            texel, Texel_at{.column = column, .row = row, .across = static_cast<float>(column) / static_cast<float>(extent.width), .down = static_cast<float>(row) / static_cast<float>(extent.height)});
    }) | std::ranges::to<std::vector>();
}

auto natural_pixels(Extent extent, std::uint32_t frame) -> std::vector<std::array<float, 4>> {
    Deterministic_lcg lcg{imaging_seed ^ (frame * 0x9E37'79B9U) ^ (extent.width * 31U) ^ extent.height};
    const std::array phases{lcg.next_unit() * 2.0 * std::numbers::pi, lcg.next_unit() * 2.0 * std::numbers::pi, lcg.next_unit() * 2.0 * std::numbers::pi};
    return generated(extent, [&](const Texel_at& at) {
        const auto channel = [&](std::size_t plane) {
            const double wave = 0.5 + (0.4 * std::sin((at.across * (7.0 + static_cast<double>(plane))) + (at.down * 5.0) + phases[plane]));
            return static_cast<float>(std::max(0.0, wave + (lcg.next_signed_unit() * 0.05)));
        };
        const std::array rgb{channel(0U), channel(1U), channel(2U)};
        const float boost = lcg.next_unit() < highlight_share ? 8.0F : 1.0F;
        return std::array{rgb[0] * boost, rgb[1] * boost, rgb[2] * boost, 0.35F + (0.65F * std::clamp(rgb[0], 0.0F, 1.0F))};
    });
}

auto pixels_of(Extent extent, std::uint32_t frame, Content content) -> std::vector<std::array<float, 4>> {
    const auto shift = static_cast<float>(frame);
    switch (content) {
    case Content::natural:
        return natural_pixels(extent, frame);
    case Content::flat:
        return generated(extent, [level = 0.25F * (shift + 1.0F)](const Texel_at&) { return std::array{level, level, level, 1.0F}; });
    case Content::depth:
        return generated(extent, [bias = 1.0F + (0.35F * shift)](const Texel_at& at) {
            const float radius_squared = std::pow((at.across * 2.0F) - 1.0F, 2.0F) + std::pow((at.down * 2.0F) - 1.0F, 2.0F);
            const float depth = radius_squared < 0.36F ? (2.0F * bias) + (1.5F * radius_squared) : (12.0F * bias) + (4.0F * at.down);
            return std::array{depth, depth, depth, 1.0F};
        });
    case Content::normals:
        return generated(extent, [twist = 0.25F * (shift + 1.0F), fold = (extent.width / 2UZ) + (frame * 19UZ)](const Texel_at& at) {
            const float sign = at.column >= fold ? -1.0F : 1.0F;
            const std::array normal{
                sign * std::sin((((at.across * 2.0F) - 1.0F) * std::numbers::pi_v<float>) + twist), std::cos((((at.down * 2.0F) - 1.0F) * std::numbers::pi_v<float>) - twist), 1.25F};
            const float inverse = 1.0F / std::hypot(normal[0], normal[1], normal[2]);
            return std::array{normal[0] * inverse, normal[1] * inverse, normal[2] * inverse, 1.0F};
        });
    case Content::identities:
        return generated(extent, [frame](const Texel_at& at) {
            const auto id = static_cast<float>((((((at.column + (frame * 11UZ)) / 32U) * 13U) + (((at.row + (frame * 7UZ)) / 32U) * 29U) + ((frame + 1UZ) * 7U)) % 19U) + 1U);
            return std::array{id, id * 0.5F, 0.0F, 1.0F};
        });
    case Content::luma_ramp:
        return generated(extent, [offset = 0.05F * shift](const Texel_at& at) {
            const float level = std::clamp(at.across + offset, 0.01F, 0.99F);
            return std::array{level, level * 0.85F, level * 0.65F, 1.0F};
        });
    }
    std::unreachable();
}

}

// --- [OPERATIONS] ----------------------------------------------------------------------

auto open_context(const std::filesystem::path& metallib, std::function<std::chrono::steady_clock::time_point()> now_fn) -> std::expected<std::shared_ptr<Bench_context>, std::string> {
    return test::metal::Compute_harness::open(metallib).transform_error(described).transform([&now_fn](test::metal::Compute_harness harness) {
        auto inspector = test::metal::Pipeline_inspector::open(harness);
        return std::make_shared<Bench_context>(Bench_context{.harness = std::move(harness), .inspector = std::move(inspector), .clock = std::move(now_fn)});
    });
}

auto extent_of(const benchmark::State& state) -> Extent { return {.width = static_cast<std::uint32_t>(state.range(0)), .height = static_cast<std::uint32_t>(state.range(1))}; }

auto image_of(const test::metal::Compute_harness& harness, Extent extent, std::uint32_t frame, Content content) -> std::expected<id<MTLTexture>, test::metal::Compute_error> {
    const auto pixels = pixels_of(extent, frame, content);
    return harness.texture(extent.size(), MTLPixelFormatRGBA32Float, sampled_usage, std::as_bytes(std::span{pixels}));
}

auto r32_plane_of(const test::metal::Compute_harness& harness, Extent extent, std::uint32_t frame, float scale) -> std::expected<id<MTLTexture>, test::metal::Compute_error> {
    Deterministic_lcg lcg{imaging_seed ^ (frame * 0x85EB'CA6BU) ^ extent.width ^ extent.height};
    const auto values =
        std::views::indices(extent.pixels()) | std::views::transform([&](std::size_t) { return scale * static_cast<float>(0.25 + (0.75 * lcg.next_unit())); }) | std::ranges::to<std::vector>();
    return harness.texture(extent.size(), MTLPixelFormatR32Float, sampled_usage, std::as_bytes(std::span{values}));
}

auto plane_of(const test::metal::Compute_harness& harness, Extent extent, MTLPixelFormat format, MTLTextureUsage usage) -> std::expected<id<MTLTexture>, test::metal::Compute_error> {
    return harness.texture(extent.size(), format, usage);
}

auto ramp_of(const test::metal::Compute_harness& harness, std::uint32_t count, std::uint32_t frame) -> std::expected<id<MTLTexture>, test::metal::Compute_error> {
    const float phase = 0.15F * static_cast<float>(frame);
    const auto entries = std::views::indices(count) | std::views::transform([count, phase](std::uint32_t at) {
        const float pos = static_cast<float>(at) / static_cast<float>(std::max(1U, count - 1U));
        return std::array{std::clamp(pos + phase, 0.0F, 1.0F), 0.5F + (0.4F * std::sin((pos * 6.283F) + phase)), 1.0F - (0.7F * pos), 1.0F};
    }) | std::ranges::to<std::vector>();
    return texels_of(harness, MTLSizeMake(count, 1, 1), entries);
}

auto texels_of(const test::metal::Compute_harness& harness, MTLSize size, std::span<const std::array<float, 4>> values) -> std::expected<id<MTLTexture>, test::metal::Compute_error> {
    return harness.texture(size, MTLPixelFormatRGBA32Float, sampled_usage, std::as_bytes(values));
}

auto texel_of(const test::metal::Compute_harness& harness, std::array<float, 4> value) -> std::expected<id<MTLTexture>, test::metal::Compute_error> {
    return texels_of(harness, MTLSizeMake(1, 1, 1), std::span{&value, 1U});
}

auto quadrature_rule_of(const test::metal::Compute_harness& harness) -> std::expected<id<MTLTexture>, test::metal::Compute_error> {
    constexpr std::array<std::array<float, 4>, 4> nodes{
        std::array{-0.86113631F, 0.34785485F, 0.0F, 0.0F},
        std::array{-0.33998104F, 0.65214515F, 0.0F, 0.0F},
        std::array{0.33998104F, 0.65214515F, 0.0F, 0.0F},
        std::array{0.86113631F, 0.34785485F, 0.0F, 0.0F},
    };
    return texels_of(harness, MTLSizeMake(4U, 1U, 1U), nodes);
}

auto generator_of(const test::metal::Compute_harness& harness,
    Extent extent,
    test::metal::Dispatch shape,
    std::expected<id<MTLBuffer>, test::metal::Compute_error> first,
    std::expected<id<MTLBuffer>, test::metal::Compute_error> second,
    std::size_t passes) -> std::expected<Workload, test::metal::Compute_error> {
    return joined(std::move(first), std::move(second), plane_of(harness, extent, MTLPixelFormatRGBA32Float)).transform([&](const auto& held) {
        const auto& [opening, closing, output] = held;
        const auto frame = [&](id<MTLBuffer> settings) -> test::metal::Dispatch {
            test::metal::Dispatch bound = shape;
            bound.grid = extent.size();
            bound.buffers.push_back({.index = 0, .buffer = settings});
            bound.textures.push_back({.index = 0, .texture = output});
            return bound;
        };
        return Workload{
            .frames = {{frame(opening)}, {frame(closing)}},
            .output = output,
            .pixels = extent.pixels(),
            .bytes = extent.pixels() * texel_bytes,
            .complexity = extent.pixels() * passes,
        };
    });
}

auto filter_of(const test::metal::Compute_harness& harness, Extent extent, test::metal::Dispatch shape, Content content) -> std::expected<Workload, test::metal::Compute_error> {
    return joined(plane_of(harness, extent, MTLPixelFormatRGBA32Float), image_of(harness, extent, 0U, content), image_of(harness, extent, 1U, content)).transform([&](const auto& held) {
        const auto& [output, first, second] = held;
        const auto frame = [&](id<MTLTexture> source) -> test::metal::Dispatch {
            test::metal::Dispatch bound = shape;
            bound.grid = extent.size();
            bound.textures.append_range(std::array{test::metal::Texture_binding{.index = 0, .texture = output}, test::metal::Texture_binding{.index = 1, .texture = source}});
            return bound;
        };
        return Workload{
            .frames = {{frame(first)}, {frame(second)}},
            .output = output,
            .pixels = extent.pixels(),
            .bytes = extent.pixels() * texel_bytes * 2U,
            .complexity = extent.pixels(),
        };
    });
}

auto stitched_of(
    const test::metal::Compute_harness& harness, Extent extent, std::vector<std::string> steps, std::span<const std::byte> records, std::vector<id<MTLAllocation>> indirect, Content content)
    -> std::expected<Workload, test::metal::Compute_error> {
    return joined(uploaded(harness, records), uploaded_value(harness, rasm_metal_grid_origin{})).and_then([&](const auto& held) {
        const auto& [program, origin] = held;
        return filter_of(harness,
            extent,
            {
                .entry = "color_program",
                .buffers = {{.index = 0, .buffer = program}, {.index = 1, .buffer = origin}},
                .indirect_resources = std::move(indirect),
                .stitched = test::metal::Stitched_graph{.function_name = "color_run", .steps = std::move(steps)},
            },
            content);
    });
}

[[gnu::aligned(128)]] auto filter_case(benchmark::State& state, const std::expected<std::shared_ptr<Bench_context>, std::string>& context, std::string entry, Content content) -> void {
    const Extent extent = extent_of(state);
    run_workload(state, context, [&](const test::metal::Compute_harness& harness) { return filter_of(harness, extent, {.entry = entry}, content); });
}

auto table_handle(id<MTLTexture> _Nonnull texture) noexcept -> rasm_metal_table_texture { return rasm_metal_table_texture{.handle = texture.gpuResourceID._impl}; }

auto sort_group_of(std::uint32_t width) -> MTLSize { return MTLSizeMake(std::min(std::bit_ceil(width), 256U), 1U, 1U); }

auto sort_network_of(std::uint32_t width) -> std::vector<Row_sort_stage> {
    const auto levels = static_cast<std::uint32_t>(std::countr_zero(std::bit_ceil(width)));
    const std::uint32_t local = std::clamp(levels, 1U, 8U) - 1U;
    return std::views::iota(local, std::max(levels, local))
           | std::views::transform([local](std::uint32_t level) {
                 return std::views::iota(local, level + 1U) | std::views::reverse | std::views::transform([local, level](std::uint32_t step) {
                     return level == local ? Row_sort_stage{.block = 2U, .step = 1U, .last = 2U << level} : Row_sort_stage{.block = 2U << level, .step = 1U << step, .last = 2U << level};
                 });
             })
           | std::views::join
           | std::ranges::to<std::vector>();
}

auto field_program_of(std::uint32_t shapes) -> Field_program {
    const auto instructions = std::views::indices(std::max(1U, shapes)) | std::views::transform([](std::uint32_t idx) {
        const float shift = -0.3F + (0.12F * static_cast<float>(idx));
        const rasm_metal_field_instruction_parameters shape{
            .code = idx % 2U == 0U ? rasm_metal_distance_field_code_box : rasm_metal_distance_field_code_ellipse,
            .frame = {.rows = {{1.0F, 0.0F}, {0.0F, 1.0F}, {shift, -shift * 0.5F}}},
            .first = {0.22F, 0.18F, 0.04F, 0.0F},
            .second = {0.0F, 0.0F, 0.0F, 0.0F},
        };
        const rasm_metal_field_instruction_parameters combine{
            .code = rasm_metal_distance_field_code_union,
            .frame = identity_frame(),
            .first = {0.03F, 0.0F, 0.0F, 0.0F},
            .second = {0.0F, 0.0F, 0.0F, 0.0F},
        };
        return idx == 0U ? record_bytes(shape) : concat_records(std::array{record_bytes(shape), record_bytes(combine)});
    }) | std::ranges::to<std::vector>();
    return Field_program{
        .layout = {.count = (2U * static_cast<std::uint32_t>(instructions.size())) - 1U, .depth = instructions.size() > 1U ? 2U : 1U},
        .steps = concat_records(instructions),
    };
}

auto sized(benchmark::Benchmark& registered, std::span<const std::array<std::int64_t, 2>> sizes) -> void {
    std::ranges::for_each(sizes, [&registered](const auto& size) {
        const auto& [width, height] = size;
        registered.ArgPair(width, height);
    });
    registered.ArgNames({"width", "height"})->UseManualTime()->Unit(benchmark::kMicrosecond)->Complexity(benchmark::oN);
}

auto sized_with_param(benchmark::Benchmark& registered, std::string_view param_name, std::span<const std::int64_t> values, std::span<const std::array<std::int64_t, 2>> sizes) -> void {
    const std::vector<std::int64_t> param_values{values.begin(), values.end()};
    std::ranges::for_each(sizes, [&registered, &param_values](const auto& size) {
        const auto& [width, height] = size;
        registered.ArgsProduct({{width}, {height}, param_values});
    });
    registered.ArgNames({"width", "height", std::string{param_name}})->UseManualTime()->Unit(benchmark::kMicrosecond)->Complexity(benchmark::oN);
}

}
