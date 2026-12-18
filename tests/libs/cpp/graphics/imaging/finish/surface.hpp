#pragma once

#include <array>
#include <cstddef>
#include <cstdint>
#include <ranges>
#include <vector>

#include "../image.hpp"

extern "C" {
#include "graphics/shading/projections.h"
}

namespace imaging {

// --- [MODELS] --------------------------------------------------------------------------

struct Surface {
    MTLSize extent{};
    float pitch = 0.1F;

    auto x(std::size_t column) const -> float { return (static_cast<float>(column) + 0.5F - static_cast<float>(extent.width) / 2) * pitch; }

    auto y(std::size_t row) const -> float { return (static_cast<float>(extent.height) / 2 - static_cast<float>(row) - 0.5F) * pitch; }

    auto camera() const -> metal_camera_parameters {
        return {
            .view_to_world = {.rows = {{1, 0, 0, 0}, {0, 1, 0, 0}, {0, 0, 1, 0}, {0, 0, 0, 1}}},
            .lens = {
                .kind = metal_projection_code_orthographic,
                .upright = 1,
                .width = static_cast<std::uint32_t>(extent.width),
                .height = static_cast<std::uint32_t>(extent.height),
                .across = metal_wrap_mode_code_clamp,
                .down = metal_wrap_mode_code_clamp,
                .center = {0, 0},
                .size = {static_cast<float>(extent.width) * pitch, static_cast<float>(extent.height) * pitch},
                .has_distortion = 0,
                .distortion = {.k1 = 0, .k2 = 0, .p1 = 0, .p2 = 0, .k3 = 0, .fold = 0},
                .sweep = 0,
                .focal_ratio = 0,
                .panini = {0, 0},
                .alpha = 0
            }
        };
    }

    template <typename Field>
    auto texels(Field field) const -> std::vector<std::array<float, 4>> {
        return std::views::indices(extent.height * extent.width)
               | std::views::transform([&](const std::size_t at) { return field(x(at % extent.width), y(at / extent.width)); })
               | std::ranges::to<std::vector>();
    }
};

}
