#include "lists_fuzzer.hpp"

#include <fuzzer/FuzzedDataProvider.h>
#include <magic_enum/magic_enum.hpp>

#include <algorithm>
#include <array>
#include <bit>
#include <cstddef>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <expected>
#include <memory>
#include <optional>
#include <print>
#include <ranges>
#include <span>
#include <string>
#include <string_view>
#include <utility>
#include <vector>

#include "rhino/interactive/lists.h"
#include "rhino/interactive/scene/evaluations.hpp"
#include "rhino/interactive/scene/model.hpp"
#include "rhino/values/arguments.hpp"
#include "rhino/values/errors.hpp"
#include "rhino/viewport/displays.hpp"

namespace rhino::interactive::scene {

namespace {

// --- [TYPES] ---------------------------------------------------------------------------

enum class Token : std::uint8_t { literal, add, unknown };

// --- [MODELS] --------------------------------------------------------------------------

struct Parsed {
    std::size_t unused;
    std::size_t stack;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto validate(const rhino_display_list& list) -> std::expected<Rows, values::Rhino_error> {
    const decltype(rhino::viewport::Displays::drawings) drawings{17U};
    return validate_list_rows(drawings, list, std::nullopt).transform_error(error_of);
}

auto characters(FuzzedDataProvider& input) -> std::optional<std::string_view> {
    constexpr std::array<std::uint16_t, 5> characters{'K', 'a', '8', 'q', 'Z'};
    const std::wstring expected(characters.begin(), characters.end());
    const auto bounded = input.ConsumeBool();
    const auto first = bounded ? input.ConsumeIntegralInRange<std::uint32_t>(0U, static_cast<std::uint32_t>(characters.size()) + 1U) : input.ConsumeIntegral<std::uint32_t>();
    const auto count = bounded ? input.ConsumeIntegralInRange<std::uint32_t>(0U, static_cast<std::uint32_t>(characters.size()) + 1U) : input.ConsumeIntegral<std::uint32_t>();
    rhino_display_list list{};
    list.scale = 1.0;
    list.singular = {.first = first, .count = count};
    list.pools[rhino_display_pool_characters] = {.data = characters.data(), .count = characters.size()};
    const auto actual = validate(list);
    const bool fits = std::uint64_t{first} + count <= expected.size();
    const bool valid = fits ? actual.has_value() : actual == std::unexpected{values::Rhino_error::out_of_range};
    const bool content_matches = !fits || (actual && [&] {
        const auto& decoded = text_of(*actual, list.singular);
        return count == 0U ? decoded.IsEmpty() : std::wstring_view{static_cast<const wchar_t*>(decoded)} == expected.substr(first, count);
    }());
    return valid ? (content_matches ? std::nullopt : std::optional<std::string_view>{"character range content"}) : std::optional<std::string_view>{"character range validation"};
}

constexpr auto parse = [](this const auto& self, std::span<const Token> tokens) -> std::optional<Parsed> {
    const auto last = tokens.empty() ? std::nullopt : std::optional{tokens.back()};
    return last.and_then([&](Token token) -> std::optional<Parsed> {
        const auto rest = tokens.first(tokens.size() - 1U);
        const auto added = [&] {
            return self(rest).and_then([&](Parsed right) {
                return self(rest.first(right.unused)).transform([right](Parsed left) { return Parsed{.unused = left.unused, .stack = std::max(left.stack, 1U + right.stack)}; });
            });
        };
        switch (token) {
        case Token::literal:
            return std::optional{Parsed{.unused = rest.size(), .stack = 1U}};
        case Token::add:
            return added();
        case Token::unknown:
            return std::nullopt;
        }
        __builtin_verbose_trap("display list fuzzer", "unknown token");
    });
};

constexpr auto kind_of(Token token) -> rhino_operation_kind {
    switch (token) {
    case Token::literal:
        return rhino_operation_kind_constant;
    case Token::add:
        return rhino_operation_kind_add;
    case Token::unknown:
        return std::bit_cast<rhino_operation_kind>(99U);
    }
    __builtin_verbose_trap("display list fuzzer", "unknown token");
}

auto programs(FuzzedDataProvider& input) -> std::optional<std::string_view> {
    const auto tokens =
        input.ConsumeBytes<std::uint8_t>(64UZ) | std::views::transform([](std::uint8_t value) { return static_cast<Token>(value % magic_enum::enum_count<Token>()); }) | std::ranges::to<std::vector>();
    const auto operations = tokens
                            | std::views::transform([](Token token) { return rhino_operation{.constant = 7.0, .ordinate = 0.0, .component = 0U, .axis = 0U, .kind = kind_of(token), .second = 0U}; })
                            | std::ranges::to<std::vector>();
    const std::array scalars{rhino_scalar{.constant = -3.5, .program = {.first = 0U, .count = static_cast<std::uint32_t>(operations.size())}}};
    rhino_display_list list{};
    list.scale = 1.0;
    list.pools[rhino_display_pool_operations] = {.data = operations.data(), .count = operations.size()};
    list.pools[rhino_display_pool_scalars] = {.data = scalars.data(), .count = scalars.size()};
    auto actual = validate(list).and_then([](Rows rows) { return prepare_list_parts(std::move(rows)).transform_error(error_of); });
    const auto tree = tokens.empty() ? std::optional{Parsed{.unused = 0U, .stack = 0U}} : parse(tokens);
    const bool fits = tree && tree->unused == 0U;
    const bool valid = fits ? actual.has_value() : actual == std::unexpected{values::Rhino_error::invalid};
    const auto mismatch = [&] {
        Evaluation evaluation{};
        evaluation.stack.resize(tree->stack);
        const List_snapshot snapshot{.rows = std::make_shared<const Rows>(std::move(*actual))};
        const auto expected = tokens.empty() ? scalars.front().constant : 7.0 * static_cast<double>(std::ranges::count(tokens, Token::literal));
        return snapshot.rows->stack != tree->stack
               || std::bit_cast<std::uint64_t>(evaluate(Reader{snapshot, evaluation, 0U, Source::initial}, scalars.front())) != std::bit_cast<std::uint64_t>(expected);
    };
    return !valid ? std::optional<std::string_view>{"postfix grammar"} : fits && mismatch() ? std::optional<std::string_view>{"postfix evaluation"} : std::nullopt;
}

}

auto violation(std::span<const std::uint8_t> bytes) -> std::optional<std::string_view> {
    FuzzedDataProvider input{bytes.data(), bytes.size()};
    @autoreleasepool {
        ON::Begin();
        return input.ConsumeBool() ? programs(input) : characters(input);
    }
}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

extern "C" int LLVMFuzzerTestOneInput(const std::uint8_t*, std::size_t);

extern "C" int LLVMFuzzerTestOneInput(const std::uint8_t* bytes, std::size_t length) {
    const auto found = rhino::values::elements_of(bytes, length).transform(rhino::interactive::scene::violation).value_or(std::optional<std::string_view>{"fuzzer input"});
    std::ranges::for_each(found, [](std::string_view failure) static {
        std::println(stderr, "Display list oracle failed: {}", failure);
        std::abort();
    });
    return 0;
}
