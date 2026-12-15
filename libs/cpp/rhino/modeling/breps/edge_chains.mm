#include "rhino/modeling/breps/edge_chains.h"

#include <array>
#include <bit>
#include <expected>
#include <memory>
#include <span>

#include "rhino/values/decoding.hpp"
#include "rhino/values/errors.h"
#include "rhino/values/errors.hpp"
#include "rhino/values/interop.hpp"
#include "rhino/values/outcomes.hpp"
#include "rhino/values/records.h"

namespace rhino::modeling {

namespace {

// --- [CONSTANTS] -----------------------------------------------------------------------

constexpr values::Correspondence tangent_modes{
    values::Row{.encoded = rasm_rhino_tangent_direction_automatic, .decoded = CRhinoPolyEdge::tmAuto},
    values::Row{.encoded = rasm_rhino_tangent_direction_isocurve, .decoded = CRhinoPolyEdge::tmIsoDir},
    values::Row{.encoded = rasm_rhino_tangent_direction_perpendicular, .decoded = CRhinoPolyEdge::tmPerp}
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto append_trim(CRhinoPolyEdge& polyedge, const ON_Brep& brep, rasm_rhino_edge_link link) -> std::expected<void, values::Rhino_error> {
    const auto* const trim = brep.Trim({ON_COMPONENT_INDEX::brep_trim, link.trim});
    return values::require(trim != nullptr && trim->Edge() != nullptr, values::Rhino_error::out_of_range).and_then([&] {
        auto segment = std::make_unique<CRhinoPolyEdgeSegment>();
        return values::require(segment->Create(trim) && (!link.reversed || segment->Reverse()) && polyedge.Append(segment.get()), values::Rhino_error::declined).transform([&] {
            const auto* const _ = segment.release();
        });
    });
}

auto sample_tangents(const CRhinoPolyEdge& polyedge, double normalized) -> std::expected<rasm_rhino_edge_tangents, values::Rhino_error> {
    const auto parameter = polyedge.Domain().ParameterAt(normalized);
    ON_3dPoint surface_point;
    std::array<ON_3dVector, 12> vectors{};
    auto& [tangent, binormal, isocurve, surface_tangent, normal, curvature, curvature_normal, du, dv, duu, duv, dvv] = vectors;
    const bool sampled = polyedge.EvaluateTangents(parameter, surface_point, tangent, binormal, isocurve, normal) && polyedge.EvSrfTangent(parameter, surface_point, surface_tangent, normal)
                         && polyedge.EvSrfNormalCurvature(parameter, surface_tangent, curvature, curvature_normal) && polyedge.EvSrfDerivatives(parameter, surface_point, du, dv, duu, duv, dvv);
    return values::require(sampled, values::Rhino_error::declined).transform([&] {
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
            .edge = edge == nullptr ? -1 : edge->m_edge_index
        };
    });
}

auto chain_tangents(const ON_Brep& brep, std::span<const rasm_rhino_edge_link> chain, double normalized, rasm_rhino_tangent_direction direction)
    -> std::expected<rasm_rhino_edge_tangents, values::Rhino_error> {
    return values::require(!chain.empty() && ON_IsValid(normalized) && normalized >= 0.0 && normalized <= 1.0, values::Rhino_error::out_of_range)
        .and_then([&] { return tangent_modes.decode(direction); })
        .and_then([&](CRhinoPolyEdge::eTanMode mode) {
            CRhinoPolyEdge polyedge;
            polyedge.SetSrfTangentMode(mode);
            return values::each(chain, [&](rasm_rhino_edge_link link) { return append_trim(polyedge, brep, link); }).and_then([&] { return sample_tangents(polyedge, normalized); });
        });
}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

extern "C" rasm_rhino_status rasm_rhino_edge_chain_read(
    const void* brep, const rasm_rhino_edge_link* chain, size_t count, double normalized, rasm_rhino_tangent_direction direction, rasm_rhino_edge_tangents* tangents) noexcept {
    return values::boundary(values::borrowed(tangents), [=] {
        return values::build_from([&](const ON_Brep& source, std::span<const rasm_rhino_edge_link> links) { return chain_tangents(source, links, normalized, direction); },
            values::as<ON_Brep>(brep),
            values::elements_of(chain, count));
    });
}

}
