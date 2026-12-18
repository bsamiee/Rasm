#pragma once

#include <algorithm>
#include <array>
#include <cmath>
#include <optional>

namespace test {

// --- [MODELS] --------------------------------------------------------------------------

struct Top_view {
    std::array<int, 2> port;
    double pixels_per_unit;
    double eye;
    std::array<double, 2> depth;

    auto projection() const -> std::optional<ON_Viewport> {
        const auto [width, height] = port;
        const auto [near_depth, far_depth] = depth;
        const ON_3dPoint location{0.0, 0.0, eye};
        const auto build = [&] -> std::optional<ON_Viewport> {
            const double center_x = 0.5 * width;
            const double center_y = 0.5 * height;
            const double half_width = center_x / pixels_per_unit;
            const double half_height = center_y / pixels_per_unit;
            ON_Viewport camera = ON_Viewport::DefaultTopViewYUp;
            ON_Xform screen;
            ON_Line ray;
            const bool valid = camera.SetCameraLocation(location) && camera.SetFrustum(-half_width, half_width, -half_height, half_height, near_depth, far_depth)
                               && camera.SetScreenPort(0, width, height, 0) && camera.GetXform(ON::world_cs, ON::screen_cs, screen) && screen.IsValid()
                               && camera.GetFrustumLine(center_x, center_y, ray) && ray.IsValid();
            return valid ? std::optional{camera} : std::nullopt;
        };
        const bool valid = width > 0 && height > 0 && std::isfinite(pixels_per_unit) && pixels_per_unit > 0.0 && ON_Viewport::IsValidCameraLocation(location) && 0.0 < near_depth
                           && near_depth < far_depth && std::isfinite(far_depth);
        return valid ? build() : std::nullopt;
    }

    auto bind(CRhinoViewport& viewport) const -> bool {
        const auto camera = projection();
        const bool installed = camera && viewport.SetVP(*camera, BOOL32{false}, BOOL32{false});
        const auto [width, height] = port;
        std::ranges::for_each(installed ? std::optional<CRhinoViewport&>{viewport} : std::nullopt, [&](CRhinoViewport& held) { held.SetScreenSize(width, height, true); });
        return installed && viewport.VP().IsValid();
    }
};

}
