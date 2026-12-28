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

struct Lines {
    std::vector<mesh_segment> segments;
    std::vector<std::array<Eigen::Vector3f, 2>> facings;
    std::unique_ptr<RTCDeviceTy, std::constant_wrapper<rtcReleaseDevice>> device;
    std::unique_ptr<RTCSceneTy, std::constant_wrapper<rtcReleaseScene>> tree;

    explicit Lines(const std::vector<Piece>& pieces);
    Lines(Lines&&) = delete;
    auto operator=(Lines&&) -> Lines& = delete;

    auto from(std::uint32_t segment, const Eigen::Vector3f& point) const -> Nearest;
    auto near(const Eigen::Vector3f& point, float reach, const std::function<float(const Nearest&, float)>& visit) const -> void;
    auto nearest(const Eigen::Vector3f& point, const Eigen::Vector3f& facing, float reach) const -> std::optional<Nearest>;
    auto place(const Nearest& found) const -> Eigen::Vector3f;
};

}

struct mesh_lines : geometry::meshes::Lines {
    using Lines::Lines;
};
