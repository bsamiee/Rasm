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
#include <vector>

#include "rhino/display/lists.h"
#include "rhino/display/lists.hpp"
#include "rhino/display/state.hpp"
#include "rhino/runtime/boundary.hpp"
#include "rhino/runtime/decoding.hpp"
#include "rhino/runtime/handles.hpp"
#include "rhino/runtime/interop.hpp"
#include "rhino/runtime/runtime.h"
#include "rhino/runtime/session.hpp"
#include "rhino/runtime/status.hpp"

namespace rasm::rhino::display {

namespace {

// --- [CONSTANTS] -----------------------------------------------------------------------

static_assert(LS_NONE == 0 && LS_DEFAULT_LIGHTING == 1 && LS_SCENE_LIGHTING == 2 && LS_CUSTOM_LIGHTING == 3 && LS_AMBIENT_OCCLUSION == 4);

// --- [MODELS] --------------------------------------------------------------------------

struct Draw_channel {
    UINT channel;
    Depth depth;
};

struct Bounds_channel {
    UINT channel;
    Host_query shows;
};

struct Lighting {
    ON_ObjectArray<ON_Light> lights;
    ELightingScheme scheme;
};

// --- [TABLES] --------------------------------------------------------------------------

constexpr auto draw_channels = std::to_array<Draw_channel>({
    {.channel = CSupportChannels::SC_POSTDRAWOBJECTS, .depth = Depth::tested},
    {.channel = CSupportChannels::SC_DRAWFOREGROUND, .depth = Depth::front},
});

constexpr auto bounds_channels = std::to_array<Bounds_channel>({
    {.channel = CSupportChannels::SC_CALCBOUNDINGBOX, .shows = &Host::shows},
    {.channel = CSupportChannels::SC_VIEWEXTENTS, .shows = &Host::extends},
});

// --- [SERVICES] ------------------------------------------------------------------------

class Conduit final : public CRhinoDisplayConduit, public Host {
public:
    // --- [LIFETIME]

    Conduit(std::weak_ptr<State> state,
            rasm_rhino_handle list,
            std::optional<Lighting> lighting,
            std::optional<const CRhinoViewport&> viewport,
            std::optional<unsigned int> document,
            ON::active_space space,
            bool exclusive,
            bool extends)
        : CRhinoDisplayConduit{
              std::ranges::fold_left(draw_channels, lighting ? CSupportChannels::SC_SETUPLIGHTING : 0U, [](UINT channels, const Draw_channel& row) { return channels | row.channel; })},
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
        return contain(false, [&] {
            const CRhinoViewport* const viewport = pipeline.GetRhinoVP();
            const auto draw_channel = std::ranges::find(draw_channels, channel, &Draw_channel::channel);
            if (viewport == nullptr || !shows(*viewport)) {
                return true;
            }
            if (channel == CSupportChannels::SC_SETUPLIGHTING && lighting_ && m_pChannelAttrs != nullptr) {
                m_pChannelAttrs->m_eLightingScheme = lighting_->scheme;
                m_pChannelAttrs->m_Lights = lighting_->lights;
            }
            if (const std::shared_ptr<State> state = draw_channel == draw_channels.end() ? nullptr : state_.lock()) {
                if (const auto found = state->lists.find(list())) {
                    draw(*found->get(), *state, pipeline, Selection{.depth = draw_channel->depth}, now);
                }
            }
            return true;
        });
    }
};

class Extents final : public CRhinoDisplayConduit {
public:
    // --- [LIFETIME]

    explicit Extents(State& state)
        : CRhinoDisplayConduit{std::ranges::fold_left(bounds_channels, 0U, [](UINT channels, const Bounds_channel& row) { return channels | row.channel; })}, state_{state} {
        Enable();
    }

private:
    State& state_;

public:
    // --- [CHANNELS]

    auto ExecConduit(CRhinoDisplayPipeline& pipeline, UINT channel, bool&) -> bool override {
        const Clock::time_point now = Clock::now();
        return contain(false, [&] {
            const CRhinoViewport* const viewport = pipeline.GetRhinoVP();
            const auto bounds_channel = std::ranges::find(bounds_channels, channel, &Bounds_channel::channel);
            if (viewport == nullptr || m_pChannelAttrs == nullptr || bounds_channel == bounds_channels.end()) {
                return true;
            }
            auto shown_lists = state_.lists.entries()
                               | std::views::filter([&](const auto entry) { return hosted(state_, entry.handle, *viewport, bounds_channel->shows); })
                               | std::views::transform([](const auto entry) -> List& { return *entry.value.get(); });
            m_pChannelAttrs->m_BoundingBox.Union(std::ranges::fold_left(shown_lists, ON_BoundingBox::EmptyBoundingBox, [viewport, now](ON_BoundingBox joined, List& list) {
                joined.Union(bounds_of(list, *viewport, now));
                return joined;
            }));
            return true;
        });
    }

    // --- [NOTIFICATIONS]

    auto NotifyConduit(EConduitNotifiers notification, CRhinoDisplayPipeline& pipeline) -> void override {
        contain([&] {
            const CRhinoViewport* const viewport = notification == CN_PIPELINEDELETED ? pipeline.GetRhinoVP() : nullptr;
            if (viewport == nullptr) {
                return;
            }
            for (const auto entry : state_.lists.entries()) {
                std::erase_if(entry.value.get()->evaluations, [serial = viewport->RuntimeSerialNumber()](const Evaluation& evaluation) { return evaluation.viewport == serial; });
            }
        });
    }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto lighting_of(const rasm_rhino_conduit& conduit) -> std::expected<std::optional<Lighting>, Refusal> {
    return decode_optional(borrowed(static_cast<const ON_SimpleArray<ON_Geometry*>*>(conduit.lights)), [&conduit](const ON_SimpleArray<ON_Geometry*>& lights) {
        return build_from(
            [](const std::vector<ON_Light>& decoded, ELightingScheme scheme) {
                ON_ObjectArray<ON_Light> held{decoded.size()};
                held.Append(static_cast<int>(decoded.size()), decoded.data());
                return Lighting{.lights = std::move(held), .scheme = scheme};
            },
            light_list_of(lights),
            enumerator_of(static_cast<ELightingScheme>(conduit.lighting)));
    });
}

auto space_of(rasm_rhino_active_space active_space) -> std::expected<ON::active_space, Refusal> {
    const ON::active_space space = ON::ActiveSpace(active_space);
    return std::cmp_equal(std::to_underlying(space), active_space) ? std::expected<ON::active_space, Refusal>{space} : std::unexpected{Refusal::invalid};
}

auto conduit_of(const std::shared_ptr<State>& state, rasm_rhino_handle list, const rasm_rhino_conduit& conduit) -> std::expected<std::unique_ptr<Host>, Refusal> {
    const auto viewport = std::bit_cast<ON_UUID>(conduit.viewport);
    return build_from(
        [&state, list](std::optional<const CRhinoViewport&> bound, std::optional<unsigned int> document, std::optional<Lighting> lighting, ON::active_space space, rasm_rhino_conduit_flags flags)
            -> std::unique_ptr<Host> {
            return std::make_unique<Conduit>(state,
                                             list,
                                             std::move(lighting),
                                             bound,
                                             document,
                                             space,
                                             magic_enum::enum_flags_test(flags, rasm_rhino_conduit_flags_exclusive),
                                             magic_enum::enum_flags_test(flags, rasm_rhino_conduit_flags_extents));
        },
        ON_UuidIsNil(viewport)
            ? require(!magic_enum::enum_flags_test(conduit.flags, rasm_rhino_conduit_flags_exclusive), Refusal::invalid).transform([] { return std::optional<const CRhinoViewport&>{}; })
            : present(CRhinoViewport::FromViewportId(viewport), Refusal::missing).transform([](const CRhinoViewport& found) { return std::optional<const CRhinoViewport&>{found}; }),
        conduit.document == CRhinoDoc::NullRuntimeSerialNumber
            ? std::expected<std::optional<unsigned int>, Refusal>{std::nullopt}
            : rasm::rhino::document_of(conduit.document).transform([](const CRhinoDoc& document) { return std::optional{document.RuntimeSerialNumber()}; }),
        lighting_of(conduit),
        space_of(conduit.space),
        flag_set_of(conduit.flags));
}

auto add_conduit(const std::shared_ptr<State>& state, rasm_rhino_handle list, const rasm_rhino_conduit& spec) -> std::expected<rasm_rhino_handle, Refusal> {
    return state->lists.find(list).and_then(
        [&state, list, &spec](const std::shared_ptr<List>&) { return add_host(*state, [&state, list, &spec](rasm_rhino_handle) { return conduit_of(state, list, spec); }); });
}

}

auto extents_of(State& state) -> std::unique_ptr<CRhinoDisplayConduit> { return std::make_unique<Extents>(state); }

// --- [COMPOSITION] ---------------------------------------------------------------------

extern "C" rasm_rhino_status rasm_rhino_display_conduit_add(rasm_rhino_session* session, rasm_rhino_handle list, const rasm_rhino_conduit* conduit, rasm_rhino_handle* host) noexcept {
    return boundary(borrowed(host), [session, list, conduit] {
        return build_from(
            [list](rasm_rhino_session& held, const rasm_rhino_conduit& spec) { return add_conduit(held.display, list, spec); }, present(session, Refusal::invalid), present(conduit, Refusal::invalid));
    });
}

}
