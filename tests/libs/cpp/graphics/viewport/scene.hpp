#pragma once

#import <Metal/MTLPixelFormat.h>
#import <Metal/MTLTexture.h>

#include <array>
#include <concepts>
#include <cstdint>
#include <functional>
#include <ranges>
#include <span>
#include <vector>

#include "graphics/imaging/surface.hpp"
#include "metal/image.hpp"
#include "metal/operation.hpp"

extern "C" {
#include "graphics/shading/camera.h"
#include "graphics/viewport/view.h"
}

namespace imaging {

// --- [TYPES] ---------------------------------------------------------------------------

struct Scene {
    const Image& image;
    test::metal::Operation_stage stage{static_cast<std::uint32_t>(image.extent.width), static_cast<std::uint32_t>(image.extent.height)};

    auto surface() const -> Surface { return {.image = image}; }

    auto camera() const -> shading_camera_view { return {.camera = surface().camera(), .depth = {.scale = 1}, .jitter = {}}; }

    auto plane(std::uint32_t role, std::regular_invocable<float, float> auto field) const -> test::metal::Supplied { return {.role = role, .object = surface().plane(field)}; }

    auto even(std::uint32_t role, std::array<float, 4> color) const -> test::metal::Supplied { return {.role = role, .object = image.solid(color, image.extent.width, image.extent.height)}; }

    auto placed(std::regular_invocable<float, float> auto height, std::uint32_t role = viewport_surface_role_positions) const -> test::metal::Supplied {
        return {.role = role, .object = surface().positions(height)};
    }

    auto flat(float height = -10) const -> test::metal::Supplied {
        return placed([height](float, float) { return height; });
    }

    auto seen(std::regular_invocable<float, float> auto height) const -> test::metal::Supplied {
        return plane(viewport_surface_role_depths, [&](float x, float y) { return std::array{-height(x, y), 0.0F, 0.0F, 1.0F}; });
    }

    auto turned(std::regular_invocable<float, float> auto normal) const -> test::metal::Supplied { return plane(viewport_surface_role_normals, normal); }

    auto named(std::regular_invocable<NSUInteger, NSUInteger> auto identity) const -> test::metal::Supplied {
        const auto packed = std::views::indices(image.extent.width * image.extent.height) | std::views::transform([&](NSUInteger at) {
            const simd_uint2 held = viewport_identity_packed(std::invoke(identity, at % image.extent.width, at / image.extent.width));
            return std::array{held.x, held.y};
        }) | std::ranges::to<std::vector>();
        return {.role = viewport_surface_role_identities, .object = checked(image.gpu.texture(image.extent, MTLPixelFormatRG32Uint, MTLTextureUsageShaderRead, std::as_bytes(std::span{packed})))};
    }
};

}
