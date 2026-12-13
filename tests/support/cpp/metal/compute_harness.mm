#include "metal/compute_harness.hpp"

#include <algorithm>
#include <ranges>

#include "catch2/matchers.hpp"

namespace rasm::test::metal {

// --- [OPERATIONS] ----------------------------------------------------------------------

auto rgba32f_pass(const Compute_harness& harness, std::string_view entry, MTLSize extent, std::span<const Buffer_binding> buffers, std::span<const std::array<float, 4>> input_pixels)
    -> std::vector<std::array<float, 4>> {
    constexpr auto format = MTLPixelFormatRGBA32Float;
    const id<MTLTexture> output = checked(harness.texture(extent, format, MTLTextureUsageShaderWrite));
    const id<MTLTexture> input = input_pixels.empty() ? nil : checked(harness.texture(extent, format, MTLTextureUsageShaderRead, std::as_bytes(input_pixels)));
    const std::array textures{Texture_binding{.index = 0, .texture = output}, Texture_binding{.index = 1, .texture = input}};
    const auto active = std::span{textures}.first(input_pixels.empty() ? 1UZ : textures.size());
    const auto dispatched = harness.dispatch(entry, extent, buffers, std::nullopt, active);
    INFO(dispatched.error_or(Compute_error{}).detail);
    REQUIRE_THAT(dispatched, expected_value());
    return checked(harness.read_texture<std::array<float, 4>>(output, format));
}

auto assert_pixels(std::span<const std::array<float, 4>> actual, std::span<const std::array<float, 4>> expected, double tolerance) -> void {
    REQUIRE(actual.size() == expected.size());
    std::ranges::for_each(std::views::zip(std::views::indices(actual.size()), actual, expected), [tolerance](const auto& pair) {
        const auto& [index, received, wanted] = pair;
        CAPTURE(index);
        CHECK_THAT(received, approx_vec(wanted, tolerance, 0.0));
    });
}

}
