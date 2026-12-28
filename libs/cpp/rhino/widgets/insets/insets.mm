#include "insets.hpp"

#import <Metal/Metal.h>
#include <ankerl/unordered_dense.h>
#include <boost/scope/scope_exit.hpp>
#include <magic_enum/magic_enum.hpp>
#include <magic_enum/magic_enum_flags.hpp>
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
#include <iterator>
#include <limits>
#include <map>
#include <memory>
#include <optional>
#include <ranges>
#include <span>
#include <tuple>
#include <type_traits>
#include <utility>
#include <vector>

#include "data/outcomes/borrowed.hpp"
#include "data/outcomes/overloaded.hpp"
#include "data/outcomes/traversal.hpp"
#include "rhino/arguments.hpp"
#include "rhino/enumerations.hpp"
#include "rhino/errors.hpp"
#include "rhino/identities.h"
#include "rhino/identities.hpp"
#include "rhino/pixels.h"
#include "rhino/pixels.hpp"
#include "rhino/threads.hpp"
#include "rhino/viewport/displays.hpp"
#include "rhino/viewport/passes.hpp"
#include "rhino/widgets/drawing/passes.hpp"
#include "rhino/widgets/drawing/styles.hpp"
#include "rhino/widgets/drawing/uniforms.hpp"
#include "rhino/widgets/drawing/views.hpp"
#include "rhino/widgets/hosts/hosts.hpp"
#include "rhino/widgets/lists/evaluations.hpp"
#include "rhino/widgets/lists/lists.h"
#include "rhino/widgets/lists/lists.hpp"
#include "rhino/widgets/lists/rows.hpp"
#include "rhino/widgets/lists/scalars.hpp"
#include "rhino/widgets/primitives/paints.hpp"
#include "rhino/widgets/primitives/primitives.hpp"
#include "rhino/widgets/text/formats.hpp"
#include "rhino/widgets/text/labels.hpp"
#include "rhino/widgets/text/lettering.hpp"

using data::outcomes::borrowed;
using data::outcomes::each;
using data::outcomes::Overloaded;
using data::outcomes::traverse;

namespace rhino::widgets {

// --- [VALUES] --------------------------------------------------------------------------

namespace {

constexpr auto attributes_of = [](const auto& row) static -> const ON_3dmObjectAttributes& { return row.item.get().Attributes(); };

constexpr auto material_of = [](const auto& row) static -> const ON_Material& { return row.item.get().ObjectMaterial(); };

// --- [TYPES] ---------------------------------------------------------------------------

class Digest {
public:
    static auto of(const ON_UUID& viewport, auto&&... contents) -> ON_SHA1_Hash {
        Digest digest{viewport};
        digest.add(std::forward<decltype(contents)>(contents)...);
        return digest.sha1_.Hash();
    }

private:
    explicit Digest(const ON_UUID& viewport)
        : viewport_{viewport} {}

    auto add(auto&&... contents) -> void { (accumulate(std::forward<decltype(contents)>(contents)), ...); }

    template <typename Value>
        requires(std::integral<Value> || std::is_enum_v<Value>)
    auto accumulate(Value value) -> void {
        sha1_.AccumulateInteger64(static_cast<ON__INT64>(value));
    }

    auto accumulate(double value) -> void { sha1_.AccumulateDouble(value); }

    template <values::One_of<ON_2dVector, ON_3dVector, ON_3dPoint, ON_PlaneEquation, ON_Xform> Value>
    auto accumulate(const Value& value) -> void {
        const auto numbers = std::bit_cast<std::array<double, sizeof(Value) / sizeof(double)>>(value);
        sha1_.AccumulateDoubleArray(numbers.size(), numbers.data());
    }

    auto accumulate(const ON_Plane& plane) -> void { add(plane.origin, plane.xaxis, plane.yaxis); }

    auto accumulate(const ON_Viewport& camera) -> void { add(camera.ViewProjectionContentHash(), camera.ClipModXform()); }

    auto accumulate(const ON_UUID& id) -> void { sha1_.AccumulateId(id); }

    auto accumulate(const ON_COMPONENT_INDEX& component) -> void { add(component.m_type, component.m_index); }

    auto accumulate(const ON_Color& color) -> void { add(static_cast<unsigned int>(color)); }

    auto accumulate(const ON_SHA1_Hash& hash) -> void { sha1_.AccumulateSubHash(hash); }

    auto accumulate(const ON_wString& text) -> void { add(text.ContentHash(ON_StringMapOrdinalType::Identity)); }

    auto accumulate(const ON_FileReference& file) -> void { add(file.FullPath(), file.RelativePath(), file.EmbeddedFileId(), file.ContentHash().ContentHash()); }

    auto accumulate(const ON_Texture& texture) -> void { add(texture.ContentHash(), texture.m_image_file_reference); }

    template <std::ranges::input_range Rows>
    auto accumulate(Rows&& rows) -> void {
        std::ranges::for_each(std::forward<Rows>(rows), [this](const auto& row) { this->add(true, row); });
        add(false);
    }

    template <typename... Fields>
    auto accumulate(const std::tuple<Fields...>& row) -> void {
        std::apply([this](const auto&... fields) { this->add(fields...); }, row);
    }

    auto accumulate(const ON_UuidList& ids) -> void;

    auto accumulate(const ON_SectionStyle& style) -> void;

    auto accumulate(const ON_Layer& layer) -> void;

    auto accumulate(const ON_ClippingPlaneInfo& info) -> void;

    auto accumulate(const ON_3dmUnitsAndTolerances& units) -> void;

    auto accumulate(const CRhinoMaterial& material) -> void;

    auto accumulate(const CRhinoObject& object) -> void;

    auto accumulate(const CRhinoClippingPlaneObject& object) -> void;

    auto accumulate(const CRhinoLight& entry) -> void;

    auto accumulate(const CRhinoViewport& source) -> void;

    auto accumulate(const CRhinoDoc& document) -> void;

    ON_UUID viewport_;
    ON_SHA1 sha1_{};
};

template <typename Item, typename Layer = std::size_t>
struct Styled {
    Item item;
    std::optional<Layer> layer;
};

struct Subjects {
    std::vector<Styled<ON_UUID>> objects;
    std::vector<Styled<std::uint32_t>> geometry;
};

struct Defined_subjects {
    std::uint64_t key;
    std::optional<Subjects> stated;
};

struct Exposure {
    std::reference_wrapper<const CRhinoViewport> source;
    std::reference_wrapper<const CRhinoDoc> document;
    std::reference_wrapper<const CDisplayPipelineAttributes> display;
    std::vector<std::reference_wrapper<const CDisplayPipelineAttributes>> modes;
    std::vector<ON_PlaneEquation> sections;
    std::vector<Styled<std::reference_wrapper<const CRhinoObject>, const rhino_inset_layer&>> objects;
    std::vector<Styled<std::reference_wrapper<const Geometry>, const rhino_inset_layer&>> geometry;
    ON_Viewport camera;
    ON_Xform model;
    double scale;
    bool restricted;
};

struct Shot {
    id<MTLTexture> texture{};
    ON_PostEffects post_effects;
    std::vector<CDisplayPipelineAttributes> modes;
    std::vector<ON_3dmObjectAttributes> attributes;
    std::vector<ON_Material> materials;
    CRhinoAppGridSettings grid;
    CRhinoAppAppearanceSettings appearance;
    CDisplayPipelineAttributes display;
    unsigned int pipeline;
    unsigned int serial;
    bool bottom_up{};
    ON_SHA1_Hash content;
};

struct Inset_image {
    id<MTLTexture> texture{};
    id<MTLTexture> overlay{};
    id<MTLBuffer> outline{};
    std::optional<double> scale{};
    rhino_widget_inset_annotations annotations{rhino_widget_inset_annotations_none};
    bool bottom_up{};
};

template <values::One_of<ON_Annotation, ON_Light> Shape>
class Symbol final : public CRhinoProxyObject {
public:
    Symbol(const ON_3dmObjectAttributes& attributes, std::unique_ptr<Shape, std::default_delete<ON_Object>> shape)
        : CRhinoProxyObject{attributes} {
        SetGeometry(shape.release(), true);
    }

    auto Draw(CRhinoDisplayPipeline& pipeline) const -> void override {
        Overloaded{
            [&](ON_Annotation& label) { pipeline.DrawAnnotation(label, pipeline.ObjectColor(), nullptr, nullptr); }, [&](const ON_Light& light) { pipeline.DrawLight(light, pipeline.ObjectColor()); }
        }(*Shape::Cast(m_geometry));
    }
};

}

struct Capture {
    struct Renderer {
        viewport::Offscreen target{};
        std::optional<Defined_subjects> subjects{};
        std::map<std::uint32_t, Shot> shots{};

        auto raster(const Exposure& exposure, id<MTLDevice> device, Shot& shot) -> std::expected<void, values::Rhino_error>;

        auto render(const Reader& reader, const rhino_inset& inset, const Candidate& candidate, CRhinoDisplayPipeline& parent, id<MTLDevice> device) -> std::optional<Inset_image>;
    };

    std::unique_ptr<Renderer> renderer{};
    std::uint64_t defined{};
    double extent{};
    id<MTLBuffer> contour{};
    rhino_handle image{};
    id<MTLTexture> bitmap{};

    auto outline(const Reader& reader, const ON_Curve& curve, double diameter, id<MTLDevice> device) -> id<MTLBuffer>;

    auto picture(rhino_handle handle, const viewport::Bitmap& source, id<MTLDevice> device) -> id<MTLTexture>;

    auto model(const Reader& reader, const rhino_inset& inset, const Candidate& candidate, CRhinoDisplayPipeline& parent, id<MTLDevice> device) -> std::optional<Inset_image>;
};

namespace {

struct Calibration {
    double length;
    double half;
    double baseline;
};

struct Scale_caption {
    Run run;
    Anchor anchor;
};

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
        borrowed(style.BoundaryLinetype()).transform(&ON_Linetype::ContentVersionNumber));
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
        borrowed(layer.CustomSectionStyle()));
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
    const auto geometry = borrowed(object.Geometry()).transform(Geometry::content_of);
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
        borrowed(object.ObjectLinetypePtr()).transform([](const CRhinoLinetype& line) static { return std::tuple{line.m_linetype_sn, line.m_display_segs_sn, line.ContentVersionNumber()}; }),
        attributes.SectionStyleIndex(),
        borrowed(attributes.CustomSectionStyle()),
        borrowed(object.ObjectLayerPtr()),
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
        borrowed(clip.ObjectClipParticipationList()),
        borrowed(clip.LayerClipParticipationList()));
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
        return {info, borrowed(CRhinoClippingPlaneObject::Cast(CRhinoObject::FromId(document, info.m_plane_id)))};
    };
    add(source.DocumentRuntimeSerialNumber(),
        source.RuntimeSerialNumber(),
        source.ViewportId(),
        source.ChangeCounter(),
        source.VP(),
        model,
        mark,
        marked,
        borrowed(source.DisplayPipeline()).transform([](const CRhinoDisplayPipeline& drawing) static { return std::tuple{drawing.RuntimeSerialNumber(), double{drawing.DpiScale()}}; }),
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

// --- [SUBJECTS]

template <values::One_of<rhino_uuid, ON_UUID> Id>
auto given(const Id& id) -> std::optional<ON_UUID> {
    const auto held = std::bit_cast<ON_UUID>(id);
    return ON_UuidIsNil(held) ? std::nullopt : std::optional{held};
}

template <typename Hash, typename Item>
auto subjects_in(const std::vector<Item>& pool, std::span<const rhino_inset_layer> layers, rhino_range plain, rhino_range rhino_inset_layer::* styled) -> std::optional<std::vector<Styled<Item>>> {
    ankerl::unordered_dense::set<Item, Hash> taken;
    std::vector<Styled<Item>> subjects;
    const auto append = [&](rhino_range range, std::optional<std::size_t> layer) {
        std::ranges::for_each(slice(pool, range), [&](const Item& item) {
            const bool unique = taken.insert(item).second;
            subjects.append_range(unique || layer ? std::optional{Styled<Item>{.item = item, .layer = layer}} : std::nullopt);
        });
    };
    std::ranges::for_each(std::views::indices(layers.size()), [&](std::size_t layer) { append(layers[layer].*styled, layer); });
    const auto ordered = [&] {
        const auto authored = std::ssize(subjects);
        append(plain, std::nullopt);
        std::ranges::rotate(subjects, subjects.begin() + authored);
        return std::optional{std::move(subjects)};
    };
    return taken.size() == subjects.size() ? ordered() : std::nullopt;
}

auto subjects_of(const Rows& rows, const rhino_inset& inset) -> std::optional<Subjects> {
    const auto layers = slice(rows.inset_layers, inset.layers);
    return subjects_in<ON_UuidHasher>(rows.objects, layers, inset.objects, &rhino_inset_layer::objects).and_then([&](std::vector<Styled<ON_UUID>> objects) {
        return subjects_in<ankerl::unordered_dense::hash<std::uint32_t>>(rows.inset_geometry, layers, inset.geometry, &rhino_inset_layer::geometry)
            .transform([&](std::vector<Styled<std::uint32_t>> geometry) { return Subjects{.objects = std::move(objects), .geometry = std::move(geometry)}; });
    });
}

auto draft_of(const Geometry& geometry, const ON_Xform& model, const ON_3dmObjectAttributes& attributes) -> std::unique_ptr<CRhinoObject> {
    const auto transform = [&model](ON_Geometry& shape) { return model.IsIdentity() || shape.Transform(model); };
    const auto draft = [&]<typename Object, typename Shape>(void (Object::*install)(Shape*), std::unique_ptr<Shape> shape) -> std::unique_ptr<CRhinoObject> {
        const auto attach = [&] {
            auto object = std::make_unique<Object>(attributes);
            std::invoke(install, *object, shape.release());
            return object->Geometry() != nullptr ? std::move(object) : nullptr;
        };
        return shape && transform(*shape) ? attach() : nullptr;
    };
    const auto copied = [&]<typename Object, typename Shape>(void (Object::*install)(Shape&), Shape copy) -> std::unique_ptr<CRhinoObject> {
        const auto attach = [&] -> std::unique_ptr<CRhinoObject> {
            auto object = std::make_unique<Object>(attributes);
            std::invoke(install, *object, copy);
            return object;
        };
        return transform(copy) ? attach() : nullptr;
    };
    return geometry.visit(Overloaded{
        [&](const std::shared_ptr<const ON_Brep>& shape) { return draft(&CRhinoBrepObject::SetBrep, std::make_unique<ON_Brep>(*shape)); },
        [&](const std::shared_ptr<const ON_Curve>& shape) { return draft(&CRhinoCurveObject::SetCurve, std::unique_ptr<ON_Curve>{shape->DuplicateCurve()}); },
        [&](const std::shared_ptr<const ON_Surface>& shape) { return draft(&CRhinoSurfaceObject::SetSurface, std::unique_ptr<ON_Surface>{shape->DuplicateSurface()}); },
        [&](const std::shared_ptr<const ON_Hatch>& shape) { return draft(&CRhinoHatch::SetHatch, std::make_unique<ON_Hatch>(*shape)); },
        [&](const std::shared_ptr<const ON_PointCloud>& shape) { return copied(&CRhinoPointCloudObject::SetPointCloud, *shape); },
        [&](const std::shared_ptr<const ON_TextDot>& shape) { return copied(&CRhinoTextDot::SetDot, *shape); },
        [&](const std::shared_ptr<const ON_Mesh>& shape) {
            const auto shared = [&] -> std::unique_ptr<CRhinoObject> {
                auto object = std::make_unique<CRhinoMeshObject>(attributes);
                object->SetMesh(shape);
                return object;
            };
            return model.IsIdentity() ? shared() : draft(&CRhinoMeshObject::SetMesh, std::make_unique<ON_Mesh>(*shape));
        },
        [&](const std::shared_ptr<const ON_SubD>& shape) -> std::unique_ptr<CRhinoObject> {
            auto object = std::make_unique<CRhinoSubDObject>(attributes);
            ON_SubDRef copy;
            return transform(copy.CopySubD(*shape)) && object->SetSubD(copy) ? std::move(object) : nullptr;
        },
        [&](const std::shared_ptr<const ON_NurbsCage>& shape) -> std::unique_ptr<CRhinoObject> {
            auto object = std::make_unique<CRhinoCageObject>(attributes);
            auto copy = std::make_unique<ON_NurbsCage>(*shape);
            return transform(*copy) && object->SetCage(copy.release()) ? std::move(object) : nullptr;
        },
        [&]<values::One_of<ON_Annotation, ON_Light> Shape>(const std::shared_ptr<const Shape>& shape) -> std::unique_ptr<CRhinoObject> {
            std::unique_ptr<Shape, std::default_delete<ON_Object>> copy{shape->Duplicate()};
            return copy && transform(*copy) ? std::make_unique<Symbol<Shape>>(attributes, std::move(copy)) : nullptr;
        }
    });
}

auto styled(std::unique_ptr<CRhinoObject> object, const std::optional<const rhino_inset_layer&>& layer, const ON_UUID& viewport) -> std::expected<std::unique_ptr<CRhinoObject>, values::Rhino_error> {
    const auto mode = layer.and_then([](const rhino_inset_layer& held) static { return given(held.mode); });
    const auto ink = layer.and_then([](const rhino_inset_layer& held) static { return held.ink.argb != 0U ? std::optional{values::color_of(held.ink)} : std::nullopt; });
    return values::present(object.get(), values::Rhino_error::declined)
        .and_then([&](CRhinoObject& preview) {
            CRhinoObjectAttributes& settings = preview.Attributes();
            ON_DisplayMaterialRef reference;
            reference.m_viewport_id = viewport;
            reference.m_display_material_id = mode.value_or(ON_nil_uuid);
            return values::require(!mode || settings.AddDisplayMaterialRef(reference), values::Rhino_error::declined).transform([&] {
                std::ranges::for_each(ink, [&settings](const ON_Color& color) {
                    settings.SetColorSource(ON::color_from_object);
                    settings.m_color = color;
                });
            });
        })
        .transform([&object] { return std::move(object); });
}

// --- [CAMERAS]

auto aligned(const ON_Plane& plane, double half, int side, const ON_BoundingBox& bounds) -> std::optional<ON_Viewport> {
    ON_Viewport camera;
    const double extent = bounds.IsValid() ? bounds.Center().DistanceTo(plane.origin) + 0.5 * bounds.Diagonal().Length() : 0.0;
    const double distance = extent + std::max(extent, half);
    const double near = distance - extent;
    const double far = distance + extent + near;
    const ON_3dVector shared = ON_CrossProduct(camera.CameraDirection(), plane.zaxis);
    return plane.IsValid() && ON_IsValidPositiveNumber(half) && camera.SetCameraLocation(plane.origin + plane.zaxis * distance) && (shared.IsTiny() || camera.SetCameraUp(shared))
                   && camera.SetCameraDirection(-plane.zaxis) && camera.SetCameraUp(plane.yaxis) && camera.SetTargetPoint(plane.origin) && camera.SetFrustum(-half, half, -half, half, near, far)
                   && camera.SetScreenPort(0, side, side, 0)
               ? std::optional{camera}
               : std::nullopt;
}

auto framed(ON_Viewport camera, const ON_3dPoint& center, double half, int side) -> std::optional<ON_Viewport> {
    ON_Xform clip;
    const int width = camera.ScreenPortWidth();
    const int height = camera.ScreenPortHeight();
    const auto focus = width > 0 && height > 0 && camera.GetXform(ON::world_cs, ON::clip_cs, clip) ? screen_point(camera.ClipModInverseXform() * clip, center) : std::nullopt;
    return focus.and_then([&](const ON_2dPoint& point) {
        const double across = half * camera.FrustumWidth() / width;
        const double up = half * camera.FrustumHeight() / height;
        const double x = std::lerp(camera.FrustumLeft(), camera.FrustumRight(), 0.5 * (point.x + 1.0));
        const double y = std::lerp(camera.FrustumBottom(), camera.FrustumTop(), 0.5 * (point.y + 1.0));
        camera.UnlockFrustumSymmetry();
        return camera.SetFrustum(x - across, x + across, y - up, y + up, camera.FrustumNear(), camera.FrustumFar()) && camera.SetScreenPort(0, side, side, 0) ? std::optional{camera} : std::nullopt;
    });
}

// --- [EXPOSURES]

auto modes_of(std::span<const rhino_inset_layer> layers) {
    auto ids = layers | std::views::transform([](const rhino_inset_layer& layer) static { return given(layer.mode); }) | std::views::join;
    return traverse(ids, [](const ON_UUID& id) static { return values::present(CRhinoDisplayAttrsMgr::FindDisplayAttrs(id), values::Rhino_error::missing); });
}

auto sections_of(const Reader& reader, const rhino_inset& inset, const ON_Xform& model) -> std::expected<std::vector<ON_PlaneEquation>, values::Rhino_error> {
    const auto points = places_of(reader, inset.section);
    return traverse(std::views::indices(points.size() / pair), [&](std::size_t index) {
        const auto first = static_cast<std::ptrdiff_t>(pair * index);
        ON_PlaneEquation equation = ON_PlaneEquation::CreateFromPointAndNormal(points[first], ON_3dVector{points[first + 1]});
        const ON_PlaneEquation unit = equation.IsSet() && equation.Transform(model) ? equation.UnitizedPlaneEquation() : ON_PlaneEquation::NanPlaneEquation;
        return values::require(unit.IsSet(), values::Rhino_error::invalid).transform([&] { return unit; });
    });
}

auto with_selection(const CRhinoDoc& document, const CRhinoViewport& source, decltype(Exposure::objects) objects) -> decltype(Exposure::objects) {
    CRhinoObjectIterator selected{document, CRhinoObjectIterator::normal_or_locked_objects, CRhinoObjectIterator::active_and_reference_objects};
    selected.SetViewportFilter(source);
    selected.EnableSelectedFilter(BOOL32{1}, BOOL32{1});
    selected.EnableVisibleFilter(BOOL32{1});
    ankerl::unordered_dense::set<ON_UUID, ON_UuidHasher> taken;
    taken.reserve(objects.size());
    std::ranges::for_each(objects, [&taken](const auto& row) { taken.insert(row.item.get().ModelObjectId()); });
    const auto additional = [&taken](const CRhinoObject& object) { return !taken.contains(object.ModelObjectId()); };
    const auto plain = [](const CRhinoObject& object) static { return decltype(Exposure::objects)::value_type{.item = object, .layer = std::nullopt}; };
    objects.append_range(values::objects_in(selected) | std::views::filter(additional) | std::views::transform(plain));
    return objects;
}

auto exposure_of(const Reader& reader, const rhino_inset& inset, const Candidate& candidate, const CRhinoDisplayPipeline& parent, const Subjects& subjects) -> std::optional<Exposure> {
    const ON_Xform model = parent.ModelTransform();
    const int side = ON_Round(candidate.anchor.box.Diagonal().x);
    const auto target = given(inset.viewport);
    const Evaluation& scene = reader.evaluation();
    const View& view = scene.view;
    const auto document = document_of(view);
    const auto active = viewport::active_viewport_of(parent);
    const auto selected = [&] -> std::optional<const CRhinoViewport&> {
        const auto found = viewport::viewport_in(*document, inset.viewport);
        return found ? std::optional<const CRhinoViewport&>{found->get()} : std::nullopt;
    };
    const auto source = target && document ? selected() : active;
    const bool shared = source && active && &*source == &*active;
    const auto mode = given(inset.mode).or_else([&] { return source && !shared ? given(source->View().m_display_mode_id) : std::nullopt; });
    const auto display = borrowed(mode ? CRhinoDisplayAttrsMgr::FindDisplayAttrs(*mode) : parent.DisplayAttrs());
    const auto layers = slice(reader.rows().inset_layers, inset.layers);
    auto sections = sections_of(reader, inset, model);
    auto modes = modes_of(layers);
    const bool stated = viewport::drawable({side, side}) && source && scene.frame && view.viewport && document && display && sections && modes;
    const auto layer_of = [layers](const auto& subject) { return subject.layer.transform([layers](std::size_t index) -> const rhino_inset_layer& { return layers[index]; }); };
    const auto expose = [&] {
        auto authored = subjects.objects
                        | std::views::transform([&](const auto& subject) {
                              return borrowed(CRhinoObject::FromId(document->RuntimeSerialNumber(), subject.item)).transform([&](const CRhinoObject& object) {
                                  return Styled{.item = std::cref(object), .layer = layer_of(subject)};
                              });
                          })
                        | std::views::join
                        | std::ranges::to<std::vector>();
        auto geometry = subjects.geometry
                        | std::views::transform([&](const auto& subject) { return Styled{.item = std::cref(reader.rows().geometries[subject.item]), .layer = layer_of(subject)}; })
                        | std::ranges::to<std::vector>();
        const bool selection = magic_enum::enum_flags_test(inset.flags, rhino_inset_flags_selection);
        const bool restricted = selection || !subjects.objects.empty() || !subjects.geometry.empty();
        auto objects = selection ? with_selection(*document, *source, std::move(authored)) : std::move(authored);
        const auto axes = places_of(reader, inset.camera_axes);
        const ON_3dPoint center = model * place_of(reader, inset.center);
        const auto align = [&] {
            const auto transformed = [&model](ON_BoundingBox box) {
                box.Transform(model);
                return box;
            };
            const auto box_of = [&](const auto& row) { return transformed(row.item.get().visit([](const auto& shape) static { return shape->BoundingBox(); })); };
            const ON_BoundingBox bounds = std::ranges::fold_left(
                std::views::concat(objects | std::views::transform([&source](const auto& row) { return row.item.get().BoundingBox(&*source); }), geometry | std::views::transform(box_of)),
                restricted ? ON_BoundingBox::EmptyBoundingBox : document->BoundingBox(false, false, true),
                united);
            return aligned(ON_Plane{center, model * ON_3dVector{axes.front()}, model * ON_3dVector{axes.back()}}, 0.5 * side / (candidate.zoom * reader.evaluation().dpi), side, bounds);
        };
        const auto frame = [&] {
            const auto painter = shared ? std::nullopt : borrowed(source->DisplayPipeline());
            const double dpi = painter ? dpi_of(*painter) : view.dpi;
            return framed(shared ? *view.viewport : source->VP(), center, 0.5 * side / candidate.zoom * dpi / view.dpi, side);
        };
        return (restricted && objects.empty() && geometry.empty() ? std::nullopt
                : axes.empty()                                    ? frame()
                                                                  : align())
            .and_then([&](const ON_Viewport& camera) -> std::optional<Exposure> {
                double scale{};
                return camera.GetWorldToScreenScale(center, &scale) && ON_IsValidPositiveNumber(scale) ? std::optional{Exposure{
                                                                                                             .source = *source,
                                                                                                             .document = *document,
                                                                                                             .display = *display,
                                                                                                             .modes = *std::move(modes),
                                                                                                             .sections = *std::move(sections),
                                                                                                             .objects = std::move(objects),
                                                                                                             .geometry = std::move(geometry),
                                                                                                             .camera = camera,
                                                                                                             .model = model,
                                                                                                             .scale = scale,
                                                                                                             .restricted = restricted
                                                                                                         }}
                                                                                                       : std::nullopt;
            });
    };
    return stated ? expose() : std::nullopt;
}

// --- [TEXTURES]

auto upload(id<MTLDevice> device, MTLPixelFormat format, int width, int height, NSUInteger stride, std::span<const std::byte> bytes) -> id<MTLTexture> {
    const auto columns = static_cast<NSUInteger>(width);
    const auto rows = static_cast<NSUInteger>(height);
    MTLTextureDescriptor* const description = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:format width:columns height:rows mipmapped:NO];
    description.storageMode = MTLStorageModeShared;
    description.usage = MTLTextureUsageShaderRead;
    const id<MTLTexture> texture = [device newTextureWithDescriptor:description];
    [texture replaceRegion:MTLRegionMake2D(0U, 0U, columns, rows) mipmapLevel:0U withBytes:bytes.data() bytesPerRow:stride];
    return texture;
}

}

auto Capture::outline(const Reader& reader, const ON_Curve& curve, double diameter, id<MTLDevice> device) -> id<MTLBuffer> {
    const auto tessellate = [&] {
        const double resolution = std::bit_ceil(static_cast<unsigned int>(std::ceil(diameter)));
        const auto point = [](const ON_3dPoint& at) static {
            const auto word = [](double value) static { return static_cast<std::int16_t>(std::lround(std::clamp(value, 0.0, 1.0) * std::numeric_limits<std::int16_t>::max())); };
            return std::bit_cast<std::uint32_t>(std::array{word(at.x), word(at.y)});
        };
        ON_NurbsCurve quadratics;
        const bool bezier = curve.Degree() == 2 && curve.GetNurbForm(quadratics) != 0 && quadratics.Degree() == 2 && !quadratics.IsRational() && quadratics.MakePiecewiseBezier();
        const auto controls = std::views::indices(quadratics.CVCount()) | std::views::transform([&](int index) { return ON_3dPoint{quadratics.ControlPoint(index)}; });
        const auto fits = [](const ON_3dPoint& at) static { return ON_Interval::ZeroToOne.Includes(at.x) && ON_Interval::ZeroToOne.Includes(at.y); };
        const bool curved = bezier && std::ranges::all_of(controls, fits);
        ON_PolylineCurve polyline;
        const bool exact = curved || curve.IsPolyline(&polyline.m_pline) > 1;
        const bool converted = exact || RhinoConvertCurveToPolyline(curve, 0, 0, ON_DEFAULT_ANGLE_TOLERANCE, 0.0, 0.0, 0.25 / resolution, 0.0, 0.0, polyline);
        const auto edge = [](const ON_3dPoint& from, const ON_3dPoint& to) static { return std::array{from, ON_3dPoint::Midpoint(from, to), to}; };
        const auto packed = [point](auto segments) { return segments | std::views::join | std::views::transform(point) | std::ranges::to<std::vector>(); };
        const auto span = [&](int index) {
            const int first = index * quadratics.Degree();
            return std::array{controls[first], controls[first + 1], controls[first + 2]};
        };
        const auto vertices = curved                             ? packed(std::views::indices(quadratics.SpanCount()) | std::views::transform(span))
                              : converted && polyline.IsClosed() ? packed(polyline.m_pline | std::views::pairwise_transform(edge))
                                                                 : std::vector<std::uint32_t>{};
        defined = reader.list().defined;
        extent = exact ? std::numeric_limits<double>::infinity() : resolution;
        contour = vertices.empty() || vertices.size() > 3UZ * rhino_widget_inset_most_arcs
                      ? nil
                      : [device newBufferWithBytes:vertices.data() length:std::span{vertices}.size_bytes() options:MTLResourceStorageModeShared];
        return contour;
    };
    return contour.device == device && extent >= diameter && defined == reader.list().defined ? contour : tessellate();
}

auto Capture::picture(rhino_handle handle, const viewport::Bitmap& source, id<MTLDevice> device) -> id<MTLTexture> {
    const auto load = [&](const values::Pixel_layout& layout) {
        bitmap = upload(device, layout.metal, source.width, source.height, static_cast<NSUInteger>(source.row_stride), source.pixels);
        image = handle;
        return bitmap;
    };
    return image == handle && bitmap.device == device ? bitmap : values::layout_of(source.format).transform(load).value_or(nil);
}

// --- [SHOTS]

namespace {

auto content_of(const Exposure& exposure) -> ON_SHA1_Hash {
    const auto style = [](const rhino_inset_layer& layer) static { return std::tuple{std::bit_cast<ON_UUID>(layer.mode), layer.ink.argb}; };
    const auto drawn = [style](const auto& row) { return std::tuple<const CRhinoObject&, std::optional<std::tuple<ON_UUID, std::uint32_t>>>{row.item.get(), row.layer.transform(style)}; };
    const auto geometry = [style](const auto& row) { return std::tuple{row.item.get().content(), row.layer.transform(style)}; };
    return Digest::of(exposure.source.get().ViewportId(),
        exposure.restricted,
        exposure.camera,
        exposure.source.get(),
        exposure.document.get(),
        exposure.objects | std::views::transform(drawn),
        exposure.geometry | std::views::transform(geometry),
        exposure.sections,
        exposure.geometry.empty() ? std::nullopt : std::optional{exposure.model},
        exposure.geometry.empty() ? std::nullopt : std::optional<const ON_Layer&>{exposure.document.get().m_layer_table.CurrentLayer()});
}

auto shows(const Shot& shot, const Exposure& exposure, const ON_SHA1_Hash& content) -> bool {
    const CRhinoAppSettings& settings = RhinoApp().AppSettings();
    constexpr auto same = [](const CDisplayPipelineAttributes& saved, const CDisplayPipelineAttributes& mode) static { return saved == mode; };
    return shot.content == content && shot.display == exposure.display.get() && shot.grid == settings.GridSettings() && shot.appearance == settings.AppearanceSettings()
           && shot.post_effects == exposure.document.get().Properties().RenderSettings().PostEffects() && std::ranges::equal(shot.modes, exposure.modes, same)
           && std::ranges::equal(shot.attributes, exposure.objects, {}, {}, attributes_of) && std::ranges::equal(shot.materials, exposure.objects, {}, {}, material_of);
}

auto shot_of(const Exposure& exposure, const ON_SHA1_Hash& content, const Frame& frame) -> Shot {
    const CRhinoAppSettings& settings = RhinoApp().AppSettings();
    return Shot{
        .post_effects = exposure.document.get().Properties().RenderSettings().PostEffects(),
        .modes = std::ranges::to<std::vector<CDisplayPipelineAttributes>>(exposure.modes),
        .attributes = exposure.objects | std::views::transform(attributes_of) | std::ranges::to<std::vector>(),
        .materials = exposure.objects | std::views::transform(material_of) | std::ranges::to<std::vector>(),
        .grid = settings.GridSettings(),
        .appearance = settings.AppearanceSettings(),
        .display = exposure.display.get(),
        .pipeline = frame.pipeline,
        .serial = frame.serial,
        .content = content
    };
}

}

auto Capture::Renderer::raster(const Exposure& exposure, id<MTLDevice> device, Shot& shot) -> std::expected<void, values::Rhino_error> {
    const ON_UUID viewport = exposure.source.get().ViewportId();
    const auto count = exposure.objects.size() + exposure.geometry.size();
    ObjectArray shown;
    std::vector<std::unique_ptr<CRhinoObject>> previews;
    const auto keep = [&](std::unique_ptr<CRhinoObject> preview) { shown.Append(previews.emplace_back(std::move(preview)).get()); };
    const auto show_object = [&](const auto& row) -> std::expected<void, values::Rhino_error> {
        const bool restyled = row.layer && (given(row.layer->mode) || row.layer->ink.argb != 0U);
        return restyled ? styled(std::unique_ptr<CRhinoObject>{row.item.get().DuplicateRhinoObject()}, row.layer, viewport).transform(keep)
                        : values::all().transform([&] { shown.Append(&row.item.get()); });
    };
    const auto show_geometry = [&] {
        const auto attributes = exposure.document.get().DefaultObjectAttributes();
        return each(exposure.geometry, [&](const auto& row) { return styled(draft_of(row.item, exposure.model, attributes), row.layer, viewport).transform(keep); });
    };
    const int side = exposure.camera.ScreenPortWidth();
    const auto store = [&](const rhino_pixels& pixels) {
        return values::require(pixels.region.width == side && pixels.region.height == side, values::Rhino_error::mismatched)
            .and_then([&] {
                return values::build_from([](const values::Pixel_layout& layout, std::span<const std::byte> bytes) static { return std::pair{layout.metal, bytes}; },
                    values::layout_of(pixels.format),
                    values::bytes_of(pixels.data, pixels.length));
            })
            .and_then([&](const auto& read) {
                const auto& [format, bytes] = read;
                shot.texture = upload(device, format, side, side, pixels.stride, bytes);
                shot.bottom_up = pixels.bottom_up;
                return values::require(shot.texture != nil, values::Rhino_error::out_of_memory);
            });
    };
    return values::require(std::in_range<int>(count) && (count == 0U || shown.Reserve(count) != nullptr), values::Rhino_error::out_of_memory)
        .and_then([&] { return each(exposure.objects, show_object); })
        .and_then([&] { return exposure.geometry.empty() ? values::all() : show_geometry(); })
        .and_then([&] { return values::document_of(exposure.document.get().RuntimeSerialNumber()); })
        .and_then(
            [&](CRhinoDoc& document) { return target.draw(document, exposure.source, {.camera = exposure.camera, .attributes = shot.display, .subjects = shown, .sections = exposure.sections}); })
        .and_then([&](CRhinoDib& pixels) { return values::read_dib_pixels(pixels, std::nullopt, std::cref(store)); });
}

auto Capture::Renderer::render(const Reader& reader, const rhino_inset& inset, const Candidate& candidate, CRhinoDisplayPipeline& parent, id<MTLDevice> device) -> std::optional<Inset_image> {
    const auto& authored = current(subjects, reader.list().defined, [&](std::uint64_t) { return subjects_of(reader.rows(), inset); }).stated;
    shots.erase(shots.lower_bound(reader.placement().copies), shots.end());
    return authored.and_then([&](const Subjects& stated) { return exposure_of(reader, inset, candidate, parent, stated); }).and_then([&](const Exposure& exposure) -> std::optional<Inset_image> {
        const Frame frame = *reader.evaluation().frame;
        const ON_SHA1_Hash content = content_of(exposure);
        const auto slot = shots.find(candidate.run);
        const auto fresh = [&] {
            const Shot& shot = slot->second;
            return shot.pipeline == frame.pipeline && (exposure.restricted || shot.serial == frame.serial) && shot.texture.device == device && shows(shot, exposure, content);
        };
        const auto exposed = [&](const Shot& held) { return Inset_image{.texture = held.texture, .scale = exposure.scale, .bottom_up = held.bottom_up}; };
        const auto draw = [&] -> std::optional<Inset_image> {
            auto next = shot_of(exposure, content, frame);
            const auto result = raster(exposure, device, next).transform([&] { return exposed(shots.insert_or_assign(candidate.run, std::move(next)).first->second); });
            return result ? std::optional{*result} : std::nullopt;
        };
        return slot != shots.end() && fresh() ? std::optional{exposed(slot->second)} : draw();
    });
}

auto Capture::model(const Reader& reader, const rhino_inset& inset, const Candidate& candidate, CRhinoDisplayPipeline& parent, id<MTLDevice> device) -> std::optional<Inset_image> {
    auto session = renderer ? std::move(renderer) : std::make_unique<Renderer>();
    const boost::scope::scope_exit restore{[&] noexcept { renderer = std::move(session); }};
    return session->render(reader, inset, candidate, parent, device);
}

namespace {

auto capture_of(const Reader& reader, const rhino_inset& inset, const Candidate& candidate, const Lens& lens, CRhinoDisplayPipeline& pipeline) -> std::optional<Inset_image> {
    const auto prepare = [&](id<MTLDevice> device) -> std::optional<Inset_image> {
        const bool modeled = inset.texture == nullptr && (inset.image == rhino_handle{} || magic_enum::enum_flags_test(inset.flags, rhino_inset_flags_annotations));
        const auto retained = [&] {
            auto& held = reader.cache(candidate.primitive).capture;
            return held ? held : (held = std::shared_ptr<Capture>{new Capture{}, values::Release_on_main_thread<Capture>{}});
        };
        const auto capture = lens.clip || inset.texture == nullptr ? retained() : nullptr;
        const id<MTLBuffer> outline = lens.clip ? capture->outline(reader, *lens.clip, 2.0 * lens.radius, device) : nil;
        const auto picture = reader.rows().drawing(inset.image).and_then(&viewport::Drawing::bitmap);
        const id<MTLTexture> bitmap = inset.texture != nullptr ? (__bridge id<MTLTexture>)inset.texture : picture ? capture->picture(inset.image, *picture, device) : nil;
        const bool flipped = picture && picture->bottom_up;
        const auto compose = [&] { return modeled ? capture->model(reader, inset, candidate, pipeline, device) : std::optional{Inset_image{.texture = bitmap, .bottom_up = flipped}}; };
        const bool ready = (!lens.clip || outline != nil) && ((inset.image == rhino_handle{} && inset.texture == nullptr) || bitmap.device == device);
        return ready ? compose().transform([&](Inset_image image) {
            image.outline = outline;
            image.overlay = modeled && bitmap != nil ? bitmap : image.texture;
            image.annotations = modeled && bitmap != nil ? (flipped ? rhino_widget_inset_annotations_bottom_up : rhino_widget_inset_annotations_top_down) : rhino_widget_inset_annotations_none;
            return image;
        })
                     : std::nullopt;
    };
    const id<MTLDevice> device = pipeline.IsCloned() ? nil : pipeline.GetMetalDevice();
    return device != nil ? prepare(device) : std::nullopt;
}

auto calibration_of(const Lens& lens, const Resolved_style& style, double scale) -> std::optional<Calibration> {
    const double rim = style.dpi * (0.5 * style.width + style.halo_width);
    const double room = lens.radius - rim;
    const double unrounded = room / scale;
    const auto measure = [&] -> std::optional<Calibration> {
        const double unit = std::pow(10.0, std::floor(std::log10(unrounded)));
        const auto fit = [&](double multiplier) -> std::optional<Calibration> {
            const double length = multiplier * unit;
            const double half = 0.5 * length * scale;
            const double below = std::sqrt(std::max(0.0, (room - half) * (room + half))) - 3.0 * style.dpi;
            const ON_2dVector reach{half, 3.0 * style.dpi};
            const auto at = [&](double baseline) {
                const ON_2dPoint bar = lens.at + ON_2dVector{0.0, baseline};
                return lens.holds(ON_BoundingBox{bar - reach, bar + reach}, rim) ? std::optional{Calibration{.length = length, .half = half, .baseline = baseline}} : std::nullopt;
            };
            return half >= style.dpi && length <= unrounded ? at(below).or_else([&] { return at(-below); }).or_else([&] { return at(0.0); }) : std::nullopt;
        };
        auto available = std::array{5.0, 2.0, 1.0, 0.5, 0.2, 0.1} | std::views::transform(fit) | std::views::join;
        const auto first = available.begin();
        return first == available.end() ? std::nullopt : std::optional{*first};
    };
    return ON_IsValidPositiveNumber(unrounded) ? measure() : std::nullopt;
}

auto leader_of(const Lens& lens, const Candidate& candidate, const Resolved_style& style) -> std::optional<ON_Line> {
    const auto from_origin = [&lens](const ON_2dPoint& origin) { return lens.rim_toward(origin).transform([&origin](const ON_2dPoint& tip) { return ON_Line{origin, tip}; }); };
    return style.width * style.dpi > 0.0 ? candidate.origin.and_then(from_origin) : std::nullopt;
}

auto draw_lines(std::span<const ON_Line> lines, const Resolved_style& style, const ON_Color& ink, double width, CRhinoDisplayPipeline& pipeline) -> void {
    const double spread = style.halo_width * style.dpi;
    const auto draw = [&](const ON_Color& color, double thickness) {
        std::ranges::for_each(lines, [&](const ON_Line& line) {
            const ON_2fPoint from{line.from};
            const ON_2fPoint to{line.to};
            pipeline.Draw2dLine(from.x, from.y, to.x, to.y, with_opacity(color, style.opacity), static_cast<float>(thickness), RhinoDashStyle::Solid, false);
        });
    };
    std::ranges::for_each(painted(style.halo, spread > 0.0 ? 1.0 : 0.0), [&](const ON_Color& halo) { draw(halo, width + 2.0 * spread); });
    draw(ink, width);
}

auto scale_bar(const Lens& lens, const Calibration& ruler, double dpi) -> std::array<ON_Line, 3> {
    const ON_2dPoint center = lens.at + ON_2dVector{0.0, ruler.baseline};
    const auto mark = [&center](const ON_2dVector& from, const ON_2dVector& to) { return ON_Line{ON_3dPoint{center + from}, ON_3dPoint{center + to}}; };
    const auto tick = [&](double across) { return mark(ON_2dVector{across, -3.0 * dpi}, ON_2dVector{across, 3.0 * dpi}); };
    return {mark(ON_2dVector{dpi - ruler.half, 0.0}, ON_2dVector{ruler.half - dpi, 0.0}), tick(-ruler.half), tick(ruler.half)};
}

auto caption_of(const Lens& lens, const Reader& reader, const Calibration& ruler, const Resolved_style& resolved, const View& view) -> std::optional<Scale_caption> {
    const auto lettered = [&] {
        const rhino_style& style = resolved.row;
        const Rows& rows = reader.rows();
        const rhino_format distance{.factor = 1.0, .items = {}, .pieces = {}, .suffix = {}, .unset = {}, .digits = -1, .dimension = 1, .kind = rhino_format_kind_length, .angle = {}, .reserved = {}};
        const ON_wString text = format(rows, distance, ruler.length, document_of(view), format_space(view.serial));
        Run run = measure(std::array{Word{.text = text, .font = font_of(style, reader.placement().state), .tabular = true}}, rows, style, resolved.font_size, resolved.dpi);
        const ON_BoundingBox plate = plate_of(run, style, resolved.dpi);
        const double gap = std::max(style.gap * resolved.dpi, 3.0 * resolved.dpi);
        const auto at = [&](double side) -> std::optional<Anchor> {
            const double edge = side < 0.0 ? plate.m_min.y : plate.m_max.y;
            const ON_2dPoint origin = lens.at + ON_2dVector{-plate.Center().x, ruler.baseline + side * gap + edge};
            auto anchor = anchor_of(run, origin, 0.0, style, resolved.dpi);
            return lens.holds(anchor.box, (resolved.halo_width + 0.5 * resolved.width) * resolved.dpi) ? std::optional{std::move(anchor)} : std::nullopt;
        };
        const double toward = ruler.baseline < 0.0 ? 1.0 : -1.0;
        return at(toward).or_else([&] { return at(-toward); }).transform([&run](Anchor anchor) { return Scale_caption{.run = std::move(run), .anchor = std::move(anchor)}; });
    };
    return resolved.font_size > 0.0 ? lettered() : std::nullopt;
}

auto draw_caption(const Scale_caption& caption, const Resolved_style& style, const ON_Color& ink, CRhinoDisplayPipeline& pipeline) -> void {
    Resolved_style plain = style;
    plain.ink = ink;
    plain.fill = style.halo;
    plain.width = 0.0;
    label(pipeline, caption.run, caption.anchor, plain, false, std::nullopt);
}

}

auto draw_inset(const Draw_pass& target, const Reader& reader, const rhino_inset& inset, const Candidate& candidate, const Resolved_style& style) -> std::expected<void, values::Rhino_error> {
    CRhinoDisplayPipeline& pipeline = target.pipeline;
    const View& view = target.view;
    const Lens lens = lens_of(reader.rows(), inset, candidate);
    const auto captured = style.opacity > 0.0 ? capture_of(reader, inset, candidate, lens, pipeline) : std::nullopt;
    return captured
        .transform([&](const Inset_image& image) {
            const bool modeled = image.scale.has_value();
            const double zoom = modeled ? 1.0 : candidate.zoom;
            const auto ruler = image.annotations == rhino_widget_inset_annotations_none ? image.scale.and_then([&](double scale) { return calibration_of(lens, style, scale); }) : std::nullopt;
            const ON_Color ink = visible(style.ink) ? style.ink : style.stroke;
            const ON_Color rim = visible(style.stroke) ? style.stroke : ink;
            const rhino_widget_inset_uniforms uniforms{
                .rim = rgba(rim),
                .halo = rgba(style.halo),
                .wash = rgba(style.fill),
                .center = modeled ? simd_float2{0.5F, 0.5F} : simd_float2{static_cast<float>(inset.sample.x), static_cast<float>(image.bottom_up ? 1.0 - inset.sample.y : inset.sample.y)},
                .texel =
                    {static_cast<float>(1.0 / (static_cast<double>(image.texture.width) * zoom)),
                        static_cast<float>((image.bottom_up ? -1.0 : 1.0) / (static_cast<double>(image.texture.height) * zoom))},
                .radius = static_cast<float>(lens.radius),
                .width = pixel_length(style, style.width),
                .spread = pixel_length(style, style.halo_width),
                .opacity = static_cast<float>(style.opacity),
                .nearest = inset.filter == rhino_inset_filter_nearest || (inset.filter == rhino_inset_filter_automatic && zoom > 1.0) ? 1U : 0U,
                .clip_count = static_cast<std::uint32_t>(image.outline.length / (3U * sizeof(std::uint32_t))),
                .associated_alpha = magic_enum::enum_flags_test(inset.flags, rhino_inset_flags_associated_alpha) ? 1U : 0U,
                .opaque = modeled ? 1U : 0U,
                .annotations = image.annotations
            };
            const auto corner = [&, edge = lens.radius + 1.0](double across, double down) {
                const simd_float2 at = clipped(view, lens.at + edge * ON_2dVector{across, down});
                return rhino_widget_surface_vertex{.clip = {at.x, at.y, 0.0F, 1.0F}, .world = {}, .plane = {static_cast<float>(edge * across), static_cast<float>(edge * down)}};
            };
            const auto paint = [&](Shaders& shaders, const viewport::Pass& pass) {
                return shaders.pipelines().bind(pass, shaders.inset()).and_then([&] {
                    constexpr std::uint32_t unclipped{};
                    image.outline != nil ? [pass.encoder setFragmentBuffer:image.outline offset:0U atIndex:1U] : [pass.encoder setFragmentBytes:&unclipped length:sizeof(unclipped) atIndex:1U];
                    [pass.encoder setFragmentTexture:image.texture atIndex:0U];
                    [pass.encoder setFragmentTexture:image.overlay atIndex:1U];
                    [pass.encoder setFragmentBytes:&uniforms length:sizeof(uniforms) atIndex:0U];
                    return draw_surface(pass.encoder, MTLPrimitiveTypeTriangleStrip, std::array{corner(-1.0, -1.0), corner(1.0, -1.0), corner(-1.0, 1.0), corner(1.0, 1.0)});
                });
            };
            return draw_shaded(target, paint).transform([&] {
                std::ranges::for_each(leader_of(lens, candidate, style), [&](const ON_Line& leader) { draw_lines(std::span{&leader, 1UZ}, style, rim, style.width * style.dpi, pipeline); });
                std::ranges::for_each(ruler, [&](const Calibration& placed) {
                    draw_lines(scale_bar(lens, placed, style.dpi), style, ink, 2.0 * style.dpi, pipeline);
                    std::ranges::for_each(caption_of(lens, reader, placed, style, view), [&](const Scale_caption& caption) { draw_caption(caption, style, ink, pipeline); });
                });
            });
        })
        .value_or(std::unexpected{values::Rhino_error::declined});
}

}
