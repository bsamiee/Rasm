#pragma once

#include <algorithm>
#include <array>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <memory>
#include <ranges>
#include <span>
#include <utility>
#include <vector>

#include "followed_rows.h"
#include "graphics/scheduling/outcome.hpp"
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

    auto controls(std::size_t list, std::size_t row = 0U) const -> std::vector<field_control>;
    auto graph(std::span<const field_control> controls [[clang::lifetimebound]], double time, double interval) const -> field_graph;

private:
    Held_nodes held_{};
    std::span<const field_node> nodes_;
    std::span<const field_control> controls_;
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

struct Field_moment {
    double time;
    double interval;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto refusal_of(const field_lowered& lowered) -> scheduling::Failure;

auto settled(const field_graph& graph, std::span<std::byte> record) -> std::expected<void, scheduling::Failure>;

template <typename Record>
auto followed(Rows rows, const Kept_fields& follows, std::span<const field_control> controls, std::uint32_t shape, const Record& record, Field_moment moment)
    -> std::expected<Rows, scheduling::Failure> {
    const std::array results{shape};
    auto graph = follows.graph(controls, moment.time, moment.interval);
    graph.results = results.data();
    graph.result_count = shape != 0U ? results.size() : 0U;
    return rows.add(graph, std::as_bytes(std::span{&record, 1UZ})).transform_error(refusal_of).transform([&](std::size_t) { return std::move(rows); });
}

template <typename Record>
auto followed(Rows rows, const Kept_fields& follows, std::size_t list, std::span<const Record> records, Field_moment moment) -> std::expected<Rows, scheduling::Failure> {
    return std::ranges::fold_left(std::views::enumerate(records), std::expected<Rows, scheduling::Failure>{std::move(rows)}, [&](std::expected<Rows, scheduling::Failure> held, const auto& entry) {
        const auto& [index, record] = entry;
        return std::move(held).and_then([&](Rows made) { return followed(std::move(made), follows, follows.controls(list, static_cast<std::size_t>(index)), record.shape.field, record, moment); });
    });
}

}

#pragma clang assume_nonnull end
