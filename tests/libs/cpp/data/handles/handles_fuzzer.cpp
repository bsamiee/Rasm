#include <fuzzer/FuzzedDataProvider.h>
#include <magic_enum/magic_enum.hpp>

#include <algorithm>
#include <array>
#include <cstddef>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <exception>
#include <expected>
#include <format>
#include <functional>
#include <iterator>
#include <map>
#include <optional>
#include <print>
#include <ranges>
#include <stdexcept>
#include <string>
#include <tuple>
#include <type_traits>
#include <utility>
#include <vector>

#include "data/handles/pool.hpp"
#include "test_pool.hpp"

namespace {

using data::handles::Handle;
using data::handles::Pool;
using rasm::test::Test_error;

// --- [TYPES] ---------------------------------------------------------------------------

enum class Command : std::uint8_t {
    accept,
    decline,
    remove,
    take,
    throwing,
};

// --- [CONSTANTS] -----------------------------------------------------------------------

constexpr std::uint32_t serial = 7U;

// --- [MODELS] --------------------------------------------------------------------------

struct Order {
    auto operator()(Handle left, Handle right) const -> bool { return std::tie(left.index, left.generation, left.pool) < std::tie(right.index, right.generation, right.pool); }
};

struct Model {
    Pool<int, Handle, Test_error> pool{serial};
    std::map<Handle, std::optional<int>, Order> issued;
};

struct Call {
    Handle handle;
    std::expected<int, Test_error> seen;
};

// --- [ERRORS] --------------------------------------------------------------------------

enum class Factory_fault : std::uint8_t {
    thrown,
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto described(const std::expected<int, Test_error>& outcome) -> std::string { return outcome ? std::format("value {}", *outcome) : std::format("refusal {}", magic_enum::enum_name(outcome.error())); }

auto wanted(const Model& model, Handle handle) -> std::expected<int, Test_error> {
    const auto record = model.issued.find(handle);
    return handle.pool != serial                            ? std::unexpected{Test_error::mismatched}
           : record != model.issued.end() && record->second ? std::expected<int, Test_error>{*record->second}
                                                            : std::unexpected{Test_error::missing};
}

auto candidates(const Model& model, Handle handle) -> std::array<Handle, 6> {
    const std::uint32_t past = model.issued.empty() ? 0U : model.issued.rbegin()->first.index + 1U;
    return std::array{
        handle,
        Handle{.index = handle.index, .generation = handle.generation, .pool = serial + 1U},
        Handle{.index = handle.index, .generation = handle.generation + 1U, .pool = serial},
        Handle{.index = handle.index, .generation = handle.generation - 1U, .pool = serial},
        Handle{.index = past, .generation = handle.generation, .pool = serial},
        Handle{.index = past, .generation = handle.generation, .pool = serial + 1U},
    };
}

auto probe(const Model& model, Handle handle, std::size_t step) -> std::optional<std::string> {
    const std::expected<int, Test_error> found{model.pool.find(handle)};
    const auto want = wanted(model, handle);
    return found == want ? std::nullopt
                         : std::optional{std::format("step {}: find {}:{}:{} gave {}, model holds {}", step, handle.index, handle.generation, handle.pool, described(found), described(want))};
}

auto listed(const Model& model, std::size_t step) -> std::optional<std::string> {
    auto entries = model.pool.entries() | std::ranges::to<std::vector>();
    constexpr auto handle_of = [](const auto& entry) static { return entry.handle; };
    std::ranges::sort(entries, Order{}, handle_of);
    const auto duplicate = std::ranges::adjacent_find(entries, std::ranges::equal_to{}, handle_of);
    auto live = model.issued | std::views::filter([](const auto& record) static { return record.second.has_value(); });
    const auto matches = [](const auto& entry, const auto& record) static { return entry.handle == record.first && entry.value.get() == *record.second; };
    return duplicate != entries.end()                   ? std::optional{std::format("step {}: entries list handle {}:{} twice", step, duplicate->handle.index, duplicate->handle.generation)}
           : std::ranges::equal(entries, live, matches) ? std::nullopt
                                                        : std::optional{std::format("step {}: entries list {} values, model holds {} live", step, entries.size(), std::ranges::distance(live))};
}

auto disagreement(const Model& model, std::size_t step) -> std::optional<std::string> {
    auto failures = model.issued
                    | std::views::keys
                    | std::views::transform([&model](Handle handle) { return candidates(model, handle); })
                    | std::views::join
                    | std::views::transform([&model, step](Handle handle) { return probe(model, handle, step); })
                    | std::views::join;
    const auto first = failures.begin();
    return first == failures.end() ? listed(model, step) : std::optional{std::ranges::iter_move(first)};
}

[[noreturn]] auto thrown(Factory_fault) -> std::expected<std::expected<int, Test_error>, Factory_fault> { std::rethrow_exception(std::make_exception_ptr(std::runtime_error{"factory threw"})); }

template <typename Work>
auto contain(Work work) -> std::expected<std::invoke_result_t<Work&>, Factory_fault> try {
    return std::expected<std::invoke_result_t<Work&>, Factory_fault>{std::in_place, std::invoke(work)};
} catch (const std::runtime_error&) {
    return std::unexpected{Factory_fault::thrown};
}

auto issue(Model& model, const std::expected<std::expected<int, Test_error>, Factory_fault>& response, std::size_t step) -> std::optional<std::string> {
    std::vector<Call> calls;
    const auto added = contain([&] {
        return model.pool.add([&](Handle handle) {
            calls.push_back(Call{.handle = handle, .seen = std::expected<int, Test_error>{model.pool.find(handle)}});
            return *response.or_else(thrown);
        });
    });
    const Handle given = calls.empty() ? Handle{} : calls.front().handle;
    const auto want = response.transform([given](const auto& result) { return result.transform([given](int) { return given; }); });
    const auto mismatch =
        calls.size() != 1UZ || given.pool != serial ? std::optional{std::format("step {}: add called its factory {} times, or with a handle of another pool", step, calls.size())}
        : calls.front().seen != std::unexpected{Test_error::missing}
            ? std::optional{std::format("step {}: find resolved reserved handle {}:{} to {} before its factory returned", step, given.index, given.generation, described(calls.front().seen))}
        : added != want ? std::optional{std::format("step {}: add answered other than its factory", step)}
                        : std::nullopt;
    return mismatch.or_else([&] -> std::optional<std::string> {
        const auto [_, inserted] = model.issued.emplace(given, response && *response ? std::optional{**response} : std::nullopt);
        return inserted ? std::nullopt : std::optional{std::format("step {}: add issued handle {}:{} twice", step, given.index, given.generation)};
    });
}

auto retire(Model& model, bool taking, FuzzedDataProvider& input, std::size_t step) -> std::optional<std::string> {
    const auto chosen =
        model.issued.empty() ? std::nullopt : std::optional{std::next(model.issued.begin(), static_cast<std::ptrdiff_t>(input.ConsumeIntegralInRange<std::size_t>(0UZ, model.issued.size() - 1UZ)))};
    return chosen.transform([&](auto record) { return input.PickValueInArray(candidates(model, record->first)); }).and_then([&](Handle handle) -> std::optional<std::string> {
        const auto want = wanted(model, handle);
        const auto answered = taking ? model.pool.take(handle) : model.pool.remove(handle).transform([held = want.value_or(0)] { return held; });
        const auto [first, last] = model.issued.equal_range(handle);
        std::ranges::for_each(first, last, [](auto& record) static { record.second = std::nullopt; });
        return answered == want
                   ? std::nullopt
                   : std::make_optional(std::format(
                         "step {}: {} of {}:{}:{} gave {}, model holds {}", step, taking ? "take" : "remove", handle.index, handle.generation, handle.pool, described(answered), described(want)));
    });
}

auto applied(Model& model, FuzzedDataProvider& input, std::size_t step) -> std::optional<std::string> {
    switch (input.PickValueInArray(magic_enum::enum_values<Command>())) {
    case Command::accept:
        return issue(model, std::expected<int, Test_error>{static_cast<int>(step) + 1}, step);
    case Command::decline:
        return issue(model, std::expected<int, Test_error>{std::unexpect, Test_error::declined}, step);
    case Command::remove:
        return retire(model, false, input, step);
    case Command::take:
        return retire(model, true, input, step);
    case Command::throwing:
        return issue(model, std::unexpected{Factory_fault::thrown}, step);
    }
    __builtin_verbose_trap("handles", "invalid fuzz command");
}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

extern "C" int LLVMFuzzerTestOneInput(const std::uint8_t* data, std::size_t size);

extern "C" int LLVMFuzzerTestOneInput(const std::uint8_t* data, std::size_t size) {
    FuzzedDataProvider input{data, size};
    Model model;
    std::ranges::for_each(std::views::indices(size) | std::views::take_while([&input](std::size_t) { return input.remaining_bytes() != 0UZ; }), [&](std::size_t step) {
        const auto failure = applied(model, input, step).or_else([&model, step] { return disagreement(model, step); });
        std::ranges::for_each(failure, [] [[noreturn]] (const std::string& message) static {
            std::println(stderr, "{}", message);
            std::abort();
        });
    });
    return 0;
}
