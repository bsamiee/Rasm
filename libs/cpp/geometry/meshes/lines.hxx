#pragma once

#include <embree4/rtcore_device.h>
#include <embree4/rtcore_scene.h>

#include <Eigen/Core>
#include <array>
#include <concepts>
#include <cstdint>
#include <expected>
#include <functional>
#include <limits>
#include <memory>
#include <optional>
#include <span>
#include <utility>
#include <vector>

#include "lines.h" // IWYU pragma: export
#include "scene.hxx"

namespace geometry::meshes {

// --- [TYPES] ---------------------------------------------------------------------------

struct Piece {
    mesh_segment segment{};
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
    std::unique_ptr<RTCSceneTy, std::constant_wrapper<rtcReleaseScene>> tree;

    auto from(std::uint32_t segment, const Eigen::Vector3f& point) const -> Nearest;

    auto near(const Eigen::Vector3f& point, float reach, const std::invocable<const Nearest&, float> auto& visit) const -> void {
        each_near(*tree, point, reach, [&](std::uint32_t, std::uint32_t segment, float radius) { return std::invoke(visit, from(segment, point), radius); });
    }

    auto nearest(const Eigen::Vector3f& point, const Eigen::Vector3f& facing, float reach, std::uint32_t guess) const -> std::optional<Nearest>;
    auto place(const Nearest& found) const -> Eigen::Vector3f;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto strung(std::span<const Piece> pieces, const Progress& progress) -> std::expected<std::unique_ptr<mesh_lines>, mesh_status>;

}

struct mesh_lines : geometry::meshes::Lines {};
