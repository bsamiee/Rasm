#pragma once

#include "data/parameters/parameter.h"
#include "data/parameters/vectors.h"
#ifndef __METAL_VERSION__
#include <array>
#include <cstddef>
#include <cstdint>
#include <limits>
#include <vector>

#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hxx"
#endif

#ifndef __METAL_VERSION__
extern "C" {
#endif

// --- [VALUES] --------------------------------------------------------------------------

enum { multigrid_bottom_cells = 1024, multigrid_bottom_lanes = 512, multigrid_most_sweeps = 64 };

typedef enum multigrid_constant : uint32_t { multigrid_constant_blank, multigrid_constant_corrected } multigrid_constant;

typedef enum multigrid_sum : uint32_t { multigrid_sum_curved, multigrid_sum_gained, multigrid_sums } multigrid_sum;

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct multigrid_box {
    packed_float3 size MEANING("Extent of the box, which its cells divide evenly");
    uint32_t joined MEANING("Axes whose two ends meet, bit 0 for the first");
    uint32_t open MEANING("Sides past which the solution is 0, where every other lets nothing through: bits 0 to 2 where an axis starts, 3 to 5 where it ends");
} multigrid_box;

typedef struct multigrid_sweep {
    multigrid_box box;
    uint32_t parity;
} multigrid_sweep;

typedef struct multigrid_bottom {
    multigrid_box box;
    uint32_t sweeps PARAMETER(parameter_unit_one, 1, multigrid_most_sweeps, "Times every cell relaxes");
    float relaxation PARAMETER(parameter_unit_one, 0.0F, 2.0F, "Share of the change each relaxation takes") USUAL(1.0F, 1.9F);
} multigrid_bottom;

static_assert(multigrid_bottom_cells % multigrid_bottom_lanes == 0);
static_assert(sizeof(multigrid_box) == 20U && sizeof(multigrid_sweep) == 24U && sizeof(multigrid_bottom) == 28U && alignof(multigrid_bottom) == 4U);

#ifndef __METAL_VERSION__
}

#pragma clang assume_nonnull begin

namespace graphics::imaging {

class Multigrid {
public:
    struct Level {
        std::array<std::uint32_t, 3> cells;
        scheduling_resource_kind kind;
        scheduling::Resource faces{};
        scheduling::Resource drains{};
        scheduling_format format{scheduling_format_r32_float};
    };

    struct Equation {
        scheduling::Resource solution;
        scheduling::Resource source;
    };

    Multigrid(scheduling::Plan& plan, const multigrid_box& box, const Level& finest, float reach = std::numeric_limits<float>::infinity());

    auto solve(scheduling::Plan& plan, const Equation& equation, std::uint32_t cycles) const -> void;
    auto steer(scheduling::Plan& plan, const Equation& equation, std::uint32_t cycles) const -> void;

private:
    auto cycle(scheduling::Plan& plan, const Equation& equation, bool guessed, std::size_t level = 0U) const -> void;
    auto sweep(scheduling::Plan& plan, const Level& fine, const Equation& equation, bool blank, scheduling::Resource corrected = {}) const -> void;
    auto descend(scheduling::Plan& plan, const Equation& equation, bool guessed, std::size_t level) const -> void;
    auto settle(scheduling::Plan& plan, const Equation& equation, bool guessed) const -> void;

    multigrid_box box_;
    std::vector<Level> levels_;
    bool local_{};
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto coarsenable(std::uint32_t length) -> std::uint32_t;

}

#pragma clang assume_nonnull end

#endif
