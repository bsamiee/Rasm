#include "fields.hxx"

#include <algorithm>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <iterator>
#include <limits>
#include <ranges>
#include <span>
#include <utility>
#include <vector>

#include "data/outcomes/borrowed.hxx"
#include "data/outcomes/requirements.hxx"
#include "fields.h"
#include "graphics/scheduling/errors.hxx"
#include "graphics/scheduling/limits.hxx"
#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hxx"
#include "graphics/shading/fields/control.h"
#include "graphics/shading/fields/evaluation.h"
#include "graphics/shading/fields/field.h"
#include "graphics/shading/fields/lowering.h"
#include "graphics/shading/fields/pictures.h"

#pragma clang assume_nonnull begin

namespace graphics::simulation {

namespace {

using data::outcomes::borrowed;
using data::outcomes::require;
using scheduling::Failure;
using scheduling::valid;

// --- [OPERATIONS] ----------------------------------------------------------------------

auto aligned(std::size_t length) -> std::size_t { return scheduling::aligned(length, field_alignment); }

auto place_of(std::span<const field_picture_slot> known, const field_picture_slot& slot) -> std::size_t {
    const auto same = [&](const field_picture_slot& other) { return other.texture == slot.texture && other.path == slot.path && other.content == slot.content && other.form == slot.form; };
    return static_cast<std::size_t>(std::ranges::distance(known.begin(), std::ranges::find_if(known, same)));
}

}

// --- [FIELDS]

auto Held_lists::followed(const simulation_fields& stated) -> std::expected<simulation_fields, Failure> {
    const auto stated_fields = borrowed(stated.fields, stated.field_count);
    const auto known = [](const field_node& node) static { return node.type != field_kind_none && node.type < field_kind_added; };
    const auto pictured = [](const field_node& node) static {
        const auto& type = *field_kind_type(static_cast<field_kind>(node.type));
        const auto record = borrowed(static_cast<const std::byte*>(node.record), type.size);
        const auto given = [&](const field_member& member) {
            const void* const slot = record.subspan(member.offset).data();
            return member.kind != field_member_kind_picture || static_cast<const field_picture_slot*>(slot)->texture != nullptr;
        };
        return type.pictured != nullptr || std::ranges::all_of(borrowed(type.members, type.member_count), given);
    };
    return valid({
                     {.holds = std::ranges::all_of(stated_fields, known), .reason = "name kinds field_kind lists", .control = "follows.fields"},
                     {.holds = std::ranges::all_of(borrowed(stated.controls, stated.control_count), [&](const field_control& control) { return control.field - 1U < stated_fields.size(); }),
                         .reason = "name fields of the scene, counted from 1",
                         .control = "follows.controls"},
                 })
        .and_then(
            [&] { return valid({{.holds = std::ranges::all_of(stated_fields, pictured), .reason = "name the texture of every picture, as a flow lies over none", .control = "follows.fields"}}); })
        .transform([&] {
            const auto held = fields(stated_fields);
            const auto own = controls(stated.controls, stated.control_count);
            return simulation_fields{.fields = held.data(), .field_count = held.size(), .controls = own.data(), .control_count = own.size()};
        });
}

auto controls_of(const simulation_fields& follows, std::size_t list, std::size_t row) -> std::vector<field_control> {
    const auto own = [&](const field_control& control) { return control.rows == list && control.row == row; };
    return borrowed(follows.controls, follows.control_count) | std::views::filter(own) | std::views::transform([](field_control control) static {
        control.rows = 0U;
        control.row = 0U;
        return control;
    }) | std::ranges::to<std::vector>();
}

auto graph_of(const simulation_fields& follows, std::span<const field_control> controls, Field_moment moment) -> field_graph {
    return {
        .fields = follows.fields,
        .field_count = follows.field_count,
        .controls = controls.data(),
        .control_count = controls.size(),
        .time = static_cast<float>(moment.time),
        .shutter = static_cast<float>(moment.interval)
    };
}

// --- [ROWS]

auto Rows::add(const field_graph& graph, std::span<const std::byte> record, std::uint32_t type) -> std::expected<std::size_t, field_lowered> {
    const auto lower = [&](const field_storage& storage) {
        const auto found = field_graph_lower(&graph, &storage);
        return require(found.refusal == field_refusal_none, found).transform([&] { return found; });
    };
    return lower({}).and_then([&](const field_lowered& asked) {
        const auto first = bytes.size();
        const auto chain = aligned(sizeof(simulation_row) + record.size());
        const auto behind = chain + asked.bytes;
        const auto stride = aligned(behind + asked.pictures * sizeof(std::uint64_t));
        const simulation_row row{.stride = static_cast<std::uint32_t>(stride), .type = type, .chain = asked.bytes > 0U ? static_cast<std::uint32_t>(chain) : 0U, .reserved = 0U};
        std::vector<std::byte> added(stride);
        std::vector<field_picture_slot> slots(asked.pictures);
        const auto held = std::span{added}.subspan(sizeof(row), record.size());
        std::ranges::copy(std::as_bytes(std::span{&row, 1UZ}), added.begin());
        std::ranges::copy(record, held.begin());
        const auto write = [&] {
            return lower({.record = held.data(), .bytes = std::span{added}.subspan(chain).data(), .capacity = asked.bytes, .pictures = slots.data(), .picture_capacity = slots.size()});
        };
        return require(stride <= std::numeric_limits<std::uint32_t>::max(), field_lowered{.refusal = field_refusal_capacity}).and_then(write).transform([&](const field_lowered& lowered) {
            bytes.append_range(added);
            pictures.append_range(std::views::enumerate(slots) | std::views::transform([&](const auto& entry) {
                const auto& [index, slot] = entry;
                return Picture{.offset = first + behind + static_cast<std::size_t>(index) * sizeof(std::uint64_t), .slot = slot};
            }));
            ++count;
            follows = follows || asked.bytes > 0U;
            moving = moving || lowered.moving != 0U;
            return first;
        });
    });
}

namespace {

auto content_of(const field_picture_slot& slot) -> scheduling_resource {
    switch (slot.form) {
    case field_picture_form_single:
        return {.kind = scheduling_resource_kind_plane};
    case field_picture_form_layers:
        return {.kind = scheduling_resource_kind_planes};
    case field_picture_form_volume:
        return {.kind = scheduling_resource_kind_volume};
    }
    __builtin_verbose_trap("simulation", "a picture has a form no case names");
}

}

// --- [PICTURES]

auto pictures_in(const Rows& rows, std::vector<field_picture_slot> known) -> std::vector<field_picture_slot> {
    std::ranges::for_each(rows.pictures, [&](const Rows::Picture& picture) { known.append_range(std::views::repeat(picture.slot, place_of(known, picture.slot) < known.size() ? 0 : 1)); });
    return known;
}

Bound_pictures::Bound_pictures(scheduling::Plan& plan, std::uint32_t role, std::vector<field_picture_slot> known)
    : known_{std::move(known)} {
    std::ranges::transform(known_, std::views::iota(role), std::back_inserter(bound_), [&](const field_picture_slot& slot, std::uint32_t place) { return plan.supplied(place, content_of(slot)); });
}

auto Bound_pictures::handles(const Rows& rows, std::size_t record) const -> std::vector<scheduling::Handle> {
    return rows.pictures
           | std::views::transform([&](const Rows::Picture& picture) { return scheduling::Handle{.record = record, .offset = picture.offset, .texture = bound_[place_of(known_, picture.slot)]}; })
           | std::ranges::to<std::vector>();
}

// --- [REFUSALS]

auto refusal_of(scheduling::Control_name fields, const field_lowered& lowered) -> scheduling_refusal {
    return {.control = fields.text, .value = static_cast<double>(lowered.refusal), .least = 0.0, .most = 0.0, .row = lowered.field, .reserved = 0U};
}

}

#pragma clang assume_nonnull end
