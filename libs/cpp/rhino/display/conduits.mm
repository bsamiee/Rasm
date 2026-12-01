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

using HostQuery = auto (Host::*)(const CRhinoViewport&) const -> bool;

// --- [CONSTANTS] -----------------------------------------------------------------------

static_assert(LS_NONE == 0 && LS_DEFAULT_LIGHTING == 1 && LS_SCENE_LIGHTING == 2 && LS_CUSTOM_LIGHTING == 3 && LS_AMBIENT_OCCLUSION == 4);

// --- [MODELS] --------------------------------------------------------------------------

struct DrawChannel {
    UINT channel;
    Depth depth;
};

struct BoundsChannel {
    UINT channel;
    HostQuery shows;
};

struct Lighting {
    ON_ObjectArray<ON_Light> lights;
    ELightingScheme scheme;
};

// --- [TABLES] --------------------------------------------------------------------------

constexpr auto draw_channels = std::to_array<DrawChannel>({
    {.channel = CSupportChannels::SC_POSTDRAWOBJECTS, .depth = Depth::Tested},
    {.channel = CSupportChannels::SC_DRAWFOREGROUND, .depth = Depth::Front},
});

constexpr auto bounds_channels = std::to_array<BoundsChannel>({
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
        : CRhinoDisplayConduit{std::ranges::fold_left(draw_channels, lighting ? CSupportChannels::SC_SETUPLIGHTING : 0U, [](UINT channels, const DrawChannel& row) { return channels | row.channel; })},
          Host{list},
          state_{std::move(state)},
          lighting_{std::move(lighting)},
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

private:
    std::weak_ptr<State> state_;
    std::optional<Lighting> lighting_;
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
        const Clock::time_point now = Clock::now();
        const CRhinoViewport* const viewport = pipeline.GetRhinoVP();
        const std::shared_ptr<State> state = state_.lock();
        const auto draw_channel = std::ranges::find(draw_channels, channel, &DrawChannel::channel);
        if (viewport == nullptr || !shows(*viewport)) {
            return true;
        }
        if (channel == CSupportChannels::SC_SETUPLIGHTING && lighting_ && m_pChannelAttrs != nullptr) {
            m_pChannelAttrs->m_eLightingScheme = lighting_->scheme;
            m_pChannelAttrs->m_Lights = lighting_->lights;
        }
        if (state != nullptr && draw_channel != draw_channels.end()) {
            if (const auto found = state->lists.find(list())) {
                List& list = *found->get();
                draw(list,
                     *state,
                     pipeline,
                     {.port = std::nullopt, .inputs = std::nullopt, .parts = {.first = 0U, .count = static_cast<std::uint32_t>(list.rows.parts.size())}, .depth = draw_channel->depth},
                     now);
            }
        }
        return true;
    }
};

class Extents final : public CRhinoDisplayConduit {
public:
    // --- [LIFETIME]

    explicit Extents(std::weak_ptr<State> state)
        : CRhinoDisplayConduit{std::ranges::fold_left(bounds_channels, 0U, [](UINT channels, const BoundsChannel& row) { return channels | row.channel; })}, state_{std::move(state)} {
        Enable();
    }

private:
    std::weak_ptr<State> state_;

public:
    // --- [CHANNELS]

    auto ExecConduit(CRhinoDisplayPipeline& pipeline, UINT channel, bool&) -> bool override {
        const Clock::time_point now = Clock::now();
        const std::shared_ptr<State> state = state_.lock();
        const CRhinoViewport* const viewport = pipeline.GetRhinoVP();
        const auto bounds_channel = std::ranges::find(bounds_channels, channel, &BoundsChannel::channel);
        if (state != nullptr && viewport != nullptr && m_pChannelAttrs != nullptr && bounds_channel != bounds_channels.end()) {
            m_pChannelAttrs->m_BoundingBox.Union(std::ranges::fold_left(state->lists.entries() | std::views::filter([&](const auto entry) {
                                                                            return std::ranges::any_of(hosts_of(*state, entry.handle), [&](const auto host) {
                                                                                return std::invoke(bounds_channel->shows, *host.value.get(), *viewport);
                                                                            });
                                                                        }) | std::views::transform([](const auto entry) -> List& { return *entry.value.get(); }),
                                                                        ON_BoundingBox::EmptyBoundingBox,
                                                                        [viewport, now](ON_BoundingBox joined, List& list) {
                                                                            joined.Union(bounds_of(list, *viewport, now));
                                                                            return joined;
                                                                        }));
        }
        return true;
    }

    // --- [NOTIFICATIONS]

    auto NotifyConduit(EConduitNotifiers notification, CRhinoDisplayPipeline& pipeline) -> void override {
        const std::shared_ptr<State> state = state_.lock();
        const CRhinoViewport* const viewport = pipeline.GetRhinoVP();
        if (state != nullptr && viewport != nullptr && ends(notification)) {
            for (const auto entry : state->lists.entries()) {
                std::erase_if(entry.value.get()->evaluations, [serial = viewport->RuntimeSerialNumber()](const Evaluation& evaluation) { return evaluation.viewport == serial; });
            }
        }
    }

private:
    static constexpr auto ends(EConduitNotifiers notification) noexcept -> bool {
        switch (notification) {
        case CN_PIPELINEDELETED:
            return true;
        case CN_PIPELINEADDED:
        case CN_PIPELINECLONED:
        case CN_PIPELINEOPENED:
        case CN_PIPELINECLOSED:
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

auto lighting_of(const RasmRhinoConduit& conduit) -> std::expected<std::optional<Lighting>, Refusal> {
    return conduit.lights == nullptr ? std::expected<std::optional<Lighting>, Refusal>{std::nullopt}
                                     : build_from(
                                           [](const std::vector<ON_Light>& lights, ELightingScheme scheme) {
                                               ON_ObjectArray<ON_Light> held{lights.size()};
                                               held.Append(static_cast<int>(lights.size()), lights.data());
                                               return std::optional<Lighting>{Lighting{.lights = std::move(held), .scheme = scheme}};
                                           },
                                           light_list_of(*static_cast<const ON_SimpleArray<ON_Geometry*>*>(conduit.lights)),
                                           enumerator_of<LS_NONE, LS_DEFAULT_LIGHTING, LS_SCENE_LIGHTING, LS_CUSTOM_LIGHTING, LS_AMBIENT_OCCLUSION>(static_cast<ELightingScheme>(conduit.lighting)));
}

auto space_of(RasmRhinoActiveSpace active_space) -> std::expected<ON::active_space, Refusal> {
    const ON::active_space space = ON::ActiveSpace(active_space);
    return std::cmp_equal(std::to_underlying(space), active_space) ? std::expected<ON::active_space, Refusal>{space} : std::unexpected{Refusal::Invalid};
}

auto conduit_of(const std::shared_ptr<State>& state, RasmRhinoHandle list, const RasmRhinoConduit& conduit) -> std::expected<std::unique_ptr<Host>, Refusal> {
    const auto viewport = std::bit_cast<ON_UUID>(conduit.viewport);
    return build_from(
        [&state, list](std::optional<const CRhinoViewport&> bound, std::optional<unsigned int> document, std::optional<Lighting> lighting, ON::active_space space, RasmRhinoConduitFlags flags)
            -> std::unique_ptr<Host> {
            return std::make_unique<Conduit>(
                state, list, std::move(lighting), bound, document, space, has_flag(flags, RasmRhinoConduitFlagBitsExclusive), has_flag(flags, RasmRhinoConduitFlagBitsExtents));
        },
        ON_UuidIsNil(viewport) ? require(!has_flag(conduit.flags, RasmRhinoConduitFlagBitsExclusive), Refusal::Invalid).transform([] { return std::optional<const CRhinoViewport&>{}; })
                               : present(CRhinoViewport::FromViewportId(viewport), Refusal::Missing).transform([](const CRhinoViewport& found) { return std::optional<const CRhinoViewport&>{found}; }),
        conduit.document == CRhinoDoc::NullRuntimeSerialNumber ? std::expected<std::optional<unsigned int>, Refusal>{std::nullopt}
                                                               : document_of(conduit.document).transform([](const CRhinoDoc& document) { return std::optional{document.RuntimeSerialNumber()}; }),
        lighting_of(conduit),
        space_of(conduit.space),
        flag_set_of<RasmRhinoConduitFlagBitsExclusive, RasmRhinoConduitFlagBitsExtents>(conduit.flags));
}

}

auto extents_of(const std::shared_ptr<State>& state) -> std::unique_ptr<CRhinoDisplayConduit> { return std::make_unique<Extents>(state); }

// --- [COMPOSITION] ---------------------------------------------------------------------

extern "C" RasmRhinoStatus rasm_rhino_display_conduit_add(RasmRhinoSession* _Nonnull session, RasmRhinoHandle list, const RasmRhinoConduit* _Nonnull conduit, RasmRhinoHandle* _Nonnull host) noexcept {
    const std::shared_ptr<State>& state = session->display;
    return status_of(state->lists.find(list).and_then(
                         [&state, list, conduit](const std::shared_ptr<List>&) { return state->hosts.add([&state, list, conduit](RasmRhinoHandle) { return conduit_of(state, list, *conduit); }); }),
                     *host);
}

}
