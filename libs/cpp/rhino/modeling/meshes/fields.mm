#include "rhino/modeling/meshes/fields.h"

#include <magic_enum/magic_enum.hpp>

#include <expected>
#include <functional>
#include <numeric>
#include <span>
#include <utility>

#include "rhino/values/decoding.hpp"
#include "rhino/values/errors.h"
#include "rhino/values/errors.hpp"
#include "rhino/values/geometry.hpp"
#include "rhino/values/outcomes.hpp"

namespace rhino::modeling {

namespace {

// --- [OPERATIONS] ----------------------------------------------------------------------

auto laplacian(const ON_Mesh& mesh, std::span<const double> field) -> std::expected<ON_SimpleArray<double>, values::Rhino_error> {
    const bool finite = std::transform_reduce(field.begin(), field.end(), true, std::bit_and<bool>{}, [](double value) static { return ON_IS_VALID(value); });
    return values::require(finite && std::cmp_equal(field.size(), mesh.Topology().TopVertexCount()), values::Rhino_error::mismatched)
        .and_then([&] { return values::simple_array_of(field); })
        .and_then([&](ON_SimpleArray<double> computed) {
            return values::require(RhinoApplyTopologyLaplacianToScalar(mesh, computed), values::Rhino_error::declined).transform([&] { return std::move(computed); });
        });
}

auto field_of(const ON_Mesh& mesh, rasm_rhino_mesh_field field, ON_SimpleArray<double>& vertex_values, double& total_angle_defect) -> std::expected<void, values::Rhino_error> {
    const auto accepted = [](bool computed) static { return values::require(computed, values::Rhino_error::declined); };
    const auto voronoi = [&](bool by_topology) {
        return values::require(mesh.QuadCount() == 0, values::Rhino_error::mismatched).and_then([&] { return accepted(MeshVoronoiAreas(mesh, vertex_values, by_topology)); });
    };
    return values::visit_enumerator(field,
        values::Overloaded{
            [&](magic_enum::enum_constant<rasm_rhino_mesh_field_voronoi>) { return voronoi(false); },
            [&](magic_enum::enum_constant<rasm_rhino_mesh_field_topology_voronoi>) { return voronoi(true); },
            [&](magic_enum::enum_constant<rasm_rhino_mesh_field_gaussian>) { return accepted(RhinoDiscreteGaussianMeshCurvature(mesh, vertex_values, &total_angle_defect)); },
            [&](magic_enum::enum_constant<rasm_rhino_mesh_field_gaussian_boundary>) { return accepted(RhinoDiscreteGaussianMeshCurvatureIncludingNaked(mesh, vertex_values)); },
            [&](magic_enum::enum_constant<rasm_rhino_mesh_field_dihedral_mean>) { return accepted(RhinoDihedralMeanMeshCurvature(mesh, vertex_values)); },
            [&](magic_enum::enum_constant<rasm_rhino_mesh_field_dihedral_mean_boundary>) { return accepted(RhinoDihedralMeanMeshCurvatureIncludingNaked(mesh, vertex_values)); },
            [&](magic_enum::enum_constant<rasm_rhino_mesh_field_laplacian_mean>) { return accepted(RhinoLaplacianMeanMeshCurvature(mesh, vertex_values)); }
        });
}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

extern "C" rasm_rhino_status rasm_rhino_mesh_field_read(const void* mesh, rasm_rhino_mesh_field field, void* values, double* total_angle_defect) noexcept {
    return values::boundary(
        values::borrowed(total_angle_defect),
        [=](ON_SimpleArray<double>& out) {
            ON_SimpleArray<double> computed;
            double defect{};
            return values::as<ON_Mesh>(mesh).and_then([&](const ON_Mesh& source) { return field_of(source, field, computed, defect); }).transform([&] {
                out = std::move(computed);
                return defect;
            });
        },
        values::borrowed(static_cast<ON_SimpleArray<double>*>(values)));
}

extern "C" rasm_rhino_status rasm_rhino_mesh_laplacian_read(const void* mesh, const double* input, size_t count, void* values) noexcept {
    return values::boundary(
        [=](ON_SimpleArray<double>& out) {
            return values::build_from(laplacian, values::as<ON_Mesh>(mesh), values::elements_of(input, count)).transform([&](ON_SimpleArray<double> computed) { out = std::move(computed); });
        },
        values::borrowed(static_cast<ON_SimpleArray<double>*>(values)));
}

}
