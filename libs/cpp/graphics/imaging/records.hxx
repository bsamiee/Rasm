#pragma once

#include <algorithm>
#include <cstddef>
#include <span>
#include <utility>
#include <vector>

#include "data/parameters/parameter.h"

namespace graphics::imaging {

// --- [OPERATIONS] ----------------------------------------------------------------------

template <typename Value>
auto loaded(std::span<const std::byte> bytes) -> Value {
    Value held{};
    std::ranges::copy(bytes.first(std::min(sizeof(Value), bytes.size())), std::as_writable_bytes(std::span{&held, 1UZ}).begin());
    return held;
}

inline auto step_starts(std::span<const std::byte> bytes, std::size_t most) -> std::vector<std::size_t> {
    const auto advance = [&](this const auto& next, std::vector<std::size_t> starts) -> std::vector<std::size_t> {
        const auto start = starts.back();
        const auto rest = bytes.subspan(start);
        const auto size = std::size_t{loaded<parameter_step>(rest).stride};
        const auto following = [&] {
            starts.push_back(start + size);
            return next(std::move(starts));
        };
        return starts.size() <= most && size >= sizeof(parameter_step) && size <= rest.size() ? following() : std::move(starts);
    };
    return advance({0UZ});
}

}
