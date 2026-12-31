#include "plan.h"

#include <algorithm>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <functional>
#include <optional>

#include "data/outcomes/borrowed.hxx"
#include "data/outcomes/traversal.hxx"
#include "data/parameters/parameter.h"

#include "errors.hxx"
#include "plan.hxx"

namespace graphics::scheduling {

// --- [OPERATIONS] ----------------------------------------------------------------------

extern "C" auto scheduling_tiles(const scheduling_region* _Nullable COUNTED_BY(count) regions,
    std::size_t count,
    std::size_t width,
    std::size_t height,
    std::size_t depth,
    scheduling_tile_writer write,
    void* __attribute__((noescape)) context) noexcept -> std::size_t {
    return contain([&] -> std::expected<std::size_t, Failure> { return tile_rows(data::outcomes::borrowed(regions, count), {width, height, depth}, std::bind_front(write, context)); }).value_or(0UZ);
}

extern "C" auto scheduling_first_frame(std::uint64_t frame, std::uint64_t held, scheduling_frame_reader earlier, void* __attribute__((noescape)) context) noexcept -> std::uint64_t {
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
