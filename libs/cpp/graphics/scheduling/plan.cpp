#include "plan.h"

#include <algorithm>
#include <array>
#include <cstdint>
#include <optional>
#include <ranges>
#include <set>
#include <span>

#include "data/outcomes/borrowed.hxx"
#include "data/outcomes/traversal.hxx"

namespace graphics::scheduling {

// --- [OPERATIONS] ----------------------------------------------------------------------

extern "C" auto scheduling_tiles(const scheduling_region* regions, std::size_t count, std::size_t width, std::size_t height, std::size_t depth, scheduling_tile_writer write, void* context) noexcept
    -> std::size_t {
    std::set<std::array<std::size_t, 3>> tiles{};
    std::ranges::for_each(data::outcomes::borrowed(regions, count), [&](const scheduling_region& region) {
        const auto along = [&](std::size_t axis, std::size_t side) {
            const auto first = std::span{region.origin}[axis];
            return std::views::iota(first / side, (first + std::span{region.extent}[axis] + side - 1U) / side);
        };
        std::ranges::for_each(std::views::cartesian_product(along(2U, depth), along(1U, height), along(0U, width)), [&](const auto& at) {
            const auto& [z, y, x] = at;
            tiles.insert({z, y, x});
        });
    });
    const auto beside = [](const auto& a, const auto& b) static { return a[0] == b[0] && a[1] == b[1] && a[2] + 1U == b[2]; };
    return std::ranges::fold_left(tiles | std::views::chunk_by(beside), 0UZ, [&](std::size_t offset, const auto& row) {
        const auto& [z, y, x] = row.front();
        const auto length = row.back()[2] - x + 1U;
        write(context, x, y, z, length, offset);
        return offset + length;
    });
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
