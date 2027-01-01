#include "fields.hxx"

#include <algorithm>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <iterator>
#include <limits>
#include <numeric>
#include <ranges>
#include <span>
#include <utility>
#include <vector>

#include "data/outcomes/borrowed.hxx"
#include "data/outcomes/requirements.hxx"
#include "data/outcomes/traversal.hxx"
#include "graphics/scheduling/errors.hxx"
#include "graphics/scheduling/limits.hxx"
#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hxx"
#include "graphics/shading/fields/control.h"
#include "graphics/shading/fields/evaluation.h"
#include "graphics/shading/fields/field.h"
#include "graphics/shading/fields/lowering.h"
#include "graphics/shading/fields/members.hxx"
#include "graphics/shading/fields/paths.h"
#include "graphics/shading/fields/pictures.h"

#include "fields.h"

#pragma clang assume_nonnull begin

namespace graphics::simulation {

namespace {

using data::outcomes::borrowed;
using data::outcomes::require;
using scheduling::Failure;
using scheduling::valid;

}

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [FIELDS]

auto Held_lists::followed(const simulation_fields& stated, std::span<const field_type> added) -> std::expected<simulation_fields, Failure> {
    const auto stated_fields = borrowed(stated.fields, stated.field_count);
    const auto stated_controls = borrowed(stated.controls, stated.control_count);
    const auto supplied = [](std::size_t count) static {
        return [count](const field_control& control) {
            const auto& knots = control.response.knots;
            return control.field - 1U < count && (knots.count == 0U || knots.first != nullptr);
        };
    };
    const auto keep = [&](const auto& entry) {
        const auto& [index, node] = entry;
        const auto layout = shading::field_layout(node.type, added);
        const auto own = borrowed(node.controls, node.control_count);
        const auto save = [&] {
            const auto record = copied(node.record, layout->size);
            capture(node, record);
            const auto members = node.type == field_kind_stroke ? field_members<field_stroke>() : borrowed(layout->members, layout->member_count);
            return data::outcomes::each(members, [&](const field_member& member) -> std::expected<void, Failure> {
                switch (member.kind) {
                case field_member_kind_rows:
                case field_member_kind_authored: {
                    auto list = shading::stored_at<shading::Field_rows>(record, member.offset);
                    return valid({{.holds = list.count == 0U || list.first != nullptr, .reason = "supply the rows a field reads", .control = "follows.fields"}}).transform([&] {
                        list.first = copied(list.first, std::size_t{list.count} * member.size).data();
                        list.offset = 0U;
                        shading::store(record, member.offset, list);
                    });
                }
                case field_member_kind_picture: {
                    auto slot = shading::stored_at<field_picture_slot>(record, member.offset);
                    const bool reads = layout->pictured == nullptr || layout->pictured(node.record) != 0U;
                    return valid({{.holds = !reads || slot.texture != nullptr, .reason = "supply each texture a field reads", .control = "follows.fields"}}).transform([&] {
                        slot.path = nullptr;
                        textures_.append_range(scheduling::filled(slot.texture));
                        shading::store(record, member.offset, slot);
                    });
                }
                case field_member_kind_made:
                    shading::store(record, member.offset, shading::Field_rows{});
                    return {};
                case field_member_kind_field:
                case field_member_kind_basis:
                case field_member_kind_surface:
                case field_member_kind_laid:
                    return {};
                }
            });
        };
        const bool given = layout && node.record != nullptr && own.size() == node.control_count && std::ranges::all_of(own, supplied(static_cast<std::size_t>(index)));
        return valid({{.holds = given, .reason = "supply each field record and its controls", .control = "follows.fields"}}).and_then(save);
    };
    return valid({{.holds = stated_fields.size() == stated.field_count, .reason = "supply the fields of the scene", .control = "follows.fields"},
                     {.holds = stated_controls.size() == stated.control_count && std::ranges::all_of(stated_controls, supplied(stated_fields.size())),
                         .reason = "name fields of the scene and supply their knots",
                         .control = "follows.controls"}})
        .and_then([&] {
            const auto held = rows(stated_fields);
            return data::outcomes::each(std::views::enumerate(held), keep).transform([&] {
                return simulation_fields{.fields = held.data(), .field_count = held.size(), .controls = controls(stated.controls, stated.control_count).data(), .control_count = stated.control_count};
            });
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

auto refusal_of(scheduling::Control_name fields, const field_lowered& lowered) -> scheduling_refusal {
    return {.control = fields.text, .value = static_cast<double>(lowered.refusal), .row = lowered.field};
}

// --- [ROWS]

auto Rows::add(const field_graph& graph, std::span<const std::byte> record, std::uint32_t type, std::size_t minimum) -> std::expected<std::size_t, field_lowered> {
    const auto lower = [&](const field_storage& storage) {
        const auto found = field_graph_lower(&graph, &storage);
        return require(found.refusal == field_refusal_none, found).transform([&] { return found; });
    };
    const auto inside = [&](const field_control& control) {
        return require(control.rows == 0U && control.end() <= record.size(), field_lowered{.refusal = field_refusal_order, .field = control.field});
    };
    const auto write = [&](const field_lowered& asked) {
        const auto first = bytes.size();
        const auto chain = scheduling::aligned(std::saturating_add(sizeof(simulation_row), std::max(record.size(), minimum)), field_alignment);
        const auto behind = std::saturating_add(chain, std::size_t{asked.bytes});
        const auto stride = scheduling::aligned(std::saturating_add(behind, asked.pictures * sizeof(std::uint64_t)), field_alignment);
        const bool fits =
            std::in_range<std::uint32_t>(stride) && stride <= bytes.max_size() - first && asked.pictures <= pictures.max_size() - pictures.size() && count < std::numeric_limits<std::uint32_t>::max();
        constexpr field_lowered full{.refusal = field_refusal_capacity};
        return require(fits, full).and_then([&] {
            std::vector<field_picture_slot> slots(asked.pictures);
            pictures.reserve(pictures.size() + slots.size());
            bytes.resize(first + stride);
            const auto added = std::span{bytes}.subspan(first);
            const auto held = added.subspan(sizeof(simulation_row), record.size());
            auto* const fields = asked.bytes != 0U ? added.subspan(chain).data() : nullptr;
            std::ranges::copy(record, held.begin());
            return lower({.record = held.data(), .bytes = fields, .capacity = asked.bytes, .pictures = slots.data(), .picture_capacity = slots.size()})
                .and_then([&](const field_lowered& made) {
                    return require(made.bytes == asked.bytes && made.pictures == asked.pictures, full).transform([&] {
                        const simulation_row row{.stride = static_cast<std::uint32_t>(stride), .type = type, .chain = made.bytes != 0U ? static_cast<std::uint32_t>(chain) : 0U};
                        shading::store(added, 0UZ, row);
                        pictures.append_range(std::views::enumerate(slots) | std::views::transform([&](const auto& entry) {
                            const auto& [index, slot] = entry;
                            return Picture{.offset = first + behind + static_cast<std::size_t>(index) * sizeof(std::uint64_t), .slot = slot};
                        }));
                        ++count;
                        kinds |= scheduling::fields_of(fields).kinds().value;
                        moving = moving || made.moving != 0U;
                        return first;
                    });
                })
                .transform_error([&](field_lowered refusal) {
                    bytes.resize(first);
                    return refusal;
                });
        });
    };
    return data::outcomes::each(borrowed(graph.controls, graph.control_count), inside).and_then([&] { return lower({}); }).and_then(write);
}

// --- [PICTURES]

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

auto pictures_in(const Rows& rows, std::vector<field_picture_slot> known) -> std::vector<field_picture_slot> {
    std::ranges::for_each(rows.pictures, [&](const Rows::Picture& picture) {
        const auto needed = shading::picture_index(known, picture.slot) + 1UZ;
        known.resize(std::max(known.size(), needed), picture.slot);
    });
    return known;
}

Bound_pictures::Bound_pictures(scheduling::Plan& plan, std::uint32_t role, std::vector<field_picture_slot> known)
    : known_{std::move(known)} {
    std::ranges::transform(known_, std::views::iota(role), std::back_inserter(bound_), [&](const field_picture_slot& slot, std::uint32_t place) { return plan.supplied(place, content_of(slot)); });
}

auto Bound_pictures::handles(const Rows& rows, std::size_t record) const -> std::vector<scheduling::Handle> {
    return rows.pictures | std::views::transform([&](const Rows::Picture& picture) {
        return scheduling::Handle{.record = record, .offset = picture.offset, .texture = bound_[shading::picture_index(known_, picture.slot)]};
    }) | std::ranges::to<std::vector>();
}

}

#pragma clang assume_nonnull end
