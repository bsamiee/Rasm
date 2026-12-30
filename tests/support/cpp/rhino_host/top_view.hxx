#pragma once

#include <opennurbs.h>
#include <rhinoSdkViewport.h>

#include <array>
#include <cstddef>
#include <cstdint>
#include <optional>
#include <span>

#include "rhino/buffers.h"
#include "rhino/viewport/depth.h"

namespace test {

// --- [TYPES] ---------------------------------------------------------------------------

struct Depth_image {
    std::span<double> depths;
    std::span<std::uint32_t> ids;
    std::uint32_t width;
    std::uint32_t workers;
    std::uint32_t bands_per_worker;

    auto band(std::uint32_t top, std::uint32_t rows, rhino_cancellation cancellation = {}) const -> rhino_depth_request {
        const auto first = std::size_t{top} * width;
        const auto count = std::size_t{rows} * width;
        return {
            .area = {.y = static_cast<int>(top), .width = static_cast<int>(width), .height = static_cast<int>(rows)},
            .comparison = rhino_depth_comparison_nearer,
            .facing = rhino_depth_facing_both,
            .depths = depths.subspan(first, count).data(),
            .ids = ids.subspan(first, count).data(),
            .count = count,
            .cancellation = cancellation,
            .workers = workers,
            .bands_per_worker = bands_per_worker
        };
    }
};

struct Top_view {
    std::array<int, 2> port;
    double pixels_per_unit;
    double eye;
    std::array<double, 2> depth;

    auto projection() const -> std::optional<ON_Viewport> {
        const auto& [width, height] = port;
        const auto& [near_depth, far_depth] = depth;
        const double half_width = 0.5 * width / pixels_per_unit;
        const double half_height = 0.5 * height / pixels_per_unit;
        ON_Viewport camera = ON_Viewport::DefaultTopViewYUp;
        const bool valid = camera.SetCameraLocation(ON_3dPoint{0.0, 0.0, eye}) && camera.SetFrustum(-half_width, half_width, -half_height, half_height, near_depth, far_depth)
                           && camera.SetScreenPort(0, width, height, 0) && camera.IsValid();
        return valid ? std::optional{camera} : std::nullopt;
    }

    auto bind(CRhinoViewport& viewport) const -> bool {
        const auto camera = projection();
        const auto& [width, height] = port;
        const auto size = [&] {
            viewport.SetScreenSize(width, height, true);
            return viewport.VP().IsValid();
        };
        return camera && viewport.SetVP(*camera, BOOL32{false}, BOOL32{false}) && size();
    }
};

}
