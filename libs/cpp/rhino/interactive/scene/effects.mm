#include "rhino/interactive/scene/effects.hpp"

#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#include <ankerl/unordered_dense.h>
#include <boost/scope/scope_exit.hpp>
#include <dispatch/data.h>
#include <magic_enum/magic_enum.hpp>
#include <magic_enum/magic_enum_flags.hpp>
#include <simd/packed.h>
#include <simd/vector_types.h>

#include <algorithm>
#include <array>
#include <bit>
#include <cmath>
#include <concepts>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <functional>
#include <limits>
#include <memory>
#include <numeric>
#include <optional>
#include <ranges>
#include <span>
#include <tuple>
#include <utility>
#include <variant>
#include <vector>

#include "graphics/shading/primitives.h"
#include "rhino/interactive/lists.h"
#include "rhino/interactive/scene/evaluations.hpp"
#include "rhino/interactive/scene/formats.hpp"
#include "rhino/interactive/scene/model.hpp"
#include "rhino/interactive/scene/screens.hpp"
#include "rhino/values/arguments.hpp"
#include "rhino/values/errors.h"
#include "rhino/values/errors.hpp"
#include "rhino/values/geometry.hpp"
#include "rhino/values/host.hpp"
#include "rhino/viewport/frames.h"

namespace rhino::interactive::scene {

namespace {

// --- [TYPES] ---------------------------------------------------------------------------

enum class Stage : std::uint8_t { vertex, fragment };

// --- [CONSTANTS] -----------------------------------------------------------------------

constexpr std::size_t inline_buffer_limit = 4096UZ;

constexpr std::size_t window_margin = 3UZ;

constexpr std::size_t window_segments = inline_buffer_limit / sizeof(Stroke_point) - window_margin;

constexpr auto skip = [] static noexcept {};

// --- [MODELS] --------------------------------------------------------------------------

struct Pipeline_format {
    NSUInteger raster_sample_count;
    MTLPixelFormat color_pixel_format;
    MTLPixelFormat secondary_color_pixel_format;
    MTLPixelFormat depth_pixel_format;
    MTLPixelFormat stencil_pixel_format;
    MTLBlendFactor destination;

    auto operator==(const Pipeline_format&) const -> bool = default;
};

struct Pipeline_entry {
    __weak id<MTLFunction> vertex;
    __weak id<MTLFunction> fragment;
    id<MTLRenderPipelineState> state;
    Pipeline_format format;
};

struct Piece {
    Stroke_point head;
    Stroke_point tail;
    ON_3dPoint start;
    ON_3dPoint end;
    std::array<double, 2> reach;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

constexpr auto comparison_of(Occlusion occlusion) noexcept -> MTLCompareFunction {
    switch (occlusion) {
    case Occlusion::hidden:
        return MTLCompareFunctionGreater;
    case Occlusion::tested:
        return MTLCompareFunctionLessEqual;
    case Occlusion::front:
        return MTLCompareFunctionAlways;
    }
    __builtin_verbose_trap("scene", "occlusion outside Occlusion");
}

auto depth_state_of(id<MTLDevice> device, MTLCompareFunction comparison) -> id<MTLDepthStencilState> {
    MTLDepthStencilDescriptor* const description = [MTLDepthStencilDescriptor new];
    description.depthCompareFunction = comparison;
    return [device newDepthStencilStateWithDescriptor:description];
}

auto packed(simd_float4 value) -> packed_float4 { return {value.x, value.y, value.z, value.w}; }

auto packed_point(const ON_3dPoint& point) -> packed_float3 { return {.x = static_cast<float>(point.x), .y = static_cast<float>(point.y), .z = static_cast<float>(point.z)}; }

auto rgba(ON_Color color) -> simd_float4 {
    const auto alpha = static_cast<float>(1.0 - color.FractionAlpha());
    return simd_float4{static_cast<float>(color.FractionRed()), static_cast<float>(color.FractionGreen()), static_cast<float>(color.FractionBlue()), 1.0F} * alpha;
}

auto projected(const ON_4dPoint& transformed) -> simd_float4 {
    return {static_cast<float>(transformed.x), static_cast<float>(transformed.y), static_cast<float>(0.5 * (transformed.w - transformed.z)), static_cast<float>(transformed.w)};
}

auto projected(const ON_Xform& clip, const ON_3dPoint& point) -> simd_float4 { return projected(clip * ON_4dPoint{point}); }

auto shifted(const Stroke_point& point, float along) -> Stroke_point { return {.clip = point.clip, .coord = point.coord, .along = point.along + along}; }

auto ends_of(bool opens, bool closes) noexcept -> Stroke_ends { return opens ? (closes ? stroke_ends_both : stroke_ends_start) : closes ? stroke_ends_finish : stroke_ends_joined; }

auto clip_xform_of(const View& view) -> std::optional<ON_Xform> {
    ON_Xform clip;
    return view.viewport && view.viewport->GetXform(ON::world_cs, ON::clip_cs, clip) ? std::optional{clip} : std::nullopt;
}

auto screen_of(const View& view, ON_2dPoint at) -> simd_float2 {
    const auto& port = view.port;
    return {
        static_cast<float>((2.0 * (at.x - std::min(port.left, port.right)) / std::abs(port.Width())) - 1.0),
        static_cast<float>(1.0 - (2.0 * (at.y - std::min(port.top, port.bottom)) / std::abs(port.Height())))
    };
}

auto screen_point(const ON_Xform& screen, const ON_3dPoint& point) -> std::optional<ON_2dPoint> {
    const ON_4dPoint homogeneous = point.IsValid() ? screen * ON_4dPoint{point} : ON_4dPoint::Zero;
    const auto divided = [&] {
        const ON_2dPoint at{ON_3dPoint{homogeneous}};
        return at.IsValid() ? std::optional{at} : std::nullopt;
    };
    return homogeneous.w > 0.0 ? divided() : std::nullopt;
}

auto accumulate_plane_equation(ON_SHA1& digest, const ON_PlaneEquation& equation) -> void {
    digest.AccumulateDouble(equation.x);
    digest.AccumulateDouble(equation.y);
    digest.AccumulateDouble(equation.z);
    digest.AccumulateDouble(equation.d);
}

auto accumulate_section_style(ON_SHA1& digest, const ON_SectionStyle& style) -> void {
    digest.AccumulateUnsigned8(std::to_underlying(style.BackgroundFillMode()));
    digest.AccumulateUnsigned32(static_cast<unsigned int>(style.BackgroundFillColor(false)));
    digest.AccumulateBool(style.BoundaryVisible());
    digest.AccumulateUnsigned32(static_cast<unsigned int>(style.BoundaryColor(false)));
    digest.AccumulateDouble(style.BoundaryWidthScale());
    digest.AccumulateUnsigned8(std::to_underlying(style.SectionFillRule()));
    digest.AccumulateInteger32(style.HatchIndex());
    digest.AccumulateDouble(style.HatchScale());
    digest.AccumulateDouble(style.HatchRotation());
    digest.AccumulateUnsigned32(static_cast<unsigned int>(style.HatchColor(false)));
    digest.AccumulateInteger32(style.BoundaryLinetypeIndex());
}

auto accumulate_layer(ON_SHA1& digest, const ON_Layer& layer, const ON_UUID& viewport_id) -> void {
    digest.AccumulateId(layer.Id());
    digest.AccumulateBool(layer.IsVisible());
    digest.AccumulateBool(layer.PerViewportIsVisible(viewport_id));
    digest.AccumulateBool(layer.IsLocked());
    digest.AccumulateUnsigned32(static_cast<unsigned int>(layer.Color()));
    digest.AccumulateUnsigned32(static_cast<unsigned int>(layer.PerViewportColor(viewport_id)));
    digest.AccumulateInteger32(layer.RenderMaterialIndex());
    digest.AccumulateInteger32(layer.LinetypeIndex());
    digest.AccumulateInteger32(layer.SectionStyleIndex());
    const auto section_style = values::borrowed(layer.CustomSectionStyle());
    digest.AccumulateBool(section_style.has_value());
    std::ranges::for_each(section_style, [&digest](const ON_SectionStyle& style) { accumulate_section_style(digest, style); });
}

auto accumulate_object_state(ON_SHA1& digest, const CRhinoObject& object, const ON_UUID& viewport_id) -> void {
    digest.AccumulateUnsigned32(object.RuntimeSerialNumber());
    digest.AccumulateBool(object.IsDeleted());
    digest.AccumulateBool(object.IsHidden());
    digest.AccumulateBool(object.IsLocked());
    digest.AccumulateInteger32(object.IsSelected(true));
    digest.AccumulateInteger32(object.IsHighlighted(BOOL32{1}));
    ON_SimpleArray<ON_COMPONENT_INDEX> components;
    digest.AccumulateInteger32(object.GetSelectedSubObjects(components));
    std::ranges::for_each(components, [&digest](const ON_COMPONENT_INDEX& component) {
        digest.AccumulateInteger32(static_cast<std::int32_t>(component.m_type));
        digest.AccumulateInteger32(component.m_index);
    });
    digest.AccumulateBool(object.PerViewportIsVisible(viewport_id));
    const CRhinoObjectAttributes& attributes = object.Attributes();
    digest.AccumulateUnsigned32(static_cast<unsigned int>(attributes.m_color));
    digest.AccumulateInteger32(static_cast<std::int32_t>(attributes.ColorSource()));
    digest.AccumulateInteger32(attributes.m_layer_index);
    digest.AccumulateInteger32(attributes.m_linetype_index);
    digest.AccumulateInteger32(attributes.SectionStyleIndex());
    const auto section_style = values::borrowed(attributes.CustomSectionStyle());
    digest.AccumulateBool(section_style.has_value());
    std::ranges::for_each(section_style, [&digest](const ON_SectionStyle& style) { accumulate_section_style(digest, style); });
    const auto layer = values::borrowed(object.ObjectLayerPtr());
    digest.AccumulateBool(layer.has_value());
    std::ranges::for_each(layer, [&](const CRhinoLayer& held) { accumulate_layer(digest, held, viewport_id); });
    const CRhinoMaterial& material = object.ObjectMaterial();
    digest.AccumulateUnsigned32(material.m_material_sn);
    digest.AccumulateId(material.RdkMaterialInstanceId());
    digest.AccumulateInteger32(material.m_textures.Count());
    std::ranges::for_each(material.m_textures, [&digest](const ON_Texture& texture) { digest.AccumulateSubHash(texture.ContentHash()); });
}

auto accumulate_light(ON_SHA1& digest, const CRhinoLight& entry, const ON_UUID& viewport_id) -> void {
    digest.AccumulateUnsigned32(entry.RuntimeSerialNumber());
    digest.AccumulateBool(entry.IsHidden());
    digest.AccumulateBool(entry.IsLocked());
    digest.AccumulateInteger32(entry.IsSelected(true));
    digest.AccumulateBool(entry.PerViewportIsVisible(viewport_id));
    ON_Light dynamic;
    const ON_Light& light = entry.GetDynamicLightLocation(dynamic) ? dynamic : entry.Light();
    digest.AccumulateId(light.m_light_id);
    digest.AccumulateBool(light.IsEnabled());
    digest.AccumulateInteger32(static_cast<std::int32_t>(light.Style()));
    digest.AccumulateInteger32(static_cast<std::int32_t>(light.CoordinateSystem()));
    digest.Accumulate3dPoint(light.Location());
    digest.Accumulate3dVector(light.Direction());
    digest.Accumulate3dVector(light.PerpindicularDirection());
    digest.AccumulateUnsigned32(static_cast<unsigned int>(light.Ambient()));
    digest.AccumulateUnsigned32(static_cast<unsigned int>(light.Diffuse()));
    digest.AccumulateUnsigned32(static_cast<unsigned int>(light.Specular()));
    digest.AccumulateDouble(light.Intensity());
    digest.AccumulateDouble(light.PowerWatts());
    digest.AccumulateDouble(light.ShadowIntensity());
    digest.AccumulateDouble(light.SpotAngleRadians());
    digest.AccumulateDouble(light.SpotExponent());
    digest.AccumulateDouble(light.HotSpot());
    digest.Accumulate3dVector(light.Attenuation());
    digest.Accumulate3dVector(light.Length());
    light.IsPointLight() || light.IsSpotLight() ? digest.AccumulateDouble(light.Radius()) : digest.Accumulate3dVector(light.Width());
}

auto source_hash_of(const CRhinoViewport& source, unsigned int document) -> ON_SHA1_Hash {
    ON_SHA1 digest;
    const ON_UUID viewport_id = source.ViewportId();
    const ON_3dmView& view = source.View();
    digest.AccumulateUnsigned32(source.DocumentRuntimeSerialNumber());
    digest.AccumulateId(viewport_id);
    digest.AccumulateUnsigned32(source.ChangeCounter());
    digest.AccumulateBool(source.FlatShade());
    digest.AccumulateBool(source.SelectedShade());
    digest.AccumulateId(view.m_display_mode_id);
    digest.AccumulateBool(view.m_bShowConstructionGrid);
    digest.AccumulateBool(view.m_bShowConstructionAxes);
    digest.AccumulateBool(view.m_bShowConstructionZAxis);
    digest.Accumulate3dPoint(view.m_cplane.m_plane.origin);
    digest.Accumulate3dVector(view.m_cplane.m_plane.xaxis);
    digest.Accumulate3dVector(view.m_cplane.m_plane.yaxis);
    digest.AccumulateDouble(view.m_cplane.m_grid_spacing);
    digest.AccumulateInteger32(view.m_cplane.m_grid_line_count);
    digest.AccumulateInteger32(view.m_cplane.m_grid_thick_frequency);
    digest.AccumulateBool(view.m_cplane.m_bDepthBuffer);
    digest.AccumulateFileReference(view.m_wallpaper_image.m_image_file_reference);
    digest.AccumulateBool(view.m_wallpaper_image.m_bGrayScale);
    digest.AccumulateBool(view.m_wallpaper_image.m_bHidden);
    digest.Accumulate3dPoint(view.m_trace_image.m_plane.origin);
    digest.Accumulate3dVector(view.m_trace_image.m_plane.xaxis);
    digest.Accumulate3dVector(view.m_trace_image.m_plane.yaxis);
    digest.AccumulateDouble(view.m_trace_image.m_width);
    digest.AccumulateDouble(view.m_trace_image.m_height);
    digest.AccumulateFileReference(view.m_trace_image.m_image_file_reference);
    digest.AccumulateBool(view.m_trace_image.m_bGrayScale);
    digest.AccumulateBool(view.m_trace_image.m_bHidden);
    digest.AccumulateBool(view.m_trace_image.m_bFiltered);
    digest.AccumulateDouble(view.FocalBlurDistance());
    digest.AccumulateDouble(view.FocalBlurAperture());
    digest.AccumulateDouble(view.FocalBlurJitter());
    digest.AccumulateUnsigned32(view.FocalBlurSampleCount());
    digest.AccumulateUnsigned32(std::to_underlying(view.FocalBlurMode()));
    digest.AccumulateInteger32(view.m_clipping_planes.Count());
    std::ranges::for_each(view.m_clipping_planes, [&](const ON_ClippingPlaneInfo& info) {
        accumulate_plane_equation(digest, info.m_plane_equation);
        digest.AccumulateId(info.m_plane_id);
        digest.AccumulateBool(info.m_bEnabled);
        digest.AccumulateBool(info.DepthEnabled());
        digest.AccumulateDouble(info.Depth());
        const auto plane_object = values::borrowed(CRhinoClippingPlaneObject::Cast(CRhinoObject::FromId(document, info.m_plane_id)));
        digest.AccumulateBool(plane_object.has_value());
        std::ranges::for_each(plane_object, [&](const CRhinoClippingPlaneObject& clip_object) {
            accumulate_object_state(digest, clip_object, viewport_id);
            digest.AccumulateBool(clip_object.IsDynamicDisplayEnabled());
            digest.AccumulateUnsigned32(clip_object.ClippingPlaneSurface().DataCRC(0U));
            const ON_ClippingPlane clip = clip_object.ClippingPlane();
            accumulate_plane_equation(digest, clip.m_plane.plane_equation);
            digest.AccumulateBool(clip.m_bEnabled);
            digest.AccumulateBool(clip.DepthEnabled());
            digest.AccumulateDouble(clip.Depth());
            digest.AccumulateBool(clip.ParticipationListsEnabled());
            digest.AccumulateBool(clip.ClipParticipationListsAreExclusionLists());
            const auto object_ids = values::borrowed(clip.ObjectClipParticipationList());
            digest.AccumulateBool(object_ids.has_value());
            std::ranges::for_each(object_ids, [&digest](const ON_UuidList& ids) {
                const auto span = values::elements_of(ids.Array(), static_cast<std::size_t>(std::max(0, ids.Count()))).value_or(std::span<const ON_UUID>{});
                digest.AccumulateUnsigned64(static_cast<ON__UINT64>(span.size()));
                std::ranges::for_each(span, [&digest](const ON_UUID& id) { digest.AccumulateId(id); });
            });
            const auto layer_ids = values::borrowed(clip.LayerClipParticipationList());
            digest.AccumulateBool(layer_ids.has_value());
            std::ranges::for_each(layer_ids, [&digest](const ON_SimpleArray<int>& ids) {
                digest.AccumulateInteger32(ids.Count());
                std::ranges::for_each(ids, [&digest](int id) { digest.AccumulateInteger32(id); });
            });
        });
    });
    return digest.Hash();
}

auto environment_hash_of(const CRhinoDoc& document, const ON_UUID& viewport_id) -> ON_SHA1_Hash {
    ON_SHA1 digest;
    const CRhinoDocProperties& properties = document.Properties();
    const CRhinoAnnotationSettingsEx annotations = properties.GetAnnotationSettings();
    const ON_3dmRenderSettings& render = properties.RenderSettings();
    const ON_Skylight& skylight = render.Skylight();
    const ON_GroundPlane& ground = render.GroundPlane();
    digest.AccumulateSubHash(properties.RenderMeshParameters().GeometrySettingsHash());
    digest.AccumulateSubHash(properties.AnalysisMeshSettings().GeometrySettingsHash());
    digest.AccumulateDouble(annotations.ModelSpaceTextScale());
    digest.AccumulateDouble(annotations.ModelSpaceHatchScale());
    digest.AccumulateBool(annotations.IsModelSpaceAnnotationScalingEnabled());
    digest.AccumulateBool(annotations.IsLayoutSpaceAnnotationScalingEnabled());
    digest.AccumulateBool(annotations.IsHatchScalingEnabled());
    digest.AccumulateDouble(document.m_linetype_table.LinetypeScale());
    digest.AccumulateUnsigned32(static_cast<unsigned int>(render.m_ambient_light));
    digest.AccumulateInteger32(render.m_background_style);
    digest.AccumulateUnsigned32(static_cast<unsigned int>(render.m_background_color));
    digest.AccumulateUnsigned32(static_cast<unsigned int>(render.m_background_bottom_color));
    digest.AccumulateString(render.m_background_bitmap_filename);
    digest.AccumulateId(render.m_embedded_image_file_id);
    digest.AccumulateBool(render.m_bUseHiddenLights);
    digest.AccumulateBool(render.m_bDepthCue);
    digest.AccumulateBool(render.m_bFlatShade);
    digest.AccumulateBool(render.m_bRenderBackfaces);
    digest.AccumulateBool(render.m_bRenderPoints);
    digest.AccumulateBool(render.m_bRenderCurves);
    digest.AccumulateBool(render.m_bRenderIsoparams);
    digest.AccumulateBool(render.m_bRenderMeshEdges);
    digest.AccumulateBool(render.m_bRenderAnnotation);
    digest.AccumulateBool(render.m_bScaleBackgroundToFit);
    digest.AccumulateBool(render.m_bTransparentBackground);
    digest.AccumulateInteger32(render.m_antialias_style);
    digest.AccumulateInteger32(render.m_shadowmap_style);
    digest.AccumulateInteger32(render.m_shadowmap_width);
    digest.AccumulateInteger32(render.m_shadowmap_height);
    digest.AccumulateDouble(render.m_shadowmap_offset);
    digest.AccumulateBool(render.m_bUsesAmbientAttr);
    digest.AccumulateBool(render.m_bUsesBackgroundAttr);
    digest.AccumulateBool(render.m_bUsesBackfaceAttr);
    digest.AccumulateBool(render.m_bUsesPointsAttr);
    digest.AccumulateBool(render.m_bUsesCurvesAttr);
    digest.AccumulateBool(render.m_bUsesIsoparmsAttr);
    digest.AccumulateBool(render.m_bUsesMeshEdgesAttr);
    digest.AccumulateBool(render.m_bUsesAnnotationAttr);
    digest.AccumulateBool(render.m_bUsesHiddenLightsAttr);
    digest.AccumulateUnsigned32(render.Sun().DataCRC(0U));
    digest.AccumulateUnsigned32(render.LinearWorkflow().DataCRC(0U));
    digest.AccumulateUnsigned32(render.Dithering().DataCRC(0U));
    digest.AccumulateBool(skylight.Enabled());
    digest.AccumulateDouble(skylight.ShadowIntensity());
    digest.AccumulateBool(ground.Enabled());
    digest.AccumulateBool(ground.ShowUnderside());
    digest.AccumulateDouble(ground.Altitude());
    digest.AccumulateBool(ground.AutoAltitude());
    digest.AccumulateBool(ground.ShadowOnly());
    digest.AccumulateId(ground.MaterialInstanceId());
    digest.Accumulate2dVector(ground.TextureOffset());
    digest.AccumulateBool(ground.TextureOffsetLocked());
    digest.Accumulate2dVector(ground.TextureSize());
    digest.AccumulateBool(ground.TextureSizeLocked());
    digest.AccumulateDouble(ground.TextureRotation());
    constexpr std::array usages{ON_3dmRenderSettings::EnvironmentUsage::Background, ON_3dmRenderSettings::EnvironmentUsage::Reflection, ON_3dmRenderSettings::EnvironmentUsage::Skylighting};
    std::ranges::for_each(usages, [&](ON_3dmRenderSettings::EnvironmentUsage usage) {
        digest.AccumulateBool(render.RenderEnvironmentOverride(usage));
        digest.AccumulateId(render.RenderEnvironmentId(usage, ON_3dmRenderSettings::EnvironmentPurpose::ForRendering));
    });
    std::ranges::for_each(values::live_rows<&CRhinoLightTable::LightCount>(document.m_light_table), [&](const CRhinoLight& entry) { accumulate_light(digest, entry, viewport_id); });
    return digest.Hash();
}

auto bind_bytes(id<MTLRenderCommandEncoder> encoder, Stage stage, std::span<const std::byte> bytes, NSUInteger index) -> bool {
    const auto attach_inline = [&] {
        switch (stage) {
        case Stage::vertex:
            [encoder setVertexBytes:bytes.data() length:bytes.size() atIndex:index];
            return true;
        case Stage::fragment:
            [encoder setFragmentBytes:bytes.data() length:bytes.size() atIndex:index];
            return true;
        }
    };
    const auto attach_buffer = [&](id<MTLBuffer> buffer) {
        switch (stage) {
        case Stage::vertex:
            [encoder setVertexBuffer:buffer offset:0U atIndex:index];
            return true;
        case Stage::fragment:
            [encoder setFragmentBuffer:buffer offset:0U atIndex:index];
            return true;
        }
    };
    const auto allocated = [&] {
        const id<MTLBuffer> buffer = [encoder.device newBufferWithBytes:bytes.data() length:bytes.size() options:MTLResourceStorageModeShared];
        return buffer != nil && attach_buffer(buffer);
    };
    return bytes.empty() ? attach_buffer(nil) : bytes.size() <= inline_buffer_limit ? attach_inline() : allocated();
}

}

// --- [SERVICES] ------------------------------------------------------------------------

struct Capture {
    struct Subject {
        std::variant<ON_UUID, std::uint32_t> item;
        std::optional<std::size_t> layer;
    };

    struct Detached_subject {
        std::uint32_t index;
        std::optional<std::size_t> layer;
    };

    struct Staging {
        id<MTLBuffer> buffer{};
        id<MTLCommandBuffer> command{};
    };

    struct Outline {
        std::weak_ptr<const Rows> rows;
        double diameter;
        std::vector<std::uint32_t> vertices;
        id<MTLBuffer> buffer{};
    };

    struct Shot {
        std::shared_ptr<const CDisplayPipelineAttributes> display{};
        std::vector<std::optional<CDisplayPipelineAttributes>> layer_modes{};
        std::shared_ptr<const ON_PostEffects> post_effects{};
        std::shared_ptr<const CRhinoAppAppearanceSettings> appearance{};
        std::vector<ON_3dmObjectAttributes> object_attributes{};
        std::vector<ON_Material> object_materials{};
        ON_3dmUnitsAndTolerances model_units{};
        ON_3dmUnitsAndTolerances page_units{};
        CRhinoAppGridSettings grid{};
        std::vector<ON_PlaneEquation> sections{};
        ON_SHA1_Hash projection{};
        ON_SHA1_Hash source{};
        ON_SHA1_Hash environment{};
        ON_SHA1_Hash objects{};
        std::optional<std::weak_ptr<const Rows>> geometry{};
        ON_Xform model{};
    };

    struct Slot {
        std::variant<std::monostate, rhino_handle, Shot> shown{};
        id<MTLTexture> texture{};
        unsigned int frame{};
    };

    std::unique_ptr<CRhinoViewport> port{};
    std::unique_ptr<CRhinoDisplayPipeline> pipeline{};
    std::unique_ptr<CRhinoDib> bitmap{};
    std::vector<Staging> staging{};
    std::vector<Slot> images{};
    std::vector<Slot> frames{};
    std::weak_ptr<const Rows> definition{};
    std::optional<std::vector<Subject>> subjects{};
    std::optional<Outline> contour{};

    auto outline(const Reader& reader, const ON_Curve& curve, double diameter) -> Outline& {
        const auto tessellate = [&] {
            const double extent = std::bit_ceil(static_cast<unsigned int>(std::ceil(diameter)));
            ON_PolylineCurve polyline;
            const bool converted = curve.IsPolyline(&polyline.m_pline) > 1 || RhinoConvertCurveToPolyline(curve, 0, 0, ON_DEFAULT_ANGLE_TOLERANCE, 0.0, 0.0, 0.25 / extent, 0.0, 0.0, polyline);
            const auto point = [](double x, double y) static {
                const auto word = [](double value) static { return static_cast<std::uint32_t>(std::lround(std::clamp(value, 0.0, 1.0) * 32767.0)); };
                return word(x) | (word(y) << 16U);
            };
            const auto edge = [point](const ON_3dPoint& from, const ON_3dPoint& to) {
                return std::array{point(from.x, from.y), point(std::midpoint(from.x, to.x), std::midpoint(from.y, to.y)), point(to.x, to.y)};
            };
            auto vertices =
                converted && polyline.IsClosed() ? polyline.m_pline | std::views::pairwise_transform(edge) | std::views::join | std::ranges::to<std::vector>() : std::vector<std::uint32_t>{};
            return Outline{.rows = reader.list().rows, .diameter = extent, .vertices = std::move(vertices)};
        };
        return contour && contour->diameter >= diameter && contour->rows.lock() == reader.list().rows ? *contour : contour.emplace(tessellate());
    }

    auto subjects_of(const Reader& reader, const rhino_inset& inset) -> const std::optional<std::vector<Subject>>& {
        const auto collect = [&] {
            ankerl::unordered_dense::set<ON_UUID, ON_UuidHasher> objects;
            ankerl::unordered_dense::set<std::uint32_t> geometry;
            const auto fresh = [&](const Subject& subject) {
                return subject.item.visit(values::Overloaded{[&](const ON_UUID& id) { return objects.insert(id).second; }, [&](std::uint32_t at) { return geometry.insert(at).second; }});
            };
            const auto subjects_at = [&](rhino_range ids, rhino_range shapes, std::optional<std::size_t> layer) {
                return std::views::concat(slice(reader.rows().objects, ids) | std::views::transform([layer](const ON_UUID& id) { return Subject{.item = id, .layer = layer}; }),
                    slice(reader.rows().inset_geometry, shapes) | std::views::transform([layer](std::uint32_t at) { return Subject{.item = at, .layer = layer}; }));
            };
            const auto layers = slice(reader.rows().inset_layers, inset.layers);
            auto styled = std::views::indices(layers.size())
                          | std::views::transform([&](std::size_t layer) { return subjects_at(layers[layer].objects, layers[layer].geometry, layer); })
                          | std::views::join
                          | std::ranges::to<std::vector>();
            const auto ordered = [&] {
                std::vector<Subject> result;
                std::ranges::for_each(subjects_at(inset.objects, inset.geometry, std::nullopt), [&](Subject subject) { fresh(subject) ? result.push_back(subject) : skip(); });
                result.append_range(styled | std::views::as_rvalue);
                return result;
            };
            const auto unique = values::each(styled, [&](const Subject& subject) { return values::require(fresh(subject), values::Rhino_error::invalid); });
            subjects = unique ? std::optional{ordered()} : std::nullopt;
            definition = reader.list().rows;
        };
        definition.lock() == reader.list().rows ? skip() : collect();
        return subjects;
    }

    template <typename Object, typename Shape>
    static auto detached(const ON_3dmObjectAttributes& attributes, std::unique_ptr<Shape> geometry, auto install) -> std::unique_ptr<CRhinoObject> {
        auto object = std::make_unique<Object>(attributes);
        std::invoke(install, *object, std::move(geometry));
        return object->Geometry() != nullptr ? std::move(object) : nullptr;
    }

    static auto detached(const Geometry& geometry, const ON_Xform& model, const ON_3dmObjectAttributes& attributes) -> std::unique_ptr<CRhinoObject> {
        const auto transformed = [&]<typename Object, typename Shape>(std::type_identity<Object>, std::unique_ptr<Shape> copy, auto install) {
            return copy && (model.IsIdentity() || copy->Transform(model)) ? detached<Object>(attributes, std::move(copy), install) : nullptr;
        };
        return geometry.visit(values::Overloaded{
            [&](const std::shared_ptr<const ON_Brep>& shape) {
                return transformed(std::type_identity<CRhinoBrepObject>{}, std::make_unique<ON_Brep>(*shape), [](auto& object, auto copy) static { object.SetBrep(copy.release()); });
            },
            [&](const std::shared_ptr<const ON_Mesh>& shape) {
                return transformed(std::type_identity<CRhinoMeshObject>{}, std::make_unique<ON_Mesh>(*shape), [](auto& object, auto copy) static { object.SetMesh(copy.release()); });
            },
            [&](const std::shared_ptr<const ON_Curve>& shape) {
                return transformed(
                    std::type_identity<CRhinoCurveObject>{}, std::unique_ptr<ON_Curve>{shape->DuplicateCurve()}, [](auto& object, auto copy) static { object.SetCurve(copy.release()); });
            },
            [&](const std::shared_ptr<const ON_Surface>& shape) {
                const auto extrusion = values::borrowed(ON_Extrusion::Cast(shape.get()));
                return extrusion
                           ? transformed(
                                 std::type_identity<CRhinoExtrusionObject>{}, std::make_unique<ON_Extrusion>(*extrusion), [](auto& object, auto copy) static { object.SetExtrusion(copy.release()); })
                           : transformed(std::type_identity<CRhinoSurfaceObject>{}, std::unique_ptr<ON_Surface>{shape->DuplicateSurface()}, [](auto& object, auto copy) static {
                                 object.SetSurface(copy.release());
                             });
            },
            [&](const std::shared_ptr<const ON_SubD>& shape) {
                return transformed(std::type_identity<CRhinoSubDObject>{}, std::make_unique<ON_SubD>(*shape), [](auto& object, auto copy) static { object.SetSubD(*copy); });
            },
            [&](const std::shared_ptr<const ON_PointCloud>& shape) {
                return transformed(std::type_identity<CRhinoPointCloudObject>{}, std::make_unique<ON_PointCloud>(*shape), [](auto& object, auto copy) static { object.SetPointCloud(*copy); });
            },
            []<typename Shape>(const std::shared_ptr<const Shape>&) static -> std::unique_ptr<CRhinoObject>
                requires(std::same_as<Shape, ON_Hatch> || std::same_as<Shape, ON_Annotation> || std::same_as<Shape, ON_TextDot> || std::same_as<Shape, ON_Light> || std::same_as<Shape, ON_NurbsCage>)
            { return nullptr; }
            });
    }

    static auto slot_at(std::vector<Slot>& slots, std::uint32_t run, std::uint32_t copies) -> Slot& {
        slots.resize(std::max<std::size_t>(copies, std::size_t{run} + 1U));
        return slots[run];
    }

    auto upload(Slot& slot, CRhinoDisplayPipeline& target, MTLPixelFormat format, int width, int height, NSUInteger stride, std::span<const std::byte> bytes) -> id<MTLTexture> {
        const id<MTLDevice> device = target.GetMetalDevice();
        const id<MTLCommandQueue> queue = target.GetMetalCommandQueue();
        const auto run = [&] -> id<MTLTexture> {
            const auto columns = static_cast<NSUInteger>(width);
            const auto rows = static_cast<NSUInteger>(height);
            const auto size = static_cast<std::size_t>(stride) * static_cast<std::size_t>(rows);
            slot.shown = std::monostate{};
            const auto allocate_texture = [&] {
                MTLTextureDescriptor* const description = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:format width:columns height:rows mipmapped:NO];
                description.storageMode = MTLStorageModePrivate;
                description.usage = MTLTextureUsageShaderRead;
                slot.texture = [device newTextureWithDescriptor:description];
                return slot.texture != nil;
            };
            const bool textured =
                (slot.texture != nil && slot.texture.device == device && slot.texture.pixelFormat == format && slot.texture.width == columns && slot.texture.height == rows) || allocate_texture();
            const auto transfer = [&] -> id<MTLTexture> {
                const auto idle = std::ranges::find_if(staging, [](const Staging& entry) { return entry.command == nil || entry.command.status >= MTLCommandBufferStatusCompleted; });
                Staging& stage = idle != staging.end() ? *idle : staging.emplace_back();
                const auto grow = [&] {
                    stage.buffer = [device newBufferWithLength:static_cast<NSUInteger>(size) options:MTLResourceStorageModeShared | MTLResourceCPUCacheModeWriteCombined];
                    return stage.buffer != nil;
                };
                const bool buffered = (stage.buffer != nil && stage.buffer.device == device && stage.buffer.length >= size) || grow();
                const auto blit = [&](std::span<std::byte> destination) -> id<MTLTexture> {
                    const id<MTLCommandBuffer> command = [queue commandBuffer];
                    const id<MTLBlitCommandEncoder> copy = command != nil ? [command blitCommandEncoder] : nil;
                    const auto commit = [&] -> id<MTLTexture> {
                        std::ranges::copy(bytes.first(size), destination.begin());
                        [copy copyFromBuffer:stage.buffer
                                   sourceOffset:0U
                              sourceBytesPerRow:stride
                            sourceBytesPerImage:static_cast<NSUInteger>(size)
                                     sourceSize:MTLSizeMake(columns, rows, 1U)
                                      toTexture:slot.texture
                               destinationSlice:0U
                               destinationLevel:0U
                              destinationOrigin:MTLOriginMake(0U, 0U, 0U)];
                        [copy endEncoding];
                        stage.command = command;
                        [command commit];
                        return slot.texture;
                    };
                    return copy != nil ? commit() : nil;
                };
                return buffered ? values::elements_of(static_cast<std::byte*>(stage.buffer.contents), size).transform(blit).value_or(nil) : nil;
            };
            return textured ? transfer() : nil;
        };
        return device != nil && queue != nil && width > 0 && height > 0 && stride > 0U && stride <= bytes.size() / static_cast<std::size_t>(height) ? run() : nil;
    }

    auto pixels(CRhinoDisplayPipeline& target, const viewport::Bitmap& picture, rhino_handle handle, std::uint32_t run, std::uint32_t copies) -> id<MTLTexture> {
        Slot& slot = slot_at(images, run, copies);
        const auto format = [](CRhinoDisplayEngine::PixelFormat layout) static {
            switch (layout) {
            case CRhinoDisplayEngine::PixelFormat::RGBA32F:
                return MTLPixelFormatRGBA32Float;
            case CRhinoDisplayEngine::PixelFormat::RGBA16F:
                return MTLPixelFormatRGBA16Float;
            case CRhinoDisplayEngine::PixelFormat::RGBA8:
                return MTLPixelFormatRGBA8Unorm;
            case CRhinoDisplayEngine::PixelFormat::BGRA8:
                return MTLPixelFormatBGRA8Unorm;
            }
        };
        const auto load = [&] -> id<MTLTexture> {
            const id<MTLTexture> uploaded = upload(slot, target, format(picture.format), picture.width, picture.height, static_cast<NSUInteger>(picture.row_stride), picture.pixels);
            const auto record = [&] {
                slot.shown = handle;
                return uploaded;
            };
            return uploaded != nil ? record() : nil;
        };
        const bool matched =
            slot.shown.visit(values::Overloaded{[handle](rhino_handle held) { return held == handle; }, [](const values::One_of<std::monostate, Shot> auto&) static { return false; }});
        return matched && slot.texture != nil && slot.texture.device == target.GetMetalDevice() ? slot.texture : load();
    }

    auto model(const Reader& reader, const rhino_inset& inset, CRhinoDisplayPipeline& parent, const ON_3dPoint& center, double zoom, int side, std::uint32_t run, std::uint32_t copies)
        -> id<MTLTexture> {
        Slot& slot = slot_at(frames, run, copies);
        const auto target = std::bit_cast<ON_UUID>(inset.viewport);
        const CRhinoViewport* const source = ON_UuidIsNil(target) ? parent.GetRhinoVP() : CRhinoViewport::FromViewportId(target);
        const bool same_viewport = source == parent.GetRhinoVP();
        const auto& current = reader.evaluation().frame;
        const bool available =
            side > 0 && source != nullptr && current && current->view.viewport && current->view.document && source->DocumentRuntimeSerialNumber() == current->view.document->RuntimeSerialNumber();
        const ON_Xform model = parent.ModelTransform();
        const auto axes = places_of(reader, inset.camera_axes);
        const auto aligned = [&](const ON_BoundingBox& bounds) -> std::optional<ON_Viewport> {
            const ON_Plane plane{center, model * ON_3dVector{axes.front()}, model * ON_3dVector{axes.back()}};
            ON_Viewport camera;
            const double half = 0.5 * side / (zoom * reader.evaluation().dpi);
            const double extent = bounds.IsValid() ? bounds.Center().DistanceTo(center) + 0.5 * bounds.Diagonal().Length() : 0.0;
            const double distance = extent + std::max(extent, half);
            const double near = distance - extent;
            const double far = distance + extent + near;
            const ON_3dVector shared = ON_CrossProduct(camera.CameraDirection(), plane.zaxis);
            return plane.IsValid() && ON_IsValidPositiveNumber(half) && camera.SetCameraLocation(center + plane.zaxis * distance) && (shared.IsTiny() || camera.SetCameraUp(shared))
                           && camera.SetCameraDirection(-plane.zaxis) && camera.SetCameraUp(plane.yaxis) && camera.SetTargetPoint(center) && camera.SetFrustum(-half, half, -half, half, near, far)
                           && camera.SetScreenPort(0, side, side, 0)
                       ? std::optional{camera}
                       : std::nullopt;
        };
        const auto framed = [&] -> std::optional<ON_Viewport> {
            ON_Viewport camera = same_viewport ? *current->view.viewport : source->VP();
            ON_Xform clip;
            const int width = camera.ScreenPortWidth();
            const int height = camera.ScreenPortHeight();
            const auto focus = width > 0 && height > 0 && camera.GetXform(ON::world_cs, ON::clip_cs, clip) ? screen_point(camera.ClipModInverseXform() * clip, center) : std::nullopt;
            return focus.and_then([&](const ON_2dPoint& point) {
                const auto source_pipeline = values::borrowed(source->DisplayPipeline());
                const double source_dpi = same_viewport || !source_pipeline ? current->view.dpi : dpi_of(*source_pipeline);
                const double half = 0.5 * side / zoom * source_dpi / current->view.dpi;
                const double across = half * camera.FrustumWidth() / width;
                const double up = half * camera.FrustumHeight() / height;
                const double x = std::lerp(camera.FrustumLeft(), camera.FrustumRight(), 0.5 * (point.x + 1.0));
                const double y = std::lerp(camera.FrustumBottom(), camera.FrustumTop(), 0.5 * (point.y + 1.0));
                camera.UnlockFrustumSymmetry();
                return camera.SetFrustum(x - across, x + across, y - up, y + up, camera.FrustumNear(), camera.FrustumFar()) && camera.SetScreenPort(0, side, side, 0) ? std::optional{camera}
                                                                                                                                                                      : std::nullopt;
            });
        };
        const auto points = places_of(reader, inset.section);
        const auto sectioned = [&](std::size_t index) -> std::expected<ON_PlaneEquation, values::Rhino_error> {
            const auto first = static_cast<std::ptrdiff_t>(pair * index);
            ON_PlaneEquation equation = ON_PlaneEquation::CreateFromPointAndNormal(points[first], ON_3dVector{points[first + 1]});
            const ON_PlaneEquation unit = equation.IsSet() && equation.Transform(parent.ModelTransform()) ? equation.UnitizedPlaneEquation() : ON_PlaneEquation::NanPlaneEquation;
            return values::require(unit.IsSet(), values::Rhino_error::invalid).transform([&] { return unit; });
        };
        const auto render = [&](const std::vector<ON_PlaneEquation>& sections) -> id<MTLTexture> {
            const auto mode = std::bit_cast<ON_UUID>(inset.mode);
            const ON_UUID display = ON_UuidIsNil(mode) && !same_viewport ? source->View().m_display_mode_id : mode;
            const auto* const attributes = ON_UuidIsNil(display) ? parent.DisplayAttrs() : CRhinoDisplayAttrsMgr::FindDisplayAttrs(display);
            const CRhinoDoc& document = *current->view.document;
            const unsigned int document_serial = document.RuntimeSerialNumber();
            const ON_UUID viewport_id = source->ViewportId();
            const bool same = pipeline && pipeline->ClonedFrom() == parent.RuntimeSerialNumber();
            const auto* const channel = parent.ChannelAttrs();
            const bool regenerated = slot.frame != current->serial && (!same_viewport || channel == nullptr || channel->m_bFramebufferCleared);
            const auto layers = slice(reader.rows().inset_layers, inset.layers);
            const auto& authored = subjects_of(reader, inset);
            const bool selection = magic_enum::enum_flags_test(inset.flags, rhino_inset_flags_selection);
            const auto layer_mode = [](const rhino_inset_layer& layer) static {
                const auto id = std::bit_cast<ON_UUID>(layer.mode);
                return ON_UuidIsNil(id) ? std::nullopt : values::borrowed(CRhinoDisplayAttrsMgr::FindDisplayAttrs(id));
            };
            const auto capture = [&](const ON_Viewport& camera, const auto& found, const auto& geometry) -> std::expected<id<MTLTexture>, values::Rhino_error> {
                const auto object_of = [](const auto& row) -> const CRhinoObject& { return row.first.get(); };
                const auto group = [&](const auto& row) { return row.second.transform([&](std::size_t index) -> const rhino_inset_layer& { return layers[index]; }); };
                const CRhinoDocProperties& properties = document.Properties();
                const ON_3dmRenderSettings& render_settings = properties.RenderSettings();
                const CRhinoAppSettings& app_settings = RhinoApp().AppSettings();
                const ON_SHA1_Hash projection = camera.ViewProjectionContentHash();
                const ON_SHA1_Hash source_hash = source_hash_of(*source, document_serial);
                const ON_SHA1_Hash environment_hash = environment_hash_of(document, viewport_id);
                ON_SHA1 drawn;
                std::ranges::for_each(found, [&](const auto& subject) {
                    accumulate_object_state(drawn, object_of(subject), viewport_id);
                    const auto layer = group(subject);
                    drawn.AccumulateId(layer.transform([](const rhino_inset_layer& row) static { return std::bit_cast<ON_UUID>(row.mode); }).value_or(ON_nil_uuid));
                    drawn.AccumulateUnsigned32(layer.transform([](const rhino_inset_layer& row) static { return row.ink.argb; }).value_or(0U));
                });
                const ON_SHA1_Hash objects_hash = drawn.Hash();
                const auto object_attributes_of = [&](const auto& row) -> const ON_3dmObjectAttributes& { return object_of(row).Attributes(); };
                const auto object_material_of = [&](const auto& row) -> const ON_Material& { return object_of(row).ObjectMaterial(); };
                const auto matches = [&](const Shot& held) {
                    return held.projection == projection && held.source == source_hash && held.environment == environment_hash && held.objects == objects_hash && held.sections == sections
                           && (geometry.empty() ? !held.geometry : held.geometry && held.geometry->lock() == reader.list().rows && held.model == model) && held.display != nullptr
                           && *held.display == *attributes && held.model_units == properties.ModelUnitsAndTolerances()
                           && std::ranges::equal(held.layer_modes,
                               layers,
                               [&](const std::optional<CDisplayPipelineAttributes>& saved, const rhino_inset_layer& layer) {
                                   const auto current_mode = layer_mode(layer);
                                   return saved ? current_mode && *saved == *current_mode : !current_mode;
                               })
                           && held.page_units == properties.PageUnitsAndTolerances() && held.post_effects != nullptr && *held.post_effects == render_settings.PostEffects()
                           && held.grid == app_settings.GridSettings() && held.appearance != nullptr && *held.appearance == app_settings.AppearanceSettings()
                           && std::ranges::equal(held.object_attributes, found, std::equal_to{}, std::identity{}, object_attributes_of)
                           && std::ranges::equal(held.object_materials, found, std::equal_to{}, std::identity{}, object_material_of);
                };
                const auto matched = [&] {
                    return slot.shown.visit(values::Overloaded{[&](const Shot& held) { return matches(held); }, [](const values::One_of<std::monostate, rhino_handle> auto&) static { return false; }});
                };
                const bool fresh = same && !regenerated && slot.texture != nil && slot.texture.device == parent.GetMetalDevice() && matched();
                const auto build_shot = [&] {
                    return Shot{
                        .display = std::make_shared<const CDisplayPipelineAttributes>(*attributes),
                        .layer_modes = layers | std::views::transform([&](const rhino_inset_layer& layer) {
                            return layer_mode(layer).transform([](const CDisplayPipelineAttributes& skin) static { return skin; });
                        }) | std::ranges::to<std::vector>(),
                        .post_effects = std::make_shared<const ON_PostEffects>(render_settings.PostEffects()),
                        .appearance = std::make_shared<const CRhinoAppAppearanceSettings>(app_settings.AppearanceSettings()),
                        .object_attributes = found | std::views::transform(object_attributes_of) | std::ranges::to<std::vector>(),
                        .object_materials = found | std::views::transform(object_material_of) | std::ranges::to<std::vector>(),
                        .model_units = properties.ModelUnitsAndTolerances(),
                        .page_units = properties.PageUnitsAndTolerances(),
                        .grid = app_settings.GridSettings(),
                        .sections = sections,
                        .projection = projection,
                        .source = source_hash,
                        .environment = environment_hash,
                        .objects = objects_hash,
                        .geometry = geometry.empty() ? std::nullopt : std::optional{std::weak_ptr<const Rows>{reader.list().rows}},
                        .model = model
                    };
                };
                const auto draw = [&] -> std::expected<id<MTLTexture>, values::Rhino_error> {
                    CRhinoViewport& destination = port ? *port : *(port = std::make_unique<CRhinoViewport>());
                    destination.CopyFrom(*source, false, true);
                    std::vector<std::unique_ptr<CRhinoObject>> duplicates;
                    const auto styled = [&](std::unique_ptr<CRhinoObject> object, std::optional<const rhino_inset_layer&> appearance) {
                        return values::present(object.get(), values::Rhino_error::declined).and_then([&](CRhinoObject& preview) {
                            CRhinoObjectAttributes& settings = preview.Attributes();
                            const auto id = appearance.transform([](const rhino_inset_layer& layer) static { return std::bit_cast<ON_UUID>(layer.mode); }).value_or(ON_nil_uuid);
                            ON_DisplayMaterialRef reference;
                            reference.m_viewport_id = destination.ViewportId();
                            reference.m_display_material_id = id;
                            return values::require(ON_UuidIsNil(id) || settings.AddDisplayMaterialRef(reference), values::Rhino_error::declined).transform([&] {
                                std::ranges::for_each(appearance, [&](const rhino_inset_layer& layer) {
                                    const auto ink = layer.ink;
                                    ink.argb != 0U ? [&] {
                                        settings.SetColorSource(ON::color_from_object);
                                        settings.m_color = values::color_of(ink);
                                    }()
                                                   : skip();
                                });
                                duplicates.emplace_back(std::move(object));
                                return std::cref(preview);
                            });
                        });
                    };
                    const auto selected = [&](const auto& row) -> std::expected<std::reference_wrapper<const CRhinoObject>, values::Rhino_error> {
                        const CRhinoObject& object = object_of(row);
                        const auto layer = group(row);
                        return layer && (!ON_UuidIsNil(std::bit_cast<ON_UUID>(layer->mode)) || layer->ink.argb != 0U) ? styled(std::unique_ptr<CRhinoObject>{object.DuplicateRhinoObject()}, layer)
                                                                                                                      : std::cref(object);
                    };
                    const auto preview = [&](const Detached_subject& subject) {
                        return styled(detached(reader.rows().geometries[subject.index], model, document.DefaultObjectAttributes()),
                            subject.layer.transform([&](std::size_t index) -> const rhino_inset_layer& { return layers[index]; }));
                    };
                    const auto add_sections = [&] {
                        ON_3dmView view = destination.View();
                        const auto add = [&](const ON_PlaneEquation& equation) -> std::expected<void, values::Rhino_error> {
                            ON_ClippingPlaneInfo clip;
                            clip.m_plane_equation = equation;
                            clip.m_bEnabled = true;
                            return values::require(ON_CreateUuid(clip.m_plane_id), values::Rhino_error::failed).transform([&] { view.m_clipping_planes.Append(clip); });
                        };
                        return values::each(sections, add).transform([&] { destination.SetView(view); });
                    };
                    const auto raster = [&](const ObjectArray& objects) -> id<MTLTexture> {
                        auto* const copy = same ? pipeline.get() : (pipeline = std::unique_ptr<CRhinoDisplayPipeline>{parent.ClonePipeline(destination)}).get();
                        CRhinoDib& buffer = bitmap && bitmap->Width() == side && bitmap->Height() == side ? *bitmap : *(bitmap = std::make_unique<CRhinoDib>(side, side, 32));
                        CDisplayPipelineAttributes style{*attributes};
                        style.m_bDisableConduits = true;
                        const auto sample = [&](CRhinoDisplayPipeline& cloned) {
                            cloned.SetCustomDrawList(objects);
                            const auto restore = boost::scope::make_scope_exit([&cloned] noexcept { values::contain([&cloned] { cloned.SetCustomDrawList(ObjectArray{}); }); });
                            return values::require(cloned.DrawToDib(buffer, side, side, style), values::Rhino_error::failed).and_then([&] {
                                return values::elements_of(buffer.FindDIBBits(CRhinoDib::ComponentOrders::BGRA), std::size_t{buffer.ScanWidth()} * static_cast<std::size_t>(side));
                            });
                        };
                        const auto store = [&](std::span<const BYTE> bytes) -> id<MTLTexture> {
                            const id<MTLTexture> uploaded = upload(slot, parent, MTLPixelFormatBGRA8Unorm, side, side, buffer.ScanWidth(), std::as_bytes(bytes));
                            const auto record = [&] {
                                slot.shown = build_shot();
                                slot.frame = current->serial;
                                return uploaded;
                            };
                            return uploaded != nil ? record() : nil;
                        };
                        return values::present(copy, values::Rhino_error::missing).and_then(sample).transform(store).value_or(nil);
                    };
                    return (sections.empty() ? std::expected<void, values::Rhino_error>{} : add_sections())
                        .and_then([&] { return values::require(destination.SetVP(camera, BOOL32{1}, BOOL32{0}), values::Rhino_error::declined); })
                        .and_then([&] {
                            return values::traverse(found, selected).and_then([&](const auto& entries) {
                                return values::traverse(geometry, preview).and_then([&](const auto& drafted) {
                                    const auto address = [](const CRhinoObject& object) static { return &object; };
                                    return values::simple_array_of(std::views::concat(entries, drafted), address).transform(raster);
                                });
                            });
                        });
                };
                return fresh ? std::expected<id<MTLTexture>, values::Rhino_error>{slot.texture} : draw();
            };
            const auto draw = [&] {
                const auto resolve = [document_serial](const Subject& subject) {
                    return subject.item.visit<std::optional<std::pair<std::reference_wrapper<const CRhinoObject>, std::optional<std::size_t>>>>(values::Overloaded{
                        [&](const ON_UUID& id) {
                            return values::borrowed(CRhinoObject::FromId(document_serial, id)).transform([&](const CRhinoObject& object) { return std::pair{std::cref(object), subject.layer}; });
                        },
                        [](std::uint32_t) static { return std::nullopt; }
                    });
                };
                const auto detached_subject = [](const Subject& subject) static {
                    return subject.item.visit<std::optional<Detached_subject>>(
                        values::Overloaded{[](const ON_UUID&) static { return std::nullopt; }, [&](std::uint32_t index) { return Detached_subject{.index = index, .layer = subject.layer}; }});
                };
                auto found = *authored | std::views::transform(resolve) | std::views::join | std::ranges::to<std::vector>();
                const auto geometry = *authored | std::views::transform(detached_subject) | std::views::join | std::ranges::to<std::vector>();
                const auto include_selection = [&] {
                    CRhinoObjectIterator selected{document, CRhinoObjectIterator::normal_or_locked_objects, CRhinoObjectIterator::active_and_reference_objects};
                    selected.SetViewportFilter(*source);
                    selected.EnableSelectedFilter(true, true);
                    selected.EnableVisibleFilter(true);
                    ankerl::unordered_dense::set<ON_UUID, ON_UuidHasher> explicit_ids;
                    explicit_ids.reserve(found.size());
                    std::ranges::for_each(found, [&](const auto& row) { explicit_ids.insert(row.first.get().ModelObjectId()); });
                    const auto addition = [&](const CRhinoObject& object) -> std::optional<std::ranges::range_value_t<decltype(found)>> {
                        return !explicit_ids.contains(object.ModelObjectId()) ? std::optional{std::pair{std::cref(object), std::optional<std::size_t>{}}} : std::nullopt;
                    };
                    found.append_range(values::objects_in(selected) | std::views::transform(addition) | std::views::join);
                };
                selection ? include_selection() : skip();
                const bool restricted = selection || !authored->empty();
                const auto camera = [&] {
                    const auto extent = std::ranges::fold_left(std::views::concat(found | std::views::transform([](const auto& row) static { return row.first.get().BoundingBox(); }),
                                                                   geometry | std::views::transform([&](const Detached_subject& subject) {
                                                                       auto box = reader.rows().geometries[subject.index].visit([](const auto& shape) static { return shape->BoundingBox(); });
                                                                       box.Transform(model);
                                                                       return box;
                                                                   })),
                        restricted ? ON_BoundingBox::EmptyBoundingBox : document.BoundingBox(false, false, true),
                        [](ON_BoundingBox accumulated, const ON_BoundingBox& next) static {
                            accumulated.Union(next);
                            return accumulated;
                        });
                    return aligned(extent);
                };
                return restricted && found.empty() && geometry.empty()
                           ? nil
                           : (axes.empty() ? framed() : camera()).transform([&](const ON_Viewport& projection) { return capture(projection, found, geometry).value_or(nil); }).value_or(nil);
            };
            return attributes == nullptr || !authored
                           || std::ranges::any_of(layers, [&](const rhino_inset_layer& layer) { return !ON_UuidIsNil(std::bit_cast<ON_UUID>(layer.mode)) && !layer_mode(layer); })
                       ? nil
                       : draw();
        };
        return available ? values::traverse(std::views::indices(points.size() / pair), sectioned).transform(render).value_or(nil) : nil;
    }
};

struct Shaders {
    id<MTLDevice> device;
    id<MTLLibrary> library;
    id<MTLFunction> project;
    id<MTLFunction> stroke;
    id<MTLFunction> ink;
    id<MTLFunction> gradient;
    id<MTLFunction> scatter;
    id<MTLFunction> dust;
    id<MTLFunction> magnified;
    std::array<id<MTLDepthStencilState>, magic_enum::enum_count<Occlusion>()> depths;
    std::vector<Pipeline_entry> pipelines{};
    std::vector<Piece> pieces{};
    std::vector<Stroke_point> points{};
    std::vector<Gradient_stop> stops{};

    explicit Shaders(id<MTLDevice> target)
        : device{target},
          library{[target] -> id<MTLLibrary> {
              static constexpr auto archive = std::to_array<std::uint8_t>({
#embed EFFECTS_METALLIB
              });
              const dispatch_data_t data = dispatch_data_create(archive.data(), archive.size(), nullptr, nullptr);
              return data != nil ? [target newLibraryWithData:data error:nullptr] : nil;
          }()},
          project{[library newFunctionWithName:@"project"]},
          stroke{[library newFunctionWithName:@"stroke"]},
          ink{[library newFunctionWithName:@"ink"]},
          gradient{[library newFunctionWithName:@"gradient"]},
          scatter{[library newFunctionWithName:@"scatter"]},
          dust{[library newFunctionWithName:@"dust"]},
          magnified{[library newFunctionWithName:@"magnified"]},
          depths{std::apply([target](auto... occlusions) { return std::array{depth_state_of(target, comparison_of(occlusions))...}; }, magic_enum::enum_values<Occlusion>())} {
    }

    auto depth(Occlusion occlusion) const -> id<MTLDepthStencilState> { return depths[std::to_underlying(occlusion)]; }
};

namespace {

struct Render_pass {
    id<MTLDevice> device;
    id<MTLRenderCommandEncoder> encoder;
    std::reference_wrapper<Shaders> shaders;
    rhino_frame frame;

    auto bound(id<MTLFunction> vertex, id<MTLFunction> fragment, MTLBlendFactor destination, Occlusion occlusion) const -> std::optional<id<MTLRenderCommandEncoder>> {
        const id<MTLDepthStencilState> depth_test = shaders.get().depth(occlusion);
        const auto resolve = [&] -> std::optional<id<MTLRenderCommandEncoder>> {
            const Pipeline_format format{
                .raster_sample_count = frame.raster_sample_count,
                .color_pixel_format = static_cast<MTLPixelFormat>(frame.color_pixel_formats[0]),
                .secondary_color_pixel_format = static_cast<MTLPixelFormat>(frame.color_pixel_formats[1]),
                .depth_pixel_format = static_cast<MTLPixelFormat>(frame.depth_pixel_format),
                .stencil_pixel_format = static_cast<MTLPixelFormat>(frame.stencil_pixel_format),
                .destination = destination
            };
            auto& entries = shaders.get().pipelines;
            const auto found = std::ranges::find_if(entries, [&](const Pipeline_entry& entry) { return entry.vertex == vertex && entry.fragment == fragment && entry.format == format; });
            const auto build_state = [&] -> id<MTLRenderPipelineState> {
                MTLRenderPipelineDescriptor* const description = [MTLRenderPipelineDescriptor new];
                description.vertexFunction = vertex;
                description.fragmentFunction = fragment;
                description.rasterSampleCount = format.raster_sample_count;
                description.depthAttachmentPixelFormat = format.depth_pixel_format;
                description.stencilAttachmentPixelFormat = format.stencil_pixel_format;
                description.colorAttachments[1].pixelFormat = format.secondary_color_pixel_format;
                description.colorAttachments[1].writeMask = MTLColorWriteMaskNone;
                MTLRenderPipelineColorAttachmentDescriptor* const color = description.colorAttachments[0];
                color.pixelFormat = format.color_pixel_format;
                color.writeMask = MTLColorWriteMaskAll;
                color.blendingEnabled = YES;
                color.destinationRGBBlendFactor = format.destination;
                color.destinationAlphaBlendFactor = MTLBlendFactorOneMinusSourceAlpha;
                std::erase_if(entries, [](const Pipeline_entry& entry) { return entry.vertex == nil || entry.fragment == nil; });
                return entries.emplace_back(Pipeline_entry{.vertex = vertex, .fragment = fragment, .state = [device newRenderPipelineStateWithDescriptor:description error:nullptr], .format = format})
                    .state;
            };
            const id<MTLRenderPipelineState> program = found != entries.end() ? found->state : build_state();
            const auto activate = [&] -> std::optional<id<MTLRenderCommandEncoder>> {
                [encoder setRenderPipelineState:program];
                [encoder setDepthStencilState:depth_test];
                [encoder setCullMode:MTLCullModeNone];
                return encoder;
            };
            return program != nil ? activate() : std::nullopt;
        };
        return vertex != nil && fragment != nil && depth_test != nil && fragment.device == device ? resolve() : std::nullopt;
    }
};

auto render_pass_of(Scene& state, CRhinoDisplayPipeline& pipeline) -> std::optional<Render_pass> {
    rhino_frame frame{};
    const bool ready = rhino_frame_read(&pipeline, ON_ZERO_TOLERANCE, &frame) == rhino_status_done && frame.render_encoder != nullptr && frame.device != nullptr;
    const auto make_pass = [&] -> std::optional<Render_pass> {
        const auto device = (__bridge id<MTLDevice>)frame.device;
        const auto encoder = (__bridge id<MTLRenderCommandEncoder>)frame.render_encoder;
        Shaders& shaders = state.shaders && state.shaders->device == device ? *state.shaders : *(state.shaders = std::make_shared<Shaders>(device));
        return Render_pass{.device = device, .encoder = encoder, .shaders = shaders, .frame = frame};
    };
    return ready ? make_pass() : std::nullopt;
}

}

// --- [OPERATIONS] ----------------------------------------------------------------------

auto draw_effect(Scene& state, const Reader& reader, const rhino_field& field, const Look& look, Occlusion occlusion, const View& view, CRhinoDisplayPipeline& pipeline) -> void {
    std::ranges::for_each(clip_xform_of(view), [&](const ON_Xform& clip) {
        const ON_Plane plane = *values::plane_of(field.plane);
        const auto corner = [&](double across, double up) {
            const ON_3dPoint world = pipeline.ModelTransform() * plane.PointAt(across, up);
            return Surface_vertex{.clip = packed(projected(clip, world)), .world = packed_point(world), .plane = {static_cast<float>(across), static_cast<float>(up)}};
        };
        const std::array corners{corner(field.left, field.bottom), corner(field.right, field.bottom), corner(field.left, field.top), corner(field.right, field.top)};
        const auto hand = reader.list().interaction.pointer.and_then([&](ON_2dPoint at) -> std::optional<ON_3dPoint> {
            ON_Line ray;
            ON_Plane surface = plane;
            double hit_parameter{};
            return surface.Transform(pipeline.ModelTransform()) && view.viewport->GetFrustumLine(at.x, at.y, ray) && ON_Intersect(ray, surface, &hit_parameter)
                       ? std::optional{ray.PointAt(hit_parameter)}
                       : std::nullopt;
        });
        const simd_float4 pointer =
            hand.transform([](const ON_3dPoint& point) { return simd_float4{static_cast<float>(point.x), static_cast<float>(point.y), static_cast<float>(point.z), 1.0F}; }).value_or(simd_float4{});
        const simd_float4 tint = rgba(with_opacity(look.fill, look.opacity));
        const auto scalars = slice(reader.rows().scalars, field.scalars)
                             | std::views::transform([&](const rhino_scalar& scalar) { return static_cast<float>(evaluate(reader, scalar)); })
                             | std::ranges::to<std::vector>();
        const auto ready =
            render_pass_of(state, pipeline)
                .and_then([&](const Render_pass& pass) { return pass.bound(pass.shaders.get().project, (__bridge id<MTLFunction>)field.program, MTLBlendFactorOneMinusSourceAlpha, occlusion); })
                .and_then([&](id<MTLRenderCommandEncoder> encoder) -> std::optional<id<MTLRenderCommandEncoder>> {
                    return bind_bytes(encoder, Stage::fragment, std::as_bytes(std::span{scalars}), 1U) ? std::optional{encoder} : std::nullopt;
                });
        std::ranges::for_each(ready, [&](id<MTLRenderCommandEncoder> encoder) {
            [encoder setVertexBytes:corners.data() length:sizeof(corners) atIndex:0U];
            [encoder setFragmentBytes:&pointer length:sizeof(pointer) atIndex:0U];
            [encoder setFragmentBytes:&tint length:sizeof(tint) atIndex:2U];
            [encoder drawPrimitives:MTLPrimitiveTypeTriangleStrip vertexStart:0U vertexCount:corners.size()];
        });
    });
}

auto draw_effect(Scene& state, const Reader& reader, const rhino_burst& burst, const Look& look, const View& view, CRhinoDisplayPipeline& pipeline) -> void {
    const auto& starts = reader.list().bursts;
    const auto start = starts.find(burst.seed);
    const auto progress = start != starts.end() && !reader.evaluation().complete && reader.evaluation().frame && burst.count > 0U
                              ? std::optional{static_cast<float>(Clock::elapsed(start->second, reader.evaluation().frame->at) / burst.span)}
                              : std::nullopt;
    const auto active = progress.and_then([](float elapsed) { return elapsed < 1.0F ? std::optional{elapsed} : std::nullopt; });
    std::ranges::for_each(active, [&](float elapsed) {
        std::ranges::for_each(screen_point(view.device, pipeline.ModelTransform() * place_of(reader, burst.at)), [&](const ON_2dPoint& origin) {
            const simd_float2 center = screen_of(view, origin);
            const double radius = std::max(look.extent, look.width) * look.dpi;
            const simd_float2 extent = screen_of(view, origin + ON_2dVector{radius, -radius}) - center;
            const Burst_uniforms uniforms{.center = center, .extent = extent, .seed = burst.seed, .progress = elapsed, .weight = static_cast<float>(look.dpi)};
            const simd_float4 color = rgba(with_opacity(look.stroke, look.opacity * (1.0 - double{elapsed})));
            const auto ready = render_pass_of(state, pipeline).and_then([](const Render_pass& pass) {
                const Shaders& shaders = pass.shaders.get();
                return pass.bound(shaders.scatter, shaders.dust, MTLBlendFactorOneMinusSourceAlpha, Occlusion::front);
            });
            std::ranges::for_each(ready, [&](id<MTLRenderCommandEncoder> encoder) {
                [encoder setVertexBytes:&uniforms length:sizeof(uniforms) atIndex:0U];
                [encoder setFragmentBytes:&color length:sizeof(color) atIndex:0U];
                [encoder drawPrimitives:MTLPrimitiveTypePoint vertexStart:0U vertexCount:burst.count];
            });
        });
    });
}

auto draw_effect(Scene& state, const Reader& reader, const rhino_inset& inset, const Candidate& candidate, const Look& look, const View& view, CRhinoDisplayPipeline& pipeline) -> void {
    const id<MTLDevice> device = pipeline.GetMetalDevice();
    const bool active = device != nil && pipeline.GetMetalRenderCommandEncoder() != nil && !pipeline.IsCloned() && look.opacity > 0.0;
    const ON_2dPoint at = candidate.anchor.at;
    const double radius = 0.5 * candidate.anchor.box.Diagonal().x;
    const double diameter = 2.0 * radius;
    const auto clip = inset_clip(reader.rows(), inset);
    const auto in_clip = [=](ON_2dPoint point) {
        const ON_2dVector delta = (point - at) / diameter;
        return ON_3dPoint{0.5 + delta.x, 0.5 + delta.y, 0.0};
    };
    const auto captured = [&] -> Capture& {
        auto& held = reader.cache(candidate.primitive).capture;
        return held ? *held : *(held = std::shared_ptr<Capture>{new Capture{}, values::Release_on_main_thread<Capture>{}});
    };
    const auto outline = active ? clip.transform([&](const ON_Curve& curve) -> Capture::Outline& { return captured().outline(reader, curve, diameter); }) : std::nullopt;
    const bool annotated = magic_enum::enum_flags_test(inset.flags, rhino_inset_flags_annotations);
    const bool model = inset.texture == nullptr && (inset.image == rhino_handle{} || annotated);
    const auto picture = reader.rows().drawing(inset.image).and_then([](const viewport::Drawing& drawing) static {
        return drawing.visit(values::Overloaded{
            [](const viewport::Bitmap& bitmap) static { return std::optional<const viewport::Bitmap&>{bitmap}; }, [](const viewport::Path&) static { return std::optional<const viewport::Bitmap&>{}; }
        });
    });
    const ON_3dPoint center = pipeline.ModelTransform() * place_of(reader, inset.center);
    const auto viewport_id = std::bit_cast<ON_UUID>(inset.viewport);
    const auto source = ON_UuidIsNil(viewport_id) ? std::nullopt : values::borrowed(CRhinoViewport::FromViewportId(viewport_id));
    const auto projection = source.transform([](const CRhinoViewport& port) static -> const ON_Viewport& { return port.VP(); }).or_else([&] { return view.viewport; });
    double pixels{};
    const bool measured = model && projection && projection->GetWorldToScreenScale(center, &pixels);
    const double scale = !model ? 0.0 : inset.camera_axes.count != 0U ? reader.evaluation().dpi * candidate.zoom : measured ? pixels * candidate.zoom : 0.0;
    const bool available = active && (!clip || (outline && !outline->vertices.empty()));
    const id<MTLTexture> scene =
        available && ON_IsValidPositiveNumber(scale) ? captured().model(reader, inset, pipeline, center, candidate.zoom, ON_Round(diameter), candidate.run, reader.placement().copies) : nil;
    const id<MTLTexture> bitmap = available && picture ? captured().pixels(pipeline, *picture, inset.image, candidate.run, reader.placement().copies) : nil;
    const id<MTLTexture> image = !available ? nil : model ? scene : inset.texture != nullptr ? (__bridge id<MTLTexture>)inset.texture : bitmap;
    const auto show = [&](id<MTLTexture> surface) {
        const bool shaded = scene != nil;
        const bool bottom_up = picture && picture->bottom_up;
        const bool flipped = shaded || bottom_up;
        const auto annotations = shaded && annotated && bitmap != nil ? (bottom_up ? inset_annotations_bottom_up : inset_annotations_top_down) : inset_annotations_none;
        const double zoom = model ? 1.0 : candidate.zoom;
        const double unit = shaded && !annotated ? std::pow(10.0, std::floor(std::log10(radius / scale))) : 0.0;
        const double length = unit * (5.0 * unit * scale <= radius ? 5.0 : 2.0 * unit * scale <= radius ? 2.0 : 1.0);
        const double baseline = radius * 0.6;
        const double width = look.width * look.dpi;
        const double spread = look.halo_width * look.dpi;
        const ON_Color ink = visible(look.ink) ? look.ink : look.stroke;
        const ON_Color rim = visible(look.stroke) ? look.stroke : ink;
        const Inset_uniforms uniforms{
            .ink = rgba(ink),
            .rim = rgba(rim),
            .halo = rgba(look.halo),
            .wash = rgba(look.fill),
            .center = model ? simd_float2{0.5F, 0.5F} : simd_float2{static_cast<float>(inset.sample.x), static_cast<float>(flipped ? 1.0 - inset.sample.y : inset.sample.y)},
            .texel = {static_cast<float>(1.0 / (static_cast<double>(surface.width) * zoom)), static_cast<float>((flipped ? -1.0 : 1.0) / (static_cast<double>(surface.height) * zoom))},
            .radius = static_cast<float>(radius),
            .width = static_cast<float>(width),
            .spread = static_cast<float>(spread),
            .opacity = static_cast<float>(look.opacity),
            .nearest = inset.filter == rhino_inset_filter_nearest || (inset.filter == rhino_inset_filter_automatic && zoom > 1.0) ? 1U : 0U,
            .ruler = static_cast<float>(0.5 * length * scale),
            .baseline = static_cast<float>(baseline),
            .weight = static_cast<float>(look.dpi),
            .clip_count = outline ? static_cast<std::uint32_t>(outline->vertices.size() / 3U) : 0U,
            .associated_alpha = magic_enum::enum_flags_test(inset.flags, rhino_inset_flags_associated_alpha) ? 1U : 0U,
            .opaque = shaded ? 1U : 0U,
            .annotations = annotations
        };
        const auto corner = [&](double across, double down) {
            const simd_float2 xy = screen_of(view, at + ON_2dVector{across, down});
            return Surface_vertex{.clip = {xy.x, xy.y, 0.0F, 1.0F}, .world = {}, .plane = {static_cast<float>(across), static_cast<float>(down)}};
        };
        const double edge = radius + 1.0;
        const std::array corners{corner(-edge, -edge), corner(edge, -edge), corner(-edge, edge), corner(edge, edge)};
        const auto rim_at = [&](ON_2dPoint origin) -> std::optional<ON_2dPoint> {
            const auto on_clip = [&](const ON_Curve& curve) -> std::optional<ON_2dPoint> {
                const ON_3dPoint local = in_clip(origin);
                double parameter{};
                const auto located = [&] {
                    const ON_3dPoint point = curve.PointAt(parameter);
                    return at + diameter * ON_2dVector{point.x - 0.5, point.y - 0.5};
                };
                return RhinoPointInPlanarClosedCurve(local, curve, ON_xy_plane, ON_ZERO_TOLERANCE) == 0 && curve.GetClosestPoint(local, &parameter) ? std::optional{located()} : std::nullopt;
            };
            const auto on_disc = [&] {
                const ON_2dVector delta = origin - at;
                return delta.Length() > radius ? std::optional{at + radius * delta.UnitVector()} : std::nullopt;
            };
            return clip ? on_clip(*clip) : on_disc();
        };
        const auto leader =
            candidate.origin.and_then([&](ON_2dPoint origin) { return width > 0.0 ? rim_at(origin).transform([origin](ON_2dPoint tip) { return std::pair{origin, tip}; }) : std::nullopt; });
        std::ranges::for_each(leader, [&](const auto& ends) {
            const auto& [origin, tip] = ends;
            const ON_2fPoint from{origin};
            const ON_2fPoint to{tip};
            const auto lead = [&](ON_Color color, double thickness) {
                pipeline.Draw2dLine(from.x, from.y, to.x, to.y, with_opacity(color, look.opacity), static_cast<float>(thickness), RhinoDashStyle::Solid, false);
            };
            std::ranges::for_each(painted(look.halo, spread > 0.0 ? 1.0 : 0.0), [&](ON_Color color) { lead(color, width + 2.0 * spread); });
            lead(rim, width);
        });
        const auto ready = render_pass_of(state, pipeline)
                               .and_then([](const Render_pass& pass) {
                                   const Shaders& shaders = pass.shaders.get();
                                   return pass.bound(shaders.project, shaders.magnified, MTLBlendFactorOneMinusSourceAlpha, Occlusion::front);
                               })
                               .and_then([&](id<MTLRenderCommandEncoder> encoder) -> std::optional<id<MTLRenderCommandEncoder>> {
                                   const std::uint32_t empty{};
                                   const std::span<const std::uint32_t> words = outline ? std::span<const std::uint32_t>{outline->vertices} : std::span<const std::uint32_t>{&empty, 1U};
                                   const auto bytes = std::as_bytes(words);
                                   const auto bind_outline = [&] {
                                       outline->buffer = outline->buffer != nil && outline->buffer.device == device
                                                             ? outline->buffer
                                                             : [device newBufferWithBytes:bytes.data() length:bytes.size() options:MTLResourceStorageModeShared];
                                       [encoder setFragmentBuffer:outline->buffer offset:0U atIndex:1U];
                                       return outline->buffer != nil;
                                   };
                                   const bool bound = outline && bytes.size() > inline_buffer_limit ? bind_outline() : bind_bytes(encoder, Stage::fragment, bytes, 1U);
                                   return bound ? std::optional{encoder} : std::nullopt;
                               });
        std::ranges::for_each(ready, [&](id<MTLRenderCommandEncoder> encoder) {
            [encoder setVertexBytes:corners.data() length:sizeof(corners) atIndex:0U];
            [encoder setFragmentTexture:surface atIndex:0U];
            [encoder setFragmentTexture:(annotations == inset_annotations_none ? surface : bitmap) atIndex:1U];
            [encoder setFragmentBytes:&uniforms length:sizeof(uniforms) atIndex:0U];
            [encoder drawPrimitives:MTLPrimitiveTypeTriangleStrip vertexStart:0U vertexCount:corners.size()];
        });
        const auto label_scale = [&](double distance) {
            const ON_wString text = format(reader.rows(),
                rhino_format{.factor = 1.0, .items = {}, .pieces = {}, .suffix = {}, .unset = {}, .digits = -1, .dimension = 1, .kind = rhino_format_kind_length, .angle = {}, .reserved = {}},
                distance,
                view.document);
            const auto& style = look.row.get();
            const Run run = measure(std::array{Word{.text = text, .font = style.font}}, reader.rows(), style, look.font_size, look.dpi);
            const ON_2dPoint origin = at + ON_2dVector{-0.5 * (run.max.x + run.min.x), baseline - (3.0 * look.dpi) - run.max.y};
            const Anchor anchor = anchor_of(run, origin, 0.0, style, look.dpi);
            const auto on_clip = [&](const ON_Curve& curve) {
                const ON_3dPoint low = in_clip(ON_2dPoint{anchor.box.m_min});
                const ON_3dPoint high = in_clip(ON_2dPoint{anchor.box.m_max});
                const std::array boundary{low, ON_3dPoint{high.x, low.y, 0.0}, high, ON_3dPoint{low.x, high.y, 0.0}, low};
                ON_3dPointArray points;
                points.Append(static_cast<int>(boundary.size()), boundary.data());
                const ON_PolylineCurve region{points};
                return RhinoPlanarClosedCurveContainmentTest(region, curve, ON_xy_plane, ON_ZERO_TOLERANCE) == 2;
            };
            const bool fits = clip ? on_clip(*clip) : anchor.box.MaximumDistanceTo(ON_3dPoint{at}) < radius - spread - width;
            const auto place = [&] {
                Look caption = look;
                caption.ink = ink;
                caption.fill = look.halo;
                caption.width = 0.0;
                label(pipeline, run, anchor, caption, false, std::nullopt);
            };
            fits ? place() : skip();
        };
        ready && shaded && !annotated && look.font_size > 0.0 ? label_scale(length) : skip();
    };
    active&& image != nil&& image.device == device ? show(image) : skip();
}

auto draw_stroke(Scene& state, const Trace& trace, const Look& look, Occlusion occlusion, const View& view, CRhinoDisplayPipeline& pipeline) -> bool {
    const rhino_style& style = look.row;
    const bool tapered = magic_enum::enum_flags_test(style.flags, rhino_style_flags_taper);
    const bool radial = trace.gradient && trace.gradient->type == ON_GradientType::Radial;
    const ON_2dVector half{0.5 * std::abs(view.port.Width()), 0.5 * std::abs(view.port.Height())};
    const double resolution = std::max(half.x, half.y) * double{std::numeric_limits<float>::epsilon()};
    const auto biased = [&](const ON_Xform& clip) {
        ON_Xform bias;
        return (view.viewport->GetClipCoordDepthBiasXform(CRhinoDisplayPipeline::RelativeDepthBias(), bias) ? bias * clip : clip) * pipeline.ModelTransform();
    };
    const auto encode = [&](const Render_pass& pass, const ON_Xform& projection) {
        Shaders& shaders = pass.shaders;
        const auto screen = [&](const ON_4dPoint& point) { return ON_2dPoint{point.x / point.w * half.x, point.y / point.w * half.y}; };
        const auto piece_of = [&](const ON_Line& line) -> std::optional<Piece> {
            const ON_4dPoint head = projection * ON_4dPoint{line.from};
            const ON_4dPoint tail = projection * ON_4dPoint{line.to};
            const double lead = head.w - head.z;
            const double trail = tail.w - tail.z;
            const auto crossing = [&] { return lead / (lead - trail); };
            const auto clipped = [&](double from, double to) {
                const ON_3dPoint start = line.PointAt(from);
                const ON_3dPoint end = line.PointAt(to);
                const ON_4dPoint first = projection * ON_4dPoint{start};
                const ON_4dPoint last = projection * ON_4dPoint{end};
                return Piece{
                    .head = {.clip = projected(first), .coord = {}, .along = 0.0F},
                    .tail = {.clip = projected(last), .coord = {}, .along = static_cast<float>(screen(first).DistanceTo(screen(last)))},
                    .start = start,
                    .end = end,
                    .reach = {0.0, start.DistanceTo(end)}
                };
            };
            return lead < 0.0 && trail < 0.0 ? std::nullopt : std::optional{clipped(lead < 0.0 ? crossing() : 0.0, trail < 0.0 ? crossing() : 1.0)};
        };
        auto& pieces = shaders.pieces;
        pieces.assign_range(trace.lines | std::views::transform(piece_of) | std::views::join | std::views::filter([resolution](const Piece& piece) { return double{piece.tail.along} > resolution; }));
        std::partial_sum(pieces.begin(), pieces.end(), pieces.begin(), [](const Piece& held, const Piece& next) {
            return Piece{
                .head = shifted(next.head, held.tail.along), .tail = shifted(next.tail, held.tail.along), .start = next.start, .end = next.end, .reach = {held.reach[1], held.reach[1] + next.reach[1]}
            };
        });
        const double distance = pieces.empty() ? 0.0 : pieces.back().reach[1];
        const auto coord_of = [&](const ON_3dPoint& point, double reach) -> packed_float3 {
            const auto radial_coord = [&] { return packed_point(ON_3dPoint{(point - trace.gradient->from) / trace.gradient->from.DistanceTo(trace.gradient->to)}); };
            const auto linear_coord = [&] { return packed_point(ON_3dPoint{std::lerp(trace.fraction.Min(), trace.fraction.Max(), distance > 0.0 ? reach / distance : 0.0), 0.0, 0.0}); };
            return !trace.gradient ? packed_float3{} : radial ? radial_coord() : linear_coord();
        };
        const auto point_of = [&](const Stroke_point& point, const ON_3dPoint& at, double reach) { return Stroke_point{.clip = point.clip, .coord = coord_of(at, reach), .along = point.along}; };
        const auto dash = static_cast<float>(look.dash_on * look.dpi);
        const float cycle = dash > 0.0F && look.dash_off > 0.0 ? dash + static_cast<float>(look.dash_off * look.dpi) : 0.0F;
        const auto width = static_cast<float>(look.width * look.dpi);
        const auto scale = static_cast<float>(look.dpi);
        const auto uniforms_of = [&](std::size_t count, Stroke_ends ends) -> Stroke_uniforms {
            return {
                .color = trace.ink.transform(rgba).value_or(simd_float4{}),
                .halo = trace.halo.transform(rgba).value_or(simd_float4{}),
                .port = {static_cast<float>(half.x), static_cast<float>(half.y)},
                .width = width,
                .taper_width = tapered ? scale * style.taper_thickness : width,
                .end_width = tapered ? scale * style.end_thickness : width,
                .taper_position = style.taper_position,
                .total = pieces.back().tail.along,
                .spread = trace.halo ? static_cast<float>(look.halo_width * look.dpi) : 0.0F,
                .dash_on = dash,
                .dash_cycle = cycle,
                .repeat = trace.gradient ? static_cast<float>(trace.gradient->repeat) : 1.0F,
                .stop_count = trace.gradient ? trace.gradient->stops.UnsignedCount() : 0U,
                .count = static_cast<std::uint32_t>(count),
                .ends = ends,
                .cap = cycle > 0.0F ? stroke_cap_flat : stroke_cap_round,
                .mode = radial ? gradient_mode_radial : gradient_mode_linear
            };
        };
        const auto stage_stops = [&](id<MTLRenderCommandEncoder> encoder) {
            shaders.stops.assign_range(std::span{trace.gradient->stops} | std::views::transform([&look](const ON_ColorStop& stop) {
                return Gradient_stop{.color = packed(rgba(with_opacity(stop.m_color, look.opacity))), .position = static_cast<float>(stop.m_position)};
            }));
            return bind_bytes(encoder, Stage::fragment, std::as_bytes(std::span{shaders.stops}), 1U);
        };
        const auto draw_runs = [&](id<MTLRenderCommandEncoder> encoder) {
            const auto draw_run = [&](auto&& run) {
                const Piece& first = run.front();
                const Piece& last = run.back();
                const auto segments = std::ranges::size(run);
                const bool closed = segments > 1U && last.end == first.start;
                shaders.points.assign_range(std::views::concat(std::views::single(closed ? point_of(last.head, last.start, last.reach[0]) : point_of(first.head, first.start, first.reach[0])),
                    std::views::single(point_of(first.head, first.start, first.reach[0])),
                    run | std::views::transform([&](const Piece& piece) { return point_of(piece.tail, piece.end, piece.reach[1]); }),
                    std::views::single(closed ? point_of(first.tail, first.end, first.reach[1]) : point_of(last.tail, last.end, last.reach[1]))));
                const auto windows = 1U + (segments - 1U) / window_segments;
                std::ranges::for_each(std::views::indices(windows), [&](std::size_t index) {
                    const auto begin = index * window_segments;
                    const auto count = std::min(window_segments, segments - begin);
                    const auto points = std::span<const Stroke_point>{shaders.points}.subspan(begin, count + window_margin);
                    const Stroke_uniforms bounded = uniforms_of(points.size(), ends_of(!closed && begin == 0U, !closed && begin + count == segments));
                    [encoder setVertexBytes:points.data() length:points.size_bytes() atIndex:0U];
                    [encoder setVertexBytes:&bounded length:sizeof(bounded) atIndex:1U];
                    [encoder setFragmentBytes:&bounded length:sizeof(bounded) atIndex:0U];
                    [encoder drawPrimitives:MTLPrimitiveTypeTriangleStrip vertexStart:0U vertexCount:4U instanceCount:count];
                });
            };
            std::ranges::for_each(pieces | std::views::chunk_by([](const Piece& left, const Piece& right) { return left.end == right.start; }), draw_run);
            return true;
        };
        const MTLBlendFactor destination = magic_enum::enum_flags_test(style.flags, rhino_style_flags_add) ? MTLBlendFactorOne : MTLBlendFactorOneMinusSourceAlpha;
        return pieces.empty()
               || pass.bound(shaders.stroke, trace.gradient ? shaders.gradient : shaders.ink, destination, occlusion)
                      .and_then([&](id<MTLRenderCommandEncoder> encoder) { return !trace.gradient || stage_stops(encoder) ? std::optional{encoder} : std::nullopt; })
                      .transform(draw_runs)
                      .value_or(false);
    };
    const auto render = [&](const Render_pass& pass) { return clip_xform_of(view).transform([&](const ON_Xform& clip) { return encode(pass, biased(clip)); }).value_or(false); };
    return trace.lines.empty() || (half.x > 0.0 && half.y > 0.0 && render_pass_of(state, pipeline).transform(render).value_or(false));
}

}
