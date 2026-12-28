#include "ornament.h"

#include <algorithm>
#include <cmath>
#include <cstdint>
#include <new>
#include <numeric>
#include <ranges>
#include <vector>

#include "graphics/shading/fields/lowering.h"
#include "graphics/shading/fields/ornament.h"

#pragma clang assume_nonnull begin

namespace {

// --- [TYPES] ---------------------------------------------------------------------------

struct Piece {
    float from;
    float to;
    std::uint32_t row;
    std::uint32_t kind;
};

struct Coursing {
    std::vector<Piece> pieces;
    float length;
    std::uint32_t rows;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto coursed(const imaging_courses& courses) -> Coursing {
    constexpr std::uint32_t most_pieces = 64U;
    const std::uint32_t pair = courses.alternating != 0U ? 2U : 1U;
    const std::uint32_t shifted = std::min(courses.offset_every, 16U);
    const std::uint32_t squashed = std::min(courses.squash_every, 16U);
    const std::uint32_t rows = std::lcm(std::lcm(std::max(shifted, 1U), std::max(squashed, 1U)), pair);
    const auto meets = [&](std::uint32_t count) {
        const float times = static_cast<float>(count) / courses.squash;
        return std::round(times) >= 1.0F && std::abs(times - std::round(times)) <= 0.005F * times;
    };
    const auto counts = std::views::iota(1U, most_pieces);
    const auto met = std::ranges::find_if(counts, meets);
    const std::uint32_t across = squashed <= 1U ? 1U : met == counts.end() ? most_pieces : *met;
    const float length = static_cast<float>(pair * across) * courses.width * (squashed == 1U ? courses.squash : 1.0F);
    const auto laid = [=, &courses](std::uint32_t row) {
        const bool tighter = squashed > 1U && row % squashed == 0U;
        const std::uint32_t count = pair * (tighter ? static_cast<std::uint32_t>(std::max(std::round(static_cast<float>(across) / courses.squash), 1.0F)) : across);
        const float span = length / static_cast<float>(count);
        const float start = shifted > 0U && row % shifted == 0U ? -courses.offset * span : 0.0F;
        return std::views::indices(count) | std::views::transform([=](std::uint32_t place) {
            const float from = start + static_cast<float>(place) * span;
            return Piece{from, from + span, row, pair == 2U ? (place + row) % 2U : 0U};
        });
    };
    return {std::views::indices(rows) | std::views::transform(laid) | std::views::join | std::ranges::to<std::vector>(), length, rows};
}

auto cornered(const Piece& piece) -> std::vector<shading_ornament_corner> {
    const auto low = static_cast<float>(piece.row);
    return {{{piece.from, low}}, {{piece.to, low}}, {{piece.to, low + 1.0F}}, {{piece.from, low + 1.0F}}};
}

auto dotted(const Piece& piece) -> shading_ornament_arc {
    constexpr float speck = 0x1p-11F;
    const float middle = 0.5F * (piece.from + piece.to);
    const float height = static_cast<float>(piece.row) + 0.5F;
    return {.from = {middle - speck, height}, .to = {middle + speck, height}, .bulge = 0.0F, .widths = {0.0F, 0.0F}};
}

}

// --- [EXPORTED]

auto imaging_courses_build(const imaging_courses* const courses, const shading_ornament_strap* const strap, void* _Nullable const block) noexcept -> field_made try {
    const auto [pieces, length, rows] = coursed(*courses);
    const bool dots = courses->dotted != 0U;
    const auto corners = pieces | std::views::transform(cornered) | std::views::join | std::ranges::to<std::vector>();
    const auto tiles = pieces | std::views::transform([](const Piece& piece) { return shading_ornament_tile{.corners = 4U, .kind = piece.kind, .skip = 0U}; }) | std::ranges::to<std::vector>();
    const auto arcs = pieces | std::views::transform(dotted) | std::ranges::to<std::vector>();
    const shading_ornament_design design{
        .corners = {corners.data(), static_cast<std::uint32_t>(corners.size()), 0U},
        .tiles = {tiles.data(), static_cast<std::uint32_t>(tiles.size()), 0U},
        .joins = {},
        .arcs = {arcs.data(), dots ? static_cast<std::uint32_t>(arcs.size()) : 0U, 0U},
        .choices = {},
        .symmetry = {.turns = 1U},
        .along = {length, 0.0F},
        .up = {0.0F, static_cast<float>(rows)},
        .form = dots ? shading_ornament_form_drawn : shading_ornament_form_sides
    };
    return shading_ornament_build(&design, strap, block);
} catch (const std::bad_alloc&) {
    return {.bytes = 0U, .reason = shading_ornament_reason_memory, .entry = 0U, .part = 0U, .reserved = 0U};
}

#pragma clang assume_nonnull end
