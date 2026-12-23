#include "surfaces.hpp"

#import <Metal/Metal.h>

#include <algorithm>
#include <array>
#include <bit>
#include <cmath>
#include <concepts>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <functional>
#include <initializer_list>
#include <numbers>
#include <ranges>
#include <span>
#include <string>
#include <tuple>
#include <utility>
#include <vector>

#include "bench/deterministic_lcg.hpp"
#include "metal/compute.hpp"
#include "metal/runner.hpp"

extern "C" {
#include "graphics/imaging/analysis/sorting.h"
#include "graphics/shading/fields.h"
#include "graphics/shading/primitives.h"
}

namespace bench::imaging {

namespace {

// --- [TYPES] ---------------------------------------------------------------------------

struct Texel_at {
    std::size_t column;
    std::size_t row;
    float across;
    float down;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

template <typename Channel>
auto generated(Extent extent, std::invocable<const Texel_at&> auto texel) -> std::vector<std::array<Channel, 4>> {
    std::vector<std::array<Channel, 4>> pixels;
    pixels.reserve(extent.pixels());
    std::ranges::for_each(std::views::indices(extent.pixels()), [&](std::size_t at) {
        const std::size_t column = at % extent.width;
        const std::size_t row = at / extent.width;
        const Texel_at point{
            .column = column, .row = row, .across = static_cast<float>(column) / static_cast<float>(extent.width), .down = static_cast<float>(row) / static_cast<float>(extent.height)
        };
        pixels.push_back(std::apply([](auto... channel) static { return std::array{static_cast<Channel>(channel)...}; }, std::invoke(texel, point)));
    });
    return pixels;
}

template <typename Channel>
auto pixels_of(Extent extent, std::uint32_t frame, Content content, metal_pixel_alpha encoding) -> std::vector<std::array<Channel, 4>> {
    const auto shift = static_cast<float>(frame);
    switch (content) {
    case Content::natural: {
        Deterministic_lcg lcg{imaging_seed ^ (frame * 0x9E37'79B9U) ^ (extent.width * 31U) ^ extent.height};
        const std::array phases{lcg.next_unit() * 2.0 * std::numbers::pi, lcg.next_unit() * 2.0 * std::numbers::pi, lcg.next_unit() * 2.0 * std::numbers::pi};
        return generated<Channel>(extent, [&](const Texel_at& at) {
            const auto channel = [&](std::size_t plane) {
                const double wave = 0.5 + (0.4 * std::sin((static_cast<double>(at.across) * (7.0 + static_cast<double>(plane))) + (static_cast<double>(at.down) * 5.0) + phases[plane]));
                return static_cast<float>(std::max(0.0, wave + (lcg.next_signed_unit() * 0.05)));
            };
            const std::array rgb{channel(0U), channel(1U), channel(2U)};
            const float boost = lcg.next_unit() < 0.002 ? 8.0F : 1.0F;
            const float alpha = encoding == metal_pixel_alpha_opaque ? 1.0F : 0.35F + (0.65F * std::clamp(rgb[0], 0.0F, 1.0F));
            const float scale = encoding == metal_pixel_alpha_premultiplied ? boost * alpha : boost;
            return std::array{rgb[0] * scale, rgb[1] * scale, rgb[2] * scale, alpha};
        });
    }
    case Content::flat: {
        const auto level = static_cast<Channel>(0.25F * (shift + 1.0F));
        return std::vector(extent.pixels(), std::array{level, level, level, static_cast<Channel>(1)});
    }
    case Content::depth:
        return generated<Channel>(extent, [bias = 1.0F + (0.35F * shift), center = 1.0F + (0.2F * shift)](const Texel_at& at) {
            const float radius_squared = std::pow((at.across * 2.0F) - center, 2.0F) + std::pow((at.down * 2.0F) - 1.0F, 2.0F);
            const float depth = radius_squared < 0.36F ? (2.0F * bias) + (1.5F * radius_squared) : (12.0F * bias) + (4.0F * at.down);
            return std::array{depth, depth, depth, 1.0F};
        });
    case Content::normals:
        return generated<Channel>(extent, [twist = 0.25F * (shift + 1.0F), fold = (extent.width / 2UZ) + (frame * 19UZ)](const Texel_at& at) {
            const float sign = at.column >= fold ? -1.0F : 1.0F;
            const std::array normal{sign * std::sin((at.across * 2.0F - 1.0F) * std::numbers::pi_v<float> + twist), std::cos((at.down * 2.0F - 1.0F) * std::numbers::pi_v<float> - twist), 1.25F};
            const float inverse = 1.0F / std::hypot(normal[0], normal[1], normal[2]);
            return std::array{normal[0] * inverse, normal[1] * inverse, normal[2] * inverse, 1.0F};
        });
    case Content::identities:
        return generated<Channel>(extent, [frame](const Texel_at& at) {
            const auto tile_x = (at.column + frame * 11UZ) / 32U;
            const auto tile_y = (at.row + frame * 7UZ) / 32U;
            const auto id = static_cast<float>((tile_x * 13U + tile_y * 29U + (frame + 1UZ) * 7U) % 19U + 1U);
            return std::array{id, id * 0.5F, 0.0F, 1.0F};
        });
    }
    __builtin_verbose_trap("Imaging benchmark", "unknown image content");
}

constexpr auto padded_size(std::size_t bytes) noexcept -> std::size_t {
    constexpr auto alignment = sizeof(metal_step_header);
    return bytes + (alignment - bytes % alignment) % alignment;
}

auto record_parts(std::span<const std::byte> body, std::span<const std::byte> trailing = {}) {
    const auto body_size = padded_size(body.size());
    const auto trailing_size = padded_size(trailing.size());
    const metal_step_header header{.stride = static_cast<std::uint32_t>(sizeof(metal_step_header) + body_size + trailing_size), .reserved = {}};
    return std::views::concat(std::bit_cast<std::array<std::byte, sizeof(header)>>(header),
        body,
        std::views::repeat(std::byte{}, body_size - body.size()),
        trailing,
        std::views::repeat(std::byte{}, trailing_size - trailing.size()));
}

}

auto image_of(const test::metal::Compute_harness& harness, Extent extent, std::uint32_t frame, Content content, metal_pixel_alpha alpha, Sample_storage storage)
    -> std::expected<id<MTLTexture>, test::metal::Compute_error> {
    switch (storage) {
    case Sample_storage::float32:
        return texels_of(harness, extent.size(), pixels_of<float>(extent, frame, content, alpha));
    case Sample_storage::float16: {
        const auto pixels = pixels_of<_Float16>(extent, frame, content, alpha);
        return harness.texture(extent.size(), MTLPixelFormatRGBA16Float, sampled_usage, std::as_bytes(std::span{pixels}));
    }
    }
    std::unreachable();
}

auto r32_plane_of(const test::metal::Compute_harness& harness, Extent extent, std::uint32_t frame, float scale) -> std::expected<id<MTLTexture>, test::metal::Compute_error> {
    Deterministic_lcg lcg{imaging_seed ^ (frame * 0x85EB'CA6BU) ^ extent.width ^ extent.height};
    std::vector<float> values(extent.pixels());
    std::ranges::generate(values, [&] { return scale * static_cast<float>(0.25 + (0.75 * lcg.next_unit())); });
    return harness.texture(extent.size(), MTLPixelFormatR32Float, sampled_usage, std::as_bytes(std::span{values}));
}

auto plane_of(const test::metal::Compute_harness& harness, Extent extent, MTLPixelFormat format, MTLTextureUsage usage) -> std::expected<id<MTLTexture>, test::metal::Compute_error> {
    return harness.texture(extent.size(), format, usage);
}

auto ramp_of(const test::metal::Compute_harness& harness, std::uint32_t count, std::uint32_t frame) -> std::expected<id<MTLTexture>, test::metal::Compute_error> {
    const float phase = 0.15F * static_cast<float>(frame);
    const auto entries = std::views::indices(count) | std::views::transform([last = static_cast<float>(std::max(2U, count) - 1U), phase](std::uint32_t at) {
        const float pos = static_cast<float>(at) / last;
        return std::array{std::clamp(pos + phase, 0.0F, 1.0F), 0.5F + (0.4F * std::sin((pos * 6.283F) + phase)), 1.0F - (0.7F * pos), 1.0F};
    }) | std::ranges::to<std::vector>();
    return texels_of(harness, MTLSizeMake(count, 1, 1), entries);
}

auto texels_of(const test::metal::Compute_harness& harness, MTLSize size, std::span<const std::array<float, 4>> values) -> std::expected<id<MTLTexture>, test::metal::Compute_error> {
    return harness.texture(size, MTLPixelFormatRGBA32Float, sampled_usage, std::as_bytes(values));
}

auto texel_of(const test::metal::Compute_harness& harness, std::array<float, 4> value) -> std::expected<id<MTLTexture>, test::metal::Compute_error> {
    return texels_of(harness, MTLSizeMake(1, 1, 1), std::views::single(value));
}

auto kernel(test::metal::Dispatch shape, Extent grid, id<MTLTexture> _Nonnull into, std::initializer_list<id<MTLTexture>> reading, std::initializer_list<id<MTLBuffer>> buffers)
    -> test::metal::Dispatch {
    shape.grid = grid.size();
    const auto textures = std::views::concat(std::views::single(into), reading);
    shape.textures.insert_range(shape.textures.begin(),
        std::views::zip_transform(
            [](NSUInteger index, id<MTLTexture> texture) { return test::metal::Texture_binding{.index = index, .texture = texture}; }, std::views::indices(textures.size()), textures));
    shape.buffers.insert_range(shape.buffers.begin(),
        std::views::zip_transform([](NSUInteger index, id<MTLBuffer> buffer) { return test::metal::Buffer_binding{.index = index, .buffer = buffer}; }, std::views::indices(buffers.size()), buffers));
    return shape;
}

auto generator_of(const test::metal::Compute_harness& harness,
    Extent extent,
    test::metal::Dispatch shape,
    std::expected<id<MTLBuffer>, test::metal::Compute_error> first,
    std::expected<id<MTLBuffer>, test::metal::Compute_error> second,
    std::size_t passes) -> std::expected<Gpu_workload, test::metal::Compute_error> {
    return lift(
        [&](id<MTLBuffer> opening, id<MTLBuffer> closing, id<MTLTexture> output) {
            return workload_of(
                extent, output, extent.pixels() * texel_bytes, passes, std::array{opening, closing}, [&](id<MTLBuffer> settings) { return kernel(shape, extent, output, {}, {settings}); });
        },
        std::move(first),
        std::move(second),
        plane_of(harness, extent, MTLPixelFormatRGBA32Float));
}

auto filter_of(const test::metal::Compute_harness& harness, Extent extent, test::metal::Dispatch shape, Filter_spec spec) -> std::expected<Gpu_workload, test::metal::Compute_error> {
    return plane_of(harness, extent, MTLPixelFormatRGBA32Float).and_then([&](id<MTLTexture> output) {
        return sampled_workload(harness, extent, output, extent.pixels() * texel_bytes, spec, [&](id<MTLTexture> source) { return kernel(shape, extent, output, {source}); });
    });
}

auto stitched_of(const test::metal::Compute_harness& harness, Extent extent, std::span<const Program_step> steps, Filter_spec spec) -> std::expected<Gpu_workload, test::metal::Compute_error> {
    const auto records = steps | std::views::transform(&Program_step::record) | std::views::join | std::ranges::to<std::vector>();
    return lift(
        [&](id<MTLBuffer> program, id<MTLBuffer> origin) {
            return filter_of(harness,
                extent,
                {.entry = "color_program",
                    .buffers = {{.index = 0, .buffer = program}, {.index = 1, .buffer = origin}},
                    .indirect_resources = steps | std::views::transform(&Program_step::reads) | std::views::join | std::ranges::to<std::vector>(),
                    .stitched = test::metal::Stitched_graph{.function_name = "color_run", .steps = steps | std::views::transform(&Program_step::function) | std::ranges::to<std::vector>()}},
                spec);
        },
        harness.upload(records),
        harness.upload(std::views::single(metal_grid_origin{})));
}

auto table_handle(id<MTLTexture> _Nonnull texture) noexcept -> metal_table_texture { return std::bit_cast<metal_table_texture>(texture.gpuResourceID); }

auto record_bytes(std::span<const std::byte> body, std::span<const std::byte> trailing) -> std::vector<std::byte> { return record_parts(body, trailing) | std::ranges::to<std::vector>(); }

auto sort_network_of(std::uint32_t width) -> std::vector<Row_sort_stage> {
    const auto levels = static_cast<std::uint32_t>(std::bit_width(std::max(width, 1U) - 1U));
    constexpr auto capacity = static_cast<std::uint32_t>(std::countr_zero(std::uint32_t{image_row_sort_threads}));
    const auto local = std::min(levels, capacity);
    const Row_sort_stage first{.block = local == 0U ? 1U : 2U, .step = static_cast<std::uint32_t>(local != 0U), .last = 1U << local};
    const auto merges = std::views::iota(local, levels) | std::views::transform([local](std::uint32_t level) {
        const auto block = 2U << level;
        return std::views::iota(local - 1U, level + 1U)
               | std::views::reverse
               | std::views::transform([block](std::uint32_t step) { return Row_sort_stage{.block = block, .step = 1U << step, .last = block}; });
    });
    return width == 0 ? std::vector<Row_sort_stage>{} : std::views::concat(std::views::single(first), merges | std::views::join) | std::ranges::to<std::vector<Row_sort_stage>>();
}

auto row_sort_passes(Extent sorted, id<MTLBuffer> _Nonnull network, std::size_t stages, id<MTLTexture> _Nonnull keys, std::array<id<MTLTexture>, 2> pair) -> std::vector<test::metal::Dispatch> {
    const auto group = MTLSizeMake(std::min<std::uint32_t>(std::bit_ceil(sorted.width), image_row_sort_threads), 1U, 1U);
    return std::views::indices(stages) | std::views::transform([&](std::size_t stage) {
        const auto source = stage == 0U ? keys : pair[(stage - 1U) % pair.size()];
        return kernel(
            {.entry = "image_row_sort", .buffers = {{.index = 0, .buffer = network, .offset = stage * sizeof(Row_sort_stage)}}, .threadgroup = group}, sorted, pair[stage % pair.size()], {source});
    }) | std::ranges::to<std::vector>();
}

auto field_program_of(std::uint32_t shapes) -> Field_program {
    const metal_field_program_parameters layout{.count = 2U * std::max(1U, shapes) - 1U, .depth = shapes > 1U ? 2U : 1U};
    std::vector<std::byte> steps;
    steps.reserve(layout.count * (sizeof(metal_step_header) + padded_size(sizeof(metal_field_instruction_parameters))));
    std::ranges::for_each(std::views::indices(layout.count), [&](std::uint32_t index) {
        constexpr std::array shapes_by_parity{metal_distance_field_code_box, metal_distance_field_code_ellipse};
        const auto shape = (index + 1U) / 2U;
        const auto combine = index != 0U && index % 2U == 0U;
        const float shift = -0.3F + (0.12F * static_cast<float>(shape));
        const metal_field_instruction_parameters instruction{
            .code = combine ? metal_distance_field_code_union : shapes_by_parity[shape % shapes_by_parity.size()],
            .frame = combine ? identity_frame() : metal_packed_float3x2{.rows = {{1.0F, 0.0F}, {0.0F, 1.0F}, {shift, -shift * 0.5F}}},
            .first = combine ? packed_float4{0.03F, 0.0F, 0.0F, 0.0F} : packed_float4{0.22F, 0.18F, 0.04F, 0.0F},
            .second = {}
        };
        steps.append_range(record_parts(std::as_bytes(std::span{&instruction, 1U})));
    });
    return {.layout = layout, .steps = std::move(steps)};
}

}
