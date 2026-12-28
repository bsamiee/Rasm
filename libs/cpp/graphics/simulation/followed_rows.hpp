#pragma once

#include <algorithm>
#include <array>
#include <concepts>
#include <cstddef>
#include <cstdint>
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
#include "graphics/shading/fields/lowering.h"
#include "graphics/shading/fields/pictures.h"
#include "graphs.hpp"

#pragma clang assume_nonnull begin

namespace graphics::simulation {

// --- [TYPES] ---------------------------------------------------------------------------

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

auto refusal_of(const field_lowered& lowered) -> scheduling::Failure;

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
