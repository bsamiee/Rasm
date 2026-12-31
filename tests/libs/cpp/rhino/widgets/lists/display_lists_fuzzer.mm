#include "display_lists_fuzzer.hxx"

#include <algorithm>
#include <array>
#include <cstddef>
#include <cstdint>
#include <limits>
#include <memory>
#include <optional>
#include <ranges>
#include <span>
#include <utility>
#include <vector>

#include <fuzzer/FuzzedDataProvider.h>
#include <magic_enum/magic_enum.hpp>

#include "rhino/errors.hxx"
#include "rhino/text.hxx"
#include "rhino/viewport/displays.hxx"
#include "rhino/widgets/lists/display_lists.h"
#include "rhino/widgets/lists/display_lists.hxx"
#include "rhino/widgets/lists/evaluations.hxx"
#include "rhino/widgets/lists/rows.hxx"
#include "rhino/widgets/lists/scalars.hxx"

namespace rhino::widgets {

namespace {

// --- [TYPES] ---------------------------------------------------------------------------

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
auto compare(const rhino_display_list& list, const std::optional<Model>& expected, values::Rhino_error refusal, auto observe) -> std::optional<Mismatch> {
    const decltype(viewport::Displays::drawings) drawings{1U};
    auto actual = validate_list_rows(drawings, list, std::nullopt).and_then(prepare_list_parts);
    const bool refused = !expected && !actual && actual.error().error == refusal;
    return expected && actual ? observe(*std::move(actual), *expected) : refused ? std::nullopt : std::optional{Mismatch::acceptance};
}

auto characters(FuzzedDataProvider& input) -> std::optional<Mismatch> {
    constexpr std::array<std::uint16_t, 5> units{u'K', u'π', u'8', u'中', u'Z'};
    const auto limit = input.ConsumeBool() ? static_cast<std::uint32_t>(units.size()) + 1U : std::numeric_limits<std::uint32_t>::max();
    const auto index = [&] { return input.ConsumeIntegralInRange<std::uint32_t>(0U, limit); };
    rhino_display_list list{};
    list.scale = 1.0;
    list.singular = {.first = index(), .count = index()};
    std::span{list.pools}[rhino_display_pool_characters] = {.data = units.data(), .count = units.size()};
    const auto [first, count] = list.singular;
    const auto selected = std::uint64_t{first} + count <= units.size() ? std::optional{std::span{units}.subspan(first, count)} : std::nullopt;
    return compare(list, selected, values::Rhino_error::out_of_range, [&list](const Rows& rows, std::span<const std::uint16_t> expected) {
        return std::ranges::equal(values::wide_view(text_of(rows, list.singular)), expected) ? std::nullopt : std::optional{Mismatch::text};
    });
}

auto programs(std::span<const std::uint8_t> bytes) -> std::optional<Mismatch> {
    constexpr auto unknown = static_cast<rhino_operation_kind>(magic_enum::enum_count<rhino_operation_kind>());
    const auto operations = bytes | std::views::transform([](std::uint8_t byte) static {
        constexpr std::array kinds{rhino_operation_kind_constant, rhino_operation_kind_add, unknown};
        return rhino_operation{.constant = 7.0 - byte, .kind = kinds[byte % kinds.size()]};
    }) | std::ranges::to<std::vector>();
    const auto consume = [](const std::optional<Postfix>& rest, const rhino_operation& operation) static { return rest.and_then([&](const Postfix& suffix) { return suffix.consume(operation); }); };
    const Postfix root{.pending = std::min(bytes.size(), 1UZ)};
    const auto parsed = std::ranges::fold_left(operations | std::views::reverse, std::optional{root}, consume).and_then([](const Postfix& tree) static {
        return tree.pending == 0U ? std::optional{tree} : std::nullopt;
    });
    const rhino_scalar scalar{.constant = -3.5, .program = {.first = 0U, .count = static_cast<std::uint32_t>(operations.size())}};
    rhino_display_list list{};
    list.scale = 1.0;
    std::span{list.pools}[rhino_display_pool_operations] = {.data = operations.data(), .count = operations.size()};
    std::span{list.pools}[rhino_display_pool_scalars] = {.data = &scalar, .count = 1U};
    return compare(list, parsed, values::Rhino_error::invalid, [&](Rows rows, const Postfix& tree) {
        const auto depth = rows.stack;
        Evaluation evaluation{};
        evaluation.stack.resize(tree.peak);
        const List_snapshot snapshot{.rows = std::make_shared<const Rows>(std::move(rows))};
        const double result = evaluate(Reader{snapshot, evaluation, 0U, Source::initial}, scalar);
        const bool agrees = identical(result, bytes.empty() ? scalar.constant : tree.sum);
        return depth != tree.peak ? std::optional{Mismatch::depth} : agrees ? std::nullopt : std::optional{Mismatch::result};
    });
}

}

auto violation(std::span<const std::uint8_t> bytes) -> std::optional<Mismatch> {
    FuzzedDataProvider input{bytes.data(), bytes.size()};
    @autoreleasepool {
        ON::Begin();
        return input.ConsumeBool() ? programs(bytes.first(input.remaining_bytes())) : characters(input);
    }
}

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

extern "C" int LLVMFuzzerTestOneInput(const std::uint8_t*, std::size_t);

extern "C" int LLVMFuzzerTestOneInput(const std::uint8_t* bytes, std::size_t length) {
    const auto fail = [] static -> int { __builtin_verbose_trap("lists", "a display list and its model disagree"); };
    return rhino::widgets::violation(std::views::counted(bytes, static_cast<std::ptrdiff_t>(length))) ? fail() : 0;
}
