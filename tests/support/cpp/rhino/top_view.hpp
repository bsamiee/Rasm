#pragma once

#include <array>
#include <optional>

namespace test {

// --- [MODELS] --------------------------------------------------------------------------

struct Top_view {
    std::array<int, 2> port;
    double pixels_per_unit;
    double eye;
    std::array<double, 2> depth;

    auto projection() const -> std::optional<ON_Viewport> {
        const double half_width = port[0] / (2.0 * pixels_per_unit);
        const double half_height = port[1] / (2.0 * pixels_per_unit);
        ON_Viewport camera;
        const bool set = camera.SetProjection(ON::parallel_view) && camera.SetCameraLocation(ON_3dPoint{0.0, 0.0, eye}) && camera.SetCameraDirection(-ON_3dVector::ZAxis)
                         && camera.SetCameraUp(ON_3dVector::YAxis) && camera.SetFrustum(-half_width, half_width, -half_height, half_height, depth[0], depth[1])
                         && camera.SetScreenPort(0, port[0], port[1], 0, 0, 1);
        return set ? std::optional{camera} : std::nullopt;
    }

    auto bind(CRhinoViewport& viewport) const -> bool {
        const auto camera = projection();
        const bool bound = camera && viewport.SetVP(*camera, BOOL32{false}, BOOL32{false});
        viewport.SetScreenSize(port[0], port[1], true);
        return bound && viewport.VP().IsValid();
    }
};

}
