#if !__has_feature(objc_arc)
#error "Objective-C++ sources compile with -fobjc-arc"
#endif

#include <bit>
#include <expected>
#include <memory>
#include <ranges>
#include <span>

#include "rhino/core/boundary.hpp"
#include "rhino/core/decoding.hpp"
#include "rhino/core/interop.hpp"
#include "rhino/core/status.hpp"
#include "rhino/modeling/modeling.h"

namespace rasm::rhino::modeling {

namespace {

// --- [OPERATIONS] ----------------------------------------------------------------------

auto constraint_of(const ON_BrepFace& face, double tolerance, const rasm_rhino_bend_constraint& row) -> std::expected<ON_BendFaceConstraint, Refusal> {
    auto constraint = ON_BendFaceConstraint{};
    const auto side = [&] -> std::expected<ON_Surface::ISO, Refusal> {
        switch (row.trim_or_side) {
        case ON_Surface::W_iso:
        case ON_Surface::S_iso:
        case ON_Surface::E_iso:
        case ON_Surface::N_iso:
            return static_cast<ON_Surface::ISO>(row.trim_or_side);
        default:
            return std::unexpected{Refusal::invalid};
        }
    };
    const auto trim = [&] {
        const auto* const attached = face.Brep()->Trim({ON_COMPONENT_INDEX::brep_trim, row.trim_or_side});
        return present(attached != nullptr && attached->Face() == &face ? attached : nullptr, Refusal::out_of_range);
    };
    const auto set = [&] -> std::expected<bool, Refusal> {
        switch (row.kind) {
        case rasm_rhino_bend_constraint_kind_trim_curve:
            return build_from([&](const ON_BrepTrim& edge, const ON_Curve& curve) { return constraint.SetCurveConstraint(&edge, &curve, tolerance); }, trim(), geometry_of<ON_Curve>(row.geometry));
        case rasm_rhino_bend_constraint_kind_trim_surface:
            return build_from(
                [&](const ON_BrepTrim& edge, const ON_Surface& surface) { return constraint.SetSurfaceConstraint(&edge, &surface, tolerance); }, trim(), geometry_of<ON_Surface>(row.geometry));
        case rasm_rhino_bend_constraint_kind_side_curve:
            return build_from([&](ON_Surface::ISO iso, const ON_Curve& curve) { return constraint.SetSurfaceSideConstraint(iso, &curve, tolerance); }, side(), geometry_of<ON_Curve>(row.geometry));
        case rasm_rhino_bend_constraint_kind_side_surface:
            return build_from(
                [&](ON_Surface::ISO iso, const ON_Surface& surface) { return constraint.SetSurfaceSideConstraint(iso, &surface, tolerance); }, side(), geometry_of<ON_Surface>(row.geometry));
        case rasm_rhino_bend_constraint_kind_point:
            return require(face.Domain(0).Includes(row.uv.x) && face.Domain(1).Includes(row.uv.y), Refusal::out_of_range)
                .and_then([&] { return point_of(row.point); })
                .transform([&](ON_3dPoint point) { return constraint.SetPointConstraint(row.uv.x, row.uv.y, point); });
        case rasm_rhino_bend_constraint_kind_singular_side:
            return build_from([&](ON_Surface::ISO iso, ON_3dPoint point) { return constraint.SetSingularConstraint(iso, point); }, side(), point_of(row.point));
        case rasm_rhino_bend_constraint_kind_closed_side:
            return side().transform([&](ON_Surface::ISO iso) { return constraint.SetClosedSurfaceConstraint(iso); });
        case rasm_rhino_bend_constraint_kind_seam:
            return side().transform([&](ON_Surface::ISO iso) { return constraint.SetSurfaceSeamFromEndsConstraint(iso); });
        }
        return std::unexpected{Refusal::invalid};
    };
    return set().and_then([](bool accepted) { return require(accepted, Refusal::invalid); }).transform([&] { return constraint; });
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
            return std::ranges::fold_left(chain, std::expected<void, Refusal>{}, [&](std::expected<void, Refusal> accepted, rasm_rhino_edge_link link) {
                return accepted.and_then([&] { return append_trim(polyedge, brep, link); });
            }).and_then([&] { return sample_tangents(polyedge, normalized); });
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
