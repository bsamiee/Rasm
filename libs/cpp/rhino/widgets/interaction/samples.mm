#include "samples.hpp"

#include <dispatch/dispatch.h>
#include <magic_enum/magic_enum_flags.hpp>

#include <algorithm>
#include <cstdint>
#include <flat_set>
#include <iterator>
#include <memory>
#include <optional>
#include <ranges>
#include <span>
#include <utility>

#include "captures.hpp"
#include "data/outcomes/borrowed.hpp"
#include "events.hpp"
#include "rhino/boundary.hpp"
#include "rhino/errors.hpp"
#include "rhino/widgets/lists.h"
#include "rhino/widgets/lists/evaluations.hpp"
#include "rhino/widgets/lists/lists.hpp"
#include "rhino/widgets/lists/scenes.hpp"
#include "rhino/widgets/lists/states.hpp"
#include "rhino/widgets/lists/values.hpp"
#include "rhino/widgets/styles/transitions.hpp"

using data::outcomes::borrowed;

namespace rhino::widgets {

// --- [TYPES] ---------------------------------------------------------------------------

struct Lowering::Loop final {
    struct Feedback {
        Edit_sample sample;
        std::weak_ptr<Authority> capture;
        std::uint64_t version;
        Clock::time_point at;

        auto target() const -> std::shared_ptr<List> {
            const auto held = capture.lock();
            return held && held->active() && held->sample_version == version ? held->list.lock() : nullptr;
        }
    };

    std::flat_set<std::uint32_t> components;
    std::shared_ptr<Active_edit> edit;
    std::optional<std::uint32_t> part;
    std::optional<Feedback> pending{};

    auto lower() -> void {
        const auto marked = std::exchange(pending, std::nullopt);
        std::ranges::for_each(marked, [](const Feedback& feedback) static {
            const auto capture = feedback.capture.lock();
            const auto source = feedback.target();
            const auto delivery = source && magic_enum::enum_flags_test(source->rows->presence, rhino_presence_flags_follows) ? borrowed(source.get()) : std::nullopt;
            std::ranges::for_each(delivery, [&](List& held) {
                const Event event{.object = {.document = capture->document, .id = {}}, .kind = rhino_display_event_kind_moved};
                const auto outcome = raise(held, event, feedback.sample);
                const auto disposition = outcome ? std::optional{false} : outcome.error() == values::Rhino_error::declined ? std::optional{true} : std::nullopt;
                const auto settled = disposition.and_then([&](bool faulted) -> std::optional<Press> {
                    const auto& contact = feedback.sample.contact;
                    const auto current = feedback.target() && !capture->superseded_press && contact ? held.interaction.held(contact->hold) : std::nullopt;
                    const bool same = current && (held.current(contact->definition) ? *current == contact->part : held.rows->part_index(capture->editing) == current);
                    return same ? held.interaction.pressed.transform([faulted](const Press& pressed) { return Press{.part = pressed.part, .faulted = faulted, .hold = pressed.hold}; }) : std::nullopt;
                });
                std::ranges::for_each(settled, [&](const Press& pressed) { interact(held, feedback.at, [&pressed](Interaction& next) { next.pressed = pressed; }); });
                const auto shown = feedback.target();
                std::ranges::for_each(borrowed(shown.get()), [](const List& live) static { redraw(live); });
            });
        });
    }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

namespace {

auto edit_of(List& list) -> std::shared_ptr<Active_edit> {
    const auto opened = [&list] {
        auto edit = std::make_shared<Active_edit>();
        list.editing = edit;
        return edit;
    };
    auto shared = list.editing.lock();
    return shared ? std::move(shared) : opened();
}

}

Lowering::Lowering(const std::shared_ptr<List>& list, std::span<const std::uint32_t> components, std::optional<std::uint32_t> part)
    : loop_{std::make_shared<Loop>(Loop{.components = components | std::ranges::to<std::flat_set<std::uint32_t>>(), .edit = edit_of(*list), .part = part})},
      source_{dispatch_source_create(DISPATCH_SOURCE_TYPE_DATA_OR, 0U, 0U, dispatch_get_main_queue())} {
    auto active = *loop_->edit;
    active.parts.insert_range(part);
    active.components.insert_range(components);
    *loop_->edit = std::move(active);
    freeze(*list, components);
    const std::weak_ptr<Loop> loop = loop_;
    dispatch_source_set_event_handler(source_.get(), ^{
        values::contain([&loop] {
            const auto held = loop.lock();
            std::ranges::for_each(borrowed(held.get()), &Loop::lower);
        });
    });
    dispatch_activate(source_.get());
}

Lowering::~Lowering() { stop(); }

auto Lowering::components() const noexcept -> const std::flat_set<std::uint32_t>& { return loop_->components; }

auto Lowering::mark(Clock::time_point at, const Edit_sample& sample, const std::shared_ptr<Authority>& authority) -> void {
    std::ranges::for_each(borrowed(authority.get()), [&](const Authority& held) {
        loop_->pending = Loop::Feedback{.sample = sample, .capture = authority, .version = held.sample_version, .at = at};
        dispatch_source_merge_data(source_.get(), 1U);
    });
}

auto Lowering::stop() noexcept -> void {
    const auto stopped = std::exchange(loop_, nullptr);
    std::ranges::for_each(borrowed(stopped.get()), [](Loop& loop) {
        loop.pending.reset();
        const auto remove = [](auto& entries, std::uint32_t index) {
            const auto found = entries.find(index);
            entries.erase(found, std::ranges::next(found, 1, entries.end()));
        };
        std::ranges::for_each(loop.components, [&](std::uint32_t component) { remove(loop.edit->components, component); });
        std::ranges::for_each(loop.part, [&](std::uint32_t part) { remove(loop.edit->parts, part); });
        loop.edit.reset();
    });
    source_.reset();
}

}
