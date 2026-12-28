#include "erosion.hpp"

#include <simd/simd.h>

#include <algorithm>
#include <array>
#include <bit>
#include <cmath>
#include <ranges>
#include <utility>
#include <vector>

#include "graphics/imaging/relief/transport.h"

using graphics::scheduling::required;

namespace graphics::materials {

namespace {

// --- [VALUES] --------------------------------------------------------------------------

constexpr auto coarsest_side = 64U;

}

// --- [OPERATIONS] ----------------------------------------------------------------------

auto erode(Recorder& recorder, const material_given& given, id<MTLTexture> relief, id<MTLTexture> _Nullable sky, const Relief_erosion& stated) -> Erosion_maps {
    const auto& domain = recorder.domain.relief;
    const auto raster = recorder.domain.raster;
    const auto mesh = borrowed(given.mesh);
    const id<MTLTexture> hardness = borrowed(given.hardness);
    const id<MTLTexture> supply = borrowed(given.supply);
    const auto openness = [&] {
        constexpr MTLTextureSwizzleChannels channels{.alpha = MTLTextureSwizzleBlue};
        return required(levels_of(mesh, 0U, 1U, channels), nil, "the mesh has no view of sky openness");
    };
    const id<MTLTexture> exposure = sky == nil && mesh != nil ? recorder.storing.kept(openness) : sky;
    const auto shorter = std::min(raster.width, raster.height);
    const auto levels = static_cast<std::size_t>(std::bit_width(std::max(1UZ, shorter / coarsest_side)));
    const auto texel = std::sqrt(domain.texel_size.x * domain.texel_size.y);
    const auto smoothed = std::min(levels - 1U, static_cast<std::size_t>(std::log2(std::max(1.0F, stated.scale / texel))));
    const bool windy = simd_length_squared(simd_make_float2(stated.wind.x, stated.wind.y)) > 0.0F;
    const auto sized = [&](MTLPixelFormat format, std::size_t level) { return recorder.image(format, MTLSizeMake(std::max(1UZ, raster.width >> level), std::max(1UZ, raster.height >> level), 1U)); };
    const auto spread = [&](std::size_t level) {
        const auto ratio = [level](std::size_t length) { return static_cast<float>(length) / static_cast<float>(std::max(1UZ, length >> level)); };
        return Relief_domain{.texel_size = {domain.texel_size.x * ratio(raster.width), domain.texel_size.y * ratio(raster.height)}, .across = domain.across, .down = domain.down};
    };
    const id<MTLTexture> runoff = sized(MTLPixelFormatRG16Float, smoothed);
    const auto settled = [&](id<MTLTexture> _Nullable coarse, std::size_t level) {
        const auto steps = stated.steps > 0U ? std::size_t{stated.steps} : std::max(1UZ, (shorter >> level) / 16U);
        const std::array grounds{sized(MTLPixelFormatRGBA32Float, level), sized(MTLPixelFormatRGBA32Float, level)};
        const id<MTLTexture> shares = sized(MTLPixelFormatRGBA16Float, level);
        const auto over = spread(level);
        const id<MTLTexture> winds = windy ? recorder.relief("erosion_wind", {sized(MTLPixelFormatR16Float, level), levels_of(relief, level, relief.mipmapLevelCount - level)}, stated, over) : nil;
        const auto stepped = [&](id<MTLTexture> held, std::size_t step) {
            const id<MTLTexture> taken = recorder.relief("erosion_shares", {shares, held, winds}, stated, over);
            return recorder.relief("erosion_step", {grounds[(step + 1U) % 2U], held, taken, hardness, supply, exposure, level == smoothed ? runoff : nil, winds}, stated, over);
        };
        return std::ranges::fold_left(std::views::indices(steps), recorder.relief("erosion_begin", {grounds[0], relief, coarse}, stated, over), stepped);
    };
    const auto ground = std::ranges::fold_left(std::views::iota(smoothed, levels) | std::views::reverse, id<MTLTexture>{nil}, settled);
    return {.ground = smoothed > 0U ? recorder.relief("erosion_begin", {sized(MTLPixelFormatRGBA32Float, 0U), relief, ground}, stated) : ground, .runoff = runoff};
}

auto erosion_bytes(const Domain& domain, const Relief_erosion& stated) -> Held_bytes {
    constexpr auto pyramid_share = 4.0 / 3.0;
    constexpr auto shares = 4.0 * sizeof(std::uint16_t);
    const auto scaled = std::max(1.0, static_cast<double>(stated.scale / domain.relief.texel_size.x));
    const auto coarse = 1.0 / std::exp2(2.0 * std::floor(std::log2(scaled)));
    return {.kept = sizeof(simd_float4) + coarse * sizeof(std::uint32_t), .working = coarse * pyramid_share * (2.0 * sizeof(simd_float4) + shares + sizeof(std::uint16_t))};
}

auto transport(Recorder& recorder, id<MTLTexture> relief, id<MTLTexture> taken, const material_wash& wash, const Relief_domain& measured) -> id<MTLTexture> {
    constexpr auto sources = std::size_t{relief_planes};
    const auto extent = MTLSizeMake(relief.width, relief.height, 1U);
    const id<MTLTexture> flow = recorder.relief("relief_downslope", {recorder.image(MTLPixelFormatRG16Float, extent), relief}, wash.slope, measured);
    std::vector<id<MTLTexture> _Nullable> textures(2U * sources + 1U, nil);
    textures[0] = recorder.image(taken.pixelFormat, extent);
    textures[sources] = taken;
    textures[2U * sources] = flow;
    auto path = wash.path;
    path.channel = wash.lane;
    path.steps = path.steps > 0U ? path.steps : relief_directions;
    return recorder.relief("relief_transport", std::move(textures), path, measured);
}

}
