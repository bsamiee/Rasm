#include "rhino/widgets/hosts/scenes.hxx"

#include <RhinoSdkUiDockbarTab.h>
#include <ankerl/unordered_dense.h>
#include <boost/scope/scope_exit.hpp>
#include <magic_enum/magic_enum.hpp>
#include <magic_enum/magic_enum_flags.hpp>
#include <os/log.h>

#include <algorithm>
#include <bit>
#include <cmath>
#include <concepts>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <functional>
#include <list>
#include <memory>
#include <optional>
#include <ranges>
#include <span>
#include <tuple>
#include <utility>
#include <variant>
#include <vector>

#include "data/outcomes/borrowed.hxx"
#include "data/outcomes/overloaded.hxx"
#include "data/outcomes/requirements.hxx"
#include "data/outcomes/traversal.hxx"
#include "grips.hxx"
#include "overlay.hxx"
#include "rhino/arguments.hxx"
#include "rhino/boundary.hxx"
#include "rhino/enumerations.hxx"
#include "rhino/errors.h"
#include "rhino/errors.hxx"
#include "rhino/geometry.h"
#include "rhino/geometry.hxx"
#include "rhino/identities.h"
#include "rhino/identities.hxx"
#include "rhino/pixels.hxx"
#include "rhino/registrations.hxx"
#include "rhino/threads.hxx"
#include "rhino/viewport/displays.hxx"
#include "rhino/widgets/drawing/styles.hxx"
#include "rhino/widgets/drawing/views.hxx"
#include "rhino/widgets/lists/display_lists.h"
#include "rhino/widgets/lists/display_lists.hxx"
#include "rhino/widgets/lists/evaluations.hxx"
#include "rhino/widgets/lists/rows.hxx"
#include "rhino/widgets/primitives/shapes.hxx"
#include "scenes.h"
#include "scenes.hxx"
#include "widgets.hxx"

using data::outcomes::all;
using data::outcomes::borrowed;
using data::outcomes::build_from;
using data::outcomes::decode_optional;
using data::outcomes::each;
using data::outcomes::One_of;
using data::outcomes::Overloaded;
using data::outcomes::present;
using data::outcomes::require;
using data::outcomes::traverse;

namespace rhino::widgets {

// --- [VALUES] --------------------------------------------------------------------------

namespace {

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

template <typename... Styles>
struct Display_attributes {
    std::vector<std::variant<Styles...>> attributes{};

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

    static auto apply(CDisplayPipelineAttributes& attrs, double pixel_scale, std::ranges::input_range auto looks) -> void {
        std::tuple<std::optional<const Styles&>...> last;
        std::ranges::for_each(looks | std::views::transform(&Display_attributes::attributes) | std::views::join,
            [&last](const auto& stated) { stated.visit([&last]<typename Style>(const Style& style) { std::get<std::optional<const Style&>>(last).emplace(style); }); });
        const Overloaded paint{
            [&](const Transparency& transparency) { attrs.SetDitherTransparencyEffect(transparency.amount); },
            [&](const Tint& tint) { attrs.m_ObjectColor = tint.color.WindowsRGB(); },
            [&](const Fade& fade) { attrs.SetColorFadeEffect(fade.color, fade.amount); },
            [&](const rhino_diagonal_hatch& hatch) { attrs.SetDiagonalHatchEffect(hatch.strength, static_cast<float>(static_cast<double>(hatch.width) * pixel_scale)); },
            [&](const Edge& edge) { attrs.m_nTEColor = edge.color.WindowsRGB(); },
            [&](const Outline& outline) { attrs.m_nTSiColor = outline.color.WindowsRGB(); },
            [&](const rhino_wireframe& wireframe) {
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
        };
        (std::ranges::for_each(std::get<std::optional<const Styles&>>(last), paint), ...);
    }
};

struct Pose {
    std::optional<ON_Xform> motion{};
    bool visible{true};

    auto then(const Pose& next) const -> Pose { return {.motion = motion && next.motion ? *next.motion * *motion : next.motion ? next.motion : motion, .visible = visible && next.visible}; }
};

struct Drawn_object {
    std::reference_wrapper<const CRhinoObject> object;
    std::reference_wrapper<const CRhinoObject> holder;

    static auto of(const CRhinoDisplayPipeline& pipeline, const CRhinoObject& object [[clang::lifetimebound]]) -> Drawn_object {
        const auto* const outermost = object.IsInstanceDefinitionGeometry() ? pipeline.ActiveTopLevelObject() : nullptr;
        return {.object = object, .holder = outermost != nullptr ? *outermost : object};
    }

    auto nested() const -> bool { return &object.get() != &holder.get(); }
};

struct Scope {
    ON_UuidList objects;
    unsigned int geometry;
    rhino_selection_scope selection;

    auto includes(const Drawn_object& drawn) const -> bool {
        const auto selected = [this](const CRhinoObject& held) { return held.IsSelected(selection != rhino_selection_scope_selected) != 0; };
        return (geometry & (std::to_underlying(drawn.object.get().ObjectType()) | std::to_underlying(drawn.holder.get().ObjectType()))) != 0U
               && (selection == rhino_selection_scope_any || (selection != rhino_selection_scope_unselected) == (selected(drawn.object) || selected(drawn.holder)))
               && (objects.Count() == 0 || objects.FindUuid(drawn.object.get().ModelObjectId()) || objects.FindUuid(drawn.holder.get().ModelObjectId()));
    }
};

auto append_members(const CRhinoObject& object, ON_SimpleArray<ON_UUID>& ids) -> void {
    viewport::for_each_member(object, [&ids](const CRhinoObject& held) {
        ids.Append(held.ModelObjectId());
        append_members(held, ids);
    });
}

struct Division {
    viewport::Object_clipping object;
    viewport::Clipping clipping;

    auto draws(const CRhinoDisplayPipeline& pipeline, const CRhinoObject& member) const -> bool {
        const auto drawn = [&] {
            ON_SimpleArray<const CRhinoObject*> holders;
            const auto _ = pipeline.ActiveObjectNestingLevel(&holders);
            auto nested = holders | std::views::drop(1) | std::views::transform([](const CRhinoObject* held) static { return borrowed(held); }) | std::views::join;
            const auto inner = [](const viewport::Object_clipping& held, const CRhinoObject& holder) static { return held.within(holder); };
            const auto cutting = std::ranges::fold_left(nested, object, inner).within(member).clipping;
            return cutting.holds(clipping) && (CRhinoInstanceObject::Cast(&member) != nullptr || clipping.holds(cutting));
        };
        return object.sparing.empty() || drawn();
    }
};

struct Object_display_attributes : Display_attributes<CDisplayPipelineMaterial, Transparency, rhino_wireframe, Tint, Fade, rhino_diagonal_hatch, Edge, Outline> {
    Scope scope;
    Pose pose{};

    auto append(const rhino_display_attribute& spec) -> std::expected<void, values::Rhino_error>;

    auto restyles() const -> bool { return !attributes.empty(); }

    auto places() const -> bool { return pose.motion || !pose.visible; }

    auto channels() const -> UINT {
        return (restyles() ? CSupportChannels::SC_OBJECTDISPLAYATTRS : 0U) | (places() ? CSupportChannels::SC_OBJECTCULLING : 0U) | (pose.motion ? CSupportChannels::SC_CALCBOUNDINGBOX : 0U);
    }
};

auto fraction(float value) -> std::expected<float, values::Rhino_error> {
    return require(value >= 0.0F && value <= 1.0F, values::Rhino_error::out_of_range).transform([value] { return value; });
}

auto Object_display_attributes::append(const rhino_display_attribute& spec) -> std::expected<void, values::Rhino_error> {
    const auto& data = spec.data;
    const auto style = [this](auto value) -> std::expected<void, values::Rhino_error> {
        attributes.emplace_back(std::move(value));
        return {};
    };
    return values::visit_enumerator(spec.kind,
        Overloaded{
            [&](magic_enum::enum_constant<rhino_display_attribute_kind_tinted>) { return style(Tint{.color = values::color_of(data.color)}); },
            [&](magic_enum::enum_constant<rhino_display_attribute_kind_color_fade>) {
                return fraction(data.fade.amount).and_then([&](float amount) { return style(Fade{.color = values::color_of(data.fade.toward), .amount = amount}); });
            },
            [&](magic_enum::enum_constant<rhino_display_attribute_kind_dither_transparency>) {
                return fraction(data.dither).and_then([&](float amount) { return style(Transparency{.amount = amount}); });
            },
            [&](magic_enum::enum_constant<rhino_display_attribute_kind_diagonal_hatch>) {
                return all(fraction(data.hatch.strength), values::positive(static_cast<double>(data.hatch.width))).and_then([&] { return style(data.hatch); });
            },
            [&](magic_enum::enum_constant<rhino_display_attribute_kind_edged>) { return style(Edge{.color = values::color_of(data.color)}); },
            [&](magic_enum::enum_constant<rhino_display_attribute_kind_outlined>) { return style(Outline{.color = values::color_of(data.color)}); },
            [&](magic_enum::enum_constant<rhino_display_attribute_kind_placed>) {
                return values::check(std::bit_cast<ON_Xform>(data.pose)).transform([this](const ON_Xform& motion) { pose = pose.then({.motion = motion}); });
            },
            [this](magic_enum::enum_constant<rhino_display_attribute_kind_hidden>) -> std::expected<void, values::Rhino_error> {
                pose.visible = false;
                return {};
            },
            [&](magic_enum::enum_constant<rhino_display_attribute_kind_wireframe>) {
                const auto& wire = data.wireframe;
                return all(fraction(wire.face_opacity),
                    require(wire.width > 0, values::Rhino_error::out_of_range),
                    require(!wire.override_lines || wire.lines == rhino_wireframe_lines_none || magic_enum::enum_flags_contains(wire.lines), values::Rhino_error::invalid))
                    .and_then([&] { return style(wire); });
            },
            [&](magic_enum::enum_constant<rhino_display_attribute_kind_shaded>) {
                return present(data.material, values::Rhino_error::invalid).and_then([&](const ON_Material& material) { return style(CDisplayPipelineMaterial{material}); });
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

    auto moves() const -> bool {
        return std::ranges::any_of(looks, [](const Object_display_attributes& look) static { return look.pose.motion.has_value(); });
    }
};

auto channels_of(const Conduit_settings& spec, bool draws) -> UINT {
    const UINT modes = (spec.lighting ? CSupportChannels::SC_SETUPLIGHTING : 0U) | (spec.depth || !spec.clipping.empty() ? CSupportChannels::SC_CALCCLIPPINGPLANES : 0U);
    const bool exclusive = draws && spec.has(rhino_conduit_flags_exclusive);
    const bool extends = spec.has(rhino_conduit_flags_extents) && (exclusive || spec.moves());
    const UINT bounds = (exclusive ? CSupportChannels::SC_CALCBOUNDINGBOX : 0U) | (extends ? CSupportChannels::SC_VIEWEXTENTS : 0U);
    const UINT halves = spec.side && !spec.looks.empty() ? CSupportChannels::SC_DRAWOBJECT | CSupportChannels::SC_POSTOBJECTDRAW | CSupportChannels::SC_POSTDRAWOBJECTS : 0U;
    return std::ranges::fold_left(spec.looks | std::views::transform(&Object_display_attributes::channels), (draws ? draw_channels : 0U) | modes | bounds | halves, std::bit_or{});
}

constexpr auto invalidate = [](const CRhinoViewport& port) static { std::ranges::for_each(borrowed(port.DisplayPipeline()), &CRhinoDisplayPipeline::ForceFrameBufferUpdate); };

class Conduit final : public CRhinoDisplayConduit, public Host {
public:
    Conduit(std::weak_ptr<Scene> state, rhino_handle host, std::vector<rhino_handle> lists, Conduit_settings spec, std::span<const std::reference_wrapper<const CRhinoViewport>> viewports)
        : CRhinoDisplayConduit{channels_of(spec, !lists.empty())}, Host{std::move(lists)}, state_{std::move(state)}, host_{host}, settings_{std::move(spec)} {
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

    auto acts_alone() const noexcept -> bool override { return !settings_.looks.empty() || settings_.lighting || settings_.depth || !settings_.clipping.empty(); }

    auto extends(const CRhinoViewport& viewport) const -> bool override { return settings_.has(rhino_conduit_flags_extents) && shows(viewport); }

    auto excludes(const CRhinoViewport& viewport) const -> bool override { return settings_.has(rhino_conduit_flags_exclusive) && shows(viewport); }

    auto participates(const CRhinoDisplayPipeline& pipeline) const -> bool override {
        return !settings_.has(rhino_conduit_flags_live_only) || pipeline.SelectionMap() || !viewport::output_pass(pipeline);
    }

    auto ExecConduit(CRhinoDisplayPipeline& pipeline, UINT channel, bool&) -> bool override {
        const values::Protected_region region;
        const auto deliver = [&](auto work) {
            const auto state = lock_scene(state_);
            const auto port = viewport::active_viewport_of(pipeline).or_else([&] { return borrowed(static_cast<const CRhinoViewport*>(Viewport())); });
            const auto held = state ? state->hosts.copy(host_).value_or(nullptr) : nullptr;
            const auto viewless = [&] {
                const auto* const document = pipeline.GeometrySource();
                const bool same = settings_.document == CRhinoDoc::NullRuntimeSerialNumber || (document != nullptr && document->RuntimeSerialNumber() == settings_.document);
                return viewport::output_pass(pipeline) && same && settings_.space == ON::active_space::no_space && (ConstantBinding() || IsBound(pipeline, true) || IsBound(pipeline.VP(), true));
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

    auto split(const viewport::Side& side) -> std::expected<void, values::Rhino_error> override {
        return require(settings_.side.has_value(), values::Rhino_error::mismatched).transform([&] {
            settings_.side = side;
            invalidate_ports();
        });
    }

private:
    std::weak_ptr<Scene> state_;
    rhino_handle host_;
    Conduit_settings settings_;
    ON_UUID withheld_{ON_CreateId()};
    ankerl::unordered_dense::set<unsigned int> held_back_;
    std::optional<viewport::Clipping> prior_;
    std::optional<const Division&> division_;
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
                listed.Append(scope.objects.Count(), scope.objects.Array());
                const auto stated = values::elements_of(scope.objects.Array(), static_cast<std::size_t>(scope.objects.Count())).value_or(std::span<const ON_UUID>{});
                std::ranges::for_each(stated | std::views::transform(held) | std::views::join, [&listed](const CRhinoObject& object) { append_members(object, listed); });
                return listed;
            });
        });
        const auto geometry = std::ranges::fold_left(scopes | std::views::transform(&Scope::geometry), 0U, std::bit_or{});
        const bool divides = settings_.side && (geometry & std::to_underlying(ON::instance_reference)) != 0U;
        SetGeometryFilter(divides ? std::to_underlying(ON::any_object) : geometry);
        SetSelectedFilter(!divides && !scopes.empty() && std::ranges::all_of(scopes, selects), std::ranges::contains(scopes, rhino_selection_scope_selected_including_subobjects, &Scope::selection));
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
        const auto restyled = borrowed(drawing_looks_ || !splits(pipeline) ? m_pDisplayAttrs : nullptr);
        std::ranges::for_each(restyled,
            [&](CDisplayPipelineAttributes& display) { Object_display_attributes::apply(display, viewport::pixel_scale_of(pipeline), looks_at(drawn, &Object_display_attributes::restyles)); });
    }

    auto withhold(CRhinoDisplayPipeline& pipeline, CChannelAttributes& attrs, const Drawn_object& drawn) -> void {
        const auto scene = lock_scene(state_);
        attrs.m_bDrawObject = attrs.m_bDrawObject && (!division_ || !drawn.nested() || division_->draws(pipeline, drawn.object));
        const bool whole = scene == nullptr || scene->drawing_looks || !attrs.m_bDrawObject || drawn.nested() || pipeline.DrawingHighlightedObjects() || pipeline.InQuickDrawSurface()
                           || pipeline.GeneratingSelectionMap();
        const auto divided = !whole && splits(pipeline) && looks_on(drawn) ? kept(pipeline) : std::nullopt;
        std::ranges::for_each(divided, [&](const ON_PlaneEquation& half) {
            const auto clipping = viewport::Clipping::of(pipeline);
            const auto hold_back = [&] {
                attrs.m_bDrawObject = false;
                held_back_.insert(drawn.object.get().RuntimeSerialNumber());
            };
            const auto cut = [&] {
                const auto box = [&] { return box_of(drawn.object, placed(pipeline, attrs.m_nObjectIndex, std::nullopt)); };
                prior_ = clipping;
                (scene->drawing_divisions ? clipping : clipping.reaching(pipeline, box())).with(withheld_, half).apply(pipeline);
            };
            const auto undivided = [&] {
                return std::ranges::all_of(
                    viewport::Object_clipping::of(clipping, drawn.object).divisions(drawn.object), [&clipping](const viewport::Clipping& held) { return held.same_planes(clipping); });
            };
            scene->drawing_divisions || undivided() ? cut() : hold_back();
        });
    }

    auto rejoin(CRhinoDisplayPipeline& pipeline, CChannelAttributes&, const Drawn_object& drawn) -> void {
        const bool withheld = !drawn.nested() && std::ranges::contains(viewport::Clipping::of(pipeline).planes, withheld_, &ON_ClippingPlaneInfo::m_plane_id);
        const auto prior = withheld ? std::exchange(prior_, std::nullopt) : std::nullopt;
        std::ranges::for_each(prior, [&pipeline](const viewport::Clipping& held) { held.apply(pipeline); });
    }

    static auto placed(const CRhinoDisplayPipeline& pipeline, int index, const std::optional<ON_Xform>& motion) -> std::optional<ON_Xform> {
        const auto installed = borrowed(pipeline.GetObjectTransform(index)).transform([](const ON_Xform& held) static { return held; });
        return motion ? motion.transform([&installed](const ON_Xform& moved) { return moved * installed.value_or(ON_Xform::IdentityTransformation); }) : installed;
    }

    static auto box_of(const CRhinoObject& object, const std::optional<ON_Xform>& place) -> ON_BoundingBox {
        ON_BoundingBox box = object.BoundingBox();
        std::ranges::for_each(place, [&box](const ON_Xform& motion) { box.Transform(motion); });
        return box;
    }

    auto draw_looks(CRhinoDisplayPipeline& pipeline) -> void {
        struct Split_object {
            std::reference_wrapper<const CRhinoObject> object;
            std::optional<ON_Xform> plain;
            std::optional<ON_Xform> looked;
            Division division;
            viewport::Clipping clipping;
            bool held_back;
            bool visible;
        };

        const auto held_back = std::exchange(held_back_, {});
        const auto scene = lock_scene(state_);
        const auto divided = scene != nullptr && splits(pipeline) ? kept(pipeline) : std::nullopt;
        std::ranges::for_each(divided, [&](const ON_PlaneEquation& half) {
            const auto clipping = viewport::Clipping::of(pipeline);
            const auto split = [&](const CRhinoObject& object, int index) {
                const Drawn_object drawn{.object = object, .holder = object};
                const Pose pose = pose_of(drawn);
                const bool held = held_back.contains(object.RuntimeSerialNumber());
                const auto rows = [&] {
                    const auto cutting = viewport::Object_clipping::of(clipping, object);
                    const auto plain = placed(pipeline, index, std::nullopt);
                    const auto looked = placed(pipeline, index, pose.motion);
                    ON_BoundingBox box = box_of(object, plain);
                    box.Union(box_of(object, looked));
                    const auto row = [&](const viewport::Clipping& division) {
                        return Split_object{
                            .object = object,
                            .plain = plain,
                            .looked = looked,
                            .division = {.object = cutting, .clipping = division},
                            .clipping = division.reaching(pipeline, box),
                            .held_back = held,
                            .visible = pose.visible
                        };
                    };
                    return cutting.divisions(object) | std::views::transform(row) | std::ranges::to<std::vector>();
                };
                return looks_on(drawn) && (held || pose.visible) ? rows() : std::vector<Split_object>{};
            };
            const auto split_at = [&](int index) {
                return borrowed(pipeline.GetObject(index)).transform([&](const CRhinoObject& object) { return split(object, index); }).value_or(std::vector<Split_object>{});
            };
            const auto draw_at = [&](const Split_object& row, const std::optional<ON_Xform>& place) {
                division_.emplace(row.division);
                const boost::scope::scope_exit ended{[this] noexcept { division_.reset(); }};
                pipeline.DrawObject(&row.object.get(), place ? &*place : nullptr);
            };
            const auto draw_halves = [&](const auto& rows) {
                const auto mark = [this, &scene](bool drawing) noexcept {
                    drawing_looks_ = drawing;
                    scene->drawing_looks = drawing;
                };
                const boost::scope::scope_exit ended{[&] noexcept {
                    mark(false);
                    scene->drawing_divisions = false;
                }};
                scene->drawing_divisions = true;
                std::ranges::for_each(rows | std::views::filter(&Split_object::held_back), [&draw_at](const Split_object& row) { draw_at(row, row.plain); });
                mark(true);
                viewport::clip_to(pipeline, half, [&] { std::ranges::for_each(rows | std::views::filter(&Split_object::visible), [&draw_at](const Split_object& row) { draw_at(row, row.looked); }); });
            };
            const auto alike = [](const Split_object& before, const Split_object& after) static { return before.clipping.same_planes(after.clipping); };
            const auto rows = std::views::indices(pipeline.GetObjectCount()) | std::views::transform(split_at) | std::views::join | std::ranges::to<std::vector>();
            std::ranges::for_each(rows | std::views::chunk_by(alike), [&](const auto& group) { viewport::draw_clipped(pipeline, group.front().clipping, [&] { draw_halves(group); }); });
        });
    }

    auto place(CRhinoDisplayPipeline& pipeline, CChannelAttributes& attrs, const Drawn_object& drawn) -> void {
        const Pose pose = splits(pipeline) ? Pose{} : pose_of(drawn);
        attrs.m_bDrawObject = attrs.m_bDrawObject && pose.visible;
        const auto placed = [&](const ON_Xform& motion) -> std::optional<const ON_Xform&> { return borrowed(attrs.m_bDrawObject && motion.IsValid() && !motion.IsIdentity() ? &motion : nullptr); };
        std::ranges::for_each(pose.motion.and_then(placed), [&](const ON_Xform& motion) { return pipeline.MultiplyObjectTransform(attrs.m_nObjectIndex, motion, -1); });
    }

    // --- [FRAMES]

    auto for_each_of(std::span<const rhino_handle> shown, std::invocable<const List_access&> auto work) const -> void {
        std::ranges::for_each(shown, [&](rhino_handle list) { std::ranges::for_each(access_of(state_, list), work); });
    }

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
        const auto drawn = [&] { for_each_of(lists(), [&](const List_access& shown) { shown.draw(pipeline, {.depth = Depth}, now); }); };
        const auto half = kept(pipeline);
        half ? viewport::clip_to(pipeline, *half, drawn) : drawn();
    }

    auto bound(CRhinoDisplayPipeline& pipeline, std::optional<const CRhinoViewport&> viewport, CChannelAttributes& attrs, Clock::time_point now) -> void {
        include_bounds(pipeline, viewport, attrs);
        for_each_of(settings_.has(rhino_conduit_flags_exclusive) ? lists() : std::span<const rhino_handle>{},
            [&](const List_access& shown) { attrs.m_BoundingBox.Union(bounds_of(*shown.list, pipeline, now)); });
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
                const auto place = pose.visible && pose.motion ? placed(pipeline, index, split ? pose.motion : std::nullopt) : std::nullopt;
                return place.and_then([&](const ON_Xform& motion) {
                    auto box = object.BoundingBox(viewport ? &*viewport : nullptr);
                    return box.IsValid() && box.Transform(motion) ? std::optional{box} : std::nullopt;
                });
            });
        };
        std::ranges::for_each(std::views::indices(settings_.moves() ? pipeline.GetObjectCount() : 0) | std::views::transform(moved) | std::views::join,
            [&attrs](const ON_BoundingBox& box) { attrs.m_BoundingBox.Union(box); });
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
            const auto shown = visible(*host) ? host->lists() : std::span<const rhino_handle>{};
            std::ranges::for_each(shown, [&](rhino_handle handle) {
                const auto list = state.lists.copy(handle).value_or(nullptr);
                const auto unseen = borrowed(list && visited.emplace(list.get()).second ? list.get() : nullptr);
                std::ranges::for_each(unseen, work);
            });
        });
    }

    auto bound(Scene& state, CRhinoDisplayPipeline& pipeline, UINT channel, Clock::time_point now) -> void {
        std::ranges::for_each(borrowed(m_pChannelAttrs), [&](CChannelAttributes& attrs) {
            const auto port = viewport::active_viewport_of(pipeline).or_else([&] { return borrowed(static_cast<const CRhinoViewport*>(Viewport())); });
            const auto shows = channel == CSupportChannels::SC_VIEWEXTENTS ? &Host::extends : &Host::shows;
            const bool exclusive = port && std::ranges::any_of(state.hosts.entries() | std::views::values, [&](const auto& host) { return host->excludes(*port); });
            const auto showing = [&](const Host& host) {
                return port ? host.participates(pipeline) && (!exclusive || host.excludes(*port)) && std::invoke(shows, host, *port) : viewport::output_pass(pipeline) && host.outputs(pipeline);
            };
            for_lists(state, showing, [&](List& list) { attrs.m_BoundingBox.Union(bounds_of(list, pipeline, now)); });
        });
    }

    static auto print(Scene& owner, CRhinoDisplayPipeline& pipeline, Clock::time_point now) -> void {
        const auto captured = borrowed(viewport::output_pass(pipeline) ? &owner : nullptr);
        std::ranges::for_each(
            captured, [&](Scene& state) { for_lists(state, [&](const Host& host) { return host.outputs(pipeline); }, [&](List& list) { return draw(list, state, pipeline, {}, now); }); });
    }

    std::weak_ptr<Scene> state_;
};

class Host_idle final : public CRhinoIsIdle {
public:
    explicit Host_idle(const ON_UUID& product)
        : CRhinoIsIdle{product, true, true} {
        Enable(false);
        Register();
    }

    auto add(std::function<bool(Clock::time_point)> work) -> void {
        pending_.push_back(std::move(work));
        Enable(true);
    }

    auto Notify(const CParameters&) -> void override {
        const auto now = Clock::now();
        values::contain([this, now] {
            const values::Protected_region region;
            auto ready = std::exchange(pending_, {});
            ready.remove_if([now](const auto& work) { return values::contain(true, [&] { return work(now); }); });
            pending_.splice(pending_.begin(), ready);
            Enable(!pending_.empty());
        });
    }

private:
    std::list<std::function<bool(Clock::time_point)>> pending_;
};

}

// --- [OPERATIONS] ----------------------------------------------------------------------

auto host_handles(const Scene& state, rhino_handle list) -> std::vector<rhino_handle> { return hosts_of(state, list) | std::views::keys | std::ranges::to<std::vector>(); }

// --- [REDRAWS]

namespace {

auto redraw_views(const auto& request) -> void {
    CRhinoViewIterator views{CRhinoDoc::NullRuntimeSerialNumber};
    while (auto* const view = views.Next()) {
        std::ranges::for_each(request(*view), [view](unsigned int mode) { view->Redraw(mode); });
    }
}

auto view_hint(const CRhinoView& view, const auto& request) -> std::optional<unsigned int> {
    const auto main = request(view.Viewport());
    return borrowed(CRhinoPageView::FromRuntimeSerialNumber(view.RuntimeSerialNumber()))
        .and_then([&](const CRhinoPageView& page) {
            ON_SimpleArray<CRhinoDetailViewObject*> details;
            page.GetDetailViewObjects(details);
            return std::ranges::fold_left_first(
                details | std::views::transform([&](const CRhinoDetailViewObject* detail) { return request(detail->Viewport()); }) | std::views::join, std::ranges::min);
        })
        .transform([main](unsigned int detail) { return std::min(detail, main.value_or(detail)); })
        .or_else([main] { return main; });
}

auto drawn_on(const Evaluation& held, const CRhinoViewport& port) -> bool {
    return !held.complete && held.viewport == port.RuntimeSerialNumber() && held.view.id == port.ViewportId() && held.view.document == port.DocumentRuntimeSerialNumber()
           && std::ranges::any_of(held.placements, &Placement::visible);
}

}

auto redraw_hint(const Scene& state, const List& list, const CRhinoViewport& view) -> std::optional<unsigned int> {
    const auto shows = [&view](const auto& host) { return host->shows(view); };
    const auto overlaid = [](const auto& host) static { return host->overlaid(); };
    const auto drawn = std::bind_back(drawn_on, std::cref(view));
    const bool departing = std::ranges::any_of(list.departures | std::views::transform(&Departure::evaluations) | std::views::join, drawn)
                           || std::ranges::any_of(list.evaluations | std::views::filter([](const Evaluation& held) static { return !held.frame; }), drawn);
    const auto targeted = [&](const rhino_part& part) { return belongs_to(part, view.ViewportId()); };
    const bool authored = !magic_enum::enum_flags_test(list.rows->presence, rhino_presence_flags_hidden) && std::ranges::any_of(list.rows->parts, targeted);
    const auto reads_depth = [&](const rhino_part& part) {
        return targeted(part)
               && std::ranges::any_of(themes_of(*list.rows, part.style), [](const rhino_style& style) static { return (style.flags & (rhino_style_flags_visible | rhino_style_flags_xray)) != 0U; });
    };
    const auto attached = [&] {
        return std::ranges::fold_left_first(hosts_of(state, list.handle) | std::views::values | std::views::filter(shows) | std::views::transform(overlaid), std::logical_and{})
            .transform([&](bool overlays) { return overlays && !std::ranges::any_of(list.rows->parts, reads_depth) ? CRhinoView::refresh_display_hint : CRhinoView::regenerate_display_hint; });
    };
    return departing ? std::optional<unsigned int>{CRhinoView::regenerate_display_hint} : authored ? attached() : std::nullopt;
}

auto redraw(const List& list) -> void {
    const auto state = list.state.lock();
    const bool hosted = state && !host_handles(*state, list.handle).empty();
    const auto hint_of = [&](const CRhinoViewport& port) -> std::optional<unsigned int> {
        const auto drawn = std::bind_back(drawn_on, std::cref(port));
        const auto former = [&] {
            return std::ranges::any_of(list.evaluations, drawn) || std::ranges::any_of(list.departures | std::views::transform(&Departure::evaluations) | std::views::join, drawn);
        };
        return hosted ? redraw_hint(*state, list, port) : former() ? std::optional<unsigned int>{CRhinoView::regenerate_display_hint} : std::nullopt;
    };
    redraw_views([&](const CRhinoView& view) { return view_hint(view, hint_of); });
}

auto redraw(const Host& host) -> void {
    const unsigned int hint = host.overlaid() ? CRhinoView::refresh_display_hint : CRhinoView::regenerate_display_hint;
    const auto shown = [&](const CRhinoViewport& viewport) { return host.attached(viewport) ? std::optional{hint} : std::nullopt; };
    redraw_views([&](const CRhinoView& view) { return view_hint(view, shown); });
}

// --- [LIFETIME]

Host::~Host() = default;

Scene::Scene(std::shared_ptr<viewport::Displays> viewport_state, std::uint32_t list_serial, std::uint32_t host_serial)
    : viewport{std::move(viewport_state)}, lists{list_serial}, hosts{host_serial} {}

auto Scene::open() const noexcept -> bool { return !viewport->closing.stop_requested(); }

// --- [CONDUITS]

namespace {

auto lighting_of(const rhino_conduit& conduit) -> std::expected<std::optional<Lighting>, values::Rhino_error> {
    return decode_optional(borrowed(conduit.lights), [&conduit](const auto&) {
        return build_from(
            [](const std::vector<std::reference_wrapper<const ON_Light>>& decoded, ELightingScheme scheme) {
                ON_ObjectArray<ON_Light> held{decoded.size()};
                std::ranges::for_each(decoded, [&held](const ON_Light& light) { held.Append(light); });
                return Lighting{.lights = std::move(held), .scheme = scheme};
            },
            values::elements_of(conduit.lights, conduit.light_count).and_then(values::light_list_of),
            values::enumerator_of(static_cast<ELightingScheme>(conduit.lighting)));
    });
}

auto space_of(rhino_active_space active_space) -> std::expected<ON::active_space, values::Rhino_error> {
    const ON::active_space space = ON::ActiveSpace(active_space);
    return std::cmp_equal(std::to_underlying(space), active_space) ? std::expected<ON::active_space, values::Rhino_error>{space} : std::unexpected{values::Rhino_error::invalid};
}

auto object_display_attributes_of(const rhino_object_display_attributes& spec) -> std::expected<Object_display_attributes, values::Rhino_error> {
    return build_from(
        [&spec](std::span<const rhino_uuid> ids, rhino_selection_scope selection, std::span<const rhino_display_attribute> attributes) {
            Object_display_attributes look{.scope = {.objects = object_ids(ids), .geometry = spec.scope.geometry, .selection = selection}};
            return each(attributes, std::bind_front(&Object_display_attributes::append, &look)).transform([&look] { return std::move(look); });
        },
        values::elements_of(spec.scope.objects, spec.scope.count),
        values::enumerator_of(spec.scope.selection),
        values::elements_of(spec.attributes, spec.attribute_count));
}

auto clipping_of(const rhino_plane& spec) -> std::expected<ON_ClippingPlaneInfo, values::Rhino_error> {
    return values::plane_of(spec).and_then([](const ON_Plane& plane) {
        ON_ClippingPlaneInfo info;
        info.m_plane_equation = plane.plane_equation;
        info.m_bEnabled = true;
        return require(ON_CreateUuid(info.m_plane_id), values::Rhino_error::failed).transform([info] { return info; });
    });
}

auto conduit_settings_of(const rhino_conduit& spec) -> std::expected<Conduit_settings, values::Rhino_error> {
    return build_from(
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
        values::elements_of(spec.objects, spec.object_count).and_then([](auto rows) { return traverse(rows, object_display_attributes_of); }),
        values::elements_of(spec.clipping, spec.clipping_count).and_then([](auto rows) { return traverse(rows, clipping_of); }),
        decode_optional(borrowed(spec.depth),
            [](const rhino_interval& packed) {
                const auto depth = std::bit_cast<ON_Interval>(packed);
                return require(depth.IsValid() && depth.IsIncreasing(), values::Rhino_error::out_of_range).transform([depth] { return depth; });
            }),
        decode_optional(borrowed(spec.side), &viewport::Side::of),
        lighting_of(spec),
        space_of(spec.space),
        values::flag_set_of(spec.flags));
}

auto add_conduit(Scene& display, std::span<const rhino_handle> lists, const rhino_conduit& spec) -> std::expected<rhino_handle, values::Rhino_error> {
    const auto lookup = each(lists, [&display](rhino_handle list) { return all(display.lists.find(list)); });
    const auto document = spec.document == CRhinoDoc::NullRuntimeSerialNumber ? all<values::Rhino_error>() : all(values::document_of(spec.document));
    auto views = all(lookup, document).and_then([&] { return values::elements_of(spec.viewports, spec.viewport_count); }).and_then([&](auto ids) {
        return traverse(ids, [&spec](const rhino_uuid& id) -> std::expected<std::reference_wrapper<const CRhinoViewport>, values::Rhino_error> { return viewport::viewport_in(spec.document, id); });
    });
    return build_from(
        [&](const auto& viewports, Conduit_settings ready) {
            const bool bindable = !ready.has(rhino_conduit_flags_exclusive) || (!viewports.empty() && !ready.has(rhino_conduit_flags_live_only));
            return require(bindable, values::Rhino_error::invalid).and_then([&] {
                return add_host(
                    display, [&](rhino_handle host) { return std::make_unique<Conduit>(display.weak_from_this(), host, std::vector{std::from_range, lists}, std::move(ready), viewports); });
            });
        },
        std::move(views),
        conduit_settings_of(spec));
}

auto enable_conduit(Scene& state) -> std::expected<void, values::Rhino_error> {
    const auto enabled = [&] { return require(state.conduit->IsEnabled(), values::Rhino_error::declined); };
    const auto install = [&] {
        state.conduit = std::make_unique<Session_conduit>(state);
        auto rollback = boost::scope::make_scope_exit([&state] noexcept { state.conduit.reset(); });
        state.conduit->Enable();
        return enabled().transform([&] { rollback.set_active(false); });
    };
    return state.conduit ? enabled() : install();
}

// --- [REGISTRATION]

auto decode(const Scene& state, const rhino_display_list& spec, std::optional<const Rows&> prior, std::optional<rhino_refused_row&> detail) -> std::expected<Rows, values::Rhino_error> {
    return validate_list_rows(state.viewport->drawings, spec, prior).and_then(prepare_list_parts).transform_error([detail](const Refusal& refusal) {
        std::ranges::for_each(detail, [&](rhino_refused_row& row) { row = {.status = values::status_of(refusal.error), .pool = refusal.pool, .row = refusal.row}; });
        return refusal.error;
    });
}

}

auto lock_scene(const std::weak_ptr<Scene>& display) -> std::shared_ptr<Scene> {
    auto state = display.lock();
    return state && state->open() ? std::move(state) : nullptr;
}

auto access_of(const std::weak_ptr<Scene>& display, rhino_handle list) -> std::optional<List_access> {
    const auto state = lock_scene(display);
    return borrowed(state.get()).and_then([&state, list](const Scene& held) {
        return held.lists.find(list).transform([&state](const std::shared_ptr<List>& found) { return std::optional{List_access{.state = state, .list = found}}; }).value_or(std::nullopt);
    });
}

auto add_list(Scene& state, const rhino_display_list& spec, rhino_display_callbacks callbacks, Clock::time_point now, std::optional<rhino_refused_row&> detail)
    -> std::expected<rhino_handle, values::Rhino_error> {
    return decode(state, spec, std::nullopt, detail).and_then([&state, callbacks, now](Rows rows) {
        const auto make = [&](rhino_handle added) {
            auto made = std::make_shared<List>(values::Registration{callbacks, state.viewport->closing}, state.weak_from_this(), added, std::make_shared<const Rows>());
            define(*made, std::move(rows), now);
            return made;
        };
        return enable_conduit(state).and_then([&] { return require(state.open(), values::Rhino_error::missing); }).and_then([&] { return state.lists.add(make); }).transform([&](rhino_handle added) {
            const auto list = *state.lists.copy(added);
            list->registration.adopt();
            notify_redefinition(*list, now);
            return added;
        });
    });
}

auto define_list(Scene& state, rhino_handle handle, const rhino_display_list& spec, Clock::time_point now, std::optional<rhino_refused_row&> detail) -> std::expected<void, values::Rhino_error> {
    return state.lists.copy(handle).and_then([&](const std::shared_ptr<List>& found) {
        const auto base = found->pending ? found->pending : found->rows;
        return decode(state, spec, *base, detail).transform([&](Rows rows) { define(*found, std::move(rows), now); });
    });
}

// --- [QUERIES]

auto read_bounds(Scene& state, rhino_handle handle, std::uint32_t document, rhino_uuid viewport, Clock::time_point now) -> std::expected<rhino_bounding_box, values::Rhino_error> {
    const auto in_model = [now](const std::shared_ptr<List>& list) { return std::bit_cast<rhino_bounding_box>(bounds_of(*list, std::nullopt, now)); };
    return ON_UuidIsNil(std::bit_cast<ON_UUID>(viewport)) ? state.lists.copy(handle).transform(in_model)
                                                          : build_from(
                                                                [&](const std::shared_ptr<List>& list, const CRhinoViewport& view) {
                                                                    const auto pipeline = screen_pipeline_of(view).and_then([&](const CRhinoDisplayPipeline& target) {
                                                                        const auto* const source = target.GeometrySource();
                                                                        return borrowed(source == nullptr || source->RuntimeSerialNumber() == view.DocumentRuntimeSerialNumber() ? &target : nullptr);
                                                                    });
                                                                    const bool visible = host_handles(state, handle).empty() || hosted(state, handle, view, &Host::shows);
                                                                    return present(visible ? pipeline : std::nullopt, values::Rhino_error::missing).and_then([&](const CRhinoDisplayPipeline& target) {
                                                                        const ON_BoundingBox box = bounds_of(*list, target, now);
                                                                        return require(box.IsValid(), values::Rhino_error::missing).transform([&] { return std::bit_cast<rhino_bounding_box>(box); });
                                                                    });
                                                                },
                                                                state.lists.copy(handle),
                                                                viewport::viewport_in(document, viewport));
}

auto read_presentation(const Scene& state, rhino_handle handle, std::uint32_t document, rhino_uuid viewport) -> std::expected<rhino_display_presentation, values::Rhino_error> {
    return build_from(
        [](const std::shared_ptr<List>& list, const CRhinoViewport& view) static { return presentation(*list, view); }, state.lists.copy(handle), viewport::viewport_in(document, viewport));
}

// --- [RELEASE]

auto release(Scene& state, rhino_handle handle) -> std::expected<void, values::Rhino_error> {
    const auto retire_and_redraw = [](const auto& retired) {
        values::Protected_region::retire(retired);
        values::contain([&] {
            const values::Protected_region region;
            redraw(*retired);
        });
    };
    const auto release_list = [&] {
        const values::Protected_region region;
        return state.lists.find(handle).and_then([&](const auto&) {
            const auto attached = host_handles(state, handle);
            return state.lists.take(handle).transform([&](const std::shared_ptr<List>& list) {
                list->registration.retire();
                list->pending.reset();
                const auto live = [&state](rhino_handle other) { return state.lists.find(other).has_value(); };
                const auto serves = [&live](const std::shared_ptr<Host>& host) { return host->acts_alone() || std::ranges::any_of(host->lists(), live); };
                const auto idle = [&](rhino_handle host) { return !state.hosts.copy(host).transform(serves).value_or(false); };
                std::ranges::for_each(attached | std::views::filter(idle), [&state](rhino_handle host) { return state.hosts.take(host).transform(values::Protected_region::retire); });
                retire_and_redraw(list);
            });
        });
    };
    return handle.pool == state.lists.serial() ? release_list() : state.hosts.take(handle).transform(retire_and_redraw);
}

auto List_access::draw(CRhinoDisplayPipeline& pipeline, const Selection& selection, Clock::time_point now) const -> void {
    const auto result = widgets::draw(*list, *state, pipeline, selection, now);
    const auto refused = [](values::Rhino_error reason) static { os_log_error(OS_LOG_DEFAULT, "display list draw refused: %u", static_cast<unsigned int>(reason)); };
    const auto refusal = result ? std::nullopt : std::optional{result.error()};
    std::ranges::for_each(refusal, refused);
}

auto draw_list(Scene& state, rhino_handle handle, CRhinoDisplayPipeline& target, Clock::time_point now) -> std::expected<void, values::Rhino_error> {
    return state.lists.copy(handle).and_then([&](const std::shared_ptr<List>& held_list) { return draw(*held_list, state, target, Selection{}, now); });
}

// --- [HOSTS]

State::State(const ON_UUID& product, const std::shared_ptr<viewport::Displays>& viewport, std::uint32_t first_pool)
    : widgets{std::make_shared<Widgets>(product)},
      grips{std::make_shared<Grips>(product, viewport->closing)},
      scene{std::make_shared<Scene>(viewport, first_pool, first_pool + 1U)},
      overlays{std::make_shared<Overlays>()},
      filters{std::make_unique<viewport::Pick_filters>(first_pool + 2U, viewport->closing)} {}

State::~State() = default;

auto State::release(rhino_handle handle) const -> std::expected<void, values::Rhino_error> {
    return widgets::release(*scene, handle).or_else([&](values::Rhino_error error) -> std::expected<void, values::Rhino_error> {
        return error == values::Rhino_error::mismatched ? filters->release(handle) : std::unexpected{error};
    });
}

auto when_idle(const ON_UUID& product, std::function<bool(Clock::time_point)> work) -> void {
    const auto enqueue = [product](std::function<bool(Clock::time_point)>& queued) {
        const auto slot = values::Process_slots<std::optional<Host_idle>>::slot_for(product);
        auto& idle = slot->has_value() ? **slot : slot->emplace(product);
        idle.add(std::move(queued));
    };
    values::on_main_thread() ? enqueue(work) : values::post(std::bind_front(enqueue, std::move(work)));
}

auto add(State& state, const rhino_host& host, Clock::time_point now) -> std::expected<rhino_handle, values::Rhino_error> {
    return values::elements_of(host.lists, host.list_count).and_then([&](std::span<const rhino_handle> lists) {
        const auto of_one = [lists](auto attach) { return require(lists.size() == 1U, values::Rhino_error::invalid).and_then([&] { return std::invoke(attach, lists.front()); }); };
        return values::visit_enumerator(host.kind,
            Overloaded{
                [&](magic_enum::enum_constant<rhino_host_kind_user_interface_object>) {
                    return of_one([&](rhino_handle list) { return add_ui_object(*state.scene, *state.overlays, list, host.data.user_interface_object, now); });
                },
                [&](One_of<magic_enum::enum_constant<rhino_host_kind_widget>, magic_enum::enum_constant<rhino_host_kind_phantom>> auto) {
                    return of_one([&](rhino_handle list) { return add_object(state, list, host); });
                },
                [&](magic_enum::enum_constant<rhino_host_kind_grips>) { return of_one([&](rhino_handle list) { return attach_grips(state, list, host, now); }); },
                [&](magic_enum::enum_constant<rhino_host_kind_conduit>) { return add_conduit(*state.scene, lists, host.data.conduit); }
            });
    });
}

// --- [PANELS]

extern "C" rhino_status rhino_panel_visible(uint32_t document, rhino_uuid panel, bool selected, bool* visible) noexcept {
    return values::boundary(
        borrowed(visible), [=] { return values::document_of(document).transform([=](const CRhinoDoc& doc) { return RhinoUiIsTabVisible(doc, std::bit_cast<ON_UUID>(panel), selected); }); });
}

extern "C" rhino_status rhino_panel_open(uint32_t document, rhino_uuid panel, bool selected) noexcept {
    return values::boundary([=] { return values::document_of(document).transform([=](const CRhinoDoc& doc) { RhinoUiShowDockbarTab(doc, std::bit_cast<ON_UUID>(panel), true, selected); }); });
}

}
