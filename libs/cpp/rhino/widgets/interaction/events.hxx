#pragma once

#include <algorithm>
#include <bit>
#include <concepts>
#include <cstdint>
#include <expected>
#include <flat_set>
#include <functional>
#include <limits>
#include <memory>
#include <optional>
#include <span>
#include <vector>

#include <boost/scope/scope_exit.hpp>
#include <boost/scope/unique_resource.hpp>
#include <dispatch/dispatch.h>

#include "data/outcomes/borrowed.hxx"
#include "rhino/errors.hxx"
#include "rhino/identities.h"
#include "rhino/viewport/displays.hxx"
#include "rhino/widgets/drawing/styles.hxx"
#include "rhino/widgets/hosts/scenes.hxx"
#include "rhino/widgets/lists/display_lists.h"
#include "rhino/widgets/lists/display_lists.hxx"
#include "rhino/widgets/lists/motions.hxx"

namespace rhino::widgets {

// --- [VALUES] --------------------------------------------------------------------------

inline constexpr auto no_part = std::numeric_limits<std::uint32_t>::max();

// --- [TYPES] ---------------------------------------------------------------------------

struct Authority;

// --- [CAPTURES]

struct Edit_sample {
    std::vector<std::uint32_t> components;
    std::vector<double> requested;
    std::vector<double> values;
    rhino_display_contact contact{};

    static auto capture(const List& list, std::vector<std::uint32_t> columns, rhino_display_contact pointer) -> std::shared_ptr<const Edit_sample>;

    auto apply(List& list) const noexcept -> void;
};

class Lowering {
public:
    Lowering(List& list, std::span<const std::uint32_t> components, std::optional<std::uint32_t> part);

    Lowering(Lowering&&) = delete;
    auto operator=(Lowering&&) -> Lowering& = delete;
    ~Lowering();

    auto mark(Clock::time_point at, const std::shared_ptr<const Edit_sample>& sample, const std::shared_ptr<Authority>& authority) -> void;

    auto stop() noexcept -> void;

private:
    struct Feedback {
        std::shared_ptr<const Edit_sample> sample;
        std::shared_ptr<Authority> capture;
        std::uint64_t version;
        Clock::time_point at;

        auto deliver() const -> void;
    };

    struct Cancel_source {
        auto operator()(dispatch_source_t source) const noexcept -> void { dispatch_source_cancel(source); }
    };

    std::span<const std::uint32_t> components_;
    std::optional<std::uint64_t> part_;
    std::shared_ptr<Active_edit> edit_;
    std::shared_ptr<std::optional<Feedback>> pending_;
    boost::scope::unique_resource<dispatch_source_t, Cancel_source> source_;
};

struct Authority final {
    Clock::time_point at;
    std::optional<CRhinoGet&> getter{};
    std::uint64_t getter_generation{};
    std::uint64_t sample_version{};
    std::uint64_t editing{};
    std::weak_ptr<List> list;
    std::shared_ptr<Authority> primary{};
    std::vector<std::uint32_t> claimed{};
    std::flat_set<std::uint32_t> superseded_columns{};
    std::vector<Snap_track> snap_tracks{};
    rhino_display_contact contact;
    std::uint32_t document;
    bool revoked{};
    bool finished{};
    bool announced{};
    bool superseded_press{};

    auto target() const -> std::shared_ptr<List>;
    auto part(const List& source) const -> std::optional<std::uint32_t>;

    auto active() const -> bool { return target() != nullptr; }

    auto canceled(const List& source) const -> void;
    auto retarget(std::uint32_t part) -> void;
    auto announce() -> void;
    auto claim(std::span<const std::uint32_t> columns) -> void;
    auto finish() noexcept -> bool;
    auto revoke() -> void;
};

struct Unbind_getter {
    std::shared_ptr<Authority> authority;
    std::uint64_t generation;

    auto operator()() const noexcept -> void;
};

// --- [EVENTS]

struct Event {
    ON_Xform xform{ON_Xform::IdentityTransformation};
    ON_3dPoint point{ON_3dPoint::Origin};
    std::optional<CRhinoObject*&> replacement{};
    rhino_object object{};
    rhino_component_index component{std::bit_cast<rhino_component_index>(ON_COMPONENT_INDEX::UnsetComponentIndex)};
    std::uint32_t edit{};
    rhino_display_event_kind kind;
    ON_UUID viewport{};
    std::optional<const rhino_grip_replacement&> grip_replacement{};
    std::optional<std::uint32_t> held{};
    std::optional<rhino_display_contact> contact{};
    std::optional<std::uint64_t> definition{};

    static auto in(rhino_display_event_kind kind, std::optional<const CRhinoViewport&> view, std::optional<std::uint32_t> part, ON_3dPoint point = ON_3dPoint::Origin, std::uint32_t edit = {})
        -> Event {
        return {
            .point = point,
            .object = {.document = view.transform(&CRhinoViewport::DocumentRuntimeSerialNumber).value_or(CRhinoDoc::NullRuntimeSerialNumber), .id = {}},
            .edit = edit,
            .kind = kind,
            .viewport = view.transform(&CRhinoViewport::ViewportId).value_or(ON_nil_uuid),
            .held = part.value_or(no_part)
        };
    }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [CAPTURES]

inline auto contact_of(std::uint64_t definition, std::optional<std::uint32_t> part, const rhino_display_pointer& origin, std::uint64_t hold = {}) -> rhino_display_contact {
    return {.hold = hold, .definition = definition, .origin = origin, .sampled = origin, .part = part.value_or(no_part), .reserved = 0U};
}

inline auto can_acquire(const std::shared_ptr<Authority>& authority, const std::shared_ptr<List>& list, std::uint32_t document) -> bool {
    return !authority || (authority->document == document && authority->target() == list);
}

auto acquire(const std::shared_ptr<List>& list, std::optional<std::uint32_t> part, std::uint32_t document, Clock::time_point now, rhino_display_pointer origin) -> std::shared_ptr<Authority>;

auto authority_for(const List& list, std::uint64_t hold) -> std::optional<std::shared_ptr<Authority>>;

auto bind_getter(const std::shared_ptr<Authority>& authority, CRhinoGet& getter) -> boost::scope::scope_exit<Unbind_getter>;

// --- [OUTCOMES]

auto result_of(const std::expected<void, values::Rhino_error>& outcome) noexcept -> CRhinoCommand::result;

constexpr auto refusal_of(CRhinoCommand::result ended) noexcept -> values::Rhino_error { return ended == CRhinoCommand::failure ? values::Rhino_error::failed : values::Rhino_error::declined; }

// --- [DELIVERY]

auto notify(const List& list, const Event& event, std::optional<const Edit_sample&> sample = {}) -> void;

auto raise(const List& list, const Event& event, std::optional<const Edit_sample&> sample = {}, std::span<double> resolved = {}) -> std::expected<void, values::Rhino_error>;

auto scrub(const List& list, std::uint32_t part, double initial, const ON_2dVector& delta, const ON_2dVector& axis, const CRhinoViewport& viewport, const rhino_display_contact& contact)
    -> std::expected<double, values::Rhino_error>;

template <std::invocable<Interaction&> Change>
auto interact(List& list, Clock::time_point now, Change change) -> void {
    const auto prior = list.interaction;
    auto proposed = prior;
    std::invoke(change, proposed);
    const auto changed = data::outcomes::borrowed(proposed == prior ? nullptr : &proposed);
    std::ranges::for_each(changed, [&](const Interaction& next) {
        const auto entered = [&](rhino_display_event_kind kind, Interaction::Target Interaction::* target) -> std::optional<Event> {
            const auto& before = prior.*target;
            const auto& after = next.*target;
            const auto serial = after.part ? after.viewport : before.viewport;
            return before != after && list.interaction.*target == after ? std::optional{Event::in(kind, viewport::viewport_of(serial), after.part)} : std::nullopt;
        };
        const auto announce = [&list](const Event& event) { notify(list, event); };
        enter(list, next, now);
        std::ranges::for_each(entered(rhino_display_event_kind_hovered, &Interaction::hovered), announce);
        std::ranges::for_each(entered(rhino_display_event_kind_focused, &Interaction::focused), announce);
        redraw(list);
    });
}

}
