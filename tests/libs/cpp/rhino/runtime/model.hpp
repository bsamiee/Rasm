#pragma once

#include <algorithm>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <format>
#include <iterator>
#include <optional>
#include <ranges>
#include <span>
#include <string>
#include <utility>
#include <vector>

#include "rhino/runtime/handles.hpp"
#include "rhino/runtime/runtime.h"
#include "rhino/runtime/status.hpp"

namespace rasm::rhino::tests {

// --- [MODELS] --------------------------------------------------------------------------

struct Issued {
    RasmRhinoHandle handle;
    std::optional<int> value;
};

struct Model {
    Pool<int> pool;
    std::vector<Issued> issued;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

inline auto same(RasmRhinoHandle left, RasmRhinoHandle right) -> bool { return left.index == right.index && left.generation == right.generation; }

inline auto disagreement(const Model& model, std::size_t step) -> std::optional<std::string> {
    for (const Issued& each : model.issued) {
        const std::expected<int, Refusal> found = model.pool.find(each.handle).transform([](int value) { return value; });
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
    const auto live = std::ranges::count_if(model.issued, [](const Issued& each) { return each.value.has_value(); });
    const auto listed = std::ranges::distance(model.pool.entries());
    return live == listed ? std::nullopt : std::optional{std::format("step {}: pool lists {} entries where the model holds {}", step, listed, live)};
}

inline auto issue(Model& model, bool accepted, int value, std::size_t step) -> std::optional<std::string> {
    std::optional<RasmRhinoHandle> given;
    const std::expected<RasmRhinoHandle, Refusal> added = model.pool.add([&given, accepted, value](RasmRhinoHandle handle) {
        given = handle;
        return accepted ? std::expected<int, Refusal>{value} : std::unexpected{Refusal::Declined};
    });
    if (!given || std::ranges::any_of(model.issued, [&given](const Issued& each) { return same(each.handle, *given); })) {
        return std::format("step {}: add gave its factory a handle issued before", step);
    }
    if (added.has_value() != accepted || (added && !same(*added, *given))) {
        return std::format("step {}: add answered other than its factory", step);
    }
    model.issued.push_back({.handle = *given, .value = accepted ? std::optional{value} : std::nullopt});
    return std::nullopt;
}

inline auto drop(Model& model, bool removing, std::uint8_t argument, std::size_t step) -> std::optional<std::string> {
    if (model.issued.empty()) {
        return std::nullopt;
    }
    Issued& chosen = model.issued[argument % model.issued.size()];
    if (removing && model.pool.remove(chosen.handle).has_value() != chosen.value.has_value()) {
        return std::format("step {}: remove of handle {}:{} disagrees with its liveness", step, chosen.handle.index, chosen.handle.generation);
    }
    if (!removing) {
        model.pool.release(chosen.handle);
    }
    chosen.value = std::nullopt;
    return std::nullopt;
}

inline auto replayed(std::span<const std::uint8_t> program) -> std::optional<std::string> {
    Model model;
    for (const std::size_t step : std::views::iota(0UZ, program.size() / 2UZ)) {
        const unsigned operation = program[2UZ * step] % 4U;
        const std::uint8_t argument = program[(2UZ * step) + 1UZ];
        std::optional<std::string> failed = operation < 2U ? issue(model, operation == 0U, static_cast<int>(step), step) : drop(model, operation == 2U, argument, step);
        failed = failed ? std::move(failed) : disagreement(model, step);
        if (failed) {
            return failed;
        }
    }
    return std::nullopt;
}

}
