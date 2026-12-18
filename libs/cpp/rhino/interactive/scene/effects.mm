#include "rhino/interactive/scene/effects.hpp"

#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#include <ankerl/unordered_dense.h>
#include <boost/scope/scope_exit.hpp>
#include <dispatch/data.h>
#include <magic_enum/magic_enum_flags.hpp>
#include <simd/packed.h>
#include <simd/vector_types.h>

#include <algorithm>
#include <array>
#include <bit>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <functional>
#include <memory>
#include <numeric>
#include <optional>
#include <ranges>
#include <span>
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

struct Edge_pair {
    Stroke_vertex left;
    Stroke_vertex right;
};

struct Station {
    simd_float4 clip;
    ON_3dPoint point;
    ON_2dPoint screen;
    double distance;
    double length;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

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

auto projected(const ON_Xform& clip, const ON_3dPoint& point) -> simd_float4 {
    const ON_4dPoint transformed = clip * ON_4dPoint{point};
    return {static_cast<float>(transformed.x), static_cast<float>(transformed.y), static_cast<float>(0.5 * (transformed.w - transformed.z)), static_cast<float>(transformed.w)};
}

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
    struct Staging {
        id<MTLBuffer> buffer{};
        std::uint64_t ticket{};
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
        std::optional<ON_PlaneEquation> section{};
        ON_SHA1_Hash projection{};
        ON_SHA1_Hash source{};
        ON_SHA1_Hash environment{};
        ON_SHA1_Hash objects{};
    };

    struct Slot {
        std::variant<std::monostate, rhino_handle, Shot> shown{};
        id<MTLTexture> texture{};
        unsigned int frame{};
    };

    std::unique_ptr<CRhinoViewport> port{};
    std::unique_ptr<CRhinoDisplayPipeline> pipeline{};
    std::unique_ptr<CRhinoDib> bitmap{};
    id<MTLSharedEvent> transferred{};
    std::uint64_t next_ticket{};
    std::vector<Staging> staging{};
    std::vector<Slot> images{};
    std::vector<Slot> frames{};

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
            const auto reset_device = [&] {
                staging.clear();
                next_ticket = 0U;
                transferred = [device newSharedEvent];
                return transferred != nil;
            };
            const bool tracked = (transferred != nil && transferred.device == device) || reset_device();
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
                const std::uint64_t done = transferred.signaledValue;
                const auto idle = std::ranges::find_if(staging, [done](const Staging& entry) { return entry.ticket <= done; });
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
                        const std::uint64_t ticket = ++next_ticket;
                        stage.ticket = ticket;
                        [command encodeSignalEvent:transferred value:ticket];
                        [command commit];
                        return slot.texture;
                    };
                    return copy != nil ? commit() : nil;
                };
                return buffered ? values::elements_of(static_cast<std::byte*>(stage.buffer.contents), size).transform(blit).value_or(nil) : nil;
            };
            return tracked && textured ? transfer() : nil;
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
        const auto& current = reader.evaluation().frame;
        const bool available =
            side > 0 && source != nullptr && current && current->view.viewport && current->view.document && source->DocumentRuntimeSerialNumber() == current->view.document->RuntimeSerialNumber();
        const auto framed = [&] -> std::optional<ON_Viewport> {
            ON_Viewport camera = ON_UuidIsNil(target) ? *current->view.viewport : source->VP();
            ON_Xform clip;
            const int width = camera.ScreenPortWidth();
            const int height = camera.ScreenPortHeight();
            const auto focus = width > 0 && height > 0 && camera.GetXform(ON::world_cs, ON::clip_cs, clip)
                                   ? screen_point(camera.ClipModInverseXform() * clip, center)
                                   : std::nullopt;
            return focus.and_then([&](const ON_2dPoint& point) {
                const double half = 0.5 * side / zoom;
                const double across = half * camera.FrustumWidth() / width;
                const double up = half * camera.FrustumHeight() / height;
                const double x = std::lerp(camera.FrustumLeft(), camera.FrustumRight(), 0.5 * (point.x + 1.0));
                const double y = std::lerp(camera.FrustumBottom(), camera.FrustumTop(), 0.5 * (point.y + 1.0));
                camera.UnlockFrustumSymmetry();
                return camera.SetFrustum(x - across, x + across, y - up, y + up, camera.FrustumNear(), camera.FrustumFar()) && camera.SetScreenPort(0, side, side, 0)
                           ? std::optional{camera}
                           : std::nullopt;
            });
        };
        const auto sectioned = [&] -> std::optional<ON_PlaneEquation> {
            const auto points = places_of(reader, inset.section);
            ON_PlaneEquation equation = ON_PlaneEquation::CreateFromPointAndNormal(points.front(), ON_3dVector{points.back()});
            const ON_PlaneEquation unit = equation.Transform(parent.ModelTransform()) ? equation.UnitizedPlaneEquation() : ON_PlaneEquation::NanPlaneEquation;
            return unit.IsSet() ? std::optional{unit} : std::nullopt;
        };
        const bool cut = inset.section.count != 0U;
        const auto section = cut ? sectioned() : std::nullopt;
        const auto render = [&](const ON_Viewport& camera) -> id<MTLTexture> {
            const auto mode = std::bit_cast<ON_UUID>(inset.mode);
            const ON_UUID display = ON_UuidIsNil(mode) && !ON_UuidIsNil(target) ? source->View().m_display_mode_id : mode;
            const auto* const attributes = ON_UuidIsNil(display) ? parent.DisplayAttrs() : CRhinoDisplayAttrsMgr::FindDisplayAttrs(display);
            const CRhinoDoc& document = *current->view.document;
            const unsigned int document_serial = document.RuntimeSerialNumber();
            const ON_UUID viewport_id = source->ViewportId();
            const CRhinoViewport* const host = parent.GetRhinoVP();
            const bool same_viewport = host != nullptr && viewport_id == host->ViewportId();
            const bool same = pipeline && pipeline->ClonedFrom() == parent.RuntimeSerialNumber();
            const auto* const channel = parent.ChannelAttrs();
            const bool regenerated = slot.frame != current->serial && (!same_viewport || channel == nullptr || channel->m_bFramebufferCleared);
            const auto layers = slice(reader.rows().inset_layers, inset.layers);
            const auto subjects = [&](const rhino_inset_layer& layer) { return slice(reader.rows().objects, layer.objects); };
            const auto owned = [&](ON_UUID object) { return std::ranges::any_of(layers, [&](const rhino_inset_layer& layer) { return std::ranges::contains(subjects(layer), object); }); };
            const auto group = [&](ON_UUID object) -> std::optional<const rhino_inset_layer&> {
                const auto found = std::ranges::find_if(layers, [&](const rhino_inset_layer& layer) { return std::ranges::contains(subjects(layer), object); });
                return found == layers.end() ? std::nullopt : std::optional<const rhino_inset_layer&>{*found};
            };
            const auto layer_mode = [](const rhino_inset_layer& layer) static -> const CDisplayPipelineAttributes* {
                const auto id = std::bit_cast<ON_UUID>(layer.mode);
                return ON_UuidIsNil(id) ? nullptr : CRhinoDisplayAttrsMgr::FindDisplayAttrs(id);
            };
            const auto capture = [&](const auto& found) -> std::expected<id<MTLTexture>, values::Rhino_error> {
                const CRhinoDocProperties& properties = document.Properties();
                const ON_3dmRenderSettings& render_settings = properties.RenderSettings();
                const CRhinoAppSettings& app_settings = RhinoApp().AppSettings();
                const ON_SHA1_Hash projection = camera.ViewProjectionContentHash();
                const ON_SHA1_Hash source_hash = source_hash_of(*source, document_serial);
                const ON_SHA1_Hash environment_hash = environment_hash_of(document, viewport_id);
                ON_SHA1 drawn;
                std::ranges::for_each(found, [&](const CRhinoObject& object) {
                    accumulate_object_state(drawn, object, viewport_id);
                    const auto layer = group(object.ModelObjectId());
                    drawn.AccumulateId(layer.transform([](const rhino_inset_layer& row) static { return std::bit_cast<ON_UUID>(row.mode); }).value_or(ON_nil_uuid));
                    drawn.AccumulateUnsigned32(layer.transform([](const rhino_inset_layer& row) static { return row.ink.argb; }).value_or(0U));
                });
                const ON_SHA1_Hash objects_hash = drawn.Hash();
                const auto object_attributes_of = [](const CRhinoObject& object) static -> const ON_3dmObjectAttributes& { return object.Attributes(); };
                const auto object_material_of = [](const CRhinoObject& object) static -> const ON_Material& { return object.ObjectMaterial(); };
                const auto matches = [&](const Shot& held) {
                    return held.projection == projection && held.source == source_hash && held.environment == environment_hash && held.objects == objects_hash && held.section == section
                           && held.display != nullptr && *held.display == *attributes && held.model_units == properties.ModelUnitsAndTolerances()
                           && std::ranges::equal(held.layer_modes,
                               layers,
                               [&](const std::optional<CDisplayPipelineAttributes>& saved, const rhino_inset_layer& layer) {
                                   const auto* const current_mode = layer_mode(layer);
                                   return saved ? current_mode != nullptr && *saved == *current_mode : current_mode == nullptr;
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
                            return values::borrowed(layer_mode(layer)).transform([](const CDisplayPipelineAttributes& skin) static { return skin; });
                        }) | std::ranges::to<std::vector>(),
                        .post_effects = std::make_shared<const ON_PostEffects>(render_settings.PostEffects()),
                        .appearance = std::make_shared<const CRhinoAppAppearanceSettings>(app_settings.AppearanceSettings()),
                        .object_attributes = found | std::views::transform(object_attributes_of) | std::ranges::to<std::vector>(),
                        .object_materials = found | std::views::transform(object_material_of) | std::ranges::to<std::vector>(),
                        .model_units = properties.ModelUnitsAndTolerances(),
                        .page_units = properties.PageUnitsAndTolerances(),
                        .grid = app_settings.GridSettings(),
                        .section = section,
                        .projection = projection,
                        .source = source_hash,
                        .environment = environment_hash,
                        .objects = objects_hash
                    };
                };
                const auto draw = [&]() -> std::expected<id<MTLTexture>, values::Rhino_error> {
                    CRhinoViewport& destination = port ? *port : *(port = std::make_unique<CRhinoViewport>());
                    destination.CopyFrom(*source, false, true);
                    std::vector<std::unique_ptr<CRhinoObject>> duplicates;
                    const auto selected = [&](const CRhinoObject& object) -> std::expected<const CRhinoObject*, values::Rhino_error> {
                        const auto layer = group(object.ModelObjectId());
                        const auto changed = [&](const rhino_inset_layer& appearance) {
                            std::unique_ptr<CRhinoObject> duplicate{object.DuplicateRhinoObject()};
                            return values::present(duplicate.get(), values::Rhino_error::declined).and_then([&](CRhinoObject& preview) {
                                CRhinoObjectAttributes& settings = preview.Attributes();
                                const auto id = std::bit_cast<ON_UUID>(appearance.mode);
                                ON_DisplayMaterialRef reference;
                                reference.m_viewport_id = destination.ViewportId();
                                reference.m_display_material_id = id;
                                const auto color = [&] -> const CRhinoObject* {
                                    std::ranges::for_each(appearance.ink.argb != 0U ? std::optional{appearance.ink} : std::nullopt, [&](rhino_color ink) {
                                        settings.SetColorSource(ON::color_from_object);
                                        settings.m_color = values::color_of(ink);
                                    });
                                    return duplicates.emplace_back(std::move(duplicate)).get();
                                };
                                return values::require(ON_UuidIsNil(id) || settings.AddDisplayMaterialRef(reference), values::Rhino_error::declined).transform(color);
                            });
                        };
                        return layer && (!ON_UuidIsNil(std::bit_cast<ON_UUID>(layer->mode)) || layer->ink.argb != 0U) ? changed(*layer)
                                                                                                                      : std::expected<const CRhinoObject*, values::Rhino_error>{&object};
                    };
                    std::ranges::for_each(section, [&destination](const ON_PlaneEquation& equation) {
                        ON_ClippingPlaneInfo clip;
                        clip.m_plane_equation = equation;
                        clip.m_plane_id = destination.ViewportId();
                        clip.m_bEnabled = true;
                        ON_3dmView view = destination.View();
                        view.m_clipping_planes.Append(clip);
                        destination.SetView(view);
                    });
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
                    return values::require(destination.SetVP(camera, BOOL32{1}, BOOL32{0}), values::Rhino_error::declined).and_then([&] {
                        return values::traverse(found, selected).and_then([](const auto& entries) static { return values::simple_array_of(entries, std::identity{}); }).transform(raster);
                    });
                };
                return fresh ? std::expected<id<MTLTexture>, values::Rhino_error>{slot.texture} : draw();
            };
            const auto styled = layers | std::views::transform(subjects) | std::views::join | std::ranges::to<std::vector>();
            const auto ids = std::views::concat(slice(reader.rows().objects, inset.objects) | std::views::filter(std::not_fn(owned)), styled) | std::ranges::to<std::vector>();
            const bool repeated = (styled | std::ranges::to<ankerl::unordered_dense::set<ON_UUID, ON_UuidHasher>>()).size() != styled.size();
            return attributes == nullptr || repeated
                           || std::ranges::any_of(layers, [&](const rhino_inset_layer& layer) { return !ON_UuidIsNil(std::bit_cast<ON_UUID>(layer.mode)) && layer_mode(layer) == nullptr; })
                       ? nil
                       : values::traverse(ids, [document_serial](ON_UUID object) { return values::present(CRhinoObject::FromId(document_serial, object), values::Rhino_error::missing); })
                             .and_then(capture)
                             .value_or(nil);
        };
        return available && (!cut || section) ? framed().transform(render).value_or(nil) : nil;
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
    id<MTLDepthStencilState> depth_always;
    id<MTLDepthStencilState> depth_less_equal;
    std::vector<Pipeline_entry> pipelines{};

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
          depth_always{depth_state_of(target, MTLCompareFunctionAlways)},
          depth_less_equal{depth_state_of(target, MTLCompareFunctionLessEqual)} {
    }
};

namespace {

struct Render_pass {
    id<MTLDevice> device;
    id<MTLRenderCommandEncoder> encoder;
    std::reference_wrapper<Shaders> shaders;
    id<MTLDepthStencilState> depth;
    rhino_frame frame;

    auto bound(id<MTLFunction> vertex, id<MTLFunction> fragment, MTLBlendFactor destination, id<MTLDepthStencilState> depth_test) const -> std::optional<id<MTLRenderCommandEncoder>> {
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
        const id<MTLDepthStencilState> depth = pipeline.DepthMode() == DM_ALWAYS_IN_FRONT ? shaders.depth_always : shaders.depth_less_equal;
        return Render_pass{.device = device, .encoder = encoder, .shaders = shaders, .depth = depth, .frame = frame};
    };
    return ready ? make_pass() : std::nullopt;
}

}

// --- [OPERATIONS] ----------------------------------------------------------------------

auto draw_effect(Scene& state, const Reader& reader, const rhino_field& field, const Look& look, const View& view, CRhinoDisplayPipeline& pipeline) -> void {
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
                .and_then([&](const Render_pass& pass) { return pass.bound(pass.shaders.get().project, (__bridge id<MTLFunction>)field.program, MTLBlendFactorOneMinusSourceAlpha, pass.depth); })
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
                return pass.bound(shaders.scatter, shaders.dust, MTLBlendFactorOneMinusSourceAlpha, shaders.depth_always);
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
    const auto packed = [diameter](const ON_Curve& curve) {
        ON_PolylineCurve polyline;
        const bool converted = curve.IsPolyline(&polyline.m_pline) > 1 || RhinoConvertCurveToPolyline(curve, 0, 0, ON_DEFAULT_ANGLE_TOLERANCE, 0.0, 0.0, 0.25 / diameter, 0.0, 0.0, polyline);
        const auto point = [](double x, double y) static {
            const auto word = [](double value) static { return static_cast<std::uint32_t>(std::lround(std::clamp(value, 0.0, 1.0) * 32767.0)); };
            return word(x) | (word(y) << 16U);
        };
        return converted && polyline.IsClosed() ? polyline.m_pline | std::views::pairwise_transform([point](const ON_3dPoint& from, const ON_3dPoint& to) {
            return std::array{point(from.x, from.y), point(std::midpoint(from.x, to.x), std::midpoint(from.y, to.y)), point(to.x, to.y)};
        }) | std::views::join | std::ranges::to<std::vector>()
                                                : std::vector<std::uint32_t>{};
    };
    const auto outline = active ? clip.transform(packed).value_or(std::vector<std::uint32_t>{}) : std::vector<std::uint32_t>{};
    const bool annotated = magic_enum::enum_flags_test(inset.flags, rhino_inset_flags_annotations);
    const bool model = inset.texture == nullptr && (inset.image == rhino_handle{} || annotated);
    const auto picture = inset.image == rhino_handle{} ? std::nullopt
                                                       : state.viewport->drawings.find(inset.image)
                                                             .transform([](const auto& drawing) {
                                                                 return drawing.get().visit(values::Overloaded{
                                                                     [](const viewport::Bitmap& bitmap) static { return std::optional<const viewport::Bitmap&>{bitmap}; },
                                                                     [](const viewport::Path&) static { return std::optional<const viewport::Bitmap&>{}; }
                                                                 });
                                                             })
                                                             .value_or(std::nullopt);
    const auto captured = [&] -> Capture& {
        auto& held = reader.cache(candidate.primitive).capture;
        return held ? *held : *(held = std::shared_ptr<Capture>{new Capture{}, values::Release_on_main_thread<Capture>{}});
    };
    const ON_3dPoint center = pipeline.ModelTransform() * place_of(reader, inset.center);
    double pixels{};
    const bool measured = model && view.viewport && view.viewport->GetWorldToScreenScale(center, &pixels);
    const double scale = measured ? pixels * candidate.zoom : 0.0;
    const bool available = active && (!clip || !outline.empty());
    const id<MTLTexture> bitmap = available && picture ? captured().pixels(pipeline, *picture, inset.image, candidate.run, reader.placement().copies) : nil;
    const id<MTLTexture> scene = available && ON_IsValidPositiveNumber(scale)
                                    ? captured().model(reader, inset, pipeline, center, candidate.zoom, ON_Round(diameter), candidate.run, reader.placement().copies)
                                    : nil;
    const id<MTLTexture> image = !available                 ? nil
                                 : inset.texture != nullptr ? (__bridge id<MTLTexture>)inset.texture
                                 : scene != nil              ? scene
                                                             : bitmap;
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
            .clip_count = static_cast<std::uint32_t>(outline.size() / 3U),
            .associated_alpha = magic_enum::enum_flags_test(inset.flags, rhino_inset_flags_associated_alpha) ? 1U : 0U,
            .opaque = shaded ? 1U : 0U,
            .annotations = annotations
        };
        const auto corner = [&](double across, double down) {
            const simd_float2 xy = screen_of(view, at + ON_2dVector{across, down});
            return Surface_vertex{.clip = {xy.x, xy.y, 0.0F, 1.0F}, .world = {}, .plane = {static_cast<float>(across), static_cast<float>(down)}};
        };
        const std::array corners{corner(-radius, -radius), corner(radius, -radius), corner(-radius, radius), corner(radius, radius)};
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
                                   return pass.bound(shaders.project, shaders.magnified, MTLBlendFactorOneMinusSourceAlpha, shaders.depth_always);
                               })
                               .and_then([&](id<MTLRenderCommandEncoder> encoder) -> std::optional<id<MTLRenderCommandEncoder>> {
                                   const std::uint32_t empty{};
                                   const std::span<const std::uint32_t> words = outline.empty() ? std::span<const std::uint32_t>{&empty, 1U} : std::span<const std::uint32_t>{outline};
                                   return bind_bytes(encoder, Stage::fragment, std::as_bytes(words), 1U) ? std::optional{encoder} : std::nullopt;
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

auto draw_stroke(Scene& state,
    std::span<const ON_Line> lines,
    ON_Interval fraction,
    ON_Color color,
    const Look& look,
    std::optional<const Primitive_cache::Gradient&> gradient,
    const View& view,
    CRhinoDisplayPipeline& pipeline) -> bool {
    const auto render = [&](const ON_Xform& clip) -> bool {
        const auto port_width = static_cast<double>(std::abs(view.port.Width()));
        const auto port_height = static_cast<double>(std::abs(view.port.Height()));
        const ON_Xform model = pipeline.ModelTransform();
        const ON_Xform screen = view.device * model;
        const ON_Xform projected_model = clip * model;
        const auto station_at = [&](const ON_3dPoint& point, double distance, double length) {
            return Station{.clip = projected(projected_model, point), .point = point, .screen = ON_2dPoint{screen * point}, .distance = distance, .length = length};
        };
        auto stations = std::views::concat(std::views::single(lines.front().from), lines | std::views::transform([](const ON_Line& line) { return line.to; }))
                        | std::views::transform([&](const ON_3dPoint& point) { return station_at(point, 0.0, 0.0); })
                        | std::ranges::to<std::vector>();
        std::partial_sum(stations.begin(), stations.end(), stations.begin(), [](const Station& held, const Station& next) {
            return Station{
                .clip = next.clip,
                .point = next.point,
                .screen = next.screen,
                .distance = held.distance + held.screen.DistanceTo(next.screen),
                .length = held.length + held.point.DistanceTo(next.point)
            };
        });
        const double total_screen = stations.back().distance;
        const double total_world = stations.back().length;
        const auto emit = [&] -> bool {
            const rhino_style& style = look.row;
            const bool additive = magic_enum::enum_flags_test(style.flags, rhino_style_flags_add);
            const bool taper = magic_enum::enum_flags_test(style.flags, rhino_style_flags_taper);
            const auto breadth = [&](double at) {
                const auto mid = double{style.taper_position};
                return !taper       ? look.width
                       : at < mid   ? std::lerp(look.width, static_cast<double>(style.taper_thickness), at / mid)
                       : mid == 1.0 ? static_cast<double>(style.taper_thickness)
                                    : std::lerp(static_cast<double>(style.taper_thickness), static_cast<double>(style.end_thickness), (at - mid) / (1.0 - mid));
            };
            const bool radial = gradient && gradient->type == ON_GradientType::Radial;
            const double radial_span = radial ? gradient->from.DistanceTo(gradient->to) : 1.0;
            const auto dash = static_cast<float>(look.dash_on * look.dpi);
            const auto cycle = dash > 0.0F && look.dash_off > 0.0 ? dash + static_cast<float>(look.dash_off * look.dpi) : 0.0F;
            const auto gradient_coord = [&](const Station& station) -> packed_float3 {
                const auto radial_offset = [&] { return packed_point(ON_3dPoint{(station.point - gradient->from) / radial_span}); };
                const auto linear_offset = [&] {
                    const double along = total_world > 0.0 && std::isfinite(total_world) ? std::lerp(fraction.Min(), fraction.Max(), station.length / total_world) : fraction.Min();
                    return packed_point(ON_3dPoint{along, 0.0, 0.0});
                };
                return !gradient ? packed_point(ON_3dPoint::Origin) : radial ? radial_offset() : linear_offset();
            };
            std::vector<Stroke_vertex> vertices;
            vertices.reserve(6U * lines.size());
            const double peak = double{style.taper_position} * total_screen;
            std::ranges::for_each(stations | std::views::pairwise | std::views::filter([](const auto& segment) {
                const auto& [start, finish] = segment;
                return finish.distance > start.distance && start.clip.w > 0.0F && finish.clip.w > 0.0F;
            }),
                [&](const auto& segment) {
                    const auto& [start, finish] = segment;
                    const ON_2dVector along = (finish.screen - start.screen) / (finish.distance - start.distance);
                    const auto edge = [&](const Station& station) {
                        const auto width = static_cast<float>(breadth(station.distance / total_screen) * look.dpi);
                        const simd_float4 offset = width * station.clip.w * simd_float4{static_cast<float>(along.y / port_width), static_cast<float>(along.x / port_height), 0.0F, 0.0F};
                        const packed_float3 coord = gradient_coord(station);
                        const auto distance = static_cast<float>(station.distance);
                        return Edge_pair{
                            .left = Stroke_vertex{.clip = station.clip - offset, .coord = coord, .distance = distance},
                            .right = Stroke_vertex{.clip = station.clip + offset, .coord = coord, .distance = distance}
                        };
                    };
                    const Edge_pair first = edge(start);
                    const Edge_pair last = edge(finish);
                    const auto split = [&] {
                        const double blend = (peak - start.distance) / (finish.distance - start.distance);
                        const double weight = blend * double{start.clip.w};
                        const double denom = weight + ((1.0 - blend) * double{finish.clip.w});
                        const double line_at = denom == 0.0 ? blend : weight / denom;
                        const Edge_pair middle = edge(station_at(ON_Line{start.point, finish.point}.PointAt(line_at), peak, std::lerp(start.length, finish.length, line_at)));
                        return std::array{first.left, first.right, middle.left, first.right, middle.right, middle.left, middle.left, middle.right, last.left, middle.right, last.right, last.left};
                    };
                    const auto whole = [&] { return std::array{first.left, first.right, last.left, first.right, last.right, last.left}; };
                    taper&& start.distance < peak&& peak < finish.distance ? vertices.append_range(split()) : vertices.append_range(whole());
                });
            const Stroke_uniforms uniforms{
                .color = packed(rgba(color)),
                .dash_on = dash,
                .dash_cycle = cycle,
                .repeat = gradient ? static_cast<float>(gradient->repeat) : 1.0F,
                .stop_count = gradient ? gradient->stops.UnsignedCount() : 0U,
                .mode = radial ? gradient_mode_radial : gradient_mode_linear
            };
            const auto encode_stroke = [&](const Render_pass& pass) -> bool {
                const Shaders& shaders = pass.shaders.get();
                const MTLBlendFactor destination = additive ? MTLBlendFactorOne : MTLBlendFactorOneMinusSourceAlpha;
                const id<MTLFunction> fragment = gradient ? shaders.gradient : shaders.ink;
                const auto attach_fragment = [&](id<MTLRenderCommandEncoder> encoder) -> bool {
                    const auto attach_gradient = [&] {
                        const auto stops = std::span{gradient->stops} | std::views::transform([&look](const ON_ColorStop& stop) {
                            return Gradient_stop{.color = packed(rgba(with_opacity(stop.m_color, look.opacity))), .position = static_cast<float>(stop.m_position)};
                        }) | std::ranges::to<std::vector>();
                        const auto bind_uniforms = [&] {
                            [encoder setFragmentBytes:&uniforms length:sizeof(uniforms) atIndex:1U];
                            return true;
                        };
                        return bind_bytes(encoder, Stage::fragment, std::as_bytes(std::span{stops}), 0U) && bind_uniforms();
                    };
                    const auto attach_solid = [&] {
                        [encoder setFragmentBytes:&uniforms length:sizeof(uniforms) atIndex:0U];
                        return true;
                    };
                    return gradient ? attach_gradient() : attach_solid();
                };
                return pass.bound(shaders.stroke, fragment, destination, pass.depth)
                    .and_then([&](id<MTLRenderCommandEncoder> encoder) -> std::optional<id<MTLRenderCommandEncoder>> {
                        return bind_bytes(encoder, Stage::vertex, std::as_bytes(std::span{vertices}), 0U) && attach_fragment(encoder) ? std::optional{encoder} : std::nullopt;
                    })
                    .transform([&](id<MTLRenderCommandEncoder> encoder) {
                        [encoder drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0U vertexCount:vertices.size()];
                        return true;
                    })
                    .value_or(false);
            };
            return !vertices.empty() && render_pass_of(state, pipeline).transform(encode_stroke).value_or(false);
        };
        return total_screen > 0.0 && std::isfinite(total_screen) && port_width > 0.0 && port_height > 0.0 && emit();
    };
    return !lines.empty() && clip_xform_of(view).transform(render).value_or(false);
}

}
