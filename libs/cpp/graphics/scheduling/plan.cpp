#include "plan.h"

#include <algorithm>
#include <cstdint>
#include <optional>

#include "data/outcomes/traversal.hpp"

namespace graphics::scheduling {

namespace {

struct Walk {
    std::uint64_t frame;
    std::uint64_t first;
    std::uint64_t longest;
};

}

// --- [INTERFACE]

extern "C" auto scheduling_first_frame(std::uint64_t frame, std::uint64_t held, scheduling_frame_reader earlier, void* context) noexcept -> std::uint64_t {
    const auto asked = [&](const Walk& walk) {
        const std::uint64_t counted = earlier(context, walk.frame);
        const auto needed = counted == 0U ? walk.frame : std::min(counted - 1U, walk.frame);
        const auto first = needed > walk.longest ? std::min(walk.first, walk.frame - needed) : walk.first;
        return counted == 1U ? Walk{.frame = walk.frame, .first = walk.frame, .longest = 0U}
                             : Walk{.frame = std::max(walk.frame, std::uint64_t{1U}) - 1U, .first = first, .longest = std::max(walk.longest, needed)};
    };
    const auto walked = data::outcomes::iterate(
        asked({.frame = frame, .first = frame, .longest = 0U}), [&](const Walk& walk) { return walk.frame > std::max(walk.first, held) ? std::optional{asked(walk)} : std::nullopt; });
    return std::max(walked.first, held);
}

}
