#pragma once

#include <boost/scope/scope_exit.hpp>
#include <opennurbs.h>
#include <rhinoSdkMeshObject.h>

#include <array>
#include <expected>
#include <functional>
#include <memory>
#include <ranges>
#include <utility>

namespace test {

// --- [OPERATIONS] ----------------------------------------------------------------------

auto claim_rhino() -> bool;

inline auto box_corners(const ON_BoundingBox& box) -> std::array<ON_3dPoint, 8> {
    return {box.Corner(0, 0, 0), box.Corner(1, 0, 0), box.Corner(1, 1, 0), box.Corner(0, 1, 0), box.Corner(0, 0, 1), box.Corner(1, 0, 1), box.Corner(1, 1, 1), box.Corner(0, 1, 1)};
}

inline auto box_mesh(const ON_BoundingBox& box) -> std::unique_ptr<ON_Mesh> {
    auto corners = box_corners(box);
    return std::unique_ptr<ON_Mesh>{RhinoMeshBox(corners.data(), 1, 1, 1)};
}

inline auto cage_indices(const ON_NurbsCage& cage) {
    const auto& [r, s, _] = cage.m_cv_count;
    return std::views::indices(cage.CVCount()) | std::views::transform([r, s](int index) { return std::array{index % r, index / r % s, index / r / s}; });
}

// --- [TYPES] ---------------------------------------------------------------------------

class Geometry_kernel {
    Geometry_kernel() noexcept = default;

    static auto release() noexcept -> void;
    boost::scope::scope_exit<std::constant_wrapper<release>> ownership_{std::cw<release>};

public:
    static auto open() -> std::expected<Geometry_kernel, int>;
};

}
