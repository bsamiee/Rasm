#pragma once

#include <cstddef>
#include <cstdint>
#include <span>
#include <vector>

#include "graphics/materials/loss.h"

namespace graphics::materials {

// --- [TYPES] ---------------------------------------------------------------------------

struct Stage_inputs {
    std::size_t before{};
    std::size_t second{};
    Material_loss loss{};
    bool meets{};
    std::size_t span{};
    std::vector<std::size_t> named{};
};

enum class Forming_work : std::uint8_t { start, loss, stage, depths };

struct Forming_step {
    Forming_work work{};
    std::size_t node{};
    std::size_t before{};
    std::size_t second{};
    std::size_t found{};
    std::size_t level{};
    std::size_t after{};
    std::vector<std::size_t> named{};
    std::size_t span{};
    std::size_t place{};
    std::size_t stands{};
    std::size_t moved{};
    std::size_t top{};
    std::size_t kept{};
    std::size_t base{};
    std::size_t taken{};
    std::size_t worn{};
    std::size_t first{};
    std::size_t count{};

    auto operator==(const Forming_step&) const -> bool = default;

    auto met() const -> std::size_t { return found != 0U ? found : before; }
};

struct Forming_plan {
    std::vector<Forming_step> steps{};
    std::vector<Material_reading> readings{};
    std::vector<std::size_t> last{};
    std::vector<std::size_t> slots{};
    std::size_t states{};
    std::size_t depths{};
    std::size_t losses{};
    std::size_t places{};
    std::size_t rows{};
    std::size_t end{};

    auto before(std::size_t node) const -> std::size_t;

    auto live_at(std::size_t step) const -> std::vector<std::size_t>;

    auto copies(const Forming_step& step) const -> bool { return step.work == Forming_work::stage && slots[step.before] != slots[step.after]; }

    auto nodes() const -> std::vector<std::size_t>;

    auto shows_once() const -> bool;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto plan_formings(std::span<const Stage_inputs> stages, std::size_t surface) -> Forming_plan;

}
