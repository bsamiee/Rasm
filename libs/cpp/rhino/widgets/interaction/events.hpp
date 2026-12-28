#pragma once

#include <magic_enum/magic_enum_flags.hpp>

#include <algorithm>
#include <bit>
#include <concepts>
#include <cstdint>
#include <expected>
#include <functional>
#include <optional>
#include <span>

#include "data/outcomes/borrowed.hpp"
#include "rhino/errors.hpp"
#include "rhino/identities.h"
#include "rhino/widgets/lists.h"
#include "rhino/widgets/lists/lists.hpp"
#include "rhino/widgets/lists/scenes.hpp"
#include "rhino/widgets/lists/states.hpp"
#include "rhino/widgets/styles/transitions.hpp"

namespace rhino::widgets {

// --- [TYPES] ---------------------------------------------------------------------------

struct Edit_sample;

struct Event {
    ON_Xform xform{ON_Xform::IdentityTransformation};
    ON_3dPoint point{ON_3dPoint::Origin};
    std::span<const std::uint16_t> text{};
    std::optional<CRhinoObject*&> replacement{};
    rhino_object object{};
    rhino_component_index component{std::bit_cast<rhino_component_index>(ON_COMPONENT_INDEX::UnsetComponentIndex)};
    std::uint32_t edit{};
    rhino_display_event_kind kind;
    ON_UUID viewport{};
    std::optional<const rhino_grip_replacement&> grip_replacement{};
    std::optional<std::uint32_t> part{};

    std::optional<rhino_display_contact> contact{};
    std::optional<std::uint64_t> definition{};

    static auto in(rhino_display_event_kind kind, std::optional<const CRhinoViewport&> view, ON_3dPoint point = ON_3dPoint::Origin, std::uint32_t edit = {}, std::optional<std::uint32_t> part = {})
        -> Event {
        return {
            .point = point,
            .object = {.document = view.transform(&CRhinoViewport::DocumentRuntimeSerialNumber).value_or(CRhinoDoc::NullRuntimeSerialNumber), .id = {}},
            .edit = edit,
            .kind = kind,
            .viewport = view.transform(&CRhinoViewport::ViewportId).value_or(ON_nil_uuid),
            .part = part
        };
    }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto result_of(const std::expected<void, values::Rhino_error>& outcome) noexcept -> CRhinoCommand::result;

constexpr auto refusal_of(CRhinoCommand::result ended) noexcept -> values::Rhino_error { return ended == CRhinoCommand::failure ? values::Rhino_error::failed : values::Rhino_error::declined; }

// --- [DELIVERY]

auto notify(const List& list, const Event& event, std::optional<const Edit_sample&> sample = {}) -> void;

auto raise(const List& list, const Event& event, std::optional<const Edit_sample&> sample = {}, std::span<double> resolved = {}) -> std::expected<void, values::Rhino_error>;

auto scrub(const List& list, std::uint32_t part, double initial, const ON_2dVector& delta, const ON_2dVector& axis, const CRhinoViewport& viewport, const rhino_display_contact& contact)
    -> std::expected<double, values::Rhino_error>;

template <std::invocable<Interaction&> Change>
auto interact(List& list, Clock::time_point now, Change change) -> void {
    const auto changed = [&] -> std::optional<Interaction> {
        Interaction next = list.interaction;
        std::invoke(change, next);
        return next == list.interaction ? std::nullopt : std::optional{next};
    };
    std::ranges::for_each(changed(), [&](const Interaction& next) {
        const auto prior = list.interaction;
        const auto entered = [&](rhino_display_event_kind kind, auto part, auto viewport) -> std::optional<Event> {
            const auto& current = list.interaction;
            const bool moved = prior.*part != next.*part || prior.*viewport != next.*viewport;
            const bool retained = current.*part == next.*part && current.*viewport == next.*viewport;
            const bool observed = moved && retained && magic_enum::enum_flags_test(list.rows->presence, rhino_presence_flags_observe);
            const auto serial = next.*part ? next.*viewport : prior.*viewport;
            return observed ? std::optional{Event::in(kind, data::outcomes::borrowed<const CRhinoViewport>(CRhinoViewport::FromRuntimeSerialNumber(serial)))} : std::nullopt;
        };
        const auto announce = [&list](const Event& event) { notify(list, event); };
        enter(list, next, now);
        std::ranges::for_each(entered(rhino_display_event_kind_hovered, &Interaction::hovered, &Interaction::hover_viewport), announce);
        std::ranges::for_each(entered(rhino_display_event_kind_focused, &Interaction::focused, &Interaction::focus_viewport), announce);
        redraw(list);
    });
}

}
