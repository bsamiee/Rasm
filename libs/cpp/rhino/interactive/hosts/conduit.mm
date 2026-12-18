#include <magic_enum/magic_enum.hpp>
#include <magic_enum/magic_enum_flags.hpp>

#include <algorithm>
#include <array>
#include <bit>
#include <expected>
#include <flat_set>
#include <functional>
#include <memory>
#include <optional>
#include <ranges>
#include <span>
#include <utility>
#include <variant>
#include <vector>

#include "rhino/interactive/hosts/attachments.h"
#include "rhino/interactive/hosts/attachments.hpp"
#include "rhino/interactive/scene/evaluations.hpp"
#include "rhino/interactive/scene/model.hpp"
#include "rhino/values/arguments.hpp"
#include "rhino/values/boundary.hpp"
#include "rhino/values/enumerations.hpp"
#include "rhino/values/errors.h"
#include "rhino/values/errors.hpp"
#include "rhino/values/geometry.h"
#include "rhino/values/geometry.hpp"
#include "rhino/values/host.hpp"
#include "rhino/values/identities.h"

namespace rhino::interactive::hosts {

namespace {

// --- [MODELS] --------------------------------------------------------------------------

struct Lighting {
    ON_ObjectArray<ON_Light> lights;
    ELightingScheme scheme;
};

struct Fade {
    ON_Color color;
    float amount;
};

struct Dither {
    float amount;
};

struct Edges {
    ON_Color edge;
    ON_Color silhouette;
};

struct Attribute {
    std::variant<ON_Color, Fade, Dither, rhino_look_hatch, Edges, rhino_look_wireframe> value;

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

    auto apply(CDisplayPipelineAttributes& attrs) const -> void {
        value.visit(values::Overloaded{
            [&](const ON_Color& color) { attrs.m_ObjectColor = color.WindowsRGB(); },
            [&](const Fade& fade) { attrs.SetColorFadeEffect(fade.color, fade.amount); },
            [&](const Dither& dither) { attrs.SetDitherTransparencyEffect(dither.amount); },
            [&](const rhino_look_hatch& hatch) { attrs.SetDiagonalHatchEffect(hatch.strength, hatch.width); },
            [&](const Edges& edges) {
                attrs.m_nTEColor = edges.edge.WindowsRGB();
                attrs.m_nTSiColor = edges.silhouette.WindowsRGB();
            },
            [&](const rhino_look_wireframe& wireframe) {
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
                attrs.m_nCurveThickness = wireframe.width;
                attrs.m_nEdgeThickness = wireframe.width;
                attrs.m_nMeshEdgeThickness = wireframe.width;
                attrs.m_nMeshNakedEdgeThickness = wireframe.width;
                attrs.SetSubDThicknessUsage(1U);
                std::ranges::for_each(magic_enum::enum_values<CDisplayPipelineAttributes::SubDEdgeType>(), [&](auto edge) { attrs.SetSubDEdgeThickness(edge, static_cast<float>(wireframe.width)); });
            }
        });
    }
};

struct Pose {
    std::optional<ON_Xform> motion{};
    bool visible{true};

    auto then(const Pose& next) const -> Pose { return {.motion = motion && next.motion ? *next.motion * *motion : next.motion ? next.motion : motion, .visible = visible && next.visible}; }
};

struct Effect {
    std::optional<Attribute> attribute{};
    Pose pose{};
};

struct Scope {
    std::vector<ON_UUID> objects;
    unsigned int geometry;
    rhino_selection_scope selection;

    auto includes(const CRhinoObject& object) const -> bool {
        return (geometry & std::to_underlying(object.ObjectType())) != 0U
               && (selection == rhino_selection_scope_any || (selection != rhino_selection_scope_unselected) == (object.IsSelected(selection != rhino_selection_scope_selected) != 0))
               && (objects.empty() || std::ranges::binary_search(objects, object.ModelObjectId(), values::uuid_less));
    }
};

struct Look {
    Scope scope;
    std::vector<Attribute> attributes;
    Pose pose;

    auto restyles() const -> bool { return !attributes.empty(); }

    auto places() const -> bool { return pose.motion || !pose.visible; }

    auto channels() const -> UINT {
        return (restyles() ? CSupportChannels::SC_OBJECTDISPLAYATTRS : 0U) | (places() ? CSupportChannels::SC_OBJECTCULLING : 0U) | (pose.motion ? CSupportChannels::SC_CALCBOUNDINGBOX : 0U);
    }
};

struct Settings {
    std::flat_set<unsigned int> viewports;
    std::vector<Look> looks;
    std::vector<ON_ClippingPlaneInfo> clipping;
    std::optional<ON_Interval> depth;
    std::optional<Lighting> lighting;
    unsigned int document;
    ON::active_space space;
    rhino_conduit_flags flags;
    UINT look_channels;

    auto has(rhino_conduit_flags flag) const -> bool { return magic_enum::enum_flags_test(flags, flag); }
};

// --- [CHANNELS] ------------------------------------------------------------------------

constexpr auto bounds_channels = CSupportChannels::SC_CALCBOUNDINGBOX | CSupportChannels::SC_VIEWEXTENTS;
constexpr auto draw_channels = CSupportChannels::SC_POSTDRAWOBJECTS | CSupportChannels::SC_DRAWFOREGROUND;

auto channels_of(const Settings& spec, bool draws) -> UINT {
    const UINT list = draws ? draw_channels | (spec.has(rhino_conduit_flags_exclusive) ? bounds_channels : 0U) : 0U;
    const UINT attributes = (spec.lighting ? CSupportChannels::SC_SETUPLIGHTING : 0U) | (spec.depth || !spec.clipping.empty() ? CSupportChannels::SC_CALCCLIPPINGPLANES : 0U);
    return list | attributes | spec.look_channels;
}

constexpr auto refresh_frame = [](const CRhinoViewport& viewport) static {
    std::ranges::for_each(values::borrowed(viewport.DisplayPipeline()), [](CRhinoDisplayPipeline& pipeline) static { pipeline.ForceFrameBufferUpdate(); });
};

constexpr auto redraw = [](const CRhinoViewport& viewport) static { std::ranges::for_each(values::borrowed(viewport.ParentView()), [](CRhinoView& view) static { view.Redraw(); }); };

// --- [SERVICES] ------------------------------------------------------------------------

class Conduit final : public CRhinoDisplayConduit, public scene::Host {
public:
    Conduit(std::weak_ptr<scene::Scene> state, rhino_handle list, Settings spec)
        : CRhinoDisplayConduit{channels_of(spec, list != rhino_handle{})}, scene::Host{list}, state_{std::move(state)}, settings_{std::move(spec)} {
        EnableConstantBinding(settings_.viewports.empty());
        const auto bind = settings_.has(rhino_conduit_flags_exclusive) ? +[](Conduit& conduit, const CRhinoViewport& viewport) static { conduit.BindExclusive(viewport.VP(), false); }
                                                                       : +[](Conduit& conduit, const CRhinoViewport& viewport) static { conduit.Bind(viewport); };
        auto viewports = settings_.viewports | std::views::transform([](unsigned int serial) { return values::borrowed(CRhinoViewport::FromRuntimeSerialNumber(serial)); }) | std::views::join;
        std::ranges::for_each(viewports, [&](const CRhinoViewport& viewport) { bind(*this, viewport); });
        narrow();
        Enable(settings_.document);
        invalidate(refresh_frame);
    }

    ~Conduit() override {
        values::contain([this] {
            Disable();
            invalidate([](const CRhinoViewport& viewport) static {
                refresh_frame(viewport);
                redraw(viewport);
            });
        });
    }

    auto shows(const CRhinoViewport& viewport) const -> bool override {
        return covers(settings_.document, settings_.viewports, viewport)
               && (settings_.space == ON::active_space::no_space || settings_.space == CRhinoViewport::ActiveSpaceFromViewType(viewport.View().m_view_type));
    }

    auto extends(const CRhinoViewport& viewport) const -> bool override { return settings_.has(rhino_conduit_flags_extents) && shows(viewport); }

    auto excludes(const CRhinoViewport& viewport) const -> bool override { return settings_.has(rhino_conduit_flags_exclusive) && shows(viewport); }

    auto ExecConduit(CRhinoDisplayPipeline& pipeline, UINT channel, bool&) -> bool override {
        return (channel & CSupportChannels::SC_OBJECT_BASED_CHANNEL) != 0U ? execute_object(pipeline, channel) : execute_frame(pipeline, channel, scene::Clock::now());
    }

    auto rebind(const CRhinoViewport& from, const CRhinoViewport& to) -> std::expected<void, values::Rhino_error> override {
        return values::require(ReplaceBinding(from, to), values::Rhino_error::declined).transform([&] {
            settings_.viewports.erase(from.RuntimeSerialNumber());
            settings_.viewports.insert(to.RuntimeSerialNumber());
            const std::array viewports{std::cref(from), std::cref(to)};
            std::ranges::for_each(viewports | std::views::take(settings_.look_channels == 0U ? 0UZ : viewports.size()), refresh_frame);
            std::ranges::for_each(viewports, redraw);
        });
    }

private:
    std::weak_ptr<scene::Scene> state_;
    Settings settings_;

    auto invalidate(std::invocable<const CRhinoViewport&> auto refresh) const -> void {
        ON_SimpleArray<unsigned int> serials;
        const auto count = settings_.look_channels == 0U ? 0U : CRhinoViewport::GetViewportList(settings_.document, 0U, serials);
        auto visible = serials
                       | std::views::take(count)
                       | std::views::transform([](unsigned int serial) { return values::borrowed(CRhinoViewport::FromRuntimeSerialNumber(serial)); })
                       | std::views::join
                       | std::views::filter([this](const CRhinoViewport& viewport) { return shows(viewport); });
        std::ranges::for_each(visible, refresh);
    }

    auto narrow() -> void {
        const auto scopes = settings_.looks | std::views::transform(&Look::scope);
        const auto selects = [](const Scope& scope) static { return scope.selection == rhino_selection_scope_selected || scope.selection == rhino_selection_scope_selected_including_subobjects; };
        const bool named = std::ranges::none_of(scopes, [](const Scope& scope) static { return scope.objects.empty(); });
        ON_SimpleArray<ON_UUID> objects;
        std::ranges::for_each(
            scopes | std::views::take(named ? std::ssize(scopes) : 0), [&objects](const Scope& scope) { objects.Append(static_cast<int>(scope.objects.size()), scope.objects.data()); });
        SetGeometryFilter(std::ranges::fold_left(scopes | std::views::transform(&Scope::geometry), 0U, std::bit_or{}));
        SetSelectedFilter(!scopes.empty() && std::ranges::all_of(scopes, selects), std::ranges::contains(scopes, rhino_selection_scope_selected_including_subobjects, &Scope::selection));
        SetObjectFilter(objects);
    }

    auto execute_object(CRhinoDisplayPipeline& pipeline, UINT channel) -> bool {
        values::unpooled_catch([](rhino_status) static noexcept {},
            [&] {
                const auto seen = values::borrowed(pipeline.GetRhinoVP()).and_then([&](const CRhinoViewport& viewport) { return shows(viewport) ? values::borrowed(m_pChannelAttrs) : std::nullopt; });
                std::ranges::for_each(seen, [&](CChannelAttributes& attrs) {
                    std::ranges::for_each(values::borrowed(attrs.m_pObject),
                        [&](const CRhinoObject& object) { std::invoke(channel == CSupportChannels::SC_OBJECTCULLING ? &Conduit::place : &Conduit::restyle, this, pipeline, attrs, object); });
                });
            });
        return true;
    }

    auto execute_frame(CRhinoDisplayPipeline& pipeline, UINT channel, scene::Clock::time_point now) -> bool {
        static constexpr values::Correspondence handlers{
            values::Row{.encoded = CSupportChannels::SC_POSTDRAWOBJECTS, .decoded = &Conduit::draw<scene::Depth::tested>},
            values::Row{.encoded = CSupportChannels::SC_DRAWFOREGROUND, .decoded = &Conduit::draw<scene::Depth::front>},
            values::Row{.encoded = CSupportChannels::SC_CALCBOUNDINGBOX, .decoded = &Conduit::include_bounds},
            values::Row{.encoded = CSupportChannels::SC_VIEWEXTENTS, .decoded = &Conduit::include_extents},
            values::Row{.encoded = CSupportChannels::SC_SETUPLIGHTING, .decoded = &Conduit::light},
            values::Row{.encoded = CSupportChannels::SC_CALCCLIPPINGPLANES, .decoded = &Conduit::clip}
        };
        values::contain([&] {
            std::ranges::for_each(
                values::borrowed(pipeline.GetRhinoVP()) | std::views::filter([this](const CRhinoViewport& viewport) { return shows(viewport); }), [&](const CRhinoViewport& viewport) {
                    std::ranges::for_each(values::borrowed(m_pChannelAttrs),
                        [&](CChannelAttributes& attrs) { return handlers.decode(channel).transform([&](auto handler) { std::invoke(handler, this, pipeline, viewport, attrs, now); }); });
                });
        });
        return true;
    }

    // --- [OBJECTS]

    auto looks_at(const CRhinoObject& object, auto (Look::*acts)() const->bool) const {
        return settings_.looks | std::views::filter(acts) | std::views::filter([&object](const Look& look) { return look.scope.includes(object); });
    }

    auto pose_of(const CRhinoObject& object) const -> Pose { return std::ranges::fold_left(looks_at(object, &Look::places) | std::views::transform(&Look::pose), Pose{}, &Pose::then); }

    auto restyle(CRhinoDisplayPipeline&, CChannelAttributes&, const CRhinoObject& object) -> void {
        std::ranges::for_each(values::borrowed(m_pDisplayAttrs), [&](CDisplayPipelineAttributes& display) {
            std::ranges::for_each(
                looks_at(object, &Look::restyles) | std::views::transform(&Look::attributes) | std::views::join, [&display](const Attribute& attribute) { attribute.apply(display); });
        });
    }

    auto place(CRhinoDisplayPipeline& pipeline, CChannelAttributes& attrs, const CRhinoObject& object) -> void {
        const auto placed = [&](const Pose& pose) {
            return pose.visible
                   && (!pose.motion
                       || (pose.motion->IsValid()
                           && (values::borrowed(pipeline.GetObjectTransform(attrs.m_nObjectIndex)) == *pose.motion || pipeline.SetObjectTransform(attrs.m_nObjectIndex, *pose.motion))));
        };
        attrs.m_bDrawObject = attrs.m_bDrawObject && placed(pose_of(object));
    }

    // --- [FRAMES]

    template <scene::Depth At>
    auto draw(CRhinoDisplayPipeline& pipeline, const CRhinoViewport&, CChannelAttributes&, scene::Clock::time_point now) -> void {
        std::ranges::for_each(scene::access_of(state_, list()), [&](const scene::List_access& shown) { shown.draw(pipeline, {.depth = At}, now); });
    }

    auto include_extents(CRhinoDisplayPipeline& pipeline, const CRhinoViewport&, CChannelAttributes& attrs, scene::Clock::time_point now) -> void {
        const auto include = [&] {
            std::ranges::for_each(scene::access_of(state_, list()), [&](const scene::List_access& held) { attrs.m_BoundingBox.Union(scene::bounds_of(*held.list, pipeline, now)); });
        };
        constexpr auto skip = [] static noexcept {};
        settings_.has(rhino_conduit_flags_extents) ? include() : skip();
    }

    auto include_bounds(CRhinoDisplayPipeline& pipeline, const CRhinoViewport& viewport, CChannelAttributes& attrs, scene::Clock::time_point now) -> void {
        const auto moved = [&](int index) {
            return values::borrowed(pipeline.GetObjectTransform(index)).and_then([&](const ON_Xform& motion) {
                return values::borrowed(pipeline.GetObject(index)).and_then([&](const CRhinoObject& object) -> std::optional<ON_BoundingBox> {
                    const Pose pose = pose_of(object);
                    auto box = pose.visible && pose.motion == motion ? object.BoundingBox(&viewport) : ON_BoundingBox::EmptyBoundingBox;
                    return box.IsValid() && box.Transform(motion) ? std::optional{box} : std::nullopt;
                });
            });
        };
        const auto placed = (settings_.look_channels & CSupportChannels::SC_CALCBOUNDINGBOX) != 0U ? pipeline.GetObjectCount() : 0;
        std::ranges::for_each(scene::access_of(state_, list()), [&](const scene::List_access& held) { attrs.m_BoundingBox.Union(scene::bounds_of(*held.list, pipeline, now)); });
        std::ranges::for_each(std::views::indices(placed) | std::views::transform(moved) | std::views::join, [&attrs](const ON_BoundingBox& box) { attrs.m_BoundingBox.Union(box); });
    }

    auto light(CRhinoDisplayPipeline&, const CRhinoViewport&, CChannelAttributes& attrs, scene::Clock::time_point) -> void {
        std::ranges::for_each(settings_.lighting, [&attrs](const Lighting& lighting) {
            attrs.m_eLightingScheme = lighting.scheme;
            attrs.m_Lights = lighting.lights;
        });
    }

    auto clip(CRhinoDisplayPipeline&, const CRhinoViewport& viewport, CChannelAttributes& attrs, scene::Clock::time_point) -> void {
        const bool perspective = viewport.VP().IsPerspectiveProjection();
        const auto& inherited = viewport.View().m_clipping_planes;
        const bool needs_inherited = !settings_.clipping.empty() && attrs.m_ClippingPlanes.Count() == 0;
        std::ranges::for_each(settings_.depth | std::views::filter([perspective](const ON_Interval& depth) { return !perspective || depth[0] > 0.0; }), [&attrs](const ON_Interval& depth) {
            attrs.m_dNear = depth[0];
            attrs.m_dFar = depth[1];
        });
        attrs.m_ClippingPlanes.Append(needs_inherited ? inherited.Count() : 0, inherited.Array());
        attrs.m_ClippingPlanes.Append(static_cast<int>(settings_.clipping.size()), settings_.clipping.data());
    }
};

class Session_conduit final : public CRhinoDisplayConduit {
public:
    explicit Session_conduit(scene::Scene& state)
        : CRhinoDisplayConduit{bounds_channels | CSupportChannels::SC_DRAWFOREGROUND}, state_{state} {
        Enable();
    }

    auto ExecConduit(CRhinoDisplayPipeline& pipeline, UINT channel, bool&) -> bool override {
        const auto now = scene::Clock::now();
        const bool foreground = channel == CSupportChannels::SC_DRAWFOREGROUND;
        const bool captures = pipeline.RequiresCompleteDraw() || pipeline.IsPrinting() || pipeline.InViewCapture();
        constexpr auto skip = [](Session_conduit&, CRhinoDisplayPipeline&, UINT, scene::Clock::time_point) static noexcept {};
        constexpr auto draw = [](Session_conduit& self, CRhinoDisplayPipeline& target, UINT, scene::Clock::time_point at) static { self.print(target, at); };
        constexpr auto enclose = [](Session_conduit& self, CRhinoDisplayPipeline& target, UINT stage, scene::Clock::time_point at) static { self.bound(target, stage, at); };
        values::contain([&] { (!foreground ? enclose : captures ? draw : skip)(*this, pipeline, channel, now); });
        return true;
    }

    auto NotifyConduit(EConduitNotifiers notification, CRhinoDisplayPipeline& pipeline) -> void override {
        values::contain([&] {
            std::ranges::for_each(values::borrowed(pipeline.GetRhinoVP()), [&](const CRhinoViewport& view) {
                const auto clear = [&] {
                    const auto discard = [serial = view.RuntimeSerialNumber()](const scene::Evaluation& evaluation) { return evaluation.viewport == serial; };
                    std::ranges::for_each(state_.lists.entries() | std::views::values, [&](const auto& list) { std::erase_if(list->evaluations, discard); });
                };
                constexpr auto keep = [] static noexcept {};
                notification == CN_PIPELINEDELETED ? clear() : keep();
            });
        });
    }

private:
    auto bound(CRhinoDisplayPipeline& pipeline, UINT channel, scene::Clock::time_point now) -> void {
        std::ranges::for_each(values::borrowed(m_pChannelAttrs), [&](CChannelAttributes& attrs) {
            std::ranges::for_each(values::borrowed(pipeline.GetRhinoVP()), [&](const CRhinoViewport& viewport) {
                const auto shows = channel == CSupportChannels::SC_VIEWEXTENTS ? &scene::Host::extends : &scene::Host::shows;
                auto hosts = state_.hosts.entries() | std::views::values | std::views::transform([](const auto& host) static -> const scene::Host& { return *host; });
                const bool exclusive = std::ranges::any_of(hosts, [&viewport](const scene::Host& host) { return host.excludes(viewport); });
                const auto showing = [&, shows](const scene::Host& host) { return (!exclusive || host.excludes(viewport)) && std::invoke(shows, host, viewport); };
                attrs.m_BoundingBox.Union(std::ranges::fold_left(hosts | std::views::filter(showing), ON_BoundingBox::EmptyBoundingBox, [&](ON_BoundingBox box, const scene::Host& host) {
                    box.Union(state_.lists.find(host.list())
                            .transform([&](const std::shared_ptr<scene::List>& list) { return scene::bounds_of(*list, pipeline, now); })
                            .value_or(ON_BoundingBox::EmptyBoundingBox));
                    return box;
                }));
            });
        });
    }

    auto print(CRhinoDisplayPipeline& pipeline, scene::Clock::time_point now) -> void {
        const auto visible = [&](const auto& entry) { return entry->outputs(pipeline); };
        auto hosts = state_.hosts.entries() | std::views::values | std::views::filter(visible);
        std::ranges::for_each(hosts, [&](const auto& host) {
            return state_.lists.find(host->list()).and_then([&](const std::shared_ptr<scene::List>& list) { return scene::draw(*list, state_, pipeline, scene::Selection{}, now); });
        });
    }

    scene::Scene& state_;
};

// --- [DECODING] ------------------------------------------------------------------------

auto lighting_of(const rhino_conduit& conduit) -> std::expected<std::optional<Lighting>, values::Rhino_error> {
    return values::decode_optional(values::borrowed(static_cast<const ON_SimpleArray<ON_Geometry*>*>(conduit.lights)), [&conduit](const ON_SimpleArray<ON_Geometry*>& lights) {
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

auto fraction(float value) -> std::expected<float, values::Rhino_error> {
    return values::require(value >= 0.0F && value <= 1.0F, values::Rhino_error::out_of_range).transform([value] { return value; });
}

auto effect_of(const rhino_look_effect& spec) -> std::expected<Effect, values::Rhino_error> {
    const auto& data = spec.data;
    return values::visit_enumerator(spec.kind,
        values::Overloaded{
            [&](magic_enum::enum_constant<rhino_look_kind_tinted>) { return Effect{.attribute = Attribute{values::color_of(data.tint)}}; },
            [&](magic_enum::enum_constant<rhino_look_kind_faded>) {
                return fraction(data.fade.amount).transform([&data](float amount) { return Effect{.attribute = Attribute{Fade{.color = values::color_of(data.fade.toward), .amount = amount}}}; });
            },
            [&](magic_enum::enum_constant<rhino_look_kind_dithered>) { return fraction(data.dither).transform([](float amount) static { return Effect{.attribute = Attribute{Dither{amount}}}; }); },
            [&](magic_enum::enum_constant<rhino_look_kind_hatched>) {
                return values::all(fraction(data.hatch.strength), values::positive(static_cast<double>(data.hatch.width))).transform([&data] { return Effect{.attribute = Attribute{data.hatch}}; });
            },
            [&](magic_enum::enum_constant<rhino_look_kind_edged>) {
                return Effect{.attribute = Attribute{Edges{.edge = values::color_of(data.edges.edge), .silhouette = values::color_of(data.edges.silhouette)}}};
            },
            [&](magic_enum::enum_constant<rhino_look_kind_placed>) {
                return values::check(std::bit_cast<ON_Xform>(data.pose)).transform([](const ON_Xform& motion) static { return Effect{.pose = {.motion = motion}}; });
            },
            [](magic_enum::enum_constant<rhino_look_kind_hidden>) static { return Effect{.pose = {.visible = false}}; },
            [&](magic_enum::enum_constant<rhino_look_kind_wireframe>) {
                return values::all(fraction(data.wireframe.face_opacity),
                    values::require(data.wireframe.width > 0, values::Rhino_error::out_of_range),
                    values::require(
                        !data.wireframe.override_lines || data.wireframe.lines == rhino_wireframe_lines_none || magic_enum::enum_flags_contains(data.wireframe.lines), values::Rhino_error::invalid))
                    .transform([&data] { return Effect{.attribute = Attribute{data.wireframe}}; });
            }
        });
}

auto look_of(const rhino_object_look& spec) -> std::expected<Look, values::Rhino_error> {
    return values::build_from(
        [&spec](std::span<const rhino_uuid> ids, rhino_selection_scope selection, const std::vector<Effect>& effects) {
            auto sorted = ids | std::views::transform([](const rhino_uuid& id) { return std::bit_cast<ON_UUID>(id); }) | std::ranges::to<std::vector>();
            std::ranges::sort(sorted, values::uuid_less);
            return Look{
                .scope = {.objects = std::move(sorted), .geometry = spec.scope.geometry, .selection = selection},
                .attributes = effects | std::views::transform(&Effect::attribute) | std::views::join | std::ranges::to<std::vector>(),
                .pose = std::ranges::fold_left(effects | std::views::transform(&Effect::pose), Pose{}, &Pose::then)
            };
        },
        values::elements_of(spec.scope.objects, spec.scope.count),
        values::enumerator_of(spec.scope.selection),
        values::elements_of(spec.effects, spec.effect_count).and_then([](auto rows) { return values::traverse(rows, effect_of); }));
}

auto clipping_of(const rhino_plane& spec) -> std::expected<ON_ClippingPlaneInfo, values::Rhino_error> {
    return values::plane_of(spec).and_then([](const ON_Plane& plane) {
        ON_ClippingPlaneInfo info;
        info.m_plane_equation = plane.plane_equation;
        info.m_bEnabled = true;
        return values::require(ON_CreateUuid(info.m_plane_id), values::Rhino_error::failed).transform([info] { return info; });
    });
}

auto settings_of(const rhino_conduit& spec) -> std::expected<Settings, values::Rhino_error> {
    const auto serial_of = [document = spec.document](const rhino_uuid& id) {
        return values::present(CRhinoViewport::FromViewportId(std::bit_cast<ON_UUID>(id)), values::Rhino_error::missing).and_then([document](const CRhinoViewport& viewport) {
            return values::require(document == CRhinoDoc::NullRuntimeSerialNumber || viewport.DocumentRuntimeSerialNumber() == document, values::Rhino_error::mismatched).transform([&viewport] {
                return viewport.RuntimeSerialNumber();
            });
        });
    };
    return values::build_from(
        [&spec](std::vector<unsigned int> viewports,
            std::vector<Look> looks,
            std::vector<ON_ClippingPlaneInfo> clipping,
            std::optional<ON_Interval> depth,
            std::optional<Lighting> lighting,
            ON::active_space space,
            rhino_conduit_flags flags) {
            const auto look_channels = std::ranges::fold_left(looks | std::views::transform(&Look::channels), 0U, std::bit_or{});
            return Settings{
                .viewports = std::flat_set<unsigned int>{std::move(viewports)},
                .looks = std::move(looks),
                .clipping = std::move(clipping),
                .depth = depth,
                .lighting = std::move(lighting),
                .document = spec.document,
                .space = space,
                .flags = flags,
                .look_channels = look_channels
            };
        },
        values::elements_of(spec.viewports, spec.viewport_count).and_then([&serial_of](auto ids) { return values::traverse(ids, serial_of); }),
        values::elements_of(spec.looks, spec.look_count).and_then([](auto rows) { return values::traverse(rows, look_of); }),
        values::elements_of(spec.clipping, spec.clipping_count).and_then([](auto rows) { return values::traverse(rows, clipping_of); }),
        values::decode_optional(values::borrowed(spec.depth),
            [](const rhino_interval& packed) {
                const auto depth = std::bit_cast<ON_Interval>(packed);
                return values::require(depth.IsValid() && depth.IsIncreasing(), values::Rhino_error::out_of_range).transform([depth] { return depth; });
            }),
        lighting_of(spec),
        space_of(spec.space),
        values::flag_set_of(spec.flags));
}

}

// --- [OPERATIONS] ----------------------------------------------------------------------

auto add_conduit(scene::Scene& display, rhino_handle list, const rhino_conduit& spec) -> std::expected<rhino_handle, values::Rhino_error> {
    const auto lookup = list == rhino_handle{} ? std::expected<void, values::Rhino_error>{} : display.lists.find(list).transform([](const auto&) {});
    return lookup
        .and_then([&] { return spec.document == CRhinoDoc::NullRuntimeSerialNumber ? std::expected<void, values::Rhino_error>{} : values::document_of(spec.document).transform([](CRhinoDoc&) {}); })
        .and_then([&] { return settings_of(spec); })
        .and_then([&](Settings ready) {
            return values::require(!ready.has(rhino_conduit_flags_exclusive) || (!ready.viewports.empty() && list != rhino_handle{}), values::Rhino_error::invalid).and_then([&] {
                return scene::add_host(display,
                    [&](rhino_handle) -> std::expected<std::unique_ptr<scene::Host>, values::Rhino_error> { return std::make_unique<Conduit>(display.weak_from_this(), list, std::move(ready)); });
            });
        });
}

auto conduit_of(scene::Scene& state) -> std::unique_ptr<CRhinoDisplayConduit> { return std::make_unique<Session_conduit>(state); }

}
