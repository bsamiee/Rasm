#include "geometry/meshes/curvature.h"

#include <Eigen/Core>
#include <Eigen/Eigenvalues>
#include <algorithm>
#include <concepts>
#include <cstddef>
#include <cstdint>
#include <functional>
#include <limits>
#include <new>
#include <ranges>
#include <utility>
#include <vector>

namespace {

// --- [VALUES] --------------------------------------------------------------------------

constexpr auto fit_tolerance = static_cast<double>(std::numeric_limits<float>::epsilon());

// --- [TYPES] ---------------------------------------------------------------------------

struct Curvature_fit {
    Eigen::Matrix2d edge_covariance{Eigen::Matrix2d::Zero()};
    Eigen::Matrix2d normal_edge_covariance{Eigen::Matrix2d::Zero()};

    auto accumulate(const Eigen::Vector3d& normal, const Eigen::Vector3d& offset, const Eigen::Vector3d& normal_delta) const -> Curvature_fit {
        const Eigen::Vector3d tangent = normal.unitOrthogonal();
        const Eigen::Vector3d bitangent = normal.cross(tangent);
        const auto project = [&](const Eigen::Vector3d& vector) { return Eigen::Vector2d{tangent.dot(vector), bitangent.dot(vector)}; };
        const auto edge = project(offset);
        return edge.squaredNorm() > fit_tolerance * offset.squaredNorm()
                 ? Curvature_fit{.edge_covariance = edge_covariance + edge * edge.transpose(), .normal_edge_covariance = normal_edge_covariance + project(normal_delta) * edge.transpose()}
                 : *this;
    }

    auto principal_curvatures() const -> Eigen::Vector2f {
        Eigen::SelfAdjointEigenSolver<Eigen::Matrix2d> covariance;
        covariance.computeDirect(edge_covariance);
        const auto& variances = covariance.eigenvalues();
        const auto solve = [&] -> Eigen::Vector2f {
            const auto& axes = covariance.eigenvectors();
            const Eigen::Matrix2d cross_covariance = axes.transpose() * normal_edge_covariance * axes;
            const Eigen::Matrix2d sums = variances.replicate<1, 2>() + variances.transpose().replicate<2, 1>();
            const Eigen::Matrix2d shape_operator = (cross_covariance + cross_covariance.transpose()).cwiseQuotient(sums);
            const Eigen::Vector2d values = Eigen::SelfAdjointEigenSolver<Eigen::Matrix2d>{}.computeDirect(shape_operator, Eigen::EigenvaluesOnly).eigenvalues();
            constexpr auto limit = static_cast<double>(std::numeric_limits<float>::max());
            return values.reverse().cwiseMax(-limit).cwiseMin(limit).cast<float>();
        };
        return variances.x() > fit_tolerance * variances.y() ? solve() : Eigen::Vector2f{0.0F, 0.0F};
    }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

template <std::invocable Operation>
auto boundary(Operation operation) noexcept -> mesh_status try {
    return std::invoke(std::move(operation));
} catch (const std::bad_alloc&) {
    return mesh_status_out_of_memory;
} catch (...) {
    return mesh_status_failed;
}

auto estimate(Eigen::Map<const Eigen::Matrix3Xf> positions,
    Eigen::Map<const Eigen::Matrix3Xf> normals,
    Eigen::Map<const Eigen::Matrix<std::uint32_t, 2, Eigen::Dynamic>> edges,
    Eigen::Map<Eigen::Matrix2Xf> curvatures) -> mesh_status {
    const auto count = static_cast<std::size_t>(positions.cols());
    const auto fit = [&] {
        std::vector<Curvature_fit> fits(count);
        const auto usable = [&](std::uint32_t vertex) {
            return positions.col(vertex).allFinite() && normals.col(vertex).allFinite() && normals.col(vertex).cast<double>().squaredNorm() > 0.0;
        };
        const auto usable_edge = [&](Eigen::Index index) { return usable(edges(0, index)) && usable(edges(1, index)); };
        std::ranges::for_each(std::views::indices(edges.cols()) | std::views::filter(usable_edge), [&](Eigen::Index index) {
            const auto first = edges(0, index);
            const auto last = edges(1, index);
            const Eigen::Vector3d offset = positions.col(last).cast<double>() - positions.col(first).cast<double>();
            const Eigen::Vector3d start = normals.col(first).cast<double>().normalized();
            const Eigen::Vector3d end = normals.col(last).cast<double>().normalized();
            const Eigen::Vector3d normal_delta = end - start;
            fits[first] = fits[first].accumulate(start, offset, normal_delta);
            fits[last] = fits[last].accumulate(end, offset, normal_delta);
        });
        std::ranges::for_each(std::views::enumerate(fits), [&](const auto& entry) {
            const auto& [vertex, ring] = entry;
            curvatures.col(vertex) = ring.principal_curvatures();
        });
        return mesh_status_done;
    };
    return edges.cols() == 0 || edges.maxCoeff() < count ? fit() : mesh_status_invalid;
}

}

extern "C" mesh_status mesh_principal_curvatures_estimate(const float* _Nullable positions_xyz_meters,
    const float* _Nullable normals_xyz,
    size_t vertex_count,
    const uint32_t* _Nullable edges,
    size_t edge_count,
    float* _Nullable max_min_per_meter) noexcept {
    constexpr auto extent = static_cast<std::size_t>(std::numeric_limits<Eigen::Index>::max());
    const bool vertices = vertex_count <= extent / sizeof(Curvature_fit) && positions_xyz_meters != nullptr && normals_xyz != nullptr && max_min_per_meter != nullptr;
    const bool edge_span = edge_count <= extent / (2UZ * sizeof(uint32_t)) && (edge_count == 0UZ || edges != nullptr);
    const auto run = [&] {
        const auto count = static_cast<Eigen::Index>(vertex_count);
        return estimate(Eigen::Matrix3Xf::Map(positions_xyz_meters, 3, count),
            Eigen::Matrix3Xf::Map(normals_xyz, 3, count),
            Eigen::Matrix<uint32_t, 2, Eigen::Dynamic>::Map(edges, 2, static_cast<Eigen::Index>(edge_count)),
            Eigen::Matrix2Xf::Map(max_min_per_meter, 2, count));
    };
    return vertex_count == 0UZ && edge_count == 0UZ ? mesh_status_done : vertices && edge_span ? boundary(run) : mesh_status_invalid;
}
