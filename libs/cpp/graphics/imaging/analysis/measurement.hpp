#pragma once

#include "graphics/shading/kernel.h"
#include "graphics/shading/parameter.h"
#include "measurement.h"

#ifndef __METAL_VERSION__
#include <cstdint>
#include <span>

#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hpp"
#endif

// --- [VALUES] --------------------------------------------------------------------------

enum : uint32_t { measured_tile_side = 64U, measured_group_side = 16U, measured_part_rows = 7U, measured_batch_rows = 16U };

enum : uint32_t { quantities_constant_whole MEANING("1 for all four lanes of a reading, in place of three and the weight") };

enum : uint32_t { ranks_most_digits = 1U << 20U, palette_lanes = 6U };

// --- [TYPES] ---------------------------------------------------------------------------

struct Measured_place {
    metal_grid_origin origin MEANING("Pixel of the whole picture at the first pixel of the one given");
    metal_grid_origin whole;
    uint32_t pixels MEANING("Pixels of the region in the whole picture");
};

struct Placed_reading {
    Imaging_measured settings MEANING("Its region holds those pixels of the picture given that count, its center those of the whole");
    Measured_place place;
};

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
    uint32_t bits MEANING("Bits of that digit");
    imaging_ranks_order order;
};

struct Ranks_found {
    uint64_t key MEANING("Digits found so far. They rise with the share");
    uint32_t before MEANING("Pixels alike in those digits that rank before the one looked for");
    uint32_t total MEANING("Pixels ranked");
};

struct Palette_sums {
    uint32_t words MEANING("Low and high word of red, green, blue, the place across and down, and the weight, in steps of 2^-19")[palette_lanes][2];
};

static_assert(sizeof(Placed_reading) == 160U && sizeof(Measured_batch) == 24U && sizeof(Ranked_share) == 8U && sizeof(Ranks_turn) == 16U && sizeof(Ranks_found) == 16U && sizeof(Palette_sums) == 48U);

#ifndef __METAL_VERSION__
#pragma clang assume_nonnull begin

namespace graphics::imaging {

struct Measured_pictures {
    scheduling::Resource picture;
    scheduling::Resource other{};
    scheduling::Resource ranks{};
    scheduling::Resource selection{};
};

struct Measured_source {
    Measured_pictures pictures;
    Placed_reading reading;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto placed(const Imaging_measured& reading, std::uint32_t width, std::uint32_t height, const imaging_part& part = {}) -> Placed_reading;

inline auto rank_table(const imaging_ranks& ranks) -> scheduling_resource { return scheduling::plane(scheduling_format_rgba32_float, static_cast<std::uint32_t>(ranks.count), 1U); }

auto measured_rows(
    scheduling::Plan& plan, const Measured_pictures& pictures, std::span<const Placed_reading> rows, scheduling::Resource table, std::uint32_t first = 0U, const scheduling::Kept& earlier = {})
    -> scheduling::Resource;

auto followed(scheduling::Plan& plan, scheduling::Resource table, const scheduling_resource& content, std::uint32_t pair, const Imaging_followed& settings) -> scheduling::Resource;

auto ranked(scheduling::Plan& plan, const Measured_source& source, const scheduling_resource& content, const imaging_ranks& ranks, const scheduling_resource& table, bool parted = false)
    -> scheduling::Resource;

}

#pragma clang assume_nonnull end
#endif
