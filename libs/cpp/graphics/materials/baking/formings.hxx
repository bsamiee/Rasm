#pragma once

#include <array>
#include <compare>
#include <cstddef>
#include <cstdint>
#include <optional>
#include <ranges>
#include <span>
#include <vector>

#include "graphics/materials/loss.h"

namespace graphics::materials {

// --- [TYPES] ---------------------------------------------------------------------------

struct Stage_inputs {
    std::size_t before{};
    std::optional<std::size_t> second{};
    material_loss loss{};
    bool meets{true};
    float spanned{};
    std::vector<std::size_t> named{};
};

enum class Forming_work : std::uint8_t { start, loss, stage, depths, merge };

struct Forming_step {
    std::size_t node{};
    std::size_t before{};
    std::size_t second{};
    std::size_t found{};
    std::size_t level{};
    std::size_t second_level{};
    std::size_t replaced{};
    std::size_t after{};
    std::vector<std::size_t> named{};
    float spanned{};
    Forming_work work{};
    std::size_t place{};
    std::size_t moved{};
    std::size_t top{};
    std::size_t kept{};
    std::size_t base{};
    std::size_t taken{};
    std::size_t worn{};
    std::size_t first{};
    std::size_t count{};
    std::size_t mark{};

    auto operator<=>(const Forming_step&) const -> std::partial_ordering = default;

    auto met() const -> std::size_t { return found != 0U ? found : before; }

    auto held() const -> std::array<std::size_t, 6U> { return {before, second, found, level, second_level, replaced}; }
};

struct Forming_plan {
    std::vector<Forming_step> steps{};
    std::vector<material_loss_reading> readings{};
    std::vector<std::size_t> last{};
    std::vector<std::size_t> slots{};
    std::size_t states{};
    std::size_t depths{};
    std::size_t losses{};
    std::size_t places{};
    std::size_t rows{};
    std::size_t end{};
    std::size_t shown{};

    auto before(std::size_t node) const -> std::size_t;

    auto live_at(std::size_t step) const {
        return steps | std::views::take(step) | std::views::transform(&Forming_step::after) | std::views::filter([this, step](std::size_t value) { return value != 0U && last[value] >= step; });
    }

    auto nodes() const -> std::vector<std::size_t>;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto plan_formings(std::span<const Stage_inputs> stages, std::size_t surface) -> Forming_plan;

}
