#pragma once

#include <algorithm>
#include <cstddef>
#include <optional>
#include <span>
#include <vector>

#include "data/outcomes/traversal.hxx"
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
    starts.reserve(1UZ + std::min(most, bytes.size() / sizeof(parameter_step)));
    const auto end = data::outcomes::iterate(0UZ, [&](std::size_t start) {
        const auto rest = bytes.subspan(start);
        const auto size = std::size_t{loaded<parameter_step>(rest).stride};
        const auto next = [&] {
            starts.push_back(start);
            return start + size;
        };
        return starts.size() < most && size >= sizeof(parameter_step) && size <= rest.size() ? std::optional{next()} : std::nullopt;
    });
    starts.push_back(end);
    return starts;
}

}
