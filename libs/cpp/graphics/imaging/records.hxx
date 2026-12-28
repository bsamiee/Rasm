#pragma once

#include <algorithm>
#include <cstddef>
#include <optional>
#include <span>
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
    std::vector<std::size_t> starts;
    const auto advance = [&](this const auto& next, std::size_t start) -> void {
        starts.push_back(start);
        const auto rest = bytes.subspan(start);
        const auto size = std::size_t{loaded<parameter_step>(rest).stride};
        const auto following = starts.size() <= most && size >= sizeof(parameter_step) && size <= rest.size() ? std::optional{start + size} : std::nullopt;
        std::ranges::for_each(following, next);
    };
    advance(0UZ);
    return starts;
}

}
