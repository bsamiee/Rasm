#if !__has_feature(objc_arc)
#error "Objective-C++ sources compile with -fobjc-arc"
#endif

#include <magic_enum/magic_enum_flags.hpp>

#include <algorithm>
#include <array>
#include <bit>
#include <expected>
#include <memory>
#include <optional>
#include <ranges>
#include <utility>
#include <variant>
#include <vector>

#include "rhino/core/boundary.hpp"
#include "rhino/core/decoding.hpp"
#include "rhino/core/interop.hpp"
#include "rhino/interactive/hosts/state.hpp"

namespace rasm::rhino::scene {

namespace {

// --- [MODELS] --------------------------------------------------------------------------

struct Lighting {
    ON_ObjectArray<ON_Light> lights;
    ELightingScheme scheme;
};

struct Tint {
    ON_Color color;
};

struct Fade {
    ON_Color color;
    float amount;
};

struct Dither {
    float amount;
};

struct Hatch {
    float strength;
    float width;
};

struct Edges {
    ON_Color edge;
    ON_Color silhouette;
};

struct Pose {
    ON_Xform transform;
};

struct Hidden {};

struct Scope {
    std::vector<ON_UUID> objects;
    unsigned int geometry;
    rasm_rhino_selection_scope selection;

    auto includes(const CRhinoObject& object) const -> bool {
        return (geometry & std::to_underlying(object.ObjectType())) != 0U
               && (selection == rasm_rhino_selection_scope_any || (selection != rasm_rhino_selection_scope_unselected) == (object.IsSelected(selection != rasm_rhino_selection_scope_selected) != 0))
               && (objects.empty() || std::ranges::binary_search(objects, object.ModelObjectId(), [](const ON_UUID& left, const ON_UUID& right) { return ON_UuidCompare(left, right) < 0; }));
    }
};

struct Effect {
    std::variant<Tint, Fade, Dither, Hatch, Edges, Pose, Hidden> value;

    auto channel() const -> UINT {
        return value.visit<UINT>(Overloaded{
            [](const Pose&) { return CSupportChannels::SC_PREOBJECTDRAW; },
            [](const Hidden&) { return CSupportChannels::SC_OBJECTCULLING; },
            [](const One_of<Tint, Fade, Dither, Hatch, Edges> auto&) { return CSupportChannels::SC_OBJECTDISPLAYATTRS; },
        });
    }
};

struct Look {
    Scope scope;
    std::vector<Effect> effects;
};

struct Settings {
    std::vector<unsigned int> viewports;
    std::vector<Look> looks;
    std::vector<ON_ClippingPlaneInfo> clipping;
    std::optional<ON_Interval> depth;
    std::optional<Lighting> lighting;
    unsigned int document;
    ON::active_space space;
    rasm_rhino_conduit_flags flags;

    auto has(rasm_rhino_conduit_flags flag) const -> bool { return magic_enum::enum_flags_test(flags, flag); }
};

// --- [CHANNELS] ------------------------------------------------------------------------

constexpr auto bounds_channels = CSupportChannels::SC_CALCBOUNDINGBOX | CSupportChannels::SC_VIEWEXTENTS;
constexpr auto draw_channels = CSupportChannels::SC_POSTDRAWOBJECTS | CSupportChannels::SC_DRAWFOREGROUND;

auto channels_of(const Settings& spec, bool draws) -> UINT {
    const UINT list = draws ? draw_channels | (spec.has(rasm_rhino_conduit_flags_exclusive) ? bounds_channels : 0U) : 0U;
    const UINT attributes = (spec.lighting ? CSupportChannels::SC_SETUPLIGHTING : 0U) | (spec.depth || !spec.clipping.empty() ? CSupportChannels::SC_CALCCLIPPINGPLANES : 0U);
    return std::ranges::fold_left(
        spec.looks | std::views::transform(&Look::effects) | std::views::join, list | attributes, [](UINT channels, const Effect& effect) { return channels | effect.channel(); });
}

auto apply(const Effect& effect, CDisplayPipelineAttributes& attrs) -> void {
    effect.value.visit(Overloaded{
        [&](const Tint& tint) { attrs.m_ObjectColor = tint.color.WindowsRGB(); },
        [&](const Fade& fade) { attrs.SetColorFadeEffect(fade.color, fade.amount); },
        [&](const Dither& dither) { attrs.SetDitherTransparencyEffect(dither.amount); },
        [&](const Hatch& hatch) { attrs.SetDiagonalHatchEffect(hatch.strength, hatch.width); },
        [&](const Edges& edges) {
            attrs.m_nTEColor = edges.edge.WindowsRGB();
            attrs.m_nTSiColor = edges.silhouette.WindowsRGB();
        },
        [](const Pose&) {},
        [](const Hidden&) {},
    });
}

// --- [SERVICES] ------------------------------------------------------------------------

class Conduit final : public CRhinoDisplayConduit, public Host {
public:
    Conduit(std::weak_ptr<State> state, rasm_rhino_handle list, Settings spec)
        : CRhinoDisplayConduit{channels_of(spec, list != rasm_rhino_handle{})}, Host{list}, state_{std::move(state)}, settings_{std::move(spec)} {
        EnableConstantBinding(settings_.viewports.empty());
        std::ranges::for_each(settings_.viewports, [this](unsigned int serial) {
            std::ranges::for_each(borrowed(CRhinoViewport::FromRuntimeSerialNumber(serial)),
                [this](const CRhinoViewport& viewport) { settings_.has(rasm_rhino_conduit_flags_exclusive) ? BindExclusive(viewport.VP(), false) : static_cast<void>(Bind(viewport)); });
        });
        settings_.document == CRhinoDoc::NullRuntimeSerialNumber ? Enable() : Enable(settings_.document);
        invalidate(false);
    }

    ~Conduit() override {
        contain([this] {
            Disable();
            invalidate(true);
        });
    }

    auto shows(const CRhinoViewport& viewport) const -> bool override {
        return (settings_.document == CRhinoDoc::NullRuntimeSerialNumber || settings_.document == viewport.DocumentRuntimeSerialNumber())
               && (settings_.viewports.empty() || std::ranges::binary_search(settings_.viewports, viewport.RuntimeSerialNumber()))
               && (settings_.space == ON::active_space::no_space || settings_.space == CRhinoViewport::ActiveSpaceFromViewType(viewport.View().m_view_type));
    }

    auto extends(const CRhinoViewport& viewport) const -> bool override { return settings_.has(rasm_rhino_conduit_flags_extents) && shows(viewport); }

    auto excludes(const CRhinoViewport& viewport) const -> bool override { return settings_.has(rasm_rhino_conduit_flags_exclusive) && shows(viewport); }

    auto ExecConduit(CRhinoDisplayPipeline& pipeline, UINT channel, bool&) -> bool override {
        const auto now = Clock::now();
        contain([&] {
            const auto* const viewport = pipeline.GetRhinoVP();
            if (viewport != nullptr && shows(*viewport)) {
                execute(pipeline, *viewport, channel, now);
            }
        });
        return true;
    }

private:
    std::weak_ptr<State> state_;
    Settings settings_;

    auto invalidate(bool redraw_view) const -> void {
        ON_SimpleArray<unsigned int> serials;
        const auto count = settings_.looks.empty() ? 0U : CRhinoViewport::GetViewportList(settings_.document, 0U, serials);
        std::ranges::for_each(serials | std::views::take(count), [this, redraw_view](unsigned int serial) {
            std::ranges::for_each(borrowed(CRhinoViewport::FromRuntimeSerialNumber(serial)), [&](const CRhinoViewport& viewport) {
                std::ranges::for_each(borrowed(shows(viewport) ? viewport.DisplayPipeline() : nullptr), [](CRhinoDisplayPipeline& pipeline) { pipeline.ForceFrameBufferUpdate(); });
                std::ranges::for_each(borrowed(redraw_view && shows(viewport) ? viewport.ParentView() : nullptr), [](CRhinoView& view) { view.Redraw(); });
            });
        });
    }

    auto execute(CRhinoDisplayPipeline& pipeline, const CRhinoViewport& viewport, UINT channel, Clock::time_point now) -> void {
        switch (channel) {
        case CSupportChannels::SC_POSTDRAWOBJECTS:
        case CSupportChannels::SC_DRAWFOREGROUND:
        case CSupportChannels::SC_CALCBOUNDINGBOX:
        case CSupportChannels::SC_VIEWEXTENTS:
            execute_list(pipeline, viewport, channel, now);
            return;
        case CSupportChannels::SC_SETUPLIGHTING:
            std::ranges::for_each(borrowed(m_pChannelAttrs), [this](CChannelAttributes& attrs) {
                attrs.m_eLightingScheme = settings_.lighting->scheme;
                attrs.m_Lights = settings_.lighting->lights;
            });
            return;
        case CSupportChannels::SC_CALCCLIPPINGPLANES:
            std::ranges::for_each(borrowed(m_pChannelAttrs), [this, &viewport](CChannelAttributes& attrs) {
                std::ranges::for_each(
                    settings_.depth.and_then([&](const ON_Interval& depth) { return !viewport.VP().IsPerspectiveProjection() || depth[0] > 0.0 ? std::optional{depth} : std::nullopt; }),
                    [&](const ON_Interval& depth) {
                        attrs.m_dNear = depth[0];
                        attrs.m_dFar = depth[1];
                    });
                const bool adds = !settings_.clipping.empty();
                std::ranges::for_each(
                    borrowed(adds && attrs.m_ClippingPlanes.Count() == 0 ? &viewport.View().m_clipping_planes : nullptr), [&](const auto& existing) { attrs.m_ClippingPlanes = existing; });
                std::ranges::for_each(settings_.clipping, [&](const ON_ClippingPlaneInfo& plane) { attrs.m_ClippingPlanes.Append(plane); });
            });
            return;
        case CSupportChannels::SC_OBJECTDISPLAYATTRS:
        case CSupportChannels::SC_PREOBJECTDRAW:
        case CSupportChannels::SC_OBJECTCULLING:
            std::ranges::for_each(borrowed(m_pChannelAttrs), [&](CChannelAttributes& attrs) { execute_look(pipeline, channel, attrs); });
            return;
        default:
            return;
        }
    }

    auto execute_list(CRhinoDisplayPipeline& pipeline, const CRhinoViewport& viewport, UINT channel, Clock::time_point now) -> void {
        const auto state = state_.lock();
        const auto list = state ? state->lists.find(this->list()) : std::unexpected{Refusal::missing};
        if (!list) {
            return;
        }
        const std::shared_ptr<List> shown = list->get();
        if ((channel & bounds_channels) != 0U) {
            if (m_pChannelAttrs != nullptr && (channel == CSupportChannels::SC_CALCBOUNDINGBOX || extends(viewport))) {
                m_pChannelAttrs->m_BoundingBox.Union(bounds_of(*shown, pipeline, now));
            }
            return;
        }
        const auto drawn = draw(*shown, *state, pipeline, Selection{.depth = channel == CSupportChannels::SC_POSTDRAWOBJECTS ? Depth::tested : Depth::front}, now);
        if (!drawn) {
            os_log_error(OS_LOG_DEFAULT, "Rhino display list declined a draw (%u)", static_cast<unsigned int>(drawn.error()));
        }
    }

    auto execute_look(CRhinoDisplayPipeline& pipeline, UINT channel, CChannelAttributes& attrs) -> void {
        const CRhinoObject* const object = attrs.m_pObject;
        auto effects = settings_.looks
                       | std::views::filter([object](const Look& look) { return object != nullptr && look.scope.includes(*object); })
                       | std::views::transform(&Look::effects)
                       | std::views::join
                       | std::views::filter([channel](const Effect& effect) { return effect.channel() == channel; });
        switch (channel) {
        case CSupportChannels::SC_OBJECTDISPLAYATTRS:
            if (m_pDisplayAttrs != nullptr) {
                std::ranges::for_each(effects, [&](const Effect& effect) { apply(effect, *m_pDisplayAttrs); });
            }
            return;
        case CSupportChannels::SC_OBJECTCULLING:
            attrs.m_bDrawObject = attrs.m_bDrawObject && std::ranges::empty(effects);
            return;
        case CSupportChannels::SC_PREOBJECTDRAW: {
            const auto compose = [](std::optional<ON_Xform> pose, const Effect& effect) {
                return effect.value.visit<std::optional<ON_Xform>>(Overloaded{
                    [&](const Pose& next) { return pose ? next.transform * *pose : next.transform; },
                    [&](const auto&) { return pose; },
                });
            };
            std::ranges::for_each(std::ranges::fold_left(effects, std::optional<ON_Xform>{}, compose), [&](const ON_Xform& pose) { pipeline.SetObjectTransform(attrs.m_nObjectIndex, pose); });
            return;
        }
        default:
            return;
        }
    }
};

class Extents final : public CRhinoDisplayConduit {
public:
    explicit Extents(State& state)
        : CRhinoDisplayConduit{bounds_channels}, state_{state} {
        Enable();
    }

    auto ExecConduit(CRhinoDisplayPipeline& pipeline, UINT channel, bool&) -> bool override {
        const auto now = Clock::now();
        contain([&] {
            const auto shown = channel == CSupportChannels::SC_VIEWEXTENTS ? &Host::extends : &Host::shows;
            const auto* viewport = pipeline.GetRhinoVP();
            std::ranges::for_each(borrowed(viewport == nullptr ? nullptr : m_pChannelAttrs), [&](CChannelAttributes& attrs) {
                auto lists = state_.lists.entries() | std::views::filter([&](const auto entry) { return hosted(state_, entry.handle, *viewport, shown); });
                attrs.m_BoundingBox.Union(std::ranges::fold_left(lists, ON_BoundingBox::EmptyBoundingBox, [&](ON_BoundingBox bounds, const auto entry) {
                    bounds.Union(bounds_of(*entry.value.get(), pipeline, now));
                    return bounds;
                }));
            });
        });
        return true;
    }

    auto NotifyConduit(EConduitNotifiers notification, CRhinoDisplayPipeline& pipeline) -> void override {
        contain([&] {
            const auto* const viewport = notification == CN_PIPELINEDELETED ? pipeline.GetRhinoVP() : nullptr;
            if (viewport == nullptr) {
                return;
            }
            std::ranges::for_each(state_.lists.entries(), [serial = viewport->RuntimeSerialNumber()](const auto entry) {
                std::erase_if(entry.value.get()->evaluations, [serial](const Evaluation& evaluation) { return evaluation.viewport == serial; });
            });
        });
    }

private:
    State& state_;
};

// --- [DECODING] ------------------------------------------------------------------------

auto lighting_of(const rasm_rhino_conduit& conduit) -> std::expected<std::optional<Lighting>, Refusal> {
    return decode_optional(borrowed(static_cast<const ON_SimpleArray<ON_Geometry*>*>(conduit.lights)), [&conduit](const ON_SimpleArray<ON_Geometry*>& lights) {
        return build_from(
            [](const std::vector<ON_Light>& decoded, ELightingScheme scheme) {
                ON_ObjectArray<ON_Light> held{decoded.size()};
                held.Append(static_cast<int>(decoded.size()), decoded.data());
                return Lighting{.lights = std::move(held), .scheme = scheme};
            },
            viewport::light_list_of(lights),
            enumerator_of(static_cast<ELightingScheme>(conduit.lighting)));
    });
}

auto space_of(rasm_rhino_active_space active_space) -> std::expected<ON::active_space, Refusal> {
    const ON::active_space space = ON::ActiveSpace(active_space);
    return std::cmp_equal(std::to_underlying(space), active_space) ? std::expected<ON::active_space, Refusal>{space} : std::unexpected{Refusal::invalid};
}

auto fraction(float value) -> std::expected<float, Refusal> {
    return require(value >= 0.0F && value <= 1.0F, Refusal::out_of_range).transform([value] { return value; });
}

auto effect_of(const rasm_rhino_look_effect& spec) -> std::expected<Effect, Refusal> {
    switch (spec.kind) {
    case rasm_rhino_look_kind_tinted:
        return Effect{Tint{color_of(spec.data.tint)}};
    case rasm_rhino_look_kind_faded:
        return fraction(spec.data.fade.amount).transform([&](float amount) { return Effect{Fade{.color = color_of(spec.data.fade.toward), .amount = amount}}; });
    case rasm_rhino_look_kind_dithered:
        return fraction(spec.data.dither).transform([](float amount) { return Effect{Dither{amount}}; });
    case rasm_rhino_look_kind_hatched:
        return build_from([](float strength, double width) { return Effect{Hatch{.strength = strength, .width = static_cast<float>(width)}}; },
            fraction(spec.data.hatch.strength),
            positive(static_cast<double>(spec.data.hatch.width)));
    case rasm_rhino_look_kind_edged:
        return Effect{Edges{.edge = color_of(spec.data.edges.edge), .silhouette = color_of(spec.data.edges.silhouette)}};
    case rasm_rhino_look_kind_placed:
        return check(std::bit_cast<ON_Xform>(spec.data.pose)).transform([](const ON_Xform& transform) { return Effect{Pose{transform}}; });
    case rasm_rhino_look_kind_hidden:
        return Effect{Hidden{}};
    }
    return std::unexpected{Refusal::invalid};
}

auto look_of(const rasm_rhino_object_look& spec) -> std::expected<Look, Refusal> {
    return build_from(
        [&spec](std::span<const rasm_rhino_uuid> ids, rasm_rhino_selection_scope selection, std::vector<Effect> effects) {
            auto sorted = ids | std::views::transform([](const rasm_rhino_uuid& id) { return std::bit_cast<ON_UUID>(id); }) | std::ranges::to<std::vector>();
            std::ranges::sort(sorted, [](const ON_UUID& left, const ON_UUID& right) { return ON_UuidCompare(left, right) < 0; });
            return Look{.scope = {.objects = std::move(sorted), .geometry = spec.scope.geometry, .selection = selection}, .effects = std::move(effects)};
        },
        elements_of(spec.scope.objects, spec.scope.count),
        enumerator_of(spec.scope.selection),
        elements_of(spec.effects, spec.effect_count).and_then([](auto rows) { return decode_each(rows, effect_of); }));
}

auto clipping_of(const rasm_rhino_plane& spec) -> std::expected<ON_ClippingPlaneInfo, Refusal> {
    return plane_of(spec).and_then([](const ON_Plane& plane) {
        ON_ClippingPlaneInfo info;
        info.m_plane_equation = plane.plane_equation;
        info.m_bEnabled = true;
        return require(ON_CreateUuid(info.m_plane_id), Refusal::failed).transform([info] { return info; });
    });
}

auto settings_of(const rasm_rhino_conduit& spec) -> std::expected<Settings, Refusal> {
    const auto serial_of = [document = spec.document](const rasm_rhino_uuid& id) {
        return present(CRhinoViewport::FromViewportId(std::bit_cast<ON_UUID>(id)), Refusal::missing).and_then([document](const CRhinoViewport& viewport) {
            return require(document == CRhinoDoc::NullRuntimeSerialNumber || viewport.DocumentRuntimeSerialNumber() == document, Refusal::mismatched).transform([&viewport] {
                return viewport.RuntimeSerialNumber();
            });
        });
    };
    return build_from(
        [&spec](std::vector<unsigned int> viewports,
            std::vector<Look> looks,
            std::vector<ON_ClippingPlaneInfo> clipping,
            std::optional<ON_Interval> depth,
            std::optional<Lighting> lighting,
            ON::active_space space,
            rasm_rhino_conduit_flags flags) {
            std::ranges::sort(viewports);
            viewports.erase(std::ranges::unique(viewports).begin(), viewports.end());
            return Settings{
                .viewports = std::move(viewports),
                .looks = std::move(looks),
                .clipping = std::move(clipping),
                .depth = depth,
                .lighting = std::move(lighting),
                .document = spec.document,
                .space = space,
                .flags = flags,
            };
        },
        elements_of(spec.viewports, spec.viewport_count).and_then([&serial_of](auto ids) { return decode_each(ids, serial_of); }),
        elements_of(spec.looks, spec.look_count).and_then([](auto rows) { return decode_each(rows, look_of); }),
        elements_of(spec.clipping, spec.clipping_count).and_then([](auto rows) { return decode_each(rows, clipping_of); }),
        decode_optional(borrowed(spec.depth),
            [](const rasm_rhino_interval& packed) {
                const auto depth = std::bit_cast<ON_Interval>(packed);
                return require(depth.IsValid() && depth.IsIncreasing(), Refusal::out_of_range).transform([depth] { return depth; });
            }),
        lighting_of(spec),
        space_of(spec.space),
        flag_set_of(spec.flags));
}

}

// --- [OPERATIONS] ----------------------------------------------------------------------

auto add_conduit(State& state, rasm_rhino_handle list, const rasm_rhino_conduit& spec) -> std::expected<rasm_rhino_handle, Refusal> {
    const auto lookup = list == rasm_rhino_handle{} ? std::expected<void, Refusal>{} : state.lists.find(list).transform([](const auto&) {});
    return lookup.and_then([&] { return spec.document == CRhinoDoc::NullRuntimeSerialNumber ? std::expected<void, Refusal>{} : rasm::rhino::document_of(spec.document).transform([](CRhinoDoc&) {}); })
        .and_then([&] { return settings_of(spec); })
        .and_then([&](Settings ready) {
            return require(!ready.has(rasm_rhino_conduit_flags_exclusive) || (!ready.viewports.empty() && list != rasm_rhino_handle{}), Refusal::invalid).and_then([&] {
                return add_host(state, [&](rasm_rhino_handle) -> std::expected<std::unique_ptr<Host>, Refusal> { return std::make_unique<Conduit>(state.weak_from_this(), list, std::move(ready)); });
            });
        });
}

auto extents_of(State& state) -> std::unique_ptr<CRhinoDisplayConduit> { return std::make_unique<Extents>(state); }

}
