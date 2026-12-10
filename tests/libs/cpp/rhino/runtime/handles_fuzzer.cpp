#include <fuzzer/FuzzedDataProvider.h>
#include <magic_enum/magic_enum.hpp>

#include <concepts>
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
using Added = std::expected<rasm_rhino_handle, Refusal>;

enum class Factory_fault : std::uint8_t {
    thrown,
};
using Factory_response = std::expected<Outcome, Factory_fault>;

enum class Command : std::uint8_t {
    accept,
    decline,
    remove,
    take,
    throwing,
};

struct Order {
    auto operator()(rasm_rhino_handle left, rasm_rhino_handle right) const -> bool { return std::tie(left.index, left.generation, left.pool) < std::tie(right.index, right.generation, right.pool); }
};

// --- [CONSTANTS] -----------------------------------------------------------------------

constexpr std::uint32_t serial = 7U;

// --- [MODELS] --------------------------------------------------------------------------

struct Model {
    Pool<int> pool{serial};
    std::map<rasm_rhino_handle, std::optional<int>, Order> issued;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto described(const Outcome& outcome) -> std::string { return outcome ? std::format("value {}", *outcome) : std::format("refusal {}", magic_enum::enum_name(outcome.error())); }

auto wanted(const Model& model, rasm_rhino_handle handle) -> Outcome {
    const auto record = model.issued.find(handle);
    return handle.pool != serial ? Outcome{std::unexpect, Refusal::mismatched} : record != model.issued.end() && record->second ? Outcome{*record->second} : Outcome{std::unexpect, Refusal::missing};
}

auto probe(const Model& model, rasm_rhino_handle handle, std::size_t step) -> std::optional<std::string> {
    const Outcome found{model.pool.find(handle)};
    const Outcome want = wanted(model, handle);
    return found == want ? std::nullopt
                         : std::optional{std::format("step {}: find {}:{}:{} gave {}, model holds {}", step, handle.index, handle.generation, handle.pool, described(found), described(want))};
}

auto listed(const Model& model, std::size_t step) -> std::optional<std::string> {
    std::map<rasm_rhino_handle, int, Order> entries;
    for (const auto [handle, value] : model.pool.entries()) {
        if (!entries.emplace(handle, value.get()).second) {
            return std::format("step {}: entries list handle {}:{} twice", step, handle.index, handle.generation);
        }
    }
    const std::map<rasm_rhino_handle, int, Order> live = model.issued
                                                         | std::views::filter([](const auto& record) { return record.second.has_value(); })
                                                         | std::views::transform([](const auto& record) { return std::pair{record.first, *record.second}; })
                                                         | std::ranges::to<std::map<rasm_rhino_handle, int, Order>>();
    return entries == live ? std::nullopt : std::optional{std::format("step {}: entries list {} values, model holds {} live", step, entries.size(), live.size())};
}

auto disagreement(const Model& model, std::size_t step) -> std::optional<std::string> {
    const std::uint32_t past = model.issued.empty() ? 0U : model.issued.rbegin()->first.index + 1U;
    for (const rasm_rhino_handle handle : model.issued | std::views::keys) {
        for (const rasm_rhino_handle forged : {
                 handle,
                 rasm_rhino_handle{.index = handle.index, .generation = handle.generation, .pool = serial + 1U},
                 rasm_rhino_handle{.index = handle.index, .generation = handle.generation + 1U, .pool = serial},
                 rasm_rhino_handle{.index = handle.index, .generation = handle.generation - 1U, .pool = serial},
                 rasm_rhino_handle{.index = past, .generation = handle.generation, .pool = serial},
                 rasm_rhino_handle{.index = past, .generation = handle.generation, .pool = serial + 1U},
             }) {
            if (std::optional<std::string> failed = probe(model, forged, step)) {
                return failed;
            }
        }
    }
    return listed(model, step);
}

auto run_factory(Pool<int>& pool, std::invocable<rasm_rhino_handle> auto make) -> std::expected<Added, Factory_fault> try {
    return std::expected<Added, Factory_fault>{std::in_place, pool.add(std::move(make))};
} catch (Factory_fault fault) {
    return std::unexpected{fault};
}

auto issue(Model& model, Factory_response response, std::size_t step) -> std::optional<std::string> {
    std::optional<rasm_rhino_handle> given;
    int calls = 0;
    const auto added = run_factory(model.pool, [&](rasm_rhino_handle handle) -> Outcome {
        given = handle;
        calls += 1;
        if (!response) {
            throw response.error();
        }
        return *response;
    });
    if (calls != 1 || !given || given->pool != serial) {
        return std::format("step {}: add called its factory {} times, last without a handle of this pool", step, calls);
    }
    const auto want = response.transform([given](const Outcome& result) { return result.transform([given](int) { return *given; }); });
    if (added != want) {
        return std::format("step {}: add answered other than its factory", step);
    }
    const auto [_, inserted] = model.issued.emplace(*given, response && *response ? std::optional{**response} : std::nullopt);
    return inserted ? std::nullopt : std::optional{std::format("step {}: add issued handle {}:{} twice", step, given->index, given->generation)};
}

auto retire(Model& model, bool taking, FuzzedDataProvider& input, std::size_t step) -> std::optional<std::string> {
    if (model.issued.empty()) {
        return std::nullopt;
    }
    const auto chosen = std::next(model.issued.begin(), static_cast<std::ptrdiff_t>(input.ConsumeIntegralInRange<std::size_t>(0UZ, model.issued.size() - 1UZ)));
    const rasm_rhino_handle handle = chosen->first;
    const Outcome want = wanted(model, handle);
    const Outcome answered = taking ? model.pool.take(handle) : model.pool.remove(handle).transform([held = want.value_or(0)] { return held; });
    chosen->second = std::nullopt;
    return answered == want
               ? std::nullopt
               : std::optional{std::format("step {}: {} of {}:{} gave {}, model holds {}", step, taking ? "take" : "remove", handle.index, handle.generation, described(answered), described(want))};
}

auto applied(Model& model, FuzzedDataProvider& input, std::size_t step) -> std::optional<std::string> {
    switch (input.PickValueInArray(magic_enum::enum_values<Command>())) {
    case Command::accept:
        return issue(model, Factory_response{std::in_place, static_cast<int>(step) + 1}, step);
    case Command::decline:
        return issue(model, Factory_response{std::in_place, std::unexpect, Refusal::declined}, step);
    case Command::remove:
        return retire(model, false, input, step);
    case Command::take:
        return retire(model, true, input, step);
    case Command::throwing:
        return issue(model, std::unexpected{Factory_fault::thrown}, step);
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
