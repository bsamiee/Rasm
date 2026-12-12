#if !__has_feature(objc_arc)
#error "Objective-C++ sources compile with -fobjc-arc"
#endif

#include <bit>
#include <concepts>
#include <expected>
#include <functional>
#include <optional>

#include "rhino/core/boundary.hpp"
#include "rhino/core/decoding.hpp"
#include "rhino/core/interop.hpp"
#include "rhino/core/status.hpp"
#include "rhino/viewport/display.h"

namespace rasm::rhino::viewport {

namespace {

// --- [OPERATIONS] ----------------------------------------------------------------------

template <typename Settings>
auto draw_preview(std::optional<CRhinoDisplayPipeline&> pipeline,
    std::optional<const ON_Geometry&> geometry,
    rasm_rhino_color color,
    std::invocable auto prepare,
    void (CRhinoDisplayPipeline::*mesh_draw)(const ON_Mesh*, const Settings&, const ON_Color&, CRhinoCacheHandle*),
    void (CRhinoDisplayPipeline::*brep_draw)(const ON_Brep*, const Settings&, const ON_MeshParameters&, const ON_Color&, CRhinoCacheHandle*)) noexcept -> rasm_rhino_status {
    return boundary(
        [&](CRhinoDisplayPipeline& target, const ON_Geometry& subject) {
            const ON_Color tint = color_of(color);
            return std::invoke(prepare).and_then([&](const Settings& settings) {
                const auto mesh = present(ON_Mesh::Cast(&subject), Refusal::unsupported).transform([&](const ON_Mesh& held) { (target.*mesh_draw)(&held, settings, tint, nullptr); });
                return mesh ? mesh : present(ON_Brep::Cast(&subject), Refusal::unsupported).transform([&](const ON_Brep& brep) {
                    (target.*brep_draw)(&brep, settings, ON_MeshParameters::DefaultMesh, tint, nullptr);
                });
            });
        },
        pipeline,
        geometry);
}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

extern "C" rasm_rhino_status rasm_rhino_zebra_preview_draw(void* pipeline, const void* geometry, rasm_rhino_zebra_preview settings, rasm_rhino_color color) noexcept {
    return draw_preview<CRhinoZebraAnalysisSettings>(
        borrowed(static_cast<CRhinoDisplayPipeline*>(pipeline)),
        borrowed(static_cast<const ON_Geometry*>(geometry)),
        color,
        [settings] {
            CRhinoZebraAnalysisSettings zebra = CRhinoZebraAnalysisSettings::Default;
            zebra.m_stripe_direction = settings.vertical;
            zebra.m_show_isoparms = settings.isocurves;
            zebra.m_stripe_color = color_of(settings.stripe);
            zebra.m_stripe_thickness = settings.thickness;
            zebra.Validate();
            return std::expected<CRhinoZebraAnalysisSettings, Refusal>{zebra};
        },
        &CRhinoDisplayPipeline::DrawZebraPreview,
        &CRhinoDisplayPipeline::DrawZebraPreview);
}

extern "C" rasm_rhino_status rasm_rhino_curvature_preview_draw(void* pipeline, const void* geometry, rasm_rhino_curvature_preview settings, rasm_rhino_color color) noexcept {
    return draw_preview<CRhinoCurvatureAnalysisSettings>(
        borrowed(static_cast<CRhinoDisplayPipeline*>(pipeline)),
        borrowed(static_cast<const ON_Geometry*>(geometry)),
        color,
        [settings] {
            CRhinoCurvatureAnalysisSettings curvature = CRhinoCurvatureAnalysisSettings::Default;
            return enumerator_of(static_cast<decltype(curvature.m_style)>(settings.style)).transform([&](auto selected) {
                curvature.m_style = selected;
                curvature.m_gauss_range = std::bit_cast<ON_Interval>(settings.gaussian);
                curvature.m_mean_range = std::bit_cast<ON_Interval>(settings.mean);
                curvature.m_minradius_range = std::bit_cast<ON_Interval>(settings.minimum_radius);
                curvature.m_maxradius_range = std::bit_cast<ON_Interval>(settings.maximum_radius);
                curvature.m_show_isoparms = settings.isocurves;
                curvature.Validate();
                return curvature;
            });
        },
        &CRhinoDisplayPipeline::DrawCurvaturePreview,
        &CRhinoDisplayPipeline::DrawCurvaturePreview);
}

extern "C" rasm_rhino_status rasm_rhino_draft_angle_preview_draw(void* pipeline, const void* geometry, rasm_rhino_draft_angle_preview settings, rasm_rhino_color color) noexcept {
    return draw_preview<CRhinoDraftAngleAnalysisSettings>(
        borrowed(static_cast<CRhinoDisplayPipeline*>(pipeline)),
        borrowed(static_cast<const ON_Geometry*>(geometry)),
        color,
        [settings] {
            CRhinoDraftAngleAnalysisSettings draft = CRhinoDraftAngleAnalysisSettings::Default;
            draft.SetAngleRangeDegrees(std::bit_cast<ON_Interval>(settings.degrees));
            draft.m_up = std::bit_cast<ON_3dVector>(settings.up);
            draft.m_show_isoparms = settings.isocurves;
            draft.Validate();
            return std::expected<CRhinoDraftAngleAnalysisSettings, Refusal>{draft};
        },
        &CRhinoDisplayPipeline::DrawDraftAnglePreview,
        &CRhinoDisplayPipeline::DrawDraftAnglePreview);
}

}
