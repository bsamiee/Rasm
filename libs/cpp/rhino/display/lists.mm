#if !__has_feature(objc_arc)
#error "Objective-C++ sources compile with -fobjc-arc"
#endif

#include "rhino/display/lists.h"

#include <algorithm>
#include <array>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <memory>
#include <optional>
#include <ranges>
#include <span>
#include <utility>
#include <vector>

#include "rhino/display/lists.hpp"
#include "rhino/display/state.hpp"
#include "rhino/runtime/boundary.hpp"
#include "rhino/runtime/callbacks.hpp"
#include "rhino/runtime/handles.hpp"
#include "rhino/runtime/main_thread.hpp"
#include "rhino/runtime/runtime.h"
#include "rhino/runtime/session.hpp"
#include "rhino/runtime/status.hpp"

namespace rasm::rhino::display {

// --- [SERVICES] ------------------------------------------------------------------------

Host::~Host() = default;

namespace {

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [VALUES]

auto keeps(const Rows& live, const Rows& next, std::uint32_t held) -> bool {
    if (held >= next.parts.size()) {
        return false;
    }
    const rasm_rhino_part& prior = live.parts[held];
    const rasm_rhino_part& part = next.parts[held];
    const auto motions = [](const Rows& rows, const rasm_rhino_input& input) { return slice(rows.motions, rows.drags[input.drag].motions); };
    const auto motion = [](const rasm_rhino_motion& from, const rasm_rhino_motion& to) { return from.kind == to.kind && from.axes == to.axes && identical(from.components, to.components); };
    return prior.input.kind == part.input.kind && identical(prior.step, part.step) && live.facts[held].writes == next.facts[held].writes
           && (prior.input.kind != rasm_rhino_input_kind_hold || std::ranges::equal(motions(live, prior.input), motions(next, part.input), motion));
}

auto values_of(std::span<const Value> live, std::span<const double> values, std::optional<std::span<const std::uint32_t>> writes) -> std::vector<Value> {
    const auto defined = [live, shaped = live.size() == values.size(), writes](const auto& row) -> Value {
        const auto& [index, value] = row;
        if (writes && std::ranges::binary_search(*writes, index)) {
            return live[index];
        }
        if (!shaped) {
            return {.current = value, .initial = value, .requested = value, .from = value};
        }
        const Value& shown = live[index];
        const bool targeted = identical(shown.requested, value);
        return {
            .current = targeted ? shown.current : value,
            .initial = writes ? shown.initial : value,
            .requested = value,
            .from = targeted ? shown.from : value,
            .changed = targeted ? shown.changed : Clock::time_point{},
            .transition = targeted ? shown.transition : rasm_rhino_transition{},
        };
    };
    return std::views::zip(std::views::iota(0U), values) | std::views::transform(defined) | std::ranges::to<std::vector>();
}

// --- [ENDINGS]

auto take_host(State& state, rasm_rhino_handle handle) -> std::expected<std::unique_ptr<Host>, Refusal> {
    return state.hosts.take(handle).transform([](std::unique_ptr<Host> taken) noexcept {
        redraw(*taken);
        return taken;
    });
}

auto take_list(State& state, rasm_rhino_handle handle) -> std::expected<std::shared_ptr<List>, Refusal> {
    const std::vector<rasm_rhino_handle> hosts = hosts_of(state, handle) | std::views::transform([](const auto host) { return host.handle; }) | std::ranges::to<std::vector>();
    return state.lists.take(handle).transform([&state, &hosts](std::shared_ptr<List> taken) {
        for (const rasm_rhino_handle host : hosts) {
            if (!take_host(state, host).transform(&Protected_region::end<Host>)) {
                __builtin_verbose_trap("rasm-rhino", "listed host left its pool before its list");
            }
        }
        return taken;
    });
}

}

// --- [DECODING]

auto transition_of(const rasm_rhino_transition& transition) -> std::expected<rasm_rhino_transition, Refusal> {
    const auto unit = [](double value) { return value >= 0.0 && value <= 1.0; };
    return require(std::isfinite(transition.seconds) && transition.seconds >= 0.0 && unit(transition.x1) && unit(transition.x2) && std::isfinite(transition.y1) && std::isfinite(transition.y2),
                   Refusal::invalid)
        .transform([&transition] { return transition; });
}

auto same(const Rows& rows, const rasm_rhino_motion& left, const rasm_rhino_motion& right) -> bool {
    const auto operation = [](const rasm_rhino_operation& from, const rasm_rhino_operation& to) {
        return from.kind == to.kind && from.component == to.component && from.axis == to.axis && identical(from.constant, to.constant);
    };
    const auto scalar = [&rows, operation](const rasm_rhino_scalar& from, const rasm_rhino_scalar& to) {
        return identical(from.constant, to.constant) && std::ranges::equal(slice(rows.operations, from.program), slice(rows.operations, to.program), operation);
    };
    const auto scalars = [&rows, scalar](rasm_rhino_range from, rasm_rhino_range to) { return std::ranges::equal(slice(rows.scalars, from), slice(rows.scalars, to), scalar); };
    const auto origin = [](const rasm_rhino_motion& motion) { return std::array{motion.origin.x, motion.origin.y, motion.origin.z}; };
    const auto rail = [&](const rasm_rhino_rail& from, const rasm_rhino_rail& to) {
        return from.degree == to.degree && from.flags == to.flags && scalar(from.from, to.from) && scalar(from.to, to.to) && scalars(from.places, to.places)
               && (from.places.count != 0U || rows.geometries[from.geometry] == rows.geometries[to.geometry]);
    };
    return left.kind == right.kind && left.axes == right.axes && left.flags == right.flags && identical(left.components, right.components) && identical(left.plane, right.plane)
           && std::ranges::equal(origin(left), origin(right), scalar) && scalars(left.spans, right.spans)
           && (left.kind != rasm_rhino_motion_kind_along || rail(rows.rails[left.rail], rows.rails[right.rail]));
}

auto decode(const Pool<Image>& images, const rasm_rhino_display_list& list, std::optional<const Rows&> prior) -> std::expected<Rows, Refusal> {
    return validate_list_rows(images, list, prior).and_then(prepare_list_parts);
}

auto define(List& list, Rows rows) -> void {
    const std::optional<std::uint32_t> held = list.interaction.held();
    if (held && !keeps(list.rows, rows, *held)) {
        list.pending = std::move(rows);
        return;
    }
    const auto remaining = [count = rows.parts.size()](std::optional<std::uint32_t> part) {
        return part.and_then([count](std::uint32_t at) { return at < count ? std::optional{at} : std::nullopt; });
    };
    std::vector<Value> next_values = values_of(list.values, rows.values, held.transform([&list](std::uint32_t part) { return std::span<const std::uint32_t>{list.rows.facts[part].writes}; }));
    std::vector<Change> next_changes = list.changes;
    next_changes.resize(rows.parts.size());
    std::vector<Mark_state> next_marked = list.marked;
    next_marked.resize(rows.parts.size());
    auto [keys, svgs] = std::move(list.images).extract();
    const auto entries = std::views::zip(keys, svgs);
    const auto stale = std::ranges::remove_if(entries, [&rows](const auto& entry) {
        const auto& [key, svg] = entry;
        const auto text = rows.strings.find(key);
        return text == rows.strings.end() || svg.text != text->second;
    });
    const std::ptrdiff_t kept = std::ranges::distance(entries.begin(), stale.begin());
    keys.erase(std::ranges::next(keys.begin(), kept), keys.end());
    svgs.erase(std::ranges::next(svgs.begin(), kept), svgs.end());
    list.images.replace(std::move(keys), std::move(svgs));
    std::erase_if(list.evaluations, [&rows](const Evaluation& evaluation) {
        return evaluation.placements.size() != rows.parts.size() || evaluation.results.size() != rows.programs.size() || evaluation.built.size() != rows.primitives.size()
               || evaluation.stack.size() < rows.stack;
    });
    list.values = std::move(next_values);
    list.changes = std::move(next_changes);
    list.marked = std::move(next_marked);
    list.interaction.hovered = remaining(list.interaction.hovered);
    list.interaction.focused = remaining(list.interaction.focused);
    list.rows = std::move(rows);
    list.pending.reset();
    list.revision += 1U;
    list.defined += 1U;
    if (const std::shared_ptr<const State> state = list.state.lock()) {
        for (const auto host : hosts_of(*state, list.handle)) {
            host.value.get()->redefined();
        }
    }
}

auto access_of(const std::weak_ptr<State>& display, rasm_rhino_handle list) -> std::optional<List_access> {
    std::shared_ptr<State> state = display.lock();
    const auto found = state == nullptr ? std::unexpected{Refusal::missing} : state->lists.find(list);
    return found ? std::optional{List_access{.state = std::move(state), .list = found->get()}} : std::nullopt;
}

auto release(State& state, rasm_rhino_handle handle) -> std::expected<void, Refusal> {
    if (handle.pool == state.lists.serial()) {
        return take_list(state, handle).transform(&Protected_region::end<List>);
    }
    if (handle.pool == state.hosts.serial()) {
        return take_host(state, handle).transform(&Protected_region::end<Host>);
    }
    if (handle.pool == state.images.serial()) {
        return state.images.remove(handle);
    }
    return std::unexpected{Refusal::mismatched};
}

namespace {

struct Prepared_list {
    Rows rows;
    std::unique_ptr<CRhinoDisplayConduit> extents;
};

auto add_list(const std::shared_ptr<State>& state, const rasm_rhino_display_list& spec, rasm_rhino_display_callbacks callbacks) -> std::expected<rasm_rhino_handle, Refusal> {
    return decode(state->images, spec, std::nullopt)
        .transform([&state](Rows rows) { return Prepared_list{.rows = std::move(rows), .extents = state->extents ? nullptr : extents_of(*state)}; })
        .and_then([&state, callbacks](Prepared_list prepared) {
            return state->lists
                .add([&prepared, &state, callbacks](rasm_rhino_handle added) -> std::expected<std::shared_ptr<List>, Refusal> {
                    std::expected<std::shared_ptr<List>, Refusal> made{std::in_place, std::make_shared<List>(List{.registration = Registration{callbacks}, .state = state, .handle = added})};
                    define(**made, std::move(prepared.rows));
                    (*made)->registration.adopt();
                    return made;
                })
                .transform([&state, &prepared](rasm_rhino_handle added) noexcept {
                    if (!state->extents && prepared.extents) {
                        state->extents = std::move(prepared.extents);
                    }
                    return added;
                });
        });
}

auto define_list(const State& state, rasm_rhino_handle handle, const rasm_rhino_display_list& spec) -> std::expected<void, Refusal> {
    return state.lists.find(handle).and_then([&state, &spec](const std::shared_ptr<List>& found) {
        List& target = *found;
        const Rows& prior = target.pending ? *target.pending : target.rows;
        return decode(state.images, spec, prior).transform([&target](Rows rows) { define(target, std::move(rows)); });
    });
}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

extern "C" rasm_rhino_status rasm_rhino_display_list_add(rasm_rhino_session* session, const rasm_rhino_display_list* list, rasm_rhino_display_callbacks callbacks, rasm_rhino_handle* handle) noexcept {
    return boundary(borrowed(handle), [session, list, callbacks] {
        return build_from([callbacks](rasm_rhino_session& held, const rasm_rhino_display_list& spec) { return add_list(held.display, spec, callbacks); },
                          present(session, Refusal::invalid),
                          present(list, Refusal::invalid));
    });
}

extern "C" rasm_rhino_status rasm_rhino_display_list_define(rasm_rhino_session* session, rasm_rhino_handle handle, const rasm_rhino_display_list* list) noexcept {
    return boundary([session, handle, list] {
        return build_from([handle](rasm_rhino_session& held, const rasm_rhino_display_list& spec) { return define_list(*held.display, handle, spec); },
                          present(session, Refusal::invalid),
                          present(list, Refusal::invalid));
    });
}

}
