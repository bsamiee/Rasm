#include <algorithm>
#include <array>
#include <bit>
#include <cstdint>
#include <expected>
#include <functional>
#include <memory>
#include <optional>
#include <ranges>
#include <utility>
#include <vector>

#include "rhino/display/drawing.h"
#include "rhino/display/drawing.hpp"
#include "rhino/display/frames.hpp"
#include "rhino/display/state.hpp"
#include "rhino/runtime/decoding.hpp"
#include "rhino/runtime/handles.hpp"
#include "rhino/runtime/interop.hpp"
#include "rhino/runtime/runtime.h"
#include "rhino/runtime/session.hpp"
#include "rhino/runtime/status.hpp"

namespace rasm::rhino::display {

namespace {

// --- [TYPES] ---------------------------------------------------------------------------

using Showing = auto (Host::*)(const CRhinoViewport&) const -> bool;

// --- [CONSTANTS] -----------------------------------------------------------------------

static_assert(LS_NONE == 0 && LS_DEFAULT_LIGHTING == 1 && LS_SCENE_LIGHTING == 2 && LS_CUSTOM_LIGHTING == 3 && LS_AMBIENT_OCCLUSION == 4);

// --- [MODELS] --------------------------------------------------------------------------

struct Stage {
    UINT channel;
    Depth depth;
};

struct Join {
    UINT channel;
    Showing shows;
};

struct Lighting {
    ON_ObjectArray<ON_Light> lights;
    ELightingScheme scheme;
};

// --- [TABLES] --------------------------------------------------------------------------

constexpr auto stages = std::to_array<Stage>({
    {.channel = CSupportChannels::SC_POSTDRAWOBJECTS, .depth = Depth::Tested},
    {.channel = CSupportChannels::SC_DRAWFOREGROUND, .depth = Depth::Front},
});

constexpr auto joins = std::to_array<Join>({
    {.channel = CSupportChannels::SC_CALCBOUNDINGBOX, .shows = &Host::shows},
    {.channel = CSupportChannels::SC_VIEWEXTENTS, .shows = &Host::extends},
});

// --- [SERVICES] ------------------------------------------------------------------------

class Conduit final : public CRhinoDisplayConduit, public Host {
public:
    // --- [LIFETIME]

    Conduit(std::weak_ptr<State> state,
            RasmRhinoHandle list,
            std::optional<Lighting> lighting,
            std::optional<const CRhinoViewport&> viewport,
            std::optional<unsigned int> document,
            ON::active_space space,
            bool exclusive,
            bool extends)
        : CRhinoDisplayConduit{std::ranges::fold_left(stages, lighting ? CSupportChannels::SC_SETUPLIGHTING : 0U, [](UINT channels, const Stage& stage) { return channels | stage.channel; })},
          state_{std::move(state)},
          lighting_{std::move(lighting)},
          list_{list},
          space_{space},
          extends_{extends} {
        if (viewport) {
            if (exclusive) {
                BindExclusive(viewport->VP(), false);
            } else {
                Bind(*viewport);
            }
            EnableConstantBinding(false);
        }
        if (document) {
            Enable(*document);
        } else {
            Enable();
        }
    }

    ~Conduit() override { Disable(); }

private:
    std::weak_ptr<State> state_;
    std::optional<Lighting> lighting_;
    RasmRhinoHandle list_;
    ON::active_space space_;
    bool extends_;

public:
    // --- [HOST]

    auto shows(const CRhinoViewport& viewport) const -> bool override {
        return IsEnabled(viewport.DocumentRuntimeSerialNumber()) && IsBound(viewport, true)
               && (space_ == ON::active_space::no_space || space_ == CRhinoViewport::ActiveSpaceFromViewType(viewport.View().m_view_type));
    }

    auto extends(const CRhinoViewport& viewport) const -> bool override { return extends_ && shows(viewport); }

    // --- [CHANNELS]

    auto ExecConduit(CRhinoDisplayPipeline& pipeline, UINT channel, bool&) -> bool override {
        const auto stage = std::ranges::find(stages, channel, &Stage::channel);
        const CRhinoViewport* const viewport = pipeline.GetRhinoVP();
        const bool shown = viewport != nullptr && shows(*viewport);
        if (shown && channel == CSupportChannels::SC_SETUPLIGHTING && lighting_ && m_pChannelAttrs != nullptr) {
            m_pChannelAttrs->m_eLightingScheme = lighting_->scheme;
            m_pChannelAttrs->m_Lights = lighting_->lights;
        }
        if (const std::shared_ptr<State> state = state_.lock(); shown && state != nullptr && stage != stages.end()) {
            if (const auto found = state->lists.find(list_)) {
                const std::shared_ptr<List> list = found->get();
                draw(*list, *state, pipeline, {.port = std::nullopt, .parts = {.first = 0U, .count = static_cast<std::uint32_t>(list->rows.parts.size())}, .inputs = 0U, .depth = stage->depth});
            }
        }
        return true;
    }
};

class Extents final : public CRhinoDisplayConduit {
public:
    // --- [LIFETIME]

    explicit Extents(std::weak_ptr<State> state)
        : CRhinoDisplayConduit{std::ranges::fold_left(joins, 0U, [](UINT channels, const Join& join) { return channels | join.channel; })}, state_{std::move(state)} {
        Enable();
    }

    ~Extents() override { Disable(); }

private:
    std::weak_ptr<State> state_;

public:
    // --- [CHANNELS]

    auto ExecConduit(CRhinoDisplayPipeline& pipeline, UINT channel, bool&) -> bool override {
        const std::shared_ptr<State> state = state_.lock();
        const CRhinoViewport* const viewport = pipeline.GetRhinoVP();
        const auto join = std::ranges::find(joins, channel, &Join::channel);
        if (state != nullptr && viewport != nullptr && m_pChannelAttrs != nullptr && join != joins.end()) {
            m_pChannelAttrs->m_BoundingBox.Union(
                std::ranges::fold_left(state->lists.entries() | std::views::transform([](const auto& entry) -> List& { return *entry.value.get(); }) | std::views::filter([&](const List& list) {
                                           return std::ranges::any_of(list.hosts, [&](RasmRhinoHandle host) {
                                               return state->hosts.find(host).transform([&](const std::unique_ptr<Host>& held) { return std::invoke(join->shows, *held, *viewport); }).value_or(false);
                                           });
                                       }),
                                       ON_BoundingBox::EmptyBoundingBox,
                                       [viewport](ON_BoundingBox joined, List& list) {
                                           joined.Union(bounds_of(list, *viewport));
                                           return joined;
                                       }));
        }
        return true;
    }

    // --- [NOTIFICATIONS]

    auto NotifyConduit(EConduitNotifiers notification, CRhinoDisplayPipeline& pipeline) -> void override {
        CRhinoDisplayConduit::NotifyConduit(notification, pipeline);
        const std::shared_ptr<State> state = state_.lock();
        const CRhinoViewport* const viewport = pipeline.GetRhinoVP();
        if (state != nullptr && viewport != nullptr && ends(notification)) {
            for (const auto& entry : state->lists.entries()) {
                std::erase_if(entry.value.get()->evaluations, [serial = viewport->RuntimeSerialNumber()](const Evaluation& evaluation) { return evaluation.viewport == serial; });
            }
        }
    }

private:
    static constexpr auto ends(EConduitNotifiers notification) noexcept -> bool {
        switch (notification) {
        case CN_PIPELINEDELETED:
        case CN_PIPELINECLOSED:
            return true;
        case CN_PIPELINEADDED:
        case CN_PIPELINECLONED:
        case CN_PIPELINEOPENED:
        case CN_FRAMESIZECHANGED:
        case CN_PROJECTIONCHANGED:
        case CN_NESTEDPIPELINE_OPENED:
        case CN_NESTEDPIPELINE_CLOSED:
            return false;
        }
        return false;
    }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto lighting_of(const RasmRhinoConduit& face) -> std::expected<std::optional<Lighting>, Refusal> {
    return face.lights == nullptr ? std::expected<std::optional<Lighting>, Refusal>{std::nullopt}
                                  : build_from(
                                        [](const std::vector<ON_Light>& lights, ELightingScheme scheme) {
                                            ON_ObjectArray<ON_Light> held{lights.size()};
                                            for (const ON_Light& light : lights) {
                                                held.Append(light);
                                            }
                                            return std::optional<Lighting>{Lighting{.lights = std::move(held), .scheme = scheme}};
                                        },
                                        light_list_of(*static_cast<const ON_SimpleArray<ON_Geometry*>*>(face.lights)),
                                        enumerator_of<LS_NONE, LS_DEFAULT_LIGHTING, LS_SCENE_LIGHTING, LS_CUSTOM_LIGHTING, LS_AMBIENT_OCCLUSION>(static_cast<ELightingScheme>(face.lighting)));
}

auto space_of(RasmRhinoActiveSpace face) -> std::expected<ON::active_space, Refusal> {
    return require(face >= 0 && static_cast<int>(ON::ActiveSpace(face)) == face, Refusal::Invalid).transform([face] { return ON::ActiveSpace(face); });
}

auto conduit_of(const std::shared_ptr<State>& state, RasmRhinoHandle list, const RasmRhinoConduit& face) -> std::expected<std::unique_ptr<Host>, Refusal> {
    const ON_UUID viewport = std::bit_cast<ON_UUID>(face.viewport);
    return build_from(
        [&state, list](std::optional<const CRhinoViewport&> bound, std::optional<unsigned int> document, std::optional<Lighting> lighting, ON::active_space space, RasmRhinoConduitFlags flags)
            -> std::unique_ptr<Host> {
            return std::make_unique<Conduit>(
                state, list, std::move(lighting), bound, document, space, has_flag(flags, RasmRhinoConduitFlagBitsExclusive), has_flag(flags, RasmRhinoConduitFlagBitsExtents));
        },
        ON_UuidIsNil(viewport) ? std::expected<std::optional<const CRhinoViewport&>, Refusal>{std::nullopt}
                               : present(CRhinoViewport::FromViewportId(viewport), Refusal::Missing).transform([](const CRhinoViewport& found) { return std::optional<const CRhinoViewport&>{found}; }),
        face.document == CRhinoDoc::NullRuntimeSerialNumber ? std::expected<std::optional<unsigned int>, Refusal>{std::nullopt}
                                                            : document_of(face.document).transform([](const CRhinoDoc& document) { return std::optional{document.RuntimeSerialNumber()}; }),
        lighting_of(face),
        space_of(face.space),
        flag_set_of<RasmRhinoConduitFlagBitsExclusive, RasmRhinoConduitFlagBitsExtents>(face.flags));
}

}

auto extents_of(const std::shared_ptr<State>& state) -> std::unique_ptr<CRhinoDisplayConduit> { return std::make_unique<Extents>(state); }

// --- [COMPOSITION] ---------------------------------------------------------------------

extern "C" RasmRhinoStatus rasm_rhino_display_conduit_add(RasmRhinoSession* _Nonnull session, RasmRhinoHandle list, const RasmRhinoConduit* _Nonnull conduit, RasmRhinoHandle* _Nonnull host) noexcept {
    const std::shared_ptr<State>& state = session->display;
    return status_of(state->lists.find(list).and_then([&state, list, conduit](const std::shared_ptr<List>& held) {
        return conduit_of(state, list, *conduit)
            .and_then([&state](std::unique_ptr<Host> made) { return state->hosts.add([&made](RasmRhinoHandle) { return std::move(made); }); })
            .transform([&held](RasmRhinoHandle added) {
                held->hosts.push_back(added);
                return added;
            });
    }),
                     *host);
}

}
