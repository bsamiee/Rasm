#include <magic_enum/magic_enum.hpp>

#include <algorithm>
#include <array>
#include <bit>
#include <expected>
#include <functional>
#include <memory>
#include <ranges>
#include <span>
#include <utility>

#include "rhino/core/boundary.hpp"
#include "rhino/core/decoding.hpp"
#include "rhino/core/interop.hpp"
#include "rhino/core/status.hpp"
#include "rhino/modeling/modeling.h"

namespace rasm::rhino::modeling {

namespace {

// --- [OPERATIONS] ----------------------------------------------------------------------

auto side_of(const rasm_rhino_bend_constraint& row) -> std::expected<ON_Surface::ISO, Refusal> {
    constexpr std::array sides{ON_Surface::W_iso, ON_Surface::S_iso, ON_Surface::E_iso, ON_Surface::N_iso};
    const auto found = std::ranges::find(sides, row.trim_or_side, [](ON_Surface::ISO side) static { return static_cast<int>(side); });
    return found == sides.end() ? std::unexpected{Refusal::invalid} : std::expected<ON_Surface::ISO, Refusal>{*found};
}

auto trim_of(const ON_BrepFace& face, const rasm_rhino_bend_constraint& row) -> std::expected<std::reference_wrapper<const ON_BrepTrim>, Refusal> {
    const auto* const attached = face.Brep()->Trim({ON_COMPONENT_INDEX::brep_trim, row.trim_or_side});
    return present(attached != nullptr && attached->Face() == &face ? attached : nullptr, Refusal::out_of_range);
}

constexpr Correspondence bend_constraints{
    Row{
        .encoded = rasm_rhino_bend_constraint_kind_trim_curve,
        .decoded = +[](ON_BendFaceConstraint& held, const ON_BrepFace& face, const rasm_rhino_bend_constraint& row, double tolerance) static -> std::expected<bool, Refusal> {
            return build_from(
                [&](const ON_BrepTrim& trim, const ON_Curve& curve) { return held.SetCurveConstraint(&trim, &curve, tolerance); }, trim_of(face, row), geometry_of<ON_Curve>(row.geometry));
        },
    },
    Row{
        .encoded = rasm_rhino_bend_constraint_kind_trim_surface,
        .decoded = +[](ON_BendFaceConstraint& held, const ON_BrepFace& face, const rasm_rhino_bend_constraint& row, double tolerance) static -> std::expected<bool, Refusal> {
            return build_from(
                [&](const ON_BrepTrim& trim, const ON_Surface& surface) { return held.SetSurfaceConstraint(&trim, &surface, tolerance); }, trim_of(face, row), geometry_of<ON_Surface>(row.geometry));
        },
    },
    Row{
        .encoded = rasm_rhino_bend_constraint_kind_side_curve,
        .decoded = +[](ON_BendFaceConstraint& held, const ON_BrepFace&, const rasm_rhino_bend_constraint& row, double tolerance) static -> std::expected<bool, Refusal> {
            return build_from([&](ON_Surface::ISO side, const ON_Curve& curve) { return held.SetSurfaceSideConstraint(side, &curve, tolerance); }, side_of(row), geometry_of<ON_Curve>(row.geometry));
        },
    },
    Row{
        .encoded = rasm_rhino_bend_constraint_kind_side_surface,
        .decoded = +[](ON_BendFaceConstraint& held, const ON_BrepFace&, const rasm_rhino_bend_constraint& row, double tolerance) static -> std::expected<bool, Refusal> {
            return build_from(
                [&](ON_Surface::ISO side, const ON_Surface& surface) { return held.SetSurfaceSideConstraint(side, &surface, tolerance); }, side_of(row), geometry_of<ON_Surface>(row.geometry));
        },
    },
    Row{
        .encoded = rasm_rhino_bend_constraint_kind_point,
        .decoded = +[](ON_BendFaceConstraint& held, const ON_BrepFace& face, const rasm_rhino_bend_constraint& row, double) static -> std::expected<bool, Refusal> {
            return require(face.Domain(0).Includes(row.uv.x) && face.Domain(1).Includes(row.uv.y), Refusal::out_of_range)
                .and_then([&] { return point_of(row.point); })
                .transform([&](ON_3dPoint point) { return held.SetPointConstraint(row.uv.x, row.uv.y, point); });
        },
    },
    Row{
        .encoded = rasm_rhino_bend_constraint_kind_singular_side,
        .decoded = +[](ON_BendFaceConstraint& held, const ON_BrepFace&, const rasm_rhino_bend_constraint& row, double) static -> std::expected<bool, Refusal> {
            return build_from([&](ON_Surface::ISO side, ON_3dPoint point) { return held.SetSingularConstraint(side, point); }, side_of(row), point_of(row.point));
        },
    },
    Row{
        .encoded = rasm_rhino_bend_constraint_kind_closed_side,
        .decoded = +[](ON_BendFaceConstraint& held, const ON_BrepFace&, const rasm_rhino_bend_constraint& row, double) static -> std::expected<bool, Refusal> {
            return side_of(row).transform([&](ON_Surface::ISO side) { return held.SetClosedSurfaceConstraint(side); });
        },
    },
    Row{
        .encoded = rasm_rhino_bend_constraint_kind_seam,
        .decoded = +[](ON_BendFaceConstraint& held, const ON_BrepFace&, const rasm_rhino_bend_constraint& row, double) static -> std::expected<bool, Refusal> {
            return side_of(row).transform([&](ON_Surface::ISO side) { return held.SetSurfaceSeamFromEndsConstraint(side); });
        },
    },
};

static_assert(bend_constraints.rows.size() == magic_enum::enum_count<rasm_rhino_bend_constraint_kind>());

auto constraint_of(const ON_BrepFace& face, double tolerance, const rasm_rhino_bend_constraint& row) -> std::expected<ON_BendFaceConstraint, Refusal> {
    ON_BendFaceConstraint constraint;
    return bend_constraints.decode(row.kind)
        .and_then([&](auto constrain) { return constrain(constraint, face, row, tolerance); })
        .and_then([](bool accepted) { return require(accepted, Refusal::invalid); })
        .transform([&] { return constraint; });
}

auto bend_face(const ON_BrepFace& face, std::span<const rasm_rhino_bend_constraint> rows, double tolerance, double time_limit) -> std::expected<std::unique_ptr<ON_Geometry>, Refusal> {
    return require(!rows.empty() && ON_IsValid(time_limit) && time_limit >= 0.0, Refusal::out_of_range)
        .and_then([&] { return decode_each(rows, [&](const auto& row) { return constraint_of(face, tolerance, row); }); })
        .and_then([](const std::vector<ON_BendFaceConstraint>& held) { return simple_array_of(held); })
        .and_then([&](const ON_SimpleArray<ON_BendFaceConstraint>& held) { return adopt(std::unique_ptr<ON_Geometry>{ON_BendBrepFace(face, held, tolerance, time_limit, nullptr)}); });
}

auto append_trim(CRhinoPolyEdge& polyedge, const ON_Brep& brep, rasm_rhino_edge_link link) -> std::expected<void, Refusal> {
    const auto* const trim = brep.Trim({ON_COMPONENT_INDEX::brep_trim, link.trim});
    return require(trim != nullptr && trim->Edge() != nullptr, Refusal::out_of_range).and_then([&] {
        auto segment = std::make_unique<CRhinoPolyEdgeSegment>();
        return require(segment->Create(trim) && (!link.reversed || segment->Reverse()) && polyedge.Append(segment.get()), Refusal::declined).transform([&] {
            const auto* const _ = segment.release();
        });
    });
}

auto sample_tangents(const CRhinoPolyEdge& polyedge, double normalized) -> std::expected<rasm_rhino_edge_tangents, Refusal> {
    const auto parameter = polyedge.Domain().ParameterAt(normalized);
    ON_3dPoint surface_point;
    ON_3dVector tangent;
    ON_3dVector binormal;
    ON_3dVector isocurve;
    ON_3dVector surface_tangent;
    ON_3dVector normal;
    ON_3dVector curvature;
    ON_3dVector curvature_normal;
    ON_3dVector du;
    ON_3dVector dv;
    ON_3dVector duu;
    ON_3dVector duv;
    ON_3dVector dvv;
    const bool sampled = polyedge.EvaluateTangents(parameter, surface_point, tangent, binormal, isocurve, normal) && polyedge.EvSrfTangent(parameter, surface_point, surface_tangent, normal)
                         && polyedge.EvSrfNormalCurvature(parameter, surface_tangent, curvature, curvature_normal) && polyedge.EvSrfDerivatives(parameter, surface_point, du, dv, duu, duv, dvv);
    return require(sampled, Refusal::declined).transform([&] {
        const auto uv = polyedge.SurfaceParameter(parameter);
        const auto* const face = polyedge.FaceAt(parameter);
        const auto* const edge = polyedge.EdgeAt(parameter);
        return rasm_rhino_edge_tangents{
            .point = std::bit_cast<rasm_rhino_point>(surface_point),
            .tangent = std::bit_cast<rasm_rhino_vector>(tangent),
            .binormal = std::bit_cast<rasm_rhino_vector>(binormal),
            .isocurve = std::bit_cast<rasm_rhino_vector>(isocurve),
            .surface_tangent = std::bit_cast<rasm_rhino_vector>(surface_tangent),
            .normal = std::bit_cast<rasm_rhino_vector>(normal),
            .normal_curvature = std::bit_cast<rasm_rhino_vector>(curvature),
            .du = std::bit_cast<rasm_rhino_vector>(du),
            .dv = std::bit_cast<rasm_rhino_vector>(dv),
            .duu = std::bit_cast<rasm_rhino_vector>(duu),
            .duv = std::bit_cast<rasm_rhino_vector>(duv),
            .dvv = std::bit_cast<rasm_rhino_vector>(dvv),
            .uv = {.x = uv.x, .y = uv.y},
            .face = face == nullptr ? -1 : face->m_face_index,
            .edge = edge == nullptr ? -1 : edge->m_edge_index,
        };
    });
}

auto chain_tangents(const ON_Brep& brep, std::span<const rasm_rhino_edge_link> chain, double normalized, rasm_rhino_edge_tangent_mode mode) -> std::expected<rasm_rhino_edge_tangents, Refusal> {
    return require(!chain.empty() && ON_IsValid(normalized) && normalized >= 0.0 && normalized <= 1.0, Refusal::out_of_range)
        .and_then([&] { return enumerator_of(mode); })
        .and_then([&](rasm_rhino_edge_tangent_mode tangent_mode) {
            CRhinoPolyEdge polyedge;
            polyedge.SetSrfTangentMode(static_cast<CRhinoPolyEdge::eTanMode>(tangent_mode));
            return try_for_each(chain, [&](rasm_rhino_edge_link link) { return append_trim(polyedge, brep, link); }).and_then([&] { return sample_tangents(polyedge, normalized); });
        });
}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

extern "C" rasm_rhino_status rasm_rhino_modeling_brep_face_bend(
    const void* brep, int32_t face, const rasm_rhino_bend_constraint* _Nullable constraints, size_t count, double tolerance, double time_limit, void* _Nullable* _Nonnull result) noexcept {
    return boundary(borrowed(result), [=] {
        return build_from([&](const ON_BrepFace& source, std::span<const rasm_rhino_bend_constraint> rows, double tol) { return bend_face(source, rows, tol, time_limit); },
            geometry_of<ON_Brep>(brep).and_then([&](const ON_Brep& source) { return present(source.Face({ON_COMPONENT_INDEX::brep_face, face}), Refusal::out_of_range); }),
            elements_of(constraints, count),
            positive(tolerance));
    });
}

extern "C" rasm_rhino_status rasm_rhino_modeling_edge_chain_read(
    const void* brep, const rasm_rhino_edge_link* _Nullable chain, size_t count, double normalized, rasm_rhino_edge_tangent_mode mode, rasm_rhino_edge_tangents* result) noexcept {
    return boundary(borrowed(result), [=] {
        return build_from(
            [&](const ON_Brep& source, std::span<const rasm_rhino_edge_link> links) { return chain_tangents(source, links, normalized, mode); }, geometry_of<ON_Brep>(brep), elements_of(chain, count));
    });
}

}
