#include "plan.h"

#include <algorithm>
#include <array>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <optional>
#include <ranges>
#include <span>
#include <vector>

#include "data/outcomes/borrowed.hxx"
#include "data/outcomes/traversal.hxx"

#include "errors.hxx"

namespace graphics::scheduling {

// --- [OPERATIONS] ----------------------------------------------------------------------

extern "C" auto scheduling_tiles(
    const scheduling_region* _Nullable regions, std::size_t count, std::size_t width, std::size_t height, std::size_t depth, scheduling_tile_writer write, void* context) noexcept -> std::size_t {
    const auto cover = [&] -> std::expected<std::size_t, Failure> {
        std::vector<std::array<std::size_t, 4>> rows;
        const auto filled = [](const scheduling_region& box) static { return !std::ranges::contains(box.extent, 0U); };
        std::ranges::for_each(data::outcomes::borrowed(regions, count) | std::views::filter(filled), [&](const scheduling_region& region) {
            const auto along = [&](std::size_t axis, std::size_t side) {
                const auto first = std::size_t{std::span{region.origin}[axis]};
                const auto length = std::span{region.extent}[axis];
                return std::views::iota(first / side, (first + length - 1U) / side + 1U);
            };
            const auto across = along(0U, width);
            std::ranges::for_each(
                along(2U, depth), [&](std::size_t z) { std::ranges::for_each(along(1U, height), [&](std::size_t y) { rows.push_back({z, y, across.front(), across.back() + 1U}); }); });
        });
        std::ranges::sort(rows);
        std::size_t offset{};
        const auto emit = [&](const auto& row) {
            const auto& [z, y, x, end] = row;
            write(context, x, y, z, end - x, offset);
            offset += end - x;
        };
        const auto merged = std::ranges::fold_left_first(rows, [&](auto held, const auto& row) {
            const bool joins = held[0] == row[0] && held[1] == row[1] && row[2] <= held[3];
            const auto separate = [&] {
                emit(held);
                return row;
            };
            return joins ? std::array{held[0], held[1], held[2], std::max(held[3], row[3])} : separate();
        });
        std::ranges::for_each(merged, emit);
        return offset;
    };
    return width != 0U && height != 0U && depth != 0U ? contain(cover).value_or(0UZ) : 0UZ;
}

extern "C" auto scheduling_first_frame(std::uint64_t frame, std::uint64_t held, scheduling_frame_reader earlier, void* context) noexcept -> std::uint64_t {
    struct Walk {
        std::uint64_t left;
        std::uint64_t first;
        std::uint64_t longest;
        std::uint64_t carried;
    };

    const auto asked = [&](const Walk& walk) {
        const auto at = walk.left - 1U;
        std::uint64_t carried{};
        const std::uint64_t counted = earlier(context, at, &carried);
        const auto needed = counted == 0U ? at : std::min(counted - 1U, at);
        const bool changed = (walk.carried & ~carried) != 0U;
        const bool decides = changed || at > walk.first;
        const auto longest = changed ? std::uint64_t{} : walk.longest;
        const auto reached = needed == 0U ? at : needed > longest ? std::min(walk.first, at - needed) : walk.first;
        const bool alone = decides && needed == 0U;
        return Walk{.left = at, .first = decides ? reached : walk.first, .longest = decides ? std::max(longest, needed) : walk.longest, .carried = alone ? carried : walk.carried & carried};
    };
    const auto walked = data::outcomes::iterate(asked({.left = frame + 1U, .first = frame, .longest = 0U, .carried = ~std::uint64_t{}}), [&](const Walk& walk) {
        const bool open = walk.carried != 0U && walk.left > 0U;
        const bool asks = walk.left > held + 1U ? open || walk.left > walk.first + 1U : open && walk.first > held + 1U;
        return asks ? std::optional{asked(walk)} : std::nullopt;
    });
    return walked.carried != 0U && walked.left > 0U ? held : std::max(walked.first, held);
}

}
