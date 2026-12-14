#include "images.hpp"

#include <cmath>
#include <ranges>

#include "bench/deterministic_lcg.hpp"

namespace rasm::bench::imaging {

namespace {

// --- [CONSTANTS] -----------------------------------------------------------------------

constexpr double highlight_share = 0.002;

// --- [OPERATIONS] ----------------------------------------------------------------------

auto natural_pixels(Extent extent, Deterministic_lcg& lcg) -> std::vector<std::array<float, 4>> {
    const std::array phases{lcg.next_unit() * 6.283, lcg.next_unit() * 6.283, lcg.next_unit() * 6.283};
    return std::views::indices(extent.pixels()) | std::views::transform([&](std::size_t at) {
        const double across = static_cast<double>(at % extent.width) / static_cast<double>(extent.width);
        const auto row = at / extent.width;
        const double down = static_cast<double>(row) / static_cast<double>(extent.height);
        const auto channel = [&](std::size_t plane) {
            const double wave = 0.5 + (0.4 * std::sin((across * (7.0 + static_cast<double>(plane))) + (down * 5.0) + phases[plane]));
            return static_cast<float>(std::max(0.0, wave + (lcg.next_signed_unit() * 0.05)));
        };
        const float red = channel(0U);
        const float green = channel(1U);
        const float blue = channel(2U);
        const float boost = lcg.next_unit() < highlight_share ? 8.0F : 1.0F;
        const float alpha = 0.35F + (0.65F * std::clamp(red, 0.0F, 1.0F));
        return std::array{red * boost, green * boost, blue * boost, alpha};
    }) | std::ranges::to<std::vector>();
}

auto flat_pixels(Extent extent, std::uint32_t frame) -> std::vector<std::array<float, 4>> {
    const float level = 0.25F * static_cast<float>(frame + 1U);
    return std::vector(extent.pixels(), std::array{level, level, level, 1.0F});
}

auto depth_pixels(Extent extent, std::uint32_t frame) -> std::vector<std::array<float, 4>> {
    const float bias = 1.0F + (0.35F * static_cast<float>(frame));
    return std::views::indices(extent.pixels()) | std::views::transform([extent, bias](std::size_t at) {
        const float across = static_cast<float>(at % extent.width) / static_cast<float>(std::max(1U, extent.width));
        const auto row = at / extent.width;
        const float down = static_cast<float>(row) / static_cast<float>(std::max(1U, extent.height));
        const float dx = (across * 2.0F) - 1.0F;
        const float dy = (down * 2.0F) - 1.0F;
        const float radius_sq = (dx * dx) + (dy * dy);
        const float depth = radius_sq < 0.36F ? (2.0F * bias) + (1.5F * radius_sq) : (12.0F * bias) + (4.0F * down);
        return std::array{depth, depth, depth, 1.0F};
    }) | std::ranges::to<std::vector>();
}

auto normal_pixels(Extent extent, std::uint32_t frame) -> std::vector<std::array<float, 4>> {
    const float twist = 0.25F * static_cast<float>(frame + 1U);
    const std::size_t fold_x = (extent.width / 2U) + (frame * 19U);
    return std::views::indices(extent.pixels()) | std::views::transform([extent, twist, fold_x](std::size_t at) {
        const float sign = (at % extent.width) >= fold_x ? -1.0F : 1.0F;
        const float across = (static_cast<float>(at % extent.width) / static_cast<float>(std::max(1U, extent.width))) * 2.0F - 1.0F;
        const auto row = at / extent.width;
        const float down = (static_cast<float>(row) / static_cast<float>(std::max(1U, extent.height))) * 2.0F - 1.0F;
        const float nx = sign * std::sin((across * 3.14F) + twist);
        const float ny = std::cos((down * 3.14F) - twist);
        const float nz = 1.25F;
        const float inv = 1.0F / std::sqrt((nx * nx) + (ny * ny) + (nz * nz));
        return std::array{nx * inv, ny * inv, nz * inv, 1.0F};
    }) | std::ranges::to<std::vector>();
}

auto identity_pixels(Extent extent, std::uint32_t frame) -> std::vector<std::array<float, 4>> {
    const std::uint32_t shift = (frame + 1U) * 7U;
    const std::size_t off_x = frame * 11UZ;
    const std::size_t off_y = frame * 7UZ;
    return std::views::indices(extent.pixels()) | std::views::transform([extent, shift, off_x, off_y](std::size_t at) {
        const auto cell_x = ((at % extent.width) + off_x) / 32U;
        const auto cell_y = ((at / extent.width) + off_y) / 32U;
        const auto id = static_cast<float>(((cell_x * 13U) + (cell_y * 29U) + shift) % 19U + 1U);
        return std::array{id, id * 0.5F, 0.0F, 1.0F};
    }) | std::ranges::to<std::vector>();
}

auto luma_ramp_pixels(Extent extent, std::uint32_t frame) -> std::vector<std::array<float, 4>> {
    const float offset = 0.05F * static_cast<float>(frame);
    return std::views::indices(extent.pixels()) | std::views::transform([extent, offset](std::size_t at) {
        const float across = static_cast<float>(at % extent.width) / static_cast<float>(std::max(1U, extent.width));
        const float val = std::clamp(across + offset, 0.01F, 0.99F);
        return std::array{val, val * 0.85F, val * 0.65F, 1.0F};
    }) | std::ranges::to<std::vector>();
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
    Deterministic_lcg lcg{imaging_seed ^ (frame * 0x9E37'79B9U) ^ (extent.width * 31U) ^ extent.height};
    const auto pixels = [&] {
        switch (content) {
        case Content::flat:
            return flat_pixels(extent, frame);
        case Content::depth:
            return depth_pixels(extent, frame);
        case Content::normals:
            return normal_pixels(extent, frame);
        case Content::identities:
            return identity_pixels(extent, frame);
        case Content::luma_ramp:
            return luma_ramp_pixels(extent, frame);
        case Content::natural:
            return natural_pixels(extent, lcg);
        }
    }();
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
    return harness.texture(MTLSizeMake(count, 1, 1), MTLPixelFormatRGBA32Float, sampled_usage, std::as_bytes(std::span{entries}));
}

auto texel_of(const test::metal::Compute_harness& harness, std::array<float, 4> value) -> std::expected<id<MTLTexture>, test::metal::Compute_error> {
    return harness.texture(MTLSizeMake(1, 1, 1), MTLPixelFormatRGBA32Float, sampled_usage, std::as_bytes(std::span{&value, 1U}));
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

auto field_program_bytes(std::uint32_t count) -> std::vector<std::byte> {
    const std::uint32_t shapes = std::max(1U, count);
    const rasm_metal_field_program_parameters header{.count = (2U * shapes) - 1U, .depth = 4U};
    const auto instructions = std::views::indices(shapes) | std::views::transform([](std::uint32_t idx) {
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
    return record_bytes(header, concat_records(instructions));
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
