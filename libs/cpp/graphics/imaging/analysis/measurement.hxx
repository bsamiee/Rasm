#pragma once

#include "data/parameters/parameter.h"
#include "data/parameters/vectors.h"
#include "graphics/shading/kernel.h"
#include "graphics/shading/primitives.h"
#include "measurement.h"

#ifndef __METAL_VERSION__
#include <cstdint>
#include <span>

#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hxx"
#endif

// --- [VALUES] --------------------------------------------------------------------------

CONSTANT uint32_t measured_tile_side = 64U;
CONSTANT uint32_t measured_group_side = 16U;
CONSTANT uint32_t measured_part_rows = 7U;
CONSTANT uint32_t measured_batch_rows = 16U;

CONSTANT uint32_t quantities_constant_whole MEANING("1 for all four lanes of a reading, in place of three and the weight") = 0U;

CONSTANT uint32_t ranks_most_digits = 1U << 20U;
CONSTANT uint32_t palette_lanes = 6U;
CONSTANT uint32_t palette_slots MEANING("Pixels kept to find the one farthest from every color, each the farthest of those that share its place in a row of as many") = 1U << 12U;

// --- [TYPES] ---------------------------------------------------------------------------

struct Measured_place {
    shading_kernel_origin origin MEANING("Pixel of the whole picture at the first pixel of the one given");
    shading_kernel_origin whole;
    uint32_t pixels MEANING("Pixels of the region in the whole picture");
    shading_sample_region region MEANING("Pixels of the whole picture the reading takes, in whichever part they lie");
    packed_float3x2 alignment MEANING("Place in the whole picture to place in the second one, both from 0 to 1. All 0 for the same pixel");
};

struct Placed_reading {
    imaging_measured settings MEANING("Its region holds those pixels of the picture given that count, its center those of the whole");
    Measured_place place;
};

struct Measured_batch {
    shading_sample_region region MEANING("Pixels any of the readings takes");
    uint32_t count MEANING("Readings one pass takes from the picture");
    uint32_t first MEANING("Row of the table the first of them goes to, the others below it");
};

struct Placed_scope {
    imaging_scope scope;
    Measured_place place;
    uint64_t first MEANING("Place of its first bin among those of every scope");
};

struct Scope_batch {
    uint32_t count MEANING("Scopes one pass counts");
    uint64_t bins MEANING("Bins of all of them");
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

static_assert(sizeof(Placed_reading) == 200U && sizeof(Placed_scope) == 312U && sizeof(Scope_batch) == 16U && sizeof(Measured_batch) == 24U && sizeof(Ranked_share) == 8U && sizeof(Ranks_turn) == 16U
              && sizeof(Ranks_found) == 16U);

#ifndef __METAL_VERSION__
#pragma clang assume_nonnull begin

namespace graphics::imaging {

struct Measured_pictures {
    scheduling::Resource picture{};
    scheduling::Resource other{};
    scheduling::Resource ranks{};
    scheduling::Resource selection{};
};

struct Measured_source {
    Measured_pictures pictures{};
    Placed_reading reading{};
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto placed(const imaging_measured& reading, std::uint32_t width, std::uint32_t height, const imaging_part& part = {}) -> Placed_reading;

inline auto rank_table(const imaging_ranks& ranks) -> scheduling_resource { return scheduling::plane(scheduling_format_rgba32_float, static_cast<std::uint32_t>(ranks.count), 1U); }

auto measured_rows(
    scheduling::Plan& plan, const Measured_pictures& pictures, std::span<const Placed_reading> rows, scheduling::Resource table, std::uint32_t first = 0U, const scheduling::Kept& earlier = {})
    -> scheduling::Resource;

auto followed(scheduling::Plan& plan, scheduling::Resource table, const scheduling_resource& content, std::uint32_t pair, const imaging_followed& settings) -> scheduling::Resource;

auto ranked(scheduling::Plan& plan, const Measured_source& source, const scheduling_resource& content, const imaging_ranks& ranks, const scheduling_resource& table, bool parted = false)
    -> scheduling::Resource;

}

#pragma clang assume_nonnull end
#endif
