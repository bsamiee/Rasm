#include "lists_fuzzer.hpp"

#include <fuzzer/FuzzedDataProvider.h>
#include <magic_enum/magic_enum.hpp>

#include <algorithm>
#include <array>
#include <cstddef>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <expected>
#include <limits>
#include <memory>
#include <optional>
#include <print>
#include <ranges>
#include <span>
#include <utility>
#include <vector>

#include "rhino/interactive/lists.h"
#include "rhino/interactive/scene/evaluations.hpp"
#include "rhino/interactive/scene/lettering.hpp"
#include "rhino/interactive/scene/model.hpp"
#include "rhino/values/arguments.hpp"
#include "rhino/values/errors.hpp"
#include "rhino/values/host.hpp"
#include "rhino/viewport/displays.hpp"

namespace rhino::interactive::scene {

namespace {

// --- [MODELS] --------------------------------------------------------------------------

struct Postfix {
    std::size_t pending;
    std::size_t peak{};
    double sum{};

    auto consume(const rhino_operation& operation) const -> std::optional<Postfix> {
        const bool adds = operation.kind == rhino_operation_kind_add;
        return pending != 0U && (adds || operation.kind == rhino_operation_kind_constant)
                   ? std::optional{Postfix{.pending = adds ? pending + 1U : pending - 1U, .peak = std::max(pending, peak), .sum = adds ? sum : sum + operation.constant}}
                   : std::nullopt;
    }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

template <typename Model>
auto compare(const rhino_display_list& list, std::optional<Model> expected, values::Rhino_error refusal, auto observe) -> std::expected<bool, Mismatch> {
    const decltype(viewport::Displays::drawings) drawings{1U};
    auto actual = validate_list_rows(drawings, list, std::nullopt).and_then(prepare_list_parts);
    const bool refused = !expected && !actual && actual.error().error == refusal;
    return expected && actual ? observe(*std::move(actual), *expected).transform([] static { return true; }) : refused ? std::expected<bool, Mismatch>{false} : std::unexpected{Mismatch::acceptance};
}

auto characters(FuzzedDataProvider& input) -> std::expected<bool, Mismatch> {
    constexpr std::array<std::uint16_t, 5> units{u'K', u'π', u'8', u'中', u'Z'};
    const auto limit = input.ConsumeBool() ? static_cast<std::uint32_t>(units.size()) + 1U : std::numeric_limits<std::uint32_t>::max();
    const auto index = [&] { return input.ConsumeIntegralInRange<std::uint32_t>(0U, limit); };
    rhino_display_list list{};
    list.scale = 1.0;
    list.singular = {.first = index(), .count = index()};
    std::span{list.pools}[rhino_display_pool_characters] = {.data = units.data(), .count = units.size()};
    const auto [first, count] = list.singular;
    const auto selected = std::uint64_t{first} + count <= units.size() ? std::optional{std::span{units}.subspan(first, count)} : std::nullopt;
    return compare(list, selected, values::Rhino_error::out_of_range, [&list](const Rows& rows, std::span<const std::uint16_t> expected) -> std::expected<void, Mismatch> {
        return std::ranges::equal(values::view_of(text_of(rows, list.singular)), expected) ? std::expected<void, Mismatch>{} : std::unexpected{Mismatch::text};
    });
}

auto programs(std::span<const std::uint8_t> bytes) -> std::expected<bool, Mismatch> {
    constexpr auto unknown = static_cast<rhino_operation_kind>(magic_enum::enum_count<rhino_operation_kind>());
    const auto operations = bytes | std::views::transform([](std::uint8_t byte) static {
        constexpr std::array kinds{rhino_operation_kind_constant, rhino_operation_kind_add, unknown};
        return rhino_operation{.constant = 7.0 - byte, .ordinate = 0.0, .component = 0U, .axis = 0U, .kind = kinds[byte % kinds.size()], .second = 0U};
    }) | std::ranges::to<std::vector>();
    const auto consume = [](std::optional<Postfix> rest, const rhino_operation& operation) static -> std::optional<Postfix> {
        return rest.and_then([&](const Postfix& suffix) { return suffix.consume(operation); });
    };
    const Postfix root{.pending = std::min(bytes.size(), 1UZ)};
    const auto parsed =
        std::ranges::fold_left(operations | std::views::reverse, std::optional{root}, consume).and_then([](Postfix tree) static { return tree.pending == 0U ? std::optional{tree} : std::nullopt; });
    const rhino_scalar scalar{.constant = -3.5, .program = {.first = 0U, .count = static_cast<std::uint32_t>(operations.size())}};
    rhino_display_list list{};
    list.scale = 1.0;
    std::span{list.pools}[rhino_display_pool_operations] = {.data = operations.data(), .count = operations.size()};
    std::span{list.pools}[rhino_display_pool_scalars] = {.data = &scalar, .count = 1U};
    return compare(list, parsed, values::Rhino_error::invalid, [&](Rows rows, Postfix tree) -> std::expected<void, Mismatch> {
        const auto evaluate_program = [&] {
            Evaluation evaluation{};
            evaluation.stack.resize(tree.peak);
            const List_snapshot snapshot{.rows = std::make_shared<const Rows>(std::move(rows))};
            const double result = evaluate(Reader{snapshot, evaluation, 0U, Source::initial}, scalar);
            return identical(result, bytes.empty() ? scalar.constant : tree.sum) ? std::expected<void, Mismatch>{} : std::unexpected{Mismatch::result};
        };
        return rows.stack == tree.peak ? evaluate_program() : std::unexpected{Mismatch::depth};
    });
}

}

auto replay_list(std::span<const std::uint8_t> bytes) -> std::expected<bool, Mismatch> {
    FuzzedDataProvider input{bytes.data(), bytes.size()};
    @autoreleasepool {
        ON::Begin();
        const auto postfix = input.ConsumeBool();
        const auto remaining = input.remaining_bytes();
        return postfix ? (std::in_range<std::uint32_t>(remaining) ? programs(bytes.first(remaining)) : std::expected<bool, Mismatch>{false}) : characters(input);
    }
}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

extern "C" int LLVMFuzzerTestOneInput(const std::uint8_t*, std::size_t);

extern "C" int LLVMFuzzerTestOneInput(const std::uint8_t* bytes, std::size_t length) {
    const auto outcome = rhino::values::elements_of(bytes, length)
                             .transform_error([](rhino::values::Rhino_error) static { return rhino::interactive::scene::Mismatch::input; })
                             .and_then(rhino::interactive::scene::replay_list);
    const auto fail = [](rhino::interactive::scene::Mismatch mismatch) static -> int {
        std::println(stderr, "Display list mismatch: {}", magic_enum::enum_name(mismatch));
        std::abort();
    };
    return outcome ? 0 : fail(outcome.error());
}
