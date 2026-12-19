#pragma once

#include <array>
#include <concepts>
#include <cstddef>
#include <cstdint>
#include <functional>
#include <ranges>
#include <vector>

#include "../image.hpp"

extern "C" {
#include "graphics/shading/projections.h"
}

namespace imaging {

// --- [MODELS] --------------------------------------------------------------------------

struct Surface {
    static constexpr float pitch = 0.1F;

    MTLSize extent{};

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
    auto texels(Field field) const -> std::vector<std::array<float, 4>> {
        return std::views::indices(extent.width * extent.height)
               | std::views::transform([&](std::size_t at) { return std::invoke(field, x(at % extent.width), y(at / extent.width)); })
               | std::ranges::to<std::vector>();
    }
};

}
