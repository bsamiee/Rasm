#include "rhino/viewport/drawings/previews.h"

#include <magic_enum/magic_enum.hpp>

#include <bit>
#include <concepts>
#include <expected>
#include <functional>

#include "rhino/values/decoding.hpp"
#include "rhino/values/errors.h"
#include "rhino/values/errors.hpp"
#include "rhino/values/interop.hpp"
#include "rhino/values/outcomes.hpp"

namespace rhino::viewport {

namespace {

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [SETTINGS]

auto zebra_of(const rasm_rhino_zebra_preview& settings) -> std::expected<CRhinoZebraAnalysisSettings, values::Rhino_error> {
    CRhinoZebraAnalysisSettings zebra = CRhinoZebraAnalysisSettings::Default;
    zebra.m_stripe_direction = settings.vertical;
    zebra.m_show_isoparms = settings.isocurves;
    zebra.m_stripe_color = values::color_of(settings.stripe);
    zebra.m_stripe_thickness = settings.thickness;
    zebra.Validate();
    return zebra;
}

auto curvature_of(const rasm_rhino_curvature_preview& settings) -> std::expected<CRhinoCurvatureAnalysisSettings, values::Rhino_error> {
    CRhinoCurvatureAnalysisSettings curvature = CRhinoCurvatureAnalysisSettings::Default;
    return values::enumerator_of(static_cast<decltype(curvature.m_style)>(settings.style)).transform([&](auto selected) {
        curvature.m_style = selected;
        curvature.m_gauss_range = std::bit_cast<ON_Interval>(settings.gaussian);
        curvature.m_mean_range = std::bit_cast<ON_Interval>(settings.mean);
        curvature.m_minradius_range = std::bit_cast<ON_Interval>(settings.minimum_radius);
        curvature.m_maxradius_range = std::bit_cast<ON_Interval>(settings.maximum_radius);
        curvature.m_show_isoparms = settings.isocurves;
        curvature.Validate();
        return curvature;
    });
}

auto draft_angle_of(const rasm_rhino_draft_angle_preview& settings) -> std::expected<CRhinoDraftAngleAnalysisSettings, values::Rhino_error> {
    CRhinoDraftAngleAnalysisSettings draft = CRhinoDraftAngleAnalysisSettings::Default;
    draft.SetAngleRangeDegrees(std::bit_cast<ON_Interval>(settings.degrees));
    draft.m_up = std::bit_cast<ON_3dVector>(settings.up);
    draft.m_show_isoparms = settings.isocurves;
    draft.Validate();
    return draft;
}

// --- [DRAWING]

auto draw_preview(CRhinoDisplayPipeline& target, const rasm_rhino_preview& preview, std::invocable auto prepare, auto draw) -> std::expected<void, values::Rhino_error> {
    const ON_Color tint = values::color_of(preview.color);
    const auto* const stated = static_cast<const ON_MeshParameters*>(preview.mesh_parameters);
    const ON_MeshParameters& meshing = stated == nullptr ? ON_MeshParameters::DefaultMesh : *stated;
    return values::present(static_cast<const ON_Geometry*>(preview.geometry), values::Rhino_error::invalid).and_then([&](const ON_Geometry& subject) {
        return std::invoke(prepare).and_then([&](const auto& settings) {
            return values::present(ON_Mesh::Cast(&subject), values::Rhino_error::unsupported)
                .transform([&](const ON_Mesh& mesh) { draw(target, &mesh, settings, tint, nullptr); })
                .or_else([&](values::Rhino_error) {
                    return values::present(ON_Brep::Cast(&subject), values::Rhino_error::unsupported).transform([&](const ON_Brep& brep) { draw(target, &brep, settings, meshing, tint, nullptr); });
                });
        });
    });
}

auto outlined(const rasm_rhino_object& object) -> std::expected<std::reference_wrapper<const CRhinoObject>, values::Rhino_error> {
    return values::require(!ON_UuidIsNil(std::bit_cast<ON_UUID>(object.id)), values::Rhino_error::invalid).and_then([&object] { return values::object_of(object); });
}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

extern "C" rasm_rhino_status rasm_rhino_preview_draw(void* pipeline, const rasm_rhino_preview* preview) noexcept {
    return values::boundary(
        [](CRhinoDisplayPipeline& target, const rasm_rhino_preview& described) static {
            return values::visit_enumerator(described.kind,
                values::Overloaded{
                    [&](magic_enum::enum_constant<rasm_rhino_preview_kind_zebra>) -> std::expected<void, values::Rhino_error> {
                        return draw_preview(
                            target,
                            described,
                            [&] { return zebra_of(described.data.zebra); },
                            [](CRhinoDisplayPipeline& host, const auto&... arguments) static { host.DrawZebraPreview(arguments...); });
                    },
                    [&](magic_enum::enum_constant<rasm_rhino_preview_kind_curvature>) -> std::expected<void, values::Rhino_error> {
                        return draw_preview(
                            target,
                            described,
                            [&] { return curvature_of(described.data.curvature); },
                            [](CRhinoDisplayPipeline& host, const auto&... arguments) static { host.DrawCurvaturePreview(arguments...); });
                    },
                    [&](magic_enum::enum_constant<rasm_rhino_preview_kind_draft_angle>) -> std::expected<void, values::Rhino_error> {
                        return draw_preview(
                            target,
                            described,
                            [&] { return draft_angle_of(described.data.draft_angle); },
                            [](CRhinoDisplayPipeline& host, const auto&... arguments) static { host.DrawDraftAnglePreview(arguments...); });
                    },
                    [&](magic_enum::enum_constant<rasm_rhino_preview_kind_silhouette>) -> std::expected<void, values::Rhino_error> {
                        const rasm_rhino_silhouette_preview& settings = described.data.silhouette;
                        return outlined(described.object).and_then([&](const CRhinoObject& object) {
                            return values::require(target.DrawSilhouette(&object, settings.thickness, values::color_of(described.color), settings.pattern), values::Rhino_error::declined);
                        });
                    },
                    [&](magic_enum::enum_constant<rasm_rhino_preview_kind_technical_wires>) -> std::expected<void, values::Rhino_error> {
                        const rasm_rhino_technical_preview& settings = described.data.technical_wires;
                        return values::build_from(
                            [&](const CRhinoObject& object, CRhinoDisplayEngine& engine) {
                                engine.DrawTechnicalWires(object, values::color_of(described.color), settings.border, settings.silhouette, settings.crease);
                            },
                            outlined(described.object),
                            values::present(target.Engine(), values::Rhino_error::declined));
                    }
                });
        },
        values::borrowed(static_cast<CRhinoDisplayPipeline*>(pipeline)),
        values::borrowed(preview));
}

}
