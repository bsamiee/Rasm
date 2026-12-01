#pragma once

#include <algorithm>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <format>
#include <optional>
#include <ranges>
#include <span>
#include <string>
#include <vector>

#include "runtime/handles.hpp"
#include "runtime/runtime.h"

namespace rasm::rhino::tests {

// --- [MODELS] --------------------------------------------------------------------------

struct Issued {
    RasmRhinoHandle handle;
    std::optional<int> value;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

inline auto same(RasmRhinoHandle left, RasmRhinoHandle right) -> bool { return left.index == right.index && left.generation == right.generation; }

inline auto disagreement(const Pool<int>& pool, std::span<const Issued> issued, std::size_t step) -> std::optional<std::string> {
    for (const Issued& each : issued) {
        const std::expected<int, Refusal> found = pool.find(each.handle).transform([](int value) { return value; });
        const std::expected<int, Refusal> wanted = each.value ? std::expected<int, Refusal>{*each.value} : std::unexpected{Refusal::Missing};
        if (found != wanted) {
            return std::format("step {}: handle {}:{} resolves {} where the model holds {}",
                               step,
                               each.handle.index,
                               each.handle.generation,
                               found.has_value() ? std::format("{}", *found) : "a refusal",
                               each.value ? std::format("{}", *each.value) : "nothing");
        }
    }
    const auto live = std::ranges::count_if(issued, [](const Issued& each) { return each.value.has_value(); });
    const auto listed = std::ranges::distance(pool.entries());
    return live == listed ? std::nullopt : std::optional{std::format("step {}: pool lists {} entries where the model holds {}", step, listed, live)};
}

inline auto replayed(std::span<const std::uint8_t> program) -> std::optional<std::string> {
    Pool<int> pool;
    std::vector<Issued> issued;
    for (const std::size_t step : std::views::iota(0UZ, program.size() / 2UZ)) {
        const unsigned operation = program[2UZ * step] % 4U;
        const std::uint8_t argument = program[(2UZ * step) + 1UZ];
        const int value = static_cast<int>(step);
        if (operation < 2U) {
            std::optional<RasmRhinoHandle> given;
            const std::expected<RasmRhinoHandle, Refusal> added = pool.add([&given, operation, value](RasmRhinoHandle handle) {
                given = handle;
                return operation == 0U ? std::expected<int, Refusal>{value} : std::unexpected{Refusal::Declined};
            });
            if (!given || std::ranges::any_of(issued, [&given](const Issued& each) { return same(each.handle, *given); })) {
                return std::format("step {}: add gave its factory a handle issued before", step);
            }
            if (added.has_value() != (operation == 0U) || (added && !same(*added, *given))) {
                return std::format("step {}: add answered other than its factory", step);
            }
            issued.push_back({.handle = *given, .value = operation == 0U ? std::optional{value} : std::nullopt});
        } else if (!issued.empty()) {
            Issued& chosen = issued[argument % issued.size()];
            if (operation == 2U && pool.remove(chosen.handle).has_value() != chosen.value.has_value()) {
                return std::format("step {}: remove of handle {}:{} disagrees with its liveness", step, chosen.handle.index, chosen.handle.generation);
            }
            if (operation == 3U) {
                pool.release(chosen.handle);
            }
            chosen.value = std::nullopt;
        }
        if (std::optional<std::string> found = disagreement(pool, issued, step)) {
            return found;
        }
    }
    return std::nullopt;
}

}
