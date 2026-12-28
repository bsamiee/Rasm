#pragma once

#include <embree4/rtcore.h>

#include <Eigen/Core>
#include <array>
#include <cstdint>
#include <functional>
#include <limits>
#include <memory>
#include <optional>
#include <utility>
#include <vector>

#include "lines.h"
#include "scene.hpp"

namespace geometry::meshes {

// --- [TYPES] ---------------------------------------------------------------------------

struct Piece {
    mesh_segment segment;
    std::array<Eigen::Vector3f, 2> facings;
};

struct Nearest {
    std::uint32_t segment{};
    float share{};
    float distance{std::numeric_limits<float>::infinity()};
    float outside{std::numeric_limits<float>::infinity()};
};

}

struct mesh_lines {
    std::vector<mesh_segment> segments;
    std::vector<std::array<Eigen::Vector3f, 2>> facings;
    std::unique_ptr<RTCDeviceTy, std::constant_wrapper<rtcReleaseDevice>> device;
    std::unique_ptr<RTCSceneTy, std::constant_wrapper<rtcReleaseScene>> tree;

    explicit mesh_lines(const std::vector<geometry::meshes::Piece>& pieces);
    mesh_lines(mesh_lines&&) = delete;
    auto operator=(mesh_lines&&) -> mesh_lines& = delete;

    auto from(std::uint32_t segment, const Eigen::Vector3f& point) const -> geometry::meshes::Nearest;
    auto near(const Eigen::Vector3f& point, float reach, const std::function<float(const geometry::meshes::Nearest&, float)>& visit) const -> void;
    auto nearest(const Eigen::Vector3f& point, const Eigen::Vector3f& facing, float reach) const -> std::optional<geometry::meshes::Nearest>;
    auto place(const geometry::meshes::Nearest& found) const -> Eigen::Vector3f;
};
