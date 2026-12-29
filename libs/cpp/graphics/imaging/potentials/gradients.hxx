#pragma once

#include <array>
#include <cstdint>
#include <expected>

#include "gradients.h"
#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hxx"

#pragma clang assume_nonnull begin

namespace graphics::imaging {

// --- [TYPES] ---------------------------------------------------------------------------

struct Potential {
    imaging_poisson_problem problem{};
    std::array<std::uint32_t, 2> extent{};
    scheduling::Resource source{};
    scheduling::Resource slopes{};
    scheduling::Resource guide{};
    scheduling::Resource mask{};
    scheduling::Resource held{};
    scheduling::Resource joints{};

    auto accepted() const -> std::expected<void, scheduling_refusal>;

    auto solved(scheduling::Plan& plan, const scheduling_resource& result) const -> scheduling::Resource;

private:
    auto rises() const -> bool;

    auto stated(std::uint32_t channel) const -> scheduling::Record;

    auto raised(scheduling::Plan& plan, const scheduling_resource& result) const -> scheduling::Resource;

    auto settled(scheduling::Plan& plan, const scheduling_resource& result) const -> scheduling::Resource;
};

}

#pragma clang assume_nonnull end
