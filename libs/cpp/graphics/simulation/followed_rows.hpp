#pragma once

#include <algorithm>
#include <array>
#include <concepts>
#include <cstddef>
#include <cstdint>
#include <deque>
#include <exception>
#include <expected>
#include <functional>
#include <memory>
#include <ranges>
#include <span>
#include <utility>
#include <vector>

#include "data/outcomes/borrowed.hpp"
#include "data/outcomes/traversal.hpp"
#include "followed_rows.h"
#include "graphics/scheduling/outcome.hpp"
#include "graphics/scheduling/plan.h"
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
            node.controls = controls(node.controls, node.control_count).data();
        });
        return held;
    }

    auto fields(std::span<const field_node> nodes, std::span<const field_type> added = {}) -> std::span<const field_node> {
        auto& held = nodes_.emplace_back(std::from_range, nodes);
        std::ranges::for_each(held, [&](field_node& node) {
            const auto& type = node.type < field_kind_added ? *field_kind_type(static_cast<field_kind>(node.type)) : added[node.type - field_kind_added];
            const auto record = copied(node.record, type.size);
            node.record = record.data();
            node.controls = controls(node.controls, node.control_count).data();
            std::ranges::for_each(data::outcomes::borrowed(type.members, type.member_count), [&](const field_member& member) { settle(record.subspan(member.offset), member); });
        });
        return held;
    }

    auto controls(const field_control* _Nullable first, std::size_t count) -> std::span<const field_control> {
        auto& held = controls_.emplace_back(std::from_range, data::outcomes::borrowed(first, count));
        std::ranges::for_each(held, [&](field_control& control) {
            auto& knots = control.response.knots;
            knots.first = static_cast<const field_knot*>(static_cast<const void*>(copied(knots.first, knots.count * sizeof(field_knot)).data()));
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

class Kept_fields {
public:
    explicit Kept_fields(const simulation_fields& stated);

    static auto of(const simulation_fields& stated) -> std::expected<std::shared_ptr<const Kept_fields>, scheduling::Failure>;

    auto textures() const [[clang::lifetimebound]] -> std::span<void* const> { return held_.textures(); }

    auto stated() const [[clang::lifetimebound]] -> const simulation_fields& { return stated_; }

private:
    Held_nodes held_{};
    simulation_fields stated_{};
};

struct Rows {
    struct Picture {
        std::size_t offset;
        field_picture_slot slot;
    };

    std::vector<std::byte> bytes{};
    std::vector<Picture> pictures{};
    std::uint32_t count{};
    bool follows{};
    bool moving{};

    auto add(const field_graph& graph, std::span<const std::byte> record, std::uint32_t type = 0U) -> std::expected<std::size_t, field_lowered>;

    template <typename Record>
    auto at(std::size_t first) const -> Record {
        Record held{};
        std::ranges::copy(std::span{bytes}.subspan(first + sizeof(simulation_row), sizeof(held)), std::as_writable_bytes(std::span{&held, 1UZ}).begin());
        return held;
    }
};

class Bound_pictures {
public:
    Bound_pictures(scheduling::Plan& plan, std::uint32_t role, std::vector<field_picture_slot> known);

    auto handles(const Rows& rows, std::size_t record) const -> std::vector<scheduling::Handle>;

private:
    std::vector<field_picture_slot> known_;
    std::vector<scheduling::Resource> bound_{};
};

struct Field_moment {
    double time;
    double interval;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto refusal_of(scheduling::Control_name fields, const field_lowered& lowered) -> scheduling_refusal;

auto content_of(const field_picture_slot& slot) -> scheduling_resource;

auto pictures_in(const Rows& rows, std::vector<field_picture_slot> known = {}) -> std::vector<field_picture_slot>;

template <std::invocable Read>
auto named(Read read, field_picture_slot* _Nullable slots, std::size_t count) noexcept -> std::size_t {
    try {
        const auto found = std::invoke(read).value_or(std::vector<field_picture_slot>{});
        std::ranges::copy(found | std::views::take(static_cast<std::ptrdiff_t>(count)), data::outcomes::borrowed(slots, count).begin());
        return found.size();
    } catch (const std::exception&) {
        return 0U;
    }
}

auto controls_of(const simulation_fields& follows, std::size_t list, std::size_t row = 0U) -> std::vector<field_control>;

auto graph_of(const simulation_fields& follows [[clang::lifetimebound]], std::span<const field_control> controls [[clang::lifetimebound]], Field_moment moment) -> field_graph;

template <typename Record>
auto followed(Rows rows, const simulation_fields& follows, std::span<const field_control> controls, std::uint32_t shape, const Record& record, Field_moment moment)
    -> std::expected<Rows, field_lowered> {
    const std::array results{shape};
    auto graph = graph_of(follows, controls, moment);
    graph.results = results.data();
    graph.result_count = shape != 0U ? results.size() : 0U;
    return rows.add(graph, std::as_bytes(std::span{&record, 1UZ})).transform([&](std::size_t) { return std::move(rows); });
}

template <typename Record>
auto followed(Rows rows, const simulation_fields& follows, std::size_t list, std::span<const Record> records, Field_moment moment) -> std::expected<Rows, field_lowered> {
    return data::outcomes::fold(std::views::enumerate(records), std::move(rows), [&](Rows held, const auto& entry) {
        const auto& [index, record] = entry;
        return followed(std::move(held), follows, controls_of(follows, list, static_cast<std::size_t>(index)), record.shape.field, record, moment);
    });
}

}

#pragma clang assume_nonnull end
