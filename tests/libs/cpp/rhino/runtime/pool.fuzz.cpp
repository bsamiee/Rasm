#include <fuzzer/FuzzedDataProvider.h>
#include <magic_enum/magic_enum.hpp>

#include <algorithm>
#include <cstddef>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <expected>
#include <format>
#include <iterator>
#include <map>
#include <optional>
#include <print>
#include <ranges>
#include <string>
#include <tuple>
#include <utility>

#include "rhino/runtime/handles.hpp"
#include "rhino/runtime/runtime.h"
#include "rhino/runtime/status.hpp"

namespace {

using rasm::rhino::Pool;
using rasm::rhino::Refusal;

// --- [TYPES] ---------------------------------------------------------------------------

using Outcome = std::expected<int, Refusal>;

enum class Command : std::uint8_t {
    Accept,
    Decline,
    Remove,
    Take,
};

struct Order {
    auto operator()(RasmRhinoHandle left, RasmRhinoHandle right) const -> bool { return std::tie(left.index, left.generation, left.pool) < std::tie(right.index, right.generation, right.pool); }
};

// --- [CONSTANTS] -----------------------------------------------------------------------

constexpr std::uint32_t serial = 7U;

// --- [MODELS] --------------------------------------------------------------------------

struct Model {
    Pool<int> pool{serial};
    std::map<RasmRhinoHandle, std::optional<int>, Order> issued;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto described(const Outcome& outcome) -> std::string { return outcome ? std::format("value {}", *outcome) : std::format("refusal {}", magic_enum::enum_name(outcome.error())); }

auto wanted(const Model& model, RasmRhinoHandle handle) -> Outcome {
    const auto record = model.issued.find(handle);
    return handle.pool != serial ? Outcome{std::unexpect, Refusal::Mismatched} : record != model.issued.end() && record->second ? Outcome{*record->second} : Outcome{std::unexpect, Refusal::Missing};
}

auto got(const Model& model, RasmRhinoHandle handle) -> Outcome {
    return model.pool.find(handle).transform([](int value) { return value; });
}

auto probe(const Model& model, RasmRhinoHandle handle, std::size_t step) -> std::optional<std::string> {
    const Outcome found = got(model, handle);
    const Outcome want = wanted(model, handle);
    return found == want ? std::nullopt
                         : std::optional{std::format("step {}: find {}:{}:{} gave {}, model holds {}", step, handle.index, handle.generation, handle.pool, described(found), described(want))};
}

auto listed(const Model& model, std::size_t step) -> std::optional<std::string> {
    std::map<RasmRhinoHandle, int, Order> entries;
    for (const auto [handle, value] : model.pool.entries()) {
        if (!entries.emplace(handle, value.get()).second) {
            return std::format("step {}: entries list handle {}:{} twice", step, handle.index, handle.generation);
        }
    }
    const std::map<RasmRhinoHandle, int, Order> live = model.issued | std::views::filter([](const auto& record) { return record.second.has_value(); })
                                                       | std::views::transform([](const auto& record) { return std::pair{record.first, *record.second}; })
                                                       | std::ranges::to<std::map<RasmRhinoHandle, int, Order>>();
    return entries == live ? std::nullopt : std::optional{std::format("step {}: entries list {} values, model holds {} live", step, entries.size(), live.size())};
}

auto disagreement(const Model& model, std::size_t step) -> std::optional<std::string> {
    const std::uint32_t past = std::ranges::fold_left(
        model.issued | std::views::keys | std::views::transform(&RasmRhinoHandle::index), 0U, [](std::uint32_t most, std::uint32_t index) { return std::max(most, index + 1U); });
    for (const RasmRhinoHandle handle : model.issued | std::views::keys) {
        for (const RasmRhinoHandle forged : {
                 handle,
                 RasmRhinoHandle{.index = handle.index, .generation = handle.generation, .pool = serial + 1U},
                 RasmRhinoHandle{.index = handle.index, .generation = handle.generation + 1U, .pool = serial},
                 RasmRhinoHandle{.index = handle.index, .generation = handle.generation - 1U, .pool = serial},
                 RasmRhinoHandle{.index = past, .generation = handle.generation, .pool = serial},
                 RasmRhinoHandle{.index = past, .generation = handle.generation, .pool = serial + 1U},
             }) {
            if (std::optional<std::string> failed = probe(model, forged, step)) {
                return failed;
            }
        }
    }
    return listed(model, step);
}

auto issue(Model& model, bool accepted, std::size_t step) -> std::optional<std::string> {
    const int value = static_cast<int>(step) + 1;
    std::optional<RasmRhinoHandle> given;
    int calls = 0;
    const std::expected<RasmRhinoHandle, Refusal> added = model.pool.add([&given, &calls, accepted, value](RasmRhinoHandle handle) {
        given = handle;
        calls += 1;
        return accepted ? Outcome{value} : Outcome{std::unexpect, Refusal::Declined};
    });
    if (calls != 1 || !given || given->pool != serial || model.issued.contains(*given)) {
        return std::format("step {}: add called its factory {} times, last with a handle issued before or of another pool", step, calls);
    }
    if (added != (accepted ? std::expected<RasmRhinoHandle, Refusal>{*given} : std::expected<RasmRhinoHandle, Refusal>{std::unexpect, Refusal::Declined})) {
        return std::format("step {}: add answered other than its factory", step);
    }
    model.issued.emplace(*given, accepted ? std::optional{value} : std::nullopt);
    return std::nullopt;
}

auto retire(Model& model, bool taking, FuzzedDataProvider& input, std::size_t step) -> std::optional<std::string> {
    if (model.issued.empty()) {
        return std::nullopt;
    }
    const auto chosen = std::next(model.issued.begin(), static_cast<std::ptrdiff_t>(input.ConsumeIntegralInRange<std::size_t>(0UZ, model.issued.size() - 1UZ)));
    const RasmRhinoHandle handle = chosen->first;
    const Outcome want = wanted(model, handle);
    const Outcome answered = taking ? model.pool.take(handle) : model.pool.remove(handle).transform([held = want.value_or(0)] { return held; });
    chosen->second = std::nullopt;
    return answered == want
               ? std::nullopt
               : std::optional{std::format("step {}: {} of {}:{} gave {}, model holds {}", step, taking ? "take" : "remove", handle.index, handle.generation, described(answered), described(want))};
}

auto applied(Model& model, FuzzedDataProvider& input, std::size_t step) -> std::optional<std::string> {
    switch (input.PickValueInArray(magic_enum::enum_values<Command>())) {
    case Command::Accept:
        return issue(model, true, step);
    case Command::Decline:
        return issue(model, false, step);
    case Command::Remove:
        return retire(model, false, input, step);
    case Command::Take:
        return retire(model, true, input, step);
    }
}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

extern "C" int LLVMFuzzerTestOneInput(const std::uint8_t* data, std::size_t size);

extern "C" int LLVMFuzzerTestOneInput(const std::uint8_t* data, std::size_t size) {
    FuzzedDataProvider input{data, size};
    Model model;
    for (std::size_t step = 0UZ; input.remaining_bytes() != 0UZ; ++step) {
        if (const std::optional<std::string> failed = applied(model, input, step).or_else([&model, step] { return disagreement(model, step); })) {
            std::println(stderr, "{}", *failed);
            std::abort();
        }
    }
    return 0;
}
