#include <ankerl/unordered_dense.h>
#include <boost/scope/scope_exit.hpp>
#include <magic_enum/magic_enum.hpp>
#include <magic_enum/magic_enum_flags.hpp>

#include <algorithm>
#include <array>
#include <bit>
#include <cmath>
#include <concepts>
#include <expected>
#include <functional>
#include <memory>
#include <optional>
#include <ranges>
#include <span>
#include <utility>
#include <variant>
#include <vector>

#include "attachments.h"
#include "attachments.hpp"
#include "data/outcomes/borrowed.hpp"
#include "data/outcomes/overloaded.hpp"
#include "data/outcomes/traversal.hpp"
#include "rhino/arguments.hpp"
#include "rhino/boundary.hpp"
#include "rhino/callbacks.hpp"
#include "rhino/enumerations.hpp"
#include "rhino/errors.h"
#include "rhino/errors.hpp"
#include "rhino/geometry.h"
#include "rhino/geometry.hpp"
#include "rhino/identities.h"
#include "rhino/identities.hpp"
#include "rhino/pixels.hpp"
#include "rhino/viewport/captures.hpp"
#include "rhino/viewport/displays.hpp"
#include "rhino/viewport/views.hpp"
#include "rhino/widgets/drawing/passes.hpp"
#include "rhino/widgets/drawing/views.hpp"
#include "rhino/widgets/lists/lists.hpp"
#include "rhino/widgets/lists/scenes.hpp"
#include "rhino/widgets/lists/selections.hpp"
#include "rhino/widgets/primitives/bounds.hpp"
#include "rhino/widgets/styles/transitions.hpp"

using data::outcomes::borrowed;
using data::outcomes::each;
using data::outcomes::Overloaded;
using data::outcomes::traverse;

namespace rhino::widgets {

namespace {

// --- [VALUES] --------------------------------------------------------------------------

constexpr auto bounds_channels = CSupportChannels::SC_CALCBOUNDINGBOX | CSupportChannels::SC_VIEWEXTENTS;
constexpr auto draw_channels = CSupportChannels::SC_POSTDRAWOBJECTS | CSupportChannels::SC_DRAWFOREGROUND;

// --- [TYPES] ---------------------------------------------------------------------------

struct Lighting {
    ON_ObjectArray<ON_Light> lights;
    ELightingScheme scheme;
};

struct Fade {
    ON_Color color;
    float amount;
};

struct Transparency {
    float amount;
};

struct Tint {
    ON_Color color;
};

struct Edge {
    ON_Color color;
};

struct Outline {
    ON_Color color;
};

struct Attribute {
    std::variant<CDisplayPipelineMaterial, Transparency, rhino_look_wireframe, Tint, Fade, rhino_look_hatch, Edge, Outline> value;

    static auto wires(CDisplayPipelineAttributes& attrs, rhino_wireframe_lines lines) -> void {
        const auto shown = [lines](rhino_wireframe_lines kind) { return magic_enum::enum_flags_test(lines, kind); };
        attrs.m_bShowEdges = shown(rhino_wireframe_lines_edges);
        attrs.m_bShowNakedEdges = shown(rhino_wireframe_lines_boundary);
        attrs.m_bShowNonmanifoldEdges = shown(rhino_wireframe_lines_nonmanifold);
        attrs.m_bShowMeshEdges = attrs.m_bShowEdges;
        attrs.m_bShowMeshNakedEdges = attrs.m_bShowNakedEdges;
        attrs.m_bShowMeshNonmanifoldEdges = attrs.m_bShowNonmanifoldEdges;
        attrs.m_bShowMeshWires = shown(rhino_wireframe_lines_mesh_wires);
        attrs.m_bShowIsocurves = shown(rhino_wireframe_lines_isocurves);
        attrs.SetShowTangentEdges(shown(rhino_wireframe_lines_tangent_edges));
        attrs.SetShowTangentSeams(shown(rhino_wireframe_lines_tangent_seams));
        attrs.SetSubDEdgeVisibility(CDisplayPipelineAttributes::SubDEdgeType::SmoothInterior, shown(rhino_wireframe_lines_smooth_subd));
        attrs.SetSubDEdgeVisibility(CDisplayPipelineAttributes::SubDEdgeType::CreaseInterior, attrs.m_bShowEdges);
        attrs.SetSubDEdgeVisibility(CDisplayPipelineAttributes::SubDEdgeType::NonManifold, attrs.m_bShowNonmanifoldEdges);
        attrs.SetSubDEdgeVisibility(CDisplayPipelineAttributes::SubDEdgeType::Boundary, attrs.m_bShowNakedEdges);
    }

    auto apply(CDisplayPipelineAttributes& attrs, double pixel_scale) const -> void {
        value.visit(Overloaded{
            [&](const Transparency& transparency) { attrs.SetDitherTransparencyEffect(transparency.amount); },
            [&](const Tint& tint) { attrs.m_ObjectColor = tint.color.WindowsRGB(); },
            [&](const Fade& fade) { attrs.SetColorFadeEffect(fade.color, fade.amount); },
            [&](const rhino_look_hatch& hatch) { attrs.SetDiagonalHatchEffect(hatch.strength, static_cast<float>(hatch.width * pixel_scale)); },
            [&](const Edge& edge) { attrs.m_nTEColor = edge.color.WindowsRGB(); },
            [&](const Outline& outline) { attrs.m_nTSiColor = outline.color.WindowsRGB(); },
            [&](const rhino_look_wireframe& wireframe) {
                const int width = std::max(1, static_cast<int>(std::lround(wireframe.width * pixel_scale)));
                attrs.SetAllObjectDrawingColors(values::color_of(wireframe.wire).WindowsRGB());
                attrs.m_bIgnoreHighlights = true;
                attrs.m_bShadeSurface = wireframe.face_opacity > 0.0F && attrs.m_bShadeSurface;
                attrs.m_bShowCurves = true;
                const auto usual = [&attrs] {
                    attrs.m_bShowIsocurves = false;
                    attrs.m_bShowEdges = true;
                    attrs.m_bShowNakedEdges = true;
                    attrs.m_bShowMeshEdges = true;
                    attrs.m_bShowMeshNakedEdges = true;
                    attrs.m_bShowMeshWires = false;
                    attrs.SetSubDEdgeVisibility(true);
                };
                wireframe.override_lines ? wires(attrs, wireframe.lines) : usual();
                attrs.SetDitherTransparencyEffect(attrs.m_bShadeSurface ? std::max(attrs.GetDitherTransparencyEffectAmount(), 1.0F - wireframe.face_opacity) : 0.0F);
                attrs.SetCurveThicknessUsage(1U);
                attrs.SetSurfaceThicknessUsage(1U);
                attrs.SetSurfaceNakedEdgeUseNormalEdgeThickness(true);
                attrs.m_nCurveThickness = width;
                attrs.m_nEdgeThickness = width;
                attrs.m_nMeshEdgeThickness = width;
                attrs.m_nMeshNakedEdgeThickness = width;
                attrs.SetSubDThicknessUsage(1U);
                std::ranges::for_each(magic_enum::enum_values<CDisplayPipelineAttributes::SubDEdgeType>(), [&](auto edge) { attrs.SetSubDEdgeThickness(edge, static_cast<float>(width)); });
            },
            [&](const CDisplayPipelineMaterial& material) {
                std::ranges::for_each(borrowed(attrs.m_pMaterial), [&](CDisplayPipelineMaterial& drawn) {
                    drawn = material;
                    attrs.m_bUseObjectMaterial = true;
                    attrs.ComputeMaterialHash();
                });
            }
        });
    }
};

struct Pose {
    std::optional<ON_Xform> motion{};
    bool visible{true};

    auto then(const Pose& next) const -> Pose { return {.motion = motion && next.motion ? *next.motion * *motion : next.motion ? next.motion : motion, .visible = visible && next.visible}; }
};

struct Drawn_object {
    const CRhinoObject& object;
    const CRhinoObject& holder;

    static auto of(const CRhinoDisplayPipeline& pipeline, const CRhinoObject& object [[clang::lifetimebound]]) -> Drawn_object {
        const auto* const outermost = object.IsInstanceDefinitionGeometry() ? pipeline.ActiveTopLevelObject() : nullptr;
        return {.object = object, .holder = outermost != nullptr ? *outermost : object};
    }
};

struct Scope {
    ON_UuidList objects;
    unsigned int geometry;
    rhino_selection_scope selection;

    auto includes(const Drawn_object& drawn) const -> bool {
        const auto selected = [this](const CRhinoObject& held) { return held.IsSelected(selection != rhino_selection_scope_selected) != 0; };
        return (geometry & (std::to_underlying(drawn.object.ObjectType()) | std::to_underlying(drawn.holder.ObjectType()))) != 0U
               && (selection == rhino_selection_scope_any || (selection != rhino_selection_scope_unselected) == (selected(drawn.object) || selected(drawn.holder)))
               && (objects.Count() == 0 || objects.FindUuid(drawn.object.ModelObjectId()) || objects.FindUuid(drawn.holder.ModelObjectId()));
    }
};

auto append_members(const CRhinoObject& object, ON_SimpleArray<ON_UUID>& ids) -> void {
    const auto block = borrowed(CRhinoInstanceObject::Cast(&object)).and_then([](const CRhinoInstanceObject& instance) static { return borrowed(instance.InstanceDefinition()); });
    std::ranges::for_each(block, [&ids](const CRhinoInstanceDefinition& definition) {
        const auto member = [&definition](int index) { return borrowed(definition.Object(index)); };
        std::ranges::for_each(std::views::indices(definition.ObjectCount()) | std::views::transform(member) | std::views::join, [&ids](const CRhinoObject& held) {
            ids.Append(held.ModelObjectId());
            append_members(held, ids);
        });
    });
}

struct Object_display_attributes {
    Scope scope;
    std::vector<Attribute> attributes{};
    Pose pose{};

    auto append(const rhino_look_effect& spec) -> std::expected<void, values::Rhino_error>;

    auto restyles() const -> bool { return !attributes.empty(); }

    auto places() const -> bool { return pose.motion || !pose.visible; }

    auto channels() const -> UINT {
        return (restyles() ? CSupportChannels::SC_OBJECTDISPLAYATTRS : 0U) | (places() ? CSupportChannels::SC_OBJECTCULLING : 0U) | (pose.motion ? CSupportChannels::SC_CALCBOUNDINGBOX : 0U);
    }
};

auto fraction(float value) -> std::expected<float, values::Rhino_error> {
    return values::require(value >= 0.0F && value <= 1.0F, values::Rhino_error::out_of_range).transform([value] { return value; });
}

auto Object_display_attributes::append(const rhino_look_effect& spec) -> std::expected<void, values::Rhino_error> {
    const auto& data = spec.data;
    const auto style = [this](auto value) -> std::expected<void, values::Rhino_error> {
        attributes.push_back(Attribute{.value = std::move(value)});
        return {};
    };
    return values::visit_enumerator(spec.kind,
        Overloaded{
            [&](magic_enum::enum_constant<rhino_look_kind_tinted>) { return style(Tint{.color = values::color_of(data.color)}); },
            [&](magic_enum::enum_constant<rhino_look_kind_faded>) {
                return fraction(data.fade.amount).and_then([&](float amount) { return style(Fade{.color = values::color_of(data.fade.toward), .amount = amount}); });
            },
            [&](magic_enum::enum_constant<rhino_look_kind_dithered>) { return fraction(data.dither).and_then([&](float amount) { return style(Transparency{.amount = amount}); }); },
            [&](magic_enum::enum_constant<rhino_look_kind_hatched>) {
                return values::all(fraction(data.hatch.strength), values::positive(static_cast<double>(data.hatch.width))).and_then([&] { return style(data.hatch); });
            },
            [&](magic_enum::enum_constant<rhino_look_kind_edged>) { return style(Edge{.color = values::color_of(data.color)}); },
            [&](magic_enum::enum_constant<rhino_look_kind_outlined>) { return style(Outline{.color = values::color_of(data.color)}); },
            [&](magic_enum::enum_constant<rhino_look_kind_placed>) {
                return values::check(std::bit_cast<ON_Xform>(data.pose)).transform([this](const ON_Xform& motion) { pose = pose.then({.motion = motion}); });
            },
            [this](magic_enum::enum_constant<rhino_look_kind_hidden>) -> std::expected<void, values::Rhino_error> {
                pose.visible = false;
                return {};
            },
            [&](magic_enum::enum_constant<rhino_look_kind_wireframe>) {
                const auto& wire = data.wireframe;
                return values::all(fraction(wire.face_opacity),
                    values::require(wire.width > 0, values::Rhino_error::out_of_range),
                    values::require(!wire.override_lines || wire.lines == rhino_wireframe_lines_none || magic_enum::enum_flags_contains(wire.lines), values::Rhino_error::invalid))
                    .and_then([&] { return style(wire); });
            },
            [&](magic_enum::enum_constant<rhino_look_kind_shaded>) {
                return values::as<ON_Material>(data.material).and_then([&](const ON_Material& material) { return style(CDisplayPipelineMaterial{material}); });
            }
        });
}

struct Conduit_settings {
    std::vector<Object_display_attributes> looks;
    std::vector<ON_ClippingPlaneInfo> clipping;
    std::optional<ON_Interval> depth;
    std::optional<viewport::Side> side;
    std::optional<Lighting> lighting;
    unsigned int document;
    ON::active_space space;
    rhino_conduit_flags flags;

    auto has(rhino_conduit_flags flag) const -> bool { return magic_enum::enum_flags_test(flags, flag); }
};

auto channels_of(const Conduit_settings& spec, bool draws) -> UINT {
    const UINT modes = (spec.lighting ? CSupportChannels::SC_SETUPLIGHTING : 0U) | (spec.depth || !spec.clipping.empty() ? CSupportChannels::SC_CALCCLIPPINGPLANES : 0U);
    const bool exclusive = draws && spec.has(rhino_conduit_flags_exclusive);
    const bool extends =
        spec.has(rhino_conduit_flags_extents) && (exclusive || std::ranges::any_of(spec.looks, [](const Object_display_attributes& look) static { return look.pose.motion.has_value(); }));
    const UINT bounds = (exclusive ? CSupportChannels::SC_CALCBOUNDINGBOX : 0U) | (extends ? CSupportChannels::SC_VIEWEXTENTS : 0U);
    const UINT halves = spec.side && !spec.looks.empty() ? CSupportChannels::SC_DRAWOBJECT | CSupportChannels::SC_POSTOBJECTDRAW | CSupportChannels::SC_POSTDRAWOBJECTS : 0U;
    return std::ranges::fold_left(spec.looks | std::views::transform(&Object_display_attributes::channels), (draws ? draw_channels : 0U) | modes | bounds | halves, std::bit_or{});
}

constexpr auto invalidate = [](const CRhinoViewport& port) static { std::ranges::for_each(borrowed(port.DisplayPipeline()), &CRhinoDisplayPipeline::ForceFrameBufferUpdate); };

class Conduit final : public CRhinoDisplayConduit, public Host {
public:
    Conduit(std::weak_ptr<Scene> state, rhino_handle host, rhino_handle list, Conduit_settings spec, std::span<const std::reference_wrapper<const CRhinoViewport>> viewports)
        : CRhinoDisplayConduit{channels_of(spec, list != rhino_handle{})}, Host{list}, state_{std::move(state)}, host_{host}, settings_{std::move(spec)} {
        EnableConstantBinding(viewports.empty());
        const auto bind = settings_.has(rhino_conduit_flags_exclusive) ? +[](Conduit& conduit, const CRhinoViewport& viewport) static { conduit.BindExclusive(viewport.VP(), false); }
                                                                       : +[](Conduit& conduit, const CRhinoViewport& viewport) static { conduit.Bind(viewport); };
        std::ranges::for_each(viewports, [&](const CRhinoViewport& viewport) { bind(*this, viewport); });
        narrow();
        Enable(settings_.document);
        invalidate_ports();
    }

    ~Conduit() override {
        values::contain([this] {
            Disable();
            invalidate_ports();
            redraw(*this);
        });
    }

    auto attached(const CRhinoViewport& viewport) const -> bool override { return covers(settings_.document, viewport) && (ConstantBinding() || IsBound(viewport, true)); }

    auto shows(const CRhinoViewport& viewport) const -> bool override {
        return attached(viewport) && (settings_.space == ON::active_space::no_space || settings_.space == CRhinoViewport::ActiveSpaceFromViewType(viewport.View().m_view_type));
    }

    auto extends(const CRhinoViewport& viewport) const -> bool override { return settings_.has(rhino_conduit_flags_extents) && shows(viewport); }

    auto excludes(const CRhinoViewport& viewport) const -> bool override { return settings_.has(rhino_conduit_flags_exclusive) && shows(viewport); }

    auto participates(const CRhinoDisplayPipeline& pipeline) const -> bool override { return !settings_.has(rhino_conduit_flags_live_only) || pipeline.SelectionMap() || !output_pass(pipeline); }

    auto ExecConduit(CRhinoDisplayPipeline& pipeline, UINT channel, bool&) -> bool override {
        const values::Protected_region region;
        const auto deliver = [&](auto work) {
            const auto state = lock_scene(state_);
            const auto port = viewport::active_viewport_of(pipeline).or_else([&] { return borrowed(static_cast<const CRhinoViewport*>(Viewport())); });
            const auto held = state ? state->hosts.copy(host_).value_or(nullptr) : nullptr;
            const auto viewless = [&] {
                const auto* const document = pipeline.GeometrySource();
                const bool same = settings_.document == CRhinoDoc::NullRuntimeSerialNumber || (document != nullptr && document->RuntimeSerialNumber() == settings_.document);
                return output_pass(pipeline) && same && settings_.space == ON::active_space::no_space && (ConstantBinding() || IsBound(pipeline, true) || IsBound(pipeline.VP(), true));
            };
            const auto active = held && participates(pipeline) && (port ? shows(*port) : viewless()) ? borrowed(m_pChannelAttrs) : std::nullopt;
            std::ranges::for_each(active, [&](CChannelAttributes& attrs) { return std::invoke(work, port, attrs); });
            return true;
        };
        const auto object = [&] {
            static constexpr values::Correspondence handlers{
                values::Row{.encoded = CSupportChannels::SC_OBJECTCULLING, .decoded = &Conduit::place},
                values::Row{.encoded = CSupportChannels::SC_OBJECTDISPLAYATTRS, .decoded = &Conduit::restyle},
                values::Row{.encoded = CSupportChannels::SC_DRAWOBJECT, .decoded = &Conduit::withhold},
                values::Row{.encoded = CSupportChannels::SC_POSTOBJECTDRAW, .decoded = &Conduit::rejoin}
            };
            return deliver([&](std::optional<const CRhinoViewport&>, CChannelAttributes& attrs) {
                return handlers.decode(channel).transform([&](auto work) {
                    std::ranges::for_each(borrowed(attrs.m_pObject), [&](const CRhinoObject& held) { std::invoke(work, *this, pipeline, attrs, Drawn_object::of(pipeline, held)); });
                });
            });
        };
        const auto frame = [&](Clock::time_point now) {
            return values::contain(
                true, [&] { return deliver([&](std::optional<const CRhinoViewport&> viewport, CChannelAttributes& attrs) { return submit(channel, pipeline, viewport, attrs, now); }); });
        };
        const bool objects = (channel & CSupportChannels::SC_OBJECT_BASED_CHANNEL) != 0U;
        return objects ? values::unpooled_catch([](rhino_status) static noexcept { return true; }, object) : frame(Clock::now());
    }

    auto rebind(const rhino_uuid& prior, const rhino_uuid& next) -> std::expected<void, values::Rhino_error> override {
        const auto replace = [&](const CRhinoViewport& from, const CRhinoViewport& to) {
            return values::require(settings_.has(rhino_conduit_flags_exclusive) ? ReplaceBinding(from.VP(), to.VP()) : ReplaceBinding(from, to), values::Rhino_error::declined).transform([&] {
                const auto parent = [](const CRhinoViewport& port) static {
                    return borrowed(port.ParentView()).transform([](const CRhinoView& view) static { return view.RuntimeSerialNumber(); }).value_or(0U);
                };
                const auto from_view = parent(from);
                const auto to_view = parent(to);
                invalidate(from);
                invalidate(to);
                const std::array views{from_view, from_view == to_view ? 0U : to_view};
                const auto live = [](unsigned int serial) static { return borrowed(CRhinoView::FromRuntimeSerialNumber(serial)); };
                std::ranges::for_each(views | std::views::transform(live) | std::views::join, [](CRhinoView& view) static { view.Redraw(); });
            });
        };
        return values::build_from(replace, viewport::resolve_viewport(settings_.document, prior), viewport::resolve_viewport(settings_.document, next));
    }

    auto split(const viewport::Side& side) -> std::expected<void, values::Rhino_error> override {
        return values::require(settings_.side.has_value(), values::Rhino_error::mismatched).transform([&] {
            settings_.side = side;
            invalidate_ports();
        });
    }

private:
    std::weak_ptr<Scene> state_;
    rhino_handle host_;
    Conduit_settings settings_;
    ON_UUID withheld_{ON_CreateId()};
    bool drawing_looks_{};

    auto invalidate_ports() const -> void {
        ON_SimpleArray<unsigned int> serials;
        const auto count = CRhinoViewport::GetViewportList(settings_.document, 0U, serials);
        auto ports = serials
                     | std::views::take(count)
                     | std::views::transform([](unsigned int serial) static { return viewport::viewport_of(serial); })
                     | std::views::join
                     | std::views::filter([this](const CRhinoViewport& viewport) { return attached(viewport); });
        std::ranges::for_each(ports, invalidate);
    }

    auto narrow() -> void {
        const auto scopes = settings_.looks | std::views::transform(&Object_display_attributes::scope);
        const auto selects = [](const Scope& scope) static { return scope.selection == rhino_selection_scope_selected || scope.selection == rhino_selection_scope_selected_including_subobjects; };
        const auto held = [document = borrowed(CRhinoDoc::FromRuntimeSerialNumber(settings_.document))](
                              const ON_UUID& id) { return document.and_then([&id](const CRhinoDoc& source) { return borrowed(source.LookupObject(id)); }); };
        const auto ids = std::ranges::fold_left(scopes, std::optional{ON_SimpleArray<ON_UUID>{}}, [&held](std::optional<ON_SimpleArray<ON_UUID>> objects, const Scope& scope) {
            return scope.objects.Count() == 0 ? std::nullopt : std::move(objects).transform([&](ON_SimpleArray<ON_UUID> listed) {
                const std::span<const ON_UUID> stated{scope.objects.Array(), static_cast<std::size_t>(scope.objects.Count())};
                listed.Append(scope.objects.Count(), scope.objects.Array());
                std::ranges::for_each(stated | std::views::transform(held) | std::views::join, [&listed](const CRhinoObject& object) { append_members(object, listed); });
                return listed;
            });
        });
        SetGeometryFilter(std::ranges::fold_left(scopes | std::views::transform(&Scope::geometry), 0U, std::bit_or{}));
        SetSelectedFilter(!scopes.empty() && std::ranges::all_of(scopes, selects), std::ranges::contains(scopes, rhino_selection_scope_selected_including_subobjects, &Scope::selection));
        SetObjectFilter(ids.value_or(ON_SimpleArray<ON_UUID>{}));
    }

    // --- [OBJECTS]

    auto looks_at(const Drawn_object& drawn, auto (Object_display_attributes::*acts)() const->bool) const {
        return settings_.looks | std::views::filter(acts) | std::views::filter([drawn](const Object_display_attributes& look) { return look.scope.includes(drawn); });
    }

    auto looks_on(const Drawn_object& drawn) const -> bool {
        return std::ranges::any_of(settings_.looks, [&drawn](const Object_display_attributes& look) { return look.scope.includes(drawn); });
    }

    auto pose_of(const Drawn_object& drawn) const -> Pose {
        return std::ranges::fold_left(looks_at(drawn, &Object_display_attributes::places) | std::views::transform(&Object_display_attributes::pose), Pose{}, &Pose::then);
    }

    auto splits(const CRhinoDisplayPipeline& pipeline) const -> bool {
        const bool raster = borrowed(pipeline.DisplayAttrs()).transform([](const CDisplayPipelineAttributes& attrs) static { return attrs.RealtimeDisplayId() == ON_nil_uuid; }).value_or(true);
        return raster && settings_.side.transform([&pipeline](const viewport::Side& side) { return side.splits(pipeline); }).value_or(false);
    }

    auto kept(const CRhinoDisplayPipeline& pipeline) const -> std::optional<ON_PlaneEquation> {
        return settings_.side.and_then([&pipeline](const viewport::Side& side) { return side.kept(pipeline); });
    }

    auto restyle(CRhinoDisplayPipeline& pipeline, CChannelAttributes&, const Drawn_object& drawn) -> void {
        std::ranges::for_each(borrowed(drawing_looks_ || !splits(pipeline) ? m_pDisplayAttrs : nullptr), [&](CDisplayPipelineAttributes& display) {
            std::array<const Attribute*, std::variant_size_v<decltype(Attribute::value)>> last{};
            std::ranges::for_each(looks_at(drawn, &Object_display_attributes::restyles) | std::views::transform(&Object_display_attributes::attributes) | std::views::join,
                [&last](const Attribute& stated) { last.at(stated.value.index()) = &stated; });
            std::ranges::for_each(last | std::views::transform([](const Attribute* stated) static { return borrowed(stated); }) | std::views::join,
                [&display, scale = viewport::pixel_scale_of(pipeline)](const Attribute& stated) { stated.apply(display, scale); });
        });
    }

    auto withhold(CRhinoDisplayPipeline& pipeline, CChannelAttributes& attrs, const Drawn_object& drawn) -> void {
        const bool whole = drawing_looks_ || !attrs.m_bDrawObject || pipeline.DrawingHighlightedObjects() || pipeline.InQuickDrawSurface();
        std::ranges::for_each(!whole && splits(pipeline) && looks_on(drawn) ? kept(pipeline) : std::nullopt,
            [&](const ON_PlaneEquation& half) { viewport::Clipping::of(pipeline).with(withheld_, half).apply(pipeline); });
    }

    auto rejoin(CRhinoDisplayPipeline& pipeline, CChannelAttributes&, const Drawn_object&) -> void {
        const auto clipping = viewport::Clipping::of(pipeline);
        const bool withheld = std::ranges::any_of(clipping.planes, [this](const ON_ClippingPlaneInfo& plane) { return plane.m_plane_id == withheld_; });
        std::ranges::for_each(borrowed(withheld ? &clipping : nullptr), [&](const viewport::Clipping& held) { held.without(withheld_).apply(pipeline); });
    }

    auto draw_looks(CRhinoDisplayPipeline& pipeline) -> void {
        std::ranges::for_each(splits(pipeline) ? kept(pipeline) : std::nullopt, [&](const ON_PlaneEquation& half) {
            struct Looked {
                std::reference_wrapper<const CRhinoObject> object;
                std::optional<ON_Xform> motion;
            };

            const auto looked = [&](int index) {
                return borrowed(pipeline.GetObject(index)).and_then([this](const CRhinoObject& object) -> std::optional<Looked> {
                    const Drawn_object drawn{.object = object, .holder = object};
                    const Pose pose = pose_of(drawn);
                    return pose.visible && looks_on(drawn) ? std::optional{Looked{.object = object, .motion = pose.motion}} : std::nullopt;
                });
            };
            const auto rows = std::views::indices(pipeline.GetObjectCount()) | std::views::transform(looked) | std::views::join | std::ranges::to<std::vector>();
            drawing_looks_ = true;
            const boost::scope::scope_exit ended{[this] noexcept { drawing_looks_ = false; }};
            viewport::clip_to(pipeline, half, [&] {
                std::ranges::for_each(rows, [&](const Looked& row) { pipeline.DrawObject(&row.object.get(), row.motion ? &*row.motion : nullptr); });
                pipeline.FlushPipeline();
            });
        });
    }

    auto place(CRhinoDisplayPipeline& pipeline, CChannelAttributes& attrs, const Drawn_object& drawn) -> void {
        const Pose pose = splits(pipeline) ? Pose{} : pose_of(drawn);
        attrs.m_bDrawObject = attrs.m_bDrawObject && pose.visible;
        const auto placed = [&](const ON_Xform& motion) -> std::optional<const ON_Xform&> {
            return borrowed(attrs.m_bDrawObject && !pipeline.ViewInDynamicDisplay() && motion.IsValid() && !motion.IsIdentity() ? &motion : nullptr);
        };
        std::ranges::for_each(pose.motion.and_then(placed), [&](const ON_Xform& motion) { return pipeline.MultiplyObjectTransform(attrs.m_nObjectIndex, motion, -1); });
    }

    // --- [FRAMES]

    auto submit(UINT channel, CRhinoDisplayPipeline& pipeline, std::optional<const CRhinoViewport&> viewport, CChannelAttributes& attrs, Clock::time_point now)
        -> std::expected<void, values::Rhino_error> {
        static constexpr values::Correspondence handlers{
            values::Row{.encoded = CSupportChannels::SC_POSTDRAWOBJECTS, .decoded = &Conduit::draw_middle},
            values::Row{.encoded = CSupportChannels::SC_DRAWFOREGROUND, .decoded = &Conduit::draw<Depth::front>},
            values::Row{.encoded = CSupportChannels::SC_CALCBOUNDINGBOX, .decoded = &Conduit::bound},
            values::Row{.encoded = CSupportChannels::SC_VIEWEXTENTS, .decoded = &Conduit::bound},
            values::Row{.encoded = CSupportChannels::SC_SETUPLIGHTING, .decoded = &Conduit::light},
            values::Row{.encoded = CSupportChannels::SC_CALCCLIPPINGPLANES, .decoded = &Conduit::clip}
        };
        return handlers.decode(channel).transform([&](auto work) { std::invoke(work, *this, pipeline, viewport, attrs, now); });
    }

    auto draw_middle(CRhinoDisplayPipeline& pipeline, std::optional<const CRhinoViewport&> viewport, CChannelAttributes& attrs, Clock::time_point now) -> void {
        draw_looks(pipeline);
        draw<Depth::tested>(pipeline, viewport, attrs, now);
    }

    template <Depth Depth>
    auto draw(CRhinoDisplayPipeline& pipeline, std::optional<const CRhinoViewport&>, CChannelAttributes&, Clock::time_point now) -> void {
        const auto drawn = [&] { std::ranges::for_each(access_of(state_, list()), [&](const List_access& shown) { shown.draw(pipeline, {.depth = Depth}, now); }); };
        const auto half = kept(pipeline);
        half ? viewport::clip_to(pipeline, *half, drawn) : drawn();
    }

    auto bound(CRhinoDisplayPipeline& pipeline, std::optional<const CRhinoViewport&> viewport, CChannelAttributes& attrs, Clock::time_point now) -> void {
        const auto exclusive = [&] { std::ranges::for_each(access_of(state_, list()), [&](const List_access& shown) { attrs.m_BoundingBox.Union(bounds_of(*shown.list, pipeline, now)); }); };
        settings_.has(rhino_conduit_flags_exclusive) ? exclusive() : include_bounds(pipeline, viewport, attrs);
    }

    auto light(CRhinoDisplayPipeline&, std::optional<const CRhinoViewport&>, CChannelAttributes& attrs, Clock::time_point) -> void {
        std::ranges::for_each(settings_.lighting, [&](const Lighting& lighting) {
            attrs.m_eLightingScheme = lighting.scheme;
            attrs.m_Lights = lighting.lights;
        });
    }

    auto include_bounds(CRhinoDisplayPipeline& pipeline, std::optional<const CRhinoViewport&> viewport, CChannelAttributes& attrs) const -> void {
        const auto moved = [&, split = splits(pipeline)](int index) {
            return borrowed(pipeline.GetObject(index)).and_then([&](const CRhinoObject& object) -> std::optional<ON_BoundingBox> {
                const Pose pose = pose_of({.object = object, .holder = object});
                const auto installed = borrowed(pose.visible && pose.motion ? pipeline.GetObjectTransform(index) : nullptr);
                const auto beyond = [&](const ON_Xform& motion) { return motion * installed.value_or(ON_Xform::IdentityTransformation); };
                const auto motion = split && pose.visible ? pose.motion.transform(beyond) : installed.transform([](const ON_Xform& held) static { return held; });
                return motion.and_then([&](const ON_Xform& placed) {
                    auto box = object.BoundingBox(viewport ? &*viewport : nullptr);
                    return box.IsValid() && box.Transform(placed) ? std::optional{box} : std::nullopt;
                });
            });
        };
        std::ranges::for_each(
            std::views::indices(pipeline.GetObjectCount()) | std::views::transform(moved) | std::views::join, [&attrs](const ON_BoundingBox& box) { attrs.m_BoundingBox.Union(box); });
    }

    auto clip(CRhinoDisplayPipeline& pipeline, std::optional<const CRhinoViewport&> viewport, CChannelAttributes& attrs, Clock::time_point) -> void {
        const bool perspective = pipeline.VP().IsPerspectiveProjection();
        std::ranges::for_each(settings_.depth | std::views::filter([perspective](const ON_Interval& depth) { return !perspective || depth[0] > 0.0; }), [&attrs](const ON_Interval& depth) {
            attrs.m_dNear = depth[0];
            attrs.m_dFar = depth[1];
        });
        const auto inherited =
            viewport.and_then([&](const CRhinoViewport& port) { return borrowed(!settings_.clipping.empty() && attrs.m_ClippingPlanes.Count() == 0 ? &port.View().m_clipping_planes : nullptr); });
        std::ranges::for_each(inherited, [&attrs](const ON_SimpleArray<ON_ClippingPlaneInfo>& planes) { attrs.m_ClippingPlanes.Append(planes.Count(), planes.Array()); });
        attrs.m_ClippingPlanes.Append(static_cast<int>(settings_.clipping.size()), settings_.clipping.data());
    }
};

class Session_conduit final : public CRhinoDisplayConduit {
public:
    explicit Session_conduit(Scene& state)
        : CRhinoDisplayConduit{bounds_channels | CSupportChannels::SC_DRAWFOREGROUND}, state_{state.weak_from_this()} {}

    auto ExecConduit(CRhinoDisplayPipeline& pipeline, UINT channel, bool&) -> bool override {
        const auto now = Clock::now();
        return values::contain(true, [&] {
            const values::Protected_region region;
            const auto owner = lock_scene(state_);
            std::ranges::for_each(borrowed(owner.get()), [&](Scene& state) { channel == CSupportChannels::SC_DRAWFOREGROUND ? print(state, pipeline, now) : bound(state, pipeline, channel, now); });
            return true;
        });
    }

    auto NotifyConduit(EConduitNotifiers notification, CRhinoDisplayPipeline& pipeline) -> void override {
        const auto now = Clock::now();
        values::contain([&] {
            const values::Protected_region region;
            const auto deleted = borrowed(notification == CN_PIPELINEDELETED ? &pipeline : nullptr);
            std::ranges::for_each(deleted, [&](const CRhinoDisplayPipeline& retired) { retire_pipeline(retired, now); });
        });
    }

private:
    static auto for_hosts(Scene& state, std::invocable<const std::shared_ptr<Host>&> auto work) -> void {
        std::ranges::for_each(state.hosts.keys() | std::views::take_while([&](rhino_handle) { return state.open(); }), [&](rhino_handle handle) { return state.hosts.copy(handle).transform(work); });
    }

    auto retire_pipeline(const CRhinoDisplayPipeline& pipeline, Clock::time_point now) -> void {
        const auto port = viewport::active_viewport_of(pipeline);
        values::post([state = state_, serial = pipeline.RuntimeSerialNumber(), view = port.transform(serial_of).value_or(0U), now] {
            const values::Protected_region region;
            const auto owner = lock_scene(state);
            const auto retire = [&](Scene& held) {
                const auto discard = std::bind_back(&List::discard_pipeline_evaluations, serial);
                std::ranges::for_each(held.lists.keys(), [&](rhino_handle key) { return held.lists.copy(key).transform(discard); });
                const auto unviewed = borrowed(view != 0U && !viewport::viewport_of(view) ? &held : nullptr);
                std::ranges::for_each(unviewed, [now](Scene& orphaned) { for_hosts(orphaned, [now](const std::shared_ptr<Host>& host) { host->redefined(now); }); });
            };
            std::ranges::for_each(borrowed(owner.get()), retire);
        });
    }

    static auto for_lists(Scene& state, std::predicate<const Host&> auto visible, std::invocable<List&> auto work) -> void {
        ankerl::unordered_dense::set<const List*> visited;
        for_hosts(state, [&](const std::shared_ptr<Host>& host) {
            const auto list = visible(*host) ? state.lists.copy(host->list()).value_or(nullptr) : nullptr;
            const auto unseen = borrowed(list && visited.emplace(list.get()).second ? list.get() : nullptr);
            std::ranges::for_each(unseen, work);
        });
    }

    auto bound(Scene& state, CRhinoDisplayPipeline& pipeline, UINT channel, Clock::time_point now) -> void {
        std::ranges::for_each(borrowed(m_pChannelAttrs), [&](CChannelAttributes& attrs) {
            const auto port = viewport::active_viewport_of(pipeline).or_else([&] { return borrowed(static_cast<const CRhinoViewport*>(Viewport())); });
            const auto shows = channel == CSupportChannels::SC_VIEWEXTENTS ? &Host::extends : &Host::shows;
            const bool exclusive = port && std::ranges::any_of(state.hosts.entries() | std::views::values, [&](const auto& host) { return host->excludes(*port); });
            const auto showing = [&](const Host& host) {
                return port ? host.participates(pipeline) && (!exclusive || host.excludes(*port)) && std::invoke(shows, host, *port) : output_pass(pipeline) && host.outputs(pipeline);
            };
            for_lists(state, showing, [&](List& list) { attrs.m_BoundingBox.Union(bounds_of(list, pipeline, now)); });
        });
    }

    static auto print(Scene& owner, CRhinoDisplayPipeline& pipeline, Clock::time_point now) -> void {
        const auto captured = borrowed(output_pass(pipeline) ? &owner : nullptr);
        std::ranges::for_each(
            captured, [&](Scene& state) { for_lists(state, [&](const Host& host) { return host.outputs(pipeline); }, [&](List& list) { return draw(list, state, pipeline, {}, now); }); });
    }

    std::weak_ptr<Scene> state_;
};

}

// --- [OPERATIONS] ----------------------------------------------------------------------

namespace {

auto lighting_of(const rhino_conduit& conduit) -> std::expected<std::optional<Lighting>, values::Rhino_error> {
    return values::decode_optional(borrowed(static_cast<const ON_SimpleArray<ON_Geometry*>*>(conduit.lights)), [&conduit](const ON_SimpleArray<ON_Geometry*>& lights) {
        return values::build_from(
            [](const std::vector<std::reference_wrapper<const ON_Light>>& decoded, ELightingScheme scheme) {
                ON_ObjectArray<ON_Light> held{decoded.size()};
                std::ranges::for_each(decoded, [&held](const ON_Light& light) { held.Append(light); });
                return Lighting{.lights = std::move(held), .scheme = scheme};
            },
            values::light_list_of(lights),
            values::enumerator_of(static_cast<ELightingScheme>(conduit.lighting)));
    });
}

auto space_of(rhino_active_space active_space) -> std::expected<ON::active_space, values::Rhino_error> {
    const ON::active_space space = ON::ActiveSpace(active_space);
    return std::cmp_equal(std::to_underlying(space), active_space) ? std::expected<ON::active_space, values::Rhino_error>{space} : std::unexpected{values::Rhino_error::invalid};
}

auto object_display_attributes_of(const rhino_object_look& spec) -> std::expected<Object_display_attributes, values::Rhino_error> {
    return values::build_from(
        [&spec](std::span<const rhino_uuid> ids, rhino_selection_scope selection, std::span<const rhino_look_effect> effects) {
            Object_display_attributes look{.scope = {.objects = object_ids(ids), .geometry = spec.scope.geometry, .selection = selection}};
            return each(effects, std::bind_front(&Object_display_attributes::append, &look)).transform([&look] { return std::move(look); });
        },
        values::elements_of(spec.scope.objects, spec.scope.count),
        values::enumerator_of(spec.scope.selection),
        values::elements_of(spec.effects, spec.effect_count));
}

auto clipping_of(const rhino_plane& spec) -> std::expected<ON_ClippingPlaneInfo, values::Rhino_error> {
    return values::plane_of(spec).and_then([](const ON_Plane& plane) {
        ON_ClippingPlaneInfo info;
        info.m_plane_equation = plane.plane_equation;
        info.m_bEnabled = true;
        return values::require(ON_CreateUuid(info.m_plane_id), values::Rhino_error::failed).transform([info] { return info; });
    });
}

auto conduit_settings_of(const rhino_conduit& spec) -> std::expected<Conduit_settings, values::Rhino_error> {
    return values::build_from(
        [&spec](std::vector<Object_display_attributes> looks,
            std::vector<ON_ClippingPlaneInfo> clipping,
            std::optional<ON_Interval> depth,
            std::optional<viewport::Side> side,
            std::optional<Lighting> lighting,
            ON::active_space space,
            rhino_conduit_flags flags) {
            return Conduit_settings{
                .looks = std::move(looks), .clipping = std::move(clipping), .depth = depth, .side = side, .lighting = std::move(lighting), .document = spec.document, .space = space, .flags = flags
            };
        },
        values::elements_of(spec.looks, spec.look_count).and_then([](auto rows) { return traverse(rows, object_display_attributes_of); }),
        values::elements_of(spec.clipping, spec.clipping_count).and_then([](auto rows) { return traverse(rows, clipping_of); }),
        values::decode_optional(borrowed(spec.depth),
            [](const rhino_interval& packed) {
                const auto depth = std::bit_cast<ON_Interval>(packed);
                return values::require(depth.IsValid() && depth.IsIncreasing(), values::Rhino_error::out_of_range).transform([depth] { return depth; });
            }),
        values::decode_optional(borrowed(spec.side), &viewport::Side::of),
        lighting_of(spec),
        space_of(spec.space),
        values::flag_set_of(spec.flags));
}

}

auto add_conduit(Scene& display, rhino_handle list, const rhino_conduit& spec) -> std::expected<rhino_handle, values::Rhino_error> {
    const auto lookup = list == rhino_handle{} ? values::all() : values::all(display.lists.find(list));
    const auto document = spec.document == CRhinoDoc::NullRuntimeSerialNumber ? values::all() : values::all(values::document_of(spec.document));
    auto views = values::all(lookup, document).and_then([&] { return values::elements_of(spec.viewports, spec.viewport_count); }).and_then([&](auto ids) {
        return traverse(ids, std::bind_front(viewport::resolve_viewport, spec.document));
    });
    return values::build_from(
        [&](const auto& viewports, Conduit_settings ready) {
            const bool bindable = !ready.has(rhino_conduit_flags_exclusive) || (!viewports.empty() && !ready.has(rhino_conduit_flags_live_only));
            return values::require(bindable, values::Rhino_error::invalid).and_then([&] {
                return add_host(display, [&](rhino_handle host) { return std::make_unique<Conduit>(display.weak_from_this(), host, list, std::move(ready), viewports); });
            });
        },
        std::move(views),
        conduit_settings_of(spec));
}

auto enable_conduit(Scene& state) -> std::expected<void, values::Rhino_error> {
    const auto enabled = [&] { return values::require(state.conduit->IsEnabled(), values::Rhino_error::declined); };
    const auto install = [&] {
        state.conduit = std::make_unique<Session_conduit>(state);
        auto rollback = boost::scope::make_scope_exit([&state] noexcept { state.conduit.reset(); });
        state.conduit->Enable();
        return enabled().transform([&] { rollback.set_active(false); });
    };
    return state.conduit ? enabled() : install();
}

}
