#pragma once

#include <objc/NSObjCRuntime.h>
#include <objc/objc.h>

#include <array>
#include <concepts>
#include <cstdint>
#include <functional>

#include "graphics/shading/sampling.h"
#include "metal/image.hpp"

extern "C" {
#include "graphics/shading/projections.h"
}

namespace imaging {

// --- [TYPES] ---------------------------------------------------------------------------

struct Surface {
    Image image;
    float pitch = 0.1F;

    auto x(NSUInteger column) const -> float { return (static_cast<float>(column) + 0.5F - static_cast<float>(image.extent.width) / 2) * pitch; }

    auto camera() const -> metal_camera_parameters {
        const auto extent = image.extent;
        return {
            .view_to_world = {.rows = {{1, 0, 0, 0}, {0, 1, 0, 0}, {0, 0, 1, 0}, {0, 0, 0, 1}}},
            .lens = {
                .kind = metal_projection_code_orthographic,
                .upright = 1,
                .width = static_cast<std::uint32_t>(extent.width),
                .height = static_cast<std::uint32_t>(extent.height),
                .across = metal_wrap_mode_code_clamp,
                .down = metal_wrap_mode_code_clamp,
                .center = {},
                .size = {static_cast<float>(extent.width) * pitch, static_cast<float>(extent.height) * pitch},
                .has_distortion = 0,
                .distortion = {},
                .sweep = 0,
                .focal_ratio = 0,
                .panini = {},
                .alpha = 0
            }
        };
    }

    template <typename Field>
        requires std::regular_invocable<Field&, float, float>
    auto plane(Field field) const -> id<MTLTexture> {
        return image.plane(image.extent.width, image.extent.height, [&](NSUInteger column, NSUInteger row) {
            const float y = (static_cast<float>(image.extent.height) / 2 - static_cast<float>(row) - 0.5F) * pitch;
            return std::invoke(field, x(column), y);
        });
    }

    template <typename Height>
        requires std::regular_invocable<Height&, float, float>
    auto positions(Height height) const -> id<MTLTexture> {
        return plane([&](float x, float y) { return std::array{x, y, std::invoke(height, x, y), 1.0F}; });
    }
};

}
