#pragma once

#include "measurement.h"

#ifndef __METAL_VERSION__
#include <algorithm>
#include <array>
#include <cstdint>
#include <span>

#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hpp"
#endif

// --- [VALUES] --------------------------------------------------------------------------

enum : uint32_t { measured_tile_side = 64U, measured_group_side = 16U, measured_part_rows = 7U, measured_batch_rows = 16U };

enum : uint32_t { ranks_digits = 1U << 8U, ranks_digit_bits = 8U, palette_lanes = 6U };

// --- [TYPES] ---------------------------------------------------------------------------

struct Measured_batch {
    Sample_region region MEANING("Pixels any of the readings takes");
    uint32_t count MEANING("Readings one pass takes from the picture");
    uint32_t first MEANING("Row of the table the first of them goes to, the others below it");
};

struct Ranked_share {
    float share;
    uint32_t column MEANING("Texel of the table it goes to");
};

struct Ranks_turn {
    uint32_t count MEANING("Shares looked for");
    uint32_t shift MEANING("Lowest bit of the digit this turn finds, from the highest of 64 down. A key holds the value in its upper word and the place in the picture in its lower one");
    imaging_ranks_order order;
};

struct Ranks_found {
    uint64_t key MEANING("Digits found so far. They rise with the share");
    uint32_t before MEANING("Pixels alike in those digits that rank before the one looked for");
    uint32_t total MEANING("Pixels ranked");
};

struct Scored_lane {
    uint32_t lane MEANING("Lane of the reading that is scored");
    uint32_t count MEANING("Pixels of the picture");
};

struct Palette_sums {
    uint32_t words MEANING("Low and high word of red, green, blue, the place across and down, and the weight, in steps of 2^-19")[palette_lanes][2];
};

static_assert(sizeof(Measured_batch) == 24U && sizeof(Ranked_share) == 8U && sizeof(Ranks_turn) == 12U && sizeof(Ranks_found) == 16U && sizeof(Scored_lane) == 8U && sizeof(Palette_sums) == 48U);

#ifndef __METAL_VERSION__
#pragma clang assume_nonnull begin

namespace graphics::imaging {

struct Measured_pictures {
    scheduling::Resource picture;
    scheduling::Resource other{};
    scheduling::Resource selection{};
    scheduling::Resource ranks{};
};

// --- [OPERATIONS] ----------------------------------------------------------------------

constexpr auto region_extent(const Sample_region& region) -> std::array<std::uint32_t, 2> {
    return {static_cast<std::uint32_t>(std::max(region.right - region.left, 0)), static_cast<std::uint32_t>(std::max(region.bottom - region.top, 0))};
}

inline auto rank_table(const imaging_ranks& ranks) -> scheduling_resource { return scheduling::plane(scheduling_format_rgba32_float, static_cast<std::uint32_t>(ranks.count), 1U); }

auto measured_rows(scheduling::Plan& plan, const Measured_pictures& pictures, std::span<const Imaging_measured> rows, scheduling::Resource table, std::uint32_t first) -> scheduling::Resource;

auto measured_rows(scheduling::Plan& plan, const Measured_pictures& pictures, std::span<const Imaging_measured> rows, const scheduling_resource& table) -> scheduling::Resource;

auto followed(scheduling::Plan& plan, scheduling::Resource table, const scheduling_resource& content, std::uint32_t pair, const Imaging_followed& settings) -> scheduling::Resource;

auto ranked(
    scheduling::Plan& plan, const Measured_pictures& pictures, const Imaging_measured& reading, const scheduling_resource& content, const imaging_ranks& ranks, const scheduling_resource& table)
    -> scheduling::Resource;

}

#pragma clang assume_nonnull end
#endif
