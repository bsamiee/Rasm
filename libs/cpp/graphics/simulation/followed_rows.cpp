#include "followed_rows.hpp"

#include <format>
#include <iterator>
#include <string_view>

#include "data/outcomes/borrowed.hpp"
#include "graphics/shading/fields/field.h"

#pragma clang assume_nonnull begin

namespace graphics::simulation {

namespace {

using data::outcomes::borrowed;
using scheduling::Cause;
using scheduling::Failure;
using scheduling::valid;

// --- [OPERATIONS] ----------------------------------------------------------------------

auto aligned(std::size_t length) -> std::size_t { return scheduling::aligned(length, field_alignment); }

auto place_of(std::span<const field_picture_slot> known, const field_picture_slot& slot) -> std::size_t {
    const auto same = [&](const field_picture_slot& other) { return other.texture == slot.texture && other.path == slot.path && other.content == slot.content && other.form == slot.form; };
    return static_cast<std::size_t>(std::ranges::distance(known.begin(), std::ranges::find_if(known, same)));
}

auto reason_of(field_refusal refusal) -> std::string_view {
    switch (refusal) {
    case field_refusal_none:
        return "is sound";
    case field_refusal_type:
        return "is of a kind field_kind does not list";
    case field_refusal_order:
        return "reads itself, one after it or one that is not there";
    case field_refusal_steps:
        return "takes more steps than one chain holds, and is best prepared as a volume";
    case field_refusal_places:
        return "holds more results at once than a chain has places for, and is best prepared as a volume";
    case field_refusal_record:
        return "states a list no shader can read";
    case field_refusal_list:
        return "varies from place to place, and drives a number that stands for a whole list";
    case field_refusal_distribution:
        return "answers at a share of a surface, which a flow does not have";
    case field_refusal_picture:
        return "reads one of its figures from a picture, and has none or a volume";
    case field_refusal_capacity:
    case field_refusal_memory:
        return "takes more memory than there is";
    }
    __builtin_verbose_trap("simulation", "a chain is refused for a reason no case names");
}

}

// --- [FIELDS]

Kept_fields::Kept_fields(const simulation_fields& stated) {
    const auto nodes = held_.fields(borrowed(stated.fields, stated.field_count));
    const std::array own{field_node{.type = field_kind_none, .control_count = static_cast<std::uint32_t>(stated.control_count), .record = nullptr, .controls = stated.controls}};
    const auto& node = held_.hold(own, [](const field_node&) static { return 0UZ; }).front();
    stated_ = {.fields = nodes.data(), .field_count = nodes.size(), .controls = node.controls, .control_count = node.control_count};
}

auto Kept_fields::of(const simulation_fields& stated) -> std::expected<std::shared_ptr<const Kept_fields>, Failure> {
    const auto fields = borrowed(stated.fields, stated.field_count);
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
                     {.holds = std::ranges::all_of(fields, known), .reason = "name kinds field_kind lists", .control = "follows.fields"},
                     {.holds = std::ranges::all_of(borrowed(stated.controls, stated.control_count), [&](const field_control& control) { return control.field - 1U < fields.size(); }),
                         .reason = "name fields of the scene, counted from 1",
                         .control = "follows.controls"},
                 })
        .and_then([&] { return valid({{.holds = std::ranges::all_of(fields, pictured), .reason = "name the texture of every picture, as a flow lies over none", .control = "follows.fields"}}); })
        .transform([&] { return std::make_shared<const Kept_fields>(stated); });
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
    const field_storage unread{};
    const auto asked = field_graph_lower(&graph, &unread);
    const auto write = [&] {
        const auto first = bytes.size();
        const auto chain = aligned(sizeof(simulation_row) + record.size());
        const auto behind = chain + asked.bytes;
        const auto stride = aligned(behind + asked.pictures * sizeof(std::uint64_t));
        bytes.resize(first + stride);
        const auto place = std::span{bytes}.subspan(first, stride);
        const auto held = place.subspan(sizeof(simulation_row), record.size());
        std::ranges::copy(record, held.begin());
        std::vector<field_picture_slot> slots(asked.pictures);
        const field_storage storage{.record = held.data(), .bytes = place.subspan(chain, asked.bytes).data(), .capacity = asked.bytes, .pictures = slots.data(), .picture_capacity = slots.size()};
        const auto lowered = field_graph_lower(&graph, &storage);
        const auto written = [&](std::size_t offset, const auto& value) { std::ranges::copy(std::as_bytes(std::span{&value, 1UZ}), place.subspan(offset).begin()); };
        written(0UZ, simulation_row{.stride = static_cast<std::uint32_t>(stride), .type = type, .chain = asked.bytes > 0U ? static_cast<std::uint32_t>(chain) : 0U, .reserved = 0U});
        pictures.append_range(std::views::enumerate(slots) | std::views::transform([&](const auto& entry) {
            const auto& [index, slot] = entry;
            return Picture{.offset = first + behind + static_cast<std::size_t>(index) * sizeof(std::uint64_t), .slot = slot};
        }));
        ++count;
        follows = follows || asked.bytes > 0U;
        moving = moving || lowered.moving != 0U;
        return first;
    };
    return asked.refusal == field_refusal_none ? std::expected<std::size_t, field_lowered>{write()} : std::unexpected{asked};
}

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

auto refusal_of(const field_lowered& lowered) -> Failure {
    return {
        .cause = Cause::invalid,
        .message = lowered.field != 0U ? std::format("field {} of the scene {}", lowered.field, reason_of(lowered.refusal)) : "a shape names a field of the scene, counted from 1"
    };
}

}

#pragma clang assume_nonnull end
