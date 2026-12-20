#include "rhino/interactive/scene/digests.hpp"

#include <magic_enum/magic_enum.hpp>

#include <algorithm>
#include <cstddef>
#include <optional>
#include <ranges>
#include <span>
#include <tuple>

#include "rhino/interactive/scene/geometry.hpp"
#include "rhino/values/arguments.hpp"
#include "rhino/values/host.hpp"

namespace rhino::interactive::scene {

// --- [OPERATIONS] ----------------------------------------------------------------------

auto Digest::accumulate(const ON_UuidList& ids) -> void { add(values::elements_of(ids.Array(), static_cast<std::size_t>(std::max(0, ids.Count()))).value_or(std::span<const ON_UUID>{})); }

auto Digest::accumulate(const ON_SectionStyle& style) -> void {
    add(style.ContentVersionNumber(),
        style.BackgroundFillMode(),
        style.BackgroundFillColor(false),
        style.BackgroundFillColor(true),
        style.BoundaryVisible(),
        style.BoundaryColor(false),
        style.BoundaryColor(true),
        style.BoundaryWidthScale(),
        style.BoundaryPlotWeightMillimeters(),
        style.SectionFillRule(),
        style.HatchIndex(),
        style.HatchScale(),
        style.HatchRotation(),
        style.HatchColor(false),
        style.HatchColor(true),
        style.HatchPatternPlotWeightMillimeters(),
        style.BoundaryLinetypeIndex(),
        values::borrowed(style.BoundaryLinetype()).transform(&ON_Linetype::ContentVersionNumber));
}

auto Digest::accumulate(const ON_Layer& layer) -> void {
    add(layer.Id(),
        layer.ContentVersionNumber(),
        layer.IsVisible(),
        layer.PerViewportIsVisible(viewport_),
        layer.IsLocked(),
        layer.Color(),
        layer.PerViewportColor(viewport_),
        layer.RenderMaterialIndex(),
        layer.LinetypeIndex(),
        layer.SectionStyleIndex(),
        values::borrowed(layer.CustomSectionStyle()));
}

auto Digest::accumulate(const ON_ClippingPlaneInfo& info) -> void { add(info.m_plane_equation, info.m_plane_id, info.m_bEnabled, info.DepthEnabled(), info.Depth()); }

auto Digest::accumulate(const ON_3dmUnitsAndTolerances& units) -> void {
    sha1_.AccumulateUnitSystem(units.m_unit_system);
    add(units.m_absolute_tolerance, units.m_angle_tolerance, units.m_relative_tolerance, units.m_distance_display_mode, units.m_distance_display_precision);
}

auto Digest::accumulate(const CRhinoMaterial& material) -> void { add(material.m_material_sn, material.ContentVersionNumber(), material.RdkMaterialInstanceId(), material.m_textures); }

auto Digest::accumulate(const CRhinoObject& object) -> void {
    ON_SimpleArray<ON_COMPONENT_INDEX> selected;
    ON_SimpleArray<ON_COMPONENT_INDEX> highlighted;
    ON_SimpleArray<ON_COMPONENT_INDEX> components;
    object.GetSelectedSubObjects(selected);
    object.GetHighlightedSubObjects(highlighted);
    object.GetSubobjectMaterialComponents(components);
    const auto material = [&object](const ON_COMPONENT_INDEX& index) -> std::tuple<ON_COMPONENT_INDEX, const CRhinoMaterial&> { return {index, object.ObjectMaterial(index)}; };
    const auto geometry = values::borrowed(object.Geometry()).transform(Geometry::content_of);
    ON_Xform dynamic;
    const CRhinoObjectAttributes& attributes = object.Attributes();
    add(object.ModelObjectId(),
        object.RuntimeSerialNumber(),
        geometry,
        object.IsDeleted(),
        object.IsHidden(),
        object.IsLocked(),
        object.IsMarked(),
        object.GripsOn(),
        object.GripsSelected(),
        object.InAnalysisMode(),
        object.m_use_preview_mesh,
        object.IsSelected(true),
        object.IsHighlighted(BOOL32{1}),
        selected,
        highlighted,
        object.GetDynamicTransform(dynamic) ? std::optional{dynamic} : std::nullopt,
        object.PerViewportIsVisible(viewport_),
        object.ObjectDrawColor(attributes, viewport_, false),
        values::borrowed(object.ObjectLinetypePtr()).transform([](const CRhinoLinetype& line) static { return std::tuple{line.m_linetype_sn, line.m_display_segs_sn, line.ContentVersionNumber()}; }),
        attributes.SectionStyleIndex(),
        values::borrowed(attributes.CustomSectionStyle()),
        values::borrowed(object.ObjectLayerPtr()),
        object.ObjectMaterial(),
        components | std::views::transform(material));
}

auto Digest::accumulate(const CRhinoClippingPlaneObject& object) -> void {
    const CRhinoObject& base = object;
    const ON_ClippingPlane clip = object.ClippingPlane();
    add(base,
        object.IsDynamicDisplayEnabled(),
        object.ClippingPlaneSurface().DataCRC(0U),
        clip.m_plane.plane_equation,
        clip.m_bEnabled,
        clip.DepthEnabled(),
        clip.Depth(),
        clip.ParticipationListsEnabled(),
        clip.ClipParticipationListsAreExclusionLists(),
        values::borrowed(clip.ObjectClipParticipationList()),
        values::borrowed(clip.LayerClipParticipationList()));
}

auto Digest::accumulate(const CRhinoLight& entry) -> void {
    ON_Light light;
    entry.GetDynamicLightLocation(light);
    const bool radial = light.IsPointLight() || light.IsSpotLight();
    const CRhinoObject& base = entry;
    add(base,
        light.m_light_id,
        light.IsEnabled(),
        light.Style(),
        light.CoordinateSystem(),
        light.Location(),
        light.Direction(),
        light.PerpindicularDirection(),
        light.Ambient(),
        light.Diffuse(),
        light.Specular(),
        light.Intensity(),
        light.PowerWatts(),
        light.ShadowIntensity(),
        light.SpotAngleRadians(),
        light.SpotExponent(),
        light.HotSpot(),
        light.Attenuation(),
        light.Length(),
        radial ? std::optional{light.Radius()} : std::nullopt,
        radial ? std::nullopt : std::optional{light.Width()});
}

auto Digest::accumulate(const CRhinoViewport& source) -> void {
    ON_Xform model;
    ON_Xform marked;
    int mark{};
    source.GetModelXform(model);
    source.GetMarkedObjectXform(&mark, marked);
    const ON_3dmView& view = source.View();
    const ON_3dmViewTraceImage& traced = view.m_trace_image;
    const ON_3dmWallpaperImage& wallpaper = view.m_wallpaper_image;
    const auto clipped = [document = source.DocumentRuntimeSerialNumber()](
                             const ON_ClippingPlaneInfo& info) -> std::tuple<const ON_ClippingPlaneInfo&, std::optional<const CRhinoClippingPlaneObject&>> {
        return {info, values::borrowed(CRhinoClippingPlaneObject::Cast(CRhinoObject::FromId(document, info.m_plane_id)))};
    };
    add(source.DocumentRuntimeSerialNumber(),
        source.RuntimeSerialNumber(),
        source.ViewportId(),
        source.ChangeCounter(),
        source.VP(),
        model,
        mark,
        marked,
        values::borrowed(source.DisplayPipeline()).transform([](const CRhinoDisplayPipeline& drawing) static { return std::tuple{drawing.RuntimeSerialNumber(), double{drawing.DpiScale()}}; }),
        source.FlatShade(),
        source.SelectedShade(),
        view.m_display_mode_id,
        view.m_view_type,
        view.SectionBehavior(),
        view.m_page_settings.m_width_mm,
        view.m_page_settings.m_height_mm,
        view.m_bShowWorldAxes,
        view.m_bShowConstructionGrid,
        view.m_bShowConstructionAxes,
        view.m_bShowConstructionZAxis,
        view.m_cplane.m_plane,
        view.m_cplane.m_grid_spacing,
        view.m_cplane.m_grid_line_count,
        view.m_cplane.m_grid_thick_frequency,
        view.m_cplane.m_bDepthBuffer,
        wallpaper.m_image_file_reference,
        wallpaper.m_bGrayScale,
        wallpaper.m_bHidden,
        traced.m_plane,
        traced.m_width,
        traced.m_height,
        traced.m_image_file_reference,
        traced.m_bGrayScale,
        traced.m_bHidden,
        traced.m_bFiltered,
        view.FocalBlurDistance(),
        view.FocalBlurAperture(),
        view.FocalBlurJitter(),
        view.FocalBlurSampleCount(),
        view.FocalBlurMode(),
        view.m_clipping_planes | std::views::transform(clipped));
}

auto Digest::accumulate(const CRhinoDoc& document) -> void {
    const CRhinoDocProperties& properties = document.Properties();
    const CRhinoAnnotationSettingsEx annotations = properties.GetAnnotationSettings();
    const ON_3dmRenderSettings& render = properties.RenderSettings();
    const ON_Skylight& skylight = render.Skylight();
    const ON_GroundPlane& ground = render.GroundPlane();
    const auto environment = [&render](ON_3dmRenderSettings::EnvironmentUsage usage) {
        return std::tuple{render.RenderEnvironmentOverride(usage), render.RenderEnvironmentId(usage, ON_3dmRenderSettings::EnvironmentPurpose::ForRendering)};
    };
    add(document.Manifest().ManifestContentVersionNumber(),
        properties.RenderMeshParameters().GeometrySettingsHash(),
        properties.AnalysisMeshSettings().GeometrySettingsHash(),
        annotations.ModelSpaceTextScale(),
        annotations.ModelSpaceHatchScale(),
        annotations.IsModelSpaceAnnotationScalingEnabled(),
        annotations.IsLayoutSpaceAnnotationScalingEnabled(),
        annotations.IsHatchScalingEnabled(),
        document.m_linetype_table.LinetypeScale(),
        properties.ModelUnitsAndTolerances(),
        properties.PageUnitsAndTolerances());
    add(render.m_ambient_light,
        render.m_background_style,
        render.m_background_color,
        render.m_background_bottom_color,
        render.m_background_bitmap_filename,
        render.m_embedded_image_file_id,
        render.m_bUseHiddenLights,
        render.m_bDepthCue,
        render.m_bFlatShade,
        render.m_bRenderBackfaces,
        render.m_bRenderPoints,
        render.m_bRenderCurves,
        render.m_bRenderIsoparams,
        render.m_bRenderMeshEdges,
        render.m_bRenderAnnotation,
        render.m_bScaleBackgroundToFit,
        render.m_bTransparentBackground,
        render.m_antialias_style,
        render.m_shadowmap_style,
        render.m_shadowmap_width,
        render.m_shadowmap_height,
        render.m_shadowmap_offset,
        render.m_bUsesAmbientAttr,
        render.m_bUsesBackgroundAttr,
        render.m_bUsesBackfaceAttr,
        render.m_bUsesPointsAttr,
        render.m_bUsesCurvesAttr,
        render.m_bUsesIsoparmsAttr,
        render.m_bUsesMeshEdgesAttr,
        render.m_bUsesAnnotationAttr,
        render.m_bUsesHiddenLightsAttr,
        render.Sun().DataCRC(0U),
        render.LinearWorkflow().DataCRC(0U),
        render.Dithering().DataCRC(0U),
        magic_enum::enum_values<ON_3dmRenderSettings::EnvironmentUsage>() | std::views::transform(environment));
    add(skylight.Enabled(),
        skylight.ShadowIntensity(),
        ground.Enabled(),
        ground.ShowUnderside(),
        ground.Altitude(),
        ground.AutoAltitude(),
        ground.ShadowOnly(),
        ground.MaterialInstanceId(),
        ground.TextureOffset(),
        ground.TextureOffsetLocked(),
        ground.TextureSize(),
        ground.TextureSizeLocked(),
        ground.TextureRotation());
    add(values::live_rows<&CRhinoLightTable::LightCount>(document.m_light_table));
}

}
