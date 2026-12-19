#include <algorithm>
#include <bit>
#include <cmath>
#include <cstdint>
#include <expected>
#include <limits>
#include <memory>
#include <optional>
#include <ranges>
#include <span>
#include <utility>
#include <vector>

#include "rhino/interactive/gestures/solvers.hpp"
#include "rhino/interactive/gestures/transforms.hpp"
#include "rhino/interactive/lists.h"
#include "rhino/interactive/scene/evaluations.hpp"
#include "rhino/interactive/scene/model.hpp"
#include "rhino/values/arguments.hpp"
#include "rhino/values/boundary.hpp"
#include "rhino/values/errors.hpp"
#include "rhino/values/geometry.h"
#include "rhino/values/geometry.hpp"

namespace rhino::interactive::gestures {

// --- [EVENTS]

namespace {

auto component_of(const scene::List& list, const Event& event) -> std::optional<std::uint32_t> {
    const bool reports_hover = event.kind == rhino_display_event_kind_hovered || event.kind == rhino_display_event_kind_adopted;
    return reports_hover ? list.interaction.hovered : list.interaction.held().and_then([&list](std::uint32_t part) { return step_of(list, part); });
}

auto encode(const Event& event, std::optional<std::uint32_t> held, std::span<const double> values = {}, std::span<const std::uint32_t> components = {}, std::optional<double&> scrubbed = {})
    -> rhino_display_event {
    return {
        .values = values.data(),
        .text = {.units = event.text.data(), .count = event.text.size()},
        .replacement = event.replacement ? &*event.replacement : nullptr,
        .value_count = values.size(),
        .xform = std::bit_cast<rhino_xform>(event.xform),
        .point = std::bit_cast<rhino_point>(event.point),
        .object = event.object,
        .component = event.component,
        .edit = event.edit,
        .kind = event.kind,
        .held = held.value_or(components.size() == 1U ? components.front() : std::numeric_limits<std::uint32_t>::max()),
        .parts = components.data(),
        .part_count = components.size(),
        .scrubbed = scrubbed ? &*scrubbed : nullptr
    };
}

auto release(Holding& held, scene::Clock::time_point now) -> void {
    held.lowering.stop();
    interact(*held.list, now, [part = held.part()](scene::Interaction& next) {
        next.pressed = next.pressed.and_then([part](const auto& press) { return press.part == part ? std::nullopt : std::optional{press}; });
    });
    scene::settle(*held.list, now);
}

}

auto raise(const scene::List& list, const Event& event) -> std::expected<void, values::Rhino_error> {
    const bool writes = event.kind == rhino_display_event_kind_moved || event.kind == rhino_display_event_kind_dropped;
    const auto editing = writes ? list.editing.lock() : nullptr;
    const auto components = editing ? editing->components | std::views::filter([&list](std::uint32_t component) { return !scene::is_locked(*list.rows, component); }) | std::ranges::to<std::vector>()
                                    : std::vector<std::uint32_t>{};
    const auto values = components | std::views::transform([&list](std::uint32_t component) { return list.values[component].current; }) | std::ranges::to<std::vector>();
    return list.registration.ask(encode(event, component_of(list, event), values, components));
}

auto scrub(const scene::List& list, std::uint32_t part, double initial, const ON_2dVector& delta, const ON_2dVector& axis) -> std::expected<double, values::Rhino_error> {
    double value = initial;
    const Event event{.point = ON_3dPoint{initial, delta * axis, std::fabs((delta.x * axis.y) - (delta.y * axis.x))}, .kind = rhino_display_event_kind_scrub};
    return list.registration.ask(encode(event, part, {}, {}, value)).and_then([&value] { return values::valid(value); });
}

auto notify(const scene::List& list, const Event& event) -> void { list.registration.notify(encode(event, component_of(list, event))); }

auto result_of(const std::expected<void, values::Rhino_error>& outcome) noexcept -> CRhinoCommand::result {
    return outcome ? CRhinoCommand::success : outcome.error() == values::Rhino_error::declined ? CRhinoCommand::cancel : CRhinoCommand::failure;
}

auto Cancel_hold::operator()(Holding* held) const noexcept -> void {
    const std::unique_ptr<Holding> owned{held};
    const auto now = scene::Clock::now();
    values::contain([&] {
        scene::restore(*owned->list);
        notify(*owned->list, {.object = {.document = owned->document, .id = {}}, .kind = rhino_display_event_kind_canceled});
        scene::redraw(*owned->list);
    });
    values::contain([&] { release(*owned, now); });
}

auto drop(Hold held, scene::Clock::time_point now, std::optional<void*&> replacement) -> std::expected<void, values::Rhino_error> {
    return raise(*held->list, {.replacement = replacement, .object = {.document = held->document, .id = {}}, .kind = rhino_display_event_kind_dropped}).transform([&] {
        scene::hold(*held->list);
        dismiss(std::move(held), now);
    });
}

auto dismiss(Hold held, scene::Clock::time_point now) -> void {
    const std::unique_ptr<Holding> owned{held.release()};
    std::ranges::for_each(values::borrowed(owned.get()), [now](Holding& ended) { release(ended, now); });
}

}
