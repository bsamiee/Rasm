#pragma once

#include <algorithm>
#include <concepts>
#include <cstddef>
#include <cstdint>
#include <deque>
#include <functional>
#include <ranges>
#include <span>
#include <vector>

#include "data/outcomes/borrowed.hpp"
#include "graphics/scheduling/plan.hpp"
#include "graphics/shading/fields/control.h"
#include "graphics/shading/fields/evaluation.h"
#include "graphics/shading/fields/lowering.h"
#include "graphics/shading/fields/pictures.h"

#pragma clang assume_nonnull begin

namespace graphics::simulation {

// --- [TYPES] ---------------------------------------------------------------------------

class Held_nodes {
public:
    Held_nodes() = default;

    Held_nodes(Held_nodes&&) = delete;

    auto textures() const [[clang::lifetimebound]] -> std::span<void* const> { return textures_; }

    template <std::invocable<const field_node&> Size>
    auto hold(std::span<const field_node> nodes, Size size) -> std::span<const field_node> {
        auto& held = nodes_.emplace_back(std::from_range, nodes);
        std::ranges::for_each(held, [&](field_node& node) {
            node.record = copied(node.record, std::invoke(size, node)).data();
            node.controls = answered(node);
        });
        return held;
    }

    auto fields(std::span<const field_node> nodes, std::span<const field_type> added = {}) -> std::span<const field_node> {
        auto& held = nodes_.emplace_back(std::from_range, nodes);
        std::ranges::for_each(held, [&](field_node& node) {
            const auto& type = node.type < field_kind_added ? *field_kind_type(static_cast<field_kind>(node.type)) : added[node.type - field_kind_added];
            const auto record = copied(node.record, type.size);
            node.record = record.data();
            node.controls = answered(node);
            std::ranges::for_each(data::outcomes::borrowed(type.members, type.member_count), [&](const field_member& member) { settle(record.subspan(member.offset), member); });
        });
        return held;
    }

private:
    struct List {
        const void* _Nullable first;
        std::uint32_t count;
        std::uint32_t offset;
    };

    template <typename Value>
    static auto taken(std::span<const std::byte> held) -> Value {
        Value value{};
        std::ranges::copy(held.first(sizeof(Value)), std::as_writable_bytes(std::span{&value, 1UZ}).begin());
        return value;
    }

    template <typename Value>
    static auto put(std::span<std::byte> held, const Value& value) -> void {
        std::ranges::copy(std::as_bytes(std::span{&value, 1UZ}), held.begin());
    }

    auto copied(const void* _Nullable bytes, std::size_t size) -> std::span<std::byte> {
        const auto stated = data::outcomes::borrowed(static_cast<const std::byte*>(bytes), size);
        const auto room = std::as_writable_bytes(std::span{rooms_.emplace_back(size / sizeof(std::max_align_t) + 1U)}).first(size);
        std::ranges::copy(stated, room.begin());
        return room;
    }

    auto answered(const field_node& node) -> const field_control* {
        auto& held = controls_.emplace_back(std::from_range, data::outcomes::borrowed(node.controls, node.control_count));
        std::ranges::for_each(held, [&](field_control& control) {
            auto& knots = control.response.knots;
            knots.first = static_cast<const field_knot*>(static_cast<const void*>(copied(knots.first, knots.count * sizeof(field_knot)).data()));
        });
        return held.data();
    }

    auto settle(std::span<std::byte> place, const field_member& member) -> void {
        const bool lists = member.kind == field_member_kind_rows || member.kind == field_member_kind_authored;
        std::ranges::for_each(std::views::repeat(place, lists ? 1 : 0), [&](std::span<std::byte> held) {
            auto list = taken<List>(held);
            list.first = copied(list.first, std::size_t{list.count} * member.size).data();
            put(held, list);
        });
        std::ranges::for_each(std::views::repeat(place, member.kind == field_member_kind_picture ? 1 : 0), [&](std::span<std::byte> held) {
            auto slot = taken<field_picture_slot>(held);
            slot.path = nullptr;
            textures_.append_range(std::views::repeat(slot.texture, slot.texture != nullptr ? 1 : 0));
            put(held, slot);
        });
    }

    std::deque<std::vector<std::max_align_t>> rooms_{};
    std::deque<std::vector<field_node>> nodes_{};
    std::deque<std::vector<field_control>> controls_{};
    std::vector<void*> textures_{};
};

}

#pragma clang assume_nonnull end
